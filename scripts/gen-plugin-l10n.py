#!/usr/bin/env python3
"""Generate typed Rust localization modules from plugin `l10n.toml` catalogs.

Zero third-party Python dependencies (uses stdlib `tomllib`, Python 3.11+).

Targets:
  - `crates/sbm_plugin_sdk/l10n.toml` -> `crates/sbm_plugin_sdk/src/i18n/common.rs`
  - `plugins/<name>/l10n.toml`        -> `plugins/<name>/src/l10n.rs`

Usage:
  python3 scripts/gen-plugin-l10n.py                  # regenerate all catalogs
  python3 scripts/gen-plugin-l10n.py --check          # validate & verify up-to-date
  python3 scripts/gen-plugin-l10n.py --plugin <dir>   # single plugin directory
"""

from __future__ import annotations

import argparse
import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SDK_DIR = ROOT / "crates" / "sbm_plugin_sdk"
PLUGINS_DIR = ROOT / "plugins"

# Canonical order matching `sbm_plugin_sdk::i18n::Lang::ALL`.
LOCALES: tuple[str, ...] = (
    "en",
    "zh",
    "zh-TW",
    "az",
    "de",
    "es",
    "fa",
    "fr",
    "id",
    "it",
    "ja",
    "ko",
    "nl",
    "pt",
    "ru",
    "tr",
    "uk",
)

IDENT_RE = re.compile(r"^[a-z][a-z0-9_]*$")
RUST_KEYWORDS = frozenset({
    "as", "async", "await", "break", "const", "continue", "crate", "dyn",
    "else", "enum", "extern", "false", "fn", "for", "gen", "if", "impl",
    "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref",
    "return", "self", "Self", "static", "struct", "super", "trait", "true",
    "type", "unsafe", "use", "where", "while", "abstract", "become", "box",
    "do", "final", "macro", "override", "priv", "try", "typeof", "unsized",
    "virtual", "yield",
})
RESERVED_METHODS = frozenset({
    "lang", "common", "clone", "fmt", "eq", "ne", "cmp", "hash",
    "default", "from", "into",
})
BIDI_CONTROL_CODEPOINTS = frozenset({
    0x061C, 0x200E, 0x200F,
    *range(0x202A, 0x202F),
    *range(0x2066, 0x206A),
})


class L10nError(Exception):
    pass


def parse_placeholders(text: str, *, context: str) -> tuple[list[str], bool]:
    """Parse `{name}` placeholders and `{{`/`}}` escapes in a single pass.

    Returns `(ordered_unique_names, uses_formatter)` where `uses_formatter` is
    True whenever at least one placeholder or escaped brace is present.
    """
    names: list[str] = []
    seen: set[str] = set()
    uses_formatter = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "{":
            if i + 1 < n and text[i + 1] == "{":
                uses_formatter = True
                i += 2
                continue
            end = text.find("}", i + 1)
            if end == -1:
                raise L10nError(f"{context}: unclosed '{{' in {text!r}")
            name = text[i + 1 : end]
            if not IDENT_RE.match(name) or name in RUST_KEYWORDS:
                raise L10nError(
                    f"{context}: invalid placeholder '{{{name}}}' in {text!r}"
                )
            uses_formatter = True
            if name not in seen:
                seen.add(name)
                names.append(name)
            i = end + 1
            continue
        if ch == "}":
            if i + 1 < n and text[i + 1] == "}":
                uses_formatter = True
                i += 2
                continue
            raise L10nError(f"{context}: unmatched '}}' in {text!r}")
        i += 1
    return names, uses_formatter


def rust_string_literal(s: str) -> str:
    """Encode `s` as a valid double-quoted Rust string literal."""
    out = ['"']
    for ch in s:
        code = ord(ch)
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif code < 0x20 or code == 0x7F or code in BIDI_CONTROL_CODEPOINTS:
            out.append(f"\\u{{{code:x}}}")
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def doc_comment_line(s: str) -> str:
    cleaned = s.replace("\r\n", " ").replace("\n", " ").replace("\r", " ").strip()
    return f"// {cleaned}"


