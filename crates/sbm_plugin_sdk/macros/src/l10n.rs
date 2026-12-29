//! Pure-Rust parser, validator, and code emitter for plugin `l10n.toml` catalogs.
//!
//! Kept free of `proc_macro` types so unit tests run directly with `cargo test`.

use std::collections::HashSet;
use std::fmt::Write as _;
use std::path::{Component, Path};

/// Canonical locale order matching `sbm_plugin_sdk::i18n::Lang::ALL`.
pub const LOCALES: [&str; 17] = [
    "en", "zh", "zh-TW", "az", "de", "es", "fa", "fr", "id", "it", "ja", "ko", "nl", "pt", "ru",
    "tr", "uk",
];

const RUST_KEYWORDS: &[&str] = &[
    "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
    "extern", "false", "fn", "for", "gen", "if", "impl", "in", "let", "loop", "match", "mod",
    "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait",
    "true", "type", "unsafe", "use", "where", "while", "abstract", "become", "box", "do", "final",
    "macro", "override", "priv", "try", "typeof", "unsized", "virtual", "yield",
];

const RESERVED_METHODS: &[&str] = &[
    "lang", "common", "clone", "fmt", "eq", "ne", "cmp", "hash", "default", "from", "into",
];

#[derive(Debug, PartialEq, Eq)]
pub struct Entry {
    pub key: String,
    pub values: [String; 17],
    pub placeholders: Vec<String>,
    pub uses_fmt: bool,
}

/// Validates and normalizes a manifest-relative catalog path (`/`-separated, no `..` or `\`).
pub fn normalize_rel_path(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("l10n catalog path must not be empty".into());
    }
    if trimmed.contains('\\') || trimmed.contains('\0') {
        return Err(format!(
            "l10n catalog path must use forward slashes ('/') without backslashes or NUL: {trimmed:?}"
        ));
    }
    if trimmed.starts_with('/') {
        return Err(format!("l10n catalog path must be relative: {trimmed:?}"));
    }
    let path = Path::new(trimmed);
    if path.is_absolute() {
        return Err(format!("l10n catalog path must be relative: {trimmed:?}"));
    }
    let mut parts = Vec::new();
    for comp in path.components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| format!("l10n catalog path is not valid UTF-8: {trimmed:?}"))?;
                parts.push(s);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!(
                    "l10n catalog path must stay within CARGO_MANIFEST_DIR: {trimmed:?}"
                ));
            }
        }
    }
    if parts.is_empty() {
        return Err(format!("l10n catalog path must point to a file: {trimmed:?}"));
    }
    Ok(parts.join("/"))
}

/// Parses a Rust string or raw-string literal token (`"..."` or `r#"..."#`),
/// decoding all valid Rust string escapes (`\\`, `\"`, `\'`, `\n`, `\r`, `\t`,
/// `\0`, `\xHH`, `\u{...}`, and `\<newline>` string continuations).
pub fn parse_rust_str_lit(raw: &str) -> Option<String> {
    if let Some(rest) = raw.strip_prefix('"').and_then(|s| s.strip_suffix('"')) {
        let mut out = String::with_capacity(rest.len());
        let mut chars = rest.chars().peekable();
        while let Some(c) = chars.next() {
            if c == '\\' {
                match chars.next()? {
                    '\\' => out.push('\\'),
                    '"' => out.push('"'),
                    '\'' => out.push('\''),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    '0' => out.push('\0'),
                    'x' => {
                        let h1 = chars.next()?;
                        let h2 = chars.next()?;
                        if !h1.is_ascii_hexdigit() || !h2.is_ascii_hexdigit() {
                            return None;
                        }
                        let mut buf = [0u8; 2];
                        buf[0] = h1 as u8;
                        buf[1] = h2 as u8;
                        let val = u8::from_str_radix(std::str::from_utf8(&buf).ok()?, 16).ok()?;
                        // Rust string literals only allow 7-bit ASCII `\x00`..=`\x7F`.
                        if val > 0x7f {
                            return None;
                        }
                        out.push(val as char);
                    }
                    'u' => {
                        if chars.next()? != '{' {
                            return None;
                        }
                        let mut hex = String::with_capacity(6);
                        let mut first = true;
                        loop {
                            let ch = chars.next()?;
                            if ch == '}' {
                                break;
                            }
                            if ch == '_' {
                                // Underscores are only valid after the first hex digit.
                                if first {
                                    return None;
                                }
                                continue;
                            }
                            if !ch.is_ascii_hexdigit() || hex.len() >= 6 {
                                return None;
                            }
                            hex.push(ch);
                            first = false;
                        }
                        if hex.is_empty() {
                            return None;
                        }
                        let code = u32::from_str_radix(&hex, 16).ok()?;
                        out.push(char::from_u32(code)?);
                    }
                    '\n' => {
                        skip_rust_string_continuation(&mut chars)?;
                    }
                    '\r' => {
                        if chars.next()? != '\n' {
                            return None;
                        }
                        skip_rust_string_continuation(&mut chars)?;
                    }
                    _ => return None,
                }
            } else if c == '"' {
                // Unescaped quote inside body means multiple tokens (e.g. `"a"b"`).
                return None;
            } else if c == '\r' {
                if chars.next()? != '\n' {
                    return None;
                }
                out.push('\n');
            } else {
                out.push(c);
            }
        }
        return Some(out);
    }
    if let Some(rest) = raw.strip_prefix('r') {
        let hashes = rest.bytes().take_while(|&b| b == b'#').count();
        let body = &rest[hashes..];
        let body = body.strip_prefix('"')?;
        let suffix = format!("\"{}", "#".repeat(hashes));
        let body = body.strip_suffix(&suffix)?;
        if body.contains(&suffix) {
            return None;
        }
        return normalize_rust_raw_crlf(body);
    }
    None
}

