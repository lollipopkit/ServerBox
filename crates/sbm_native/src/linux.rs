//! Linux backend: reads the same procfs/sysfs paths the shared script's
//! `cat` commands read (see `sbm_parser::commands::LINUX`), directly via
//! `std::fs::read_to_string`, and feeds the output into
//! `sbm_parser::linux::parse_*`/`sbm_parser::common::parse_*` unmodified —
//! those functions are pure text-in/struct-out and don't care whether the
//! text came from a shell pipeline or a direct file read. Zero extra
//! dependencies.
//!
//! `disks` still shells out to one targeted command: filesystem usage isn't in
//! one clean procfs file, so it is `df -kT` each sample, merged with the
//! `lsblk` tree `block_devices` reads on the slower cycle, as the app's
//! `commands::DISK` output is.
//!
//! `batteries`/`sensors`/`nvidia`/`amd`/`disk_smart` are intentionally left
//! empty here — those stay on the shared script path (see monitor's
//! extended-cycle collection), which is the only source for them.

use sbm_parser::types::{BlockDevice, Disk};
use sbm_parser::{ServerStatus, common, linux};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::{FromRawFd, RawFd};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// `df` can block on an unavailable network filesystem. Native sampling runs
/// on the monitor loop, so an optional command may never hold it indefinitely.
const COMMAND_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_COMMAND_OUTPUT_BYTES: u64 = 1024 * 1024;
const MAX_REAPING_CHILDREN: usize = 4;

/// Children that survived a kill attempt. A process in uninterruptible I/O can
/// outlive SIGKILL, so waiting for it would stall the monitor loop.
#[derive(Default)]
struct ChildReaper {
    children: Vec<Child>,
    reserved_slots: usize,
}

impl ChildReaper {
    fn reap(&mut self) {
        self.children.retain_mut(|child| match child.try_wait() {
            Ok(Some(_)) => false,
            Ok(None) | Err(_) => true,
        });
    }

    /// Reserve capacity before spawning, so a killed child can always be
    /// retained without an unbounded collection or detached waiting thread.
    fn reserve(&mut self) -> bool {
        self.reap();
        if self.children.len() + self.reserved_slots >= MAX_REAPING_CHILDREN {
            return false;
        }
        self.reserved_slots += 1;
        true
    }

    fn release(&mut self) {
        self.reserved_slots = self.reserved_slots.saturating_sub(1);
    }

    fn retain(&mut self, child: Child) {
        debug_assert!(self.reserved_slots > 0);
        self.reserved_slots = self.reserved_slots.saturating_sub(1);
        self.children.push(child);
    }
}

fn child_reaper() -> &'static Mutex<ChildReaper> {
    static REAPER: OnceLock<Mutex<ChildReaper>> = OnceLock::new();
    REAPER.get_or_init(|| Mutex::new(ChildReaper::default()))
}

fn with_child_reaper<T>(f: impl FnOnce(&mut ChildReaper) -> T) -> T {
    let mut reaper = child_reaper()
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    f(&mut reaper)
}

fn read(path: &str) -> String {
    fs::read_to_string(path).unwrap_or_default()
}

/// Run one targeted command and return stdout, empty on any failure —
/// matching the shared script's tolerance (a failed segment parses to empty)
fn run(cmd: &str, args: &[&str]) -> String {
    run_command(command(cmd, args))
}

/// [`run`], keeping stdout whatever the exit status — for a command that
/// reports a partial failure in its status and still prints the rest: GNU
/// `df` exits 1 when any one mount is unreadable. The timeout and output limit
/// hold all the same.
fn run_lenient(cmd: &str, args: &[&str]) -> String {
    run_command_with_timeout(command(cmd, args), COMMAND_TIMEOUT, true)
}

const NATIVE_LOCALE: &str = "C.UTF-8";

