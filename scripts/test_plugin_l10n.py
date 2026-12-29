#!/usr/bin/env python3
"""Unit tests for bundled plugin l10n auditing in `scripts/check-l10n.py`."""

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


chk = _load_module("check_l10n", ROOT / "scripts" / "check-l10n.py")


def _all_locales_toml(key: str, en_val: str) -> str:
    lines = [f"[{key}]"]
    for loc in chk.PLUGIN_LOCALES:
        val = en_val if loc == "en" else f"{loc}: {en_val}"
        lines.append(f'{loc} = "{val}"')
    return "\n".join(lines) + "\n"


class PluginL10nAuditTest(unittest.TestCase):
    def test_extracts_placeholders_ignoring_escaped_braces(self):
        self.assertEqual(chk.extract_placeholders("Max {cap} ({{ok}}) {n}"), {"cap", "n"})
        self.assertEqual(chk.extract_placeholders("Literal {{only}}"), set())

    def test_unused_keys_and_legacy_calls_ignore_comments_and_literals(self):
        with tempfile.TemporaryDirectory() as td:
            pdir = Path(td) / "demo"
            (pdir / "src").mkdir(parents=True)
            toml_path = pdir / "l10n.toml"
            toml_path.write_text(
                _all_locales_toml("title", "Demo")
                + "\n"
                + _all_locales_toml("count_msg", "{count} items"),
                encoding="utf-8",
            )

            # Real invocations pass both checks.
            (pdir / "src" / "lib.rs").write_text(
                'fn f<\'a>(t: L10n) {\n'
                '    let _ = \'"\';\n'
                '    let _ = "i18n::pick(t.0, &[], \\"x\\") pick_zh(t.0, \\"a\\", \\"b\\")";\n'
                '    let _ = r#"\n'
                '        pick_zh_tw(t.0, "a", "b", "c")\n'
                '    "#;\n'
                '    let _ = (t.title(), t.count_msg(3));\n'
                '}\n',
                encoding="utf-8",
            )
            self.assertEqual(chk.find_unused_plugin_keys(str(toml_path), [str(pdir / "src")]), [])
            self.assertEqual(chk.find_legacy_plugin_l10n_calls([str(pdir)]), [])

            # Commented-out, literal-embedded, unrelated-receiver, CommonL10n, or wrong-arity calls do not count as usage.
            (pdir / "src" / "lib.rs").write_text(
                'fn f<\'a>(t: L10n) {\n'
                '    let _ = other.title();\n'
                '    let _ = CommonL10n(lang).title();\n'
                '    let _ = t.title(123);\n'
                '    let _ = "t.title()";\n'
                '    let _ = r#"t.count_msg(1)"#;\n'
                '    /* t.count_msg(1) */\n'
                '}\n',
                encoding="utf-8",
            )
            self.assertEqual(
                chk.find_unused_plugin_keys(str(toml_path), [str(pdir / "src")]),
                ["title", "count_msg"],
            )

            # Inline `L10n(...)` (including nested calls) and `l10n` receivers are accepted.
            (pdir / "src" / "lib.rs").write_text(
                'fn f(lang: Lang) {\n'
                '    let l10n = L10n(lang);\n'
                '    let _ = (\n'
                '        L10n(Lang::from_tag(&sbm::app::host::locale())).title(),\n'
                '        l10n.count_msg(2),\n'
                '    );\n'
                '}\n',
                encoding="utf-8",
            )
            self.assertEqual(chk.find_unused_plugin_keys(str(toml_path), [str(pdir / "src")]), [])

            # Real legacy call reports accurate line number past multiline raw string.
            (pdir / "src" / "lib.rs").write_text(
                'fn f(t: L10n) {\n'
                '    let _ = r#"\n'
                '        multiline\n'
                '    "#;\n'
                '    let _ = i18n::pick(t.0, &[], "x");\n'
                '}\n',
                encoding="utf-8",
            )
            errs = chk.find_legacy_plugin_l10n_calls([str(pdir)])
            self.assertEqual(len(errs), 1)
            self.assertIn(":5:", errs[0])

            # Multiline `use sbm_plugin_sdk::i18n::{..., pick}` import is also detected.
            (pdir / "src" / "lib.rs").write_text(
                'use sbm_plugin_sdk::i18n::{\n'
                '    Lang,\n'
                '    pick,\n'
                '};\n',
                encoding="utf-8",
            )
            errs_ml = chk.find_legacy_plugin_l10n_calls([str(pdir)])
            self.assertEqual(len(errs_ml), 1)
            self.assertIn(":1:", errs_ml[0])

    def test_bundled_plugins_audit_clean(self):
        glossary = chk.load_glossary()
        report = chk.audit_plugins(glossary)
        for loc, iss in report.items():
            self.assertEqual(iss["missing"], [], f"missing in {loc}")
            self.assertEqual(iss["extra"], [], f"extra in {loc}")
            self.assertEqual(iss["untranslated"], [], f"untranslated in {loc}")
            self.assertEqual(iss["placeholder_mismatch"], [], f"placeholder mismatch in {loc}")
            self.assertEqual(iss["proper_noun_drift"], [], f"proper noun drift in {loc}")
            self.assertEqual(iss["english_leak"], [], f"english leak in {loc}")
        self.assertEqual(chk.audit_plugin_sources(), [])


if __name__ == "__main__":
    unittest.main()
