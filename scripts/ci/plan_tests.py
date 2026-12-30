#!/usr/bin/env python3
"""Which tests a pull request runs, and how the Dart ones are sharded.

    plan_tests.py dart  [--changed FILE] [--timings FILE]
    plan_tests.py rust  [--changed FILE]
    plan_tests.py timings [--base FILE] REPORT... > timings.json

`--changed` is the `changes` job's list for the job, already filtered, one
path per line (`gone:<path>` for one the pull request removes); without it, or
with `-`, everything runs, as on main.

A path decides what runs as follows, and one it cannot place runs everything:

- Dart: a test runs when its own import closure (the file and what it imports
  under `lib/` and `test/`) holds a changed Dart file, when a changed native
  crate or `crates/sbm_ffi/src/api/<mod>.rs` reaches a `lib/src/rust/api/*.dart`
  module it imports (excluding `frb_generated*.dart`), when `native/tailscale/`
  changed and it reaches Tailscale native bindings/engine through `test/`
  helpers, when the closure names a changed non-Dart path in a string literal
  (the fixtures, schemas and plists tests read), or when a test names a
  changed/deleted `lib/*.dart` path literally (e.g. license/source checks).
  `crates/sbm_native/`
  is monitor-only and selects no Dart tests. Because
  `test/flutter_test_config.dart` initializes `RustLib` globally for every test
  file when `sbm_ffi` is built, `api/*.dart` reachability is not intersected
  with direct `RustLib.init` calls. `test/flutter_test_config.dart` itself
  imports the whole app and is not followed; a change to it or to what it
  imports runs everything. Compile errors are `flutter analyze`'s.
- Rust: the workspace package a path is in, whose path dependency it is in or
  whose sources name it, and every workspace package that depends on those.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# Seconds `flutter test` spends compiling one file before running it: its
# compiler is a queue, so this is paid once per file whatever the file holds.
COMPILE_SECONDS = 1.5
# Estimated work per shard; a shard costs ~3 minutes of setup before it runs.
SHARD_SECONDS = 240
MAX_SHARDS = 6

TEST_CONFIG = "test/flutter_test_config.dart"
# Architectural guardrail tests scan `lib/` as a whole rather than importing
# every feature file, so any `lib/*.dart` change must run them.
ARCH_GUARD_PREFIX = "test/unit/arch/"
DART_ALL = re.compile(
    r"^(\.github/|pubspec\.(yaml|lock)$|analysis_options\.yaml$|l10n\.yaml$|build\.yaml$|scripts/ci/)"
)
NATIVE = re.compile(r"^(crates/|third_party/|native/tailscale/|hook/|Cargo\.(toml|lock)$)")
TAILSCALE_NATIVE = re.compile(r"TailscaleNativeBindings|NativeTailscaleEngine")
TAILSCALE_NATIVE_FILES = frozenset({
    "lib/core/tailscale/bindings.dart",
    "lib/core/tailscale/engine.dart",
})
FRB_GENERATED = "lib/src/rust/frb_generated"
API_DART_PREFIX = "lib/src/rust/api/"
MOD_PREFIX_RE = re.compile(r"\b(?:super|crate::api)::")
SUBMODULE = re.compile(r"^packages/[^/]+")
# Tests read UI text from the localization, so new or reworded text breaks
# none of them, and a key removed or retyped fails `flutter analyze`: only a
# test that imports one locale itself, or reads the files, is asked.
L10N = re.compile(r"^lib/(l10n|generated/l10n)/")
RUST_ALL = re.compile(
    r"^(\.github/|Cargo\.(toml|lock)$|\.cargo/|\.config/|rust-toolchain(\.toml)?$|scripts/ci/)"
)
# Matched by the shared filter, read by no cargo build.
RUST_IGNORED = re.compile(r"^pubspec\.(yaml|lock)$")
# Standalone plugin crates: their own CI step builds and tests them; in the
# workspace only the tests reading the bundled `.fsba`/manifests see them.
PLUGIN_SOURCES = re.compile(r"^(plugins/|scripts/plugin-dev\.py$)")
PLUGIN_READERS = {"sbm_app_runtime", "server_box_monitor"}
PLUGIN_TEST_PATHS = (
    "test/unit/app/bundled_assets_test.dart",
    "test/unit/app/prune_android_dev_plugins_test.dart",
    "test/widget/plugin_ui_test.dart",
)
PLUGIN_TEST_PREFIX = "test/unit/plugin/"
# What has doctests: every library kind but the C ones.
DOC_KINDS = {"lib", "rlib", "dylib", "proc-macro"}

DIRECTIVE = re.compile(r"^\s*(?:import|export|part)\s+([^;]+);", re.M)
QUOTED = re.compile(r"""['"]([^'"]+\.dart)['"]""")


def git_files(*pathspecs: str) -> list[str]:
    out = subprocess.run(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "--", *pathspecs],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return sorted(f for f in set(out.split()) if (ROOT / f).is_file())


def changed_paths(changed: str | None) -> list[str] | None:
    """The changed paths, or None for everything. A path removed or renamed
    away is listed once more as `gone:`; only that entry is kept."""
    if not changed or changed == "-":
        return None
    lines = [l.strip() for l in Path(changed).read_text(encoding="utf-8").splitlines() if l.strip()]
    gone = {l.removeprefix("gone:") for l in lines if l.startswith("gone:")}
    return [l for l in lines if l.startswith("gone:") or l not in gone]


def names(text: str, path: str) -> bool:
    """Whether [text] names [path] or a directory of it in a literal (`'a/b`,
    `"../a/b/c"`); a top-level directory only as the whole literal (`'store'`),
    since `'lib/` or `'ios/` begins any number of unrelated ones. `'plugins'`
    is skipped because it collides with JSON keys and localization identifiers."""
    patterns = []
    if "/" in path:
        top = path.split("/", 1)[0]
        if top != "plugins":
            patterns.append(r"""['"]""" + re.escape(top) + r"""['"]""")
    while True:
        patterns.append(r"""['"/]""" + re.escape(path) + r"""['"/]""")
        if path.count("/") < 2:
            break
        path = path.rsplit("/", 1)[0]
    return any(re.search(p, text) for p in patterns)


