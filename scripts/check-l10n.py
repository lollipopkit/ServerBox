#!/usr/bin/env python3
"""Audit ServerBox i18n files against lib/l10n/glossary.json.

Checks:
  1. Missing keys (compared to English template)
  2. Extra/stale keys not present in English template
  3. Placeholder consistency ({name} placeholders)
  4. Untranslated English strings (identical to English outside glossary allowlist)
  5. Proper-noun preservation (strict_proper_nouns from glossary.json)
  6. English-sentence leakage in non-Latin locales

Usage:
  python3 scripts/check-l10n.py                  # audit Flutter ARB + Monitor + Plugins
  python3 scripts/check-l10n.py --app-only       # Flutter ARB only
  python3 scripts/check-l10n.py --monitor-only   # Monitor frontend only
  python3 scripts/check-l10n.py --plugins-only   # Bundled plugins + SDK TOML only
  python3 scripts/check-l10n.py --dump LOCALE    # print all issues for a locale as JSON
"""

import argparse
import glob
import json
import os
import re
import sys
import tomllib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GLOSSARY_PATH = os.path.join(ROOT, "lib", "l10n", "glossary.json")
ARB_DIR = os.path.join(ROOT, "lib", "l10n")
MONITOR_I18N_DIR = os.path.join(ROOT, "monitor", "frontend", "src", "i18n")
SDK_L10N_TOML = os.path.join(ROOT, "crates", "sbm_plugin_sdk", "l10n.toml")
PLUGINS_DIR = os.path.join(ROOT, "plugins")
PLUGIN_LOCALES = (
    "en", "zh", "zh-TW", "az", "de", "es", "fa", "fr",
    "id", "it", "ja", "ko", "nl", "pt", "ru", "tr", "uk",
)

NON_LATIN_LOCALES = {"zh", "zh_tw", "zh-CN", "zh-TW", "ja", "ko", "ru", "uk", "fa"}
ENGLISH_STOPWORDS = {
    "the", "and", "for", "with", "from", "that", "this", "not", "are", "was",
    "have", "will", "can", "your", "you", "into", "only", "when", "all",
    "does", "did", "been", "has", "without", "before", "after", "between",
    "about", "because", "should", "could", "would", "please", "click",
    "select", "enter", "cannot", "failed", "unable", "already", "still",
    "instead", "above", "below",
}

PLACEHOLDER_RE = re.compile(r"\{([A-Za-z_][A-Za-z0-9_]*)(?:,|\})")


def load_glossary():
    with open(GLOSSARY_PATH, encoding="utf-8") as f:
        return json.load(f)


def extract_placeholders(text):
    """Extract ICU/typesafe-i18n/plugin placeholder names (ignoring `{{`/`}}` escapes)."""
    names = set()
    # Skip nested ICU plural/select bodies' literal text; capture top-level {name} and {name, ...}
    depth = 0
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "{":
            if depth == 0 and i + 1 < n and text[i + 1] == "{":
                i += 2
                continue
            if depth == 0:
                m = re.match(r"\{([A-Za-z_][A-Za-z0-9_]*)(?::[^}]*)?(?:,|\})", text[i:])
                if m:
                    names.add(m.group(1))
            depth += 1
        elif ch == "}":
            if depth == 0 and i + 1 < n and text[i + 1] == "}":
                i += 2
                continue
            depth = max(0, depth - 1)
        i += 1
    return names


def is_allowed_verbatim(key, val, loc, domain, glossary):
    if key in glossary["verbatim_keys"].get(domain, []):
        return True
    if val in glossary["verbatim_values"]:
        return True
    # Normalize monitor locale names (zh-CN -> zh, zh-TW -> zh_tw)
    norm_loc = {"zh-CN": "zh", "zh-TW": "zh_tw"}.get(loc, loc)
    if val in glossary["locale_cognates"].get(norm_loc, []):
        return True
    # Pure punctuation / numbers / placeholders / technical patterns (e.g. "0 B", "{a}/{b}")
    stripped = re.sub(r"\{[^}]+\}", "", val)
    stripped = re.sub(r"[\d\s\W_]+", "", stripped)
    if not stripped:
        return True
    # Purely composed of proper nouns / technical terms + punctuation/placeholders
    rem = re.sub(r"\{[^}]+\}", " ", val)
    terms = glossary["strict_proper_nouns"] + glossary.get("technical_terms", [])
    for noun in sorted(terms, key=len, reverse=True):
        rem = re.sub(r"(?<![A-Za-z0-9])" + re.escape(noun) + r"(?![A-Za-z0-9])", " ", rem)
    rem = re.sub(r"[\d\s\W_]+", "", rem)
    if not rem:
        return True
    return False


