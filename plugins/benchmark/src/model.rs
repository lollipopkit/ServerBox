//! Pure YABS command builders, poll parser, lenient JSON result parser,
//! cost estimator, and Markdown formatter. Zero host crate or regex deps.

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const UPSTREAM_VERSION: &str = "v2026-07-24";
pub const UPSTREAM_COMMIT: &str = "f8c6a48cd6ff85b54c5cd2504f0807462dc58938";
pub const UPSTREAM_URL: &str = "https://github.com/masonr/yet-another-bench-script";

pub const SCRIPT_ASSET_B64: &str = include_str!("../assets/yabs.b64");

pub const BASE_DIR: &str = "$HOME/.config/server_box/bench";
pub const RUN_DIR_NAME: &str = ".server_box_bench";
pub const OWNER_FILE: &str = "owner";
pub const START_FILE: &str = "start";

pub const SCRIPT_PRESENT: &str = "SBM_BENCH_SCRIPT_OK";
pub const SCRIPT_MISSING: &str = "SBM_BENCH_SCRIPT_MISSING";
pub const BASH_PRESENT: &str = "SBM_BENCH_BASH_OK";
pub const BASH_MISSING: &str = "SBM_BENCH_BASH_MISSING";
pub const SCRIPT_INSTALLED: &str = "SBM_BENCH_SCRIPT_INSTALLED";
pub const STARTED: &str = "SBM_BENCH_STARTED";
pub const STATE_MARKER: &str = "SBM_BENCH_STATE";
pub const JSON_MARKER: &str = "SBM_BENCH_JSON";
pub const PS_MARKER: &str = "SBM_BENCH_PS";
pub const LOG_MARKER: &str = "SBM_BENCH_LOG";
pub const CANCELLED: &str = "SBM_BENCH_CANCELLED";
pub const CANCEL_FAILED: &str = "SBM_BENCH_CANCEL_FAILED";
pub const CANCELLED_EXIT_CODE: i32 = 143;
pub const NOT_OURS: &str = "SBM_BENCH_NOT_OURS";
pub const CLEANED: &str = "SBM_BENCH_CLEANED";

pub const HISTORY_LIMIT: usize = 50;
pub const MAX_KV_BUDGET_BYTES: usize = 180 * 1024;
pub const LOG_STORE_BYTES: usize = 24 * 1024;
pub const OLD_LOG_STORE_BYTES: usize = 4 * 1024;
pub const LOG_TAIL_BYTES: usize = 32 * 1024;
pub const MAX_LOG_LINES_UI: usize = 1000;
pub const MAX_COPY_BYTES: usize = 200 * 1024;
pub const MAX_WORK_DIR: usize = 4096;
pub const DISK_FREE_BYTES: u64 = 2 * 1024 * 1024 * 1024;

pub const IDENTITY_CHECK: &str = r#"st=`cat "$d/start" 2>/dev/null | tr -dc '0-9'`
same() {
  [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null || return 1
  if [ -d /proc ]; then
    [ -n "$st" ] && [ -r "/proc/$p/stat" ] || return 1
    n=`sed 's/^.*) //' "/proc/$p/stat" 2>/dev/null | awk '{print $20}'`
    [ "$n" = "$st" ]
  else
    return 0
  fi
}"#;

/// Self-contained standard Base64 decoder (ignores ASCII whitespace).
pub fn decode_asset(encoded: &str) -> Option<String> {
    let mut out = Vec::with_capacity(encoded.len() * 3 / 4);
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    let mut pad_seen = false;
    for b in encoded.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            pad_seen = true;
            continue;
        }
        if pad_seen {
            return None;
        }
        let val = match b {
            b'A'..=b'Z' => b - b'A',
            b'a'..=b'z' => b - b'a' + 26,
            b'0'..=b'9' => b - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        buf = (buf << 6) | u32::from(val);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    if bits >= 6 {
        return None;
    }
    String::from_utf8(out).ok()
}

pub use sbm_plugin_sdk::shell::{quote_path_unix as quote_path, quote_unix as shell_quote};


pub fn script_file_name() -> String {
    format!("yabs_{UPSTREAM_VERSION}.sh")
}

pub fn script_path() -> String {
    format!("{BASE_DIR}/{}", script_file_name())
}

fn strip_trailing_slashes(path: &str) -> &str {
    let bytes = path.as_bytes();
    let mut end = bytes.len();
    while end > 1 && bytes[end - 1] == b'/' {
        end -= 1;
    }
    &path[..end]
}

pub fn run_dir(work_dir: &str) -> String {
    let work = work_dir.trim();
    if work.is_empty() {
        return format!("{BASE_DIR}/run");
    }
    format!("{}/{}", strip_trailing_slashes(work), RUN_DIR_NAME)
}

pub fn validate_work_dir(work_dir: &str) -> Result<(), String> {
    validate_work_dir_localized(work_dir, sbm_plugin_sdk::i18n::Lang::En).map_err(str::to_string)
}

pub fn validate_work_dir_localized(
    work_dir: &str,
    lang: sbm_plugin_sdk::i18n::Lang,
) -> Result<(), &'static str> {
    let t = crate::l10n::L10n(lang);
    let trimmed = work_dir.trim();
    if trimmed.is_empty() {
        return Ok(());
    }
    if trimmed.len() > MAX_WORK_DIR {
        return Err(t.err_work_dir_too_long());
    }
    if trimmed.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return Err(t.err_work_dir_control_chars());
    }
    if trimmed.starts_with('-') {
        return Err(t.err_work_dir_leading_dash());
    }
    if !trimmed.starts_with('/') && !trimmed.starts_with("$HOME/") {
        return Err(t.err_work_dir_not_absolute());
    }
    if trimmed.split('/').any(|seg| seg == "..") {
        return Err(t.err_work_dir_parent_ref());
    }
    let normalized = strip_trailing_slashes(trimmed);
    if matches!(normalized, "/" | "/tmp" | "/var/tmp" | "/dev/shm") {
        return Err(t.err_work_dir_shared_temp());
    }
    Ok(())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum GeekbenchVersion {
    V4,
    V5,
    V6,
    V7,
}