def under(path: str, directory: str) -> bool:
    return path == directory or path.startswith(directory.rstrip("/") + "/")


# --- Dart -------------------------------------------------------------------


def dart_imports(path: str, text: str) -> set[str]:
    deps = set()
    base = Path(path).parent
    for directive in DIRECTIVE.findall(text):
        for target in QUOTED.findall(directive):
            if target.startswith("package:server_box/"):
                deps.add("lib/" + target.removeprefix("package:server_box/"))
            elif not target.startswith(("package:", "dart:")):
                deps.add(_normalize((base / target).as_posix()))
    return deps


def _normalize(path: str) -> str:
    parts: list[str] = []
    for p in path.split("/"):
        if p == "..":
            parts.pop()
        elif p not in ("", "."):
            parts.append(p)
    return "/".join(parts)


def dart_packages(directory: str) -> set[str]:
    """The packages the app takes by path from [directory] (a submodule):
    read from `pubspec.yaml`, so the planner needs no submodule checked out."""
    pubspec = (ROOT / "pubspec.yaml").read_text(encoding="utf-8")
    return {
        name for name, path in re.findall(r"^\s+([\w]+):\s*\n\s+path:\s*(\S+)", pubspec, re.M)
        if under(path, directory)
    }


def declared_assets() -> set[str]:
    """Asset paths declared under `flutter.assets` in `pubspec.yaml`."""
    pubspec = (ROOT / "pubspec.yaml").read_text(encoding="utf-8")
    in_flutter = False
    in_assets = False
    assets: set[str] = set()
    for raw in pubspec.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()
        if indent == 0:
            in_flutter = stripped == "flutter:"
            in_assets = False
            continue
        if not in_flutter:
            continue
        if indent == 2 and not stripped.startswith("- "):
            in_assets = stripped == "assets:"
            continue
        if in_assets and stripped.startswith("- "):
            item = stripped[2:].strip()
            if item.startswith("path:"):
                item = item.removeprefix("path:").strip()
            entry = item.strip("'\"")
            if entry:
                assets.add(entry.rstrip("/"))
    return assets


