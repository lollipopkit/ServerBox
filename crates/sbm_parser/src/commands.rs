//! Collection command manifest (single source of truth, see the shared-parser design)
//!
//! Commands, segment separator, and parsers evolve in lockstep. Both the app's
//! script generation and the monitor's local collection take commands from here.
//! Commands mirror the app's one by one
//! `lib/data/model/app/scripts/cmd_types.dart`。
//! Commands listed in [`EXTENDED`] are kept out of the fast status function
//! and emitted by the extended one instead; see that constant.

/// Output segment separator; scripts print `SrvBoxSep.<key>` before each segment
pub const SEPARATOR: &str = "SrvBoxSep";

// Command keys (matching the app's `ShellCmdType` enum names)
/// System-sign echo segment (`__linux` / `__bsd` / `__windows`), used by the app
/// to detect the remote OS from script output
pub const ECHO: &str = "echo";
pub const TIME: &str = "time";
pub const NET: &str = "net";
pub const SYS: &str = "sys";
pub const HOST: &str = "host";
pub const CPU: &str = "cpu";
pub const CPU_BRAND: &str = "cpuBrand";
pub const UPTIME: &str = "uptime";
pub const CONN: &str = "conn";
pub const DISK: &str = "disk";
pub const MEM: &str = "mem";
pub const TEMP_TYPE: &str = "tempType";
pub const TEMP_VAL: &str = "tempVal";
/// Windows single-segment temperature (InstanceName + Celsius JSON)
pub const TEMP: &str = "temp";
pub const DISKIO: &str = "diskio";
/// The machine's own interface addresses, so a server reached at a private
/// address can still say where it is — see `common::parse_ips`
pub const IP: &str = "ip";
/// Physical memory inventory (slots, vendor, capacity, speed) — collected on
/// the slow extended cadence because DIMM topology is static hardware.
pub const MEM_HW: &str = "memHw";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CommandSpec {
    pub key: &'static str,
    pub cmd: &'static str,
}

/// Commands excluded from the fast status function (`SbStatus`), emitted by
/// the extended one (`SbStatusExt`) instead.
///
/// `IP` answers a question whose answer changes when a machine moves or its
/// lease does. Asking every few seconds spends a process spawn on a value
/// that is the same as it was ten thousand samples ago.
///
/// Both callers refresh these on a slow cadence instead: the app on a timer
/// (minutes), the monitor on its extended cycle.
pub const EXTENDED: &[&str] = &[IP, MEM_HW];

impl CommandSpec {
    /// Whether this command belongs to the extended function rather than the
    /// fast status one — see [`EXTENDED`]
    pub fn is_extended(&self) -> bool {
        EXTENDED.contains(&self.key)
    }
}

// NOTE: table order is script wire format — the generated status script emits
// segments in this exact order, and it must match the Dart enum declaration
// order (`StatusCmdType` etc.) for byte-identical script generation.

