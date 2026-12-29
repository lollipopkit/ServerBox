//! Self-contained crontab parser, validator, and lossless serializer.
//!
//! Zero dependency on host crates (`sbm_parser`): preserves comments, blank
//! lines, and `KEY=VALUE` environment declarations verbatim when toggling,
//! editing, adding, or deleting scheduled tasks.
//!
//! Task IDs embed a 64-bit content fingerprint (`line-<idx>-<fp>`) so concurrent
//! external crontab modifications can never silently mutate or execute the wrong entry.

use crate::l10n::L10n;
use sbm_plugin_sdk::i18n::Lang;
use sbm_plugin_sdk::shell::quote_unix;
use serde::{Deserialize, Serialize};

const CRON_MACROS: &[&str] = &[
    "@reboot",
    "@yearly",
    "@annually",
    "@monthly",
    "@weekly",
    "@daily",
    "@midnight",
    "@hourly",
];

const MONTHS: &[&str] = &[
    "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
];
const DAYS: &[&str] = &["sun", "mon", "tue", "wed", "thu", "fri", "sat"];

const DISABLED_PREFIX: &str = "# [disabled] ";

/// A single parsed user crontab entry (active or disabled).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CronTask {
    pub id: String,
    pub line_index: usize,
    pub schedule: String,
    pub command: String,
    pub comment: String,
    pub enabled: bool,
    pub status: String,
    pub status_tone: String,
    pub summary: String,
    pub next_run: String,
    pub next_epoch_min: Option<i64>,
    pub disabled_tag: String,
}

/// Server wall-clock date/time parsed from `date '+%Y %m %d %H %M %w'`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WallClock {
    pub year: i32,
    pub month: u8,
    pub day: u8,
    pub hour: u8,
    pub minute: u8,
    pub weekday: u8, // 0 = Sun .. 6 = Sat
}

impl WallClock {
    pub fn parse(raw: &str) -> Option<Self> {
        let mut it = raw.split_whitespace();
        let year = it.next()?.parse::<i32>().ok()?;
        let month = it.next()?.parse::<u8>().ok()?;
        let day = it.next()?.parse::<u8>().ok()?;
        let hour = it.next()?.parse::<u8>().ok()?;
        let minute = it.next()?.parse::<u8>().ok()?;
        let weekday = it.next()?.parse::<u8>().ok()? % 7;
        if !(1970..=2200).contains(&year)
            || !(1..=12).contains(&month)
            || day < 1
            || day > days_in_month(year, month)
            || hour > 23
            || minute > 59
        {
            return None;
        }
        Some(Self { year, month, day, hour, minute, weekday })
    }

    pub fn to_epoch_minutes(self) -> i64 {
        let days = days_from_civil(self.year, self.month, self.day);
        days * 1440 + i64::from(self.hour) * 60 + i64::from(self.minute)
    }

    pub fn from_epoch_minutes(total_min: i64) -> Self {
        let days = total_min.div_euclid(1440);
        let rem = total_min.rem_euclid(1440);
        let (year, month, day) = civil_from_days(days);
        let hour = (rem / 60) as u8;
        let minute = (rem % 60) as u8;
        // 1970-01-01 was Thursday (4)
        let weekday = ((days + 4).rem_euclid(7)) as u8;
        Self { year, month, day, hour, minute, weekday }
    }
}

fn days_from_civil(y: i32, m: u8, d: u8) -> i64 {
    let y = i64::from(y) - i64::from(m <= 2);
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let mp = if m > 2 { u64::from(m) - 3 } else { u64::from(m) + 9 };
    let doy = (153 * mp + 2) / 5 + u64::from(d) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe as i64 - 719468
}

fn civil_from_days(z: i64) -> (i32, u8, u8) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = (y + i64::from(m <= 2)) as i32;
    (year, m as u8, d as u8)
}

fn days_in_month(year: i32, month: u8) -> u8 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 {
                29
            } else {
                28
            }
        }
        _ => 30,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CrontabLine {
    Raw(String),
    Task {
        schedule: String,
        command: String,
        comment: String,
        enabled: bool,
    },
}

impl CrontabLine {
    fn fingerprint(&self) -> Option<String> {
        match self {
            CrontabLine::Raw(_) => None,
            CrontabLine::Task { schedule, command, comment, enabled } => {
                Some(task_fingerprint(schedule, command, comment, *enabled))
            }
        }
    }
}

fn task_fingerprint(schedule: &str, command: &str, comment: &str, enabled: bool) -> String {
    // 64-bit FNV-1a over structured fields separated by NUL bytes.
    let mut h: u64 = 0xcbf29ce484222325;
    let feed = |h: &mut u64, bytes: &[u8]| {
        for &b in bytes {
            *h ^= u64::from(b);
            *h = h.wrapping_mul(0x100000001b3);
        }
        *h ^= 0;
        *h = h.wrapping_mul(0x100000001b3);
    };
    feed(&mut h, if enabled { b"1" } else { b"0" });
    feed(&mut h, schedule.as_bytes());
    feed(&mut h, command.as_bytes());
    feed(&mut h, comment.as_bytes());
    format!("{h:016x}")
}

#[derive(Debug, Clone, Default)]
pub struct CrontabDoc {
    pub lines: Vec<CrontabLine>,
}

impl CrontabDoc {
    pub fn parse(raw: &str) -> Self {
        let mut lines = Vec::new();
        for line in raw.lines() {
            if let Some(task) = parse_task_line(line) {
                lines.push(task);
            } else {
                lines.push(CrontabLine::Raw(line.to_string()));
            }
        }
        Self { lines }
    }

    pub fn tasks(&self) -> Vec<CronTask> {
        self.tasks_at(None)
    }

    pub fn tasks_at(&self, now: Option<WallClock>) -> Vec<CronTask> {
        self.tasks_at_lang(now, Lang::En)
    }

    pub fn tasks_at_lang(&self, now: Option<WallClock>, lang: Lang) -> Vec<CronTask> {
        let mut out = Vec::new();
        for (idx, line) in self.lines.iter().enumerate() {
            if let CrontabLine::Task { schedule, command, comment, enabled } = line {
                out.push(build_cron_task(idx, schedule, command, comment, *enabled, now, lang));
            }
        }
        out
    }