def is_declared_asset(path: str, asset_entries: set[str]) -> bool:
    return under(path, "assets") or any(under(path, entry) for entry in asset_entries)


def plan_dart(changed: str | None, timings_file: str | None) -> dict:
    tests = [
        t for t in git_files("test/*_test.dart")
        if not t.startswith("test/e2e/")
    ]
    selected, reason = select_dart(tests, changed_paths(changed))
    timings = {}
    if timings_file and Path(timings_file).exists():
        timings = json.loads(Path(timings_file).read_text(encoding="utf-8"))
    return {"reason": reason, "count": len(selected), "shards": shard(selected, timings)}


def _normalize_dep_dir(rel: str) -> str:
    """Collapses `third_party/<repo>/...` to `third_party/<repo>` so edits to
    any subcrate inside a vendored workspace map to the root dependency."""
    parts = rel.split("/")
    if len(parts) >= 2 and parts[0] == "third_party":
        return "/".join(parts[:2])
    return rel


def _iter_non_dev_deps(data: dict) -> list[tuple[str, str, dict]]:
    """Returns `(alias_name, real_pkg_name, spec)` for dependencies and
    build-dependencies (including target-specific tables), skipping dev-deps."""
    deps: list[tuple[str, str, dict]] = []
    tables: list[dict] = [data]
    targets = data.get("target")
    if isinstance(targets, dict):
        tables.extend(cfg for cfg in targets.values() if isinstance(cfg, dict))
    for container in tables:
        for section in ("dependencies", "build-dependencies"):
            table = container.get(section)
            if not isinstance(table, dict):
                continue
            for alias, spec in table.items():
                if isinstance(spec, dict):
                    real_pkg = spec.get("package", alias)
                    deps.append((alias, real_pkg, spec))
    return deps


def _extract_api_mod_refs(text: str) -> set[str]:
    """Extracts sibling module names referenced via `super::` or `crate::api::`,
    handling nested brace groups like `super::{a::{x, y} as z, b}`."""
    refs: set[str] = set()
    for match in MOD_PREFIX_RE.finditer(text):
        pos = match.end()
        if pos < len(text) and text[pos] == "{":
            depth = 0
            token_start: int | None = None
            ignore_until_sep = False
            i = pos
            while i < len(text):
                ch = text[i]
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    if token_start is not None and depth == 1:
                        _record_mod_token(text[token_start:i], refs)
                        token_start = None
                    depth -= 1
                    if depth == 0:
                        break
                    if depth == 1:
                        ignore_until_sep = True
                elif depth == 1:
                    if ch in (",", ";"):
                        if token_start is not None:
                            _record_mod_token(text[token_start:i], refs)
                            token_start = None
                        ignore_until_sep = False
                    elif not ch.isspace() and not ignore_until_sep and token_start is None:
                        token_start = i
                i += 1
        else:
            m = re.match(r"([A-Za-z_][A-Za-z0-9_]*)", text[pos:])
            if m and m.group(1) not in ("self", "super", "crate"):
                refs.add(m.group(1))
    return refs


def _record_mod_token(raw: str, out: set[str]) -> None:
    name = raw.strip().split("::", 1)[0].split(" as ", 1)[0].strip()
    if name and name not in ("self", "super", "crate", "*"):
        out.add(name)


