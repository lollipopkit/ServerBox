#!/usr/bin/env python3
"""Refresh GitHub contributors and participants in lib/data/res/github_id.dart.

Uses the authenticated `gh` CLI to collect:
  1. Repository contributors (/contributors) and authors of recently merged PRs.
  2. Authors and substantive commenters on recent issues and unmerged PRs.
  3. Optional existence / case checks for existing entries via GraphQL.

Noise is filtered automatically (bots, repo owner, triage accounts, CLA-only
comments, quote-only replies, empty/cross-post stub issues, spam/invalid
issues and PRs, and comments on rejected issues), and every skipped candidate
is reported so edge cases are easy to review. Existing order is preserved;
newly discovered IDs are appended in chronological (issue/PR number) order.

Usage:
  scripts/update-github-ids.py                          # update in place
  scripts/update-github-ids.py --dry-run                # preview only
  scripts/update-github-ids.py --since 2026-12-10       # override start date
  scripts/update-github-ids.py --rename SHPXd=shpxdev   # rename in place
  scripts/update-github-ids.py --exclude someuser       # skip specific login
  scripts/update-github-ids.py --no-verify-existing     # skip GraphQL check
  scripts/update-github-ids.py --check                  # exit 1 if updates exist
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Iterable

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_FILE = ROOT / "lib" / "data" / "res" / "github_id.dart"
DEFAULT_REPO = "lollipopkit/ServerBox"

# Accounts that are never listed in community acknowledgements.
DEFAULT_IGNORED_LOGINS = frozenset({
    "lollipopkit",
    "lpkt-bot",
    "cutelkb",
    "ghost",
})

# Buffer subtracted from the last commit touching github_id.dart so late
# updates/merges near the previous refresh boundary are never missed.
DEFAULT_LOOKBACK_DAYS = 7

NOISE_LABELS = frozenset({"spam", "invalid"})

# GitHub usernames: 1..39 chars, alphanumeric or single internal hyphens, no trailing newline.
VALID_GITHUB_LOGIN_RE = re.compile(r"\A[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}\Z")
VALID_REPO_RE = re.compile(r"\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")

SET_BLOCK_RE = re.compile(
    r"(?P<open>static\s+const\s+(?P<name>contributors|participants)\s*=\s*<GhId>\{)"
    r"(?P<body>[^}]*)"
    r"(?P<close>\};)",
    re.S,
)
STRING_LITERAL_RE = re.compile(r"'([^']+)'")

CLA_COMMENT_RE = re.compile(
    r"\A\s*i\s+have\s+read\s+the\s+cla\s+document\s+and\s+i\s+hereby\s+sign\s+the\s+cla[.!\s]*\Z",
    re.I,
)
ORIGINALLY_POSTED_RE = re.compile(
    r"\A_originally\s+posted\s+by\s+@\S+\s+in\s+https?://\S+_\s*\Z",
    re.I,
)
HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.S)


@dataclass
class CandidateReason:
    login: str
    number: int
    kind: str  # "contributor", "pr", "issue", "comment"
    summary: str


@dataclass
class UpdatePlan:
    contributors: list[str]
    participants: list[str]
    changed: bool = False
    added_contributors: list[tuple[str, str]] = field(default_factory=list)
    promoted_from_participants: list[str] = field(default_factory=list)
    added_participants: list[tuple[str, str]] = field(default_factory=list)
    renamed_entries: list[tuple[str, str, str]] = field(default_factory=list)  # (section, old, new)
    unmatched_renames: list[tuple[str, str]] = field(default_factory=list)  # (old, new)
    case_fixed_entries: list[tuple[str, str, str]] = field(default_factory=list)
    deduplicated_entries: list[tuple[str, str]] = field(default_factory=list)  # (section, login)
    skipped: list[tuple[str, str]] = field(default_factory=list)
    missing_existing: list[tuple[str, str]] = field(default_factory=list)  # (section, login)

    @property
    def has_changes(self) -> bool:
        return self.changed


def _strip_line_comments(body: str) -> str:
    return "\n".join(line.split("//", 1)[0] for line in body.splitlines())


def parse_github_ids(source: str) -> tuple[list[str], list[str]]:
    """Extract contributors and participants lists from github_id.dart."""
    found: dict[str, list[str]] = {}
    for match in SET_BLOCK_RE.finditer(source):
        name = match.group("name")
        found[name] = STRING_LITERAL_RE.findall(_strip_line_comments(match.group("body")))
    if "contributors" not in found or "participants" not in found:
        raise ValueError("Could not locate contributors and participants sets in source")
    return found["contributors"], found["participants"]


def render_github_ids(source: str, contributors: list[str], participants: list[str]) -> str:
    """Replace contributors and participants set bodies while preserving everything else."""
    validate_id_lists(contributors, participants)
    replacements = {
        "contributors": contributors,
        "participants": participants,
    }

    def _replace(match: re.Match[str]) -> str:
        name = match.group("name")
        ids = replacements[name]
        if not ids:
            return f"{match.group('open')}{match.group('close')}"
        lines = "".join(f"\n    '{login}'," for login in ids)
        return f"{match.group('open')}{lines}\n  {match.group('close')}"

    updated, count = SET_BLOCK_RE.subn(_replace, source)
    if count != 2:
        raise ValueError(f"Expected 2 sets to update, matched {count}")
    return updated


def validate_repo(repo: str) -> str:
    repo = repo.strip()
    if not VALID_REPO_RE.fullmatch(repo):
        raise ValueError(f"Invalid --repo value {repo!r}; expected OWNER/REPO")
    owner, name = repo.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise ValueError(f"Invalid --repo value {repo!r}; path traversal segments are not allowed")
    return repo


def validate_id_lists(contributors: Iterable[str], participants: Iterable[str]) -> None:
    """Ensure valid GitHub logins, no case-insensitive duplicates, and no overlap."""
    c_seen: dict[str, str] = {}
    for login in contributors:
        if not VALID_GITHUB_LOGIN_RE.fullmatch(login):
            raise ValueError(f"Invalid GitHub login in contributors: {login!r}")
        low = login.lower()
        if low in c_seen:
            raise ValueError(f"Duplicate contributor: {c_seen[low]!r} and {login!r}")
        c_seen[low] = login

    p_seen: dict[str, str] = {}
    for login in participants:
        if not VALID_GITHUB_LOGIN_RE.fullmatch(login):
            raise ValueError(f"Invalid GitHub login in participants: {login!r}")
        low = login.lower()
        if low in p_seen:
            raise ValueError(f"Duplicate participant: {p_seen[low]!r} and {login!r}")
        if low in c_seen:
            raise ValueError(f"Login appears in both contributors and participants: {login!r}")
        p_seen[low] = login


def is_ignored_user(user: dict | None, ignored_logins: frozenset[str]) -> bool:
    if not user:
        return True
    login = (user.get("login") or "").strip()
    if not login:
        return True
    if user.get("type") == "Bot" or login.endswith("[bot]"):
        return True
    if login.lower() in ignored_logins:
        return True
    return False


def strip_markdown_quotes(text: str) -> str:
    """Remove HTML comments and leading blockquote lines to inspect original text."""
    cleaned = HTML_COMMENT_RE.sub("", text or "")
    lines = [
        line.strip()
        for line in cleaned.splitlines()
        if not line.lstrip().startswith(">")
    ]
    return "\n".join(line for line in lines if line).strip()


def _noise_labels(item: dict) -> list[str]:
    labels = {(lbl.get("name") or "").lower() for lbl in item.get("labels") or []}
    return sorted(labels & NOISE_LABELS)


def is_substantive_issue(issue: dict) -> tuple[bool, str]:
    """Return (True, '') for valid issues, or (False, reason) for spam/empty stubs."""
    bad_labels = _noise_labels(issue)
    if bad_labels:
        return False, f"issue #{issue['number']} labeled {bad_labels}"

    title = (issue.get("title") or "").strip()
    body = strip_markdown_quotes(issue.get("body") or "")

    # Auto-created cross-post stubs with tiny/placeholder titles (e.g. "Te").
    if len(title) <= 3 and (not body or ORIGINALLY_POSTED_RE.fullmatch(body)):
        return False, f"issue #{issue['number']} looks empty/stub ({title!r})"
    if not title and not body:
        return False, f"issue #{issue['number']} is empty"
    return True, ""


def is_substantive_unmerged_pr(pr: dict) -> tuple[bool, str]:
    """Return (True, '') for valid unmerged PRs, or (False, reason) for spam/invalid PRs."""
    bad_labels = _noise_labels(pr)
    if bad_labels:
        return False, f"PR #{pr['number']} labeled {bad_labels}"
    return True, ""


def is_substantive_comment(body: str) -> tuple[bool, str]:
    """Return (True, '') for real comments, or (False, reason) for CLA/quote-only noise."""
    raw = (body or "").strip()
    if not raw:
        return False, "empty comment"
    unquoted = strip_markdown_quotes(raw)
    if not unquoted:
        return False, "quote-only comment"
    if CLA_COMMENT_RE.fullmatch(unquoted):
        return False, "CLA signature only"
    return True, ""


def _parse_rename_args(values: list[str]) -> dict[str, tuple[str, str]]:
    """Map old_lower -> (old_raw, new_raw)."""
    renames: dict[str, tuple[str, str]] = {}
    for item in values:
        if "=" not in item:
            raise ValueError(f"Invalid --rename value {item!r}; expected OLD=NEW")
        old, new = item.split("=", 1)
        old, new = old.strip(), new.strip()
        if not old or not new:
            raise ValueError(f"Invalid --rename value {item!r}; expected OLD=NEW")
        if not VALID_GITHUB_LOGIN_RE.fullmatch(new):
            raise ValueError(f"Invalid replacement GitHub login: {new!r}")
        renames[old.lower()] = (old, new)
    return renames


def build_update_plan(
    existing_contributors: list[str],
    existing_participants: list[str],
    *,
    api_contributors: list[dict],
    recent_prs: list[dict],
    recent_issues: list[dict],
    recent_comments: list[dict],
    ignored_logins: frozenset[str],
    renames: dict[str, str] | dict[str, tuple[str, str]] | None = None,
    verified_logins: dict[str, str | None] | None = None,
) -> UpdatePlan:
    """Pure planning logic: compute updated lists and human-readable diff details."""
    norm_renames: dict[str, tuple[str, str]] = {}
    for key, val in (renames or {}).items():
        if isinstance(val, tuple):
            norm_renames[key.lower()] = val
        else:
            norm_renames[key.lower()] = (key, val)

    contributors = list(existing_contributors)
    participants = list(existing_participants)
    plan = UpdatePlan(contributors=contributors, participants=participants)

    # 1. Apply explicit --rename OLD=NEW in place and remove any pre-existing duplicates.
    matched_renames: set[str] = set()

    def _apply_renames(items: list[str], section: str) -> list[str]:
        result: list[str] = []
        seen_local: set[str] = set()
        for login in items:
            key = login.lower()
            entry = norm_renames.get(key)
            if entry is not None:
                matched_renames.add(key)
                replacement = entry[1]
                if replacement != login:
                    plan.renamed_entries.append((section, login, replacement))
                target = replacement
            else:
                target = login
            low = target.lower()
            if low in seen_local:
                plan.deduplicated_entries.append((section, target))
                continue
            seen_local.add(low)
            result.append(target)
        return result

    contributors = _apply_renames(contributors, "contributors")
    participants = _apply_renames(participants, "participants")

    for key, (old_raw, new_raw) in norm_renames.items():
        if key not in matched_renames:
            plan.unmatched_renames.append((old_raw, new_raw))

    # 2. Apply GraphQL existence / case verification results on existing entries.
    if verified_logins is not None:
        for section, items in (("contributors", contributors), ("participants", participants)):
            for idx, login in enumerate(items):
                if login not in verified_logins:
                    continue
                canonical = verified_logins[login]
                if canonical is None:
                    plan.missing_existing.append((section, login))
                elif canonical != login:
                    items[idx] = canonical
                    plan.case_fixed_entries.append((section, login, canonical))

    # Drop any participant that already exists in contributors (pre-existing or via rename).
    c_lower = {x.lower() for x in contributors}
    deduped_participants: list[str] = []
    for login in participants:
        if login.lower() in c_lower:
            plan.deduplicated_entries.append(("participants", login))
            continue
        deduped_participants.append(login)
    participants = deduped_participants
    p_lower = {x.lower() for x in participants}

    def _resolve_login(login: str) -> str:
        entry = norm_renames.get(login.lower())
        return entry[1] if entry is not None else login

    # 3. Gather contributor candidates: /contributors API catches + recent merged PRs.
    merged_pr_earliest: dict[str, tuple[int, str, str]] = {}
    for pr in recent_prs:
        if not pr.get("merged_at"):
            continue
        user = pr.get("user")
        if is_ignored_user(user, ignored_logins):
            continue
        login = _resolve_login(user["login"])
        low = login.lower()
        num = int(pr["number"])
        if low not in merged_pr_earliest or num < merged_pr_earliest[low][0]:
            merged_pr_earliest[low] = (num, login, f"merged PR #{num}")

    api_contrib_new: list[tuple[str, str]] = []
    for user in api_contributors:
        if is_ignored_user(user, ignored_logins):
            continue
        login = _resolve_login(user["login"])
        low = login.lower()
        if low not in c_lower and low not in merged_pr_earliest:
            commits = user.get("contributions", 0)
            api_contrib_new.append((login, f"/contributors API ({commits} commits)"))

    new_contributors_ordered: list[tuple[str, str]] = list(api_contrib_new)
    for _, login, reason in sorted(merged_pr_earliest.values(), key=lambda x: x[0]):
        if login.lower() not in c_lower:
            new_contributors_ordered.append((login, reason))

    promoted_lower: set[str] = set()
    for login, reason in new_contributors_ordered:
        low = login.lower()
        if low in c_lower:
            continue
        contributors.append(login)
        c_lower.add(low)
        plan.added_contributors.append((login, reason))
        if low in p_lower:
            promoted_lower.add(low)
            plan.promoted_from_participants.append(login)

    if promoted_lower:
        participants = [x for x in participants if x.lower() not in promoted_lower]
        p_lower = {x.lower() for x in participants}

    # 4. Gather participant candidates from recent issues, unmerged PRs, and comments.
    participant_candidates: dict[str, CandidateReason] = {}
    skipped_reasons: dict[str, list[str]] = {}
    rejected_thread_numbers: set[int] = set()

    def _record_participant(login: str, number: int, kind: str, summary: str) -> None:
        low = login.lower()
        if low in c_lower or low in p_lower:
            return
        prev = participant_candidates.get(low)
        if prev is None or number < prev.number:
            participant_candidates[low] = CandidateReason(
                login=login,
                number=number,
                kind=kind,
                summary=summary,
            )

    for issue in recent_issues:
        if "pull_request" in issue:
            continue
        num = int(issue["number"])
        ok, reason = is_substantive_issue(issue)
        if not ok:
            rejected_thread_numbers.add(num)
        user = issue.get("user")
        if is_ignored_user(user, ignored_logins):
            continue
        login = _resolve_login(user["login"])
        if ok:
            state = issue.get("state_reason") or issue.get("state") or ""
            _record_participant(
                login,
                num,
                "issue",
                f"issue #{num} ({state})",
            )
        else:
            skipped_reasons.setdefault(login, []).append(reason)

    for pr in recent_prs:
        if pr.get("merged_at"):
            continue
        num = int(pr["number"])
        ok, reason = is_substantive_unmerged_pr(pr)
        if not ok:
            rejected_thread_numbers.add(num)
        user = pr.get("user")
        if is_ignored_user(user, ignored_logins):
            continue
        login = _resolve_login(user["login"])
        if ok:
            _record_participant(
                login,
                num,
                "pr",
                f"unmerged PR #{num} ({pr.get('state')})",
            )
        else:
            skipped_reasons.setdefault(login, []).append(reason)

    for comment in recent_comments:
        user = comment.get("user")
        if is_ignored_user(user, ignored_logins):
            continue
        login = _resolve_login(user["login"])
        low = login.lower()
        if low in c_lower or low in p_lower:
            continue
        issue_url = comment.get("issue_url") or ""
        try:
            num = int(issue_url.rsplit("/", 1)[-1])
        except ValueError:
            num = 0
        if num in rejected_thread_numbers:
            skipped_reasons.setdefault(login, []).append(f"#{num}: comment on rejected issue/PR")
            continue
        ok, reason = is_substantive_comment(comment.get("body") or "")
        if ok:
            _record_participant(login, num, "comment", f"comment on #{num}")
        else:
            skipped_reasons.setdefault(login, []).append(f"#{num}: {reason}")

    for cand in sorted(participant_candidates.values(), key=lambda x: (x.number, x.login.lower())):
        participants.append(cand.login)
        p_lower.add(cand.login.lower())
        plan.added_participants.append((cand.login, cand.summary))

    # Only report skipped accounts that did not qualify via another substantive activity.
    for login, reasons in sorted(skipped_reasons.items(), key=lambda kv: kv[0].lower()):
        low = login.lower()
        if low in c_lower or low in p_lower:
            continue
        plan.skipped.append((login, "; ".join(reasons)))

    plan.contributors = contributors
    plan.participants = participants
    plan.changed = (
        contributors != existing_contributors
        or participants != existing_participants
    )
    validate_id_lists(plan.contributors, plan.participants)
    return plan


# ---------------------------------------------------------------------------
# GitHub & git I/O helpers
# ---------------------------------------------------------------------------

def _run(cmd: list[str]) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8")
    if proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\n{proc.stderr.strip()}")
    return proc.stdout


def detect_since_iso(file_path: Path, lookback_days: int = DEFAULT_LOOKBACK_DAYS) -> str:
    """Return ISO-8601 UTC timestamp lookback_days before the last commit to file_path."""
    out = ""
    try:
        rel = file_path.resolve().relative_to(ROOT.resolve()).as_posix()
    except ValueError:
        rel = ""
    if rel:
        out = _run(["git", "-C", str(ROOT), "log", "-1", "--format=%cI", "--", rel]).strip()
    if not out:
        dt = datetime.now(timezone.utc) - timedelta(days=30)
    else:
        dt = datetime.fromisoformat(out.replace("Z", "+00:00")).astimezone(timezone.utc) - timedelta(
            days=lookback_days
        )
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_since_arg(raw: str) -> str:
    raw = raw.strip()
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw):
        dt = datetime.strptime(raw, "%Y-%m-%d").replace(tzinfo=timezone.utc)
        return dt.strftime("%Y-%m-%dT%H:%M:%SZ")
    dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    else:
        dt = dt.astimezone(timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def gh_api_json(endpoint: str) -> object:
    raw = _run(["gh", "api", endpoint]).strip()
    if not raw:
        return None
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"Invalid JSON from `gh api {endpoint}`: {exc}") from exc


def _expect_list(payload: object, endpoint: str) -> list[dict]:
    if payload is None:
        return []
    if not isinstance(payload, list):
        raise RuntimeError(f"Expected JSON list from `gh api {endpoint}`, got {type(payload).__name__}")
    return payload


def fetch_all_contributors(repo: str) -> list[dict]:
    items: list[dict] = []
    page = 1
    while True:
        endpoint = f"repos/{repo}/contributors?per_page=100&page={page}"
        batch = _expect_list(gh_api_json(endpoint), endpoint)
        if not batch:
            break
        items.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return items


def fetch_recent_prs(repo: str, since_iso: str) -> list[dict]:
    items: list[dict] = []
    page = 1
    while True:
        endpoint = f"repos/{repo}/pulls?state=all&sort=updated&direction=desc&per_page=100&page={page}"
        batch = _expect_list(gh_api_json(endpoint), endpoint)
        if not batch:
            break
        reached_cutoff = False
        for pr in batch:
            if (pr.get("updated_at") or "") < since_iso:
                reached_cutoff = True
                break
            items.append(pr)
        if reached_cutoff or len(batch) < 100:
            break
        page += 1
    return items


def fetch_recent_issues(repo: str, since_iso: str) -> list[dict]:
    items: list[dict] = []
    page = 1
    while True:
        endpoint = f"repos/{repo}/issues?state=all&since={since_iso}&per_page=100&page={page}"
        batch = _expect_list(gh_api_json(endpoint), endpoint)
        if not batch:
            break
        items.extend(i for i in batch if "pull_request" not in i)
        if len(batch) < 100:
            break
        page += 1
    return items


def fetch_recent_comments(repo: str, since_iso: str) -> list[dict]:
    items: list[dict] = []
    page = 1
    while True:
        endpoint = f"repos/{repo}/issues/comments?since={since_iso}&per_page=100&page={page}"
        batch = _expect_list(gh_api_json(endpoint), endpoint)
        if not batch:
            break
        items.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return items


def fetch_missing_comment_parents(
    repo: str,
    recent_comments: list[dict],
    known_numbers: set[int],
    known_logins: set[str],
    ignored_logins: frozenset[str],
) -> list[dict]:
    """Fetch parent issues/PRs for new commenters when a comment's thread fell outside the window."""
    needed: set[int] = set()
    for comment in recent_comments:
        user = comment.get("user")
        if is_ignored_user(user, ignored_logins):
            continue
        if user["login"].lower() in known_logins:
            continue
        ok, _ = is_substantive_comment(comment.get("body") or "")
        if not ok:
            continue
        issue_url = comment.get("issue_url") or ""
        try:
            num = int(issue_url.rsplit("/", 1)[-1])
        except ValueError:
            continue
        if num > 0 and num not in known_numbers:
            needed.add(num)

    parents: list[dict] = []
    for num in sorted(needed):
        payload = gh_api_json(f"repos/{repo}/issues/{num}")
        if isinstance(payload, dict):
            parents.append(payload)
    return parents