/// `LC_ALL` is fixed because the parsers read English output (`df`'s header,
/// `uptime`'s load average) and a service inherits the machine's language.
/// `C.UTF-8` rather than `C`, so a mount path outside ASCII is printed as is;
/// where it is not installed, the C library falls back to `C`.
fn command(cmd: &str, args: &[&str]) -> Command {
    let mut command = Command::new(cmd);
    command.env_clear();
    if let Some(path) = std::env::var_os("PATH") {
        command.env("PATH", path);
    }
    command
        .args(args)
        .env("LC_ALL", NATIVE_LOCALE)
        .stdin(Stdio::null())
        .stderr(Stdio::null());
    command
}

fn run_command(command: Command) -> String {
    run_command_with_timeout(command, COMMAND_TIMEOUT, false)
}

fn run_command_with_timeout(
    mut command: Command,
    command_timeout: Duration,
    keep_failed_output: bool,
) -> String {
    if !with_child_reaper(ChildReaper::reserve) {
        return String::new();
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // Keep descendants in one group so a timed-out tool cannot continue
        // behind its direct process after the monitor has moved on.
        command.process_group(0);
        // Limit writes in the child rather than reading an unbounded pipe into
        // the monitor process. The parent below terminates the whole group as
        // soon as the file reaches that hard limit.
        // SAFETY: `limit_output_size` only invokes async-signal-safe `setrlimit`.
        unsafe { command.pre_exec(limit_output_size) };
    }
    let spawned = output_file().and_then(|output| {
        command.stdout(output.try_clone()?);
        Ok((command.spawn()?, output))
    });
    let Ok((mut child, output)) = spawned else {
        with_child_reaper(ChildReaper::release);
        return String::new();
    };
    let deadline = Instant::now() + command_timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                with_child_reaper(ChildReaper::release);
                if !(status.success() || keep_failed_output) {
                    return String::new();
                }
                return match read_bounded_from_start(&output, MAX_COMMAND_OUTPUT_BYTES as usize) {
                    Ok(stdout) => String::from_utf8_lossy(&stdout).into_owned(),
                    Err(_) => String::new(),
                };
            }
            Ok(None)
                if output.metadata().is_ok_and(|metadata| metadata.len() >= MAX_COMMAND_OUTPUT_BYTES) =>
            {
                terminate(&mut child);
                with_child_reaper(|reaper| reaper.retain(child));
                return String::new();
            }
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(10)),
            Ok(None) | Err(_) => {
                terminate(&mut child);
                with_child_reaper(|reaper| reaper.retain(child));
                return String::new();
            }
        }
    }
}

fn limit_output_size() -> std::io::Result<()> {
    let limit = libc::rlimit {
        rlim_cur: MAX_COMMAND_OUTPUT_BYTES as libc::rlim_t,
        rlim_max: MAX_COMMAND_OUTPUT_BYTES as libc::rlim_t,
    };
    // This runs only in the child after fork and before exec, so lowering its
    // file-size limit cannot affect the monitor process.
    // SAFETY: `limit` is a valid initialized `libc::rlimit` struct; `setrlimit` is
    // async-signal-safe and runs only in the forked child before `exec`.
    if unsafe { libc::setrlimit(libc::RLIMIT_FSIZE, &limit) } == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

/// A file for a command's output, in memory. A file rather than a pipe: a
/// short-lived shell cannot leave this synchronous sampler blocked on an
/// inherited stdout held by one of its descendants. In memory, as each sample
/// makes one, and the disk that has no room left is the one to be told of.
fn output_file() -> io::Result<File> {
    // Newer kernels log a file that does not say it is no program; older ones
    // refuse to be told.
    [libc::MFD_CLOEXEC | libc::MFD_NOEXEC_SEAL, libc::MFD_CLOEXEC].into_iter().find_map(memory_file).map_or_else(unlinked_file, Ok)
}

fn memory_file(flags: libc::c_uint) -> Option<File> {
    // SAFETY: the name is a string that ends, and the descriptor returned is
    // nobody else's.
    unsafe {
        let fd = libc::syscall(libc::SYS_memfd_create, c"sbm-native".as_ptr(), flags);
        (fd >= 0).then(|| File::from_raw_fd(fd as RawFd))
    }
}

/// Reads up to [limit] bytes from offset 0 via `pread` so the open file
/// description's shared offset is never mutated while a lingering descendant
/// might still hold the duplicated stdout descriptor.
fn read_bounded_from_start(file: &File, limit: usize) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    let mut chunk = [0u8; 8192];
    let mut offset = 0u64;
    while out.len() < limit {
        let want = (limit - out.len()).min(chunk.len());
        let n = match file.read_at(&mut chunk[..want], offset) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        out.extend_from_slice(&chunk[..n]);
        offset = offset.saturating_add(n as u64);
    }
    Ok(out)
}