def _load_native_api_map(sources: dict[str, str], root: Path | None = None) -> dict:
    """Derives crate -> `sbm_ffi` API Dart module reachability directly from
    `Cargo.toml`, `crates/*/Cargo.toml`, and `crates/sbm_ffi/src/api/*.rs`."""
    base = root if root is not None else ROOT
    dir_to_pkgs: dict[str, set[str]] = {}
    pkg_idents: dict[str, set[str]] = {}
    reverse_deps: dict[str, set[str]] = {}
    workspace_members: set[str] = set()
    workspace_deps: dict[str, dict] = {}

    root_manifest = base / "Cargo.toml"
    if root_manifest.is_file():
        ws = tomllib.loads(root_manifest.read_text(encoding="utf-8", errors="replace"))
        workspace = ws.get("workspace", {})
        for member in workspace.get("members", ()):
            workspace_members.add(_normalize(member))
        raw_ws_deps = workspace.get("dependencies", {})
        if isinstance(raw_ws_deps, dict):
            workspace_deps = {
                k: v for k, v in raw_ws_deps.items() if isinstance(v, dict)
            }

    for manifest_path in sorted((base / "crates").glob("*/Cargo.toml")):
        data = tomllib.loads(manifest_path.read_text(encoding="utf-8", errors="replace"))
        pkg_name = data.get("package", {}).get("name")
        if not pkg_name:
            continue
        pkg_dir = manifest_path.parent.relative_to(base).as_posix()
        dir_to_pkgs.setdefault(pkg_dir, set()).add(pkg_name)
        pkg_idents.setdefault(pkg_name, set()).add(pkg_name.replace("-", "_"))
        for alias, real_pkg, spec in _iter_non_dev_deps(data):
            dep_path = spec.get("path")
            dep_base = manifest_path.parent.relative_to(base)
            if not dep_path and spec.get("workspace"):
                ws_spec = workspace_deps.get(real_pkg) or workspace_deps.get(alias)
                if ws_spec:
                    dep_path = ws_spec.get("path")
                    real_pkg = ws_spec.get("package", real_pkg)
                    dep_base = Path(".")
            if not dep_path or real_pkg == pkg_name:
                continue
            dep_dir = _normalize_dep_dir(
                _normalize((dep_base / dep_path).as_posix())
            )
            dir_to_pkgs.setdefault(dep_dir, set()).add(real_pkg)
            idents = pkg_idents.setdefault(real_pkg, set())
            idents.add(real_pkg.replace("-", "_"))
            idents.add(alias.replace("-", "_"))
            reverse_deps.setdefault(real_pkg, set()).add(pkg_name)

    api_dir = base / "crates/sbm_ffi/src/api"
    api_text: dict[str, str] = {}
    if api_dir.is_dir():
        for rs in sorted(api_dir.glob("*.rs")):
            if rs.stem != "mod":
                api_text[rs.stem] = rs.read_text(encoding="utf-8", errors="replace")

    api_rev: dict[str, set[str]] = {}
    for stem, text in api_text.items():
        for ref in _extract_api_mod_refs(text):
            if ref in api_text and ref != stem:
                api_rev.setdefault(ref, set()).add(stem)

    def expand_stems(seeds: set[str]) -> set[str]:
        seen: set[str] = set()
        stack = list(seeds)
        while stack:
            cur = stack.pop()
            if cur in seen:
                continue
            seen.add(cur)
            stack.extend(api_rev.get(cur, ()))
        return seen

    crate_to_apis: dict[str, set[str]] = {}
    for dep_name, idents in pkg_idents.items():
        if dep_name == "sbm_ffi":
            continue
        pat = re.compile(r"\b(?:" + "|".join(re.escape(i) for i in sorted(idents)) + r")\b")
        matched = {stem for stem, text in api_text.items() if pat.search(text)}
        if matched:
            crate_to_apis[dep_name] = {
                f"{API_DART_PREFIX}{s}.dart"
                for s in expand_stems(matched)
                if f"{API_DART_PREFIX}{s}.dart" in sources
            }

    return {
        "dir_to_pkgs": dir_to_pkgs,
        "reverse_deps": reverse_deps,
        "workspace_members": workspace_members,
        "api_stems": set(api_text),
        "expand_stems": expand_stems,
        "crate_to_apis": crate_to_apis,
    }


