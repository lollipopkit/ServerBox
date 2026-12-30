#!/usr/bin/env python3
"""Guardrails ensuring GitHub Actions never expose custom secrets (including 1Password) outside signing."""

from __future__ import annotations

import json
import os
import posixpath
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
GITHUB_DIR = REPO_ROOT / ".github"
SIGNING_SCRIPT = REPO_ROOT / "scripts" / "release" / "android-signing.sh"

# Only these exact (workflow_relpath, job_id) locations may bind a protected
# environment or install 1Password CLI.
ALLOWED_SECRET_ENVIRONMENTS: dict[tuple[str, str], str] = {
    (".github/workflows/build.yml", "signAndroid"): "release",
}

# Only these exact (workflow_relpath, job_id, step_name) locations may reference
# non-GITHUB_TOKEN secrets (strictly inside step `env:`), and only the listed
# uppercase secret names.
ALLOWED_CUSTOM_SECRETS: dict[tuple[str, str, str], frozenset[str]] = {
    (".github/workflows/build.yml", "signAndroid", "Sign"): frozenset({"OP_SERVICE_ACCOUNT_TOKEN"}),
}

# Only these third-party action prefixes may run inside a signing job VM.
ALLOWED_SIGNING_JOB_ACTIONS: tuple[str, ...] = (
    "actions/checkout@",
    "actions/download-artifact@",
    "actions/upload-artifact@",
    "1password/install-cli-action@",
)

# Only these exact sparse-checkout files may be fetched inside a signing job VM.
ALLOWED_SIGNING_SPARSE_PATHS: dict[tuple[str, str], frozenset[str]] = {
    (".github/workflows/build.yml", "signAndroid"): frozenset(
        {"/android/build-tools-version.txt", "/scripts/release/android-signing.sh"}
    ),
}

BUILT_IN_SECRETS = frozenset({"GITHUB_TOKEN"})

IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_-]*")
OP_CLI_VERSION_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?\Z")
OP_CLI_RE = re.compile(
    r"""(?:^|[\s;|&`(/'"\\])op(?:\.exe)?['"]?(?:\s+--?[A-Za-z0-9_-]+(?:=\S+|\s+\S+)?)*"""
    r"\s+(?:run|read|inject|signin|item|account|vault|document)\b",
    re.MULTILINE | re.IGNORECASE,
)
SIGNING_WRAPPER_INVOCATION_RE = re.compile(
    r"""^[ \t]*(?:[^#\n]*?[;&|][ \t]*)?(?:bash[ \t]+)?(?:(?:\./)?scripts/release/android-signing\.sh|['"](?:\./)?scripts/release/android-signing\.sh['"])[ \t]+\S+"""
)
BUILD_TOOL_RE = re.compile(
    r"""(?:^|[\s;|&`(/'"\\])(?:flutter|dart|gradle|gradlew|cargo|rustc|rustup|go|npm|npx|pnpm|bun|pip3?|make|cmake|ninja|xcodebuild|build-fdroid\.sh|plugin-dev\.py)(?:['"]|\b)""",
    re.MULTILINE,
)
SECRET_EXPORT_RE = re.compile(r"\bGITHUB_(?:ENV|OUTPUT|PATH|STATE)\b")
PINNED_ACTION_RE = re.compile(
    r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*@[0-9a-f]{40}\Z"
)