    pub fn preserved_lines(&self) -> Vec<String> {
        self.lines
            .iter()
            .filter_map(|line| match line {
                CrontabLine::Raw(s) if !s.trim().is_empty() => Some(s.clone()),
                _ => None,
            })
            .collect()
    }

    pub fn find_task(&self, id: &str) -> Result<CronTask, String> {
        self.find_task_lang(id, Lang::En)
    }

    pub fn find_task_lang(&self, id: &str, lang: Lang) -> Result<CronTask, String> {
        let idx = self.resolve_index(id)?;
        let Some(CrontabLine::Task { schedule, command, comment, enabled }) = self.lines.get(idx)
        else {
            return Err("crontab changed concurrently; refresh and retry".into());
        };
        Ok(build_cron_task(idx, schedule, command, comment, *enabled, None, lang))
    }

    /// What cron runs for `task`: its command, with the variables set above it,
    /// by the `SHELL` and from the `HOME` among them.
    pub fn script_of(&self, task: &CronTask) -> String {
        let mut env: Vec<(String, String)> = Vec::new();
        for line in self.lines.iter().take(task.line_index) {
            if let CrontabLine::Raw(raw) = line
                && let Some((name, value)) = parse_variable(raw)
            {
                env.retain(|(n, _)| *n != name);
                env.push((name, value));
            }
        }
        let of = |name: &str| {
            env.iter()
                .find(|(n, _)| n == name)
                .map(|(_, v)| v.as_str())
                .filter(|v| !v.is_empty())
        };
        let command = render_crontab_command(&task.command, of("SHELL"));
        let mut script: String = env
            .iter()
            .map(|(name, value)| format!("export {name}={}\n", quote_unix(value)))
            .collect();
        if of("HOME").is_some() {
            script.push_str("cd \"$HOME\" || exit\n");
        }
        script.push_str(&command);
        script
    }

    fn resolve_index(&self, id: &str) -> Result<usize, String> {
        let (idx, fp) = parse_task_id(id).ok_or_else(|| format!("invalid task id: {id}"))?;
        if self.lines.get(idx).and_then(CrontabLine::fingerprint).as_deref() == Some(fp) {
            return Ok(idx);
        }
        // Fallback: if external edits shifted line numbers without altering this entry,
        // accept only an unambiguous unique fingerprint match.
        let mut matches = self
            .lines
            .iter()
            .enumerate()
            .filter_map(|(i, l)| (l.fingerprint().as_deref() == Some(fp)).then_some(i));
        match (matches.next(), matches.next()) {
            (Some(found), None) => Ok(found),
            _ => Err("crontab changed concurrently; refresh and retry".into()),
        }
    }

    pub fn serialize(&self) -> String {
        let mut out = String::new();
        for line in &self.lines {
            match line {
                CrontabLine::Raw(s) => out.push_str(s),
                CrontabLine::Task { schedule, command, comment, enabled } => {
                    if !enabled {
                        out.push_str(DISABLED_PREFIX);
                    }
                    out.push_str(schedule);
                    out.push(' ');
                    out.push_str(command);
                    if !comment.is_empty() {
                        out.push_str(" # ");
                        out.push_str(comment);
                    }
                }
            }
            out.push('\n');
        }
        out
    }

    pub fn upsert(
        &mut self,
        editing_id: Option<&str>,
        schedule: &str,
        command: &str,
        comment: &str,
        enabled: bool,
    ) -> Result<String, String> {
        let schedule = validate_schedule(schedule)?;
        let command = validate_single_line("command", command, true)?;
        let comment = validate_comment(comment)?;
        if !comment.is_empty() && has_unescaped_percent(&command) {
            return Err(
                "cannot add a comment when command contains unescaped '%' (crontab treats '%' as stdin)"
                    .into(),
            );
        }
        if command.starts_with('#') {
            return Err("command cannot start with '#'".into());
        }
        let roundtrip = if comment.is_empty() {
            command.clone()
        } else {
            format!("{command} # {comment}")
        };
        let (rt_cmd, rt_comment) = split_trailing_comment(&roundtrip);
        if rt_cmd != command || rt_comment != comment {
            return Err(if rt_comment.is_empty() && !comment.is_empty() {
                "command has an unclosed quote or trailing escape; cannot attach a comment".into()
            } else {
                "command contains an inline '#' comment; move it to the comment field".into()
            });
        }

        let fp = task_fingerprint(&schedule, &command, &comment, enabled);
        let entry = CrontabLine::Task { schedule, command, comment, enabled };
        let idx = if let Some(id) = editing_id.filter(|s| !s.is_empty()) {
            let idx = self.resolve_index(id)?;
            self.lines[idx] = entry;
            idx
        } else {
            self.lines.push(entry);
            self.lines.len() - 1
        };
        Ok(format!("line-{idx}-{fp}"))
    }

    pub fn toggle(&mut self, id: &str) -> Result<(bool, String), String> {
        let idx = self.resolve_index(id)?;
        let slot = self.lines.get_mut(idx).ok_or_else(|| format!("task not found: {id}"))?;
        match slot {
            CrontabLine::Task { schedule, command, comment, enabled } => {
                *enabled = !*enabled;
                let next_id = format!(
                    "line-{idx}-{}",
                    task_fingerprint(schedule, command, comment, *enabled)
                );
                Ok((*enabled, next_id))
            }
            CrontabLine::Raw(_) => Err("crontab changed concurrently; refresh and retry".into()),
        }
    }

    pub fn set_enabled(&mut self, id: &str, target: bool) -> Result<(bool, String), String> {
        let idx = self.resolve_index(id)?;
        let slot = self.lines.get_mut(idx).ok_or_else(|| format!("task not found: {id}"))?;
        match slot {
            CrontabLine::Task { schedule, command, comment, enabled } => {
                *enabled = target;
                let next_id = format!(
                    "line-{idx}-{}",
                    task_fingerprint(schedule, command, comment, *enabled)
                );
                Ok((*enabled, next_id))
            }
            CrontabLine::Raw(_) => Err("crontab changed concurrently; refresh and retry".into()),
        }
    }