impl GeekbenchVersion {
    pub fn from_str_lenient(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "v4" | "4" => Self::V4,
            "v5" | "5" => Self::V5,
            "v7" | "7" => Self::V7,
            _ => Self::V6,
        }
    }

    pub fn digit(self) -> u8 {
        match self {
            Self::V4 => 4,
            Self::V5 => 5,
            Self::V6 => 6,
            Self::V7 => 7,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::V4 => "v4",
            Self::V5 => "v5",
            Self::V6 => "v6",
            Self::V7 => "v7",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct BenchOptions {
    pub disk: bool,
    pub network: bool,
    pub reduced_network: bool,
    pub cpu: bool,
    pub geekbench_version: GeekbenchVersion,
    pub ip_info: bool,
    pub prefer_precompiled_binaries: bool,
    pub work_dir: String,
}

impl Default for BenchOptions {
    fn default() -> Self {
        Self {
            disk: true,
            network: true,
            reduced_network: true,
            cpu: false,
            geekbench_version: GeekbenchVersion::V6,
            ip_info: false,
            prefer_precompiled_binaries: false,
            work_dir: String::new(),
        }
    }
}

impl BenchOptions {
    pub fn is_system_info_only(&self) -> bool {
        !self.disk && !self.network && !self.cpu
    }

    pub fn flags(&self) -> Vec<String> {
        let mut flags = Vec::new();
        if self.prefer_precompiled_binaries {
            flags.push("-b".to_string());
        }
        if !self.disk {
            flags.push("-f".to_string());
        }
        if !self.network {
            flags.push("-i".to_string());
        }
        if self.network && self.reduced_network {
            flags.push("-r".to_string());
        }
        if !self.ip_info {
            flags.push("-n".to_string());
        }
        if self.cpu {
            flags.push(format!("-{}", self.geekbench_version.digit()));
        } else {
            flags.push("-g".to_string());
        }
        flags
    }

    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if self.disk {
            parts.push("Disk (fio)".to_string());
        }
        if self.network {
            parts.push(if self.reduced_network {
                "Net (3 loc)".to_string()
            } else {
                "Net (7 loc)".to_string()
            });
        }
        if self.cpu {
            parts.push(format!("GB{}", self.geekbench_version.digit()));
        }
        if parts.is_empty() {
            "System info only".to_string()
        } else {
            parts.join(" · ")
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct BenchEstimate {
    pub minutes: u32,
    pub traffic_bytes: u64,
    pub required_free_bytes: Option<u64>,
}

pub fn estimate(options: &BenchOptions) -> BenchEstimate {
    let locations = if options.reduced_network { 3.0 } else { 7.0 };
    let mut total = 1.0_f64;
    if options.disk {
        total += 3.0;
    }
    if options.network {
        total += locations * 0.6 * 2.0;
    }
    if options.cpu {
        total += 6.0;
    }
    let traffic_bytes = if options.network {
        (locations * 2.0 * 2.0 * 15.0 * 1e9 / 8.0) as u64
    } else {
        0
    };
    BenchEstimate {
        minutes: total.ceil() as u32,
        traffic_bytes,
        required_free_bytes: options.disk.then_some(DISK_FREE_BYTES),
    }
}

pub fn format_bytes(bytes: u64) -> String {
    sbm_plugin_sdk::text::format_bytes_iec(bytes, &[0, 0, 1, 2, 2])
}

pub fn format_decimal_bytes(bytes: f64) -> String {
    if bytes >= 1e9 {
        format!("{:.2} GB/s", bytes / 1e9)
    } else if bytes >= 1e6 {
        format!("{:.1} MB/s", bytes / 1e6)
    } else if bytes >= 1e3 {
        format!("{:.0} KB/s", bytes / 1e3)
    } else {
        format!("{bytes:.0} B/s")
    }
}

// --- Shell commands (run via `shell::exec`, which already wraps in `sh -c`) ---

pub fn probe_script() -> String {
    format!(
        "uname -s; [ -s {path} ] && echo {SCRIPT_PRESENT} || echo {SCRIPT_MISSING}; \
         command -v bash >/dev/null 2>&1 && echo {BASH_PRESENT} || echo {BASH_MISSING}",
        path = quote_path(&script_path())
    )
}

pub fn install_script() -> String {
    let path = quote_path(&script_path());
    let dir = quote_path(BASE_DIR);
    format!(
        "umask 077 && dir={dir} && path={path} && mkdir -p -- \"$dir\" \
         && [ ! -L \"$dir\" ] && [ -O \"$dir\" ] \
         && tmp=\"$dir/.yabs.tmp.$$\" \
         && {{ cat > \"$tmp\" && chmod +x -- \"$tmp\" && mv -f -- \"$tmp\" \"$path\" && echo {SCRIPT_INSTALLED}; }} \
         || {{ rm -f -- \"$tmp\"; exit 1; }}"
    )
}

pub fn launcher(options: &BenchOptions) -> String {
    let args = std::iter::once(quote_path(&script_path()))
        .chain(options.flags().iter().map(|f| shell_quote(f)))
        .chain([shell_quote("-w"), shell_quote("out.json")])
        .collect::<Vec<_>>()
        .join(" ");
    format!(
        "#!/bin/sh\n\
         # Generated by ServerBox serverbox.benchmark. Removed with the run directory.\n\
         cd -- \"$(dirname -- \"$0\")\" || exit 1\n\
         echo $$ > pid\n\
         sed 's/^.*) //' /proc/$$/stat 2>/dev/null | awk '{{print $20}}' > {START_FILE}\n\
         {args} > log 2>&1\n\
         echo $? > exit\n"
    )
}

pub fn start_script(options: &BenchOptions, run_id: &str) -> String {
    let dir = quote_path(&run_dir(&options.work_dir));
    format!(
        "umask 077 && d={dir} && mkdir -p -- \"$d\" \
         && [ ! -L \"$d\" ] && [ -d \"$d\" ] && [ -O \"$d\" ] && chmod 700 -- \"$d\" \
         && cd -- \"$d\" \
         && rm -f -- run.sh out.json log exit pid {START_FILE} {OWNER_FILE} \
         && cat > run.sh && chmod +x -- run.sh \
         && printf %s {} > {OWNER_FILE} \
         && {{ if command -v setsid >/dev/null 2>&1; then \
         setsid ./run.sh >/dev/null 2>&1 </dev/null & \
         else nohup ./run.sh >/dev/null 2>&1 </dev/null & fi; }} \
         && echo {STARTED}",
        shell_quote(run_id)
    )
}

pub fn poll_script(dir_path: &str) -> String {
    let dir = quote_path(dir_path);
    format!(
        r#"d={dir}
e=`cat "$d/exit" 2>/dev/null | tr -dc '0-9-'`
p=`cat "$d/pid" 2>/dev/null | tr -dc '0-9'`
{IDENTITY_CHECK}
a=0
if [ -n "$p" ] && same && kill -0 "$p" 2>/dev/null; then a=1; fi
s=0
if [ -d "$d" ]; then s=1; fi
f=0
if [ -f "$d/pid" ]; then f=1; fi
echo "{STATE_MARKER} exit=$e alive=$a started=$s pid=$f"
echo {JSON_MARKER}
cat "$d/out.json" 2>/dev/null
echo
echo {PS_MARKER}
if [ -n "$p" ] && same; then
  if [ -d /proc ]; then
    for e in /proc/[0-9]*; do
      [ -r "$e/stat" ] || continue
      pg=`sed 's/^.*) //' "$e/stat" 2>/dev/null | awk '{{print $3}}'`
      [ "$pg" = "$p" ] || continue
      c=`tr '\0' ' ' < "$e/cmdline" 2>/dev/null`
      [ -n "$c" ] || c=`sed -n 's/^Name:[[:space:]]*//p' "$e/status" 2>/dev/null`
      echo "${{e#/proc/}} $c"
    done
  else
    ps -o pid=,args= -p "$p" 2>/dev/null || true
  fi
fi
echo {LOG_MARKER}
tail -c 262144 "$d/log" 2>/dev/null || true
"#
    )
}

pub fn cancel_script(dir_path: &str) -> String {
    let dir = quote_path(dir_path);
    format!(
        r#"d={dir}
p=`cat "$d/pid" 2>/dev/null | tr -dc '0-9'`
{IDENTITY_CHECK}
is_alive() {{
  [ -n "$1" ] && kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/stat" ]; then
    _z=`sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{{print $1}}'`
    [ "$_z" != "Z" ]
  else
    return 0
  fi
}}
proc_start() {{
  sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{{print $20}}'
}}
pair_matches() {{
  _pid="${{1%%:*}}"
  _st="${{1#*:}}"
  [ -n "$_pid" ] && is_alive "$_pid" || return 1
  if [ -d /proc ]; then
    [ -n "$_st" ] && [ "`proc_start "$_pid"`" = "$_st" ]
  else
    return 0
  fi
}}
collect_tree() {{
  if [ -d /proc ]; then
    printf '%s\n' /proc/[0-9]*/stat | awk -v root="$1" '
      {{
        path = $0
        if ((getline line < path) <= 0) {{ close(path); next }}
        close(path)
        n0 = index(line, " ")
        if (n0 <= 1) next
        pid = substr(line, 1, n0 - 1)
        rest = line
        if (sub(/^.*\) /, "", rest) == 0) next
        split(rest, f, " ")
        if (pid !~ /^[0-9]+$/ || f[2] !~ /^[0-9]+$/) next
        start[pid] = f[20]
        children[f[2]] = (children[f[2]] ? children[f[2]] " " : "") pid
      }}
      END {{
        if (!(root in start)) exit
        q[1] = root
        seen[root] = 1
        head = 1
        tail = 1
        out = ""
        while (head <= tail) {{
          cur = q[head++]
          pair = cur ":" start[cur]
          out = (out == "" ? pair : pair " " out)
          n = split(children[cur], ch, " ")
          for (i = 1; i <= n; i++) {{
            cp = ch[i]
            if (cp != "" && !(cp in seen)) {{
              seen[cp] = 1
              q[++tail] = cp
            }}
          }}
        }}
        printf "%s", out
      }}
    ' 2>/dev/null
  elif command -v pgrep >/dev/null 2>&1; then
    _q="$1"
    _seen=" $1 "
    _out=""
    while [ -n "$_q" ]; do
      _cur="${{_q%% *}}"
      if [ "$_cur" = "$_q" ]; then _q=""; else _q="${{_q#* }}"; fi
      _out="${{_cur}}:${{_out:+ $_out}}"
      for _cp in `pgrep -P "$_cur" 2>/dev/null`; do
        case "$_seen" in *" $_cp "*) ;; *) _seen="$_seen$_cp "; _q="${{_q:+$_q }}$_cp";; esac
      done
    done
    printf '%s' "$_out"
  else
    printf '%s:' "$1"
  fi
}}
if [ -n "$p" ] && same; then
  pg=`sed 's/^.*) //' "/proc/$p/stat" 2>/dev/null | awk '{{print $3}}'`
  if [ -n "$pg" ] && [ "$pg" = "$p" ]; then
    targets=""
    kill -TERM -"$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
  else
    targets=`collect_tree "$p"`
    for _pair in $targets; do
      pair_matches "$_pair" && kill -TERM "${{_pair%%:*}}" 2>/dev/null || true
    done
  fi
  sleep 2
  if [ -n "$pg" ] && [ "$pg" = "$p" ]; then
    if kill -0 -"$p" 2>/dev/null; then
      kill -KILL -"$p" 2>/dev/null || true
      sleep 1
      if kill -0 -"$p" 2>/dev/null; then
        echo {CANCEL_FAILED}
        exit 1
      fi
    fi
  elif same; then
    for _pair in `collect_tree "$p"`; do
      case " $targets " in *" $_pair "*) ;; *) targets="$_pair $targets";; esac
    done
  fi
  if [ -z "$pg" ] || [ "$pg" != "$p" ]; then
    _need_kill=0
    for _pair in $targets; do
      if pair_matches "$_pair"; then
        _need_kill=1
        kill -KILL "${{_pair%%:*}}" 2>/dev/null || true
      fi
    done
    if [ "$_need_kill" -eq 1 ]; then
      sleep 1
      for _pair in $targets; do
        if pair_matches "$_pair"; then
          echo {CANCEL_FAILED}
          exit 1
        fi
      done
    fi
  fi
fi
[ -f "$d/exit" ] || echo {CANCELLED_EXIT_CODE} > "$d/exit"
echo {CANCELLED}
"#
    )
}