def check_proper_nouns(key, en_val, loc_val, loc, glossary):
    norm_loc = {"zh-CN": "zh", "zh-TW": "zh_tw"}.get(loc, loc)
    exempt = set(glossary.get("proper_noun_exceptions", {}).get(norm_loc, {}).get(key, []))
    missing = []
    for noun in glossary["strict_proper_nouns"]:
        if noun in exempt:
            continue
        if re.search(r"(?<![A-Za-z0-9])" + re.escape(noun) + r"(?![A-Za-z0-9])", en_val):
            if noun not in loc_val:
                missing.append(noun)
    return missing


def check_english_leak(loc, val, glossary):
    if loc not in NON_LATIN_LOCALES:
        return []
    cleaned = re.sub(r"\{[^}]+\}|https?://\S+|`[^`]+`", " ", val)
    terms = glossary["strict_proper_nouns"] + glossary.get("technical_terms", [])
    for noun in sorted(terms, key=len, reverse=True):
        cleaned = re.sub(r"(?<![A-Za-z0-9])" + re.escape(noun) + r"(?![A-Za-z0-9])", " ", cleaned)
    words = [w.lower() for w in re.findall(r"\b[A-Za-z]{2,}\b", cleaned)]
    hits = [w for w in words if w in ENGLISH_STOPWORDS]
    return hits if len(hits) >= 2 else []


def audit_arb(glossary):
    with open(os.path.join(ARB_DIR, "app_en.arb"), encoding="utf-8") as f:
        en = {k: v for k, v in json.load(f).items() if not k.startswith("@")}

    report = {}
    for path in sorted(glob.glob(os.path.join(ARB_DIR, "app_*.arb"))):
        loc = os.path.basename(path)[4:-4]
        if loc == "en":
            continue
        with open(path, encoding="utf-8") as f:
            data = {k: v for k, v in json.load(f).items() if not k.startswith("@")}

        issues = {
            "missing": [],
            "extra": [],
            "untranslated": [],
            "placeholder_mismatch": [],
            "proper_noun_drift": [],
            "english_leak": [],
        }

        for k, ev in en.items():
            if k not in data:
                issues["missing"].append({"key": k, "en": ev})
                continue
            dv = data[k]
            if not isinstance(dv, str) or not isinstance(ev, str):
                continue

            en_ph = extract_placeholders(ev)
            dv_ph = extract_placeholders(dv)
            if en_ph != dv_ph:
                issues["placeholder_mismatch"].append({
                    "key": k,
                    "en_placeholders": sorted(en_ph),
                    "loc_placeholders": sorted(dv_ph),
                })

            if dv == ev and not is_allowed_verbatim(k, ev, loc, "app", glossary):
                issues["untranslated"].append({"key": k, "en": ev})

            pn = check_proper_nouns(k, ev, dv, loc, glossary)
            if pn:
                issues["proper_noun_drift"].append({
                    "key": k,
                    "missing_nouns": pn,
                    "en": ev,
                    "val": dv,
                })

            leak = check_english_leak(loc, dv, glossary)
            if leak and dv != ev:
                issues["english_leak"].append({
                    "key": k,
                    "words": leak,
                    "val": dv,
                })

        for k in data:
            if k not in en:
                issues["extra"].append(k)

        report[loc] = issues
    return report


