#!/usr/bin/env python3
"""Unit tests for `scripts/gen-plugin-l10n.py` and plugin `check-l10n.py`."""

from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


gen = _load_module("gen_plugin_l10n", ROOT / "scripts" / "gen-plugin-l10n.py")
chk = _load_module("check_l10n", ROOT / "scripts" / "check-l10n.py")


def _all_locales_toml(key: str, en_val: str, *, overrides: dict[str, str] | None = None) -> str:
    overrides = overrides or {}
    lines = [f"[{key}]"]
    for loc in gen.LOCALES:
        val = overrides.get(loc, en_val if loc == "en" else f"{loc}: {en_val}")
        lines.append(f'{loc} = "{val}"')
    return "\n".join(lines) + "\n"


class PluginL10nGeneratorTest(unittest.TestCase):
    def test_parses_placeholders_and_escaped_braces(self):
        names, fmt = gen.parse_placeholders("Hello {user}, {count} items ({user}) {{raw}}", context="t")
        self.assertEqual(names, ["user", "count"])
        self.assertTrue(fmt)

        names2, fmt2 = gen.parse_placeholders("Plain text", context="t")
        self.assertEqual(names2, [])
        self.assertFalse(fmt2)

        names3, fmt3 = gen.parse_placeholders("Escaped {{braces}} only", context="t")
        self.assertEqual(names3, [])
        self.assertTrue(fmt3)

    def test_rejects_malformed_placeholders_and_keywords(self):
        with self.assertRaises(gen.L10nError):
            gen.parse_placeholders("Unclosed {name", context="t")
        with self.assertRaises(gen.L10nError):
            gen.parse_placeholders("Stray } brace", context="t")
        with self.assertRaises(gen.L10nError):
            gen.parse_placeholders("Bad {type} keyword", context="t")
        with self.assertRaises(gen.L10nError):
            gen.parse_placeholders("Bad {CamelCase}", context="t")

    def test_escapes_bidi_controls_and_rejects_reserved_trait_methods(self):
        lit = gen.rust_string_literal("a\u200eb\u202ec\u2066d\u061ce")
        self.assertEqual(lit, r'"a\u{200e}b\u{202e}c\u{2066}d\u{61c}e"')
        self.assertEqual(gen.doc_comment_line("Uses <group> & [tag]"), "// Uses <group> & [tag]")

        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "l10n.toml"
            p.write_text(_all_locales_toml("clone", "Clone"), encoding="utf-8")
            with self.assertRaises(gen.L10nError):
                gen.load_catalog(p)

    def test_rejects_missing_locale_and_placeholder_mismatch(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "l10n.toml"
            p.write_text('[hello]\nen = "Hi"\nzh = "你好"\n', encoding="utf-8")
            with self.assertRaises(gen.L10nError) as ctx:
                gen.load_catalog(p)
            self.assertIn("missing locales", str(ctx.exception))

            p.write_text(
                _all_locales_toml("greet", "Hi {name}", overrides={"de": "Hallo {wrong}"}),
                encoding="utf-8",
            )
            with self.assertRaises(gen.L10nError) as ctx2:
                gen.load_catalog(p)
            self.assertIn("placeholder mismatch", str(ctx2.exception))

    def test_generates_and_checks_single_plugin_and_unused_keys(self):
        with tempfile.TemporaryDirectory() as td:
            pdir = Path(td) / "demo"
            (pdir / "src").mkdir(parents=True)
            toml_text = (
                _all_locales_toml("title", "Demo")
                + "\n"
                + _all_locales_toml("count_msg", "{count} items")
            )
            (pdir / "l10n.toml").write_text(toml_text, encoding="utf-8")
            (pdir / "src" / "lib.rs").write_text(
                "fn f(t: L10n) { let _ = (t.title(), t.count_msg(3)); }\n",
                encoding="utf-8",
            )

            self.assertEqual(gen.main(["--plugin", str(pdir)]), 0)
            out_rs = (pdir / "src" / "l10n.rs").read_text(encoding="utf-8")
            self.assertIn("pub const fn title(self) -> &'static str", out_rs)
            self.assertIn("pub fn count_msg(self, count: impl std::fmt::Display) -> String", out_rs)
            self.assertIn(
                'sbm_plugin_sdk::i18n::format_display(T[self.0.index()], &[("count", &count)])',
                out_rs,
            )

            # `--check` passes when synchronized and all keys used.
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check"]), 0)

            # Stale generated file fails `--check`.
            (pdir / "src" / "l10n.rs").write_text(out_rs + "\n// drift\n", encoding="utf-8")
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check"]), 1)

            # Unused key fails `--check`, including commented-out, literal-embedded, and wrong-arity calls.
            self.assertEqual(gen.main(["--plugin", str(pdir)]), 0)
            (pdir / "src" / "lib.rs").write_text(
                'fn f<\'a>(t: L10n) {\n'
                '    let _ = other.title(123);\n'
                '    let _ = "t.title()";\n'
                '    let _ = r#"t.count_msg(1)"#;\n'
                '    let _ = \'"\';\n'
                '    /* t.count_msg(1) */\n'
                '}\n',
                encoding="utf-8",
            )
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check"]), 1)
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check", "--allow-unused"]), 0)

            # Text inside string/char literals never triggers false legacy-call errors.
            (pdir / "src" / "lib.rs").write_text(
                'fn f<\'a>(t: L10n) {\n'
                '    let _ = \'"\';\n'
                '    let _ = "i18n::pick(t.0, &[], \\"x\\") pick_zh(t.0, \\"a\\", \\"b\\")";\n'
                '    let _ = r#"\n'
                '        pick_zh_tw(t.0, "a", "b", "c")\n'
                '    "#;\n'
                '    let _ = (t.title(), t.count_msg(1));\n'
                '}\n',
                encoding="utf-8",
            )
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check"]), 0)

            # Real legacy `pick_zh` / `i18n::pick` calls fail `--plugin --check` with accurate line numbers.
            (pdir / "src" / "lib.rs").write_text(
                'fn f(t: L10n) {\n'
                '    let _ = r#"\n'
                '        multiline\n'
                '    "#;\n'
                '    let _ = (t.title(), t.count_msg(1), i18n::pick(t.0, &[], "x"));\n'
                '}\n',
                encoding="utf-8",
            )
            legacy_errs = gen.check_legacy_calls([pdir])
            self.assertEqual(len(legacy_errs), 1)
            self.assertIn(":5:", legacy_errs[0])
            self.assertEqual(gen.main(["--plugin", str(pdir), "--check"]), 1)

    def test_check_l10n_extracts_placeholders_and_detects_plugin_issues(self):
        glossary = chk.load_glossary()
        self.assertEqual(chk.extract_placeholders("Max {cap} ({{ok}})"), {"cap"})
        report = chk.audit_plugins(glossary)
        # All bundled catalogs + SDK common catalog are audited with zero issues.
        for loc, iss in report.items():
            self.assertEqual(iss["missing"], [], f"missing in {loc}")
            self.assertEqual(iss["extra"], [], f"extra in {loc}")
            self.assertEqual(iss["untranslated"], [], f"untranslated in {loc}")
            self.assertEqual(iss["placeholder_mismatch"], [], f"placeholder mismatch in {loc}")
            self.assertEqual(iss["proper_noun_drift"], [], f"proper noun drift in {loc}")
            self.assertEqual(iss["english_leak"], [], f"english leak in {loc}")


if __name__ == "__main__":
    unittest.main()
