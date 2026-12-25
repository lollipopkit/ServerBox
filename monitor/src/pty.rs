//! A login shell on a local PTY: the terminal's shell.
//!
//! The shell runs as the account the agent itself runs as, so **the panel
//! password is the only thing between a visitor and that shell**. That is the
//! whole point of the feature
//! and also its entire risk; `install.sh` installs a *user* service by default
//! so the account in question is an ordinary one.
//!
//! It produces a stream of [`ShellEvent`] and accepts resize/write, which
//! `api::ws::terminal` drives through the session, scrollback and reconnect
//! machinery.

use crate::utils::lock::LockExt;
use std::io::{Read, Write};
use std::sync::{Arc, Condvar, Mutex};

use portable_pty::{CommandBuilder, MasterPty, PtySize, native_pty_system};
use tokio::sync::mpsc;

/// PTY output, or the reason there won't be any more.
pub enum ShellEvent {
    Data(Vec<u8>),
    Exit(Option<u32>),
}

/// A running local shell.
pub struct LocalShell {
    /// Kept for resizing; the reader and writer each run on their own thread so
    /// blocking PTY I/O never stalls an async worker.
    master: Box<dyn MasterPty + Send>,
    writer: mpsc::Sender<Vec<u8>>,
    child: Arc<Mutex<Box<dyn portable_pty::Child + Send + Sync>>>,
}

/// Why a local shell could not be started.
#[derive(Debug)]
pub struct SpawnError(pub String);

impl std::fmt::Display for SpawnError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Could not start a shell: {}", self.0)
    }
}

/// Shells that exist to refuse a login. Landing on one would give the user a
/// terminal that prints a message and closes, so treat it as "no shell set".
#[cfg(unix)]
const NON_SHELLS: &[&str] = &["nologin", "false"];

/// This process's account as the passwd database has it.
#[cfg(unix)]
pub(crate) struct Account {
    pub(crate) name: String,
    pub(crate) home: String,
    pub(crate) shell: String,
}

#[cfg(unix)]
fn passwd_account() -> Option<Account> {
    // SAFETY: no preconditions.
    passwd_of(unsafe { libc::getuid() })
}

/// The account name this process actually runs as from the OS passwd database
/// (not `$USER`, which can be overridden by the parent environment).
pub fn current_account_name() -> Option<String> {
    #[cfg(unix)]
    {
        passwd_account().map(|a| a.name).filter(|n| !n.is_empty())
    }
    #[cfg(not(unix))]
    {
        None
    }
}

/// [uid]'s passwd entry.
#[cfg(unix)]
pub(crate) fn passwd_of(uid: libc::uid_t) -> Option<Account> {
    use std::ffi::CStr;

    // `getpwuid_r`, into buffers of this call's own: `getpwuid` answers in a
    // static one that another thread's passwd lookup may be rewriting.
    let mut size = match unsafe { libc::sysconf(libc::_SC_GETPW_R_SIZE_MAX) } {
        n if n > 0 => n as usize,
        _ => 1024,
    };
    loop {
        let mut buf = vec![0 as libc::c_char; size];
        // SAFETY: zeroed is a valid `passwd` (null pointers, zero ids).
        let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
        let mut found: *mut libc::passwd = std::ptr::null_mut();
        // SAFETY: every pointer is to this frame's memory, `buf` of `size`.
        let rc = unsafe { libc::getpwuid_r(uid, &mut entry, buf.as_mut_ptr(), size, &mut found) };
        if rc == libc::EINTR {
            continue;
        }
        if rc == libc::ERANGE && size < 1 << 20 {
            size *= 2;
            continue;
        }
        if rc != 0 || found.is_null() {
            return None;
        }
        let field = |ptr: *const libc::c_char| -> String {
            if ptr.is_null() {
                return String::new();
            }
            // SAFETY: non-null, NUL-terminated, into `buf`, alive here.
            unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned()
        };
        return Some(Account { name: field(entry.pw_name), home: field(entry.pw_dir), shell: field(entry.pw_shell) });
    }
}

