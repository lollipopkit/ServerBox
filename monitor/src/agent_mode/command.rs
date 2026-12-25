//! Runs one command for a task: in a shell, as the agent's user (through
//! `sudo` when asked, the password on stdin), its output line by line as it
//! comes so a page can show it, and the whole process group stopped when the
//! task is.
//!
//! The shell is `/bin/sh` on Unix and Windows PowerShell on Windows, where
//! there is no `sudo` and the process tree is a job object (`utils::job`).

use std::process::Stdio;
use std::time::{Duration, Instant};

use fl_pi_llm::host::Cancel;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::mpsc;
use zeroize::Zeroizing;

use crate::utils::process_group::Group;

/// The longest line kept; the rest of it is dropped.
const MAX_LINE: usize = 8 << 10;

/// Which stream a line came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stream {
    Out,
    Err,
}

#[derive(Debug)]
pub struct Finished {
    /// `None` when it was killed.
    pub exit_code: Option<i32>,
    pub timed_out: bool,
    pub cancelled: bool,
    pub duration: Duration,
}

/// What [`run`] runs.
pub struct Spec<'a> {
    pub command: &'a str,
    /// Through `sudo -S` (or `sudo -A` via a private FIFO and `SUDO_ASKPASS`
    /// when [stdin] is also provided) with this password never written to
    /// disk, argv, or env.
    pub sudo_password: Option<&'a str>,
    /// Optional raw bytes piped directly to the child's stdin.
    pub stdin: Option<&'a [u8]>,
    pub timeout: Duration,
}

/// Raw byte output returned by [`run_raw`] / [`run_command_raw`].
pub(crate) struct RawOutput {
    pub exit_code: Option<i32>,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub timed_out: bool,
    pub cancelled: bool,
    /// True when the `sudo -A` wrapper executed the inner command (distinguishes
    /// nested `sudo` errors printed by the command from host `sudo -A` auth failure).
    pub sudo_command_started: bool,
}

#[cfg(not(windows))]
const SUDO_MARKER_WRAPPER: &str = "(umask 077; : > \"$1\") && exec /bin/sh -c \"$2\"";

#[cfg(not(windows))]
struct AskpassSession {
    dir: std::path::PathBuf,
    fifo_path: std::path::PathBuf,
    script_path: std::path::PathBuf,
    marker_path: std::path::PathBuf,
    cancel: std::sync::Arc<std::sync::atomic::AtomicBool>,
    writer: Option<tokio::task::JoinHandle<()>>,
}