fn normalize_rust_raw_crlf(s: &str) -> Option<String> {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\r' {
            if chars.next()? != '\n' {
                return None;
            }
            out.push('\n');
        } else {
            out.push(c);
        }
    }
    Some(out)
}

fn skip_rust_string_continuation(
    chars: &mut std::iter::Peekable<std::str::Chars<'_>>,
) -> Option<()> {
    while let Some(&next) = chars.peek() {
        match next {
            ' ' | '\t' | '\n' => {
                chars.next();
            }
            '\r' => {
                chars.next();
                if chars.next()? != '\n' {
                    return None;
                }
            }
            _ => break,
        }
    }
    Some(())
}

pub fn is_valid_snake_ident(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    first.is_ascii_lowercase()
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

pub fn is_rust_keyword(s: &str) -> bool {
    RUST_KEYWORDS.contains(&s)
}

pub fn is_reserved_method(s: &str) -> bool {
    RESERVED_METHODS.contains(&s)
}

/// Parses `{name}` placeholders and `{{`/`}}` escapes in a single pass.
pub fn parse_placeholders(text: &str, ctx: &str) -> Result<(Vec<String>, bool), String> {
    let mut names = Vec::new();
    let mut seen = HashSet::new();
    let mut uses_fmt = false;
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'{' => {
                if i + 1 < bytes.len() && bytes[i + 1] == b'{' {
                    uses_fmt = true;
                    i += 2;
                    continue;
                }
                let Some(rel_end) = text[i + 1..].find('}') else {
                    return Err(format!("{ctx}: unclosed '{{' in {text:?}"));
                };
                let name = &text[i + 1..i + 1 + rel_end];
                if !is_valid_snake_ident(name) || is_rust_keyword(name) {
                    return Err(format!("{ctx}: invalid placeholder '{{{name}}}' in {text:?}"));
                }
                uses_fmt = true;
                if seen.insert(name) {
                    names.push(name.to_owned());
                }
                i += rel_end + 2;
            }
            b'}' => {
                if i + 1 < bytes.len() && bytes[i + 1] == b'}' {
                    uses_fmt = true;
                    i += 2;
                    continue;
                }
                return Err(format!("{ctx}: unmatched '}}' in {text:?}"));
            }
            _ => i += 1,
        }
    }
    Ok((names, uses_fmt))
}