def parse_monitor_ts(path):
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()
    stack = []
    out = {}
    i = 0
    n = len(lines)
    while i < n:
        s = lines[i].strip()
        m_open = re.match(r"^([A-Za-z0-9_]+):\s*\{$", s)
        if m_open:
            stack.append(m_open.group(1))
            i += 1
            continue
        if s.startswith("}"):
            if stack:
                stack.pop()
            i += 1
            continue
        m_kv = re.match(r"^([A-Za-z0-9_]+):\s*([\"'])(.*)\2,?\s*$", s)
        if m_kv:
            key = ".".join(stack + [m_kv.group(1)])
            out[key] = m_kv.group(3)
            i += 1
            continue
        # Handle two-line `key:\n  'value',` entries
        m_key_only = re.match(r"^([A-Za-z0-9_]+):\s*$", s)
        if m_key_only and i + 1 < n:
            nxt = lines[i + 1].strip()
            m_val = re.match(r"^([\"'])(.*)\1,?\s*$", nxt)
            if m_val:
                key = ".".join(stack + [m_key_only.group(1)])
                out[key] = m_val.group(2)
                i += 2
                continue
        i += 1
    return out


def audit_monitor(glossary):
    en_path = os.path.join(MONITOR_I18N_DIR, "en", "index.ts")
    if not os.path.exists(en_path):
        return {}
    en = parse_monitor_ts(en_path)
    report = {}
    for path in sorted(glob.glob(os.path.join(MONITOR_I18N_DIR, "*", "index.ts"))):
        loc = os.path.basename(os.path.dirname(path))
        if loc == "en":
            continue
        data = parse_monitor_ts(path)
        issues = {
            "missing": [],
            "extra": [],
            "untranslated": [],
            "placeholder_mismatch": [],
            "proper_noun_drift": [],
            "english_leak": [],
        }
        for k, ev in en.items():
            if k not in data:
                issues["missing"].append({"key": k, "en": ev})
                continue
            dv = data[k]
            en_ph = extract_placeholders(ev)
            dv_ph = extract_placeholders(dv)
            if en_ph != dv_ph:
                issues["placeholder_mismatch"].append({
                    "key": k,
                    "en_placeholders": sorted(en_ph),
                    "loc_placeholders": sorted(dv_ph),
                })
            if dv == ev and not is_allowed_verbatim(k, ev, loc, "monitor", glossary):
                issues["untranslated"].append({"key": k, "en": ev})
            pn = check_proper_nouns(k, ev, dv, loc, glossary)
            if pn:
                issues["proper_noun_drift"].append({
                    "key": k,
                    "missing_nouns": pn,
                    "en": ev,
                    "val": dv,
                })
            leak = check_english_leak(loc, dv, glossary)
            if leak and dv != ev:
                issues["english_leak"].append({
                    "key": k,
                    "words": leak,
                    "val": dv,
                })
        for k in data:
            if k not in en:
                issues["extra"].append(k)
        report[loc] = issues
    return report