/// Linux(App `StatusCmdType`)
pub const LINUX: &[CommandSpec] = &[
    CommandSpec { key: ECHO, cmd: "echo __linux" },
    CommandSpec {
        key: TIME,
        // The second line is what rates are taken over: hundredths, where the
        // first has whole seconds, and no jump when the clock is set.
        cmd: r#"date +%s; { read -r up _ < /proc/uptime; } 2>/dev/null && echo "$up" || true"#,
    },
    CommandSpec {
        key: NET,
        // `read` rather than `$(cat …)`, here and for the sensors: a process
        // for every interface, on every poll, is most of what this costs a
        // machine with a few dozen containers.
        cmd: r#"cat /proc/net/dev; echo __SBM_LINK_SPEED__; for d in /sys/class/net/*; do s=; { read -r s < "$d/speed"; } 2>/dev/null; [ -n "$s" ] && [ "$s" -gt 0 ] 2>/dev/null && printf '%s %s\n' "${d##*/}" "$s"; done || true"#,
    },
    CommandSpec {
        key: SYS,
        // Three keys, not one. `PRETTY_NAME` is prose written for a person and
        // is what the status page shows; `ID` is os-release's machine-readable
        // identifier used to select the distribution's mark. `ID_LIKE`
        // identifies the closest recognized base distribution for derivatives.
        //
        // Both files are read, in the order os-release specifies — a system
        // that has only `/usr/lib/os-release` is answered, and one where
        // `/etc/os-release` is the usual symlink to it just prints each key
        // twice, which the parser resolves by taking the first.
        //
        // The old `/etc/*-release` glob stays as the fallback for a remote
        // with no os-release at all (CentOS 6 and older, some appliances);
        // there it finds only a `PRETTY_NAME`, and the mark falls back to
        // matching the prose exactly as before.
        cmd: "cat /etc/os-release /usr/lib/os-release 2>/dev/null | grep -E '^(ID|ID_LIKE|PRETTY_NAME)=' || cat /etc/*-release 2>/dev/null | grep ^PRETTY_NAME; echo __SBM_UNAME__; uname -rm 2>/dev/null || true",
    },
    CommandSpec {
        key: CPU,
        // Each process's `utime + stime` and RSS out of `/proc/<pid>/stat`
        // (`PID TICKS RSS_PAGES COMMAND`): `ps -o pcpu` is a lifetime average,
        // and the current figure is two of these apart (`top_procs`). The
        // command is cut at the *last* `) `, since it may hold either. Each
        // file by `getline`: a process gone since the glob is skipped, where
        // gawk stops at an input file it cannot open.
        cmd: r#"grep cpu /proc/stat; echo __SBM_PROCS__ $(getconf PAGESIZE 2>/dev/null); awk 'BEGIN{for(i=1;i<ARGC;i++){if((getline s < ARGV[i])>0){o=index(s,"("); r=s; sub(/.*\) /,"",r); split(r,f," "); print substr(s,1,index(s," ")-1), f[12]+f[13], f[22], substr(s,o+1,length(s)-length(r)-o-2)} close(ARGV[i])}}' /proc/[0-9]*/stat 2>/dev/null || true"#,
    },
    CommandSpec { key: UPTIME, cmd: "uptime" },
    CommandSpec {
        key: CONN,
        // The sockets by state, as the kernel numbers them (`tcp_state_name`):
        // `ss` prints the names, takes several times as long, and is not on
        // OpenWrt or a minimal Alpine. Through `cat`, since mawk stops at a
        // file it cannot open and a kernel without IPv6 has no `tcp6`.
        cmd: "cat /proc/net/snmp; echo __SBM_TCP_STATES__; cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk '$4 ~ /^0[1-9A-F]$/ {c[$4]++} END {for (k in c) print k, c[k]}' || true",
    },
    CommandSpec {
        key: DISK,
        // Both, not one or the other: `lsblk` has the device tree and what is
        // not mounted, `df` what `lsblk` cannot see — NFS, SMB, every ZFS
        // dataset — and current numbers in a container (#1669); see
        // `linux::merge_disks`. `df -kT` for the filesystem type, tested by its
        // header rather than its exit status: GNU df exits 1 when any one mount
        // is unreadable and prints the rest anyway, while busybox may not have
        // `-T` at all.
        cmd: r#"lsblk --bytes --json --output FSTYPE,PATH,NAME,KNAME,MOUNTPOINT,FSSIZE,FSUSED,FSAVAIL,FSUSE%,UUID,TYPE,MODEL,SIZE,TRAN 2>/dev/null || lsblk --bytes --json --paths --output FSTYPE,NAME,KNAME,MOUNTPOINT,UUID,TYPE,MODEL,SIZE,TRAN 2>/dev/null; echo __SBM_DF__; d=$(df -kT 2>/dev/null); case "$d" in *Type*) printf '%s\n' "$d" ;; *) df -k ;; esac"#,
    },
    // `/proc/swaps` after the totals: each swap area on its own (#1829).
    CommandSpec { key: MEM, cmd: "grep -E 'Mem|Swap' /proc/meminfo; echo __SBM_SWAPS__; cat /proc/swaps 2>/dev/null" },
    // Quiet on purpose, unlike most of this table. The status function no
    // longer discards stderr — a command that could not run says so in its own
    // segment, and the page prints that where the reading would be (see
    // `unix_command`). A machine with no thermal zones leaves the glob
    // unexpanded, so the loop's reads fail and print nothing; that is not a
    // failure to read the temperature, it is a machine that has none, and the
    // page draws absence rather than an error.
    //
    // The hwmon half is where a CPU's own sensor lives on AMD (k10temp) and
    // some Intel (coretemp) — machines that may expose nothing but a static
    // `acpitz` zone (#1957). It keeps the same-named-device tradeoff the table
    // always had: two drives both called `nvme` leave one reading.
    //
    // Each sensor is read once: `TEMP_TYPE` prints the names and leaves the
    // comma-delimited values in `$_sbm_t` for `TEMP_VAL`, which the script runs
    // next in the same shell. Two passes read every sensor twice, some of them
    // milliseconds each, and one that answered only one of the passes left
    // lists that do not match. A sensor missing its name or its number is on
    // neither.
    CommandSpec {
        key: TEMP_TYPE,
        cmd: r#"_sbm_t=; for p in /sys/class/thermal/thermal_zone*/type /sys/class/hwmon/hwmon*/name; do case "$p" in */type) f=temp ;; *) f=temp1_input ;; esac; n=; t=; { read -r n < "$p"; read -r t < "${p%/*}/$f"; } 2>/dev/null; case "$t" in ''|*[!0-9.-]*) continue ;; esac; case "$n" in *[![:space:]]*) ;; *) continue ;; esac; printf '%s\n' "$n"; _sbm_t="${_sbm_t}${t},"; done"#,
    },
    CommandSpec {
        key: TEMP_VAL,
        cmd: r#"while [ -n "$_sbm_t" ]; do printf '%s\n' "${_sbm_t%%,*}"; _sbm_t="${_sbm_t#*,}"; done"#,
    },
    // `/etc/hostname` first: in a container it can be the machine's own name
    // where the kernel's is the container's. OpenWrt, Gentoo's OpenRC and
    // Termux have no such file, so then the kernel's (`uname -n`, in BusyBox
    // too — unlike `hostname`, which OpenWrt leaves out). `grep` rather than
    // `cat`: it fails on a blank file as well as a missing one, and ends its
    // output with a newline the file may lack (see `script::split_marker`).
    CommandSpec { key: HOST, cmd: "grep '[^[:space:]]' /etc/hostname 2>/dev/null || uname -n" },
    CommandSpec { key: DISKIO, cmd: "cat /proc/diskstats" },
    CommandSpec {
        key: CPU_BRAND,
        // `CPU implementer` and `CPU part` name an ARM core where `model name`
        // is absent (arm64) or the same for every kind (`ARMv8 Processor`);
        // `processor` tells one core's lines from the next. `cpu MHz` and
        // `scaling_cur_freq` expose live frequency with zero extra forks.
        cmd: r#"grep -E '^(processor|model name|cpu MHz|CPU implementer|CPU part)' /proc/cpuinfo; echo __SBM_FREQ__; cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || true"#,
    },
    CommandSpec {
        key: IP,
        // Three commands because the first is not everywhere: `ip` is iproute2
        // and Linux-only, `ifconfig` is missing from minimal containers, and
        // `hostname -I` is a last resort that prints addresses and nothing
        // else. `||` rather than `;` so a box with all three runs one.
        //
        // `scope global` drops loopback and link-local at the source. The
        // parser does not rely on it — it discards anything not public — but
        // asking for less output is free.
        cmd: "ip -o addr show scope global 2>/dev/null || ifconfig 2>/dev/null || hostname -I 2>/dev/null",
    },
    CommandSpec {
        key: MEM_HW,
        // Prefer direct sysfs SMBIOS bytes (no dmidecode binary required when
        // readable); fall back to dmidecode or passwordless `sudo -n dmidecode`
        // with sbin directories on PATH for non-root SSH sessions.
        cmd: r#"(PATH="$PATH:/usr/sbin:/sbin"; if [ -r /sys/firmware/dmi/tables/DMI ] && command -v base64 >/dev/null 2>&1 && b64=$(dd if=/sys/firmware/dmi/tables/DMI bs=1024 count=256 2>/dev/null | base64 2>/dev/null) && [ -n "$b64" ]; then printf '__SBM_DMI_B64__\n%s\n' "$b64"; else dmidecode -t 16,17 2>/dev/null || sudo -n dmidecode -t 16,17 2>/dev/null || true; fi)"#,
    },
];