    pub fn delete(&mut self, id: &str) -> Result<(), String> {
        let idx = self.resolve_index(id)?;
        self.lines.remove(idx);
        Ok(())
    }
}

pub fn parse_task_id(id: &str) -> Option<(usize, &str)> {
    let rest = id.strip_prefix("line-")?;
    let (idx_s, fp) = rest.split_once('-')?;
    let idx = idx_s.parse::<usize>().ok()?;
    if fp.len() != 16 || !fp.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    Some((idx, fp))
}

pub fn validate_single_line(field: &str, raw: &str, required: bool) -> Result<String, String> {
    if raw.contains('\n') || raw.contains('\r') || raw.contains('\0') {
        return Err(format!("{field} must be a single line"));
    }
    let trimmed = raw.trim();
    if required && trimmed.is_empty() {
        return Err(format!("{field} cannot be empty"));
    }
    if trimmed.len() > 4096 {
        return Err(format!("{field} is too long"));
    }
    Ok(trimmed.to_string())
}

pub fn validate_comment(raw: &str) -> Result<String, String> {
    let comment = validate_single_line("comment", raw, false)?;
    // In crontab(5), unescaped `%` anywhere on the line turns into a newline
    // feeding stdin to the command, even inside a trailing `# comment`.
    if comment.contains('%') {
        return Err("comment cannot contain '%' (crontab treats '%' as newline)".into());
    }
    Ok(comment)
}

enum CronChar {
    Char(char),
    EscapedPercent,
    PercentSplit,
}

/// Shared `crontab(5)` backslash/percent scanner so validation, comment
/// splitting, and manual execution agree on `\\%` vs `\%`.
fn scan_crontab_percent(s: &str, mut on_char: impl FnMut(CronChar)) {
    let mut escaped = false;
    for c in s.chars() {
        if escaped {
            escaped = false;
            if c == '%' {
                on_char(CronChar::EscapedPercent);
            } else {
                on_char(CronChar::Char('\\'));
                on_char(CronChar::Char(c));
            }
            continue;
        }
        match c {
            '\\' => escaped = true,
            '%' => on_char(CronChar::PercentSplit),
            _ => on_char(CronChar::Char(c)),
        }
    }
    if escaped {
        on_char(CronChar::Char('\\'));
    }
}

fn has_unescaped_percent(s: &str) -> bool {
    let mut found = false;
    scan_crontab_percent(s, |ev| {
        if matches!(ev, CronChar::PercentSplit) {
            found = true;
        }
    });
    found
}

pub fn validate_schedule(raw: &str) -> Result<String, String> {
    let s = validate_single_line("schedule", raw, true)?;
    if s.starts_with('@') {
        let lower = s.to_ascii_lowercase();
        if CRON_MACROS.contains(&lower.as_str()) {
            return Ok(lower);
        }
        return Err(format!("unsupported cron macro: {s}"));
    }
    let fields: Vec<&str> = s.split_whitespace().collect();
    if fields.len() != 5 {
        return Err("schedule must have 5 fields (min hour dom mon dow) or an @macro".into());
    }
    validate_cron_field(fields[0], 0, 59, None, "minute")?;
    validate_cron_field(fields[1], 0, 23, None, "hour")?;
    validate_cron_field(fields[2], 1, 31, None, "day of month")?;
    validate_cron_field(fields[3], 1, 12, Some(MONTHS), "month")?;
    validate_cron_field(fields[4], 0, 7, Some(DAYS), "day of week")?;
    Ok(fields.join(" "))
}

fn parse_atom(atom: &str, min: u8, max: u8, names: Option<&[&str]>) -> Option<u8> {
    if let Ok(n) = atom.parse::<u8>() {
        return (n >= min && n <= max).then_some(n);
    }
    if let Some(table) = names {
        let lower = atom.to_ascii_lowercase();
        if let Some(pos) = table.iter().position(|&n| n == lower) {
            return u8::try_from(pos).ok().map(|p| p + min);
        }
    }
    None
}

fn validate_cron_field(
    field: &str,
    min: u8,
    max: u8,
    names: Option<&[&str]>,
    label: &str,
) -> Result<(), String> {
    if field.is_empty() || field.len() > 64 {
        return Err(format!("invalid {label} field: {field}"));
    }
    for part in field.split(',') {
        if part.is_empty() {
            return Err(format!("invalid {label} field: {field}"));
        }
        let (base, step) = match part.split_once('/') {
            Some((b, s)) => {
                if s.contains('/') {
                    return Err(format!("invalid {label} step: {part}"));
                }
                let step_n = s
                    .parse::<u8>()
                    .ok()
                    .filter(|&n| n >= 1 && n <= max.saturating_sub(min).max(1))
                    .ok_or_else(|| format!("invalid {label} step: {part}"))?;
                (b, Some(step_n))
            }
            None => (part, None),
        };
        if base == "*" {
            continue;
        }
        if let Some((start_s, end_s)) = base.split_once('-') {
            let start = parse_atom(start_s, min, max, names)
                .ok_or_else(|| format!("invalid {label} range: {part}"))?;
            let end = parse_atom(end_s, min, max, names)
                .ok_or_else(|| format!("invalid {label} range: {part}"))?;
            if start > end {
                return Err(format!("invalid {label} range: {part}"));
            }
        } else {
            parse_atom(base, min, max, names)
                .ok_or_else(|| format!("invalid {label} value: {part}"))?;
            if step.is_some() && base.chars().any(|c| c.is_ascii_alphabetic()) {
                return Err(format!("invalid {label} step: {part}"));
            }
        }
    }
    Ok(())
}

