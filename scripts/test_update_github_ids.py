#!/usr/bin/env python3
"""Unit tests for scripts/update-github-ids.py."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT_PATH = Path(__file__).resolve().parent / "update-github-ids.py"
SPEC = importlib.util.spec_from_file_location("update_github_ids", SCRIPT_PATH)
assert SPEC and SPEC.loader
mod = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = mod
SPEC.loader.exec_module(mod)


SAMPLE_DART = """\
import 'package:server_box/data/res/url.dart';

abstract final class GithubIds {
  // Thanks
  static const contributors = <GhId>{
    'Alice',
    'Bob',
  };

  static const participants = <GhId>{
    'Charlie',
    'OldName',
    'Dana',
  };
}

typedef GhId = String;
"""


class UpdateGithubIdsTest(unittest.TestCase):
    def test_parse_and_render_roundtrip_preserves_file_structure(self) -> None:
        c, p = mod.parse_github_ids(SAMPLE_DART)
        self.assertEqual(c, ["Alice", "Bob"])
        self.assertEqual(p, ["Charlie", "OldName", "Dana"])
        rendered = mod.render_github_ids(SAMPLE_DART, c, p)
        self.assertEqual(rendered, SAMPLE_DART)

    def test_parse_ignores_comment_lines_and_handles_empty_set(self) -> None:
        src = (
            "class GithubIds {\n"
            "  static const contributors = <GhId>{};\n"
            "  static const participants = <GhId>{\n"
            "    // don't parse 'commented'\n"
            "    'Alice', // formerly 'OldAlias'\n"
            "  };\n"
            "}\n"
        )
        c, p = mod.parse_github_ids(src)
        self.assertEqual(c, [])
        self.assertEqual(p, ["Alice"])
        rendered = mod.render_github_ids(src, ["Bob"], [])
        self.assertIn("static const contributors = <GhId>{\n    'Bob',\n  };", rendered)
        self.assertIn("static const participants = <GhId>{};", rendered)

    def test_validate_rejects_overlap_duplicates_newlines_and_bad_logins(self) -> None:
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["Alice", "alice"], [])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["Alice"], ["ALICE"])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["bad'login"], [])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["-leading"], [])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["trailing-"], [])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["double--hyphen"], [])
        with self.assertRaises(ValueError):
            mod.validate_id_lists(["alice\n"], [])

    def test_validate_repo_and_parse_args(self) -> None:
        self.assertEqual(mod.validate_repo("lollipopkit/ServerBox"), "lollipopkit/ServerBox")
        for bad in ("onlyowner", "a/b/c", "../evil", "owner/repo?foo=1", "owner/repo#x"):
            with self.assertRaises(ValueError):
                mod.validate_repo(bad)

        self.assertEqual(mod._parse_rename_args(["Old=New"]), {"old": ("Old", "New")})
        for bad in ("noequals", "=New", "Old=", "Old=bad--name", "Old=new\nline", "Old=new line"):
            with self.assertRaises(ValueError):
                mod._parse_rename_args([bad])

        self.assertEqual(mod.parse_since_arg("2026-12-10"), "2026-12-10T00:00:00Z")
        self.assertEqual(mod.parse_since_arg("2026-12-10T08:00:00+08:00"), "2026-12-10T00:00:00Z")
        self.assertEqual(mod.parse_since_arg("2026-12-10T12:30:00"), "2026-12-10T12:30:00Z")
        with self.assertRaises(ValueError):
            mod.parse_since_arg("2026-02-31")

    def test_substantive_issue_pr_and_comment_filters(self) -> None:
        ok, _ = mod.is_substantive_issue({
            "number": 1,
            "title": "Te",
            "body": "_Originally posted by @u in https://github.com/a/b/issues/1_",
        })
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_issue({
            "number": 2,
            "title": "Real bug",
            "body": "",
            "labels": [{"name": "spam"}],
        })
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_issue({
            "number": 3,
            "title": "能否添加 SSH 端口转发功能",
            "body": "如上",
        })
        self.assertTrue(ok)

        ok, _ = mod.is_substantive_unmerged_pr({
            "number": 4,
            "labels": [{"name": "invalid"}],
        })
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_comment("I have read the CLA Document and I hereby sign the CLA")
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_comment(
            "> Please comment below to sign the CLA\n\n"
            "I have read the CLA Document and I hereby sign the CLA."
        )
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_comment("> quoted line 1\n> quoted line 2\n")
        self.assertFalse(ok)

        ok, _ = mod.is_substantive_comment("> quoted\n\nReproduced on Win11 too.")
        self.assertTrue(ok)

    def test_plan_promotes_renames_filters_and_is_idempotent(self) -> None:
        plan = mod.build_update_plan(
            ["Alice", "Bob"],
            ["Charlie", "OldName", "Dana"],
            api_contributors=[
                {"login": "Alice", "contributions": 5},
                {"login": "HistContrib", "contributions": 1},
                {"login": "Charlie", "contributions": 2},
                {"login": "dependabot[bot]", "type": "Bot", "contributions": 3},
                {"login": "lollipopkit", "contributions": 100},
            ],
            recent_prs=[
                {"number": 200, "user": {"login": "Charlie"}, "merged_at": "2026-12-25T00:00:00Z", "state": "closed"},
                {"number": 210, "user": {"login": "NewContrib"}, "merged_at": "2026-12-26T00:00:00Z", "state": "closed"},
                {"number": 215, "user": {"login": "UnmergedPrUser"}, "merged_at": None, "state": "closed", "labels": []},
                {"number": 216, "user": {"login": "SpamPrUser"}, "merged_at": None, "state": "closed", "labels": [{"name": "spam"}]},
            ],
            recent_issues=[
                {"number": 201, "user": {"login": "NewName"}, "title": "Valid bug", "body": "Details", "state": "closed", "state_reason": "completed"},
                {"number": 205, "user": {"login": "IssueAuthor"}, "title": "Feature request", "body": "Please add X", "state": "open"},
                {"number": 206, "user": {"login": "StubUser"}, "title": "Te", "body": "_Originally posted by @StubUser in https://example.com/1_", "state": "closed"},
                {"number": 207, "user": {"login": "IssueAuthor"}, "title": "Oops", "body": "", "state": "closed", "labels": [{"name": "invalid"}]},
            ],
            recent_comments=[
                {"user": {"login": "cutelkb"}, "issue_url": "https://api.github.com/repos/x/y/issues/205", "body": "Triage bot reply"},
                {"user": {"login": "QuoteOnlyUser"}, "issue_url": "https://api.github.com/repos/x/y/issues/205", "body": "> copied text"},
                {"user": {"login": "ClaOnlyUser"}, "issue_url": "https://api.github.com/repos/x/y/issues/210", "body": "> sign\nI have read the CLA Document and I hereby sign the CLA"},
                # Comment on rejected issue #206 must NOT promote StubUser into participants.
                {"user": {"login": "StubUser"}, "issue_url": "https://api.github.com/repos/x/y/issues/206", "body": "bump"},
                # Comment on rejected PR #216 must NOT promote SpamPrUser.
                {"user": {"login": "SpamPrUser"}, "issue_url": "https://api.github.com/repos/x/y/issues/216", "body": "please merge"},
                {"user": {"login": "HelpfulCommenter"}, "issue_url": "https://api.github.com/repos/x/y/issues/220", "body": "Same here on macOS"},
            ],
            ignored_logins=mod.DEFAULT_IGNORED_LOGINS,
            renames={"oldname": ("OldName", "NewName"), "missing": ("Missing", "Target")},
            verified_logins={"Alice": "Alice", "Bob": "bob", "Charlie": "Charlie", "NewName": "NewName", "Dana": None},
        )

        self.assertTrue(plan.has_changes)
        self.assertEqual(plan.contributors, ["Alice", "bob", "HistContrib", "Charlie", "NewContrib"])
        self.assertEqual(
            plan.participants,
            ["NewName", "Dana", "IssueAuthor", "UnmergedPrUser", "HelpfulCommenter"],
        )
        self.assertEqual(plan.promoted_from_participants, ["Charlie"])
        self.assertEqual(plan.renamed_entries, [("participants", "OldName", "NewName")])
        self.assertEqual(plan.unmatched_renames, [("Missing", "Target")])
        self.assertEqual(plan.case_fixed_entries, [("contributors", "Bob", "bob")])
        self.assertEqual(plan.missing_existing, [("participants", "Dana")])
        # IssueAuthor had an invalid issue #207 AND a valid issue #205, so must not appear in skipped.
        skipped_logins = {login for login, _ in plan.skipped}
        self.assertEqual(skipped_logins, {"StubUser", "SpamPrUser", "QuoteOnlyUser", "ClaOnlyUser"})

        # Second run against the rendered result should produce zero changes.
        rendered = mod.render_github_ids(SAMPLE_DART, plan.contributors, plan.participants)
        c2, p2 = mod.parse_github_ids(rendered)
        plan2 = mod.build_update_plan(
            c2,
            p2,
            api_contributors=[
                {"login": "Alice", "contributions": 5},
                {"login": "HistContrib", "contributions": 1},
                {"login": "Charlie", "contributions": 2},
            ],
            recent_prs=[
                {"number": 200, "user": {"login": "Charlie"}, "merged_at": "2026-12-25T00:00:00Z", "state": "closed"},
                {"number": 210, "user": {"login": "NewContrib"}, "merged_at": "2026-12-26T00:00:00Z", "state": "closed"},
                {"number": 215, "user": {"login": "UnmergedPrUser"}, "merged_at": None, "state": "closed", "labels": []},
            ],
            recent_issues=[
                {"number": 201, "user": {"login": "NewName"}, "title": "Valid bug", "body": "Details", "state": "closed"},
                {"number": 205, "user": {"login": "IssueAuthor"}, "title": "Feature request", "body": "Please add X", "state": "open"},
            ],
            recent_comments=[
                {"user": {"login": "HelpfulCommenter"}, "issue_url": "https://api.github.com/repos/x/y/issues/220", "body": "Same here on macOS"},
            ],
            ignored_logins=mod.DEFAULT_IGNORED_LOGINS,
        )
        self.assertFalse(plan2.has_changes)

    def test_preexisting_duplicates_or_overlap_mark_has_changes(self) -> None:
        plan = mod.build_update_plan(
            ["Alice", "alice"],
            ["Alice", "Bob", "bob"],
            api_contributors=[],
            recent_prs=[],
            recent_issues=[],
            recent_comments=[],
            ignored_logins=mod.DEFAULT_IGNORED_LOGINS,
        )
        self.assertTrue(plan.has_changes)
        self.assertEqual(plan.contributors, ["Alice"])
        self.assertEqual(plan.participants, ["Bob"])
        self.assertEqual(len(plan.deduplicated_entries), 3)

    def test_renamed_old_login_from_api_is_not_readded(self) -> None:
        plan = mod.build_update_plan(
            ["OldContrib"],
            ["OldPart"],
            api_contributors=[
                {"login": "OldContrib", "contributions": 3},
            ],
            recent_prs=[
                {"number": 300, "user": {"login": "OldContrib"}, "merged_at": "2026-12-27T00:00:00Z", "state": "closed"},
            ],
            recent_issues=[
                {"number": 301, "user": {"login": "OldPart"}, "title": "Bug report", "body": "Details", "state": "open"},
            ],
            recent_comments=[
                {"user": {"login": "OldPart"}, "issue_url": "https://api.github.com/repos/x/y/issues/301", "body": "More info"},
            ],
            ignored_logins=mod.DEFAULT_IGNORED_LOGINS,
            renames={"oldcontrib": ("OldContrib", "NewContrib"), "oldpart": ("OldPart", "NewPart")},
        )
        self.assertEqual(plan.contributors, ["NewContrib"])
        self.assertEqual(plan.participants, ["NewPart"])
        self.assertEqual(plan.added_contributors, [])
        self.assertEqual(plan.added_participants, [])

    def test_fetch_missing_comment_parents_fetches_only_new_commenters(self) -> None:
        comments = [
            {"user": {"login": "ExistingUser"}, "issue_url": "https://api.github.com/repos/o/r/issues/10", "body": "edited"},
            {"user": {"login": "NewCommenter"}, "issue_url": "https://api.github.com/repos/o/r/issues/20", "body": "edited on old invalid issue"},
            {"user": {"login": "QuoteOnly"}, "issue_url": "https://api.github.com/repos/o/r/issues/30", "body": "> quote"},
            {"user": {"login": "AlreadyKnownThread"}, "issue_url": "https://api.github.com/repos/o/r/issues/40", "body": "hello"},
        ]
        with mock.patch.object(
            mod,
            "gh_api_json",
            return_value={"number": 20, "title": "Spam", "labels": [{"name": "invalid"}]},
        ) as mock_api:
            parents = mod.fetch_missing_comment_parents(
                "o/r",
                comments,
                known_numbers={40},
                known_logins={"existinguser"},
                ignored_logins=mod.DEFAULT_IGNORED_LOGINS,
            )
        mock_api.assert_called_once_with("repos/o/r/issues/20")
        self.assertEqual(len(parents), 1)
        self.assertEqual(parents[0]["number"], 20)

    def test_verify_existing_logins_batching_and_error_handling(self) -> None:
        # 1. Partial NOT_FOUND succeeds across batches.
        responses = [
            subprocess.CompletedProcess(
                args=[],
                returncode=1,
                stdout=json.dumps({
                    "data": {"u0": {"login": "Alice"}, "u1": None},
                    "errors": [{"type": "NOT_FOUND", "path": ["u1"], "message": "Could not resolve"}],
                }),
                stderr="",
            ),
            subprocess.CompletedProcess(
                args=[],
                returncode=0,
                stdout=json.dumps({"data": {"u0": {"login": "Bob"}}}),
                stderr="",
            ),
        ]
        with mock.patch.object(mod.subprocess, "run", side_effect=responses):
            res = mod.verify_existing_logins(["alice", "GhostUser", "Bob"], batch_size=2)
        self.assertEqual(res, {"alice": "Alice", "GhostUser": None, "Bob": "Bob"})

        # 2. RATE_LIMITED with partial data must raise rather than mark None.
        rate_limited = subprocess.CompletedProcess(
            args=[],
            returncode=1,
            stdout=json.dumps({
                "data": {"u0": None},
                "errors": [{"type": "RATE_LIMITED", "message": "API rate limit exceeded"}],
            }),
            stderr="",
        )
        with mock.patch.object(mod.subprocess, "run", return_value=rate_limited):
            with self.assertRaises(RuntimeError):
                mod.verify_existing_logins(["Alice"])

        # 3. Non-JSON output raises RuntimeError with stderr context.
        bad_json = subprocess.CompletedProcess(
            args=[],
            returncode=1,
            stdout="<html>502 Bad Gateway</html>",
            stderr="upstream 502",
        )
        with mock.patch.object(mod.subprocess, "run", return_value=bad_json):
            with self.assertRaises(RuntimeError) as ctx:
                mod.verify_existing_logins(["Alice"])
        self.assertIn("upstream 502", str(ctx.exception))

    def test_fetch_pagination_and_cutoffs(self) -> None:
        # fetch_recent_prs paginates and stops once updated_at < since_iso.
        page1 = [{"number": i, "updated_at": "2026-12-20T00:00:00Z"} for i in range(100)]
        page2 = [
            {"number": 100, "updated_at": "2026-12-15T00:00:00Z"},
            {"number": 101, "updated_at": "2026-12-01T00:00:00Z"},
        ]
        with mock.patch.object(mod, "gh_api_json", side_effect=[page1, page2]) as mock_api:
            prs = mod.fetch_recent_prs("o/r", "2026-12-10T00:00:00Z")
        self.assertEqual(len(prs), 101)
        self.assertEqual(mock_api.call_count, 2)

        # fetch_recent_issues filters PRs but checks raw batch length for pagination.
        issue_page1 = [{"number": i, "pull_request": {}} for i in range(99)] + [{"number": 99}]
        issue_page2 = [{"number": 100}]
        with mock.patch.object(mod, "gh_api_json", side_effect=[issue_page1, issue_page2]):
            issues = mod.fetch_recent_issues("o/r", "2026-12-10T00:00:00Z")
        self.assertEqual([i["number"] for i in issues], [99, 100])

        # Empty 204 response returns empty list; non-list raises.
        with mock.patch.object(mod, "gh_api_json", return_value=None):
            self.assertEqual(mod.fetch_all_contributors("o/r"), [])
        with mock.patch.object(mod, "gh_api_json", return_value={"message": "Not Found"}):
            with self.assertRaises(RuntimeError):
                mod.fetch_all_contributors("o/r")

    def test_detect_since_iso_and_cli_flags(self) -> None:
        with mock.patch.object(mod, "_run", return_value="2026-12-18T11:48:49Z\n"):
            since = mod.detect_since_iso(mod.DEFAULT_FILE)
        self.assertEqual(since, "2026-12-11T11:48:49Z")

        # External file outside repo falls back without running git.
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "github_id.dart"
            target.write_text(SAMPLE_DART, encoding="utf-8", newline="\n")

            with (
                mock.patch.object(mod, "fetch_all_contributors", return_value=[]),
                mock.patch.object(mod, "fetch_recent_prs", return_value=[]),
                mock.patch.object(
                    mod,
                    "fetch_recent_issues",
                    return_value=[
                        {"number": 500, "user": {"login": "NewUser"}, "title": "Bug", "body": "Steps", "state": "open"},
                        {"number": 501, "user": {"login": "SkipMe"}, "title": "Bug", "body": "Steps", "state": "open"},
                    ],
                ),
                mock.patch.object(mod, "fetch_recent_comments", return_value=[]),
            ):
                # --check exits 1 and does not modify file
                rc = mod.main(["--file", str(target), "--since", "2026-12-10", "--no-verify-existing", "--exclude", "SkipMe", "--check"])
                self.assertEqual(rc, 1)
                self.assertEqual(target.read_text(encoding="utf-8"), SAMPLE_DART)

                # --dry-run exits 0 and does not modify file
                rc = mod.main(["--file", str(target), "--since", "2026-12-10", "--no-verify-existing", "--exclude", "SkipMe", "--dry-run"])
                self.assertEqual(rc, 0)
                self.assertEqual(target.read_text(encoding="utf-8"), SAMPLE_DART)

                # Real run writes LF-only file with NewUser and without SkipMe
                rc = mod.main(["--file", str(target), "--since", "2026-12-10", "--no-verify-existing", "--exclude", "SkipMe"])
                self.assertEqual(rc, 0)
                raw_bytes = target.read_bytes()
                self.assertNotIn(b"\r\n", raw_bytes)
                text = raw_bytes.decode("utf-8")
                self.assertIn("'NewUser',", text)
                self.assertNotIn("'SkipMe',", text)

                # Subsequent --check exits 0
                rc = mod.main(["--file", str(target), "--since", "2026-12-10", "--no-verify-existing", "--exclude", "SkipMe", "--check"])
                self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
