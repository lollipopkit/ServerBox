//! A script that outlives the request that started it.
//!
//! An agent ends a command of its `/exec` after a minute and answers with
//! nothing, so what may take longer is started in the background and asked
//! about ([`start_command`], [`poll_command`]): its output is in a file, its
//! exit status in another once it has ended. POSIX `sh`; a machine without one
//! starts nothing, and says so by not answering with [`find_run`]'s mark.
//!
//! Beside the app's bridge and not in `sbm_parser`: only the app asks an agent
//! like this, and the signed desk apps are built with that crate.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;

use sbm_parser::script::shell_quote_unix;
use sbm_parser::sudo::SudoEntry;

const STARTED: &str = "sbm-run-started:";
const STATE: &str = "sbm-run:";

/// The most output one [`poll_command`] answers with. As base64 it stays under
/// the smallest output an agent keeps (1 MiB).
const MAX_CHUNK: usize = 512 * 1024;

/// Starts the script on stdin, run the way [entry] says, and prints where its
/// files are ([`find_run`]). With [`SudoEntry::SudoPassword`] the password is
/// the first line of stdin; it goes on through a pipe alone.
///
/// It runs in a session of its own, or a process group where there is no
/// `setsid` (macOS), which [`stop_command`] ends as a whole. The folder is the
/// account's alone; what the script makes is as the account's umask has it.
/// Those a client never came back for go after a week.
pub fn start_command(entry: SudoEntry) -> String {
    let asks = entry == SudoEntry::SudoPassword;
    let read = if asks { "IFS= read -r pw || exit 1\n" } else { "" };
    let feed = if asks { r#"printf '%s\n' "$pw" | "# } else { "" };
    let stdin = if asks { "" } else { " </dev/null" };
    // For SudoPassword: pass `-k` so a cached sudo timestamp never causes sudo
    // to skip reading the password from stdin, AND wrap execution so `$d/script`
    // always gets `</dev/null` even under NOPASSWD rules.
    let run = match entry {
        SudoEntry::SudoPassword => {
            r#"env LC_ALL= LC_MESSAGES=C LANGUAGE= sudo -k -S -p '' sh -c 'exec sh "$1" </dev/null' _ "$d/script""#
                .to_owned()
        }
        _ => entry.wrap(r#"sh "$d/script""#),
    };
    // In the no-`setsid` fallback, only real `bash` safely assigns background
    // jobs their own process group via `set -m` without claiming a controlling
    // tty or SIGHUPing jobs on exit:
    // - dash/ash's `setjobctl` loops on `tcgetpgrp` + `SIGTTIN` and spins at
    //   100% CPU when invoked from a background process group with `SIGTTIN`
    //   ignored (e.g. under `cargo nextest` or non-foreground tty sessions).
    // - zsh aborts the script with `can't change option: -m` when there is no
    //   controlling tty, and SIGHUPs monitored jobs on shell exit when there is.
    // Probing `shopt -q` alongside `BASH_VERSION` prevents an inherited
    // `BASH_VERSION` env var from tricking dash/ash into enabling `set -m`.
    format!(
        r#"{read}m=$(umask)
umask 077
t=${{TMPDIR:-/tmp}}
case "$t" in /*) ;; *) t=/tmp ;; esac
find "$t" -maxdepth 1 -name 'sbm-run.*' -user "$(id -u)" -mtime +7 -exec rm -rf {{}} + 2>/dev/null
d=$(mktemp -d "$t/sbm-run.XXXXXX") || exit 1
cat > "$d/script" && : > "$d/out" || {{ rm -rf "$d"; exit 1; }}
cat > "$d/run" <<'RUN'
d=$1
umask "$2"
echo $$ > "$d/pid.new"
mv "$d/pid.new" "$d/pid"
{run} >>"$d/out" 2>&1
echo $? > "$d/exit.new"
mv "$d/exit.new" "$d/exit"
RUN
if command -v setsid >/dev/null 2>&1; then
  {feed}setsid sh "$d/run" "$d" "$m"{stdin} >/dev/null 2>&1 &
else
  if [ -n "${{BASH_VERSION:-}}" ] && shopt -q 2>/dev/null; then set -m; fi
  {feed}nohup sh "$d/run" "$d" "$m"{stdin} >/dev/null 2>&1 &
fi
bg=$!
(set -C; printf '%s\n' "$bg" > "$d/pid") 2>/dev/null || true
printf '{STARTED}%s\n' "$d""#
    )
}

/// The run [`start_command`] started, from what it printed. `None` when it
/// started none.
pub fn find_run(stdout: &str) -> Option<&str> {
    let dir = stdout.lines().find_map(|line| line.strip_prefix(STARTED))?.trim_end();
    (dir.starts_with('/') && dir.contains("/sbm-run.")).then_some(dir)
}

/// How a run is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RunState {
    Running,
    /// With its exit status.
    Ended(i32),
    /// It did not end by itself: killed, or the machine restarted.
    Lost,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunPoll {
    pub state: RunState,
    /// Its output from the offset asked for on. There may be more of it when
    /// this is [`MAX_CHUNK`] long, whatever the state.
    pub output: Vec<u8>,
}

impl RunPoll {
    /// Whether nothing is to be asked for anymore.
    pub fn is_last(&self) -> bool {
        self.state != RunState::Running && self.output.len() < MAX_CHUNK
    }
}

/// Asks about [run]: how it is, and its output after the first [offset] bytes.
/// The state is taken first, so that the output of one that ended is whole.
pub fn poll_command(run: &str, offset: u64) -> String {
    let d = shell_quote_unix(run);
    let from = offset.saturating_add(1);
    format!(
        r#"d={d}
same() {{
  kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/cmdline" ]; then
    c=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || cat "/proc/$1/cmdline" 2>/dev/null)
  elif command -v ps >/dev/null 2>&1; then
    c=$(ps -o args= -p "$1" 2>/dev/null)
  else
    return 0
  fi
  case "$c" in *"$d/run"*) return 0;; *) return 1;; esac
}}
if [ -f "$d/exit" ]; then s=$(cat "$d/exit")
elif [ ! -d "$d" ]; then s=lost
elif [ -f "$d/pid" ] && ! same "$(cat "$d/pid")" && [ ! -f "$d/exit" ]; then s=lost
else
  s=running
  touch "$d" 2>/dev/null || true
fi
printf '{STATE}%s\n' "$s"
[ ! -f "$d/out" ] || tail -c +{from} "$d/out" | head -c {MAX_CHUNK} | base64"#
    )
}

/// What [`poll_command`] printed. `None` when it did not get to answer.
pub fn read_poll(stdout: &str) -> Option<RunPoll> {
    let (head, body) = stdout.split_once('\n')?;
    let state = match head.strip_prefix(STATE)?.trim() {
        "running" => RunState::Running,
        "lost" => RunState::Lost,
        status => RunState::Ended(status.parse().ok()?),
    };
    let packed: String = body.split_ascii_whitespace().collect();
    Some(RunPoll { state, output: STANDARD.decode(packed).ok()? })
}

/// Ends all of [run], as far as it is still running, and removes its files.
/// [entry] is the one it was started with: what runs as root is not the
/// account's to signal.
/// No `--` before a group: dash and busybox take it for a pid. Where the shell
/// made no group (dash without `setsid`), each process is ended by itself.
pub fn stop_command(run: &str, entry: SudoEntry) -> String {
    let d = shell_quote_unix(run);
    let body = format!(
        r#"d={d}
same() {{
  kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/cmdline" ]; then
    c=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null || cat "/proc/$1/cmdline" 2>/dev/null)
  elif command -v ps >/dev/null 2>&1; then
    c=$(ps -o args= -p "$1" 2>/dev/null)
  else
    return 0
  fi
  case "$c" in *"$d/run"*) return 0;; *) return 1;; esac
}}
children() {{
  t=$1
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -P "$t" 2>/dev/null
  elif command -v ps >/dev/null 2>&1; then
    ps -eo pid=,ppid= 2>/dev/null | while read -r c pp; do [ "$pp" = "$t" ] && printf '%s\n' "$c"; done
  elif [ -d /proc ]; then
    for f in /proc/[0-9]*/stat; do
      [ -r "$f" ] || continue
      s=$(cat "$f" 2>/dev/null) || continue
      c=${{s%% *}}
      r=${{s##*) }}
      set -- $r
      [ "$2" = "$t" ] && printf '%s\n' "$c"
    done
  fi
}}
tree() {{ for c in $(children "$1"); do tree "$c"; done; printf '%s\n' "$1"; }}
if [ ! -f "$d/exit" ] && p=$(cat "$d/pid" 2>/dev/null) && [ -n "$p" ] && same "$p"; then
  if kill -TERM "-$p" 2>/dev/null; then
    n=0
    while kill -0 "-$p" 2>/dev/null && [ $n -lt 5 ]; do sleep 1; n=$((n + 1)); done
    kill -KILL "-$p" 2>/dev/null
  else
    pids=$(tree "$p")
    for q in $pids; do kill -TERM "$q" 2>/dev/null; done
    n=0
    while [ $n -lt 5 ]; do
      alive=0
      for q in $pids; do kill -0 "$q" 2>/dev/null && alive=1; done
      [ $alive -eq 0 ] && break
      sleep 1; n=$((n + 1))
    done
    [ $alive -eq 0 ] || for q in $pids; do kill -KILL "$q" 2>/dev/null; done
  fi
fi
rm -rf -- "$d""#
    );
    entry.wrap(&format!("sh -c {}", shell_quote_unix(&body)))
}

#[cfg(all(test, unix))]
mod tests {
    use std::io::Write;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use super::*;

    fn sh(command: &str, stdin: &str) -> String {
        sh_in(&std::env::var("PATH").unwrap(), command, stdin)
    }

    /// With [path] for the programs, `sh` included.
    fn sh_in(path: &str, command: &str, stdin: &str) -> String {
        let mut child = Command::new("sh")
            .args(["-c", command])
            .env("PATH", path)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(stdin.as_bytes()).unwrap();
        String::from_utf8(child.wait_with_output().unwrap().stdout).unwrap()
    }

    fn start(script: &str) -> String {
        let said = sh(&start_command(SudoEntry::Direct), script);
        find_run(&said).unwrap_or_else(|| panic!("{said}")).to_string()
    }

    fn poll(run: &str, offset: usize) -> RunPoll {
        read_poll(&sh(&poll_command(run, offset as u64), "")).unwrap()
    }

    /// Its state and whole output once it is no longer running.
    fn finish(run: &str) -> (RunState, Vec<u8>) {
        let end = Instant::now() + Duration::from_secs(20);
        let mut out = Vec::new();
        loop {
            assert!(Instant::now() < end, "{}", String::from_utf8_lossy(&out));
            let answer = poll(run, out.len());
            out.extend_from_slice(&answer.output);
            if answer.is_last() {
                return (answer.state, out);
            }
            if answer.output.is_empty() {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    }

    #[test]
    fn a_run_is_followed_to_its_end() {
        let run = start("echo 'one \"$HOME\"'\nprintf 'zwei ü' >&2; sleep 1\ncat; exit 3\n");
        // Started, and its output there before it has ended.
        assert_eq!(poll(&run, 0).state, RunState::Running);
        let (state, out) = finish(&run);
        assert_eq!((state, String::from_utf8(out).unwrap().as_str()), (RunState::Ended(3), "one \"$HOME\"\nzwei ü"));
        sh(&stop_command(&run, SudoEntry::Direct), "");
        assert!(!std::path::Path::new(&run).exists());
        assert_eq!(poll(&run, 0).state, RunState::Lost);
    }

    #[test]
    fn what_a_script_makes_has_the_accounts_permissions() {
        let said = sh(&format!("umask 022; {}", start_command(SudoEntry::Direct)), "umask; ls -ld \"$(dirname \"$0\")\" | cut -c1-10");
        let run = find_run(&said).unwrap_or_else(|| panic!("{said}"));
        // Its own files are still the account's alone.
        assert_eq!(finish(run), (RunState::Ended(0), b"0022\ndrwx------\n".to_vec()));
        sh(&stop_command(run, SudoEntry::Direct), "");
    }

    #[test]
    fn a_long_output_comes_in_parts() {
        let run = start("head -c 1200000 /dev/zero | tr '\\0' x; echo end");
        let (state, out) = finish(&run);
        assert_eq!((state, out.len()), (RunState::Ended(0), 1_200_004));
        assert!(out.ends_with(b"xend\n"));
        sh(&stop_command(&run, SudoEntry::Direct), "");
    }

    #[test]
    fn a_stopped_run_takes_what_it_started_along() {
        let run = start("sleep 60 & echo $!; sleep 60");
        let mut child = String::new();
        while child.trim().is_empty() {
            child = String::from_utf8(poll(&run, 0).output).unwrap();
        }
        let started = Instant::now();
        sh(&stop_command(&run, SudoEntry::Direct), "");
        assert!(started.elapsed() < Duration::from_secs(5));
        let alive = || sh(&format!("kill -0 {} 2>/dev/null && cat /proc/{0}/stat 2>/dev/null", child.trim()), "");
        // Gone, or waiting for whoever adopted it to notice.
        assert!(alive().is_empty() || alive().contains(") Z "), "{}", alive());
    }

    /// Each shell a machine may have for `sh`, with and without `setsid`.
    #[test]
    fn a_run_works_and_stops_in_any_sh() {
        let find = |name: &str| ["/bin", "/usr/bin"].iter().map(|d| format!("{d}/{name}")).find(|p| std::path::Path::new(p).exists());
        let tools = ["id", "find", "rm", "mktemp", "cat", "mv", "tail", "head", "base64", "sleep", "nohup", "pgrep", "ps", "tr", "touch"];
        for (i, (name, setsid)) in [("dash", true), ("bash", true), ("busybox", true), ("dash", false), ("bash", false), ("busybox", false)].into_iter().enumerate() {
            let Some(shell) = find(name) else { continue };
            let bin = tempfile::tempdir().unwrap();
            std::os::unix::fs::symlink(shell, bin.path().join("sh")).unwrap();
            for tool in tools.into_iter().chain(setsid.then_some("setsid")) {
                let Some(program) = find(tool) else { continue };
                std::os::unix::fs::symlink(program, bin.path().join(tool)).unwrap();
            }
            let sh = |command: &str, stdin: &str| sh_in(bin.path().to_str().unwrap(), command, stdin);
            let case = format!("{name}, setsid: {setsid}");

            // Found again by how long it sleeps.
            let sleep = format!("sleep {}{i}", std::process::id());
            let said = sh(&start_command(SudoEntry::Direct), &format!("echo started; ({sleep}; echo 1) | cat; echo not this"));
            let run = find_run(&said).unwrap_or_else(|| panic!("{case}: {said}"));
            let end = Instant::now() + Duration::from_secs(10);
            loop {
                let answer = read_poll(&sh(&poll_command(run, 0), "")).unwrap_or_else(|| panic!("{case}: no answer"));
                assert_eq!(answer.state, RunState::Running, "{case}");
                if answer.output == b"started\n" {
                    break;
                }
                assert!(Instant::now() < end, "{case}");
            }
            let started = Instant::now();
            sh(&stop_command(run, SudoEntry::Direct), "");
            assert!(started.elapsed() < Duration::from_secs(4), "{case}: {:?}", started.elapsed());
            assert!(!std::path::Path::new(run).exists(), "{case}");
            let left = self::sh("ps -eo args=", "");
            assert!(!left.lines().any(|args| args == sleep), "{case}: still running");
        }
    }

    /// Through a `sudo` that takes the password `pw` on stdin alone.
    #[test]
    fn a_password_reaches_sudo_and_nothing_else() {
        use std::os::unix::fs::PermissionsExt;
        let bin = tempfile::tempdir().unwrap();
        let sudo = bin.path().join("sudo");
        let log = bin.path().join("log");
        std::fs::write(
            &sudo,
            format!(
                "#!/bin/sh\necho \"$*\" >> '{}'\nwhile [ \"$1\" != sh ]; do [ \"$1\" = -S ] && asks=1; shift; done\n\
                 [ -z \"$asks\" ] || {{ IFS= read -r p; [ \"$p\" = pw ] || {{ echo refused >&2; exit 1; }}; }}\nexec \"$@\"\n",
                log.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&sudo, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = format!("{}:{}", bin.path().display(), std::env::var("PATH").unwrap());

        for (entry, password, expected) in [
            (SudoEntry::SudoPassword, "pw\n", (RunState::Ended(4), "ran\n")),
            (SudoEntry::SudoPassword, "wrong\n", (RunState::Ended(1), "refused\n")),
            (SudoEntry::SudoNoPassword, "", (RunState::Ended(4), "ran\n")),
        ] {
            let said = sh_in(&path, &start_command(entry), &format!("{password}cat; echo ran; exit 4"));
            let run = find_run(&said).unwrap_or_else(|| panic!("{said}"));
            let files = ["script", "run"].map(|f| std::fs::read_to_string(format!("{run}/{f}")).unwrap());
            assert!(files.iter().all(|f| !f.contains("pw") && !f.contains("wrong")), "{files:?}");
            let (state, out) = finish(run);
            assert_eq!((state, std::str::from_utf8(&out).unwrap()), expected);
            sh_in(&path, &stop_command(run, entry), if password.is_empty() { "" } else { "pw\n" });
            assert!(!std::path::Path::new(run).exists());
        }
        let asked = std::fs::read_to_string(log).unwrap();
        assert!(!asked.contains("pw") && !asked.contains("wrong"), "{asked}");
        assert!(asked.contains("-k"), "expected -k to bypass cached sudo timestamps: {asked}");

        // Even if sudo does NOT consume stdin (e.g. NOPASSWD or cached timestamp),
        // the script must see /dev/null and never receive the password on stdin.
        let nopass_bin = tempfile::tempdir().unwrap();
        let nopass_sudo = nopass_bin.path().join("sudo");
        std::fs::write(&nopass_sudo, "#!/bin/sh\nwhile [ \"$1\" != sh ]; do shift; done\nexec \"$@\"\n").unwrap();
        std::fs::set_permissions(&nopass_sudo, std::fs::Permissions::from_mode(0o755)).unwrap();
        let nopass_path = format!("{}:{}", nopass_bin.path().display(), std::env::var("PATH").unwrap());
        let said = sh_in(&nopass_path, &start_command(SudoEntry::SudoPassword), "secret-pw\ncat; echo done");
        let run = find_run(&said).unwrap_or_else(|| panic!("{said}"));
        let (state, out) = finish(run);
        assert_eq!((state, std::str::from_utf8(&out).unwrap()), (RunState::Ended(0), "done\n"));
        sh(&stop_command(run, SudoEntry::Direct), "");
    }

    #[test]
    fn a_run_that_was_killed_is_lost() {
        let run = start("echo hi; sleep 60");
        while poll(&run, 0).output.is_empty() {}
        sh(&format!("kill -KILL -$(cat {run}/pid)"), "");
        let (state, out) = finish(&run);
        assert_eq!((state, out.as_slice()), (RunState::Lost, b"hi\n".as_slice()));
        sh(&stop_command(&run, SudoEntry::Direct), "");
    }

    #[test]
    fn only_a_folder_of_its_own_is_a_run() {
        assert_eq!(find_run("motd\nsbm-run-started:/tmp/sbm-run.ab12\n"), Some("/tmp/sbm-run.ab12"));
        assert_eq!(find_run("sbm-run-started:\n"), None);
        assert_eq!(find_run("umask : The term 'umask' is not recognized"), None);
        assert_eq!(read_poll("sh: not found"), None);
    }

    #[test]
    fn reused_pid_is_reported_lost_and_left_untouched() {
        let mut bystander = Command::new("sleep").arg("60").spawn().unwrap();
        let dir = tempfile::Builder::new().prefix("sbm-run.").tempdir().unwrap();
        let run = dir.path().to_str().unwrap().to_owned();
        std::fs::write(dir.path().join("out"), b"").unwrap();
        std::fs::write(dir.path().join("pid"), format!("{}\n", bystander.id())).unwrap();

        assert_eq!(poll(&run, 0).state, RunState::Lost);
        sh(&stop_command(&run, SudoEntry::Direct), "");
        assert!(!std::path::Path::new(&run).exists());
        assert!(bystander.try_wait().unwrap().is_none(), "unrelated process must not be signalled");
        let _ = bystander.kill();
        let _ = bystander.wait();
    }

    /// Regression test: in a background process group attached to a real
    /// controlling tty with `SIGTTIN` ignored (even on headless CI without an
    /// inherited tty) and even with a spoofed `BASH_VERSION` env var, `dash`
    /// without `setsid` must not invoke `set -m` and spin on `tcgetpgrp`.
    #[test]
    fn dash_without_setsid_does_not_hang_in_background_pgrp() {
        use std::os::unix::process::CommandExt;

        let Some(dash) = ["/bin/dash", "/usr/bin/dash"].into_iter().find(|p| std::path::Path::new(p).exists()) else {
            return;
        };
        let tools = ["id", "find", "rm", "mktemp", "cat", "mv", "tail", "head", "base64", "sleep", "nohup", "pgrep", "ps", "tr", "touch"];
        let bin = tempfile::tempdir().unwrap();
        let tmp = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(dash, bin.path().join("sh")).unwrap();
        for tool in tools {
            if let Some(program) = ["/bin", "/usr/bin"].iter().map(|d| format!("{d}/{tool}")).find(|p| std::path::Path::new(p).exists()) {
                std::os::unix::fs::symlink(program, bin.path().join(tool)).unwrap();
            }
        }

        // Allocate a real PTY via standard POSIX libc APIs (no -lutil needed)
        // so the test exercises dash's `/dev/tty` `tcgetpgrp` loop even on
        // headless CI runners.
        struct FdGuard(libc::c_int);
        impl Drop for FdGuard {
            fn drop(&mut self) {
                if self.0 >= 0 {
                    unsafe { libc::close(self.0) };
                }
            }
        }
        let master = FdGuard(unsafe { libc::posix_openpt(libc::O_RDWR | libc::O_NOCTTY) });
        assert!(master.0 >= 0, "posix_openpt failed: {}", std::io::Error::last_os_error());
        assert_eq!(
            unsafe { libc::fcntl(master.0, libc::F_SETFD, libc::FD_CLOEXEC) },
            0,
            "fcntl(master, FD_CLOEXEC) failed: {}",
            std::io::Error::last_os_error()
        );
        assert_eq!(unsafe { libc::grantpt(master.0) }, 0, "grantpt failed: {}", std::io::Error::last_os_error());
        assert_eq!(unsafe { libc::unlockpt(master.0) }, 0, "unlockpt failed: {}", std::io::Error::last_os_error());
        let slave_name = unsafe { libc::ptsname(master.0) };
        assert!(!slave_name.is_null(), "ptsname failed: {}", std::io::Error::last_os_error());
        let slave = FdGuard(unsafe { libc::open(slave_name, libc::O_RDWR | libc::O_NOCTTY | libc::O_CLOEXEC) });
        assert!(slave.0 >= 0, "open(slave) failed: {}", std::io::Error::last_os_error());

        let input_path = tmp.path().join("input");
        std::fs::write(&input_path, b"echo ok").unwrap();
        let input_file = std::fs::File::open(&input_path).unwrap();

        let master_fd = master.0;
        let slave_fd = slave.0;
        let mut cmd = Command::new(bin.path().join("sh"));
        cmd.args(["-c", &start_command(SudoEntry::Direct)])
            .env("PATH", bin.path())
            .env("TMPDIR", tmp.path())
            .env("BASH_VERSION", "5.0-spoofed")
            .stdin(Stdio::from(input_file))
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        // SAFETY: Only async-signal-safe POSIX syscalls are used inside `pre_exec`.
        // The intermediate process becomes session leader & foreground pgrp of
        // `slave_fd`, then forks the actual `dash` child into a separate
        // background pgrp with `SIGTTIN` ignored — guaranteeing `tcgetpgrp != pgrp`.
        // Because stdin comes from a file rather than a pipe fed after `spawn()`,
        // `dash` completes and the intermediate leader exits before `spawn()`
        // waits for the internal CLOEXEC pipe to close.
        unsafe {
            cmd.pre_exec(move || {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if libc::ioctl(slave_fd, libc::TIOCSCTTY as _, 0 as libc::c_int) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                let pid = libc::fork();
                if pid < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                if pid > 0 {
                    // Close inherited stdio/master fds while keeping `slave_fd`
                    // open so the PTY stays alive and this session leader stays
                    // the foreground pgrp until `dash` exits (bounded to 8s so
                    // a regression cannot leak a spinning child).
                    libc::close(0);
                    libc::close(1);
                    libc::close(2);
                    libc::close(master_fd);
                    let mut status: libc::c_int = 0;
                    for _ in 0..160 {
                        let waited = libc::waitpid(pid, &mut status, libc::WNOHANG);
                        if waited == pid {
                            let code = if libc::WIFEXITED(status) { libc::WEXITSTATUS(status) } else { 128 };
                            libc::_exit(code);
                        }
                        if waited < 0 {
                            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                                continue;
                            }
                            libc::_exit(126);
                        }
                        let mut pfd = libc::pollfd { fd: -1, events: 0, revents: 0 };
                        libc::poll(&mut pfd, 0, 50);
                    }
                    libc::kill(-pid, libc::SIGKILL);
                    libc::kill(pid, libc::SIGKILL);
                    libc::waitpid(pid, &mut status, 0);
                    libc::_exit(124);
                }
                if libc::setpgid(0, 0) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                libc::signal(libc::SIGTTIN, libc::SIG_IGN);
                libc::close(master_fd);
                libc::close(slave_fd);
                Ok(())
            });
        }
        let child = cmd.spawn().unwrap();
        drop(slave);
        let output = child.wait_with_output().unwrap();
        drop(master);

        let said = String::from_utf8_lossy(&output.stdout);
        let err = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "dash start failed ({}): stdout={said:?} stderr={err:?}", output.status);
        let run = find_run(&said).unwrap_or_else(|| panic!("no run marker: stdout={said:?} stderr={err:?}"));
        assert_eq!(finish(run), (RunState::Ended(0), b"ok\n".to_vec()));
        sh(&stop_command(run, SudoEntry::Direct), "");
    }

    /// Regression test: without a controlling tty or `setsid`, `zsh` must not
    /// execute `set -m` (which aborts the script with `can't change option: -m`).
    #[test]
    fn zsh_without_tty_or_setsid_starts_and_stops() {
        use std::os::unix::process::CommandExt;

        let Some(zsh) = ["/bin/zsh", "/usr/bin/zsh"].into_iter().find(|p| std::path::Path::new(p).exists()) else {
            return;
        };
        let tools = ["id", "find", "rm", "mktemp", "cat", "mv", "tail", "head", "base64", "sleep", "nohup", "pgrep", "ps", "tr", "touch"];
        let bin = tempfile::tempdir().unwrap();
        let tmp = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(zsh, bin.path().join("sh")).unwrap();
        for tool in tools {
            if let Some(program) = ["/bin", "/usr/bin"].iter().map(|d| format!("{d}/{tool}")).find(|p| std::path::Path::new(p).exists()) {
                std::os::unix::fs::symlink(program, bin.path().join(tool)).unwrap();
            }
        }

        let mut cmd = Command::new(bin.path().join("sh"));
        cmd.args(["-c", &start_command(SudoEntry::Direct)])
            .env("PATH", bin.path())
            .env("TMPDIR", tmp.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        // SAFETY: `setsid` is async-signal-safe and detaches from any controlling tty.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = cmd.spawn().unwrap();
        child.stdin.take().unwrap().write_all(b"echo ok-zsh").unwrap();
        let output = child.wait_with_output().unwrap();
        let said = String::from_utf8_lossy(&output.stdout);
        let err = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "zsh start failed ({}): stdout={said:?} stderr={err:?}", output.status);
        let run = find_run(&said).unwrap_or_else(|| panic!("no run marker: stdout={said:?} stderr={err:?}"));
        assert_eq!(finish(run), (RunState::Ended(0), b"ok-zsh\n".to_vec()));
        sh(&stop_command(run, SudoEntry::Direct), "");
    }

    /// Regression test: without `setsid`, `pgrep`, or `bash` job control,
    /// `stop_command` still kills all descendant processes via `ps` / `/proc`.
    #[test]
    fn stop_kills_descendants_without_setsid_or_pgrep() {
        let Some(dash) = ["/bin/dash", "/usr/bin/dash"].into_iter().find(|p| std::path::Path::new(p).exists()) else {
            return;
        };
        let tools = ["id", "find", "rm", "mktemp", "cat", "mv", "tail", "head", "base64", "sleep", "nohup", "ps", "tr", "touch"];
        let bin = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(dash, bin.path().join("sh")).unwrap();
        for tool in tools {
            if let Some(program) = ["/bin", "/usr/bin"].iter().map(|d| format!("{d}/{tool}")).find(|p| std::path::Path::new(p).exists()) {
                std::os::unix::fs::symlink(program, bin.path().join(tool)).unwrap();
            }
        }
        let sh = |command: &str, stdin: &str| sh_in(bin.path().to_str().unwrap(), command, stdin);

        let sleep = format!("sleep {}99", std::process::id());
        let script = format!("({{ {sleep} & pid=$!; echo \"started:$pid\"; wait \"$pid\"; echo 1; }}) | cat");
        let said = sh(&start_command(SudoEntry::Direct), &script);
        let run = find_run(&said).unwrap_or_else(|| panic!("{said}"));
        let end = Instant::now() + Duration::from_secs(10);
        let sleep_pid: String = loop {
            let answer = read_poll(&sh(&poll_command(run, 0), "")).unwrap_or_else(|| panic!("no answer"));
            assert_eq!(answer.state, RunState::Running);
            let out = String::from_utf8_lossy(&answer.output);
            if let Some((line, _)) = out.split_once('\n') {
                if let Some(pid) = line.trim().strip_prefix("started:") {
                    if !pid.is_empty() && pid.chars().all(|c| c.is_ascii_digit()) {
                        break pid.to_string();
                    }
                }
            }
            assert!(Instant::now() < end, "timed out waiting for descendant pid; output={out:?}");
            std::thread::sleep(Duration::from_millis(20));
        };
        // Wait until the descendant `sleep` has actually exec'd before calling Stop.
        while !self::sh(&format!("ps -o args= -p {sleep_pid}"), "").lines().any(|args| args.trim() == sleep) {
            assert!(Instant::now() < end, "descendant pid {sleep_pid} never exec'd `{sleep}`");
            std::thread::sleep(Duration::from_millis(20));
        }
        let started = Instant::now();
        sh(&stop_command(run, SudoEntry::Direct), "");
        assert!(started.elapsed() < Duration::from_secs(4), "{:?}", started.elapsed());
        assert!(!std::path::Path::new(run).exists());
        let left_pid = self::sh(&format!("ps -o args= -p {sleep_pid}"), "");
        assert!(!left_pid.lines().any(|args| args.trim() == sleep), "descendant pid {sleep_pid} still running without pgrep");
        let left = self::sh("ps -eo args=", "");
        assert!(!left.lines().any(|args| args.trim() == sleep), "descendant still running without pgrep");
    }

    #[test]
    fn relative_tmpdir_still_starts_with_an_absolute_run_path() {
        let mut child = Command::new("sh")
            .args(["-c", &start_command(SudoEntry::Direct)])
            .env("TMPDIR", "relative-tmp")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"echo ok").unwrap();
        let said = String::from_utf8(child.wait_with_output().unwrap().stdout).unwrap();
        let run = find_run(&said).unwrap_or_else(|| panic!("{said}"));
        assert!(run.starts_with('/'), "{run}");
        assert_eq!(finish(run), (RunState::Ended(0), b"ok\n".to_vec()));
        sh(&stop_command(run, SudoEntry::Direct), "");
    }
}
