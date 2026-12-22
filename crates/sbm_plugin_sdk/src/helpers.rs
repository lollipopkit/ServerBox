//! Shared pure-Rust helpers for ServerBox Wasm plugins (POSIX quoting,
//! UTF-8 truncation, byte formatting, JSON payload extraction, and sudo error
//! classification).

use serde_json::Value;

pub mod shell {
    /// Safely wraps `s` in POSIX single quotes for `sh -c` scripts.
    /// Strips NUL bytes because POSIX command strings are C strings and would
    /// truncate the argument at the first `\0`.
    pub fn quote_unix(s: &str) -> String {
        let mut out = String::with_capacity(s.len() + 2);
        out.push('\'');
        for ch in s.chars() {
            if ch == '\0' {
                continue;
            }
            if ch == '\'' {
                out.push_str("'\\''");
            } else {
                out.push(ch);
            }
        }
        out.push('\'');
        out
    }

    /// [`quote_unix`] for a path, keeping a bare `$HOME` or leading `$HOME/` expandable.
    pub fn quote_path_unix(path: &str) -> String {
        if path == "$HOME" {
            return "\"$HOME\"".to_string();
        }
        match path.strip_prefix("$HOME/") {
            Some(tail) => format!("\"$HOME\"/{}", quote_unix(tail)),
            None => quote_unix(path),
        }
    }
}

pub mod text {
    /// Truncates `s` to at most `max_bytes` UTF-8 bytes on a character boundary.
    pub fn truncate_utf8(s: &str, max_bytes: usize) -> String {
        if s.len() <= max_bytes {
            return s.to_string();
        }
        let mut end = max_bytes.min(s.len());
        while end > 0 && !s.is_char_boundary(end) {
            end -= 1;
        }
        s[..end].to_string()
    }

    /// Truncates `s` to at most `max_bytes` UTF-8 bytes, ending in `ellipsis`
    /// when shortened (or in as much of it as fits when `max_bytes` is smaller).
    fn truncate_with(s: &str, max_bytes: usize, ellipsis: &str) -> String {
        if s.len() <= max_bytes {
            return s.to_string();
        }
        if max_bytes < ellipsis.len() {
            return truncate_utf8(ellipsis, max_bytes);
        }
        let mut out = truncate_utf8(s, max_bytes - ellipsis.len());
        out.push_str(ellipsis);
        out
    }

    /// Truncates `s` to at most `max_bytes` UTF-8 bytes with a trailing `...`
    /// when shortened.
    pub fn truncate_utf8_ellipsis(s: &str, max_bytes: usize) -> String {
        truncate_with(s, max_bytes, "...")
    }

    /// Truncates `s` to at most `max_bytes` UTF-8 bytes with a trailing `…`
    /// (U+2026) when shortened.
    pub fn truncate_utf8_unicode_ellipsis(s: &str, max_bytes: usize) -> String {
        truncate_with(s, max_bytes, "…")
    }

    /// Normalizes CRLF and CR line endings to LF.
    pub fn normalize_newlines(s: &str) -> String {
        if !s.contains('\r') {
            return s.to_owned();
        }
        s.replace("\r\n", "\n").replace('\r', "\n")
    }

    const IEC_UNITS: [&str; 6] = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"];

    /// Formats a byte count in the largest of the first `decimals.len()` IEC
    /// units (`B`, `KiB`, … `PiB`) it reaches, with `decimals[unit]` fraction
    /// digits; bytes are always whole.
    pub fn format_bytes_iec(bytes: u64, decimals: &[usize]) -> String {
        let units = decimals.len().clamp(1, IEC_UNITS.len());
        let mut val = bytes as f64;
        let mut unit = 0usize;
        while val >= 1024.0 && unit + 1 < units {
            val /= 1024.0;
            unit += 1;
        }
        if unit == 0 {
            format!("{bytes} B")
        } else {
            format!("{val:.*} {}", decimals[unit], IEC_UNITS[unit])
        }
    }

    /// Formats a byte count using IEC units (`B`, `KiB`, `MiB`, `GiB`, `TiB`, `PiB`).
    pub fn format_bytes(bytes: u64) -> String {
        const UNITS: &[&str] = &IEC_UNITS;
        let mut val = bytes as f64;
        let mut unit = 0usize;
        while val >= 1024.0 && unit + 1 < UNITS.len() {
            val /= 1024.0;
            unit += 1;
        }
        if unit == 0 {
            format!("{bytes} B")
        } else if val >= 100.0 {
            format!("{val:.0} {}", UNITS[unit])
        } else {
            format!("{val:.1} {}", UNITS[unit])
        }
    }
}