/// Parses and validates a key-first `l10n.toml` catalog.
pub fn parse_catalog(src: &str, path_display: &str) -> Result<Vec<Entry>, String> {
    let src = src.strip_prefix('\u{feff}').unwrap_or(src);
    let mut parser = TomlParser::new(src, path_display);
    let raw_tables = parser.parse_tables()?;
    if raw_tables.is_empty() {
        return Err(format!("{path_display}: catalog must define at least one [key] table"));
    }

    let mut entries = Vec::with_capacity(raw_tables.len());
    for (key, line, pairs) in raw_tables {
        let ctx = format!("{path_display}:{line} [{key}]");
        if !is_valid_snake_ident(&key) || is_rust_keyword(&key) || is_reserved_method(&key) {
            return Err(format!(
                "{ctx}: key must be a valid snake_case Rust identifier (not keyword/reserved)"
            ));
        }

        let mut slots: [Option<String>; 17] = std::array::from_fn(|_| None);
        let mut unknown = Vec::new();
        for (loc, val, vline) in pairs {
            match LOCALES.iter().position(|&l| l == loc) {
                Some(idx) => {
                    if slots[idx].is_some() {
                        return Err(format!(
                            "{path_display}:{vline} [{key}].{loc}: duplicate locale entry"
                        ));
                    }
                    if val.trim().is_empty() {
                        return Err(format!(
                            "{path_display}:{vline} [{key}].{loc}: value must be a non-empty string"
                        ));
                    }
                    slots[idx] = Some(val);
                }
                None => unknown.push(loc),
            }
        }
        if !unknown.is_empty() {
            unknown.sort();
            return Err(format!("{ctx}: unknown locales: {}", unknown.join(", ")));
        }

        let missing: Vec<&str> = LOCALES
            .iter()
            .enumerate()
            .filter_map(|(i, &l)| slots[i].is_none().then_some(l))
            .collect();
        if !missing.is_empty() {
            return Err(format!("{ctx}: missing locales: {}", missing.join(", ")));
        }

        let values: [String; 17] = slots.map(|o| o.unwrap());
        let (en_placeholders, mut uses_fmt) =
            parse_placeholders(&values[0], &format!("{ctx}.en"))?;
        let en_set: HashSet<&str> = en_placeholders.iter().map(String::as_str).collect();

        for (idx, val) in values.iter().enumerate().skip(1) {
            let loc = LOCALES[idx];
            let (ph, loc_fmt) = parse_placeholders(val, &format!("{ctx}.{loc}"))?;
            let loc_set: HashSet<&str> = ph.iter().map(String::as_str).collect();
            if loc_set != en_set {
                let mut exp: Vec<&str> = en_set.iter().copied().collect();
                let mut got: Vec<&str> = loc_set.iter().copied().collect();
                exp.sort();
                got.sort();
                return Err(format!(
                    "{ctx}.{loc}: placeholder mismatch: expected {exp:?}, got {got:?}"
                ));
            }
            uses_fmt |= loc_fmt;
        }

        entries.push(Entry {
            key,
            values,
            placeholders: en_placeholders,
            uses_fmt,
        });
    }

    Ok(entries)
}