/// BSD/macOS(App `BSDStatusCmdType`)
pub const BSD: &[CommandSpec] = &[
    CommandSpec { key: ECHO, cmd: "echo __bsd" },
    CommandSpec { key: TIME, cmd: "date +%s" },
    CommandSpec { key: NET, cmd: "netstat -ibn" },
    CommandSpec { key: SYS, cmd: "uname -or; echo __SBM_UNAME__; uname -rm 2>/dev/null || true" },
    // `-l` (single-shot sample count) is macOS-only; FreeBSD's top has no
    // such flag and instead needs `-b -d 1 -P` for a one-shot per-core batch
    // read. One SystemType::Bsd manifest entry must work on either real OS,
    // so branch at runtime on `uname`. macOS still gets only an aggregate
    // reading (no per-core breakdown without extra tooling), with the real
    // logical core count appended via `sysctl -n hw.ncpu` so the aggregate is
    // replicated across that many pseudo-cores (see bsd::parse_cpu); FreeBSD
    // gets genuine per-core lines from `top -P`.
    CommandSpec {
        key: CPU,
        cmd: r#"if [ "$(uname)" = "Darwin" ]; then top -l 1 | grep "CPU usage"; sysctl -n hw.ncpu; else top -b -d 1 -P | grep "^CPU"; fi; echo __SBM_PROCS__; ps -Arco pid=,pcpu=,pmem=,comm= 2>/dev/null | head -n 6 || true"#,
    },
    CommandSpec { key: UPTIME, cmd: "uptime" },
    // `mount` after a marker, for the filesystem type `df` does not print: it
    // is what tells the volumes of one APFS container, which all report the
    // container's numbers, from partitions that merely match (see
    // `bsd::parse_disk`). Same `(type, ...)` shape on macOS and FreeBSD.
    CommandSpec {
        key: DISK,
        cmd: r#"df -k; echo __SBM_MOUNTS__; mount 2>/dev/null"#,
    },
    // Darwin: vm_stat supplies page-level data so "used" can exclude
    // cache/inactive (top's PhysMem "used" counts cached files); parser
    // tolerates its absence. FreeBSD has neither `top -l` nor vm_stat, so
    // without the branch its memory section came back empty.
    CommandSpec {
        key: MEM,
        cmd: r#"if [ "$(uname)" = "Darwin" ]; then top -l 1 | grep PhysMem; vm_stat; else top -b -d 1 | grep "^Mem:"; fi"#,
    },
    CommandSpec { key: HOST, cmd: "hostname" },
    // Real logical core count appended (see the CPU command's comment) so
    // parse_cpu_brand can report it alongside the single global brand string
    // sysctl returns (BSD has no per-model breakdown the way Linux's
    // per-logical-CPU /proc/cpuinfo does)
    CommandSpec {
        key: CPU_BRAND,
        cmd: "sysctl -n machdep.cpu.brand_string; sysctl -n hw.ncpu; echo __SBM_FREQ__; sysctl -n hw.cpufrequency 2>/dev/null || true",
    },
    // No `ip` here: iproute2 is Linux-only, and `ifconfig` is the one command
    // both Darwin and FreeBSD have. Its output carries netmasks and MAC
    // addresses too, which the parser is written to discard.
    CommandSpec { key: IP, cmd: "ifconfig 2>/dev/null" },
    CommandSpec {
        key: MEM_HW,
        cmd: r#"(PATH="$PATH:/usr/sbin:/sbin:/usr/local/sbin"; if [ "$(uname)" = "Darwin" ]; then system_profiler SPMemoryDataType -json 2>/dev/null || true; else dmidecode -t 16,17 2>/dev/null || sudo -n dmidecode -t 16,17 2>/dev/null || true; fi)"#,
    },
];