/// Where the kernel has no `memfd_create` (before 3.17, or refused by a
/// sandbox): one in the temporary folder, its name gone at once.
fn unlinked_file() -> io::Result<File> {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let temp = std::env::temp_dir();
    let pid = std::process::id();
    for _ in 0..16 {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
        let seq = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = temp.join(format!("sbm-native-{pid}-{}-{seq}", now.as_nanos()));
        match OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(&path) {
            Ok(file) => {
                fs::remove_file(&path)?;
                return Ok(file);
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, "failed to allocate temporary output file"))
}

fn terminate(child: &mut std::process::Child) {
    #[cfg(unix)]
    // SAFETY: sending SIGKILL to the negative PID targets this child's process group.
    if unsafe { kill_process_group(-(child.id() as i32), 9) } == 0 {
        return;
    }
    let _ = child.kill();
}

#[cfg(unix)]
unsafe extern "C" {
    #[link_name = "kill"]
    fn kill_process_group(pid: i32, signal: i32) -> i32;
}

/// What the shared script's `sys` command prints — see `commands::LINUX`.
///
/// `/etc/os-release` then `/usr/lib/os-release`, in that order because that is
/// the precedence os-release specifies and `common::os_release_value` resolves
/// a duplicated key by taking the first. The `/etc/*-release` glob is the same
/// fallback the script has, for a system old enough to have no os-release.
///
/// Not filtered to one key: `parse_sys_version`, `parse_os_id` and
/// `parse_os_id_like` each pick their own line out of this block.
///
/// The glob's output *is* filtered, to `PRETTY_NAME` alone, because the script
/// pipes it through `grep ^PRETTY_NAME` and the two have to agree. Without
/// that, a host with no os-release but an `/etc/<vendor>-release` carrying an
/// `ID=` line reported a distribution here that the SSH path could not see —
/// the same machine identified two ways depending on which was asked.
fn os_release_block() -> String {
    let mut all = String::new();
    for path in ["/etc/os-release", "/usr/lib/os-release"] {
        for line in read(path).lines() {
            if line.starts_with("ID=")
                || line.starts_with("ID_LIKE=")
                || line.starts_with("PRETTY_NAME=")
            {
                all.push_str(line);
                all.push('\n');
            }
        }
    }
    // On what the filter kept, not on whether the files existed. The script is
    // `grep … || cat /etc/*-release | grep ^PRETTY_NAME`, so it falls back
    // whenever the first grep printed nothing — including for an appliance
    // whose `/etc/os-release` exists and holds none of these three keys, where
    // stopping at "the file was there" reported no system at all.
    if !all.is_empty() {
        return all;
    }

    let Ok(entries) = fs::read_dir("/etc") else {
        return all;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if !name.to_string_lossy().ends_with("-release") {
            continue;
        }
        for line in read(&entry.path().to_string_lossy()).lines() {
            if line.starts_with("PRETTY_NAME") {
                all.push_str(line);
                all.push('\n');
            }
        }
    }
    all
}

/// `/sys/class/thermal/thermal_zone*/{type,temp}` then
/// `/sys/class/hwmon/hwmon*/{name,temp1_input}`, each sorted by directory
/// name (matches shell glob order). The hwmon half is where a CPU's own
/// sensor lives on AMD (k10temp) and some Intel (coretemp) — many of those
/// machines expose a static `acpitz` zone and nothing else (#1957).
/// Returns line-parallel (types, values) blocks as `linux::parse_temps`
/// expects — a device without both of its readings is skipped whole, so
/// neither stream gets a stray line.
fn thermal_zones() -> (String, String) {
    thermal_zones_under("/sys/class/thermal", "/sys/class/hwmon")
}

/// [`thermal_zones`] reading under [thermal] and [hwmon] instead, so a test
/// can build them.
fn thermal_zones_under(thermal: &str, hwmon: &str) -> (String, String) {
    let mut pairs = Vec::new();
    for zone in sorted_dirs(thermal, "thermal_zone") {
        let ty = read(&zone.join("type").to_string_lossy()).trim().to_string();
        let temp = read(&zone.join("temp").to_string_lossy()).trim().to_string();
        if !ty.is_empty() && !temp.is_empty() {
            pairs.push((ty, temp));
        }
    }
    for hwmon in sorted_dirs(hwmon, "hwmon") {
        let name = read(&hwmon.join("name").to_string_lossy()).trim().to_string();
        let temp = read(&hwmon.join("temp1_input").to_string_lossy()).trim().to_string();
        if !name.is_empty() && !temp.is_empty() {
            pairs.push((name, temp));
        }
    }

    let mut types = String::new();
    let mut values = String::new();
    for (ty, temp) in pairs {
        types.push_str(&ty);
        types.push('\n');
        values.push_str(&temp);
        values.push('\n');
    }
    (types, values)
}

/// [root]'s directories named [prefix]*, sorted by name, as a glob expands.
fn sorted_dirs(root: &str, prefix: &str) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = fs::read_dir(root)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with(prefix))
        })
        .collect();
    dirs.sort();
    dirs
}