/// Escapes a Rust double-quoted string literal, including Unicode BiDi controls.
pub fn rust_string_literal(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        let code = ch as u32;
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            _ if code < 0x20 || code == 0x7F || is_bidi_control(code) => {
                let _ = write!(out, "\\u{{{code:x}}}");
            }
            _ => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn is_bidi_control(code: u32) -> bool {
    matches!(
        code,
        0x061C | 0x200E | 0x200F | 0x202A..=0x202E | 0x2066..=0x2069
    )
}

/// Renders the Rust items expanded by `define_l10n!` or `define_common_l10n!`.
pub fn render_items(rel_path: &str, entries: &[Entry], is_sdk_common: bool) -> String {
    let mut out = String::with_capacity(entries.len() * 512);
    let (struct_name, lang_ty, lang_count, fmt_fn) = if is_sdk_common {
        (
            "CommonL10n",
            "crate::i18n::Lang",
            "crate::i18n::LANG_COUNT",
            "crate::i18n::format_display",
        )
    } else {
        (
            "L10n",
            "::sbm_plugin_sdk::i18n::Lang",
            "::sbm_plugin_sdk::i18n::LANG_COUNT",
            "::sbm_plugin_sdk::i18n::format_display",
        )
    };

    // Track the catalog file in rustc dep-info so edits trigger automatic rebuilds;
    // the unnamed const is never referenced at runtime so 0 bytes enter the Wasm binary.
    let _ = writeln!(
        out,
        "const _: &[u8] = ::core::include_bytes!(::core::concat!(::core::env!(\"CARGO_MANIFEST_DIR\"), \"/\", {}));",
        rust_string_literal(rel_path)
    );
    let _ = writeln!(
        out,
        "#[derive(::core::fmt::Debug, ::core::clone::Clone, ::core::marker::Copy)]"
    );
    let _ = writeln!(out, "#[allow(dead_code)]");
    let _ = writeln!(out, "pub struct {struct_name}(pub {lang_ty});");
    let _ = writeln!(out, "#[allow(dead_code, clippy::too_many_arguments)]");
    let _ = writeln!(out, "impl {struct_name} {{");

    if !is_sdk_common {
        let _ = writeln!(out, "    #[inline]");
        let _ = writeln!(
            out,
            "    pub const fn common(self) -> ::sbm_plugin_sdk::i18n::CommonL10n {{"
        );
        let _ = writeln!(out, "        ::sbm_plugin_sdk::i18n::CommonL10n(self.0)");
        let _ = writeln!(out, "    }}");
    }

    for entry in entries {
        let _ = writeln!(out, "    #[inline]");
        if !entry.uses_fmt {
            let _ = writeln!(out, "    pub const fn {}(self) -> &'static str {{", entry.key);
            let _ = writeln!(out, "        const T: [&str; {lang_count}] = [");
            for val in &entry.values {
                let _ = writeln!(out, "            {},", rust_string_literal(val));
            }
            let _ = writeln!(out, "        ];");
            let _ = writeln!(out, "        T[self.0.index()]");
            let _ = writeln!(out, "    }}");
        } else {
            let mut params = String::new();
            for p in &entry.placeholders {
                let _ = write!(params, ", {p}: impl ::core::fmt::Display");
            }
            let _ = writeln!(
                out,
                "    pub fn {}(self{params}) -> ::std::string::String {{",
                entry.key
            );
            let _ = writeln!(out, "        const T: [&str; {lang_count}] = [");
            for val in &entry.values {
                let _ = writeln!(out, "            {},", rust_string_literal(val));
            }
            let _ = writeln!(out, "        ];");
            let mut arg_pairs = String::new();
            for (idx, p) in entry.placeholders.iter().enumerate() {
                if idx > 0 {
                    arg_pairs.push_str(", ");
                }
                let _ = write!(arg_pairs, "({}, &{p})", rust_string_literal(p));
            }
            let _ = writeln!(out, "        {fmt_fn}(T[self.0.index()], &[{arg_pairs}])");
            let _ = writeln!(out, "    }}");
        }
    }

    let _ = writeln!(out, "}}");
    out
}

/// Minimal strict TOML 1.0 parser for `[table]` + `key = "string"` catalogs.
struct TomlParser<'a> {
    src: &'a str,
    bytes: &'a [u8],
    pos: usize,
    line: usize,
    path: &'a str,
}

type RawTable = (String, usize, Vec<(String, String, usize)>);

fn is_disallowed_toml_control(b: u8) -> bool {
    matches!(b, 0x00..=0x08 | 0x0B | 0x0C | 0x0E..=0x1F | 0x7F)
}

impl<'a> TomlParser<'a> {
    fn new(src: &'a str, path: &'a str) -> Self {
        Self {
            src,
            bytes: src.as_bytes(),
            pos: 0,
            line: 1,
            path,
        }
    }