def verify_existing_logins(logins: list[str], batch_size: int = 60) -> dict[str, str | None]:
    """Batch-verify GitHub logins via GraphQL; maps login -> canonical login or None."""
    results: dict[str, str | None] = {}
    unique = list(dict.fromkeys(logins))
    for i in range(0, len(unique), batch_size):
        chunk = unique[i : i + batch_size]
        parts = [
            f"u{idx}: user(login: {json.dumps(login)}) {{ login }}"
            for idx, login in enumerate(chunk)
        ]
        query = "query { " + " ".join(parts) + " }"
        # GraphQL returns partial `data` with NOT_FOUND errors for renamed/deleted users;
        # treat any non-NOT_FOUND error (e.g. RATE_LIMITED, auth, 5xx) as fatal.
        proc = subprocess.run(
            ["gh", "api", "graphql", "-f", f"query={query}"],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        stdout = (proc.stdout or "").strip()
        if not stdout:
            raise RuntimeError(
                f"GraphQL verification failed (exit {proc.returncode}): {proc.stderr.strip()}"
            )
        try:
            payload = json.loads(stdout)
        except json.JSONDecodeError as exc:
            raise RuntimeError(
                f"Invalid JSON from GraphQL verification (exit {proc.returncode}): "
                f"{exc}; stderr: {proc.stderr.strip()}"
            ) from exc

        errors = payload.get("errors") or []
        fatal_errors = [
            err for err in errors if not isinstance(err, dict) or err.get("type") != "NOT_FOUND"
        ]
        if fatal_errors:
            raise RuntimeError(f"GraphQL verification returned errors: {fatal_errors}")

        data = payload.get("data")
        if not isinstance(data, dict):
            raise RuntimeError(
                f"GraphQL verification returned no data (exit {proc.returncode}): {proc.stderr.strip()}"
            )
        for idx, login in enumerate(chunk):
            key = f"u{idx}"
            if key not in data:
                raise RuntimeError(f"GraphQL verification omitted expected alias {key} for {login!r}")
            node = data[key]
            results[login] = node["login"] if isinstance(node, dict) and node.get("login") else None
    return results


def print_summary(plan: UpdatePlan, *, since_iso: str, dry_run: bool) -> None:
    print(f"Window since: {since_iso}")
    print(
        f"Totals: {len(plan.contributors)} contributors, "
        f"{len(plan.participants)} participants"
    )
    if plan.renamed_entries:
        print("\nRenamed:")
        for section, old, new in plan.renamed_entries:
            print(f"  [{section}] {old} -> {new}")
    if plan.unmatched_renames:
        print("\nWarning — --rename targets not found in existing lists:")
        for old, new in plan.unmatched_renames:
            print(f"  {old} -> {new}")
    if plan.case_fixed_entries:
        print("\nCase normalized:")
        for section, old, new in plan.case_fixed_entries:
            print(f"  [{section}] {old} -> {new}")
    if plan.deduplicated_entries:
        print("\nDeduplicated existing entries:")
        for section, login in plan.deduplicated_entries:
            print(f"  [{section}] {login}")
    if plan.promoted_from_participants:
        print("\nPromoted participants -> contributors:")
        for login in plan.promoted_from_participants:
            print(f"  {login}")
    if plan.added_contributors:
        print(f"\nAdded contributors ({len(plan.added_contributors)}):")
        for login, reason in plan.added_contributors:
            print(f"  + {login}  ({reason})")
    if plan.added_participants:
        print(f"\nAdded participants ({len(plan.added_participants)}):")
        for login, reason in plan.added_participants:
            print(f"  + {login}  ({reason})")
    if plan.skipped:
        print(f"\nSkipped candidates ({len(plan.skipped)} — review if any should be kept):")
        for login, reason in plan.skipped:
            print(f"  - {login}  ({reason})")
    if plan.missing_existing:
        print(
            f"\nExisting logins not found on GitHub ({len(plan.missing_existing)} — "
            "kept as-is; pass --rename OLD=NEW if renamed):"
        )
        by_section: dict[str, list[str]] = {}
        for section, login in plan.missing_existing:
            by_section.setdefault(section, []).append(login)
        for section, logins in by_section.items():
            print(f"  [{section}] {', '.join(logins)}")
    if not plan.has_changes:
        print("\nAlready up to date.")
    elif dry_run:
        print("\nDry run: no files modified.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Update GithubIds.contributors and GithubIds.participants from GitHub."
    )
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub repo (default: {DEFAULT_REPO})")
    parser.add_argument(
        "--file",
        type=Path,
        default=DEFAULT_FILE,
        help=f"Target Dart file (default: {DEFAULT_FILE.relative_to(ROOT)})",
    )
    parser.add_argument(
        "--since",
        help="ISO date/timestamp (e.g. 2026-12-10). Defaults to 7 days before last commit to github_id.dart.",
    )
    parser.add_argument(
        "--rename",
        action="append",
        default=[],
        metavar="OLD=NEW",
        help="Replace an existing login in place (repeatable).",
    )
    parser.add_argument(
        "--exclude",
        action="append",
        default=[],
        metavar="LOGIN",
        help="Exclude a login from being added (repeatable).",
    )
    parser.add_argument(
        "--no-verify-existing",
        action="store_true",
        help="Skip GraphQL existence/case check for existing logins.",
    )
    parser.add_argument("--dry-run", action="store_true", help="Print planned changes without writing.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Do not write; exit 1 if updates are available.",
    )
    args = parser.parse_args(argv)

    repo = validate_repo(args.repo)
    renames = _parse_rename_args(args.rename)
    owner = repo.split("/", 1)[0].lower()
    ignored = DEFAULT_IGNORED_LOGINS | {owner} | {x.strip().lower() for x in args.exclude if x.strip()}

    source = args.file.read_text(encoding="utf-8")
    existing_c, existing_p = parse_github_ids(source)

    since_iso = parse_since_arg(args.since) if args.since else detect_since_iso(args.file)

    api_contributors = fetch_all_contributors(repo)
    recent_prs = fetch_recent_prs(repo, since_iso)
    recent_issues = fetch_recent_issues(repo, since_iso)
    recent_comments = fetch_recent_comments(repo, since_iso)

    known_numbers = {int(i["number"]) for i in recent_issues} | {int(p["number"]) for p in recent_prs}
    known_logins = (
        {x.lower() for x in existing_c}
        | {x.lower() for x in existing_p}
        | set(renames.keys())
        | {new.lower() for _, new in renames.values()}
    )
    missing_parents = fetch_missing_comment_parents(
        repo, recent_comments, known_numbers, known_logins, ignored
    )
    for parent in missing_parents:
        if "pull_request" in parent:
            # Synthesize PR shape so spam/invalid label checks apply without adding old merged PRs.
            recent_prs.append({
                "number": parent["number"],
                "state": parent.get("state"),
                "merged_at": (parent.get("pull_request") or {}).get("merged_at"),
                "labels": parent.get("labels") or [],
                "user": None,
            })
        else:
            recent_issues.append({
                "number": parent["number"],
                "title": parent.get("title"),
                "body": parent.get("body"),
                "state": parent.get("state"),
                "state_reason": parent.get("state_reason"),
                "labels": parent.get("labels") or [],
                "user": None,
            })

    verified: dict[str, str | None] | None = None
    if not args.no_verify_existing:
        # Verify post-rename targets so explicit --rename doesn't warn on the old login.
        check_targets = [
            renames[x.lower()][1] if x.lower() in renames else x
            for x in (*existing_c, *existing_p)
        ]
        verified = verify_existing_logins(check_targets)

    plan = build_update_plan(
        existing_c,
        existing_p,
        api_contributors=api_contributors,
        recent_prs=recent_prs,
        recent_issues=recent_issues,
        recent_comments=recent_comments,
        ignored_logins=ignored,
        renames=renames,
        verified_logins=verified,
    )

    print_summary(plan, since_iso=since_iso, dry_run=args.dry_run or args.check)

    if args.check:
        return 1 if plan.has_changes else 0
    if args.dry_run or not plan.has_changes:
        return 0

    updated = render_github_ids(source, plan.contributors, plan.participants)
    args.file.write_text(updated, encoding="utf-8", newline="\n")
    print(f"\nUpdated {args.file}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