pub fn cleanup_script(dir_path: &str, run_id: &str) -> Option<String> {
    let leaf_ok = dir_path.ends_with(&format!("/{RUN_DIR_NAME}")) || dir_path == run_dir("");
    if !leaf_ok {
        return None;
    }
    let dir = quote_path(dir_path);
    Some(format!(
        "d={dir}\n\
         if [ ! -L \"$d\" ] && [ -O \"$d\" ] && [ \"`cat \"$d/{OWNER_FILE}\" 2>/dev/null`\" = {} ]; then\n  \
         rm -rf -- \"$d\" && echo {CLEANED}\n\
         else\n  echo {NOT_OURS}\n\
         fi\n",
        shell_quote(run_id)
    ))
}

pub fn now_iso_script() -> &'static str {
    "date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date +%s"
}

// --- Poll parsing ---

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BenchPollState {
    pub answered: bool,
    pub exit_code: Option<i32>,
    pub alive: bool,
    pub dir_exists: bool,
    pub launcher_started: bool,
    pub log: String,
    pub processes: String,
    pub result_json: Option<String>,
}

impl BenchPollState {
    pub fn finished(&self) -> bool {
        self.answered && self.exit_code.is_some() && !self.alive
    }

    pub fn died_without_reporting(&self) -> bool {
        self.answered
            && self.dir_exists
            && self.launcher_started
            && !self.alive
            && self.exit_code.is_none()
    }