    fn err(&self, msg: impl std::fmt::Display) -> String {
        format!("{}:{}: {msg}", self.path, self.line)
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn starts_with(&self, s: &str) -> bool {
        self.src[self.pos..].starts_with(s)
    }

    fn skip_inline_ws(&mut self) {
        while matches!(self.peek(), Some(b' ' | b'\t')) {
            self.pos += 1;
        }
    }

    fn consume_newline(&mut self) -> Result<bool, String> {
        match self.peek() {
            Some(b'\n') => {
                self.pos += 1;
                self.line += 1;
                Ok(true)
            }
            Some(b'\r') => {
                if self.bytes.get(self.pos + 1) == Some(&b'\n') {
                    self.pos += 2;
                    self.line += 1;
                    Ok(true)
                } else {
                    Err(self.err("bare CR ('\\r') is not allowed in TOML (use '\\r\\n' or '\\n')"))
                }
            }
            _ => Ok(false),
        }
    }

    fn skip_comment(&mut self) -> Result<(), String> {
        // Assumes `self.peek() == Some(b'#')`.
        self.pos += 1;
        while let Some(b) = self.peek() {
            if b == b'\n' || b == b'\r' {
                self.consume_newline()?;
                return Ok(());
            }
            if is_disallowed_toml_control(b) {
                return Err(self.err(format!("control character 0x{b:02X} is not allowed in TOML comments")));
            }
            self.pos += 1;
        }
        Ok(())
    }

    fn skip_ws_and_comments(&mut self) -> Result<(), String> {
        loop {
            match self.peek() {
                Some(b' ' | b'\t') => self.pos += 1,
                Some(b'\n' | b'\r') => {
                    self.consume_newline()?;
                }
                Some(b'#') => self.skip_comment()?,
                _ => return Ok(()),
            }
        }
    }

    fn expect_eol(&mut self) -> Result<(), String> {
        self.skip_inline_ws();
        match self.peek() {
            None => Ok(()),
            Some(b'#') => self.skip_comment(),
            Some(b'\r' | b'\n') => {
                self.consume_newline()?;
                Ok(())
            }
            Some(_) => Err(self.err("unexpected trailing characters after entry")),
        }
    }

    fn parse_tables(&mut self) -> Result<Vec<RawTable>, String> {
        let mut tables: Vec<RawTable> = Vec::new();
        let mut seen_tables: HashSet<String> = HashSet::new();

        loop {
            self.skip_ws_and_comments()?;
            let Some(b) = self.peek() else {
                break;
            };
            if b == b'[' {
                let header_line = self.line;
                self.pos += 1;
                self.skip_inline_ws();
                let key = self.parse_key()?;
                self.skip_inline_ws();
                if self.peek() != Some(b']') {
                    return Err(self.err("expected ']' to close table header"));
                }
                self.pos += 1;
                self.expect_eol()?;
                if !seen_tables.insert(key.clone()) {
                    return Err(format!(
                        "{}:{header_line}: duplicate table [{key}]",
                        self.path
                    ));
                }
                tables.push((key, header_line, Vec::new()));
            } else {
                let entry_line = self.line;
                let Some((_, _, pairs)) = tables.last_mut() else {
                    return Err(self.err("key-value entry must appear under a [key] table header"));
                };
                let key = self.parse_key()?;
                self.skip_inline_ws();
                if self.peek() != Some(b'=') {
                    return Err(self.err(format!("expected '=' after key {key:?}")));
                }
                self.pos += 1;
                self.skip_inline_ws();
                let val = self.parse_string()?;
                self.expect_eol()?;
                pairs.push((key, val, entry_line));
            }
        }
        Ok(tables)
    }

    fn parse_key(&mut self) -> Result<String, String> {
        match self.peek() {
            Some(b'"') => self.parse_basic_string(),
            Some(b'\'') => self.parse_literal_string(),
            Some(_) => {
                let start = self.pos;
                while let Some(b) = self.peek() {
                    if b.is_ascii_alphanumeric() || b == b'_' || b == b'-' {
                        self.pos += 1;
                    } else {
                        break;
                    }
                }
                if self.pos == start {
                    return Err(self.err("expected key"));
                }
                Ok(self.src[start..self.pos].to_owned())
            }
            None => Err(self.err("unexpected end of file while reading key")),
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.starts_with("\"\"\"") {
            self.parse_multiline_basic_string()
        } else if self.starts_with("'''") {
            self.parse_multiline_literal_string()
        } else if self.peek() == Some(b'"') {
            self.parse_basic_string()
        } else if self.peek() == Some(b'\'') {
            self.parse_literal_string()
        } else {
            Err(self.err("expected TOML string value"))
        }
    }

    fn parse_basic_string(&mut self) -> Result<String, String> {
        self.pos += 1; // opening '"'
        let mut out = String::new();
        while let Some(b) = self.peek() {
            match b {
                b'"' => {
                    self.pos += 1;
                    return Ok(out);
                }
                b'\\' => {
                    self.pos += 1;
                    out.push(self.parse_escape()?);
                }
                b'\n' | b'\r' => return Err(self.err("unclosed basic string literal")),
                _ if is_disallowed_toml_control(b) => {
                    return Err(self.err(format!(
                        "unescaped control character 0x{b:02X} is not allowed in TOML strings"
                    )));
                }
                _ => {
                    let ch = self.next_char();
                    out.push(ch);
                }
            }
        }
        Err(self.err("unclosed basic string literal"))
    }

    fn parse_multiline_basic_string(&mut self) -> Result<String, String> {
        self.pos += 3; // opening '"""'
        self.consume_newline()?;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            if self.starts_with("\"\"\"") {
                self.pos += 3;
                // TOML allows up to 2 extra quotes immediately before closing `"""`.
                let mut extra = 0;
                while extra < 2 && self.peek() == Some(b'"') {
                    out.push('"');
                    self.pos += 1;
                    extra += 1;
                }
                return Ok(out);
            }
            match self.peek() {
                Some(b'\\') => {
                    self.pos += 1;
                    // Line-ending backslash trims following whitespace and newlines.
                    let saved = self.pos;
                    while matches!(self.peek(), Some(b' ' | b'\t')) {
                        self.pos += 1;
                    }
                    if matches!(self.peek(), Some(b'\n' | b'\r')) {
                        while let Some(b) = self.peek() {
                            if b == b' ' || b == b'\t' {
                                self.pos += 1;
                            } else if b == b'\n' || b == b'\r' {
                                self.consume_newline()?;
                            } else {
                                break;
                            }
                        }
                    } else {
                        self.pos = saved;
                        out.push(self.parse_escape()?);
                    }
                }
                Some(b'\n' | b'\r') => {
                    self.consume_newline()?;
                    out.push('\n');
                }
                Some(b) if is_disallowed_toml_control(b) => {
                    return Err(self.err(format!(
                        "unescaped control character 0x{b:02X} is not allowed in TOML strings"
                    )));
                }
                Some(_) => {
                    let ch = self.next_char();
                    out.push(ch);
                }
                None => break,
            }
        }
        Err(self.err("unclosed multiline basic string literal"))
    }

    fn parse_literal_string(&mut self) -> Result<String, String> {
        self.pos += 1; // opening '\''
        let start = self.pos;
        while let Some(b) = self.peek() {
            if b == b'\'' {
                let s = self.src[start..self.pos].to_owned();
                self.pos += 1;
                return Ok(s);
            }
            if b == b'\n' || b == b'\r' {
                return Err(self.err("unclosed literal string"));
            }
            if is_disallowed_toml_control(b) {
                return Err(self.err(format!(
                    "unescaped control character 0x{b:02X} is not allowed in TOML literal strings"
                )));
            }
            self.pos += 1;
        }
        Err(self.err("unclosed literal string"))
    }

    fn parse_multiline_literal_string(&mut self) -> Result<String, String> {
        self.pos += 3; // opening "'''"
        self.consume_newline()?;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            if self.starts_with("'''") {
                self.pos += 3;
                let mut extra = 0;
                while extra < 2 && self.peek() == Some(b'\'') {
                    out.push('\'');
                    self.pos += 1;
                    extra += 1;
                }
                return Ok(out);
            }
            match self.peek() {
                Some(b'\n' | b'\r') => {
                    self.consume_newline()?;
                    out.push('\n');
                }
                Some(b) if is_disallowed_toml_control(b) => {
                    return Err(self.err(format!(
                        "unescaped control character 0x{b:02X} is not allowed in TOML literal strings"
                    )));
                }
                Some(_) => {
                    let ch = self.next_char();
                    out.push(ch);
                }
                None => break,
            }
        }
        Err(self.err("unclosed multiline literal string"))
    }