def audit_plugins(glossary):
    paths = []
    if os.path.exists(SDK_L10N_TOML):
        paths.append(("sdk", SDK_L10N_TOML))
    for path in sorted(glob.glob(os.path.join(PLUGINS_DIR, "*", "l10n.toml"))):
        plugin = os.path.basename(os.path.dirname(path))
        paths.append((plugin, path))

    report = {
        loc: {
            "missing": [],
            "extra": [],
            "untranslated": [],
            "placeholder_mismatch": [],
            "proper_noun_drift": [],
            "english_leak": [],
        }
        for loc in PLUGIN_LOCALES
        if loc != "en"
    }
    expected = set(PLUGIN_LOCALES)

    for scope, path in paths:
        with open(path, "rb") as f:
            data = tomllib.load(f)
        for key, table in data.items():
            full_key = f"{scope}.{key}"
            if not isinstance(table, dict):
                report.setdefault("en", {
                    "missing": [],
                    "extra": [],
                    "untranslated": [],
                    "placeholder_mismatch": [],
                    "proper_noun_drift": [],
                    "english_leak": [],
                })["missing"].append({"key": full_key, "en": "<non-table entry>"})
                continue
            ev = table.get("en")
            if not isinstance(ev, str) or not ev.strip():
                report.setdefault("en", {
                    "missing": [],
                    "extra": [],
                    "untranslated": [],
                    "placeholder_mismatch": [],
                    "proper_noun_drift": [],
                    "english_leak": [],
                })["missing"].append({"key": full_key, "en": ""})
                ev = ""
            en_ph = extract_placeholders(ev) if ev else set()
            for loc in PLUGIN_LOCALES:
                if loc == "en":
                    continue
                issues = report[loc]
                if loc not in table or not isinstance(table[loc], str) or not table[loc].strip():
                    issues["missing"].append({"key": full_key, "en": ev})
                    continue
                dv = table[loc]
                dv_ph = extract_placeholders(dv)
                if en_ph != dv_ph:
                    issues["placeholder_mismatch"].append({
                        "key": full_key,
                        "en_placeholders": sorted(en_ph),
                        "loc_placeholders": sorted(dv_ph),
                    })
                if dv == ev and not is_allowed_verbatim(full_key, ev, loc, "plugins", glossary):
                    issues["untranslated"].append({"key": full_key, "en": ev})
                pn = check_proper_nouns(full_key, ev, dv, loc, glossary)
                if pn:
                    issues["proper_noun_drift"].append({
                        "key": full_key,
                        "missing_nouns": pn,
                        "en": ev,
                        "val": dv,
                    })
                leak = check_english_leak(loc, dv, glossary)
                if leak and dv != ev:
                    issues["english_leak"].append({
                        "key": full_key,
                        "words": leak,
                        "val": dv,
                    })
            for extra_loc in sorted(set(table.keys()) - expected):
                report.setdefault(
                    extra_loc,
                    {
                        "missing": [],
                        "extra": [],
                        "untranslated": [],
                        "placeholder_mismatch": [],
                        "proper_noun_drift": [],
                        "english_leak": [],
                    },
                )["extra"].append(f"{full_key}.{extra_loc}")
    return report


def strip_rust_comments_and_literals(text):
    """Strip Rust comments and blank string/char literal contents while preserving line numbers."""
    out = []
    i = 0
    n = len(text)

    def emit_blank(span):
        out.append("".join("\n" if c == "\n" else " " for c in span))

    while i < n:
        ch = text[i]
        prev_is_ident = i > 0 and (text[i - 1].isalnum() or text[i - 1] == "_")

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
                        emit_blank(text[i:])
                        break
                    end += len(closing)
                    emit_blank(text[i:end])
                    i = end
                    continue

        if ch == "'" or (ch == "b" and not prev_is_ident and i + 1 < n and text[i + 1] == "'"):
            q = i if ch == "'" else i + 1
            m_char = re.match(
                r"'(?:\\(?:u\{[0-9A-Fa-f_]+\}|x[0-9A-Fa-f]{2}|.)|[^'\\\n])'",
                text[q:],
            )
            if m_char:
                end = q + m_char.end()
                emit_blank(text[i:end])
                i = end
                continue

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
            emit_blank(text[i:j])
            i = j
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i + 2)
            if nl == -1:
                break
            out.append("\n")
            i = nl + 1
            continue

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


def _discover_bundled_plugin_dirs():
    workspace_toml = os.path.join(PLUGINS_DIR, "Cargo.toml")
    if not os.path.exists(workspace_toml):
        return []
    with open(workspace_toml, "rb") as f:
        data = tomllib.load(f)
    return [os.path.join(PLUGINS_DIR, m) for m in data.get("workspace", {}).get("members", [])]