def load_catalog(toml_path: Path) -> list[tuple[str, dict[str, str], list[str], bool]]:
    """Parse and strictly validate a `l10n.toml` catalog."""
    try:
        raw = toml_path.read_text(encoding="utf-8")
        data = tomllib.loads(raw)
    except Exception as exc:
        raise L10nError(f"{toml_path}: failed to parse TOML: {exc}") from exc

    if not isinstance(data, dict) or not data:
        raise L10nError(f"{toml_path}: catalog must define at least one table")

    expected_locales = set(LOCALES)
    entries: list[tuple[str, dict[str, str], list[str], bool]] = []
    for key, table in data.items():
        ctx = f"{toml_path}: [{key}]"
        if not IDENT_RE.match(key) or key in RUST_KEYWORDS or key in RESERVED_METHODS:
            raise L10nError(
                f"{ctx}: key must be a valid snake_case Rust identifier (not keyword/reserved)"
            )
        if not isinstance(table, dict):
            raise L10nError(f"{ctx}: entry must be a TOML table of locale -> string")

        actual_locales = set(table.keys())
        missing = [loc for loc in LOCALES if loc not in actual_locales]
        extra = sorted(actual_locales - expected_locales)
        if missing:
            raise L10nError(f"{ctx}: missing locales: {', '.join(missing)}")
        if extra:
            raise L10nError(f"{ctx}: unknown locales: {', '.join(extra)}")

        en_val = table["en"]
        if not isinstance(en_val, str) or not en_val.strip():
            raise L10nError(f"{ctx}.en: value must be a non-empty string")
        en_placeholders, en_uses_fmt = parse_placeholders(en_val, context=f"{ctx}.en")
        en_ph_set = set(en_placeholders)

        values: dict[str, str] = {}
        uses_fmt = en_uses_fmt
        for loc in LOCALES:
            val = table[loc]
            if not isinstance(val, str) or not val.strip():
                raise L10nError(f"{ctx}.{loc}: value must be a non-empty string")
            ph, loc_uses_fmt = parse_placeholders(val, context=f"{ctx}.{loc}")
            if set(ph) != en_ph_set:
                raise L10nError(
                    f"{ctx}.{loc}: placeholder mismatch: expected {sorted(en_ph_set)}, got {sorted(set(ph))}"
                )
            uses_fmt = uses_fmt or loc_uses_fmt
            values[loc] = val

        entries.append((key, values, en_placeholders, uses_fmt))
    return entries


def render_rust(
    entries: list[tuple[str, dict[str, str], list[str], bool]],
    *,
    is_sdk_common: bool,
) -> str:
    """Render deterministic, clippy-clean Rust localization module."""
    struct_name = "CommonL10n" if is_sdk_common else "L10n"
    fmt_fn = "super::format_display" if is_sdk_common else "sbm_plugin_sdk::i18n::format_display"

    lines: list[str] = [
        "// @generated by scripts/gen-plugin-l10n.py from l10n.toml — DO NOT EDIT.",
        "#![allow(dead_code)]",
        "",
    ]
    if is_sdk_common:
        lines.append("use super::{LANG_COUNT, Lang};")
    else:
        lines.append("use sbm_plugin_sdk::i18n::{CommonL10n, LANG_COUNT, Lang};")

    lines.extend([
        "",
        "#[derive(Debug, Clone, Copy)]",
        f"pub struct {struct_name}(pub Lang);",
        "",
        f"impl {struct_name} {{",
    ])

    if not is_sdk_common:
        lines.extend([
            "    #[inline]",
            "    pub const fn common(self) -> CommonL10n {",
            "        CommonL10n(self.0)",
            "    }",
            "",
        ])

    for idx, (key, values, placeholders, uses_fmt) in enumerate(entries):
        if idx > 0:
            lines.append("")
        lines.append(f"    {doc_comment_line(values['en'])}")
        lines.append("    #[inline]")
        if not uses_fmt:
            lines.append(f"    pub const fn {key}(self) -> &'static str {{")
            lines.append("        const T: [&str; LANG_COUNT] = [")
            for loc in LOCALES:
                lines.append(f"            {rust_string_literal(values[loc])},")
            lines.append("        ];")
            lines.append("        T[self.0.index()]")
            lines.append("    }")
        else:
            params = ", ".join(
                f"{p}: impl std::fmt::Display" for p in placeholders
            )
            sig_args = f"self, {params}" if params else "self"
            lines.append(f"    pub fn {key}({sig_args}) -> String {{")
            lines.append("        const T: [&str; LANG_COUNT] = [")
            for loc in LOCALES:
                lines.append(f"            {rust_string_literal(values[loc])},")
            lines.append("        ];")
            arg_pairs = ", ".join(f'("{p}", &{p})' for p in placeholders)
            lines.append(f"        {fmt_fn}(T[self.0.index()], &[{arg_pairs}])")
            lines.append("    }")

    lines.append("}")
    lines.append("")
    return "\n".join(lines)