    fn parse_escape(&mut self) -> Result<char, String> {
        let Some(b) = self.peek() else {
            return Err(self.err("unterminated escape sequence"));
        };
        match b {
            b'b' => {
                self.pos += 1;
                Ok('\u{0008}')
            }
            b't' => {
                self.pos += 1;
                Ok('\t')
            }
            b'n' => {
                self.pos += 1;
                Ok('\n')
            }
            b'f' => {
                self.pos += 1;
                Ok('\u{000C}')
            }
            b'r' => {
                self.pos += 1;
                Ok('\r')
            }
            b'"' => {
                self.pos += 1;
                Ok('"')
            }
            b'\\' => {
                self.pos += 1;
                Ok('\\')
            }
            b'u' => {
                self.pos += 1;
                self.parse_hex_scalar(4)
            }
            b'U' => {
                self.pos += 1;
                self.parse_hex_scalar(8)
            }
            _ => {
                let ch = self.next_char();
                Err(self.err(format!("unsupported escape sequence '\\{ch}'")))
            }
        }
    }

    fn parse_hex_scalar(&mut self, len: usize) -> Result<char, String> {
        if self.pos + len > self.bytes.len() {
            return Err(self.err("incomplete unicode escape sequence"));
        }
        let slice = &self.bytes[self.pos..self.pos + len];
        if !slice.iter().all(u8::is_ascii_hexdigit) {
            return Err(self.err(format!("expected {len} hexadecimal digits in unicode escape")));
        }
        let hex = &self.src[self.pos..self.pos + len];
        self.pos += len;
        let code = u32::from_str_radix(hex, 16)
            .map_err(|_| self.err(format!("invalid unicode escape {hex:?}")))?;
        char::from_u32(code).ok_or_else(|| self.err(format!("invalid unicode scalar U+{code:X}")))
    }