def find_unused_plugin_keys(toml_path, search_dirs, *, is_sdk_common=False):
    """Return keys in `toml_path` that are never invoked in `search_dirs`."""
    with open(toml_path, "rb") as f:
        data = tomllib.load(f)
    corpus_parts = []
    for base in search_dirs:
        if not os.path.isdir(base):
            continue
        for dirpath, _, filenames in os.walk(base):
            for fname in sorted(filenames):
                if not fname.endswith(".rs"):
                    continue
                full = os.path.join(dirpath, fname)
                with open(full, encoding="utf-8") as rf:
                    corpus_parts.append(strip_rust_comments_and_literals(rf.read()))
    corpus = "\n".join(corpus_parts)
    balanced_args = r"(?:[^()]|\((?:[^()]|\([^()]*\))*\))*"
    receiver = (
        rf"\b(?:common\s*\(\s*\)|CommonL10n\s*\({balanced_args}\)|c|common)\s*\."
        if is_sdk_common
        else rf"\b(?:L10n\s*\({balanced_args}\)|t|l10n)\s*\."
    )
    unused = []
    for key, table in data.items():
        if not isinstance(table, dict):
            continue
        en_val = table.get("en", "")
        has_args = bool(extract_placeholders(en_val)) if isinstance(en_val, str) else False
        call_suffix = r"\s*\(" if has_args else r"\s*\(\s*\)"
        if not re.search(rf"{receiver}{re.escape(key)}{call_suffix}", corpus):
            unused.append(key)
    return unused


def find_legacy_plugin_l10n_calls(plugin_dirs):
    """Return diagnostics for legacy `pick_zh`/`pick_zh_tw`/`i18n::pick` calls or imports in plugins."""
    legacy_re = re.compile(
        r"(?:\bpick_zh(?:_tw)?|\bi18n::pick)\s*\(|"
        r"sbm_plugin_sdk::i18n::(?:\{[^}]*\b(?:pick|pick_zh|pick_zh_tw)\b|(?:pick|pick_zh|pick_zh_tw)\b)",
        re.DOTALL,
    )
    issues = []
    for pdir in plugin_dirs:
        src_dir = os.path.join(pdir, "src")
        if not os.path.isdir(src_dir):
            continue
        for dirpath, _, filenames in os.walk(src_dir):
            for fname in sorted(filenames):
                if not fname.endswith(".rs"):
                    continue
                full = os.path.join(dirpath, fname)
                with open(full, encoding="utf-8") as rf:
                    text = strip_rust_comments_and_literals(rf.read())
                rel = os.path.relpath(full, ROOT)
                for m in legacy_re.finditer(text):
                    line_no = text.count("\n", 0, m.start()) + 1
                    issues.append(
                        f"{rel}:{line_no}: legacy `pick`/`pick_zh`/`pick_zh_tw` call or import found in bundled plugin"
                    )
    return issues


def _check_manifest_localized(rel_dir, label, val, expected_locales, issues):
    if not isinstance(val, dict):
        issues.append(f"{rel_dir}/manifest.json.{label}: expected 17-locale object")
        return
    missing = [
        loc for loc in PLUGIN_LOCALES
        if loc not in val or not isinstance(val[loc], str) or not val[loc].strip()
    ]
    extra = sorted(set(val.keys()) - expected_locales)
    if missing:
        issues.append(f"{rel_dir}/manifest.json.{label}: missing or empty locales: {', '.join(missing)}")
    if extra:
        issues.append(f"{rel_dir}/manifest.json.{label}: unknown locales: {', '.join(extra)}")