/// `MemTotal` from `/proc/meminfo`, in bytes (the file reports kibibytes).
///
/// Parsed here rather than going through `sbm_parser::linux::parse_mem`
/// because callers of `sbm_native::total_memory` want this before any
/// sampling state exists, and the one field is trivial to read directly.
pub fn total_memory() -> Option<u64> {
    read("/proc/meminfo")
        .lines()
        .find_map(|line| line.strip_prefix("MemTotal:"))
        .and_then(|rest| rest.split_whitespace().next()?.parse::<u64>().ok())
        .map(|kib| kib * 1024)
}

/// Linux under WSL2.
pub fn wsl() -> bool {
    read("/proc/sys/kernel/osrelease").to_ascii_lowercase().contains("microsoft")
}

/// `lsblk`'s JSON, as `commands::DISK` runs it; empty where there is none.
pub fn block_devices() -> String {
    let out = run("lsblk", &linux::LSBLK_ARGS);
    if out.trim_start().starts_with('{') {
        out
    } else {
        run("lsblk", &linux::LSBLK_LEGACY_ARGS)
    }
}

/// `df -kT`, or `df -k` where `-T` is not understood (busybox, which prints
/// its usage to stderr and nothing to stdout): told apart by the output rather
/// than the status, and both kept whatever the status — GNU df exits 1 when
/// any one mount is unreadable and prints the rest anyway.
fn df() -> String {
    let typed = run_lenient("df", &["-kT"]);
    if !typed.trim().is_empty() {
        typed
    } else {
        run_lenient("df", &["-k"])
    }
}

/// `/proc/uptime` in the words of the `uptime` command, which is what
/// `common::parse_uptime` answers for the app: `3 days, 2:05`, `2:05`,
/// `7 min`.
fn uptime_text(raw: &str) -> Option<String> {
    let seconds = raw
        .split_whitespace()
        .next()?
        .parse::<f64>()
        .ok()
        .filter(|s| s.is_finite() && *s >= 0.0)? as u64;
    let (days, hours, minutes) = (seconds / 86_400, seconds / 3_600 % 24, seconds / 60 % 60);
    let rest = if hours > 0 { format!("{hours}:{minutes:02}") } else { format!("{minutes} min") };
    Some(match days {
        0 => rest,
        1 => format!("1 day, {rest}"),
        _ => format!("{days} days, {rest}"),
    })
}