def _reach(tests: list[str], graph: dict[str, set[str]], touched: set[str]) -> set[str]:
    if not touched:
        return set()
    selected: set[str] = set()
    for test in tests:
        seen, stack = set(), [test]
        while stack:
            f = stack.pop()
            if f in seen:
                continue
            seen.add(f)
            if f in touched:
                selected.add(test)
                break
            stack.extend(graph.get(f, ()))
    return selected


def _native_tests_for(
    path: str,
    tests: list[str],
    sources: dict[str, str],
    graph_no_gen: dict[str, set[str]],
    all_api_tests: set[str],
    ts_tests: set[str],
    native_map: dict,
) -> set[str]:
    if under(path, "native/tailscale"):
        return set(ts_tests)
    if path in ("Cargo.toml", "Cargo.lock") or under(path, "hook"):
        return set(all_api_tests) | set(ts_tests)
    if Path(path).parent.as_posix() == "crates/sbm_ffi/src/api" and path.endswith(".rs"):
        stem = Path(path).stem
        dart_path = f"{API_DART_PREFIX}{stem}.dart"
        if stem in native_map["api_stems"] and dart_path in sources:
            api_darts = {
                f"{API_DART_PREFIX}{s}.dart"
                for s in native_map["expand_stems"]({stem})
                if f"{API_DART_PREFIX}{s}.dart" in sources
            }
            return _reach(tests, graph_no_gen, api_darts)
        return set(all_api_tests)
    if under(path, "crates/sbm_ffi"):
        return set(all_api_tests)

    dir_to_pkgs: dict[str, set[str]] = native_map["dir_to_pkgs"]
    reverse_deps: dict[str, set[str]] = native_map["reverse_deps"]
    workspace_members: set[str] = native_map["workspace_members"]
    roots: set[str] = set()
    for pkg_dir, pkgs in dir_to_pkgs.items():
        if under(path, pkg_dir) or under(pkg_dir, path):
            roots |= pkgs
    if not roots:
        if (
            under(path, "crates")
            or under(path, "third_party")
            or any(under(path, m) or under(m, path) for m in workspace_members)
        ):
            return set(all_api_tests)
        return set()

    affected: set[str] = set()
    stack = list(roots)
    while stack:
        cur = stack.pop()
        if cur in affected:
            continue
        affected.add(cur)
        stack.extend(reverse_deps.get(cur, ()))
    if "sbm_ffi" not in affected:
        return set()

    api_darts: set[str] = set()
    crate_to_apis: dict[str, set[str]] = native_map["crate_to_apis"]
    for crate in affected:
        if crate == "sbm_ffi":
            continue
        api_darts |= crate_to_apis.get(crate, set())
    if not api_darts:
        return set(all_api_tests)
    return _reach(tests, graph_no_gen, api_darts)


def _tests_naming_exact_path(sources: dict[str, str], path: str) -> set[str]:
    """Files under `test/` (excluding `TEST_CONFIG`) that reference the exact
    changed [path] in a string literal, without matching bare top-level
    directory names."""
    path_pat = r"""['"/]""" + re.escape(path) + r"""['"/]"""
    return {
        f for f, text in sources.items()
        if f.startswith("test/") and f != TEST_CONFIG and re.search(path_pat, text)
    }