fn parse_task_line(line: &str) -> Option<CrontabLine> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (enabled, body) = if let Some(rest) = trimmed.strip_prefix(DISABLED_PREFIX) {
        (false, rest.trim())
    } else if let Some(rest) = trimmed.strip_prefix("#[disabled]") {
        (false, rest.trim())
    } else if trimmed.starts_with('#') {
        return None;
    } else {
        (true, trimmed)
    };

    if body.is_empty() {
        return None;
    }

    if body.starts_with('@') {
        let mut parts = body.splitn(2, char::is_whitespace);
        let sched = parts.next()?.trim();
        let rest = parts.next()?.trim();
        if !CRON_MACROS.contains(&sched.to_ascii_lowercase().as_str()) || rest.is_empty() {
            return None;
        }
        let (command, comment) = split_trailing_comment(rest);
        if command.is_empty() {
            return None;
        }
        return Some(CrontabLine::Task {
            schedule: sched.to_ascii_lowercase(),
            command,
            comment,
            enabled,
        });
    }

    let (fields, rest) = split_five_fields(body)?;
    let schedule = validate_schedule(&fields.join(" ")).ok()?;
    if rest.is_empty() {
        return None;
    }
    let (command, comment) = split_trailing_comment(rest);
    if command.is_empty() {
        return None;
    }
    Some(CrontabLine::Task { schedule, command, comment, enabled })
}

/// A `NAME = value` line of `crontab(5)`, for a name a shell can have. The value
/// is taken as it is: cron replaces nothing in it.
fn parse_variable(line: &str) -> Option<(String, String)> {
    fn quoted(s: &str) -> Option<(&str, &str)> {
        let mark = s.chars().next().filter(|c| matches!(c, '"' | '\''))?;
        s[1..].split_once(mark)
    }
    let line = line.trim();
    let (name, rest) = match quoted(line) {
        Some(split) => split,
        None => line.split_at(line.find(|c: char| c == '=' || c.is_whitespace())?),
    };
    let value = rest.trim_start().strip_prefix('=')?.trim_start();
    let value = match quoted(value) {
        Some((value, rest)) if rest.trim().is_empty() => value,
        Some(_) => return None,
        None => value,
    };
    let mut bytes = name.bytes();
    let starts = bytes.next().is_some_and(|b| b.is_ascii_alphabetic() || b == b'_');
    (starts && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_'))
        .then(|| (name.to_string(), value.to_string()))
}

fn split_five_fields(s: &str) -> Option<([&str; 5], &str)> {
    let mut fields = [""; 5];
    let mut rest = s.trim_start();
    for slot in &mut fields {
        let end = rest.find(char::is_whitespace)?;
        *slot = &rest[..end];
        rest = rest[end..].trim_start();
    }
    if rest.is_empty() {
        return None;
    }
    Some((fields, rest))
}

/// Splits an inline ` # comment` suffix outside quotes and only when the line
/// contains no unescaped `crontab(5)` `%` stdin delimiter (even inside quotes).
fn split_trailing_comment(s: &str) -> (String, String) {
    if has_unescaped_percent(s) {
        // Under crontab(5), any unescaped `%` anywhere on the line splits stdin,
        // even inside quotes or after `#`.
        return (s.trim().to_string(), String::new());
    }
    let bytes = s.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    for i in 0..bytes.len() {
        let b = bytes[i];
        if escaped {
            escaped = false;
            continue;
        }
        match b {
            b'\\' if !in_single => escaped = true,
            b'\'' if !in_double => in_single = !in_single,
            b'"' if !in_single => in_double = !in_double,
            b'#' if !in_single && !in_double && i > 0 && bytes[i - 1].is_ascii_whitespace() => {
                let cmd = s[..i].trim_end().to_string();
                let comment = s[i + 1..].trim().to_string();
                if comment.contains('%') {
                    return (s.trim().to_string(), String::new());
                }
                return (cmd, comment);
            }
            _ => {}
        }
    }
    (s.trim().to_string(), String::new())
}

/// Applies `crontab(5)` `%` semantics when running a cron command manually:
/// `\%` becomes literal `%`; consecutive backslashes are tracked via the
/// shared scanner so `\\%` keeps both backslashes and still splits stdin.
/// Run by `shell`, or by the one that reads it for none.
fn render_crontab_command(raw: &str, shell: Option<&str>) -> String {
    let mut cmd = String::with_capacity(raw.len());
    let mut stdin: Option<String> = None;
    scan_crontab_percent(raw, |ev| match ev {
        CronChar::Char(c) => {
            if let Some(ref mut s) = stdin {
                s.push(c);
            } else {
                cmd.push(c);
            }
        }
        CronChar::EscapedPercent => {
            if let Some(ref mut s) = stdin {
                s.push('%');
            } else {
                cmd.push('%');
            }
        }
        CronChar::PercentSplit => {
            if let Some(ref mut s) = stdin {
                s.push('\n');
            } else {
                stdin = Some(String::new());
            }
        }
    });
    let cmd = match shell {
        Some(shell) => format!("{} -c {}", quote_unix(shell), quote_unix(&cmd)),
        None if stdin.is_some() => format!("({cmd}\n)"),
        None => cmd,
    };
    let Some(input) = stdin else {
        return cmd;
    };
    // Feed stdin safely without temp files or quoting pitfalls via a unique heredoc.
    let mut delim = String::from("SBM_CRON_EOF");
    while input.contains(&delim) {
        delim.push('_');
    }
    format!("{cmd} <<'{delim}'\n{input}\n{delim}")
}

/// Returns true only when `crontab -l` stderr specifically indicates that the
/// user has no crontab file yet, propagating permission/I/O errors verbatim.
pub fn is_missing_crontab_error(stderr: &str) -> bool {
    let lower = stderr.to_ascii_lowercase();
    if lower.contains("no crontab") {
        return true;
    }
    lower.contains("can't open") && lower.contains("no such file")
}

pub fn summarize_schedule(schedule: &str) -> String {
    summarize_schedule_lang(schedule, Lang::En)
}

pub fn summarize_schedule_lang(schedule: &str, lang: Lang) -> String {
    let t = L10n(lang);
    match schedule {
        "@reboot" => return t.sched_at_reboot().into(),
        "@yearly" | "@annually" => return t.sched_yearly().into(),
        "@monthly" => return t.sched_monthly().into(),
        "@weekly" => return t.sched_weekly().into(),
        "@daily" | "@midnight" => return t.sched_daily("00:00"),
        "@hourly" => return t.sched_every_hour().into(),
        _ => {}
    }
    let parts: Vec<&str> = schedule.split_whitespace().collect();
    if parts.len() != 5 {
        return schedule.to_string();
    }
    let (m, h, dom, mon, dow) = (parts[0], parts[1], parts[2], parts[3], parts[4]);
    if m == "*" && h == "*" && dom == "*" && mon == "*" && dow == "*" {
        return t.sched_every_minute().into();
    }
    if let Some(step_s) = m.strip_prefix("*/")
        && let Ok(step) = step_s.parse::<u8>()
        && step >= 1
        && h == "*"
        && dom == "*"
        && mon == "*"
        && dow == "*"
    {
        return if step == 1 {
            t.sched_every_minute().into()
        } else {
            t.sched_every_n_minutes(step)
        };
    }
    if h == "*" && dom == "*" && mon == "*" && dow == "*"
        && let Ok(mm) = m.parse::<u8>()
        && mm <= 59
    {
        return if mm == 0 {
            t.sched_every_hour().into()
        } else {
            t.sched_hourly_at(format!("{mm:02}"))
        };
    }
    if let Some(step_s) = h.strip_prefix("*/")
        && let Ok(step) = step_s.parse::<u8>()
        && step >= 1
        && m == "0"
        && dom == "*"
        && mon == "*"
        && dow == "*"
    {
        return if step == 1 {
            t.sched_every_hour().into()
        } else {
            t.sched_every_n_hours(step)
        };
    }
    if let (Ok(mm), Ok(hh)) = (m.parse::<u8>(), h.parse::<u8>())
        && mm <= 59
        && hh <= 23
        && mon == "*"
    {
        let time = format!("{hh:02}:{mm:02}");
        if dom == "*" && dow == "*" {
            return t.sched_daily(time);
        }
        if dom == "*" && matches!(dow, "1-5" | "mon-fri") {
            return t.sched_weekdays(time);
        }
        if dom == "*" {
            return t.sched_dow_at(dow, time);
        }
        if dow == "*" && let Ok(dd) = dom.parse::<u8>() {
            return t.sched_monthly_day(dd, time);
        }
    }
    schedule.to_string()
}

fn build_cron_task(
    idx: usize,
    schedule: &str,
    command: &str,
    comment: &str,
    enabled: bool,
    now: Option<WallClock>,
    lang: Lang,
) -> CronTask {
    let fp = task_fingerprint(schedule, command, comment, enabled);
    let next = if enabled {
        now.and_then(|clock| compute_next_run(schedule, clock))
    } else {
        None
    };
    let (next_run, next_epoch_min) = match (now, next) {
        (Some(clock), Some(target)) => (
            format_next_run_lang(clock, target, lang),
            Some(target.to_epoch_minutes()),
        ),
        _ => (String::new(), None),
    };
    CronTask {
        id: format!("line-{idx}-{fp}"),
        line_index: idx,
        schedule: schedule.to_string(),
        command: command.to_string(),
        comment: comment.to_string(),
        enabled,
        // Keep `status` locale-independent because UiDerivedOp::FilterEq matches "Active"/"Paused".
        status: if enabled { "Active".into() } else { "Paused".into() },
        status_tone: if enabled { "success".into() } else { "neutral".into() },
        summary: summarize_schedule_lang(schedule, lang),
        next_run,
        next_epoch_min,
        disabled_tag: if enabled {
            String::new()
        } else {
            L10n(lang).commented_out().into()
        },
    }
}

fn expand_macro(schedule: &str) -> Option<&'static str> {
    match schedule {
        "@yearly" | "@annually" => Some("0 0 1 1 *"),
        "@monthly" => Some("0 0 1 * *"),
        "@weekly" => Some("0 0 * * 0"),
        "@daily" | "@midnight" => Some("0 0 * * *"),
        "@hourly" => Some("0 * * * *"),
        _ => None,
    }
}