#[cfg(not(windows))]
impl AskpassSession {
    fn is_noexec_dir(dir: &std::path::Path) -> bool {
        #[cfg(any(
            target_os = "linux",
            target_os = "android",
            target_os = "freebsd",
            target_os = "netbsd",
            target_os = "openbsd"
        ))]
        {
            use std::os::unix::ffi::OsStrExt;
            let Ok(c_path) = std::ffi::CString::new(dir.as_os_str().as_bytes()) else {
                return true;
            };
            let mut stat: libc::statvfs = unsafe { std::mem::zeroed() };
            if unsafe { libc::statvfs(c_path.as_ptr(), &mut stat) } != 0 {
                return true;
            }
            (stat.f_flag & libc::ST_NOEXEC) != 0
        }
        #[cfg(not(any(
            target_os = "linux",
            target_os = "android",
            target_os = "freebsd",
            target_os = "netbsd",
            target_os = "openbsd"
        )))]
        {
            let _ = dir;
            false
        }
    }

    fn pick_exec_temp_dir() -> std::io::Result<std::path::PathBuf> {
        let candidates = [std::env::temp_dir(), std::path::PathBuf::from("/var/tmp")];
        for dir in candidates {
            if dir.is_dir() && !Self::is_noexec_dir(&dir) {
                return Ok(dir);
            }
        }
        Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            "no executable temporary directory available for SUDO_ASKPASS",
        ))
    }

    /// Creates a `0700` directory holding a `0600` FIFO and a `0700` self-unlinking
    /// askpass script. Works across `sudo`'s `closefrom(3)` and `env_reset` without
    /// writing the password to disk, argv, or env, without colliding with internal
    /// spawn pipe fds, and fails immediately on `sudo` retry #2 instead of blocking.
    fn create() -> std::io::Result<Self> {
        use std::io::Write;
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

        let base = Self::pick_exec_temp_dir()?;
        let suffix = crate::utils::secrets::random_hex(16).map_err(std::io::Error::other)?;
        let dir = base.join(format!("sbm-ask-{suffix}"));
        std::fs::DirBuilder::new().mode(0o700).create(&dir)?;
        let session = Self {
            fifo_path: dir.join("p"),
            script_path: dir.join("a"),
            marker_path: dir.join("ok"),
            dir,
            cancel: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
            writer: None,
        };
        let c_fifo = std::ffi::CString::new(session.fifo_path.as_os_str().as_bytes())
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid FIFO path"))?;
        if unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let mut script = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o700)
            .open(&session.script_path)?;
        script.write_all(b"#!/bin/sh\nexec 3< \"${0%/*}/p\" && rm -f -- \"$0\" \"${0%/*}/p\" && exec cat <&3\n")?;
        Ok(session)
    }

    fn open_fifo(path: &std::path::Path, flags: libc::c_int) -> std::io::Result<std::os::fd::OwnedFd> {
        use std::os::fd::{FromRawFd, OwnedFd};
        use std::os::unix::ffi::OsStrExt;

        let path = std::ffi::CString::new(path.as_os_str().as_bytes())?;
        loop {
            let fd = unsafe { libc::open(path.as_ptr(), flags | libc::O_CLOEXEC) };
            if fd >= 0 {
                return Ok(unsafe { OwnedFd::from_raw_fd(fd) });
            }
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }

    /// Hands [password] to the askpass script once sudo runs it, waiting for that
    /// in [`AskpassSession::open_fifo`]: a `NOPASSWD` sudo never does, and the
    /// session's drop ends the wait then.
    fn start_writer(&mut self, password: &str) {
        use std::os::fd::AsRawFd;
        use std::sync::atomic::Ordering;

        let script_path = self.script_path.clone();
        let fifo_path = self.fifo_path.clone();
        let payload = Zeroizing::new(format!("{password}\n").into_bytes());
        let cancel = self.cancel.clone();
        self.writer = Some(tokio::task::spawn_blocking(move || {
            // Returns once the script has it open for reading.
            let Ok(owned_fd) = Self::open_fifo(&fifo_path, libc::O_WRONLY) else {
                return;
            };
            if cancel.load(Ordering::Acquire) {
                return;
            }
            // Ensure subsequent `sudo -A` retries fail fast with ENOENT instead
            // of opening a writerless FIFO and blocking until command timeout.
            let _ = std::fs::remove_file(&script_path);
            let _ = std::fs::remove_file(&fifo_path);
            let mut written = 0usize;
            while written < payload.len() {
                let n = unsafe {
                    libc::write(
                        owned_fd.as_raw_fd(),
                        payload[written..].as_ptr().cast(),
                        payload.len() - written,
                    )
                };
                if n <= 0 {
                    if n < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    break;
                }
                written += n as usize;
            }
            drop(owned_fd);
            drop(payload);
        }));
    }
}

#[cfg(not(windows))]
impl Drop for AskpassSession {
    fn drop(&mut self) {
        self.cancel.store(true, std::sync::atomic::Ordering::Release);
        // A writer still waiting has its reader now, and one not there yet finds
        // either this reader or no FIFO: it is held until the FIFO is gone.
        let reader = Self::open_fifo(&self.fifo_path, libc::O_RDONLY | libc::O_NONBLOCK);
        let _ = std::fs::remove_dir_all(&self.dir);
        drop(reader);
    }
}

struct Spawned {
    group: Group,
    #[cfg(not(windows))]
    _askpass: Option<AskpassSession>,
    stdin_bytes: Option<Zeroizing<Vec<u8>>>,
}