def strip_rust_comments_and_literals(text: str) -> str:
    """Strip Rust comments and blank string/char literal contents while preserving line numbers."""
    out: list[str] = []
    i = 0
    n = len(text)

    def _emit_blank(span: str) -> None:
        out.append("".join("\n" if c == "\n" else " " for c in span))

    while i < n:
        ch = text[i]
        prev_is_ident = i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")

        # Raw string literal: r"...", r#"..."#, br#"..."#, cr#"..."#.
        if not prev_is_ident:
            raw_r = -1
            if ch == "r":
                raw_r = i
            elif ch in ("b", "c") and i + 1 < n and text[i + 1] == "r":
                raw_r = i + 1
            if raw_r != -1 and raw_r + 1 < n and text[raw_r + 1] in ('"', "#"):
                j = raw_r + 1
                while j < n and text[j] == "#":
                    j += 1
                if j < n and text[j] == '"':
                    hashes = j - (raw_r + 1)
                    closing = '"' + ("#" * hashes)
                    end = text.find(closing, j + 1)
                    if end == -1:
                        _emit_blank(text[i:])
                        break
                    end += len(closing)
                    _emit_blank(text[i:end])
                    i = end
                    continue

        # Char or byte-char literal (avoid consuming lifetimes like `'a` or `'static`).
        if ch == "'" or (ch == "b" and not prev_is_ident and i + 1 < n and text[i + 1] == "'"):
            q = i if ch == "'" else i + 1
            m_char = re.match(
                r"'(?:\\(?:u\{[0-9A-Fa-f_]+\}|x[0-9A-Fa-f]{2}|.)|[^'\\\n])'",
                text[q:],
            )
            if m_char:
                end = q + m_char.end()
                _emit_blank(text[i:end])
                i = end
                continue

        # Double-quoted string literal (`"..."`, `b"..."`, `c"..."`).
        if ch == '"' or (ch in ("b", "c") and not prev_is_ident and i + 1 < n and text[i + 1] == '"'):
            q = i if ch == '"' else i + 1
            j = q + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == '"':
                    j += 1
                    break
                j += 1
            _emit_blank(text[i:j])
            i = j
            continue

        # Line comment.
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i + 2)
            if nl == -1:
                break
            out.append("\n")
            i = nl + 1
            continue

        # Block comment (Rust supports nesting).
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            j = i + 2
            while j < n and depth > 0:
                if text[j] == "/" and j + 1 < n and text[j + 1] == "*":
                    depth += 1
                    j += 2
                elif text[j] == "*" and j + 1 < n and text[j + 1] == "/":
                    depth -= 1
                    j += 2
                else:
                    if text[j] == "\n":
                        out.append("\n")
                    j += 1
            i = j
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def find_unused_keys(
    entries: list[tuple[str, dict[str, str], list[str], bool]],
    search_dirs: list[Path],
    *,
    exclude_files: set[Path],
    is_sdk_common: bool,
) -> list[str]:
    """Return keys from `entries` that are never invoked in `search_dirs`."""
    corpus_parts: list[str] = []
    for base in search_dirs:
        if not base.exists():
            continue
        for rs_file in sorted(base.rglob("*.rs")):
            if rs_file.resolve() in exclude_files:
                continue
            corpus_parts.append(
                strip_rust_comments_and_literals(rs_file.read_text(encoding="utf-8"))
            )
    corpus = "\n".join(corpus_parts)
    receiver = (
        r"(?:common\s*\(\s*\)|CommonL10n\s*\([^)]*\)|\b(?:c|common))\s*\."
        if is_sdk_common
        else r"\."
    )
    unused: list[str] = []
    for key, _, placeholders, _ in entries:
        call_suffix = r"\s*\(" if placeholders else r"\s*\(\s*\)"
        if not re.search(rf"{receiver}{re.escape(key)}{call_suffix}", corpus):
            unused.append(key)
    return unused