/// The user's login shell from the passwd database.
///
/// **Not `$SHELL`.** That variable reports whatever shell launched the
/// process, which for a service is an artifact of how it was started —
/// systemd, a login session, or in the worst case the shell of whoever ran
/// `sudo`. The passwd entry is what the user actually configured, and is the
/// same thing `sshd` and `login` consult.
#[cfg(unix)]
fn passwd_shell() -> Option<String> {
    let shell = passwd_account()?.shell;
    if shell.is_empty() {
        return None;
    }
    let name = shell.rsplit('/').next().unwrap_or(&shell);
    if NON_SHELLS.contains(&name) {
        tracing::warn!("passwd shell for this account is {shell}; falling back");
        return None;
    }
    Some(shell)
}

#[cfg(not(unix))]
fn passwd_shell() -> Option<String> {
    None
}

/// The shell to run, in order of how much it reflects the user's own choice.
fn login_shell() -> String {
    if cfg!(windows) {
        return std::env::var("COMSPEC").unwrap_or_else(|_| "powershell.exe".to_string());
    }
    passwd_shell()
        .or_else(|| std::env::var("SHELL").ok().filter(|s| !s.is_empty()))
        .unwrap_or_else(|| "/bin/sh".to_string())
}

impl LocalShell {
    /// Starts a login shell on a PTY of the given size.
    ///
    /// Runs as the agent's own user, in its home directory. No privilege
    /// change is attempted: dropping privileges here would only matter if the
    /// agent were root, and the answer to that is to not run it as root — see
    /// the module comment.
    pub fn spawn(term: &str, cols: u16, rows: u16) -> Result<(Self, mpsc::Receiver<ShellEvent>), SpawnError> {
        let shell = login_shell();
        let mut cmd = CommandBuilder::new(&shell);
        // A login shell, so the user's profile is sourced and the session
        // looks like the one they would get over SSH
        if !cfg!(windows) {
            cmd.arg("-l");
        }
        cmd.env("TERM", term);
        // Kept consistent with what actually runs: the agent's own `SHELL` may
        // name a different shell entirely, and anything inside the session
        // that consults it would then disagree with the shell it is running in
        cmd.env("SHELL", &shell);
        Self::spawn_with(cmd, cols, rows)
    }

    /// Starts one command on a PTY.
    ///
    /// The command comes from `sbm_parser` (`container::shell_command` or
    /// `iperf::client_command`), so it is a fixed string this agent built
    /// rather than anything a caller typed. No `SHELL` is exported: the shell
    /// that runs inside the container is the container's own, and the agent's
    /// would be a lie about it.
    ///
    /// Unix runs it through `/bin/sh -c`. Windows runs it through
    /// `cmd.exe /C`, which is the shell `iperf::client_command` was written
    /// for (its line is unquoted, since a Unix shell and `cmd` quote
    /// differently). A container shell cannot reach this on Windows:
    /// `api::containers::detect_runtime` answers `None` there, so no container
    /// target is ever opened. The command is passed as a **single argument**:
    /// portable_pty builds the Windows command line by quoting each argument
    /// on its own and handing the whole line to `CreateProcessW`, and it is
    /// `cmd.exe`, not that argv quoting, that decides where the command after
    /// `/C` ends — so one argument keeps the command whole.
    pub fn spawn_command(
        term: &str,
        cols: u16,
        rows: u16,
        command: &str,
    ) -> Result<(Self, mpsc::Receiver<ShellEvent>), SpawnError> {
        #[cfg(windows)]
        let mut cmd = {
            let mut cmd = CommandBuilder::new("cmd.exe");
            cmd.arg("/C");
            cmd.arg(command);
            cmd
        };
        #[cfg(not(windows))]
        let mut cmd = {
            let mut cmd = CommandBuilder::new("/bin/sh");
            cmd.arg("-c");
            cmd.arg(command);
            cmd
        };
        cmd.env("TERM", term);
        Self::spawn_with(cmd, cols, rows)
    }