/// `block_devices` is [`block_devices`]' last output, merged with a fresh
/// [`df`] the way `commands::DISK`'s output is — see `linux::merge_disks`;
/// `device_tree` is the same output parsed into the device tree.
pub fn sample(block_devices: &str, device_tree: &[BlockDevice]) -> ServerStatus {
    let mem_raw = read("/proc/meminfo");
    let cpuinfo_raw = read("/proc/cpuinfo");
    let freq_raw = read("/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq");
    let cpu_freq_input = if freq_raw.trim().is_empty() {
        cpuinfo_raw.clone()
    } else {
        format!("{cpuinfo_raw}\n{}\n{freq_raw}", common::FREQ_MARKER)
    };
    let (temp_types, temp_values) = thermal_zones();
    let disks: Vec<Disk> = linux::parse_disk(&format!(
        "{block_devices}\n{}\n{}",
        linux::DISK_DF_MARKER,
        df()
    ));
    // Read once: three fields come out of the same block.
    let os_release = os_release_block();
    let mut uptime = uptime_text(&read("/proc/uptime"));
    let mut load_avg = common::parse_load_avg(&read("/proc/loadavg"));
    // A `/proc` that hides them: the command asks the kernel by another way.
    if uptime.is_none() || load_avg.is_none() {
        let raw = run("uptime", &[]);
        uptime = uptime.or_else(|| common::parse_uptime(&raw));
        load_avg = load_avg.or_else(|| common::parse_load_avg(&raw));
    }
    let kernel = common::parse_hostname(&read("/proc/sys/kernel/osrelease"));
    let arch = Some(sysinfo::System::cpu_arch());
    let tcp_states =
        common::parse_proc_net_tcp_states(&read("/proc/net/tcp"), &read("/proc/net/tcp6"));
    let mut iface_speeds = Vec::new();
    if let Ok(entries) = std::fs::read_dir("/sys/class/net") {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if let Ok(raw) = std::fs::read_to_string(entry.path().join("speed"))
                && let Ok(mbps) = raw.trim().parse::<u64>()
                && mbps > 0
                && mbps <= 1_000_000
            {
                iface_speeds.push((name, mbps));
            }
        }
        iface_speeds.sort_by(|a, b| a.0.cmp(&b.0));
    }

    ServerStatus {
        cpu: linux::parse_cpu(&read("/proc/stat")),
        cpu_brand: linux::parse_cpu_brand(&cpuinfo_raw),
        cpu_freq_mhz: linux::parse_cpu_freq_mhz(&cpu_freq_input),
        mem: linux::parse_mem(&mem_raw),
        swap: linux::parse_swap(&mem_raw),
        swap_areas: linux::parse_proc_swaps(&read("/proc/swaps")),
        disks,
        block_devices: device_tree.to_vec(),
        net: linux::parse_net(&read("/proc/net/dev")),
        iface_speeds,
        temps: linux::parse_temps(&temp_types, &temp_values, 1000.0),
        conn: linux::parse_conn(&read("/proc/net/snmp")),
        tcp_states,
        uptime,
        load_avg,
        sys: common::parse_sys_version(&os_release),
        os_id: common::parse_os_id(&os_release),
        os_id_like: common::parse_os_id_like(&os_release),
        kernel,
        arch,
        // As the status script: the file, else the kernel's name, which is
        // what OpenWrt and others without the file have.
        host: common::parse_hostname(&read("/etc/hostname"))
            .or_else(|| common::parse_hostname(&read("/proc/sys/kernel/hostname"))),
        diskio: linux::parse_diskio(&read("/proc/diskstats")),
        ..ServerStatus::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::AsRawFd;

    /// Held by the tests that run commands: together they would take every slot
    /// of the one [`ChildReaper`], and the next command would not be started.
    static COMMANDS: Mutex<()> = Mutex::new(());

    fn alone() -> std::sync::MutexGuard<'static, ()> {
        COMMANDS.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// A throwaway directory tree with fake sysfs entries, removed on drop.
    struct FakeSys(PathBuf);

    impl FakeSys {
        fn new(tag: &str) -> Self {
            let root = std::env::temp_dir().join(format!(
                "sbm_native_{}_{}_{tag}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            Self(root.clone())
        }

        /// A `name/type/temp` device under [family].
        fn device(&self, family: &str, dir: &str, files: &[(&str, &str)]) -> &Self {
            let d = self.0.join(family).join(dir);
            std::fs::create_dir_all(&d).unwrap();
            for (file, content) in files {
                std::fs::write(d.join(file), content).unwrap();
            }
            self
        }
    }

    impl Drop for FakeSys {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn uptime_reads_as_the_command_prints_it() {
        // What `uptime` puts after "up" for the same number of seconds.
        for (seconds, printed) in [
            (0, "0 min"),
            (59, "0 min"),
            (420, "7 min"),
            (3_600, "1:00"),
            (7_500, "2:05"),
            (86_400, "1 day, 0 min"),
            (90_061, "1 day, 1:01"),
            (266_700, "3 days, 2:05"),
        ] {
            let text = uptime_text(&format!("{seconds}.42 1234.5\n")).unwrap();
            let days = seconds / 86_400;
            let command = format!(" 10:00:00 up {}, 1 user,  load average: 0.00, 0.00, 0.00", if days > 0 { printed.replace(", ", ",  ") } else { printed.to_string() });
            assert_eq!(text, printed);
            assert_eq!(common::parse_uptime(&command).map(|t| t.replace("  ", " ")), Some(text), "{command}");
        }
        assert_eq!(uptime_text(""), None);
    }

    // Zones come out whole; a device of either kind missing one of its two
    // readings is skipped — what `parse_temps` needs to stay line-aligned
    // (#1957).
    #[test]
    fn zones_and_hwmons_come_out_line_aligned() {
        let sys = FakeSys::new("temps");
        sys.device(
            "thermal",
            "thermal_zone1",
            &[("type", "acpitz\n"), ("temp", "20000\n")],
        )
        .device(
            "thermal",
            "thermal_zone0",
            &[("type", "x86_pkg_temp\n"), ("temp", "44000\n")],
        )
        .device("thermal", "thermal_zone2", &[("type", "nvme\n")]) // no temp
        .device("hwmon", "hwmon9", &[("name", "k10temp\n"), ("temp1_input", "66125\n")])
        .device("hwmon", "hwmon2", &[("name", "nvme\n")]); // no temp
        let (types, values) =
            thermal_zones_under(&sys.0.join("thermal").to_string_lossy(), &sys.0.join("hwmon").to_string_lossy());
        // Sorted by directory name, zones before hwmons.
        assert_eq!(types, "x86_pkg_temp\nacpitz\nk10temp\n");
        assert_eq!(values, "44000\n20000\n66125\n");
    }

    // Reads the real host's procfs — can't assert exact values (that's
    // sbm_parser's fixture-based job), only that the native path actually
    // produces plausible data end to end on a real Linux machine.
    #[test]
    fn sample_produces_plausible_data() {
        let _alone = alone();
        let status = sample(&block_devices(), &[]);
        assert!(
            !status.cpu.is_empty(),
            "expected at least a 'cpu' summary row"
        );
        assert!(status.mem.is_some());
        assert!(status.host.is_some());
        assert!(
            !status.net.is_empty(),
            "expected at least one network interface"
        );
    }

    /// `lsblk`'s tree and a fresh `df -kT`, merged (#1669): the root
    /// filesystem is there, with its type — from either source — and numbers.
    #[test]
    fn disks_merge_the_device_tree_with_df() {
        let _alone = alone();
        fn find<'a>(disks: &'a [Disk], mount: &str) -> Option<&'a Disk> {
            disks
                .iter()
                .find_map(|d| (d.mount == mount).then_some(d).or_else(|| find(&d.children, mount)))
        }
        let status = sample(&block_devices(), &[]);
        let root = find(&status.disks, "/").expect("a root filesystem");
        assert!(root.fs_type.is_some(), "{root:?}");
        assert!(root.size > 0, "{root:?}");
    }

    /// #1747: under the service's `LANG=zh_CN.UTF-8`, `df` printed a
    /// translated header and the disk list came back empty.
    #[test]
    fn a_native_command_runs_in_a_fixed_locale() {
        let command = command("df", &["-kT"]);
        let locale = command
            .get_envs()
            .find(|(key, _)| *key == "LC_ALL")
            .and_then(|(_, value)| value);
        assert_eq!(locale, Some(std::ffi::OsStr::new(NATIVE_LOCALE)));
    }

    #[test]
    fn a_stuck_native_command_is_terminated() {
        let _alone = alone();
        let mut command = Command::new("sh");
        command.args(["-c", "sleep 2"]);
        let started = Instant::now();
        assert!(run_command_with_timeout(command, Duration::from_millis(100), true).is_empty());
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn over_limit_native_output_terminates_the_command_group() {
        let _alone = alone();
        let mut command = Command::new("sh");
        let script = format!(
            "head -c {} /dev/zero; sleep 2",
            MAX_COMMAND_OUTPUT_BYTES + 1
        );
        command.args(["-c", &script]);
        let started = Instant::now();

        assert!(run_command_with_timeout(command, Duration::from_secs(2), true).is_empty());
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    /// GNU df prints every mount it could read and exits 1 for the one it
    /// could not: that output is kept, where a strict command's is not.
    #[test]
    fn a_partial_failure_keeps_its_output_only_when_asked() {
        let _alone = alone();
        let failing = || {
            let mut command = Command::new("sh");
            command.args(["-c", "echo kept; exit 1"]);
            command
        };
        assert_eq!(run_command_with_timeout(failing(), COMMAND_TIMEOUT, true), "kept\n");
        assert!(run_command_with_timeout(failing(), COMMAND_TIMEOUT, false).is_empty());
    }

    #[test]
    fn child_reaper_limits_pending_children() {
        let mut reaper = ChildReaper {
            reserved_slots: MAX_REAPING_CHILDREN,
            ..Default::default()
        };
        assert!(!reaper.reserve());

        reaper.release();
        assert!(reaper.reserve());
    }

    #[test]
    fn output_needs_no_room_on_a_disk() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};

        let file = output_file().unwrap();
        let has_memfd =
            [libc::MFD_CLOEXEC | libc::MFD_NOEXEC_SEAL, libc::MFD_CLOEXEC].into_iter().any(|f| memory_file(f).is_some());
        if has_memfd {
            let link = fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd())).unwrap();
            assert!(link.to_string_lossy().starts_with("/memfd:sbm-native"), "{link:?}");
        } else {
            let metadata = file.metadata().unwrap();
            assert_eq!(metadata.permissions().mode() & 0o077, 0);
            assert_eq!(metadata.nlink(), 0);
        }
    }

    #[test]
    fn the_file_of_an_older_kernel_is_owner_only_and_has_no_name() {
        use std::io::Write;
        use std::os::unix::fs::{MetadataExt, PermissionsExt};

        let mut file = unlinked_file().unwrap();
        let metadata = file.metadata().unwrap();
        assert_eq!(metadata.permissions().mode() & 0o077, 0);
        assert_eq!(metadata.nlink(), 0);
        file.write_all(b"abcdef").unwrap();
        assert_eq!(read_bounded_from_start(&file, 4).unwrap(), b"abcd");
        assert_eq!(read_bounded_from_start(&file, 16).unwrap(), b"abcdef");
    }
}