    pub fn parse(output: &str) -> Self {
        let mut lines: Vec<(usize, usize, &str)> = Vec::new();
        let mut offset = 0usize;
        for segment in output.split_inclusive('\n') {
            let content = segment.trim_end_matches(['\r', '\n']);
            let start = offset;
            offset += segment.len();
            lines.push((start, offset, content));
        }

        let Some(state_pos) = lines.iter().position(|(_, _, line)| {
            line.strip_prefix(STATE_MARKER)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with(' '))
        }) else {
            return Self::default();
        };
        let state_line = lines[state_pos].2;

        let field = |name: &str| -> Option<i32> {
            let prefix = format!("{name}=");
            let rest = state_line
                .split_whitespace()
                .find_map(|tok| tok.strip_prefix(&prefix))?;
            if rest.is_empty() || rest == "-" {
                return None;
            }
            rest.parse().ok()
        };

        let find_marker = |from: usize, marker: &str| -> Option<usize> {
            lines[from..]
                .iter()
                .position(|(_, _, line)| *line == marker)
                .map(|rel| from + rel)
        };

        let json_pos = find_marker(state_pos + 1, JSON_MARKER);
        let ps_pos = find_marker(json_pos.map_or(state_pos + 1, |i| i + 1), PS_MARKER);
        let log_pos = find_marker(
            ps_pos.or(json_pos).map_or(state_pos + 1, |i| i + 1),
            LOG_MARKER,
        );

        let result_json = json_pos.and_then(|idx| {
            let start = lines[idx].1;
            let end = ps_pos.or(log_pos).map_or(output.len(), |i| lines[i].0);
            let text = output[start.min(end)..end].trim();
            (!text.is_empty()).then(|| text.to_string())
        });

        let processes = ps_pos.map_or(String::new(), |idx| {
            let start = lines[idx].1;
            let end = log_pos.map_or(output.len(), |i| lines[i].0);
            output[start.min(end)..end].trim().to_string()
        });

        let log = log_pos.map_or(String::new(), |idx| {
            output[lines[idx].1.min(output.len())..]
                .trim_start()
                .to_string()
        });

        Self {
            answered: true,
            exit_code: field("exit"),
            alive: field("alive") == Some(1),
            dir_exists: field("started") == Some(1),
            launcher_started: field("pid") != Some(0),
            log,
            processes,
            result_json,
        }
    }
}

pub fn cap_log(log: &str, max_bytes: usize) -> String {
    if log.len() <= max_bytes {
        return log.to_string();
    }
    let marker = format!(
        "\n... [truncated {} bytes] ...\n",
        log.len().saturating_sub(max_bytes)
    );
    if max_bytes <= marker.len() {
        let mut end = max_bytes;
        while end > 0 && !log.is_char_boundary(end) {
            end -= 1;
        }
        return log[..end].to_string();
    }
    let avail = max_bytes - marker.len();
    let half = avail / 2;
    let mut head_end = half;
    while head_end > 0 && !log.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let tail_budget = avail - head_end;
    let mut tail_start = log.len().saturating_sub(tail_budget);
    while tail_start < log.len() && !log.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    format!("{}{marker}{}", &log[..head_end], &log[tail_start..])
}

pub fn last_lines_capped(text: &str, max_bytes: usize, max_lines: usize) -> Vec<String> {
    let tail = log_tail(text, max_bytes);
    let mut rev: Vec<String> = tail.lines().rev().take(max_lines).map(ToString::to_string).collect();
    rev.reverse();
    rev
}

pub fn log_tail(log: &str, max_bytes: usize) -> &str {
    if log.len() <= max_bytes {
        return log;
    }
    let mut start = log.len() - max_bytes;
    while start < log.len() && !log.is_char_boundary(start) {
        start += 1;
    }
    &log[start..]
}

// --- Lenient YABS JSON parser ---

fn lenient_str(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Number(n)) => n.to_string(),
        Some(Value::Bool(b)) => b.to_string(),
        _ => String::new(),
    }
}

fn finite_f64_to_i64(f: f64) -> Option<i64> {
    if !f.is_finite() {
        return None;
    }
    let rounded = f.round();
    if rounded >= i64::MIN as f64 && rounded < 9_223_372_036_854_775_808.0 {
        Some(rounded as i64)
    } else {
        None
    }
}

fn lenient_i64(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::Number(n)) => n.as_i64().or_else(|| n.as_f64().and_then(finite_f64_to_i64)),
        Some(Value::String(s)) => {
            let t = s.trim();
            t.parse::<i64>()
                .ok()
                .or_else(|| t.parse::<f64>().ok().and_then(finite_f64_to_i64))
        }
        _ => None,
    }
}

fn lenient_f64(v: Option<&Value>) -> Option<f64> {
    match v {
        Some(Value::Number(n)) => n.as_f64().filter(|f| f.is_finite()),
        Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|f| f.is_finite()),
        _ => None,
    }
}

fn lenient_bool(v: Option<&Value>) -> bool {
    match v {
        Some(Value::Bool(b)) => *b,
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0) != 0,
        Some(Value::String(s)) => matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "true" | "1" | "yes" | "enabled" | "online"
        ),
        _ => false,
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct YabsFio {
    pub bs: String,
    pub speed_r: Option<f64>,
    pub iops_r: Option<f64>,
    pub speed_w: Option<f64>,
    pub iops_w: Option<f64>,
    pub speed_rw: Option<f64>,
    pub iops_rw: Option<f64>,
    pub speed_units: String,
}

impl YabsFio {
    fn scale_speed(&self, value: Option<f64>) -> Option<f64> {
        let v = value.filter(|v| v.is_finite())?;
        let mul = match self.speed_units.to_ascii_lowercase().as_str() {
            "kbps" => 1e3,
            "mbps" => 1e6,
            "gbps" => 1e9,
            "bps" | "" => 1.0,
            _ => return None,
        };
        let res = v * mul;
        res.is_finite().then_some(res)
    }

    pub fn total_bytes_per_sec(&self) -> Option<f64> {
        self.scale_speed(self.speed_rw)
    }

    pub fn read_bytes_per_sec(&self) -> Option<f64> {
        self.scale_speed(self.speed_r)
    }