    fn next_char(&mut self) -> char {
        let ch = self.src[self.pos..].chars().next().unwrap();
        self.pos += ch.len_utf8();
        ch
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_toml(key: &str, en: &str, override_loc: Option<(&str, &str)>) -> String {
        let mut s = format!("[{key}]\n");
        for loc in LOCALES {
            let val = if let Some((ol, ov)) = override_loc
                && ol == loc
            {
                ov.to_owned()
            } else if loc == "en" {
                en.to_owned()
            } else {
                format!("{loc}: {en}")
            };
            let _ = writeln!(s, "{loc} = {}", rust_string_literal(&val));
        }
        s
    }

    #[test]
    fn parses_valid_catalog_with_comments_escapes_and_placeholders() {
        let mut toml = String::from("# Catalog header\n\n");
        toml.push_str(&sample_toml("hello", "Hello \"world\"\n{{raw}}", None));
        toml.push('\n');
        toml.push_str(&sample_toml("items", "{count} items for {user}", None));

        let entries = parse_catalog(&toml, "l10n.toml").expect("parse");
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].key, "hello");
        assert!(entries[0].uses_fmt);
        assert!(entries[0].placeholders.is_empty());
        assert_eq!(entries[0].values[0], "Hello \"world\"\n{{raw}}");
        assert_eq!(entries[1].placeholders, vec!["count", "user"]);