/// Windows PowerShell(App `WindowsStatusCmdType`)
pub const WINDOWS: &[CommandSpec] = &[
    CommandSpec { key: ECHO, cmd: "echo __windows" },
    CommandSpec { key: TIME, cmd: "[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()" },
    CommandSpec {
        key: NET,
        cmd: r#"$s1 = @(Get-WmiObject Win32_PerfRawData_Tcpip_NetworkInterface | Select-Object Name, BytesReceivedPersec, BytesSentPersec, Timestamp_Sys100NS); Start-Sleep -Seconds 1; $s2 = @(Get-WmiObject Win32_PerfRawData_Tcpip_NetworkInterface | Select-Object Name, BytesReceivedPersec, BytesSentPersec, Timestamp_Sys100NS); @($s1, $s2) | ConvertTo-Json -Depth 5"#,
    },
    // `Get-ComputerInfo` emits progress records while it assembles the full
    // object. Through Windows OpenSSH those records can arrive as CLIXML on
    // stdout, so the status page displayed `<Objs Version="1.1.0.1" ...>` as
    // the operating system. The CIM property is the same value without the
    // progress stream.
    CommandSpec {
        key: SYS,
        cmd: "(Get-CimInstance Win32_OperatingSystem).Caption",
    },
    CommandSpec {
        key: CPU,
        cmd: r#"$cpus = @(Get-WmiObject -Class Win32_Processor | Select-Object Name, LoadPercentage, NumberOfCores, NumberOfLogicalProcessors)
if ($cpus.Count -eq 1) {
    $utility = try {
        (Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -Property PercentProcessorUtility -ErrorAction Stop).PercentProcessorUtility
    } catch {
        $null
    }
    $cpus[0] | Add-Member -NotePropertyName PercentProcessorUtility -NotePropertyValue $utility
}
$cpus | ConvertTo-Json"#,
    },
    CommandSpec {
        key: UPTIME,
        cmd: r#"$up = (Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime; if ($up.Days -gt 0) { "$($up.Days) days, $($up.Hours):$($up.Minutes.ToString('00'))" } else { "$($up.Hours):$($up.Minutes.ToString('00'))" }"#,
    },
    // From .NET: `netstat` writes the state in the system's language, and
    // `Measure-Object -Line` answers in `Lines`, its `Count` being always 1.
    CommandSpec {
        key: CONN,
        cmd: "@([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections() | Where-Object { $_.State -eq 'Established' }).Count",
    },
    CommandSpec {
        key: DISK,
        cmd: "Get-WmiObject -Class Win32_LogicalDisk | Select-Object DeviceID, Size, FreeSpace, FileSystem | ConvertTo-Json",
    },
    CommandSpec {
        key: MEM,
        cmd: "Get-WmiObject -Class Win32_OperatingSystem | Select-Object TotalVisibleMemorySize, FreePhysicalMemory | ConvertTo-Json",
    },
    CommandSpec {
        key: TEMP,
        cmd: r#"Get-CimInstance -ClassName MSAcpi_ThermalZoneTemperature -Namespace root/wmi -ErrorAction SilentlyContinue | Select-Object InstanceName, @{Name='Temperature';Expression={[math]::Round(($_.CurrentTemperature - 2732) / 10, 1)}} | ConvertTo-Json"#,
    },
    CommandSpec { key: HOST, cmd: r#"Write-Output $env:COMPUTERNAME"# },
    CommandSpec {
        key: DISKIO,
        // PerfRawData fields are cumulative despite their `Persec` names. A
        // single logical-disk sample therefore has the same semantics as
        // Linux `/proc/diskstats`, and its `C:` keys line up with the disk
        // usage command instead of requiring a physical-to-logical mapping.
        cmd: "Get-WmiObject Win32_PerfRawData_PerfDisk_LogicalDisk | Select-Object Name, DiskReadBytesPersec, DiskWriteBytesPersec | ConvertTo-Json",
    },
    CommandSpec { key: CPU_BRAND, cmd: "(Get-WmiObject -Class Win32_Processor).Name" },
    // `-ExpandProperty`, so what comes back is one address per line rather
    // than a table the parser would have to un-format.
    CommandSpec {
        key: IP,
        cmd: "Get-NetIPAddress | Select-Object -ExpandProperty IPAddress",
    },
    CommandSpec {
        key: MEM_HW,
        cmd: r#"@{slots=@(Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction SilentlyContinue | Where-Object { $_.Use -eq 3 -or $null -eq $_.Use } | ForEach-Object { $_.MemoryDevices });modules=@(Get-CimInstance Win32_PhysicalMemory -ErrorAction SilentlyContinue | Select-Object DeviceLocator,BankLabel,Manufacturer,PartNumber,Capacity,ConfiguredClockSpeed,Speed,SMBIOSMemoryType,MemoryType)} | ConvertTo-Json -Depth 3 -Compress"#,
    },
];

pub fn commands(system: crate::SystemType) -> &'static [CommandSpec] {
    match system {
        crate::SystemType::Linux => LINUX,
        crate::SystemType::Bsd => BSD,
        crate::SystemType::Windows => WINDOWS,
    }
}