fn spawn_spec(spec: &Spec<'_>) -> std::io::Result<Spawned> {
    #[cfg(windows)]
    let mut command = match spec.sudo_password {
        Some(_) => return Err(std::io::Error::new(std::io::ErrorKind::Unsupported, "sudo does not exist on Windows")),
        None => powershell(spec.command),
    };
    #[cfg(not(windows))]
    let mut askpass_session: Option<AskpassSession> = None;

    #[cfg(not(windows))]
    let is_root = unsafe { libc::geteuid() == 0 };

    #[cfg(not(windows))]
    let mut command = match (spec.sudo_password, spec.stdin) {
        (Some(_), Some(_)) if !is_root => {
            let session = AskpassSession::create()?;
            let mut c = Command::new("sudo");
            crate::core::child_env::sanitize_shell_env(&mut c);
            // Create the marker inside a subshell before `exec`ing the command so
            // umask/stdin stay untouched and Monitor knows whether sudo accepted
            // the password even if the command itself emits a `sudo:` message.
            c.args([
                "-A",
                "-k",
                "-p",
                "",
                "--",
                "/bin/sh",
                "-c",
                SUDO_MARKER_WRAPPER,
                "_",
            ])
            .arg(&session.marker_path)
            .arg(spec.command)
            .env("SUDO_ASKPASS", &session.script_path)
            .env("LC_ALL", "")
            .env("LC_MESSAGES", "C")
            .env("LANGUAGE", "");
            askpass_session = Some(session);
            c
        }
        // `-k`: the password is checked now, never a cached credential; `-p ''`:
        // no prompt in the output; `--`: the rest is the command. The password
        // is sudo's stdin and never the command's: when sudo does not ask
        // (`NOPASSWD`), the line would otherwise be there for the command to
        // read and print, which is to say for the model.
        (Some(_), None) if !is_root => {
            let mut c = Command::new("sudo");
            crate::core::child_env::sanitize_shell_env(&mut c);
            c.args(["-S", "-k", "-p", "", "--", "/bin/sh", "-c"])
                .arg(format!("exec </dev/null\n{}", spec.command))
                .env("LC_ALL", "")
                .env("LC_MESSAGES", "C")
                .env("LANGUAGE", "");
            c
        }
        _ => {
            let mut c = Command::new("/bin/sh");
            crate::core::child_env::sanitize_shell_env(&mut c);
            c.args(["-c", spec.command]);
            c
        }
    };
    #[cfg(not(windows))]
    let use_sudo = spec.sudo_password.is_some() && !is_root;
    #[cfg(windows)]
    let use_sudo = false;
    let pipe_stdin = spec.stdin.is_some() || use_sudo;
    command
        // Only sudo (or explicit spec.stdin) gets piped stdin; otherwise EOF.
        .stdin(if pipe_stdin { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        // Non-interactive: a command waiting on a terminal would wait out the
        // timeout. `DEBIAN_FRONTEND` keeps apt from asking.
        .env("DEBIAN_FRONTEND", "noninteractive")
        .env("TERM", "dumb");
    // Dropped before the command ended (its caller's own timeout or cancel
    // dropped this future): the group goes too, not the leader alone.
    let group = Group::spawn(&mut command)?;
    #[cfg(not(windows))]
    if let (Some(session), Some(pw)) = (askpass_session.as_mut(), spec.sudo_password) {
        session.start_writer(pw);
    }
    let stdin_bytes: Option<Zeroizing<Vec<u8>>> = if let Some(data) = spec.stdin {
        Some(Zeroizing::new(data.to_vec()))
    } else if use_sudo {
        spec.sudo_password.map(|p| Zeroizing::new(format!("{p}\n").into_bytes()))
    } else {
        None
    };
    Ok(Spawned {
        group,
        #[cfg(not(windows))]
        _askpass: askpass_session,
        stdin_bytes,
    })
}

async fn drain_capped<R: AsyncRead + Unpin>(pipe: Option<R>, cap: usize) -> Vec<u8> {
    let mut out = Vec::new();
    let Some(mut reader) = pipe else {
        return out;
    };
    let mut chunk = [0u8; 8192];
    loop {
        match reader.read(&mut chunk).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                let room = cap.saturating_sub(out.len());
                if room > 0 {
                    out.extend_from_slice(&chunk[..n.min(room)]);
                }
            }
        }
    }
    out
}