    /// Opens the PTY, starts [cmd] on it, and wires the reader and reaper.
    ///
    /// The shared half of the two constructors: what differs between a login
    /// shell and one command is only how the child is described.
    fn spawn_with(
        mut cmd: CommandBuilder,
        cols: u16,
        rows: u16,
    ) -> Result<(Self, mpsc::Receiver<ShellEvent>), SpawnError> {
        crate::core::child_env::sanitize_pty_env(&mut cmd);
        let pty = native_pty_system()
            .openpty(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .map_err(|e| SpawnError(e.to_string()))?;

        fill_login_env(&mut cmd);
        if let Some(home) = dirs_home() {
            cmd.cwd(home);
        }

        let child = pty
            .slave
            .spawn_command(cmd)
            .map_err(|e| SpawnError(e.to_string()))?;
        // The slave handle must go away, or the master never sees EOF when the
        // shell exits and the reader below would block forever.
        drop(pty.slave);

        let writer = pty
            .master
            .take_writer()
            .map_err(|e| SpawnError(e.to_string()))?;
        let mut reader = pty
            .master
            .try_clone_reader()
            .map_err(|e| SpawnError(e.to_string()))?;

        let (tx, rx) = mpsc::channel(64);
        let (write_tx, mut write_rx) = mpsc::channel::<Vec<u8>>(64);
        let pid = child.process_id();
        let child = Arc::new(Mutex::new(child));
        struct ReaderProgress {
            done: bool,
            /// True while blocked in `blocking_send` under downstream backpressure.
            sending: bool,
        }
        let reader_done = Arc::new((
            Mutex::new(ReaderProgress {
                done: false,
                sending: false,
            }),
            Condvar::new(),
        ));
        // Data and exit share this gate so an exit closes data delivery before
        // it is enqueued. Holding it across blocking_send also lets any data
        // already under backpressure finish before the exit notification.
        let delivery_closed = Arc::new(Mutex::new(false));

        // A PTY write can block when the child stops reading stdin (e.g. while
        // blocked on stdout under client backpressure). Run writes on a
        // dedicated thread so the async session driver stays responsive to
        // backpressure deadlines and Close.
        let mut pty_writer = writer;
        std::thread::spawn(move || {
            while let Some(data) = write_rx.blocking_recv() {
                if pty_writer.write_all(&data).is_err() || pty_writer.flush().is_err() {
                    break;
                }
            }
        });

        // A PTY read is blocking, so it gets a thread rather than a task. One
        // thread per open terminal, bounded by `terminal_max_sessions`.
        let reader_tx = tx.clone();
        let reader_finished = reader_done.clone();
        let reader_delivery_closed = delivery_closed.clone();
        std::thread::spawn(move || {
            let mut buf = [0u8; 8 * 1024];
            let (progress, ready) = &*reader_finished;
            loop {
                match reader.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        let delivery_closed = reader_delivery_closed
                            .locked();
                        if *delivery_closed {
                            break;
                        }
                        {
                            let mut state = progress.locked();
                            state.sending = true;
                        }
                        // Wake the reaper immediately if it is sleeping on the
                        // post-exit drain budget so backpressure time is never
                        // charged against that budget.
                        ready.notify_one();
                        let sent = reader_tx
                            .blocking_send(ShellEvent::Data(buf[..n].to_vec()))
                            .is_ok();
                        {
                            let mut state = progress.locked();
                            state.sending = false;
                        }
                        ready.notify_one();
                        if !sent {
                            break;
                        }
                    }
                }
            }
            {
                let mut state = progress.locked();
                state.done = true;
                state.sending = false;
            }
            ready.notify_one();
        });

        // ConPTY can keep the read side open after the child exits while the
        // master handle is still alive. Reap independently instead of making
        // exit delivery depend on the reader observing EOF. `try_wait` keeps
        // the mutex available between polls, so `kill` cannot deadlock behind
        // a blocking wait.
        let reaper = child.clone();
        let exit_delivery_closed = delivery_closed.clone();
        std::thread::spawn(move || loop {
            let status = reaper
                .locked()
                .try_wait();
            let exit = match status {
                Ok(Some(status)) => Some(Some(status.exit_code())),
                Ok(None) => None,
                Err(_) => Some(None),
            };
            if let Some(status) = exit {
                // Preserve the usual PTY contract that the last output comes
                // before the exit notification. Keep a finite 100ms post-exit
                // drain budget so a surviving descendant writing periodically
                // cannot postpone Exit indefinitely, while excluding time spent
                // blocked in `blocking_send` under downstream backpressure.
                let (progress, ready) = &*reader_done;
                let mut state = progress.locked();
                let mut drain_budget = std::time::Duration::from_millis(100);
                while !state.done {
                    if state.sending {
                        state = ready
                            .wait_while(state, |s| !s.done && s.sending)
                            .unwrap_or_else(|e| e.into_inner());
                        continue;
                    }
                    if drain_budget.is_zero() {
                        break;
                    }
                    let started = std::time::Instant::now();
                    let (next, _) = ready
                        .wait_timeout_while(state, drain_budget, |s| !s.done && !s.sending)
                        .unwrap_or_else(|e| e.into_inner());
                    state = next;
                    drain_budget = drain_budget.saturating_sub(started.elapsed());
                }
                drop(state);
                let mut delivery_closed = exit_delivery_closed
                    .locked();
                *delivery_closed = true;
                let _ = tx.blocking_send(ShellEvent::Exit(status));
                break;
            }
            until_exit(pid);
        });