fn parse_field_mask(field: &str, min: u8, max: u8, names: Option<&[&str]>, wrap_dow: bool) -> Option<u64> {
    let mut mask = 0u64;
    for part in field.split(',') {
        let (base, step) = match part.split_once('/') {
            Some((b, s)) => (b, s.parse::<u8>().ok()?.max(1)),
            None => (part, 1),
        };
        let step_max = if wrap_dow { 6 } else { max };
        let (start, end) = if base == "*" {
            (min, step_max)
        } else if let Some((a, b)) = base.split_once('-') {
            (parse_atom(a, min, max, names)?, parse_atom(b, min, max, names)?)
        } else {
            let v = parse_atom(base, min, max, names)?;
            if part.contains('/') {
                let start = if wrap_dow && v == 7 { 0 } else { v };
                (start, step_max)
            } else {
                (v, v)
            }
        };
        let mut cur = start;
        while cur <= end {
            let bit = if wrap_dow && cur == 7 { 0 } else { cur };
            if bit < 64 {
                mask |= 1u64 << bit;
            }
            cur = cur.saturating_add(step);
            if cur == u8::MAX {
                break;
            }
        }
    }
    (mask != 0).then_some(mask)
}

/// Computes the soonest wall-clock run strictly after `now` for standard 5-field
/// schedules and `@macros` (returns `None` for `@reboot`).
pub fn compute_next_run(schedule: &str, now: WallClock) -> Option<WallClock> {
    if schedule == "@reboot" {
        return None;
    }
    let expanded = expand_macro(schedule).unwrap_or(schedule);
    let parts: Vec<&str> = expanded.split_whitespace().collect();
    if parts.len() != 5 {
        return None;
    }
    let min_mask = parse_field_mask(parts[0], 0, 59, None, false)?;
    let hour_mask = parse_field_mask(parts[1], 0, 23, None, false)?;
    let dom_mask = parse_field_mask(parts[2], 1, 31, None, false)?;
    let mon_mask = parse_field_mask(parts[3], 1, 12, Some(MONTHS), false)?;
    let dow_mask = parse_field_mask(parts[4], 0, 7, Some(DAYS), true)?;
    // Either day field is enough, unless one of them starts with `*`, `*/3` too:
    // then both have to match (Vixie cron's DOM_STAR and DOW_STAR).
    let either_day = !parts[2].starts_with('*') && !parts[4].starts_with('*');

    let mut cur = WallClock::from_epoch_minutes(now.to_epoch_minutes() + 1);
    let max_year = now.year + 8;
    while cur.year <= max_year {
        if (mon_mask & (1u64 << cur.month)) == 0 {
            if cur.month == 12 {
                cur.year += 1;
                cur.month = 1;
            } else {
                cur.month += 1;
            }
            cur.day = 1;
            cur.hour = 0;
            cur.minute = 0;
            cur.weekday = WallClock::from_epoch_minutes(cur.to_epoch_minutes()).weekday;
            continue;
        }
        let dom_ok = (dom_mask & (1u64 << cur.day)) != 0;
        let dow_ok = (dow_mask & (1u64 << cur.weekday)) != 0;
        let day_match = if either_day { dom_ok || dow_ok } else { dom_ok && dow_ok };
        if !day_match {
            let dim = days_in_month(cur.year, cur.month);
            if cur.day < dim {
                cur.day += 1;
            } else if cur.month < 12 {
                cur.month += 1;
                cur.day = 1;
            } else {
                cur.year += 1;
                cur.month = 1;
                cur.day = 1;
            }
            cur.hour = 0;
            cur.minute = 0;
            cur.weekday = (cur.weekday + 1) % 7;
            continue;
        }
        if (hour_mask & (1u64 << cur.hour)) == 0 {
            if cur.hour < 23 {
                cur.hour += 1;
                cur.minute = 0;
            } else {
                cur = WallClock::from_epoch_minutes(cur.to_epoch_minutes() + (60 - i64::from(cur.minute)));
            }
            continue;
        }
        if (min_mask & (1u64 << cur.minute)) != 0 {
            return Some(cur);
        }
        cur = WallClock::from_epoch_minutes(cur.to_epoch_minutes() + 1);
    }
    None
}