    pub fn write_bytes_per_sec(&self) -> Option<f64> {
        self.scale_speed(self.speed_w)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct YabsIperf {
    pub mode: String,
    pub provider: String,
    pub loc: String,
    pub send: String,
    pub recv: String,
    pub latency: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct YabsGeekbench {
    pub version: Option<i64>,
    pub single: Option<i64>,
    pub multi: Option<i64>,
    pub url: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct YabsIpInfo {
    pub isp: String,
    pub asn: String,
    pub org: String,
    pub city: String,
    pub region: String,
    pub country: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct YabsParsed {
    pub version: String,
    pub time: String,
    pub arch: String,
    pub distro: String,
    pub kernel: String,
    pub vm: String,
    pub ipv4: bool,
    pub ipv6: bool,
    pub cpu_model: String,
    pub cpu_cores: Option<i64>,
    pub cpu_freq: String,
    pub cpu_aes: bool,
    pub cpu_virt: bool,
    pub ram_bytes: Option<u64>,
    pub swap_bytes: Option<u64>,
    pub disk_bytes: Option<u64>,
    pub partition: Option<String>,
    pub fio: Vec<YabsFio>,
    pub iperf: Vec<YabsIperf>,
    pub geekbench: Vec<YabsGeekbench>,
    pub ip_info: Option<YabsIpInfo>,
}

fn mem_to_bytes(val: Option<i64>, units: &str) -> Option<u64> {
    let v = val.filter(|&n| n >= 0)? as u64;
    let mul: u64 = match units.trim().to_ascii_lowercase().as_str() {
        "kib" => 1024,
        "mib" => 1024 * 1024,
        "gib" => 1024 * 1024 * 1024,
        "kb" => 1000,
        "mb" => 1_000_000,
        "gb" => 1_000_000_000,
        "b" | "" => 1,
        _ => return None,
    };
    v.checked_mul(mul)
}

pub fn parse_yabs_json(raw: &str) -> Option<YabsParsed> {
    let root: Value = serde_json::from_str(raw.trim()).ok()?;
    let obj = root.as_object()?;
    let os = obj.get("os").and_then(Value::as_object);
    let net = obj.get("net").and_then(Value::as_object);
    let cpu = obj.get("cpu").and_then(Value::as_object);
    let mem = obj.get("mem").and_then(Value::as_object);

    let ram_units = mem
        .map(|m| lenient_str(m.get("ram_units")))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "KiB".to_string());
    let swap_units = mem
        .map(|m| lenient_str(m.get("swap_units")))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "KiB".to_string());
    let disk_units = mem
        .map(|m| lenient_str(m.get("disk_units")))
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "KB".to_string());

    let mut fio = Vec::new();
    if let Some(arr) = obj.get("fio").and_then(Value::as_array) {
        for item in arr {
            if let Some(m) = item.as_object() {
                let units = lenient_str(m.get("speed_units"));
                fio.push(YabsFio {
                    bs: lenient_str(m.get("bs")),
                    speed_r: lenient_f64(m.get("speed_r")),
                    iops_r: lenient_f64(m.get("iops_r")),
                    speed_w: lenient_f64(m.get("speed_w")),
                    iops_w: lenient_f64(m.get("iops_w")),
                    speed_rw: lenient_f64(m.get("speed_rw")),
                    iops_rw: lenient_f64(m.get("iops_rw")),
                    speed_units: if units.is_empty() {
                        "KBps".to_string()
                    } else {
                        units
                    },
                });
            }
        }
    }

    let mut iperf = Vec::new();
    if let Some(arr) = obj.get("iperf").and_then(Value::as_array) {
        for item in arr {
            if let Some(m) = item.as_object() {
                iperf.push(YabsIperf {
                    mode: lenient_str(m.get("mode")),
                    provider: lenient_str(m.get("provider")),
                    loc: lenient_str(m.get("loc")),
                    send: lenient_str(m.get("send")),
                    recv: lenient_str(m.get("recv")),
                    latency: lenient_str(m.get("latency")),
                });
            }
        }
    }

    let mut geekbench = Vec::new();
    if let Some(arr) = obj.get("geekbench").and_then(Value::as_array) {
        for item in arr {
            if let Some(m) = item.as_object() {
                geekbench.push(YabsGeekbench {
                    version: lenient_i64(m.get("version")),
                    single: lenient_i64(m.get("single")),
                    multi: lenient_i64(m.get("multi")),
                    url: lenient_str(m.get("url")),
                });
            }
        }
    }

    let ip_info = obj
        .get("ip_info")
        .and_then(Value::as_object)
        .map(|m| YabsIpInfo {
            isp: lenient_str(m.get("isp")),
            asn: lenient_str(m.get("asn")),
            org: lenient_str(m.get("org")),
            city: lenient_str(m.get("city")),
            region: lenient_str(m.get("region")),
            country: lenient_str(m.get("country")),
        });

    let partition = obj
        .get("partition")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    Some(YabsParsed {
        version: lenient_str(obj.get("version")),
        time: lenient_str(obj.get("time")),
        arch: os.map(|o| lenient_str(o.get("arch"))).unwrap_or_default(),
        distro: os.map(|o| lenient_str(o.get("distro"))).unwrap_or_default(),
        kernel: os.map(|o| lenient_str(o.get("kernel"))).unwrap_or_default(),
        vm: os.map(|o| lenient_str(o.get("vm"))).unwrap_or_default(),
        ipv4: net.map(|n| lenient_bool(n.get("ipv4"))).unwrap_or(false),
        ipv6: net.map(|n| lenient_bool(n.get("ipv6"))).unwrap_or(false),
        cpu_model: cpu.map(|c| lenient_str(c.get("model"))).unwrap_or_default(),
        cpu_cores: cpu.and_then(|c| lenient_i64(c.get("cores"))),
        cpu_freq: cpu.map(|c| lenient_str(c.get("freq"))).unwrap_or_default(),
        cpu_aes: cpu.map(|c| lenient_bool(c.get("aes"))).unwrap_or(false),
        cpu_virt: cpu.map(|c| lenient_bool(c.get("virt"))).unwrap_or(false),
        ram_bytes: mem.and_then(|m| mem_to_bytes(lenient_i64(m.get("ram")), &ram_units)),
        swap_bytes: mem.and_then(|m| mem_to_bytes(lenient_i64(m.get("swap")), &swap_units)),
        disk_bytes: mem.and_then(|m| mem_to_bytes(lenient_i64(m.get("disk")), &disk_units)),
        partition,
        fio,
        iperf,
        geekbench,
        ip_info,
    })
}

impl YabsParsed {
    pub fn headline(&self) -> String {
        let mut parts = Vec::new();
        if let Some(f4k) = self.fio.iter().find(|f| f.bs.eq_ignore_ascii_case("4k"))
            && let Some(bps) = f4k.total_bytes_per_sec()
        {
            parts.push(format!("4k {}", format_decimal_bytes(bps)));
        }
        if let Some(f1m) = self.fio.iter().find(|f| f.bs.eq_ignore_ascii_case("1m"))
            && let Some(bps) = f1m.total_bytes_per_sec()
        {
            parts.push(format!("1M {}", format_decimal_bytes(bps)));
        }
        if let Some(gb) = self.geekbench.first()
            && let (Some(s), Some(m)) = (gb.single, gb.multi)
        {
            let ver = gb.version.unwrap_or(6);
            parts.push(format!("GB{ver} {s}/{m}"));
        }
        if !self.iperf.is_empty() && parts.len() < 3 {
            parts.push(format!("{} iperf", self.iperf.len()));
        }
        if parts.is_empty() {
            if !self.cpu_model.is_empty() {
                return self.cpu_model.clone();
            }
            return "System info collected".to_string();
        }
        parts.join(" · ")
    }

    pub fn to_markdown(&self, started_at: &str) -> String {
        let mut md = String::new();
        md.push_str(&format!("# YABS Benchmark ({started_at})\n\n"));
        if !self.distro.is_empty() || !self.cpu_model.is_empty() {
            md.push_str("## System\n");
            if !self.distro.is_empty() {
                md.push_str(&format!("- **OS**: {} ({})\n", self.distro, self.arch));
            }
            if !self.kernel.is_empty() {
                md.push_str(&format!("- **Kernel**: {}\n", self.kernel));
            }
            if !self.cpu_model.is_empty() {
                let cores = self
                    .cpu_cores
                    .map(|c| format!(" ({c} cores @ {})", self.cpu_freq))
                    .unwrap_or_default();
                md.push_str(&format!("- **CPU**: {}{cores}\n", self.cpu_model));
            }
            if let Some(ram) = self.ram_bytes {
                md.push_str(&format!("- **RAM**: {}\n", format_bytes(ram)));
            }
            if let Some(disk) = self.disk_bytes {
                md.push_str(&format!("- **Disk**: {}\n", format_bytes(disk)));
            }
            if !self.vm.is_empty() {
                md.push_str(&format!("- **VM**: {}\n", self.vm));
            }
            md.push('\n');
        }
        if !self.fio.is_empty() {
            md.push_str("## Disk (fio)\n\n| Block | Read | Write | Total | IOPS |\n| --- | --- | --- | --- | --- |\n");
            for f in &self.fio {
                let r = f
                    .read_bytes_per_sec()
                    .map(format_decimal_bytes)
                    .unwrap_or_else(|| "—".into());
                let w = f
                    .write_bytes_per_sec()
                    .map(format_decimal_bytes)
                    .unwrap_or_else(|| "—".into());
                let t = f
                    .total_bytes_per_sec()
                    .map(format_decimal_bytes)
                    .unwrap_or_else(|| "—".into());
                let iops = f
                    .iops_rw
                    .map(|v| format!("{v:.0}"))
                    .unwrap_or_else(|| "—".into());
                md.push_str(&format!("| {} | {r} | {w} | {t} | {iops} |\n", f.bs));
            }
            md.push('\n');
        }
        if !self.iperf.is_empty() {
            md.push_str("## Network (iperf3)\n\n| Mode | Provider | Location | Send | Recv | Latency |\n| --- | --- | --- | --- | --- | --- |\n");
            for i in &self.iperf {
                md.push_str(&format!(
                    "| {} | {} | {} | {} | {} | {} |\n",
                    i.mode, i.provider, i.loc, i.send, i.recv, i.latency
                ));
            }
            md.push('\n');
        }
        if !self.geekbench.is_empty() {
            md.push_str("## CPU (Geekbench)\n\n");
            for g in &self.geekbench {
                let v = g.version.unwrap_or(6);
                let s = g.single.map(|n| n.to_string()).unwrap_or_else(|| "—".into());
                let m = g.multi.map(|n| n.to_string()).unwrap_or_else(|| "—".into());
                md.push_str(&format!("- **Geekbench {v}**: Single {s} / Multi {m}"));
                if !g.url.is_empty() {
                    md.push_str(&format!(" — {}", g.url));
                }
                md.push('\n');
            }
            md.push('\n');
        }
        if let Some(ip) = &self.ip_info {
            md.push_str("## IP Info\n");
            if !ip.isp.is_empty() {
                md.push_str(&format!("- **ISP**: {} ({})\n", ip.isp, ip.asn));
            }
            if !ip.country.is_empty() {
                md.push_str(&format!(
                    "- **Location**: {}, {}, {}\n",
                    ip.city, ip.region, ip.country
                ));
            }
        }
        md
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BenchRunRecord {
    pub id: String,
    pub started_at: String,
    pub finished_at: Option<String>,
    /// `running` | `completed` | `failed` | `cancelled`
    pub status: String,
    pub options: BenchOptions,
    pub run_dir: String,
    pub exit_code: Option<i32>,
    pub error: String,
    pub result_json: Option<String>,
    pub log: String,
}

impl BenchRunRecord {
    pub fn parsed(&self) -> Option<YabsParsed> {
        self.result_json.as_deref().and_then(parse_yabs_json)
    }

    pub fn summary_line(&self) -> String {
        if let Some(p) = self.parsed() {
            return p.headline();
        }
        if !self.error.is_empty() {
            return format!("Error: {}", self.error);
        }
        self.options.summary()
    }
}

pub fn next_run_id(started_at: &str, existing: &[BenchRunRecord]) -> String {
    let stamp: String = started_at
        .chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .collect();
    let stem = format!(
        "bench_{}_",
        if stamp.is_empty() { "unknown" } else { &stamp }
    );
    let mut seq = existing
        .iter()
        .filter_map(|r| r.id.strip_prefix(&stem)?.parse::<usize>().ok())
        .max()
        .map_or(existing.len().saturating_add(1), |m| m.saturating_add(1));
    loop {
        let candidate = format!("{stem}{seq}");
        if !existing.iter().any(|r| r.id == candidate) {
            return candidate;
        }
        seq = seq.saturating_add(1);
    }
}

pub fn prune_runs(runs: &mut Vec<BenchRunRecord>) {
    if runs.len() <= HISTORY_LIMIT {
        return;
    }
    let mut kept = Vec::with_capacity(HISTORY_LIMIT);
    for run in runs.drain(..) {
        if run.status == "running" || kept.len() < HISTORY_LIMIT {
            kept.push(run);
        }
    }
    *runs = kept;
}

/// Ensures serialized `runs` stays strictly within `max_bytes` (fitting well
/// inside both hosts' 256 KiB KV ceiling) without dropping an active run.
pub fn fit_runs_to_budget(runs: &mut Vec<BenchRunRecord>, max_bytes: usize) -> Result<String, String> {
    prune_runs(runs);
    for (i, run) in runs.iter_mut().enumerate() {
        let cap = if i == 0 || run.status == "running" {
            LOG_STORE_BYTES
        } else {
            OLD_LOG_STORE_BYTES
        };
        if run.log.len() > cap {
            run.log = cap_log(&run.log, cap);
        }
    }
    let mut encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
    if encoded.len() <= max_bytes {
        return Ok(encoded);
    }

    // Pass 0: drop any single `result_json` that alone pushes its own record
    // (without logs) past `max_bytes` so it never evicts unrelated history or
    // breaks the KV ceiling on an active run.
    let mut dropped_oversized = false;
    for run in runs.iter_mut() {
        if run.result_json.is_some() {
            let saved_log = std::mem::take(&mut run.log);
            let single_len = serde_json::to_string(std::slice::from_ref(run))
                .map(|s| s.len())
                .unwrap_or(usize::MAX);
            run.log = saved_log;
            if single_len > max_bytes {
                run.result_json = None;
                dropped_oversized = true;
            }
        }
    }
    if dropped_oversized {
        encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
        if encoded.len() <= max_bytes {
            return Ok(encoded);
        }
    }

    // Pass 1: strip logs from oldest non-running records first.
    for i in (0..runs.len()).rev() {
        if runs[i].status != "running" && !runs[i].log.is_empty() {
            runs[i].log.clear();
            encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
            if encoded.len() <= max_bytes {
                return Ok(encoded);
            }
        }
    }

    // Pass 2: shrink active run's log if still over budget.
    for run in runs.iter_mut() {
        if !run.log.is_empty() {
            run.log = cap_log(&run.log, OLD_LOG_STORE_BYTES);
        }
    }
    encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
    if encoded.len() <= max_bytes {
        return Ok(encoded);
    }

    // Pass 3: evict oldest non-running history records until within budget.
    while encoded.len() > max_bytes {
        if let Some(pos) = runs.iter().rposition(|r| r.status != "running") {
            runs.remove(pos);
            encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
        } else {
            break;
        }
    }
    if encoded.len() > max_bytes {
        for run in runs.iter_mut() {
            run.log.clear();
        }
        encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
    }
    if encoded.len() > max_bytes {
        for run in runs.iter_mut() {
            if run.result_json.is_some() {
                run.result_json = None;
            }
        }
        encoded = serde_json::to_string(runs).map_err(|e| e.to_string())?;
    }
    if encoded.len() > max_bytes {
        return Err("Serialized benchmark history exceeds KV budget.".into());
    }
    Ok(encoded)
}

pub fn format_delta(base: f64, current: f64) -> String {
    if !base.is_finite() || !current.is_finite() || base <= 0.0 {
        return "—".to_string();
    }
    let pct = ((current - base) / base) * 100.0;
    if !pct.is_finite() {
        return "—".to_string();
    }
    if pct >= 0.0 {
        format!("+{pct:.1}%")
    } else {
        format!("{pct:.1}%")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn vendored_yabs_decodes_and_matches_upstream_version() {
        let decoded = decode_asset(SCRIPT_ASSET_B64).expect("yabs.b64 must decode to valid UTF-8");
        assert!(decoded.starts_with("#!/bin/bash"));
        assert!(decoded.contains(&format!("YABS_VERSION=\"{UPSTREAM_VERSION}\"")));
    }

    #[test]
    fn flags_and_launcher_carry_identity_check() {
        let opts = BenchOptions::default();
        assert_eq!(opts.flags(), vec!["-r", "-n", "-g"]);
        let l = launcher(&opts);
        assert!(l.starts_with("#!/bin/sh"));
        assert!(l.contains("echo $$ > pid"));
        assert!(l.contains(&format!("> {START_FILE}\n")));
        assert!(l.contains("'-w' 'out.json'"));
        assert_eq!(cancel_script(&run_dir("")).matches("same").count(), 3);
    }

    #[test]
    fn cleanup_refuses_foreign_paths() {
        assert!(cleanup_script("/home/me", "bench_1").is_none());
        assert!(cleanup_script("/tmp/run", "bench_1").is_none());
        let ok = cleanup_script(&run_dir(""), "bench_1").expect("default dir allowed");
        assert!(ok.contains(OWNER_FILE));
        let custom = cleanup_script(&run_dir("/mnt/data/"), "bench_1").expect("custom dir allowed");
        assert!(custom.contains("/mnt/data/.server_box_bench"));
    }

    #[test]
    fn poll_parser_handles_running_finished_and_truncated() {
        assert!(!BenchPollState::parse("garbage").answered);
        let sample = format!(
            "{STATE_MARKER} exit=0 alive=0 started=1 pid=1\n\
             {JSON_MARKER}\n{{\"version\":\"v2026\"}}\n\
             {PS_MARKER}\n\
             {LOG_MARKER}\nhello yabs\n"
        );
        let st = BenchPollState::parse(&sample);
        assert!(st.finished());
        assert_eq!(st.exit_code, Some(0));
        assert_eq!(st.result_json.as_deref(), Some("{\"version\":\"v2026\"}"));
        assert_eq!(st.log, "hello yabs\n");
    }

    #[test]
    fn lenient_yabs_parser_handles_mixed_types_and_markdown() {
        let raw = r#"{
            "version": "v2026-07-24",
            "os": {"arch": "x86_64", "distro": "Debian 12", "kernel": "6.8", "vm": "KVM"},
            "net": {"ipv4": true, "ipv6": "false"},
            "cpu": {"model": "AMD EPYC", "cores": "4", "freq": "2.4 GHz", "aes": 1, "virt": true},
            "mem": {"ram": "8192000", "ram_units": "KiB", "disk": 50000000, "disk_units": "KB"},
            "fio": [{"bs": "4k", "speed_r": 120000, "speed_w": "110000", "speed_rw": 230000, "iops_rw": 57500, "speed_units": "KBps"}],
            "geekbench": [{"version": 6, "single": "1400", "multi": 4800, "url": "https://browser.geekbench.com/v6/cpu/1"}]
        }"#;
        let parsed = parse_yabs_json(raw).expect("parse");
        assert_eq!(parsed.cpu_cores, Some(4));
        assert!(parsed.cpu_aes);
        assert!(parsed.ipv4 && !parsed.ipv6);
        assert_eq!(parsed.fio.len(), 1);
        assert!(parsed.headline().contains("4k 230.0 MB/s"));
        assert!(parsed.headline().contains("GB6 1400/4800"));
        let md = parsed.to_markdown("2026-12-14T00:00:00Z");
        assert!(md.contains("AMD EPYC"));
        assert!(md.contains("Geekbench 6"));
    }

    #[test]
    fn estimate_counts_phases() {
        let est = estimate(&BenchOptions::default());
        assert!(est.minutes >= 7);
        assert!(est.traffic_bytes > 0);
        assert_eq!(est.required_free_bytes, Some(DISK_FREE_BYTES));
    }

    #[test]
    fn cap_log_and_budget_stay_within_limits() {
        let big = "a".repeat(50_000);
        let capped = cap_log(&big, 1024);
        assert!(capped.len() <= 1024);

        let many_lines = (0..1500).map(|i| format!("line {i}")).collect::<Vec<_>>().join("\n");
        let lines = last_lines_capped(&many_lines, 64 * 1024, MAX_LOG_LINES_UI);
        assert_eq!(lines.len(), MAX_LOG_LINES_UI);
        assert_eq!(lines.last().map(String::as_str), Some("line 1499"));

        let mut runs: Vec<BenchRunRecord> = (0..25)
            .map(|i| BenchRunRecord {
                id: format!("bench_{i}"),
                started_at: "2026-12-14T00:00:00Z".into(),
                finished_at: Some("2026-12-14T00:10:00Z".into()),
                status: if i == 0 { "running" } else { "completed" }.into(),
                options: BenchOptions::default(),
                run_dir: run_dir(""),
                exit_code: if i == 0 { None } else { Some(0) },
                error: String::new(),
                result_json: Some(format!("{{\"pad\":\"{}\"}}", "x".repeat(4096))),
                log: "L".repeat(20_000),
            })
            .collect();
        let encoded = fit_runs_to_budget(&mut runs, MAX_KV_BUDGET_BYTES).expect("fits");
        assert!(encoded.len() <= MAX_KV_BUDGET_BYTES);
        assert_eq!(runs[0].status, "running");
    }

    #[test]
    fn work_dir_validation_rejects_unsafe_paths() {
        assert!(validate_work_dir("").is_ok());
        assert!(validate_work_dir("/mnt/data/bench").is_ok());
        assert!(validate_work_dir("$HOME/bench").is_ok());
        assert!(validate_work_dir("-rf").is_err());
        assert!(validate_work_dir("relative/path").is_err());
        assert!(validate_work_dir("/mnt/../etc").is_err());
        assert!(validate_work_dir("/tmp").is_err());
        assert!(validate_work_dir("/var/tmp/").is_err());
        assert!(validate_work_dir("/").is_err());
    }

    #[test]
    fn poll_parser_anchors_markers_to_line_boundaries() {
        let sample = format!(
            "motd mentioning {STATE_MARKER} exit=99 alive=1\n\
             {STATE_MARKER} exit=0 alive=0 started=1 pid=1\n\
             {JSON_MARKER}\n{{\"note\":\"{PS_MARKER} {LOG_MARKER}\"}}\n\
             {PS_MARKER}\n1234 bash yabs.sh\n\
             {LOG_MARKER}\necho {JSON_MARKER}\ndone\n"
        );
        let st = BenchPollState::parse(&sample);
        assert!(st.finished());
        assert_eq!(st.exit_code, Some(0));
        assert_eq!(
            st.result_json.as_deref(),
            Some("{\"note\":\"SBM_BENCH_PS SBM_BENCH_LOG\"}")
        );
        assert_eq!(st.processes, "1234 bash yabs.sh");
        assert!(st.log.contains("echo SBM_BENCH_JSON"));
    }

    #[test]
    fn lenient_numbers_reject_non_finite_and_oversized_result_json_is_dropped() {
        assert_eq!(lenient_f64(Some(&json!("NaN"))), None);
        assert_eq!(lenient_f64(Some(&json!("inf"))), None);
        assert_eq!(lenient_i64(Some(&json!("NaN"))), None);
        assert_eq!(lenient_i64(Some(&json!("inf"))), None);
        assert_eq!(lenient_i64(Some(&json!("1e30"))), None);
        assert_eq!(format_delta(f64::NAN, 10.0), "—");
        assert_eq!(format_delta(10.0, f64::INFINITY), "—");

        let mut runs = vec![
            BenchRunRecord {
                id: "bench_20261220T000000Z_1".into(),
                started_at: "2026-12-20T00:00:00Z".into(),
                finished_at: None,
                status: "running".into(),
                options: BenchOptions::default(),
                run_dir: run_dir(""),
                exit_code: None,
                error: String::new(),
                result_json: Some(format!("{{\"huge\":\"{}\"}}", "x".repeat(MAX_KV_BUDGET_BYTES))),
                log: "short log".into(),
            },
            BenchRunRecord {
                id: "bench_20261220T000000Z_2".into(),
                started_at: "2026-12-20T00:00:00Z".into(),
                finished_at: Some("2026-12-20T00:05:00Z".into()),
                status: "completed".into(),
                options: BenchOptions::default(),
                run_dir: run_dir(""),
                exit_code: Some(0),
                error: String::new(),
                result_json: None,
                log: String::new(),
            },
        ];
        assert_eq!(
            next_run_id("2026-12-20T00:00:00Z", &runs),
            "bench_20261220T000000Z_3"
        );
        let encoded = fit_runs_to_budget(&mut runs, MAX_KV_BUDGET_BYTES).expect("fits");
        assert!(encoded.len() <= MAX_KV_BUDGET_BYTES);
        assert_eq!(runs.len(), 2);
        assert!(runs[0].result_json.is_none());
    }

    #[test]
    fn probe_checks_bash_and_cancel_handles_non_setsid() {
        assert!(probe_script().contains(BASH_PRESENT));
        assert!(probe_script().contains(BASH_MISSING));
        let cancel = cancel_script(&run_dir(""));
        assert!(cancel.contains("collect_tree"));
        assert!(cancel.contains("awk -v root=\"$1\""));
        assert!(!cancel.contains("sed 's/^.*) //' \"$_s\""));
        assert!(cancel.contains("kill -0 -\"$p\" 2>/dev/null"));
        assert!(cancel.contains(CANCEL_FAILED));
    }
}