/// Returns true when a `permission-denied` detail code indicates that Monitor
/// or the host rejected a sudo/root command: no sudo password was given
/// (`sudo`), the `root` permission is missing, or sudo needs a password the
/// call did not carry (`sudoNeedsPassword`).
pub fn is_monitor_sudo_denied(detail: &str) -> bool {
    matches!(detail, "sudo" | "root" | "sudoNeedsPassword")
}

pub mod secret {
    /// Best-effort volatile zeroization for sensitive byte buffers before drop.
    pub fn wipe_bytes(buf: &mut [u8]) {
        for b in buf {
            // SAFETY: `b` points to an initialized `u8` inside an exclusive slice.
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
    }

    /// Best-effort volatile zeroization for sensitive strings before clearing.
    pub fn wipe_string(s: &mut String) {
        // SAFETY: zeroing initialized UTF-8 bytes with valid UTF-8 NUL bytes before clear.
        wipe_bytes(unsafe { s.as_bytes_mut() });
        s.clear();
    }
}

/// Lightweight typed accessor over a JSON action payload object.
#[derive(Debug, Clone, Copy)]
pub struct Payload<'a>(pub &'a Value);

impl<'a> Payload<'a> {
    pub fn str(&self, key: &str) -> &'a str {
        self.0.get(key).and_then(Value::as_str).unwrap_or("")
    }

    pub fn opt_str(&self, key: &str) -> Option<&'a str> {
        self.0
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
    }

    pub fn bool(&self, key: &str) -> bool {
        self.0.get(key).and_then(Value::as_bool).unwrap_or(false)
    }

    /// Parses booleans loosely (`true`, `"true"`, `"1"`, `"yes"`, `"on"`, or non-zero numbers).
    pub fn bool_loose(&self, key: &str) -> bool {
        match self.0.get(key) {
            Some(Value::Bool(b)) => *b,
            Some(Value::Number(n)) => {
                n.as_i64().is_some_and(|v| v != 0)
                    || n.as_u64().is_some_and(|v| v != 0)
                    || n.as_f64().is_some_and(|v| v.is_finite() && v != 0.0)
            }
            Some(Value::String(s)) => matches!(
                s.trim().to_ascii_lowercase().as_str(),
                "true" | "1" | "yes" | "on"
            ),
            _ => false,
        }
    }

    pub fn i64(&self, key: &str) -> Option<i64> {
        self.0.get(key).and_then(Value::as_i64)
    }

    pub fn i64_loose(&self, key: &str) -> Option<i64> {
        match self.0.get(key) {
            Some(Value::Number(n)) => n.as_i64(),
            Some(Value::String(s)) => s.trim().parse::<i64>().ok(),
            _ => None,
        }
    }

    pub fn u64(&self, key: &str) -> Option<u64> {
        self.0.get(key).and_then(Value::as_u64)
    }

    pub fn u64_loose(&self, key: &str) -> Option<u64> {
        match self.0.get(key) {
            Some(Value::Number(n)) => n.as_u64(),
            Some(Value::String(s)) => s.trim().parse::<u64>().ok(),
            _ => None,
        }
    }

    pub fn f64(&self, key: &str) -> Option<f64> {
        self.0.get(key).and_then(Value::as_f64).filter(|v| v.is_finite())
    }

    pub fn f64_loose(&self, key: &str) -> Option<f64> {
        match self.0.get(key) {
            Some(Value::Number(n)) => n.as_f64().filter(|v| v.is_finite()),
            Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|v| v.is_finite()),
            _ => None,
        }
    }

    /// Returns a trimmed non-empty string or an error naming the missing key.
    pub fn required_str(&self, key: &str) -> Result<&'a str, String> {
        self.opt_str(key).ok_or_else(|| format!("missing required field `{key}`"))
    }

    pub fn str_vec(&self, key: &str) -> Vec<String> {
        self.0
            .get(key)
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn shell_quote_escapes_single_quotes() {
        assert_eq!(shell::quote_unix("abc"), "'abc'");
        assert_eq!(shell::quote_unix("a'b"), "'a'\\''b'");
        assert_eq!(shell::quote_unix("a\0b"), "'ab'");
        assert_eq!(shell::quote_path_unix("$HOME"), "\"$HOME\"");
        assert_eq!(shell::quote_path_unix("$HOME/a b"), "\"$HOME\"/'a b'");
        assert_eq!(shell::quote_path_unix("/opt/x"), "'/opt/x'");
    }

    #[test]
    fn text_helpers_handle_utf8_and_bytes() {
        assert_eq!(text::truncate_utf8("你好世界", 6), "你好");
        assert_eq!(text::truncate_utf8_ellipsis("abcdef", 5), "ab...");
        assert_eq!(text::truncate_utf8_ellipsis("abcdef", 2), "..");
        assert_eq!(text::truncate_utf8_ellipsis("abcdef", 0), "");
        assert_eq!(text::truncate_utf8_ellipsis("你好世界", 8), "你...");
        assert_eq!(text::truncate_utf8_unicode_ellipsis("abcdef", 4), "a…");
        assert_eq!(text::truncate_utf8_unicode_ellipsis("abcdef", 2), "");
        for max in 0..10 {
            assert!(text::truncate_utf8_ellipsis("你好世界", max).len() <= max);
            assert!(text::truncate_utf8_unicode_ellipsis("你好世界", max).len() <= max);
        }
        assert_eq!(text::normalize_newlines("a\r\nb\rc"), "a\nb\nc");
        assert_eq!(text::format_bytes(512), "512 B");
        assert_eq!(text::format_bytes(1536), "1.5 KiB");
        assert_eq!(text::format_bytes(200 * 1024), "200 KiB");
        assert_eq!(text::format_bytes_iec(1000, &[0, 1]), "1000 B");
        assert_eq!(text::format_bytes_iec(1536, &[0, 1]), "1.5 KiB");
        assert_eq!(text::format_bytes_iec(3 << 30, &[0, 0, 1, 2]), "3.00 GiB");
        // The last unit given is the largest used.
        assert_eq!(text::format_bytes_iec(2 << 30, &[0, 1, 1]), "2048.0 MiB");
    }

    #[test]
    fn sudo_denials_are_recognized() {
        for code in ["sudo", "root", "sudoNeedsPassword"] {
            assert!(is_monitor_sudo_denied(code), "{code}");
        }
        assert!(!is_monitor_sudo_denied("process"));
    }

    #[test]
    fn payload_extractors_work() {
        let big_u64 = (i64::MAX as u64) + 1;
        let v = json!({
            "name": " nginx ",
            "empty": "   ",
            "flag": true,
            "flagStr": "  YES ",
            "flagOn": "ON",
            "flagFalse": "false",
            "flagNum": 1,
            "flagZero": 0,
            "flagNeg": -3,
            "flagBigU64": big_u64,
            "flagMaxU64": u64::MAX,
            "flagFloat": 1.0,
            "flagFloatZero": 0.0,
            "count": 42,
            "countStr": " -7 ",
            "uStr": " 100 ",
            "uNeg": "-5",
            "ratio": 0.75,
            "ratioStr": "1.5",
            "ratioNan": "NaN",
            "ratioInf": "inf",
            "tags": ["a", "b"]
        });
        let p = Payload(&v);
        assert_eq!(p.str("name"), " nginx ");
        assert_eq!(p.opt_str("name"), Some("nginx"));
        assert_eq!(p.required_str("name").unwrap(), "nginx");
        assert!(p.required_str("empty").is_err());
        assert!(p.required_str("missing").is_err());
        assert!(p.bool("flag"));
        assert!(p.bool_loose("flagStr"));
        assert!(p.bool_loose("flagOn"));
        assert!(!p.bool_loose("flagFalse"));
        assert!(p.bool_loose("flagNum"));
        assert!(!p.bool_loose("flagZero"));
        assert!(p.bool_loose("flagNeg"));
        assert!(p.bool_loose("flagBigU64"));
        assert!(p.bool_loose("flagMaxU64"));
        assert!(p.bool_loose("flagFloat"));
        assert!(!p.bool_loose("flagFloatZero"));
        assert!(!p.bool_loose("empty"));
        assert_eq!(p.u64("count"), Some(42));
        assert_eq!(p.i64_loose("countStr"), Some(-7));
        assert_eq!(p.u64_loose("uStr"), Some(100));
        assert_eq!(p.u64_loose("uNeg"), None);
        assert_eq!(p.f64("ratio"), Some(0.75));
        assert_eq!(p.f64_loose("ratioStr"), Some(1.5));
        assert_eq!(p.f64_loose("ratioNan"), None);
        assert_eq!(p.f64_loose("ratioInf"), None);
        assert_eq!(p.str_vec("tags"), vec!["a", "b"]);
    }
}
