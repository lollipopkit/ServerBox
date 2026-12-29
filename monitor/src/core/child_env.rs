//! Subprocess environment isolation helpers for Monitor.
//!
//! Monitor loads `.env` into private process memory (`core::config::env_var`)
//! rather than mutating `std::env`, and every child process spawned by Monitor
//! must still strip sensitive variables inherited from the parent runtime
//! (systemd `EnvironmentFile=`, Docker `-e`, operator shell) so untrusted or
//! LLM-driven commands cannot read `JWT_SECRET`, push tokens, or cloud keys.

use std::ffi::OsStr;

/// Exact environment variable names stripped from interactive shell / PTY /
/// `/exec` / Agent Mode child processes.
const SENSITIVE_EXACT: &[&str] = &[
    "JWT_SECRET",
    "DATABASE_URL",
    "SBM_APP_SIGNING_KEY",
    "OP_SERVICE_ACCOUNT_TOKEN",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "NPM_TOKEN",
    "CARGO_REGISTRY_TOKEN",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "R2_SECRET_ACCESS_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "GOOGLE_API_KEY",
    "OPENROUTER_API_KEY",
    "PGPASSWORD",
    "MYSQL_PWD",
    "REDISCLI_AUTH",
];

/// Environment variable prefixes stripped from child processes.
const SENSITIVE_PREFIXES: &[&str] = &["SBM_", "MONITOR_", "OP_SESSION_"];

/// Environment variable suffixes stripped from child processes.
const SENSITIVE_SUFFIXES: &[&str] = &[
    "_SECRET",
    "_TOKEN",
    "_PASSWORD",
    "_PASSWD",
    "_PASS",
    "_API_KEY",
    "_PRIVATE_KEY",
    "_SIGNING_KEY",
    "_ENCRYPTION_KEY",
    "_CREDENTIAL",
    "_CREDENTIALS",
    "_WEBHOOK_URL",
    "_BOT_TOKEN",
    "_DSN",
    "_COOKIE",
];

/// Minimal environment allowlist for constrained non-interactive commands
/// (Wasm plugins `exec_argv` / `exec_root` / `Host::exec` / probes, status scripts).
#[cfg(not(windows))]
const MINIMAL_ALLOWLIST: &[&str] = &[
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "LC_MESSAGES",
    "LANGUAGE",
    "TERM",
    "TZ",
    "TMPDIR",
    "XDG_RUNTIME_DIR",
    "DBUS_SESSION_BUS_ADDRESS",
    "WSL_INTEROP",
    "WSL_DISTRO_NAME",
];

#[cfg(windows)]
const MINIMAL_ALLOWLIST: &[&str] = &[
    "PATH",
    "Path",
    "SYSTEMROOT",
    "SystemRoot",
    "SystemDrive",
    "COMSPEC",
    "ComSpec",
    "WINDIR",
    "OS",
    "COMPUTERNAME",
    "USERNAME",
    "HOMEDRIVE",
    "HOMEPATH",
    "TEMP",
    "TMP",
    "PATHEXT",
    "USERPROFILE",
    "PROGRAMDATA",
    "ProgramData",
    "ProgramFiles",
    "ProgramFiles(x86)",
    "APPDATA",
    "LOCALAPPDATA",
    "PSModulePath",
    "LANG",
    "TZ",
];

fn is_basic_runtime_var(key: &str) -> bool {
    key.eq_ignore_ascii_case("SHELL")
        || MINIMAL_ALLOWLIST
            .iter()
            .any(|allowed| allowed.eq_ignore_ascii_case(key))
}

/// Returns true if [key] should never be inherited by child processes.
pub fn is_sensitive_env_key(key: &str) -> bool {
    let upper = key.to_ascii_uppercase();
    if SENSITIVE_EXACT.iter().any(|k| *k == upper) {
        return true;
    }
    if SENSITIVE_PREFIXES.iter().any(|p| upper.starts_with(p)) {
        return true;
    }
    if SENSITIVE_SUFFIXES.iter().any(|s| upper.ends_with(s)) {
        return true;
    }
    if is_basic_runtime_var(key) || crate::core::config::AMBIENT.contains(&upper.as_str()) {
        return false;
    }
    crate::core::config::loaded_dotenv_keys()
        .iter()
        .any(|k| k.eq_ignore_ascii_case(key))
}

fn sensitive_present_keys() -> Vec<std::ffi::OsString> {
    std::env::vars_os()
        .filter_map(|(k, _)| {
            let s = k.to_string_lossy();
            is_sensitive_env_key(&s).then_some(k)
        })
        .collect()
}

/// Removes all sensitive inherited variables from a `tokio::process::Command`
/// while preserving ordinary interactive shell variables (`PATH`, `HOME`, etc.).
pub fn sanitize_shell_env(cmd: &mut tokio::process::Command) {
    for key in sensitive_present_keys() {
        cmd.env_remove(&key);
    }
    for key in SENSITIVE_EXACT {
        cmd.env_remove(key);
    }
}