def _load_yaml(path: Path) -> Any:
    """Parse YAML via PyYAML, mikefarah yq v4, or Ruby stdlib YAML (macOS & Ubuntu runners)."""
    try:
        import yaml  # type: ignore

        return yaml.safe_load(path.read_text(encoding="utf-8"))
    except ModuleNotFoundError:
        pass

    yq_bin = shutil.which("yq")
    if yq_bin:
        ver = subprocess.run([yq_bin, "--version"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if ver.returncode == 0 and "mikefarah" in (ver.stdout + ver.stderr).lower():
            res = subprocess.run(
                [yq_bin, "-o=json", "eval", "explode(.)", str(path)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            if res.returncode != 0:
                raise RuntimeError(f"yq failed to parse {path}: {res.stderr}")
            return json.loads(res.stdout)

    ruby_bin = shutil.which("ruby")
    if ruby_bin:
        res = subprocess.run(
            [
                ruby_bin,
                "-rdate",
                "-rtime",
                "-ryaml",
                "-rjson",
                "-e",
                "puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), permitted_classes: [Date, Time], aliases: true))",
                str(path),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if res.returncode != 0:
            raise RuntimeError(f"ruby failed to parse {path}: {res.stderr}")
        return json.loads(res.stdout)

    raise RuntimeError("no YAML parser available (tried PyYAML, mikefarah yq, ruby)")


def _iter_strings(obj: Any) -> list[str]:
    out: list[str] = []
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, dict):
        for k, v in obj.items():
            out.extend(_iter_strings(k))
            out.extend(_iter_strings(v))
    elif isinstance(obj, list):
        for item in obj:
            out.extend(_iter_strings(item))
    return out


def _extract_expressions(text: str) -> list[str]:
    """Extract GitHub Actions `${{ ... }}` expressions without terminating inside single-quoted strings."""
    exprs: list[str] = []
    n = len(text)
    i = 0
    while i < n:
        start = text.find("${{", i)
        if start == -1:
            break
        j = start + 3
        in_quote = False
        while j < n:
            ch = text[j]
            if in_quote:
                if ch == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2
                        continue
                    in_quote = False
                j += 1
            else:
                if ch == "'":
                    in_quote = True
                    j += 1
                elif text.startswith("}}", j):
                    exprs.append(text[start + 3 : j])
                    i = j + 2
                    break
                else:
                    j += 1
        else:
            # Unterminated `${{`: still audit the trailing slice.
            exprs.append(text[start + 3 :])
            break
    return exprs


def _strip_single_quoted_literals(expr: str) -> str:
    """Replace GitHub Actions single-quoted string literals (`'...'`, `''` escape) with spaces."""
    out: list[str] = []
    n = len(expr)
    i = 0
    in_quote = False
    while i < n:
        ch = expr[i]
        if in_quote:
            if ch == "'":
                if i + 1 < n and expr[i + 1] == "'":
                    i += 2
                    continue
                in_quote = False
                out.append(" ")
            i += 1
        else:
            if ch == "'":
                in_quote = True
                out.append(" ")
                i += 1
            else:
                out.append(ch)
                i += 1
    return "".join(out)


def _check_secret_string(
    text: str,
    where: str,
    *,
    allowed: frozenset[str],
    is_expression: bool = False,
) -> list[str]:
    """Audit a string (or bare Actions `if:` expression) for root `secrets` context references."""
    violations: list[str] = []
    segments = [text] if is_expression else _extract_expressions(text)
    if not segments:
        return violations

    indexed_reported = False
    bulk_reported = False
    disallowed_seen: set[str] = set()

    for raw_expr in segments:
        expr = _strip_single_quoted_literals(raw_expr)
        n = len(expr)
        for match in IDENT_RE.finditer(expr):
            if match.group(0).lower() != "secrets":
                continue
            # Ignore property accesses like `inputs.secrets` or `inputs . secrets`.
            prev_i = match.start() - 1
            while prev_i >= 0 and expr[prev_i].isspace():
                prev_i -= 1
            if prev_i >= 0 and expr[prev_i] == ".":
                continue

            next_i = match.end()
            while next_i < n and expr[next_i].isspace():
                next_i += 1

            if next_i < n and expr[next_i] == "[":
                if not indexed_reported:
                    indexed_reported = True
                    violations.append(f"{where}: forbidden dynamic secrets[...] indexing")
                continue

            if next_i < n and expr[next_i] == ".":
                prop_i = next_i + 1
                while prop_i < n and expr[prop_i].isspace():
                    prop_i += 1
                prop_match = IDENT_RE.match(expr, prop_i)
                if prop_match:
                    name = prop_match.group(0)
                    upper = name.upper()
                    if upper not in BUILT_IN_SECRETS and upper not in allowed and upper not in disallowed_seen:
                        disallowed_seen.add(upper)
                        violations.append(f"{where}: disallowed secret reference secrets.{name}")
                    continue

            if not bulk_reported:
                bulk_reported = True
                violations.append(f"{where}: forbidden bare/bulk `secrets` context expression")

    return violations


def _check_obj_for_secrets(
    obj: Any,
    where: str,
    *,
    allowed: frozenset[str] = frozenset(),
    if_expression: bool = False,
) -> list[str]:
    violations: list[str] = []
    for s in _iter_strings(obj):
        violations.extend(_check_secret_string(s, where, allowed=allowed, is_expression=if_expression))
    return violations


def _check_uses_pin(uses: str, where: str, *, local_prefix: str) -> list[str]:
    if uses.startswith("./"):
        if "\\" in uses or ".." in Path(uses).parts:
            return [f"{where}: unsafe local uses path {uses!r}"]
        normalized = "./" + posixpath.normpath(uses)
        if not normalized.startswith(local_prefix):
            return [f"{where}: local uses {uses!r} must live under {local_prefix!r}"]
        return []
    if not PINNED_ACTION_RE.fullmatch(uses):
        return [f"{where}: unpinned action/workflow {uses!r}"]
    return []


def _invokes_signing_wrapper(run_cmd: str) -> bool:
    """Return True only when an executable (non-comment) shell command invokes android-signing.sh."""
    for raw_line in run_cmd.splitlines():
        stripped = raw_line.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        if SIGNING_WRAPPER_INVOCATION_RE.match(raw_line):
            return True
    return False


def _audit_workflow_doc(relpath: str, doc: dict[str, Any]) -> list[str]:
    """Return a list of policy violations for a single workflow or composite action document."""
    violations: list[str] = []
    is_action = relpath.startswith(".github/actions/")

    if is_action:
        violations.extend(_check_obj_for_secrets(doc, relpath))
        steps = (doc.get("runs") or {}).get("steps") or []
        for idx, step in enumerate(steps):
            if not isinstance(step, dict):
                continue
            where = f"{relpath} step[{idx}]"
            if isinstance(step.get("if"), str):
                violations.extend(_check_secret_string(step["if"], where, allowed=frozenset(), is_expression=True))
            uses = step.get("uses")
            if isinstance(uses, str):
                uses_lower = uses.lower()
                if uses_lower.startswith("1password/"):
                    violations.append(f"{where}: 1Password action forbidden in composite actions")
                violations.extend(_check_uses_pin(uses, where, local_prefix="./.github/actions/"))
            run_cmd = step.get("run")
            if isinstance(run_cmd, str) and OP_CLI_RE.search(run_cmd):
                violations.append(f"{where}: 1Password CLI forbidden in composite actions")
        return violations

    # Every top-level workflow field outside `jobs` must be free of custom secrets.
    top_fields = {k: v for k, v in doc.items() if k != "jobs"}
    violations.extend(_check_obj_for_secrets(top_fields, f"{relpath} (top-level)"))

    jobs = doc.get("jobs") or {}
    if not isinstance(jobs, dict):
        return violations

    allowed_step_hits: dict[tuple[str, str, str], int] = {}

    for job_id, job in jobs.items():
        if not isinstance(job, dict):
            continue
        job_key = (relpath, job_id)
        job_where = f"{relpath} job {job_id}"

        # Reusable workflow calls: pin external refs and forbid `secrets: inherit` or custom secret passthrough.
        job_uses = job.get("uses")
        if isinstance(job_uses, str):
            violations.extend(_check_uses_pin(job_uses, job_where, local_prefix="./.github/workflows/"))

        job_secrets = job.get("secrets")
        if job_secrets is not None:
            if not isinstance(job_secrets, dict):
                violations.append(f"{job_where}: forbidden non-map `secrets: {job_secrets!r}`")
            else:
                violations.extend(_check_obj_for_secrets(job_secrets, f"{job_where} (secrets)"))

        # Job-level fields (including `env` and `if`) must never carry custom secrets.
        non_step_fields = {k: v for k, v in job.items() if k != "steps"}
        violations.extend(_check_obj_for_secrets(non_step_fields, f"{job_where} (job-level)"))
        if isinstance(job.get("if"), str):
            violations.extend(_check_secret_string(job["if"], f"{job_where} (if)", allowed=frozenset(), is_expression=True))

        # Only allowlisted signing jobs may bind a protected environment, and they MUST bind it.
        env_decl = job.get("environment")
        env_name = env_decl.get("name") if isinstance(env_decl, dict) else env_decl
        expected_env = ALLOWED_SECRET_ENVIRONMENTS.get(job_key)
        is_signing_job = expected_env is not None

        if is_signing_job:
            if env_name != expected_env:
                violations.append(f"{job_where}: signing job must bind environment {expected_env!r}, got {env_decl!r}")
            if job.get("permissions") != {"contents": "read"}:
                violations.append(f"{job_where}: signing job must use permissions: {{contents: read}}")
            if job.get("if") != "needs.reproducibilityCheck.outputs.isRelease == 'true'":
                violations.append(f"{job_where}: signing job must be gated on isRelease == 'true'")
        elif env_decl is not None:
            violations.append(f"{job_where}: unexpected environment {env_decl!r}")

        steps = job.get("steps") or []
        for idx, step in enumerate(steps):
            if not isinstance(step, dict):
                continue
            step_name = str(step.get("name") or f"step[{idx}]")
            step_key = (relpath, job_id, step_name)
            step_where = f"{job_where} / {step_name}"
            allowed = ALLOWED_CUSTOM_SECRETS.get(step_key, frozenset())

            if allowed:
                allowed_step_hits[step_key] = allowed_step_hits.get(step_key, 0) + 1
                if allowed_step_hits[step_key] > 1:
                    violations.append(f"{step_where}: duplicate secret-bearing step name {step_name!r}")

            # Only step `env:` may receive allowlisted custom secrets; every other
            # field (`run`, `with`, `if`, `name`, ...) must never contain them.
            violations.extend(_check_obj_for_secrets(step.get("env"), f"{step_where} (env)", allowed=allowed))
            other_step_fields = {k: v for k, v in step.items() if k != "env"}
            violations.extend(_check_obj_for_secrets(other_step_fields, step_where))
            if isinstance(step.get("if"), str):
                violations.extend(_check_secret_string(step["if"], f"{step_where} (if)", allowed=frozenset(), is_expression=True))

            uses = step.get("uses")
            if isinstance(uses, str):
                uses_lower = uses.lower()
                if uses_lower.startswith("1password/load-secrets-action"):
                    violations.append(f"{step_where}: 1password/load-secrets-action exports secrets to GITHUB_ENV")
                elif uses_lower.startswith("1password/") and not is_signing_job:
                    violations.append(f"{step_where}: 1Password action outside signing job")
                violations.extend(_check_uses_pin(uses, step_where, local_prefix="./.github/actions/"))

                if is_signing_job:
                    if not any(uses_lower.startswith(prefix) for prefix in ALLOWED_SIGNING_JOB_ACTIONS):
                        violations.append(f"{step_where}: action {uses!r} is not allowlisted in signing job")
                    if uses_lower.startswith("1password/install-cli-action@"):
                        with_cfg = step.get("with") or {}
                        cli_version = with_cfg.get("version")
                        if not isinstance(cli_version, str) or not OP_CLI_VERSION_RE.fullmatch(cli_version.strip()):
                            violations.append(
                                f"{step_where}: 1password/install-cli-action must pin an exact release version, got {cli_version!r}"
                            )
                    if uses_lower.startswith("actions/checkout@"):
                        with_cfg = step.get("with") or {}
                        if with_cfg.get("persist-credentials") is not False:
                            violations.append(f"{step_where}: signing job checkout must set persist-credentials: false")
                        if with_cfg.get("sparse-checkout-cone-mode") is not False:
                            violations.append(f"{step_where}: signing job checkout must set sparse-checkout-cone-mode: false")
                        sparse = with_cfg.get("sparse-checkout")
                        sparse_lines = [line.strip() for line in str(sparse or "").splitlines() if line.strip()]
                        allowed_sparse = ALLOWED_SIGNING_SPARSE_PATHS.get(job_key, frozenset())
                        if not sparse_lines or not set(sparse_lines).issubset(allowed_sparse):
                            violations.append(
                                f"{step_where}: signing job checkout must only fetch allowlisted files {sorted(allowed_sparse)}"
                            )
                        if with_cfg.get("submodules") or with_cfg.get("lfs"):
                            violations.append(f"{step_where}: signing job checkout must not fetch submodules or LFS")

            run_cmd = step.get("run")
            if allowed:
                if uses is not None:
                    violations.append(f"{step_where}: secret-bearing step must not use `uses:` (must run signing wrapper)")
                if not isinstance(run_cmd, str) or not _invokes_signing_wrapper(run_cmd):
                    violations.append(f"{step_where}: secret-bearing step must invoke scripts/release/android-signing.sh")
                else:
                    if "verify" in run_cmd or "python3" in run_cmd:
                        violations.append(f"{step_where}: keep verification outside the secret-bearing step")
                    if SECRET_EXPORT_RE.search(run_cmd):
                        violations.append(f"{step_where}: secret-bearing step must not write to GITHUB_ENV/OUTPUT/PATH/STATE")

            if isinstance(run_cmd, str):
                if OP_CLI_RE.search(run_cmd) and not is_signing_job:
                    violations.append(f"{step_where}: 1Password CLI outside signing job")
                if is_signing_job and BUILD_TOOL_RE.search(run_cmd):
                    violations.append(f"{step_where}: build tool invocation forbidden in signing job")

    return violations


class WorkflowSecretsGuardTests(unittest.TestCase):
    def test_all_workflows_and_actions_isolate_secrets_to_signing_only(self) -> None:
        files = sorted(
            list((GITHUB_DIR / "workflows").glob("*.yml"))
            + list((GITHUB_DIR / "workflows").glob("*.yaml"))
            + list((GITHUB_DIR / "actions").rglob("*.yml"))
            + list((GITHUB_DIR / "actions").rglob("*.yaml"))
        )
        self.assertGreater(len(files), 0)

        all_violations: list[str] = []
        seen_signing_steps = 0
        for path in files:
            relpath = path.relative_to(REPO_ROOT).as_posix()
            doc = _load_yaml(path)
            self.assertIsInstance(doc, dict, relpath)
            all_violations.extend(_audit_workflow_doc(relpath, doc))

            if relpath == ".github/workflows/build.yml":
                sign_job = (doc.get("jobs") or {}).get("signAndroid") or {}
                for step in sign_job.get("steps") or []:
                    if isinstance(step, dict) and step.get("name") == "Sign":
                        seen_signing_steps += 1

        self.assertEqual(seen_signing_steps, 1, "expected exactly one build.yml signAndroid / Sign step")
        self.assertEqual(all_violations, [], "\n".join(all_violations))

    def test_android_signing_wrapper_strips_op_tokens_before_exec(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            fake_op_py = fake_bin / "op_impl.py"
            fake_op_py.write_text(
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "if args and args[0] == 'read':\n"
                "    out_idx = args.index('--out-file') + 1\n"
                "    with open(args[out_idx], 'wb') as f:\n"
                "        f.write(b'dummy-keystore')\n"
                "    sys.exit(0)\n"
                "if args and args[0] == 'run':\n"
                "    sep = args.index('--')\n"
                "    cmd = args[sep + 1:]\n"
                "    os.execvp(cmd[0], cmd)\n"
                "sys.exit(2)\n",
                encoding="utf-8",
            )
            fake_op = fake_bin / "op"
            fake_op.write_text(
                f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(str(fake_op_py))} \"$@\"\n",
                encoding="utf-8",
            )
            fake_op.chmod(0o755)

            base_env = {
                k: v
                for k, v in os.environ.items()
                if not k.startswith("OP_SESSION_")
                and k not in ("ORG_GRADLE_PROJECT_allowDebugReleaseSigning", "ORG_GRADLE_PROJECT_allowUnsignedRelease")
            }
            base_env["PATH"] = f"{fake_bin}{os.pathsep}{base_env.get('PATH', '')}"
            base_env["OP_SERVICE_ACCOUNT_TOKEN"] = "dummy-service-account-token"
            base_env["OP_SESSION_my"] = "dummy-session-token"

            probe = (
                "import json, os, sys; "
                "ks = os.environ.get('SBX_KEYSTORE', ''); "
                "open(sys.argv[1], 'w').write(json.dumps({"
                "'keys': sorted(os.environ.keys()), "
                "'keystore': ks, "
                "'exists': os.path.isfile(ks), "
                "'dir_mode': (os.stat(os.path.dirname(ks)).st_mode & 0o777) if ks else 0"
                "})); "
                "sys.exit(int(sys.argv[2]))"
            )

            # 1. Success path: OP_* tokens are stripped and temp keystore dir is deleted on exit.
            ok_report = tmp_path / "ok.json"
            ok_res = subprocess.run(
                ["bash", str(SIGNING_SCRIPT), sys.executable, "-c", probe, str(ok_report), "0"],
                env=base_env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            self.assertEqual(ok_res.returncode, 0, ok_res.stderr)
            ok_data = json.loads(ok_report.read_text(encoding="utf-8"))
            self.assertNotIn("OP_SERVICE_ACCOUNT_TOKEN", ok_data["keys"])
            self.assertEqual([k for k in ok_data["keys"] if k.startswith("OP_SESSION_")], [])
            self.assertTrue(ok_data["exists"])
            self.assertEqual(ok_data["dir_mode"], stat.S_IRWXU)
            self.assertFalse(Path(ok_data["keystore"]).parent.exists())

            # 2. Failure path: temp keystore dir is still deleted when the signing command fails.
            fail_report = tmp_path / "fail.json"
            fail_res = subprocess.run(
                ["bash", str(SIGNING_SCRIPT), sys.executable, "-c", probe, str(fail_report), "7"],
                env=base_env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            self.assertEqual(fail_res.returncode, 7)
            fail_data = json.loads(fail_report.read_text(encoding="utf-8"))
            self.assertNotIn("OP_SERVICE_ACCOUNT_TOKEN", fail_data["keys"])
            self.assertEqual([k for k in fail_data["keys"] if k.startswith("OP_SESSION_")], [])
            self.assertTrue(fail_data["exists"])
            self.assertFalse(Path(fail_data["keystore"]).parent.exists())

    def test_guard_accepts_case_variants_of_permitted_secrets(self) -> None:
        ok_ci = {
            "jobs": {
                "release": {
                    "if": "github.ref_name == 'rotate-secrets' && inputs.secrets != ''",
                    "steps": [
                        {"uses": "./.github/actions/setup-flutter"},
                        {
                            "name": "Publish",
                            "if": "github.ref_name != 'fix/isolate-ci-signing-secrets'",
                            "env": {
                                "GH_TOKEN": "${{ secrets.github_token }}",
                                "INPUT_VAL": "${{ inputs.secrets }}",
                            },
                            "run": "echo \"${{ format('branch={0}', 'rotate-secrets') }}\"",
                        },
                    ],
                }
            }
        }
        self.assertEqual(_audit_workflow_doc(".github/workflows/ci.yml", ok_ci), [])

        for wrapper_cmd in (
            "scripts/release/android-signing.sh true",
            '"./scripts/release/android-signing.sh" true',
            "bash scripts/release/android-signing.sh true",
        ):
            ok_sign = {
                "jobs": {
                    "signAndroid": {
                        "if": "needs.reproducibilityCheck.outputs.isRelease == 'true'",
                        "environment": "release",
                        "permissions": {"contents": "read"},
                        "steps": [
                            {
                                "name": "Install 1Password CLI",
                                "uses": f"1password/install-cli-action@{'0' * 40}",
                                "with": {"version": "2.42.0"},
                            },
                            {
                                "name": "Sign",
                                "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.op_service_account_token }}"},
                                "run": wrapper_cmd,
                            },
                        ],
                    }
                }
            }
            with self.subTest(wrapper_cmd=wrapper_cmd):
                self.assertEqual(_audit_workflow_doc(".github/workflows/build.yml", ok_sign), [])

    def test_guard_rejects_leaks_bypasses_and_build_signing_mixing(self) -> None:
        sha = "0" * 40
        valid_sign_base = {
            "if": "needs.reproducibilityCheck.outputs.isRelease == 'true'",
            "environment": "release",
            "permissions": {"contents": "read"},
        }

        cases: list[tuple[str, str, dict[str, Any]]] = [
            # Secret in non-signing workflow (normal, lowercase, uppercase, indexed, bulk expressions).
            (
                "secret in ci",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"T": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"}, "run": "true"}]}}},
            ),
            (
                "lowercase disallowed secret",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"T": "${{ secrets.op_service_account_token }}"}, "run": "true"}]}}},
            ),
            (
                "uppercase context",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"T": "${{ SECRETS.FOO }}"}, "run": "true"}]}}},
            ),
            (
                "indexed uppercase secret",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"T": "${{ SECRETS['FOO'] }}"}, "run": "true"}]}}},
            ),
            (
                "parenthesized toJSON dump",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"run": "echo '${{ toJSON((secrets)) }}'"}]}}},
            ),
            (
                "format bulk secrets",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"run": "echo '${{ format(\"{0}\", secrets) }}'"}]}}},
            ),
            (
                "quoted braces before toJSON(secrets)",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"DUMP": "${{ '}}' && toJSON(secrets) }}"}, "run": "true"}]}}},
            ),
            (
                "escaped quote + braces before toJSON(secrets)",
                ".github/workflows/ci.yml",
                {"jobs": {"test": {"steps": [{"env": {"DUMP": "${{ '''}}' && toJSON(secrets) }}"}, "run": "true"}]}}},
            ),
            # Build job binding release environment; signing job dropping environment.
            (
                "build job with release env",
                ".github/workflows/build.yml",
                {"jobs": {"buildAndroid": {"environment": "release", "steps": [{"run": "true"}]}}},
            ),
            (
                "signing job missing release env",
                ".github/workflows/build.yml",
                {"jobs": {"signAndroid": {"if": valid_sign_base["if"], "permissions": {"contents": "read"}, "steps": []}}},
            ),
            # Job-level secret env on signing job.
            (
                "job-level secret env",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                            "steps": [{"name": "Sign", "run": "scripts/release/android-signing.sh true"}],
                        }
                    }
                },
            ),
            # Duplicate Sign step name.
            (
                "duplicate Sign step",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "scripts/release/android-signing.sh true",
                                },
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "scripts/release/android-signing.sh true",
                                },
                            ],
                        }
                    }
                },
            ),
            # Secret interpolated directly into run: instead of env:.
            (
                "secret in run",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "run": "OP_SERVICE_ACCOUNT_TOKEN=${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }} scripts/release/android-signing.sh true",
                                }
                            ],
                        }
                    }
                },
            ),
            # Path-qualified build scripts and tools inside signing job.
            (
                "build-fdroid.sh path in signing job",
                ".github/workflows/build.yml",
                {"jobs": {"signAndroid": {**valid_sign_base, "steps": [{"run": "scripts/release/build-fdroid.sh arm64"}]}}},
            ),
            (
                "absolute cargo path in signing job",
                ".github/workflows/build.yml",
                {"jobs": {"signAndroid": {**valid_sign_base, "steps": [{"run": "/usr/bin/cargo build --release"}]}}},
            ),
            (
                "make release before signing wrapper in Sign step",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "make release\nscripts/release/android-signing.sh true",
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "cmake build before signing wrapper in Sign step",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "cmake --build build\nscripts/release/android-signing.sh true",
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "cache action inside signing job",
                ".github/workflows/build.yml",
                {"jobs": {"signAndroid": {**valid_sign_base, "steps": [{"uses": f"actions/cache/restore@{sha}"}]}}},
            ),
            # Case variants of forbidden 1Password & checkout actions.
            (
                "1Password mixed-case load-secrets-action",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [{"uses": f"1Password/load-secrets-action@{sha}"}],
                        }
                    }
                },
            ),
            (
                "ACTIONS/checkout without sparse-checkout",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [{"uses": f"ACTIONS/checkout@{sha}"}],
                        }
                    }
                },
            ),
            # Uppercase secrets: INHERIT, unpinned reusable workflow, out-of-tree local action, composite action op CLI.
            (
                "uppercase secrets inherit",
                ".github/workflows/ci.yml",
                {"jobs": {"call": {"uses": "./.github/workflows/x.yml", "secrets": "INHERIT"}}},
            ),
            (
                "unpinned reusable workflow",
                ".github/workflows/ci.yml",
                {"jobs": {"call": {"uses": "org/repo/.github/workflows/x.yml@main"}}},
            ),
            (
                "local action outside .github/actions",
                ".github/workflows/ci.yml",
                {"jobs": {"x": {"steps": [{"uses": "./scripts/evil-action"}]}}},
            ),
            (
                "local action escaping .github/actions via ..",
                ".github/workflows/ci.yml",
                {"jobs": {"x": {"steps": [{"uses": "./.github/actions/../../scripts/evil-action"}]}}},
            ),
            (
                "1password CLI moving latest version",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "uses": f"1password/install-cli-action@{sha}",
                                    "with": {"version": "latest"},
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "1password CLI expression version",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "uses": f"1password/install-cli-action@{sha}",
                                    "with": {"version": "${{ inputs.op_version }}"},
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "composite action calling op via full path",
                ".github/actions/setup-foo/action.yml",
                {"runs": {"steps": [{"run": "/usr/local/bin/op --format json read op://Dev/x/y"}]}},
            ),
            (
                "composite action calling quoted op path",
                ".github/actions/setup-foo/action.yml",
                {"runs": {"steps": [{"run": '"/usr/local/bin/op" --format json read op://Dev/x/y'}]}},
            ),
            (
                "workflow calling Windows op.exe",
                ".github/workflows/ci.yml",
                {"jobs": {"win": {"steps": [{"run": "op.exe read op://vault/item/password"}]}}},
            ),
            (
                "composite action calling uppercase Windows OP.EXE",
                ".github/actions/setup-foo/action.yml",
                {"runs": {"steps": [{"run": r'"C:\Program Files\1Password CLI\OP.EXE" --format json read op://Dev/x/y'}]}},
            ),
            (
                "Sign step only mentioning wrapper in a comment",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "# scripts/release/android-signing.sh\ntrue",
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "Sign step only echoing wrapper path",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": "echo scripts/release/android-signing.sh true",
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "Sign step persisting token to GITHUB_ENV",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "name": "Sign",
                                    "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                                    "run": (
                                        'printf "OP_SERVICE_ACCOUNT_TOKEN=%s\\n" "$OP_SERVICE_ACCOUNT_TOKEN" >> "$GITHUB_ENV"\n'
                                        "scripts/release/android-signing.sh true"
                                    ),
                                }
                            ],
                        }
                    }
                },
            ),
            (
                "signing job directory-wide sparse-checkout",
                ".github/workflows/build.yml",
                {
                    "jobs": {
                        "signAndroid": {
                            **valid_sign_base,
                            "steps": [
                                {
                                    "uses": f"actions/checkout@{sha}",
                                    "with": {
                                        "persist-credentials": False,
                                        "sparse-checkout-cone-mode": False,
                                        "sparse-checkout": "/android/\n/scripts/\n",
                                    },
                                }
                            ],
                        }
                    }
                },
            ),
        ]

        for label, relpath, doc in cases:
            with self.subTest(case=label):
                self.assertTrue(_audit_workflow_doc(relpath, doc), f"expected violation for: {label}")

        # Two-document regression: passing OP_SERVICE_ACCOUNT_TOKEN via `with:` to a
        # local composite action in `Sign` step must be rejected even if the action itself
        # hides the build step behind inputs.
        bad_sign_action_step = {
            "jobs": {
                "signAndroid": {
                    **valid_sign_base,
                    "steps": [
                        {
                            "name": "Sign",
                            "uses": "./.github/actions/sign-and-build",
                            "with": {"token": "${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}"},
                        }
                    ],
                }
            }
        }
        bad_composite_action = {
            "runs": {
                "using": "composite",
                "steps": [
                    {
                        "shell": "bash",
                        "env": {"OP_SERVICE_ACCOUNT_TOKEN": "${{ inputs.token }}"},
                        "run": "cargo build --release",
                    }
                ],
            }
        }
        violations = _audit_workflow_doc(".github/workflows/build.yml", bad_sign_action_step) + _audit_workflow_doc(
            ".github/actions/sign-and-build/action.yml", bad_composite_action
        )
        self.assertTrue(violations, "expected Sign uses: passthrough to composite build action to be rejected")


if __name__ == "__main__":
    unittest.main()