pub fn format_next_run(now: WallClock, target: WallClock) -> String {
    format_next_run_lang(now, target, Lang::En)
}

pub fn format_next_run_lang(now: WallClock, target: WallClock, lang: Lang) -> String {
    let t = L10n(lang);
    let diff = (target.to_epoch_minutes() - now.to_epoch_minutes()).max(0);
    let rel = if diff < 60 {
        t.rel_in_minutes(diff)
    } else if diff < 24 * 60 {
        let h = diff / 60;
        let m = diff % 60;
        if m == 0 {
            t.rel_in_hours(h)
        } else {
            t.rel_in_hours_minutes(h, m)
        }
    } else {
        let d = diff / (24 * 60);
        t.rel_in_days(d)
    };
    let now_day = days_from_civil(now.year, now.month, now.day);
    let target_day = days_from_civil(target.year, target.month, target.day);
    let time = format!("{:02}:{:02}", target.hour, target.minute);
    let clock = if target_day == now_day {
        time
    } else if target_day == now_day + 1 {
        t.tomorrow_at(time)
    } else if target_day - now_day < 7 {
        let wk = match target.weekday % 7 {
            0 => t.weekday_sun(),
            1 => t.weekday_mon(),
            2 => t.weekday_tue(),
            3 => t.weekday_wed(),
            4 => t.weekday_thu(),
            5 => t.weekday_fri(),
            _ => t.weekday_sat(),
        };
        format!("{wk} {time}")
    } else {
        format!("{:02}-{:02} {time}", target.month, target.day)
    };
    format!("{rel} · {clock}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_preserves_env_comments_and_roundtrips_mutations() {
        let sample = "\
# System maintenance
MAILTO=ops@example.com
*/5 * * * * /usr/local/bin/check.sh # health probe
# [disabled] 0 3 * * * /usr/local/bin/backup.sh --tag \"#1\" # nightly
@reboot /usr/local/bin/startup.sh
";
        let mut doc = CrontabDoc::parse(sample);
        let tasks = doc.tasks();
        assert_eq!(tasks.len(), 3);
        assert_eq!(tasks[0].schedule, "*/5 * * * *");
        assert_eq!(tasks[0].command, "/usr/local/bin/check.sh");
        assert_eq!(tasks[0].comment, "health probe");
        assert!(tasks[0].enabled);
        assert_eq!(tasks[0].summary, "Every 5 minutes");

        assert!(!tasks[1].enabled);
        assert_eq!(tasks[1].command, "/usr/local/bin/backup.sh --tag \"#1\"");
        assert_eq!(tasks[1].comment, "nightly");
        assert_eq!(tasks[1].summary, "Daily at 03:00");
        assert_eq!(tasks[1].disabled_tag, "Commented out");

        assert_eq!(tasks[2].schedule, "@reboot");
        assert_eq!(tasks[2].summary, "At reboot");

        let (now_enabled, _) = doc.toggle(&tasks[1].id).unwrap();
        assert!(now_enabled);
        doc.upsert(Some(&tasks[0].id), "0 */2 * * *", "/bin/true", "updated", true).unwrap();
        doc.upsert(None, "@daily", "/bin/echo ok", "", true).unwrap();
        doc.delete(&tasks[2].id).unwrap();

        let serialized = doc.serialize();
        assert!(serialized.contains("# System maintenance\nMAILTO=ops@example.com\n"));
        assert!(serialized.contains("0 */2 * * * /bin/true # updated\n"));
        assert!(serialized.contains("0 3 * * * /usr/local/bin/backup.sh --tag \"#1\" # nightly\n"));
        assert!(serialized.contains("@daily /bin/echo ok\n"));
        assert!(!serialized.contains("@reboot"));
    }

    #[test]
    fn fingerprint_detects_concurrent_edits_and_tolerates_line_shifts() {
        let original = "*/5 * * * * /bin/echo a\n0 3 * * * /bin/echo b\n";
        let tasks = CrontabDoc::parse(original).tasks();
        let id_b = tasks[1].id.clone();

        // External comment inserted above shifts line_index from 1 -> 2: unique fingerprint still resolves.
        let shifted = "# added by certbot\n*/5 * * * * /bin/echo a\n0 3 * * * /bin/echo b\n";
        let mut doc_shifted = CrontabDoc::parse(shifted);
        assert!(doc_shifted.toggle(&id_b).is_ok());

        // Entry itself was replaced externally -> rejected instead of mutating wrong task.
        let replaced = "*/5 * * * * /bin/echo a\n0 3 * * * /bin/echo DIFFERENT\n";
        let mut doc_replaced = CrontabDoc::parse(replaced);
        assert!(doc_replaced.delete(&id_b).is_err());
    }

    #[test]
    fn validates_cron_ranges_and_percent_semantics() {
        assert!(validate_schedule("* * *").is_err());
        assert!(validate_schedule("@bogus").is_err());
        assert!(validate_schedule("99 99 99 99 99").is_err());
        assert!(validate_schedule("*/0 * * * *").is_err());
        assert!(validate_schedule("foo bar baz qux quux").is_err());
        assert!(validate_schedule("0 8 * jan-dec mon-fri").is_ok());
        assert!(validate_comment("cpu > 80%").is_err());
        assert!(validate_single_line("command", "echo ok\nrm -rf /", true).is_err());

        // `%` in command preserves literal `\%` and converts unescaped `%` to heredoc stdin.
        assert_eq!(render_crontab_command("date +\\%Y-\\%m", None), "date +%Y-%m");
        let with_stdin = render_crontab_command("cat%line1%line2", None);
        assert!(with_stdin.contains("(cat\n) <<'SBM_CRON_EOF'\nline1\nline2\nSBM_CRON_EOF"));

        // `#` after `%` is stdin, not stripped as comment.
        let doc = CrontabDoc::parse("0 1 * * * mail -s test user%hello # not a comment\n");
        let t = &doc.tasks()[0];
        assert_eq!(t.command, "mail -s test user%hello # not a comment");
        assert!(t.comment.is_empty());

        // `%` inside quotes still splits stdin under crontab(5), and `\\%` preserves both backslashes.
        let quoted_pct = CrontabDoc::parse("0 1 * * * echo \"a%b\" # not a comment\n");
        assert!(quoted_pct.tasks()[0].comment.is_empty());
        assert_eq!(quoted_pct.tasks()[0].command, "echo \"a%b\" # not a comment");
        assert!(has_unescaped_percent("echo foo\\\\%bar"));
        assert!(!has_unescaped_percent("echo foo\\\\\\%bar"));
        assert_eq!(
            render_crontab_command("echo foo\\\\%bar", None),
            "(echo foo\\\\\n) <<'SBM_CRON_EOF'\nbar\nSBM_CRON_EOF"
        );
        assert_eq!(
            render_crontab_command("echo foo\\\\\\%bar", None),
            "echo foo\\\\%bar"
        );

        // Missing crontab error classification must never swallow permission/I/O failures.
        assert!(is_missing_crontab_error("no crontab for alice\n"));
        assert!(is_missing_crontab_error("crontab: can't open 'alice': No such file or directory\n"));
        assert!(!is_missing_crontab_error("crontab: can't open 'alice': Permission denied\n"));
        assert!(!is_missing_crontab_error("crontab: I/O error\n"));
    }

    #[test]
    fn reads_variables_as_cron_does() {
        let of = |line: &str| parse_variable(line);
        let set = |name: &str, value: &str| Some((name.to_string(), value.to_string()));
        assert_eq!(of("PATH=/usr/bin:/bin"), set("PATH", "/usr/bin:/bin"));
        assert_eq!(of("  NAME =  a b  "), set("NAME", "a b"));
        assert_eq!(of("NAME = ' a b '"), set("NAME", " a b "));
        assert_eq!(of("\"NAME\"=\"$HOME/x\""), set("NAME", "$HOME/x"));
        assert_eq!(of("EMPTY="), set("EMPTY", ""));
        for line in ["# A=1", "", "NAME", "A-B=1", "1A=1", "A='b' c", "X;rm -rf /=1"] {
            assert_eq!(of(line), None, "{line}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_task_run_now_has_the_variables_above_it() {
        let doc = CrontabDoc::parse(
            "DIR='/srv/it is'\n\
             0 1 * * * echo \"[$DIR][$LATER]\"\n\
             DIR=$HOME/new\n\
             LATER=x\n\
             0 2 * * * echo \"[$DIR][$LATER]\"\n\
             HOME=/\n\
             SHELL=/bin/sh\n\
             0 3 * * * pwd; echo \"$0\"; cat%in%put\n",
        );
        let run = |i: usize| {
            let script = doc.script_of(&doc.tasks()[i]);
            let out = std::process::Command::new("sh").args(["-c", &script]).env_remove("LATER").output().unwrap();
            assert!(out.status.success(), "{script}: {out:?}");
            String::from_utf8(out.stdout).unwrap()
        };
        assert_eq!(run(0), "[/srv/it is][]\n");
        assert_eq!(run(1), "[$HOME/new][x]\n");
        assert_eq!(run(2), "/\n/bin/sh\nin\nput\n");
        // Without any, the command alone.
        let plain = CrontabDoc::parse("MAILTO\n@daily /bin/echo hi\n");
        assert_eq!(plain.script_of(&plain.tasks()[0]), "/bin/echo hi");

        // Empty SHELL/HOME must not emit `'' -c` or `cd "$HOME"`, and trailing `#`
        // before `%` stdin must not comment out the closing `)`.
        let edge = CrontabDoc::parse(
            "SHELL=\n\
             HOME=\n\
             0 4 * * * cat # note%stdin-body\n",
        );
        let edge_script = edge.script_of(&edge.tasks()[0]);
        assert!(!edge_script.contains("'' -c"), "{edge_script}");
        assert!(!edge_script.contains("cd \"$HOME\""), "{edge_script}");
        let out = std::process::Command::new("sh")
            .args(["-c", &edge_script])
            .output()
            .unwrap();
        assert!(out.status.success(), "{edge_script}: {out:?}");
        assert_eq!(String::from_utf8(out.stdout).unwrap(), "stdin-body\n");
    }

    #[test]
    fn a_step_in_a_day_field_limits_the_days() {
        let now = WallClock::parse("2026 12 13 16 20 0").unwrap();
        let day = |schedule: &str| {
            let next = compute_next_run(schedule, now).unwrap();
            (next.month, next.day)
        };
        // The 1st, 4th, 7th, 10th, 13th, 16th.
        assert_eq!(day("0 3 */3 * *"), (12, 16));
        // Sunday, Tuesday, Thursday, Saturday.
        assert_eq!(day("0 3 * * */2"), (12, 15));
        // Both: a 16th that is a Monday or a Wednesday.
        assert_eq!(day("0 3 */15 * 1,3"), (12, 16));
        // Either.
        assert_eq!(day("0 3 20 * 1"), (12, 14));
    }

    #[test]
    fn computes_next_run_and_human_summary() {
        assert_eq!(summarize_schedule("0 * * * *"), "Every hour");
        assert_eq!(summarize_schedule("15 * * * *"), "Hourly at :15");
        assert_eq!(summarize_schedule("0 3 * * *"), "Daily at 03:00");
        assert_eq!(summarize_schedule("0 9 * * 1-5"), "Weekdays at 09:00");
        assert_eq!(summarize_schedule_lang("*/5 * * * *", Lang::Ja), "5 分ごと");
        assert_eq!(summarize_schedule_lang("0 3 * * *", Lang::De), "Täglich um 03:00");
        assert_eq!(summarize_schedule_lang("0 9 * * 1-5", Lang::Ru), "По будням в 09:00");

        let now = WallClock::parse("2026 12 13 16 20 0").unwrap();
        let next_hourly = compute_next_run("0 * * * *", now).unwrap();
        assert_eq!((next_hourly.day, next_hourly.hour, next_hourly.minute), (13, 17, 0));
        assert_eq!(format_next_run(now, next_hourly), "in 40m · 17:00");
        assert_eq!(format_next_run_lang(now, next_hourly, Lang::Ja), "40 分後 · 17:00");

        let next_daily = compute_next_run("0 3 * * *", now).unwrap();
        assert_eq!((next_daily.day, next_daily.hour, next_daily.minute), (14, 3, 0));
        assert_eq!(format_next_run(now, next_daily), "in 10h 40m · Tomorrow 03:00");
        assert_eq!(format_next_run_lang(now, next_daily, Lang::De), "in 10 Std. 40 Min. · Morgen 03:00");

        let next_wed = compute_next_run("0 8 * * 3", now).unwrap();
        assert_eq!(format_next_run_lang(now, next_wed, Lang::Ja), "2 日後 · 水 08:00");
        assert_eq!(format_next_run_lang(now, next_wed, Lang::Ru), "через 2 д · Ср 08:00");

        assert!(compute_next_run("@reboot", now).is_none());

        // Regression tests: leap century gap, Vixie `*/1` AND semantics, DOW step bound,
        // calendar date validation, comma step summary, and `%` + comment guard.
        assert!(WallClock::parse("2026 02 30 12 00 0").is_none());
        assert_eq!(summarize_schedule("*/5,10 * * * *"), "*/5,10 * * * *");
        let feb_leap = compute_next_run("0 0 29 2 *", WallClock::parse("2096 03 01 00 00 4").unwrap()).unwrap();
        assert_eq!((feb_leap.year, feb_leap.month, feb_leap.day), (2104, 2, 29));
        let mon_only = compute_next_run("0 0 */1 * 1", WallClock::parse("2026 12 13 00 00 0").unwrap()).unwrap();
        assert_eq!(mon_only.weekday, 1);
        let dow_step = compute_next_run("0 0 * * 1/3", WallClock::parse("2026 12 12 00 00 6").unwrap()).unwrap();
        assert_eq!(dow_step.weekday, 1); // 1/3 -> Mon(1), Thu(4); must NOT wrap 7 -> Sun(0)
        let mut doc = CrontabDoc::default();
        assert!(doc.upsert(None, "0 * * * *", "cat%stdin", "note", true).is_err());
        assert!(doc.upsert(None, "0 * * * *", "# only comment", "", true).is_err());
        assert!(doc.upsert(None, "0 * * * *", "/usr/bin/true # inline", "note", true).is_err());
        assert!(doc.upsert(None, "0 * * * *", "/usr/bin/true # inline", "", true).is_err());
        assert!(doc.upsert(None, "0 * * * *", "echo 'unclosed", "note", true).is_err());
        let id = doc
            .upsert(None, "0 * * * *", "echo \"# literal\"", "quoted", true)
            .expect("quoted # should round-trip");
        let reparsed = CrontabDoc::parse(&doc.serialize());
        assert_eq!(reparsed.tasks()[0].id, id);
        let before = doc.serialize();
        assert!(doc.upsert(Some(&id), "0 * * * *", "/usr/bin/true # bad", "note", true).is_err());
        assert_eq!(doc.serialize(), before);
        let esc_id = doc
            .upsert(None, "0 * * * *", r"echo \# literal", "escaped", true)
            .expect("escaped # should round-trip");
        assert_eq!(CrontabDoc::parse(&doc.serialize()).tasks()[1].id, esc_id);
        let pct_id = doc
            .upsert(None, "0 * * * *", "cat%stdin # body", "", true)
            .expect("unescaped % without comment should round-trip");
        assert_eq!(CrontabDoc::parse(&doc.serialize()).tasks()[2].id, pct_id);
        let esc_pct_id = doc
            .upsert(None, "0 * * * *", r"date +\%Y", "year", true)
            .expect("escaped % with comment should round-trip");
        assert_eq!(CrontabDoc::parse(&doc.serialize()).tasks()[3].id, esc_pct_id);
    }
}