        let rendered = render_items("l10n.toml", &entries, false);
        assert!(rendered.contains("include_bytes!"));
        assert!(rendered.contains("#[derive(::core::fmt::Debug, ::core::clone::Clone, ::core::marker::Copy)]"));
        assert!(rendered.contains("#[allow(dead_code, clippy::too_many_arguments)]"));
        assert!(rendered.contains("pub struct L10n(pub ::sbm_plugin_sdk::i18n::Lang);"));
        assert!(rendered.contains("pub fn items(self, count: impl ::core::fmt::Display, user: impl ::core::fmt::Display)"));
    }

    #[test]
    fn rejects_invalid_escapes_bare_cr_and_control_chars_without_panicking() {
        // Non-ASCII bytes inside `\u` must return an error, never panic on char boundaries.
        assert!(parse_catalog("[a]\nen = \"\\u中文\"\n", "t").unwrap_err().contains("hexadecimal"));
        // Leading `+` in unicode escape is illegal in TOML 1.0.
        assert!(parse_catalog("[a]\nen = \"\\u+041\"\n", "t").unwrap_err().contains("hexadecimal"));
        // Non-ASCII unknown escape reports full Unicode character.
        assert!(parse_catalog("[a]\nen = \"\\中\"\n", "t").unwrap_err().contains("\\中"));
        // Bare CR is disallowed everywhere, while CRLF is accepted.
        assert!(parse_catalog("[a]\ren = \"hi\"\n", "t").unwrap_err().contains("bare CR"));
        assert!(parse_catalog("[a]\nen = \"hi\"\r", "t").unwrap_err().contains("bare CR"));
        // Unescaped control characters are rejected in strings and comments.
        assert!(parse_catalog("[a]\nen = \"a\x07b\"\n", "t").unwrap_err().contains("control character"));
        assert!(parse_catalog("[a]\nen = 'a\x00b'\n", "t").unwrap_err().contains("control character"));
        assert!(parse_catalog("# bad\x7fcomment\n[a]\n", "t").unwrap_err().contains("control character"));
    }

    #[test]
    fn parses_rust_str_lit_and_rejects_backslashes_and_non_strings() {
        assert_eq!(parse_rust_str_lit(r#""l10n.toml""#).as_deref(), Some("l10n.toml"));
        assert_eq!(parse_rust_str_lit(r#""a\'b\"c\\d""#).as_deref(), Some("a'b\"c\\d"));
        assert_eq!(parse_rust_str_lit(r#""a\0b""#).as_deref(), Some("a\0b"));
        assert_eq!(parse_rust_str_lit("r#\"dir/l10n.toml\"#").as_deref(), Some("dir/l10n.toml"));
        assert_eq!(parse_rust_str_lit("b\"l10n.toml\""), None);
        assert_eq!(parse_rust_str_lit("c\"l10n.toml\""), None);
        assert_eq!(parse_rust_str_lit("123"), None);

        // Hex, Unicode, and line-continuation escapes resolve identically to plain paths.
        let plain = normalize_rel_path(&parse_rust_str_lit(r#""l10n.toml""#).unwrap()).unwrap();
        for escaped in [
            r#""l10n\x2etoml""#,
            r#""l10n\u{2e}toml""#,
            r#""l10n\u{00_2E}toml""#,
            "\"l10n\\\n    .toml\"",
            "\"l10n\\\r\n\t\n  .toml\"",
        ] {
            let decoded = parse_rust_str_lit(escaped)
                .unwrap_or_else(|| panic!("expected valid Rust string escape: {escaped}"));
            assert_eq!(normalize_rel_path(&decoded).unwrap(), plain);
        }

        // Unescaped CRLF is normalized to LF in both regular and raw strings.
        assert_eq!(parse_rust_str_lit("\"a\r\nb\"").as_deref(), Some("a\nb"));
        assert_eq!(parse_rust_str_lit("r#\"a\r\nb\"#").as_deref(), Some("a\nb"));

        // Invalid Rust string escapes, bare CR, and unescaped inner delimiters are rejected.
        for bad in [
            r#""\x80""#,
            r#""\x2""#,
            r#""\xZZ""#,
            r#""\u{}""#,
            r#""\u{_41}""#,
            r#""\u{D800}""#,
            r#""\u{110000}""#,
            r#""\u{0000041}""#,
            "\"a\\\r b\"",
            "\"a\rb\"",
            "r\"a\rb\"",
            "\"a\"b\"",
            "r\"a\"b\"",
        ] {
            assert_eq!(parse_rust_str_lit(bad), None, "expected None for {bad}");
        }

        assert!(normalize_rel_path(r"i18n\l10n.toml").is_err());
        assert!(normalize_rel_path(r"..\secret.toml").is_err());
        assert!(normalize_rel_path(&parse_rust_str_lit(r#""a\0b.toml""#).unwrap()).is_err());
    }

    #[test]
    fn parses_literal_multiline_and_quoted_keys() {
        let mut toml = String::from("[msg]\n");
        for loc in LOCALES {
            if loc == "zh-TW" {
                toml.push_str("\"zh-TW\" = '''Line1\nLine2''' # comment\n");
            } else if loc == "en" {
                toml.push_str("en = 'Plain \\ literal'\n");
            } else {
                let _ = writeln!(toml, "{loc} = \"\"\"\n{loc} value\\u0021\"\"\"");
            }
        }
        let entries = parse_catalog(&toml, "l10n.toml").expect("parse");
        assert_eq!(entries[0].values[0], r"Plain \ literal");
        assert_eq!(entries[0].values[2], "Line1\nLine2");
        assert_eq!(entries[0].values[3], "az value!");
    }

    #[test]
    fn rejects_missing_unknown_duplicate_mismatch_and_reserved() {
        assert!(parse_catalog("[a]\nen = \"hi\"\n", "t").unwrap_err().contains("missing locales"));

        let mut extra = sample_toml("a", "hi", None);
        extra.push_str("xx = \"nope\"\n");
        assert!(parse_catalog(&extra, "t").unwrap_err().contains("unknown locales"));

        let dup = format!("{}\n{}", sample_toml("a", "hi", None), sample_toml("a", "hi", None));
        assert!(parse_catalog(&dup, "t").unwrap_err().contains("duplicate table"));

        let mismatch = sample_toml("a", "Hi {name}", Some(("de", "Hallo {wrong}")));
        assert!(parse_catalog(&mismatch, "t").unwrap_err().contains("placeholder mismatch"));

        let reserved = sample_toml("clone", "Clone", None);
        assert!(parse_catalog(&reserved, "t").unwrap_err().contains("snake_case"));

        let bad_ph = sample_toml("a", "Bad {type}", None);
        assert!(parse_catalog(&bad_ph, "t").unwrap_err().contains("invalid placeholder"));
    }

    #[test]
    fn escapes_bidi_controls_and_blocks_path_traversal() {
        assert_eq!(
            rust_string_literal("a\u{200e}b\u{202e}c\u{2066}d\u{061c}e"),
            r#""a\u{200e}b\u{202e}c\u{2066}d\u{61c}e""#
        );
        assert_eq!(normalize_rel_path("./l10n.toml").unwrap(), "l10n.toml");
        assert!(normalize_rel_path("../secret.toml").is_err());
        assert!(normalize_rel_path("/etc/passwd").is_err());
    }
}