def process_target(
    toml_path: Path,
    out_path: Path,
    *,
    is_sdk_common: bool,
    check: bool,
    check_unused: bool,
    search_dirs: list[Path],
) -> list[str]:
    errors: list[str] = []
    entries = load_catalog(toml_path)
    rendered = render_rust(entries, is_sdk_common=is_sdk_common)

    if check_unused:
        unused = find_unused_keys(
            entries,
            search_dirs,
            exclude_files={out_path.resolve()},
            is_sdk_common=is_sdk_common,
        )
        if unused:
            errors.append(
                f"{toml_path}: unused l10n keys: {', '.join(unused)}"
            )

    if check:
        if not out_path.exists():
            errors.append(f"missing generated file: {out_path} (run scripts/gen-plugin-l10n.py)")
        else:
            existing = out_path.read_text(encoding="utf-8")
            if existing != rendered:
                errors.append(
                    f"stale generated file: {out_path} (run scripts/gen-plugin-l10n.py)"
                )
    else:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        if not out_path.exists() or out_path.read_text(encoding="utf-8") != rendered:
            out_path.write_text(rendered, encoding="utf-8")
            print(f"wrote {out_path.relative_to(ROOT) if out_path.is_relative_to(ROOT) else out_path} ({len(entries)} keys)")
    return errors


def discover_bundled_plugins() -> list[Path]:
    workspace_toml = PLUGINS_DIR / "Cargo.toml"
    data = tomllib.loads(workspace_toml.read_text(encoding="utf-8"))
    members = data.get("workspace", {}).get("members", [])
    return [PLUGINS_DIR / m for m in members]


def check_legacy_calls(plugin_dirs: list[Path]) -> list[str]:
    errors: list[str] = []
    legacy_re = re.compile(
        r"(?:\bpick_zh(?:_tw)?|\bi18n::pick)\s*\(|sbm_plugin_sdk::i18n::(?:\{[^}]*\bpick\b|pick\b)"
    )
    for pdir in plugin_dirs:
        if not (pdir / "l10n.toml").exists():
            continue
        for rs_file in sorted((pdir / "src").rglob("*.rs")):
            if rs_file.name == "l10n.rs":
                continue
            text = strip_rust_comments_and_literals(rs_file.read_text(encoding="utf-8"))
            rel = rs_file.relative_to(ROOT) if rs_file.is_relative_to(ROOT) else rs_file
            for idx, line in enumerate(text.splitlines(), start=1):
                if legacy_re.search(line):
                    errors.append(
                        f"{rel}:{idx}: legacy `pick`/`pick_zh`/`pick_zh_tw` call found in migrated plugin"
                    )
    return errors


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--check",
        action="store_true",
        help="Validate catalogs and verify generated Rust files are up to date without writing.",
    )
    ap.add_argument(
        "--plugin",
        type=Path,
        default=None,
        help="Process a single plugin directory containing `l10n.toml`.",
    )
    ap.add_argument(
        "--allow-unused",
        action="store_true",
        help="Skip unused-key validation.",
    )
    ap.add_argument(
        "--require-all-bundled",
        action="store_true",
        help="Fail if any workspace member under `plugins/` is missing `l10n.toml`.",
    )
    args = ap.parse_args(argv)

    errors: list[str] = []
    try:
        if args.plugin is not None:
            pdir = args.plugin.resolve()
            toml_path = pdir / "l10n.toml"
            out_path = pdir / "src" / "l10n.rs"
            errors.extend(
                process_target(
                    toml_path,
                    out_path,
                    is_sdk_common=False,
                    check=args.check,
                    check_unused=not args.allow_unused,
                    search_dirs=[pdir / "src"],
                )
            )
            if args.check:
                errors.extend(check_legacy_calls([pdir]))
        else:
            plugin_dirs = discover_bundled_plugins()
            sdk_toml = SDK_DIR / "l10n.toml"
            sdk_out = SDK_DIR / "src" / "i18n" / "common.rs"
            if sdk_toml.exists():
                errors.extend(
                    process_target(
                        sdk_toml,
                        sdk_out,
                        is_sdk_common=True,
                        check=args.check,
                        check_unused=(not args.allow_unused and args.require_all_bundled),
                        search_dirs=[SDK_DIR / "src", *[p / "src" for p in plugin_dirs]],
                    )
                )
            for pdir in plugin_dirs:
                toml_path = pdir / "l10n.toml"
                if not toml_path.exists():
                    if args.require_all_bundled:
                        errors.append(f"missing {toml_path.relative_to(ROOT)}")
                    continue
                errors.extend(
                    process_target(
                        toml_path,
                        pdir / "src" / "l10n.rs",
                        is_sdk_common=False,
                        check=args.check,
                        check_unused=not args.allow_unused,
                        search_dirs=[pdir / "src"],
                    )
                )
            if args.check:
                errors.extend(check_legacy_calls(plugin_dirs))
    except L10nError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1
    if args.check:
        print("plugin l10n OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