def select_dart(tests: list[str], changed: list[str] | None) -> tuple[list[str], str]:
    if changed is None:
        return tests, "not a pull request"
    sources = {f: (ROOT / f).read_text(encoding="utf-8", errors="replace") for f in git_files("lib/*.dart", "test/*.dart")}
    graph = {f: dart_imports(f, text) for f, text in sources.items()}
    graph_no_gen = {
        f: {d for d in deps if not d.startswith(FRB_GENERATED)}
        for f, deps in graph.items()
        if not f.startswith(FRB_GENERATED)
    }
    test_graph = {
        f: {d for d in deps if d.startswith("test/") and d != TEST_CONFIG}
        for f, deps in graph.items()
        if f.startswith("test/") and f != TEST_CONFIG
    }
    # What runs before every test file.
    everywhere = {TEST_CONFIG} | graph.get(TEST_CONFIG, set())
    for path in changed:
        if DART_ALL.search(path.removeprefix("gone:")) or path in everywhere:
            return tests, f"{path} changes every test"

    all_api_darts = {f for f in sources if f.startswith(API_DART_PREFIX)}
    frb_direct = {
        f for f, deps in graph.items()
        if f.startswith("test/") and f != TEST_CONFIG and (
            any(d.startswith(FRB_GENERATED) for d in deps)
            or "test/helpers/rust_lib_helper.dart" in deps
        )
    }
    all_api_tests: set[str] | None = None
    ts_direct = {
        f for f, text in sources.items()
        if f.startswith("test/") and f != TEST_CONFIG and (
            TAILSCALE_NATIVE.search(text)
            or bool(graph.get(f, set()) & TAILSCALE_NATIVE_FILES)
        )
    }
    ts_tests = _reach(tests, test_graph, ts_direct)
    native_map: dict | None = None
    asset_entries: set[str] | None = None
    direct_tests: set[str] = set()
    touched: set[str] = set()
    for path in changed:
        if path.startswith("gone:"):
            path = path.removeprefix("gone:")
            # Deleting a `lib/*.dart` file can still invalidate architectural
            # allowlists (staleness checks) or tests reading it by exact path.
            if path.startswith("lib/") and path.endswith(".dart"):
                touched |= {
                    t for t in tests if t.startswith(ARCH_GUARD_PREFIX)
                }
                touched |= _tests_naming_exact_path(sources, path)
            # Whatever imported a removed Dart file changed with it.
            if path.endswith(".dart") and not NATIVE.search(path):
                continue
        if L10N.search(path):
            touched |= {
                f for f, text in sources.items()
                if f.startswith("test/") and (path in graph[f] or names(text, path))
            }
        elif NATIVE.search(path):
            if native_map is None:
                native_map = _load_native_api_map(sources)
            if all_api_tests is None:
                all_api_tests = _reach(tests, graph_no_gen, all_api_darts) | _reach(
                    tests, test_graph, frb_direct
                )
            direct_tests |= _native_tests_for(
                path, tests, sources, graph_no_gen, all_api_tests, ts_tests, native_map
            )
            # Non-code files under native trees (e.g. shared golden fixtures)
            # may be read directly by Dart tests that do not import sbm_ffi.
            if not path.endswith((".rs", ".dart", ".go", ".c", ".h", ".toml", ".lock")):
                touched |= {
                    f for f, text in sources.items()
                    if f.startswith("test/") and names(text, path)
                }
            # Some unit tests import `hook/*.dart` directly without touching
            # `lib/src/rust/api/*` or Tailscale bindings.
            if under(path, "hook") and path.endswith(".dart"):
                touched.add(path)
        elif under(path, "scripts") and path.endswith(".dart"):
            # Dart scripts live outside `lib/` and `test/`, so they are absent
            # from `sources`, yet tests may either import them via relative path
            # (present in `graph`) or execute them by path.
            script_importers = _reach(tests, graph, {path})
            script_namers = _tests_naming_exact_path(sources, path)
            if not script_importers and not script_namers:
                return tests, f"nothing names {path}"
            direct_tests |= script_importers
            touched |= script_namers
        elif path.endswith(".dart"):
            if path not in sources:
                return tests, f"{path} not in tracked sources"
            touched.add(path)
            if path.startswith("lib/"):
                touched |= {
                    t for t in tests if t.startswith(ARCH_GUARD_PREFIX)
                }
                touched |= _tests_naming_exact_path(sources, path)
        elif PLUGIN_SOURCES.search(path):
            plugin_tests = {
                t for t in tests
                if t in PLUGIN_TEST_PATHS or t.startswith(PLUGIN_TEST_PREFIX)
            }
            if not plugin_tests:
                return tests, f"no plugin tests match {path}"
            direct_tests |= plugin_tests
        elif m := SUBMODULE.search(path):
            # A Dart package the app takes, a crate of the workspace, or
            # neither (the panel's `packages/webui`).
            if dart := dart_packages(m[0]):
                touched |= {f for f, text in sources.items() if re.search(
                    r"""['"]package:(""" + "|".join(map(re.escape, dart)) + r""")/""", text)}
            else:
                if native_map is None:
                    native_map = _load_native_api_map(sources)
                if all_api_tests is None:
                    all_api_tests = _reach(tests, graph_no_gen, all_api_darts) | _reach(
                        tests, test_graph, frb_direct
                    )
                direct_tests |= _native_tests_for(
                    path, tests, sources, graph_no_gen, all_api_tests, ts_tests, native_map
                )
        else:
            if asset_entries is None:
                asset_entries = declared_assets()
            is_asset = is_declared_asset(path, asset_entries)
            # The app's own code reads nothing of the repository but its
            # declared Flutter assets: `'monitor'` or `'linux'` in `lib/` is a
            # key or a platform, not a repo path.
            naming = {
                f for f, text in sources.items()
                if (f.startswith("test/") or is_asset) and names(text, path)
            }
            if not naming:
                return tests, f"nothing names {path}"
            if is_asset and "test/unit/app/bundled_assets_test.dart" in sources:
                naming.add("test/unit/app/bundled_assets_test.dart")
            touched |= naming

    selected = sorted(direct_tests | _reach(tests, graph, touched))
    return selected, f"{len(changed)} changed paths"