async fn wait_raw(
    mut group: Group,
    stdin_bytes: Option<Zeroizing<Vec<u8>>>,
    max_output: usize,
    timeout: Duration,
    cancel: Option<&Cancel>,
) -> std::io::Result<RawOutput> {
    let child = group.child();
    let stdin = child.stdin.take();
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let feed = async move {
        if let (Some(mut pipe), Some(bytes)) = (stdin, stdin_bytes) {
            let _ = pipe.write_all(&bytes).await;
            let _ = pipe.shutdown().await;
        }
    };
    let work = async {
        // Feed stdin concurrently with draining stdout/stderr so large payloads
        // cannot deadlock when the child writes before consuming all stdin.
        let ((), stdout, stderr) = tokio::join!(
            feed,
            drain_capped(stdout_pipe, max_output),
            drain_capped(stderr_pipe, max_output),
        );
        let status = child.wait().await;
        (stdout, stderr, status)
    };
    enum End {
        Exited(Vec<u8>, Vec<u8>, std::io::Result<std::process::ExitStatus>),
        TimedOut,
        Cancelled,
    }
    let end = if let Some(cancel) = cancel {
        tokio::select! {
            (out, err, status) = work => End::Exited(out, err, status),
            _ = tokio::time::sleep(timeout) => End::TimedOut,
            _ = cancel.cancelled() => End::Cancelled,
        }
    } else {
        match tokio::time::timeout(timeout, work).await {
            Ok((out, err, status)) => End::Exited(out, err, status),
            Err(_) => End::TimedOut,
        }
    };
    let (timed_out, cancelled) = match end {
        End::Exited(stdout, stderr, status) => {
            group.reaped();
            let status = status?;
            return Ok(RawOutput {
                exit_code: status.code(),
                stdout,
                stderr,
                timed_out: false,
                cancelled: false,
                sudo_command_started: false,
            });
        }
        End::TimedOut => (true, false),
        End::Cancelled => (false, true),
    };
    group.stop().await;
    Ok(RawOutput {
        exit_code: None,
        stdout: Vec::new(),
        stderr: Vec::new(),
        timed_out,
        cancelled,
        sudo_command_started: false,
    })
}

/// Runs [spec] returning raw stdout/stderr bytes capped at [max_output] (draining
/// excess bytes to EOF so the child does not hit SIGPIPE/EPIPE).
pub(crate) async fn run_raw(
    spec: Spec<'_>,
    max_output: usize,
    cancel: &Cancel,
) -> std::io::Result<RawOutput> {
    let spawned = spawn_spec(&spec)?;
    let mut out = wait_raw(spawned.group, spawned.stdin_bytes, max_output, spec.timeout, Some(cancel)).await?;
    #[cfg(not(windows))]
    if let Some(ref session) = spawned._askpass {
        out.sudo_command_started = session.marker_path.exists();
    }
    Ok(out)
}