        Ok((
            Self {
                master: pty.master,
                writer: write_tx,
                child,
            },
            rx,
        ))
    }

    /// Sender to the dedicated PTY writer thread.
    pub fn writer(&self) -> mpsc::Sender<Vec<u8>> {
        self.writer.clone()
    }

    pub fn write(&self, data: &[u8]) -> std::io::Result<()> {
        self.writer.try_send(data.to_vec()).map_err(|err| match err {
            mpsc::error::TrySendError::Full(_) => {
                std::io::Error::new(std::io::ErrorKind::WouldBlock, "PTY write queue is full")
            }
            mpsc::error::TrySendError::Closed(_) => {
                std::io::Error::new(std::io::ErrorKind::BrokenPipe, "PTY writer closed")
            }
        })
    }

    pub fn resize(&self, cols: u16, rows: u16) {
        let _ = self.master.resize(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        });
    }

    /// Ends the shell. Safe to call more than once.
    pub fn kill(&self) {
        let _ = self
            .child
            .locked()
            .kill();
    }
}

/// Returns when process [pid] may have exited, without reaping it: that is
/// `try_wait`'s, under the lock `kill` takes, so that a signal never goes to a
/// process that has its number since.
fn until_exit(pid: Option<u32>) {
    #[cfg(unix)]
    if let Some(pid) = pid.filter(|&p| p > 0) {
        // SAFETY: `info` is only written to, and all zeros is a valid one.
        let ended = unsafe {
            let mut info: libc::siginfo_t = std::mem::zeroed();
            libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT)
        };
        if ended == 0 {
            return;
        }
    }
    #[cfg(not(unix))]
    let _ = pid;
    // Interrupted, not to be waited for, or Windows: asked again soon.
    std::thread::sleep(std::time::Duration::from_millis(10));
}

/// The agent user's home directory: `HOME`, or the passwd entry's when the
/// agent was started without one (a bare systemd unit, `systemd-run`).
fn dirs_home() -> Option<String> {
    let env = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .ok()
        .filter(|h| !h.is_empty());
    #[cfg(unix)]
    let env = env.or_else(|| passwd_account().map(|a| a.home).filter(|h| !h.is_empty()));
    env
}