def shard(files: list[str], timings: dict[str, float]) -> list[dict]:
    """Longest first, each onto the lightest shard."""
    if not files:
        return []
    known = sorted(timings.values())
    default = known[len(known) // 2] if known else 1.0
    cost = {f: COMPILE_SECONDS + timings.get(f, default) for f in files}
    n = max(1, min(MAX_SHARDS, math.ceil(sum(cost.values()) / SHARD_SECONDS)))
    shards = [{"index": i, "files": [], "seconds": 0.0} for i in range(n)]
    for f in sorted(files, key=lambda f: (-cost[f], f)):
        s = min(shards, key=lambda s: (s["seconds"], s["index"]))
        s["files"].append(f)
        s["seconds"] += cost[f]
    for s in shards:
        s["files"] = " ".join(sorted(s["files"]))
        s["seconds"] = round(s["seconds"])
        s["name"] = f"{s['index'] + 1}/{n}"
    return shards


# --- Rust -------------------------------------------------------------------


def plan_rust(changed_file: str | None) -> dict:
    meta = json.loads(subprocess.run(
        ["cargo", "metadata", "--no-deps", "--format-version", "1"],
        cwd=ROOT, check=True, capture_output=True, text=True,
    ).stdout)
    root = Path(meta["workspace_root"])
    members = {}
    for p in meta["packages"]:
        if p["id"] not in meta["workspace_members"]:
            continue
        members[p["name"]] = {
            "dir": Path(p["manifest_path"]).parent.relative_to(root).as_posix(),
            "deps": {d["name"] for d in p["dependencies"]},
            "paths": [Path(d["path"]).relative_to(root).as_posix() for d in p["dependencies"] if d.get("path")],
            "doc": any(DOC_KINDS & set(t["kind"]) for t in p["targets"]),
        }
    everything = sorted(members)
    changed = changed_paths(changed_file)
    if changed is None:
        return rust_result("not a pull request", members, everything)

    manifest = (ROOT / "Cargo.toml").read_text(encoding="utf-8")
    sources: dict[str, str] | None = None
    hit: set[str] = set()
    for path in changed:
        path = path.removeprefix("gone:")
        if RUST_IGNORED.search(path):
            continue
        if RUST_ALL.search(path):
            return rust_result(f"{path} changes every package", members, everything)
        if PLUGIN_SOURCES.search(path):
            hit |= PLUGIN_READERS & members.keys()
            continue
        owners = {
            n for n, m in members.items()
            if under(path, m["dir"]) or under(m["dir"], path)
            or any(under(path, p) or under(p, path) for p in m["paths"])
        }
        if sources is None:
            sources = rust_sources(members)
        # A file read from outside its crate: fixtures, the app's clients.
        owners |= {n for n, text in sources.items() if names(text, path)}
        if owners:
            hit |= owners
        elif SUBMODULE.search(path) and SUBMODULE.search(path)[0] not in manifest:
            continue  # no member builds it: a Dart or npm package, fl_tty's own crate
        else:
            return rust_result(f"no package holds {path}", members, everything)

    # Every workspace package that depends on one hit, however indirectly.
    grew = True
    while grew:
        more = {n for n, m in members.items() if m["deps"] & hit} - hit
        hit |= more
        grew = bool(more)
    return rust_result(f"{len(changed)} changed paths", members, sorted(hit))


def rust_sources(members: dict) -> dict[str, str]:
    """Each member's Rust sources, as one text."""
    return {
        name: "\n".join(
            p.read_text(encoding="utf-8", errors="replace")
            for p in (ROOT / m["dir"]).rglob("*.rs") if "target" not in p.parts
        )
        for name, m in members.items()
    }


def rust_result(reason: str, members: dict, packages: list[str]) -> dict:
    """`doc`: whether any of them has doctests."""
    return {"reason": reason, "packages": packages, "doc": any(members[p]["doc"] for p in packages)}


# --- Timings ----------------------------------------------------------------


def merge_timings(reports: list[str], base: str | None) -> dict[str, float]:
    """Seconds each file ran for, after it was compiled and loaded, from
    `flutter test --file-reporter json:` reports, over [base]'s; only files
    that still exist are kept."""
    out: dict[str, float] = json.loads(Path(base).read_text(encoding="utf-8")) if base else {}
    for report in reports:
        suites, loaded, last, tests = {}, {}, {}, {}
        for line in Path(report).read_text(encoding="utf-8").splitlines():
            try:
                e = json.loads(line)
            except ValueError:
                continue
            kind = e.get("type")
            if kind == "suite":
                path = e["suite"]["path"]
                suites[e["suite"]["id"]] = path[path.index("/test/") + 1:] if path.startswith("/") else path
            elif kind == "testStart":
                t = e["test"]
                tests[t["id"]] = (t["suiteID"], t["name"].startswith("loading "))
            elif kind == "testDone" and e["testID"] in tests:
                suite, loading = tests[e["testID"]]
                if loading:
                    loaded[suite] = e["time"]
                else:
                    last[suite] = max(last.get(suite, 0), e["time"])
        for suite, path in suites.items():
            if suite in loaded:
                out[path] = round(max(0, last.get(suite, loaded[suite]) - loaded[suite]) / 1000, 2)
    exists = set(git_files("test/*_test.dart"))
    return dict(sorted((f, t) for f, t in out.items() if f in exists))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    dart = sub.add_parser("dart")
    dart.add_argument("--changed")
    dart.add_argument("--timings")
    sub.add_parser("rust").add_argument("--changed")
    timings = sub.add_parser("timings")
    timings.add_argument("--base")
    timings.add_argument("reports", nargs="+")
    args = parser.parse_args()
    if args.command == "dart":
        result = plan_dart(args.changed, args.timings)
    elif args.command == "rust":
        result = plan_rust(args.changed)
    else:
        result = merge_timings(args.reports, args.base)
    json.dump(result, sys.stdout, separators=(",", ":"))
    print()


if __name__ == "__main__":
    main()