/// Runs a pre-built [command] directly with optional raw [stdin], capping each
/// output stream at [max_output].
pub(crate) async fn run_command_raw(
    mut command: Command,
    stdin: Option<&[u8]>,
    max_output: usize,
    timeout: Duration,
    cancel: Option<&Cancel>,
) -> std::io::Result<RawOutput> {
    command
        .stdin(if stdin.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("DEBIAN_FRONTEND", "noninteractive")
        .env("TERM", "dumb");
    let group = Group::spawn(&mut command)?;
    wait_raw(group, stdin.map(|d| Zeroizing::new(d.to_vec())), max_output, timeout, cancel).await
}

/// Runs [spec], sending each line to [lines] as it is read. Ends when the
/// command does, when [timeout] passes or when [cancel] fires; the latter two
/// stop the whole process group.
pub async fn run(spec: Spec<'_>, lines: mpsc::UnboundedSender<(Stream, String)>, cancel: &Cancel) -> std::io::Result<Finished> {
    let started = Instant::now();
    let mut spawned = spawn_spec(&spec)?;
    let child = spawned.group.child();

    let stdin = child.stdin.take();
    let stdin_bytes = spawned.stdin_bytes.take();
    let feed = async move {
        if let (Some(mut stdin), Some(bytes)) = (stdin, stdin_bytes) {
            let _ = stdin.write_all(&bytes).await;
            let _ = stdin.shutdown().await;
        }
    };
    let out = pump(child.stdout.take().expect("piped stdout"), Stream::Out, lines.clone());
    let err = pump(child.stderr.take().expect("piped stderr"), Stream::Err, lines);

    let work = async {
        // Feed stdin concurrently with draining stdout/stderr so large payloads
        // cannot deadlock when the child writes before consuming all stdin.
        tokio::join!(feed, out, err);
        child.wait().await
    };
    enum End {
        Exited(std::io::Result<std::process::ExitStatus>),
        TimedOut,
        Cancelled,
    }
    let end = tokio::select! {
        status = work => End::Exited(status),
        _ = tokio::time::sleep(spec.timeout) => End::TimedOut,
        _ = cancel.cancelled() => End::Cancelled,
    };
    let (timed_out, cancelled) = match end {
        End::Exited(status) => {
            // Ended on its own and reaped: nothing left to stop.
            spawned.group.reaped();
            let status = status?;
            return Ok(Finished { exit_code: status.code(), timed_out: false, cancelled: false, duration: started.elapsed() });
        }
        End::TimedOut => (true, false),
        End::Cancelled => (false, true),
    };
    spawned.group.stop().await;
    Ok(Finished { exit_code: None, timed_out, cancelled, duration: started.elapsed() })
}

/// Windows PowerShell running [script]: as `-EncodedCommand` (UTF-16LE,
/// base64), so no quoting reaches a command line; output as UTF-8, not the
/// console code page; no window. Like `sh`, the last statement decides the
/// exit code: a native command's own, 1 for a failed cmdlet, else 0. The
/// script runs as written, not in a block, or `$?` would only say whether
/// the block ran.
#[cfg(windows)]
fn powershell(script: &str) -> Command {
    use base64::Engine;
    let wrapped = format!(
        "$ProgressPreference = 'SilentlyContinue'\n\
         [Console]::OutputEncoding = [Text.Encoding]::UTF8\n\
         $OutputEncoding = [Text.Encoding]::UTF8\n\
         $LASTEXITCODE = 0\n\
         {script}\n\
         if (-not $?) {{ if ($LASTEXITCODE) {{ exit $LASTEXITCODE }} else {{ exit 1 }} }}\n\
         exit 0"
    );
    let utf16: Vec<u8> = wrapped.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let mut c = Command::new("powershell.exe");
    crate::core::child_env::sanitize_shell_env(&mut c);
    c.args(["-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand"])
        .arg(base64::engine::general_purpose::STANDARD.encode(utf16));
    c
}


async fn pump(reader: impl AsyncRead + Unpin, stream: Stream, tx: mpsc::UnboundedSender<(Stream, String)>) {
    let mut reader = BufReader::new(reader);
    let mut buf = Vec::new();
    loop {
        buf.clear();
        // Bounded: a line without an end is cut, not held whole.
        let mut taken = (&mut reader).take(MAX_LINE as u64 + 1);
        match taken.read_until(b'\n', &mut buf).await {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
        let ended = buf.last() == Some(&b'\n');
        let text = String::from_utf8_lossy(&buf[..buf.len().min(MAX_LINE)]);
        let text = text.trim_end_matches(['\n', '\r']);
        // A carriage return redraws a line (a progress bar): its last state.
        let text = text.rsplit('\r').next().unwrap_or_default();
        if tx.send((stream, text.to_string())).is_err() {
            return;
        }
        // Send the kept prefix before discarding the rest so an unterminated
        // stream still delivers its first MAX_LINE bytes before timing out.
        if !ended && buf.len() > MAX_LINE && skip_line(&mut reader).await.is_err() {
            return;
        }
    }
}

/// Drops the rest of the line [reader] is in, holding none of it: a line
/// with no end (a binary stream) would otherwise be read whole into memory.
async fn skip_line<R: AsyncRead + Unpin>(reader: &mut BufReader<R>) -> std::io::Result<()> {
    loop {
        let chunk = reader.fill_buf().await?;
        if chunk.is_empty() {
            return Ok(());
        }
        match chunk.iter().position(|&b| b == b'\n') {
            Some(at) => {
                reader.consume(at + 1);
                return Ok(());
            }
            None => {
                let n = chunk.len();
                reader.consume(n);
            }
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    async fn collect(command: &str, timeout: Duration, cancel: &Cancel) -> (Finished, Vec<(Stream, String)>) {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let done = run(Spec { command, sudo_password: None, stdin: None, timeout }, tx, cancel).await.unwrap();
        let mut lines = Vec::new();
        while let Ok(l) = rx.try_recv() {
            lines.push(l);
        }
        (done, lines)
    }

    #[tokio::test]
    async fn lines_come_tagged_by_stream() {
        let (done, lines) = collect("echo out; echo err >&2; printf 'a\\rb\\n'; exit 3", Duration::from_secs(10), &Cancel::new()).await;
        assert_eq!(done.exit_code, Some(3));
        assert!(lines.contains(&(Stream::Out, "out".into())));
        assert!(lines.contains(&(Stream::Err, "err".into())));
        assert!(lines.contains(&(Stream::Out, "b".into())), "{lines:?}");
    }

    #[tokio::test]
    async fn an_overlong_line_is_cut_and_the_next_one_kept() {
        // Bigger than the reader's buffer, so the rest is dropped in chunks.
        let long = vec![b'x'; MAX_LINE * 64];
        let input = [long.as_slice(), b"\nnext\n"].concat();
        let (tx, mut rx) = mpsc::unbounded_channel();
        pump(input.as_slice(), Stream::Out, tx).await;
        let first = rx.recv().await.unwrap().1;
        assert_eq!(first.len(), MAX_LINE);
        assert_eq!(rx.recv().await.unwrap().1, "next");
        assert!(rx.recv().await.is_none());
    }

    #[tokio::test]
    async fn a_timeout_stops_the_whole_group() {
        use crate::utils::process_group::test_support::DescendantProbe;

        let mut probe = DescendantProbe::new();
        let cmd = format!("{} sleep 30", probe.spawn_snippet(false));
        let (done, _) = collect(&cmd, Duration::from_millis(1200), &Cancel::new()).await;
        assert!(done.timed_out);
        probe.assert_terminated(Duration::from_secs(2)).await;
    }

    #[tokio::test]
    async fn a_timeout_escalates_to_sigkill_for_sigterm_resistant_descendant() {
        use crate::utils::process_group::test_support::{DescendantProbe, is_alive};

        let mut probe = DescendantProbe::new();
        let cmd = format!("{} sleep 30", probe.spawn_snippet(true));
        let (done, _) = collect(&cmd, Duration::from_millis(1200), &Cancel::new()).await;
        assert!(done.timed_out);
        let pid = probe.wait_for_pid(Duration::from_secs(2)).await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(is_alive(pid), "SIGTERM-resistant descendant {pid} died before SIGKILL escalation");
        // Group::stop waits 3s before escalating to SIGKILL.
        probe.assert_terminated(Duration::from_secs(6)).await;
    }

    #[tokio::test]
    async fn a_run_dropped_midway_stops_the_whole_group() {
        use crate::utils::process_group::test_support::{DescendantProbe, is_alive};

        let mut normal = DescendantProbe::new();
        let mut resistant = DescendantProbe::new();
        let cmd = format!(
            "{} {} sleep 30",
            normal.spawn_snippet(false),
            resistant.spawn_snippet(true),
        );
        let (tx, _rx) = mpsc::unbounded_channel();
        let cancel = Cancel::new();
        // The caller's own bound, as a desk app's call has: drop the run future
        // once both descendants are confirmed alive.
        let resistant_pid = {
            let fut = run(Spec { command: &cmd, sudo_password: None, stdin: None, timeout: Duration::from_secs(60) }, tx, &cancel);
            tokio::pin!(fut);
            let wait_ready = async {
                normal.wait_for_pid(Duration::from_secs(5)).await;
                resistant.wait_for_pid(Duration::from_secs(5)).await
            };
            tokio::select! {
                res = &mut fut => panic!("run finished unexpectedly before drop: {res:?}"),
                pid = wait_ready => pid,
            }
        };
        normal.assert_terminated(Duration::from_secs(2)).await;
        assert!(
            is_alive(resistant_pid),
            "SIGTERM-resistant descendant {resistant_pid} died before SIGKILL escalation"
        );
        resistant.assert_terminated(Duration::from_secs(6)).await;
    }

    #[tokio::test]
    async fn cancelling_stops_it() {
        let cancel = Cancel::new();
        let c = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            c.cancel();
        });
        let (done, _) = collect("sleep 30", Duration::from_secs(60), &cancel).await;
        assert!(done.cancelled);
        assert!(done.duration < Duration::from_secs(5));
    }

    #[tokio::test]
    async fn stdin_is_closed() {
        let (done, _) = collect("cat", Duration::from_secs(5), &Cancel::new()).await;
        assert_eq!(done.exit_code, Some(0));
    }
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    async fn collect(command: &str, timeout: Duration) -> (Finished, Vec<(Stream, String)>) {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let done = run(Spec { command, sudo_password: None, stdin: None, timeout }, tx, &Cancel::new()).await.unwrap();
        let mut lines = Vec::new();
        while let Ok(l) = rx.try_recv() {
            lines.push(l);
        }
        (done, lines)
    }

    #[tokio::test]
    async fn powershell_runs_it_and_says_how_it_ended() {
        let (done, lines) = collect("Write-Output 'out'; [Console]::Error.WriteLine('err'); Write-Output '中文'; cmd /c exit 3", Duration::from_secs(60)).await;
        assert_eq!(done.exit_code, Some(3));
        assert!(lines.contains(&(Stream::Out, "out".into())), "{lines:?}");
        assert!(lines.contains(&(Stream::Err, "err".into())), "{lines:?}");
        assert!(lines.contains(&(Stream::Out, "中文".into())), "{lines:?}");
        let (done, _) = collect("Get-Item C:\\does-not-exist-sbm", Duration::from_secs(60)).await;
        assert_eq!(done.exit_code, Some(1));
    }

    #[tokio::test]
    async fn a_timeout_ends_the_whole_tree() {
        let marker = std::env::temp_dir().join(format!("sbm-tree-{}", std::process::id()));
        let script = format!("Start-Process -NoNewWindow -FilePath powershell.exe -ArgumentList '-NoProfile','-Command','Start-Sleep 30; New-Item {}'; Start-Sleep 30", marker.display());
        let (done, _) = collect(&script, Duration::from_secs(5)).await;
        assert!(done.timed_out);
        tokio::time::sleep(Duration::from_secs(30)).await;
        assert!(!marker.exists(), "a child outlived the task");
    }

    #[tokio::test]
    async fn sudo_is_refused() {
        let (tx, _rx) = mpsc::unbounded_channel();
        let r = run(Spec { command: "whoami", sudo_password: Some("x"), stdin: None, timeout: Duration::from_secs(5) }, tx, &Cancel::new()).await;
        assert_eq!(r.unwrap_err().kind(), std::io::ErrorKind::Unsupported);
    }
}

#[cfg(all(test, unix))]
mod stdin_tests {
    use super::*;

    #[tokio::test]
    async fn pipes_stdin_without_shell_embedding() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let done = run(
            Spec {
                command: "cat",
                sudo_password: None,
                stdin: Some(b"secret-stdin-payload"),
                timeout: Duration::from_secs(5),
            },
            tx,
            &Cancel::new(),
        )
        .await
        .unwrap();
        assert_eq!(done.exit_code, Some(0));
        let mut lines = Vec::new();
        while let Ok(item) = rx.try_recv() {
            lines.push(item);
        }
        assert_eq!(lines, vec![(Stream::Out, "secret-stdin-payload".into())]);
    }

    #[tokio::test]
    async fn askpass_fifo_survives_closefrom_and_cleans_up() {
        let mut session = AskpassSession::create().unwrap();
        let dir = session.dir.clone();
        let script = session.script_path.clone();
        session.start_writer("hunter2-pw");

        // Simulate sudo's `closefrom(3)` and sanitized `env_reset` environment.
        // Closed by the exec itself: `Command` tells of one that failed on a pipe
        // of its own.
        let script_retry = script.clone();
        let out = tokio::task::spawn_blocking(move || {
            let mut cmd = std::process::Command::new(&script);
            cmd.env_clear().env("PATH", "/usr/bin:/bin");
            unsafe {
                use std::os::unix::process::CommandExt;
                cmd.pre_exec(|| {
                    for fd in 3..64 {
                        libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC);
                    }
                    Ok(())
                });
            }
            loop {
                match cmd.output() {
                    // Another test forked while the script was being written, and
                    // its child has it open until it execs.
                    Err(e) if e.kind() == std::io::ErrorKind::ExecutableFileBusy => std::thread::sleep(Duration::from_millis(5)),
                    out => return out,
                }
            }
        })
        .await
        .unwrap()
        .unwrap();

        assert!(out.status.success(), "stderr={}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(out.stdout, b"hunter2-pw\n");

        // Second invocation (simulating sudo's wrong-password retry) must fail
        // immediately with ENOENT instead of blocking on a writerless FIFO.
        let retry_err = std::process::Command::new(&script_retry).output().unwrap_err();
        assert_eq!(retry_err.kind(), std::io::ErrorKind::NotFound);

        let writer = session.writer.take().unwrap();
        drop(session);
        tokio::time::timeout(Duration::from_secs(2), writer).await.unwrap().unwrap();
        assert!(!dir.exists(), "askpass dir must be removed on drop");
    }

    #[tokio::test]
    async fn askpass_fifo_nopasswd_drop_cleans_up_without_hanging() {
        // Dropped as its writer starts, and once that waits for a reader.
        for wait in [Duration::ZERO, Duration::from_millis(100)] {
            let mut session = AskpassSession::create().unwrap();
            let dir = session.dir.clone();
            session.start_writer("unused-pw");
            let writer = session.writer.take().unwrap();
            tokio::time::sleep(wait).await;
            assert!(wait.is_zero() || !writer.is_finished());
            drop(session);
            tokio::time::timeout(Duration::from_secs(2), writer).await.unwrap().unwrap();
            assert!(!dir.exists());
        }
    }

    #[tokio::test]
    async fn askpass_marker_created_before_exec_and_preserves_umask_and_stdin() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;

        let session = AskpassSession::create().unwrap();
        let marker = session.marker_path.clone();
        assert!(!marker.exists());
        let mut child = std::process::Command::new("/bin/sh")
            .args([
                "-c",
                &format!("umask 0022; exec /bin/sh -c '{SUDO_MARKER_WRAPPER}' _ \"$1\" \"$2\""),
                "_",
            ])
            .arg(&marker)
            .arg("umask; echo 'sudo: a password is required' >&2; cat; exit 1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"payload-ok").unwrap();
        let res = child.wait_with_output().unwrap();
        assert_eq!(res.status.code(), Some(1));
        assert!(marker.exists(), "marker must exist once inner command starts");
        let mode = std::fs::metadata(&marker).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "marker file must be created 0600, got {mode:o}");
        let stdout = String::from_utf8_lossy(&res.stdout);
        let mut lines = stdout.lines();
        assert_eq!(lines.next(), Some("0022"), "umask leaked: {stdout:?}");
        assert_eq!(lines.next(), Some("payload-ok"), "stdin corrupted: {stdout:?}");
        assert!(String::from_utf8_lossy(&res.stderr).contains("sudo: a password is required"));
        drop(session);
    }
}