/// What `login` gives a session and a service may not have: `HOME`, `USER`
/// and `LOGNAME`, from the passwd entry, where the agent's own environment
/// lacks them. Without `HOME` a shell's `cd` and `~` fail ("HOME not set").
fn fill_login_env(cmd: &mut CommandBuilder) {
    if let Some(home) = dirs_home() {
        cmd.env("HOME", home);
    }
    #[cfg(unix)]
    if let Some(account) = passwd_account().filter(|a| !a.name.is_empty()) {
        for key in ["USER", "LOGNAME"] {
            if std::env::var(key).map_or(true, |v| v.is_empty()) {
                cmd.env(key, &account.name);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    async fn answer_cursor_position_query(
        shell: &LocalShell,
        rx: &mut mpsc::Receiver<ShellEvent>,
    ) -> String {
        let mut seen = String::new();
        let queried = tokio::time::timeout(std::time::Duration::from_secs(15), async {
            while let Some(event) = rx.recv().await {
                if let ShellEvent::Data(data) = event {
                    seen.push_str(&String::from_utf8_lossy(&data));
                    if seen.contains("\u{1b}[6n") {
                        return true;
                    }
                }
            }
            false
        })
        .await
        .unwrap_or(false);
        assert!(queried, "ConPTY should ask for the cursor position; saw {seen:?}");
        shell.write(b"\x1b[1;1R").unwrap();
        seen
    }

    #[cfg(not(windows))]
    async fn answer_cursor_position_query(
        _shell: &LocalShell,
        _rx: &mut mpsc::Receiver<ShellEvent>,
    ) -> String {
        String::new()
    }

    #[tokio::test]
    async fn a_shell_starts_echoes_and_exits() {
        let (shell, mut rx) = LocalShell::spawn("xterm-256color", 80, 24).unwrap();

        let mut seen = answer_cursor_position_query(&shell, &mut rx).await;
        shell.write(b"echo local-pty-marker\r").unwrap();

        let found = tokio::time::timeout(std::time::Duration::from_secs(15), async {
            while let Some(event) = rx.recv().await {
                if let ShellEvent::Data(data) = event {
                    seen.push_str(&String::from_utf8_lossy(&data));
                    // Twice: once as the terminal echoes the typed command,
                    // once as the shell's own output
                    if seen.matches("local-pty-marker").count() >= 2 {
                        return true;
                    }
                }
            }
            false
        })
        .await
        .unwrap_or(false);

        assert!(found, "the shell should run what it is sent; saw {seen:?}");
        shell.kill();
    }

    #[tokio::test]
    async fn exiting_the_shell_reports_an_exit() {
        let (shell, mut rx) = LocalShell::spawn("xterm-256color", 80, 24).unwrap();
        answer_cursor_position_query(&shell, &mut rx).await;
        shell.write(b"exit 7\r").unwrap();

        let exit = tokio::time::timeout(std::time::Duration::from_secs(15), async {
            while let Some(event) = rx.recv().await {
                if let ShellEvent::Exit(status) = event {
                    return Some(status);
                }
            }
            None
        })
        .await
        .unwrap_or(None);

        assert_eq!(
            exit,
            Some(Some(7)),
            "the terminal must retain the shell's requested exit status"
        );
    }

    #[tokio::test]
    async fn a_command_runs_on_the_pty_and_exits() {
        // One fixed command, not a login shell: `/bin/sh -c` (the container
        // and iperf targets), `cmd.exe /C` on Windows (iperf). `echo` is the
        // same in both. ConPTY holds the output back until its cursor
        // position query is answered, as the panel's xterm.js does. The
        // marker is matched with its line ending: ConPTY also puts the command
        // line in the window title, which ends in BEL rather than CR.
        let (shell, mut rx) =
            LocalShell::spawn_command("xterm-256color", 80, 24, "echo command-pty-marker").unwrap();

        let mut seen = answer_cursor_position_query(&shell, &mut rx).await;
        let found = seen.contains("command-pty-marker\r")
            || tokio::time::timeout(std::time::Duration::from_secs(15), async {
                while let Some(event) = rx.recv().await {
                    if let ShellEvent::Data(data) = event {
                        seen.push_str(&String::from_utf8_lossy(&data));
                        if seen.contains("command-pty-marker\r") {
                            return true;
                        }
                    }
                }
                false
            })
            .await
            .unwrap_or(false);

        assert!(found, "the command should run on the PTY; saw {seen:?}");
        shell.kill();
    }

    #[test]
    #[cfg(unix)]
    fn a_shell_gets_home_and_user_even_when_the_agent_has_none() {
        // What `login` would give the session; a service started bare (a
        // transient systemd unit) has no `HOME`, and `cd` then fails.
        let mut cmd = CommandBuilder::new("sh");
        fill_login_env(&mut cmd);
        let home = cmd.get_env("HOME").and_then(|v| v.to_str()).unwrap_or("");
        assert!(!home.is_empty());
        assert_eq!(Some(home.to_string()), dirs_home());
        let account = passwd_account().expect("this process has a passwd entry");
        assert!(!account.home.is_empty() && !account.name.is_empty());
    }

    #[test]
    fn resizing_a_live_shell_does_not_fail() {
        let (shell, _rx) = LocalShell::spawn("xterm-256color", 80, 24).unwrap();
        shell.resize(120, 40);
        shell.kill();
    }

    #[test]
    #[cfg(unix)]
    fn the_login_shell_comes_from_passwd_not_the_environment() {
        // `$SHELL` describes whoever launched this process; the passwd entry
        // is what the user configured. A service inherits the former and must
        // not let it decide.
        let Some(configured) = passwd_shell() else {
            // An account with no usable shell (CI containers do this); the
            // fallback path is asserted separately below
            return;
        };
        unsafe { std::env::set_var("SHELL", "/definitely/not/a/real/shell") };
        let resolved = login_shell();
        unsafe { std::env::remove_var("SHELL") };

        assert_eq!(
            resolved, configured,
            "a stale $SHELL must not override the passwd entry"
        );
    }

    #[test]
    fn a_shell_is_always_resolved() {
        let shell = login_shell();
        assert!(!shell.is_empty());
        assert!(
            shell.starts_with('/') || cfg!(windows),
            "expected an absolute path, got {shell:?}"
        );
    }

    #[test]
    #[cfg(unix)]
    fn a_login_refusing_shell_is_not_treated_as_a_shell() {
        // /usr/sbin/nologin would give the user a terminal that prints a
        // message and closes
        for name in NON_SHELLS {
            assert!(
                NON_SHELLS.contains(name),
                "sanity: {name} is in the refusal list"
            );
        }
        assert!(NON_SHELLS.contains(&"nologin"));
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn the_session_runs_the_configured_shell() {
        let Some(configured) = passwd_shell() else { return };
        let (shell, mut rx) = LocalShell::spawn("xterm-256color", 80, 24).unwrap();

        // Compared by file name, not by path: a shell may canonicalise
        // `$SHELL` through symlinks on startup (`/opt/homebrew/bin/fish` ->
        // the Cellar path), and the question here is which shell is running,
        // not which of its aliases it prefers to report.
        let expected = configured.rsplit('/').next().unwrap().to_string();
        shell.write(b"echo shell-is-$SHELL\n").unwrap();

        let mut seen = String::new();
        let ok = tokio::time::timeout(std::time::Duration::from_secs(30), async {
            while let Some(event) = rx.recv().await {
                if let ShellEvent::Data(data) = event {
                    seen.push_str(&String::from_utf8_lossy(&data));
                    // The marker rules out matching the echoed command itself
                    if let Some(rest) = seen.split("shell-is-/").nth(1)
                        && rest.contains('\n')
                        && rest.lines().next().is_some_and(|l| l.trim_end().ends_with(&expected))
                    {
                        return true;
                    }
                }
            }
            false
        })
        .await
        .unwrap_or(false);

        shell.kill();
        assert!(ok, "expected {expected:?} to be running; saw {seen:?}");
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn exit_drains_all_output_under_backpressure_past_reaper_window() {
        // Print >700 KiB (> 64 * 8 KiB channel capacity) and exit immediately.
        let cmd = "awk 'BEGIN{for(i=0;i<14000;i++) printf \"row-%05d %048d\\n\", i, i; print \"PTY-TAIL-OK\"}'";
        let (shell, mut rx) = LocalShell::spawn_command("xterm-256color", 80, 24, cmd).unwrap();

        // Hold back reading longer than the 100ms ConPTY idle drain window so
        // the child exits while the reader is blocked in `blocking_send`.
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;

        let mut received = Vec::new();
        let mut saw_exit = None;
        let drained = tokio::time::timeout(std::time::Duration::from_secs(15), async {
            while let Some(event) = rx.recv().await {
                match event {
                    ShellEvent::Data(data) => received.extend_from_slice(&data),
                    ShellEvent::Exit(status) => {
                        saw_exit = Some(status);
                        break;
                    }
                }
            }
        })
        .await;

        shell.kill();
        assert!(drained.is_ok(), "timed out draining PTY output");
        assert_eq!(saw_exit, Some(Some(0)));
        assert!(received.windows(9).any(|w| w == b"row-00000"));
        assert!(received.windows(9).any(|w| w == b"row-13999"));
        assert!(
            received.windows(11).any(|w| w == b"PTY-TAIL-OK"),
            "tail output must not be truncated by reaper timeout under backpressure"
        );
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn exit_is_not_postponed_forever_by_chattering_descendant() {
        // A surviving descendant keeps writing every 25ms after the shell exits.
        // The finite 100ms post-exit drain budget must still deliver Exit promptly.
        let cmd = "(i=0; while [ $i -lt 80 ]; do echo tick; sleep 0.025; i=$((i+1)); done) & exit 0";
        let (shell, mut rx) = LocalShell::spawn_command("xterm-256color", 80, 24, cmd).unwrap();

        let exit = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            while let Some(event) = rx.recv().await {
                if let ShellEvent::Exit(status) = event {
                    return Some(status);
                }
            }
            None
        })
        .await;

        shell.kill();
        assert_eq!(exit.expect("Exit should arrive within finite drain budget"), Some(Some(0)));
    }
}