def audit_plugin_sources():
    """Verify bundled plugin l10n hygiene: catalog presence, zero unused keys, zero legacy calls."""
    issues = []
    plugin_dirs = _discover_bundled_plugin_dirs()
    expected_locales = set(PLUGIN_LOCALES)

    stale_sdk = os.path.join(ROOT, "crates", "sbm_plugin_sdk", "src", "i18n", "common.rs")
    if os.path.exists(stale_sdk):
        issues.append(
            "crates/sbm_plugin_sdk/src/i18n/common.rs: stale generated file (use define_common_l10n!)"
        )

    if os.path.exists(SDK_L10N_TOML):
        unused_sdk = find_unused_plugin_keys(
            SDK_L10N_TOML,
            [os.path.join(ROOT, "crates", "sbm_plugin_sdk", "src")]
            + [os.path.join(p, "src") for p in plugin_dirs],
            is_sdk_common=True,
        )
        if unused_sdk:
            issues.append(f"crates/sbm_plugin_sdk/l10n.toml: unused keys: {', '.join(unused_sdk)}")

    for pdir in plugin_dirs:
        rel_dir = os.path.relpath(pdir, ROOT)
        toml_path = os.path.join(pdir, "l10n.toml")
        stale_rs = os.path.join(pdir, "src", "l10n.rs")
        if os.path.exists(stale_rs):
            issues.append(f"{rel_dir}/src/l10n.rs: stale generated file (use define_l10n!)")
        if not os.path.exists(toml_path):
            issues.append(f"{rel_dir}/l10n.toml: missing bundled plugin catalog")
            continue
        unused = find_unused_plugin_keys(toml_path, [os.path.join(pdir, "src")], is_sdk_common=False)
        if unused:
            issues.append(f"{rel_dir}/l10n.toml: unused keys: {', '.join(unused)}")

        manifest_path = os.path.join(pdir, "manifest.json")
        if os.path.exists(manifest_path):
            with open(manifest_path, encoding="utf-8") as mf:
                manifest = json.load(mf)
            for field in ("title", "description"):
                _check_manifest_localized(rel_dir, field, manifest.get(field), expected_locales, issues)
            for dep in manifest.get("dependencies", []):
                if "purpose" in dep:
                    tool = dep.get("tool", "?")
                    _check_manifest_localized(
                        rel_dir,
                        f"dependencies[{tool}].purpose",
                        dep.get("purpose"),
                        expected_locales,
                        issues,
                    )

    issues.extend(find_legacy_plugin_l10n_calls(plugin_dirs))
    return issues


def print_summary(title, report):
    print(f"=== {title} ===")
    total_issues = 0
    for loc, iss in report.items():
        counts = {k: len(v) for k, v in iss.items()}
        loc_total = sum(counts.values())
        total_issues += loc_total
        print(
            f"  {loc:6s} | miss={counts['missing']:3d} | extra={counts['extra']:2d} "
            f"| untrans={counts['untranslated']:3d} | ph={counts['placeholder_mismatch']:2d} "
            f"| noun={counts['proper_noun_drift']:2d} | leak={counts['english_leak']:2d}"
        )
    print(f"Total {title} issues: {total_issues}\n")
    return total_issues


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--app-only", action="store_true")
    ap.add_argument("--monitor-only", action="store_true")
    ap.add_argument("--plugins-only", action="store_true")
    ap.add_argument("--dump", help="Dump full JSON issues for a specific locale (or 'all')")
    ap.add_argument("--domain", choices=["app", "monitor", "plugins"], default=None)
    args = ap.parse_args()

    glossary = load_glossary()

    if args.dump:
        domain = args.domain
        if domain is None:
            if args.plugins_only:
                domain = "plugins"
            elif args.monitor_only:
                domain = "monitor"
            else:
                domain = "app"
        if domain == "app":
            rep = audit_arb(glossary)
        elif domain == "monitor":
            rep = audit_monitor(glossary)
        else:
            rep = audit_plugins(glossary)
        out = rep if args.dump == "all" else {args.dump: rep.get(args.dump, {})}
        print(json.dumps(out, ensure_ascii=False, indent=2))
        return

    run_all = not (args.app_only or args.monitor_only or args.plugins_only)
    total = 0
    if run_all or args.app_only:
        total += print_summary("Flutter ARB (lib/l10n)", audit_arb(glossary))
    if run_all or args.monitor_only:
        total += print_summary("Monitor Frontend (monitor/frontend/src/i18n)", audit_monitor(glossary))
    if run_all or args.plugins_only:
        total += print_summary("Bundled Plugins (l10n.toml)", audit_plugins(glossary))
        src_issues = audit_plugin_sources()
        if src_issues:
            print("=== Bundled Plugins Source Hygiene ===")
            for item in src_issues:
                print(f"  {item}")
            print(f"Total Bundled Plugins source issues: {len(src_issues)}\n")
            total += len(src_issues)

    sys.exit(1 if total > 0 else 0)


if __name__ == "__main__":
    main()