/// Removes all sensitive inherited variables from a `portable_pty::CommandBuilder`,
/// including entries loaded from Windows registry environments or pre-set on `cmd`.
pub fn sanitize_pty_env(cmd: &mut portable_pty::CommandBuilder) {
    let builder_sensitive: Vec<String> = cmd
        .iter_full_env_as_str()
        .filter(|&(k, _)| is_sensitive_env_key(k))
        .map(|(k, _)| k.to_string())
        .collect();
    for key in builder_sensitive {
        cmd.env_remove(&key);
    }
    for key in sensitive_present_keys() {
        cmd.env_remove(&key);
    }
    for key in SENSITIVE_EXACT {
        cmd.env_remove(key);
    }
}

/// Clears the environment on [cmd] and forwards only a minimal safe allowlist
/// for constrained plugin / monitoring script execution.
pub fn minimal_exec_env(cmd: &mut tokio::process::Command) {
    cmd.env_clear();
    for key in MINIMAL_ALLOWLIST {
        if let Some(val) = std::env::var_os(OsStr::new(key)) {
            cmd.env(key, val);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_sensitive_and_ordinary_env_keys() {
        for sensitive in [
            "JWT_SECRET",
            "jwt_secret",
            "DATABASE_URL",
            "SBM_HOST",
            "SBM_APP_SIGNING_KEY",
            "MONITOR_TOKEN",
            "OP_SERVICE_ACCOUNT_TOKEN",
            "OP_SESSION_my",
            "TELEGRAM_BOT_TOKEN",
            "DISCORD_WEBHOOK_URL",
            "SMTP_PASSWORD",
            "SMTP_PASS",
            "PGPASSWORD",
            "MYSQL_PWD",
            "REDISCLI_AUTH",
            "OPENAI_API_KEY",
            "MY_CUSTOM_SECRET",
            "GITHUB_TOKEN",
            "SENTRY_DSN",
            "SESSION_COOKIE",
            "BACKUP_ENCRYPTION_KEY",
        ] {
            assert!(is_sensitive_env_key(sensitive), "expected sensitive: {sensitive}");
        }

        for safe in [
            "PATH",
            "HOME",
            "USER",
            "SHELL",
            "TERM",
            "LANG",
            "LC_ALL",
            "TZ",
            "TMPDIR",
            "WSL_INTEROP",
            "WSL_DISTRO_NAME",
        ] {
            assert!(!is_sensitive_env_key(safe), "expected safe: {safe}");
        }
        #[cfg(not(windows))]
        {
            assert!(MINIMAL_ALLOWLIST.contains(&"WSL_INTEROP"));
            assert!(MINIMAL_ALLOWLIST.contains(&"WSL_DISTRO_NAME"));
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn minimal_exec_env_excludes_unlisted_vars_and_keeps_path() {
        let mut cmd = tokio::process::Command::new("/bin/sh");
        minimal_exec_env(&mut cmd);
        cmd.arg("-c").arg("printf '%s|%s' \"${PATH:-}\" \"${JWT_SECRET:-}\"");
        let out = cmd.output().await.unwrap();
        assert!(out.status.success());
        let text = String::from_utf8_lossy(&out.stdout);
        let (path_val, jwt_val) = text.split_once('|').unwrap();
        assert!(!path_val.is_empty(), "PATH must be preserved");
        assert!(jwt_val.is_empty(), "JWT_SECRET must not leak");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn sanitize_shell_env_strips_secrets_and_preserves_explicit_overrides() {
        let mut cmd = tokio::process::Command::new("/bin/sh");
        cmd.env("JWT_SECRET", "leaked-before-sanitize");
        sanitize_shell_env(&mut cmd);
        cmd.env("EXPLICIT_OK", "present");
        cmd.arg("-c").arg("printf '%s|%s|%s' \"${PATH:-}\" \"${JWT_SECRET:-}\" \"${EXPLICIT_OK:-}\"");
        let out = cmd.output().await.unwrap();
        assert!(out.status.success());
        let text = String::from_utf8_lossy(&out.stdout);
        let mut parts = text.split('|');
        assert!(!parts.next().unwrap().is_empty(), "PATH must be preserved");
        assert!(parts.next().unwrap().is_empty(), "JWT_SECRET must be stripped");
        assert_eq!(parts.next().unwrap(), "present");
    }

    #[test]
    fn sanitize_pty_env_removes_static_and_builder_sensitive_keys() {
        let mut cmd = portable_pty::CommandBuilder::new("/bin/sh");
        cmd.env("JWT_SECRET", "should-be-removed");
        cmd.env("SBM_CUSTOM_INTERNAL", "should-be-removed");
        cmd.env("CUSTOM_API_KEY", "should-be-removed");
        cmd.env("TERM", "xterm-256color");
        sanitize_pty_env(&mut cmd);
        assert!(cmd.get_env("JWT_SECRET").is_none());
        assert!(cmd.get_env("SBM_CUSTOM_INTERNAL").is_none());
        assert!(cmd.get_env("CUSTOM_API_KEY").is_none());
        assert_eq!(
            cmd.get_env("TERM").and_then(|v| v.to_str()),
            Some("xterm-256color")
        );
    }
}
