#!/usr/bin/env python3
"""ServerBox plugin dev CLI: build, package (.fsba), hot-reload, and stream WS logs.

Uses Python 3 standard library only so plugin authors need zero pip packages.

Examples:
  # Package a plugin directory into a .fsba archive
  python3 scripts/plugin-dev.py pack ./monitor/examples/plugin-native-demo -o demo.fsba

  # Push a single hot reload to a running mobile/desktop ServerBox dev server
  python3 scripts/plugin-dev.py push --url http://192.168.1.10:54321 --token <hex> ./my-plugin

  # Watch source files, rebuild wasm32-wasip2 on change, push reload, and stream live logs
  python3 scripts/plugin-dev.py watch --url http://192.168.1.10:54321 --token <hex> --build ./my-plugin
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import datetime
import gzip
import hashlib
import http.client
import io
import json
import os
import re
import secrets
import shlex
import shutil
import socket
import ssl
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_HANDSHAKE_BYTES = 16 * 1024
MAX_WS_MESSAGE_BYTES = 1024 * 1024
MAX_STORE_PACKAGE_BYTES = 8 * 1024 * 1024
DEFAULT_SIGNING_KEY_ID = "serverbox-plugin-mldsa87-2026"
DEFAULT_PREBUILT_BASE_URL = "https://serverbox.lollipopkit.com/plugins/"
PREBUILT_USER_AGENT = "ServerBox-PluginDev/1.0"
MAX_TAR_MEMBERS = 512
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
# Pinned to the linux/amd64 manifest of Debian glibc `rust:1-slim` (rustc 1.100.1;
# multi-arch index digest: sha256:bdf548b9314415469f081d13981d641e7720fb716ca288af2006993cdf8fd819).
# Host rustc architecture and libc affect emitted `wasm32-wasip2` bytes (arm64 vs
# amd64 and Alpine/musl vs Debian glibc differ); pinning the amd64 glibc manifest
# guarantees byte-identical outputs across Apple Silicon, Ubuntu CI, and Debian
# F-Droid builders without colliding with a locally cached arm64 image under the
# index digest.
DEFAULT_BUILDER_PLATFORM = "linux/amd64"
DEFAULT_BUILDER_DIGEST = (
    "sha256:997d77b94b731f0a9fb2ece9f9f7619dd524f7239b141e6d5d6b39ef1b218a1b"
)
DEFAULT_BUILDER_IMAGE = f"rust@{DEFAULT_BUILDER_DIGEST}"
# Pinned to the linux/amd64 manifest of `node:24-alpine` (multi-arch index
# digest: sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f)
# so desk app UI bundles stay reproducible across architectures as dependencies evolve.
DEFAULT_UI_BUILDER_DIGEST = (
    "sha256:315dfd2667ee8871f17e3ff68ceb3712a85c42f50356853103d1d341e7b5fb70"
)
DEFAULT_UI_BUILDER_IMAGE = f"node@{DEFAULT_UI_BUILDER_DIGEST}"
# Cargo hashes absolute source paths (manifest & path deps) into crate metadata
# and symbol order, even with `--remap-path-prefix`. Staging reproducible builds
# under a fixed POSIX path keeps emitted `wasm32-wasip2` bytes identical across
# arbitrary checkout directories, CI runners, and F-Droid builders.
# How this script turns a package's sources into its bytes, as one of the inputs
# of `prebuilt.json`'s `inputsBlake3`. Raised by a change here that makes a
# package come out different (what is staged, the flags, what is packed and
# how); anything else in this file leaves the published packages usable.
# `test_plugin_dev.py` fails when the code that builds them changed.
BUILD_RECIPE = 1

REPRODUCIBLE_STAGE_ROOT = Path("/tmp/sbm-plugin-src")
REPRODUCIBLE_STAGE_LOCK = Path("/tmp/sbm-plugin-src.lock")
KNOWN_HOSTS = frozenset({"app", "monitor"})

_B3_MASK = 0xFFFFFFFF
_B3_CHUNK_LEN = 1024
_B3_BLOCK_LEN = 64
_B3_CHUNK_START = 1
_B3_CHUNK_END = 2
_B3_PARENT = 4
_B3_ROOT = 8
_B3_IV = (
    0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
    0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
)
_B3_PERM = (2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8)


def _b3_compress(
    cv: tuple[int, ...],
    block_words: list[int],
    counter: int,
    block_len: int,
    flags: int,
) -> list[int]:
    m = list(block_words)
    s0, s1, s2, s3, s4, s5, s6, s7 = cv
    s8, s9, s10, s11 = _B3_IV[0], _B3_IV[1], _B3_IV[2], _B3_IV[3]
    s12 = counter & _B3_MASK
    s13 = (counter >> 32) & _B3_MASK
    s14 = block_len
    s15 = flags
    mask = _B3_MASK
    for r in range(7):
        # Column step
        s0 = (s0 + s4 + m[0]) & mask; t = s12 ^ s0; s12 = ((t >> 16) | (t << 16)) & mask
        s8 = (s8 + s12) & mask; t = s4 ^ s8; s4 = ((t >> 12) | (t << 20)) & mask
        s0 = (s0 + s4 + m[1]) & mask; t = s12 ^ s0; s12 = ((t >> 8) | (t << 24)) & mask
        s8 = (s8 + s12) & mask; t = s4 ^ s8; s4 = ((t >> 7) | (t << 25)) & mask

        s1 = (s1 + s5 + m[2]) & mask; t = s13 ^ s1; s13 = ((t >> 16) | (t << 16)) & mask
        s9 = (s9 + s13) & mask; t = s5 ^ s9; s5 = ((t >> 12) | (t << 20)) & mask
        s1 = (s1 + s5 + m[3]) & mask; t = s13 ^ s1; s13 = ((t >> 8) | (t << 24)) & mask
        s9 = (s9 + s13) & mask; t = s5 ^ s9; s5 = ((t >> 7) | (t << 25)) & mask

        s2 = (s2 + s6 + m[4]) & mask; t = s14 ^ s2; s14 = ((t >> 16) | (t << 16)) & mask
        s10 = (s10 + s14) & mask; t = s6 ^ s10; s6 = ((t >> 12) | (t << 20)) & mask
        s2 = (s2 + s6 + m[5]) & mask; t = s14 ^ s2; s14 = ((t >> 8) | (t << 24)) & mask
        s10 = (s10 + s14) & mask; t = s6 ^ s10; s6 = ((t >> 7) | (t << 25)) & mask

        s3 = (s3 + s7 + m[6]) & mask; t = s15 ^ s3; s15 = ((t >> 16) | (t << 16)) & mask
        s11 = (s11 + s15) & mask; t = s7 ^ s11; s7 = ((t >> 12) | (t << 20)) & mask
        s3 = (s3 + s7 + m[7]) & mask; t = s15 ^ s3; s15 = ((t >> 8) | (t << 24)) & mask
        s11 = (s11 + s15) & mask; t = s7 ^ s11; s7 = ((t >> 7) | (t << 25)) & mask

        # Diagonal step
        s0 = (s0 + s5 + m[8]) & mask; t = s15 ^ s0; s15 = ((t >> 16) | (t << 16)) & mask
        s10 = (s10 + s15) & mask; t = s5 ^ s10; s5 = ((t >> 12) | (t << 20)) & mask
        s0 = (s0 + s5 + m[9]) & mask; t = s15 ^ s0; s15 = ((t >> 8) | (t << 24)) & mask
        s10 = (s10 + s15) & mask; t = s5 ^ s10; s5 = ((t >> 7) | (t << 25)) & mask

        s1 = (s1 + s6 + m[10]) & mask; t = s12 ^ s1; s12 = ((t >> 16) | (t << 16)) & mask
        s11 = (s11 + s12) & mask; t = s6 ^ s11; s6 = ((t >> 12) | (t << 20)) & mask
        s1 = (s1 + s6 + m[11]) & mask; t = s12 ^ s1; s12 = ((t >> 8) | (t << 24)) & mask
        s11 = (s11 + s12) & mask; t = s6 ^ s11; s6 = ((t >> 7) | (t << 25)) & mask

        s2 = (s2 + s7 + m[12]) & mask; t = s13 ^ s2; s13 = ((t >> 16) | (t << 16)) & mask
        s8 = (s8 + s13) & mask; t = s7 ^ s8; s7 = ((t >> 12) | (t << 20)) & mask
        s2 = (s2 + s7 + m[13]) & mask; t = s13 ^ s2; s13 = ((t >> 8) | (t << 24)) & mask
        s8 = (s8 + s13) & mask; t = s7 ^ s8; s7 = ((t >> 7) | (t << 25)) & mask

        s3 = (s3 + s4 + m[14]) & mask; t = s14 ^ s3; s14 = ((t >> 16) | (t << 16)) & mask
        s9 = (s9 + s14) & mask; t = s4 ^ s9; s4 = ((t >> 12) | (t << 20)) & mask
        s3 = (s3 + s4 + m[15]) & mask; t = s14 ^ s3; s14 = ((t >> 8) | (t << 24)) & mask
        s9 = (s9 + s14) & mask; t = s4 ^ s9; s4 = ((t >> 7) | (t << 25)) & mask

        if r < 6:
            m = [m[i] for i in _B3_PERM]
    return [
        s0 ^ s8, s1 ^ s9, s2 ^ s10, s3 ^ s11,
        s4 ^ s12, s5 ^ s13, s6 ^ s14, s7 ^ s15,
    ]


class _Blake3Hasher:
    """Stdlib-only BLAKE3 (standard 32-byte hash mode) matching the `blake3` crate."""

    def __init__(self) -> None:
        self._cv: tuple[int, ...] = _B3_IV
        self._chunk_counter = 0
        self._block = bytearray(_B3_BLOCK_LEN)
        self._block_len = 0
        self._blocks_compressed = 0
        self._cv_stack: list[tuple[int, ...]] = []

    def _chunk_len(self) -> int:
        return _B3_BLOCK_LEN * self._blocks_compressed + self._block_len

    def _start_flag(self) -> int:
        return _B3_CHUNK_START if self._blocks_compressed == 0 else 0

    def _chunk_output(self) -> tuple[tuple[int, ...], list[int], int, int, int]:
        if self._block_len < _B3_BLOCK_LEN:
            self._block[self._block_len:] = b"\x00" * (_B3_BLOCK_LEN - self._block_len)
        words = list(struct.unpack("<16I", self._block))
        return (
            self._cv,
            words,
            self._chunk_counter,
            self._block_len,
            self._start_flag() | _B3_CHUNK_END,
        )

    def _add_chunk_cv(self, new_cv: tuple[int, ...], total_chunks: int) -> None:
        while total_chunks & 1 == 0:
            left = self._cv_stack.pop()
            new_cv = tuple(_b3_compress(_B3_IV, list(left) + list(new_cv), 0, _B3_BLOCK_LEN, _B3_PARENT))
            total_chunks >>= 1
        self._cv_stack.append(new_cv)

    def update(self, data: bytes | bytearray | memoryview) -> None:
        mv = memoryview(data)
        pos = 0
        n = len(mv)
        while pos < n:
            if self._chunk_len() == _B3_CHUNK_LEN:
                cv, words, ctr, blen, flg = self._chunk_output()
                chunk_cv = tuple(_b3_compress(cv, words, ctr, blen, flg))
                total = self._chunk_counter + 1
                self._add_chunk_cv(chunk_cv, total)
                self._cv = _B3_IV
                self._chunk_counter = total
                self._block = bytearray(_B3_BLOCK_LEN)
                self._block_len = 0
                self._blocks_compressed = 0
            want = _B3_CHUNK_LEN - self._chunk_len()
            take = min(want, n - pos)
            end = pos + take
            while pos < end:
                if self._block_len == _B3_BLOCK_LEN:
                    words = list(struct.unpack("<16I", self._block))
                    self._cv = tuple(
                        _b3_compress(
                            self._cv,
                            words,
                            self._chunk_counter,
                            _B3_BLOCK_LEN,
                            self._start_flag(),
                        )
                    )
                    self._blocks_compressed += 1
                    self._block = bytearray(_B3_BLOCK_LEN)
                    self._block_len = 0
                btake = min(_B3_BLOCK_LEN - self._block_len, end - pos)
                self._block[self._block_len : self._block_len + btake] = mv[pos : pos + btake]
                self._block_len += btake
                pos += btake

    def digest(self) -> bytes:
        cv, words, ctr, blen, flg = self._chunk_output()
        for left in reversed(self._cv_stack):
            right = tuple(_b3_compress(cv, words, ctr, blen, flg))
            cv = _B3_IV
            words = list(left) + list(right)
            ctr = 0
            blen = _B3_BLOCK_LEN
            flg = _B3_PARENT
        out_words = _b3_compress(cv, words, ctr, blen, flg | _B3_ROOT)
        return struct.pack("<8I", *out_words)

    def hexdigest(self) -> str:
        return self.digest().hex()


def _blake3_hex(data: bytes | bytearray | memoryview) -> str:
    h = _Blake3Hasher()
    h.update(data)
    return h.hexdigest()


def _blake3_file_hex(path: Path) -> str:
    h = _Blake3Hasher()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def _verify_blake3sums_file(sums_path: Path) -> int:
    """Verifies a `BLAKE3SUMS` file (`<64-hex>  <relpath>`) relative to its directory."""
    resolved = sums_path.resolve()
    base_dir = resolved.parent
    checked = 0
    for lineno, raw_line in enumerate(resolved.read_text(encoding="utf-8").splitlines(), 1):
        line = raw_line.strip()
        if not line:
            continue
        if "  " not in line:
            raise RuntimeError(f"{sums_path}:{lineno}: malformed checksum line")
        expected, rel = line.split("  ", 1)
        expected = expected.strip().lower()
        if not HEX64_RE.fullmatch(expected):
            raise RuntimeError(f"{sums_path}:{lineno}: invalid BLAKE3 digest {expected!r}")
        if not rel or rel.startswith("/") or "\\" in rel or ".." in Path(rel).parts:
            raise RuntimeError(f"{sums_path}:{lineno}: unsafe relative path {rel!r}")
        _check_no_symlink_components(base_dir, Path(rel))
        target = base_dir / rel
        if not target.resolve().is_relative_to(base_dir) or not target.is_file():
            raise RuntimeError(f"{sums_path}:{lineno}: missing target file {rel!r}")
        actual = _blake3_file_hex(target)
        if actual != expected:
            raise RuntimeError(
                f"{sums_path}:{lineno}: BLAKE3 mismatch for {rel}: expected {expected}, got {actual}"
            )
        checked += 1
    if checked == 0:
        raise RuntimeError(f"{sums_path}: no checksum entries found")
    return checked


def _rustc_sysroot(toolchain: str | None, env: dict[str, str]) -> Path | None:
    cmd = (["rustup", "run", toolchain, "rustc"] if toolchain else ["rustc"]) + [
        "--print",
        "sysroot",
    ]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
    if res.returncode != 0:
        return None
    out = res.stdout.strip()
    return Path(out).resolve() if out else None


def _rustc_commit_hash(toolchain: str | None, env: dict[str, str]) -> str | None:
    cmd = (["rustup", "run", toolchain, "rustc"] if toolchain else ["rustc"]) + ["-Vv"]
    res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=env)
    if res.returncode != 0:
        return None
    m = re.search(r"^commit-hash:\s*(\S+)", res.stdout, re.M)
    return m.group(1) if m else None


def _inherited_encoded_rustflags(env: dict[str, str]) -> list[str]:
    encoded = env.get("CARGO_ENCODED_RUSTFLAGS", "")
    if encoded:
        return encoded.split("\x1f")
    for name in ("RUSTFLAGS", "CARGO_BUILD_RUSTFLAGS"):
        raw = env.get(name, "").strip()
        if raw:
            return raw.split()
    return []


def _check_no_symlink_components(base: Path, rel: Path) -> None:
    cur = base
    if cur.is_symlink():
        raise RuntimeError(f"refused symlink in reproducible build path: {cur}")
    for part in rel.parts:
        cur = cur / part
        if cur.is_symlink():
            raise RuntimeError(f"refused symlink in reproducible build path: {cur}")


def _copy_stage_tree(src: Path, dst: Path) -> None:
    dst.mkdir(parents=True, exist_ok=True)
    with os.scandir(src) as it:
        for entry in it:
            name = entry.name
            if name in ("target", "__pycache__", ".DS_Store") or name.startswith("._"):
                continue
            if name == "SIGNATURE" or name.endswith(".fsba"):
                continue
            if entry.is_symlink():
                raise RuntimeError(f"refused symlink inside reproducible build tree: {entry.path}")
            target = dst / name
            if entry.is_dir(follow_symlinks=False):
                _copy_stage_tree(Path(entry.path), target)
            elif entry.is_file(follow_symlinks=False):
                shutil.copy2(entry.path, target, follow_symlinks=False)
                # Ensure copied files remain writable so stage cleanup never fails.
                mode = os.lstat(target).st_mode
                if not (mode & stat.S_IWUSR):
                    os.chmod(target, stat.S_IMODE(mode) | stat.S_IWUSR)
            else:
                raise RuntimeError(f"refused special file inside reproducible build tree: {entry.path}")


def _rmtree_stage(path: Path) -> None:
    """Recursively remove a stage directory owned by the current user across Python 3.9+."""
    root_st = os.lstat(path)
    if not stat.S_ISDIR(root_st.st_mode):
        raise RuntimeError(f"expected directory at stage root: {path}")
    if stat.S_IMODE(root_st.st_mode) != 0o700:
        os.chmod(path, 0o700)
    with os.scandir(path) as it:
        entries = list(it)
    for entry in entries:
        ep = Path(entry.path)
        st = os.lstat(ep)
        if stat.S_ISDIR(st.st_mode):
            _rmtree_stage(ep)
        else:
            os.unlink(ep)
    os.rmdir(path)


@contextlib.contextmanager
def _reproducible_stage(repo_root: Path, plugin_dir: Path):
    import fcntl

    if plugin_dir.is_symlink():
        raise RuntimeError(f"refused symlinked plugin directory: {plugin_dir}")
    repo_resolved = repo_root.resolve()
    raw_plugin_abs = Path(os.path.abspath(str(plugin_dir)))
    plugin_resolved = plugin_dir.resolve()
    try:
        raw_rel = raw_plugin_abs.relative_to(repo_resolved)
    except ValueError:
        raw_rel = None
    if raw_rel is not None:
        _check_no_symlink_components(repo_resolved, raw_rel)
    try:
        rel_plugin = plugin_resolved.relative_to(repo_resolved)
    except ValueError:
        yield repo_resolved, plugin_resolved
        return

    parts = rel_plugin.parts
    if len(parts) == 2 and parts[0] == "plugins":
        # Bundled plugins share a single workspace at `plugins/Cargo.toml`, so Cargo
        # needs the workspace manifest, lockfile, and every member manifest staged.
        stage_rels = (
            Path("crates/sbm_plugin_sdk"),
            Path("crates/sbm_app_runtime/wit"),
            Path("crates/sbm_app_runtime/wit-monitor"),
            Path("plugins"),
        )
    elif len(parts) == 3 and parts[0] == "monitor" and parts[1] == "apps":
        # Desk apps share a single workspace at `monitor/apps/Cargo.toml`, so Cargo
        # needs the workspace manifest, lockfile, and every member manifest staged.
        stage_rels = (
            Path("crates/sbm_parser"),
            Path("crates/sbm_plugin_sdk"),
            Path("monitor/wit"),
            Path("monitor/wit-monitor"),
            Path("monitor/apps"),
        )
    else:
        yield repo_resolved, plugin_resolved
        return

    for rel in stage_rels:
        _check_no_symlink_components(repo_resolved, rel)
        if not (repo_resolved / rel).resolve().is_relative_to(repo_resolved):
            raise RuntimeError(f"reproducible build input escapes repo root: {rel}")

    uid = os.getuid()
    flags = (
        os.O_CREAT
        | os.O_RDWR
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    lock_fd = None
    for _ in range(3):
        fd = os.open(str(REPRODUCIBLE_STAGE_LOCK), flags, 0o600)
        try:
            lst = os.fstat(fd)
            if not stat.S_ISREG(lst.st_mode) or lst.st_uid != uid:
                raise RuntimeError(f"unsafe reproducible build lock file: {REPRODUCIBLE_STAGE_LOCK}")
            if stat.S_IMODE(lst.st_mode) & 0o077:
                os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            try:
                cur_st = os.lstat(REPRODUCIBLE_STAGE_LOCK)
            except FileNotFoundError:
                os.close(fd)
                continue
            if (cur_st.st_dev, cur_st.st_ino) != (lst.st_dev, lst.st_ino):
                os.close(fd)
                continue
            lock_fd = fd
            break
        except BaseException:
            os.close(fd)
            raise
    if lock_fd is None:
        raise RuntimeError(f"failed to acquire stable lock on {REPRODUCIBLE_STAGE_LOCK}")
    try:
        try:
            st = os.lstat(REPRODUCIBLE_STAGE_ROOT)
        except FileNotFoundError:
            st = None
        if st is not None:
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
                raise RuntimeError(
                    f"unsafe reproducible build stage directory: {REPRODUCIBLE_STAGE_ROOT}; "
                    "remove it or use --docker"
                )
            if stat.S_IMODE(st.st_mode) != 0o700:
                os.chmod(REPRODUCIBLE_STAGE_ROOT, 0o700)
            _rmtree_stage(REPRODUCIBLE_STAGE_ROOT)
        REPRODUCIBLE_STAGE_ROOT.mkdir(mode=0o700)
        created_st = os.lstat(REPRODUCIBLE_STAGE_ROOT)
        try:
            for rel in stage_rels:
                _copy_stage_tree(repo_resolved / rel, REPRODUCIBLE_STAGE_ROOT / rel)
            yield REPRODUCIBLE_STAGE_ROOT, REPRODUCIBLE_STAGE_ROOT / rel_plugin
        finally:
            try:
                end_st = os.lstat(REPRODUCIBLE_STAGE_ROOT)
            except FileNotFoundError:
                end_st = None
            if (
                end_st is not None
                and stat.S_ISDIR(end_st.st_mode)
                and end_st.st_uid == uid
                and (end_st.st_dev, end_st.st_ino) == (created_st.st_dev, created_st.st_ino)
            ):
                _rmtree_stage(REPRODUCIBLE_STAGE_ROOT)
    finally:
        os.close(lock_fd)


def build_wasm(
    plugin_dir: Path,
    *,
    locked: bool = False,
    offline: bool = False,
    toolchain: str | None = None,
    reproducible: bool = False,
) -> Path:
    raw_plugin_dir = plugin_dir
    plugin_dir = plugin_dir.resolve()
    cargo_toml = plugin_dir / "Cargo.toml"
    if not cargo_toml.is_file():
        raise RuntimeError(f"Cargo.toml not found in {plugin_dir}")
    repo_root = Path(__file__).resolve().parent.parent
    stage_cm = (
        _reproducible_stage(repo_root, raw_plugin_dir)
        if (reproducible and os.name == "posix")
        else contextlib.nullcontext((repo_root.resolve(), plugin_dir))
    )
    with stage_cm as (build_root, build_plugin_dir):
        build_manifest = build_plugin_dir / "Cargo.toml"
        cmd = (
            ["rustup", "run", toolchain, "cargo"] if toolchain else ["cargo"]
        ) + [
            "build",
            "--release",
            "--target",
            "wasm32-wasip2",
            "--manifest-path",
            str(build_manifest),
            "--message-format=json-render-diagnostics",
        ]
        if locked:
            cmd.append("--locked")
        if offline:
            cmd.append("--offline")
        env = _sanitized_build_env()
        if build_plugin_dir != plugin_dir and not env.get("CARGO_TARGET_DIR"):
            workspace_root = (
                plugin_dir.parent if (plugin_dir.parent / "Cargo.toml").is_file() else plugin_dir
            )
            env["CARGO_TARGET_DIR"] = str(workspace_root / "target")
        if reproducible:
            cargo_home = Path(env.get("CARGO_HOME", str(Path.home() / ".cargo"))).resolve()
            rustup_home = Path(env.get("RUSTUP_HOME", str(Path.home() / ".rustup"))).resolve()
            sysroot = _rustc_sysroot(toolchain, env)
            commit_hash = _rustc_commit_hash(toolchain, env)
            flags = _inherited_encoded_rustflags(env)
            # rustc --remap-path-prefix uses last-match-wins: sort prefixes by length
            # ascending so any containing path comes first and more specific nested
            # paths (e.g. an in-repo CARGO_HOME or rust-src) always override it last.
            home = Path.home().resolve()
            remap_pairs: list[tuple[Path, str]] = [
                (home, "/user"),
                (rustup_home, "/rustup"),
                (cargo_home, "/cargo"),
                (repo_root.resolve(), "/src"),
                (build_root, "/src"),
                (build_root.resolve(), "/src"),
            ]
            if sysroot is not None:
                remap_pairs.append((sysroot, "/rustc"))
                if commit_hash:
                    rust_src = sysroot / "lib" / "rustlib" / "src" / "rust"
                    remap_pairs.append((rust_src, f"/rustc/{commit_hash}"))
            remap_pairs.sort(key=lambda pair: len(str(pair[0]).rstrip("/\\")))
            seen: set[str] = set()
            for src, dst in remap_pairs:
                prefix = str(src).rstrip("/\\")
                if prefix and prefix not in seen:
                    seen.add(prefix)
                    flags.append(f"--remap-path-prefix={prefix}={dst}")
            env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(flags)
            env["CARGO_INCREMENTAL"] = "0"
        print(f"[build] {' '.join(cmd)}", flush=True)
        res = subprocess.run(cmd, stdout=subprocess.PIPE, text=True, env=env)
        if res.returncode != 0:
            raise RuntimeError(f"cargo build failed with exit code {res.returncode}")

        manifest_resolved = build_manifest.resolve()
        artifacts: list[Path] = []
        for line in res.stdout.splitlines():
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if msg.get("reason") != "compiler-artifact":
                continue
            msg_manifest = msg.get("manifest_path")
            if not msg_manifest or Path(msg_manifest).resolve() != manifest_resolved:
                continue
            for fname in msg.get("filenames", []):
                p = Path(fname)
                if p.suffix == ".wasm":
                    artifacts.append(p)

        unique = list(dict.fromkeys(p.resolve() for p in artifacts))
        if not unique:
            raise RuntimeError(f"no .wasm artifact reported by cargo for {build_manifest}")
        if len(unique) > 1:
            names = ", ".join(str(p) for p in unique)
            raise RuntimeError(f"ambiguous .wasm artifacts produced for {build_manifest}: {names}")
        dest = plugin_dir / "backend.wasm"
        dest.write_bytes(unique[0].read_bytes())
        return dest


def _safe_regular_file(path: Path, root: Path) -> None:
    if path.is_symlink():
        raise RuntimeError(f"refused symlink inside plugin package: {path}")
    resolved = path.resolve()
    if not resolved.is_relative_to(root):
        raise RuntimeError(f"file escapes plugin root: {path}")


def _normalize_tarinfo(ti: tarfile.TarInfo) -> tarfile.TarInfo:
    ti.mtime = 0
    ti.uid = 0
    ti.gid = 0
    ti.uname = ""
    ti.gname = ""
    ti.mode = 0o644
    ti.pax_headers = {}
    return ti


PLUGIN_ID_RE = re.compile(r"^[a-z][a-z0-9_]{1,23}\.[a-z][a-z0-9_]{0,23}$")
# As `sign.rs` writes one: what a package's `SIGNATURE` names, and its fingerprint.
PUBLISHER_KEY_PREFIX = "mldsa87:"
PUBLISHER_KEY_RE = re.compile(re.escape(PUBLISHER_KEY_PREFIX) + r"[0-9a-f]{64}")
MLDSA87_SPKI_PREFIX = bytes.fromhex(
    "30820a32300b060960864801650304031303820a2100"
)
MLDSA87_RAW_PUBKEY_LEN = 2592
MLDSA87_SIG_LEN = 4627
_OPENSSL_MLDSA87_RE = re.compile(r"(?:\bML-DSA-87\b|\bMLDSA87\b|2\.16\.840\.1\.101\.3\.4\.3\.19)")
_OPENSSL_MLDSA87_CACHE: bool | None = None
_RUST_VERIFIER_BIN_CACHE: dict[tuple[str | None, bool], str] = {}


def _openssl_supports_mldsa87() -> bool:
    global _OPENSSL_MLDSA87_CACHE
    if _OPENSSL_MLDSA87_CACHE is not None:
        return _OPENSSL_MLDSA87_CACHE
    try:
        res = subprocess.run(
            ["openssl", "list", "-signature-algorithms"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=_sanitized_build_env(),
        )
        _OPENSSL_MLDSA87_CACHE = (
            res.returncode == 0 and bool(_OPENSSL_MLDSA87_RE.search(res.stdout))
        )
    except FileNotFoundError:
        _OPENSSL_MLDSA87_CACHE = False
    return _OPENSSL_MLDSA87_CACHE


_BUILD_STRIP_ENV_EXACT = frozenset({
    "SBM_APP_SIGNING_KEY",
    "SBM_DEV_TOKEN",
    "OP_SERVICE_ACCOUNT_TOKEN",
    "GH_TOKEN",
    "GITHUB_TOKEN",
    "NPM_TOKEN",
    "CARGO_REGISTRY_TOKEN",
})

_BUILD_STRIP_ENV_PREFIXES = (
    "OP_SESSION_",
    "R2_",
    "AWS_",
    "APPLE_",
)


def _sanitized_build_env() -> dict[str, str]:
    """Returns a copy of `os.environ` stripped of signing, cloud, and CI secrets
    for untrusted or third-party build toolchains (cargo, rustc, vite, npm)."""
    return {
        k: v
        for k, v in os.environ.items()
        if k not in _BUILD_STRIP_ENV_EXACT
        and not k.startswith(_BUILD_STRIP_ENV_PREFIXES)
    }


def _load_signing_key_der(raw_env: str | None = None) -> bytes:
    raw = (raw_env if raw_env is not None else os.environ.pop("SBM_APP_SIGNING_KEY", "")).strip()
    if not raw:
        vault = os.environ.get("OP_VAULT", "Dev")
        item = os.environ.get("OP_SIGNING_ITEM", "serverbox-plugin-signing")
        try:
            res = subprocess.run(
                ["op", "read", "--no-newline", f"op://{vault}/{item}/password"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
        except FileNotFoundError as exc:
            raise RuntimeError(
                "1Password CLI (`op`) not found; install `op` or set SBM_APP_SIGNING_KEY"
            ) from exc
        if res.returncode != 0:
            raise RuntimeError(
                f"failed to read signing key from 1Password (set SBM_APP_SIGNING_KEY in CI): {res.stderr.strip()}"
            )
        raw = res.stdout.strip()
    if not raw:
        raise RuntimeError("signing key is empty")
    try:
        key_der = base64.b64decode(raw, validate=True)
    except Exception as exc:
        raise RuntimeError(f"invalid base64 in signing key: {exc}") from exc
    if not (0 < len(key_der) <= 8192):
        raise RuntimeError(f"unexpected signing key DER size: {len(key_der)} bytes")
    return key_der


def _first_party_public_key_der(key_id: str) -> bytes | None:
    sign_rs = (
        Path(__file__).resolve().parent.parent
        / "crates"
        / "sbm_app_runtime"
        / "src"
        / "sign.rs"
    )
    if not sign_rs.is_file():
        return None
    src = sign_rs.read_text(encoding="utf-8")
    m = re.search(rf'\(\s*"{re.escape(key_id)}"\s*,\s*"([^"]+)"\s*,?\s*\)', src, re.S)
    if not m:
        return None
    raw_pub = base64.b64decode(m.group(1), validate=True)
    if len(raw_pub) != MLDSA87_RAW_PUBKEY_LEN:
        raise RuntimeError(
            f"invalid ML-DSA-87 public key length ({len(raw_pub)}) for {key_id} in sign.rs"
        )
    return MLDSA87_SPKI_PREFIX + raw_pub


def _verify_signature_with_pubkey(digest: bytes, sig: bytes, pub_spki_der: bytes) -> None:
    if len(sig) != MLDSA87_SIG_LEN:
        raise RuntimeError(
            f"expected {MLDSA87_SIG_LEN}-byte ML-DSA-87 signature, got {len(sig)} bytes"
        )
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        pub_path = tmp / "pub.der"
        sig_path = tmp / "sig.bin"
        dig_path = tmp / "digest.bin"
        pub_path.write_bytes(pub_spki_der)
        sig_path.write_bytes(sig)
        dig_path.write_bytes(digest)
        res = subprocess.run(
            [
                "openssl",
                "pkeyutl",
                "-verify",
                "-rawin",
                "-pubin",
                "-keyform",
                "DER",
                "-inkey",
                str(pub_path),
                "-sigfile",
                str(sig_path),
                "-in",
                str(dig_path),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=_sanitized_build_env(),
        )
        if res.returncode != 0:
            raise RuntimeError(
                "ML-DSA-87 signature verification against crates/sbm_app_runtime/src/sign.rs "
                f"public key failed: {res.stderr.decode('utf-8', errors='replace').strip()}"
            )


def _ensure_rust_verifier_bin(*, toolchain: str | None, offline: bool) -> str:
    cache_key = (toolchain, offline)
    cached = _RUST_VERIFIER_BIN_CACHE.get(cache_key)
    if cached and Path(cached).is_file():
        return cached
    repo_root = Path(__file__).resolve().parent.parent
    manifest = repo_root / "crates" / "sbm_app_runtime" / "Cargo.toml"
    env = _sanitized_build_env()
    cmd = (["rustup", "run", toolchain, "cargo"] if toolchain else ["cargo"]) + [
        "build",
        "--locked",
        "--manifest-path",
        str(manifest),
        "--bin",
        "verify_fsba",
        "--message-format=json",
    ]
    if offline:
        cmd.append("--offline")
    res = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    if res.returncode != 0:
        detail = res.stderr.strip() or f"exit {res.returncode}"
        raise RuntimeError(f"failed to build verify_fsba fallback verifier: {detail}")
    exe_path: str | None = None
    for line in res.stdout.splitlines():
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        if (
            msg.get("reason") == "compiler-artifact"
            and msg.get("target", {}).get("name") == "verify_fsba"
            and msg.get("executable")
        ):
            exe_path = msg["executable"]
    if not exe_path:
        raise RuntimeError("cargo build did not report verify_fsba executable path")
    _RUST_VERIFIER_BIN_CACHE[cache_key] = exe_path
    return exe_path


def _verify_fsba_with_rust_verifier(
    data: bytes,
    plugin_id: str,
    *,
    toolchain: str | None = None,
    offline: bool = False,
) -> None:
    exe_path = _ensure_rust_verifier_bin(toolchain=toolchain, offline=offline)
    with tempfile.TemporaryDirectory() as tmpdir:
        pkg_path = Path(tmpdir) / f"{plugin_id}.fsba"
        pkg_path.write_bytes(data)
        res = subprocess.run(
            [exe_path, str(pkg_path)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=_sanitized_build_env(),
        )
    if res.returncode != 0:
        detail = res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}"
        raise RuntimeError(
            f"ML-DSA-87 signature verification via sbm_app_runtime failed for {plugin_id}: {detail}"
        )


def _canonical_listing_digest(files: dict[str, bytes]) -> bytes:
    listing = "".join(
        f"{hashlib.sha256(files[p]).hexdigest()}  {p}\n"
        for p in sorted(files)
        if p != "SIGNATURE"
    )
    return hashlib.sha256(listing.encode("utf-8")).digest()


def _publisher_public_key_der(key_der: bytes) -> bytes:
    """The SPKI public key of a publisher's own private key."""
    res = subprocess.run(
        ["openssl", "pkey", "-inform", "DER", "-in", "/dev/stdin", "-pubout", "-outform", "DER"],
        input=key_der,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=_sanitized_build_env(),
    )
    if res.returncode != 0:
        raise RuntimeError(f"openssl could not read the signing key: {res.stderr.decode('utf-8', errors='replace').strip()}")
    if not res.stdout.startswith(MLDSA87_SPKI_PREFIX) or len(res.stdout) != len(MLDSA87_SPKI_PREFIX) + MLDSA87_RAW_PUBKEY_LEN:
        raise RuntimeError("the signing key is not an ML-DSA-87 key")
    return res.stdout


def _revocation_error(entry: object) -> str | None:
    """What is wrong with one entry of a list of withdrawn packages. A host drops
    the whole list for a field it cannot read, and withdraws nothing for a key it
    does not name that way, neither with a word to whoever signed it."""
    if not isinstance(entry, dict):
        return "an entry is an object"
    if unknown := set(entry) - {"id", "publisherKey", "versions", "reason"}:
        return f"unknown fields {sorted(unknown)}"
    if "id" not in entry and "publisherKey" not in entry:
        return "an entry needs `id` or `publisherKey`"
    if "id" in entry and not (isinstance(entry["id"], str) and PLUGIN_ID_RE.fullmatch(entry["id"])):
        return "`id` is `publisher.name`"
    key = entry.get("publisherKey", "")
    if "publisherKey" in entry and not (isinstance(key, str) and PUBLISHER_KEY_RE.fullmatch(key)):
        return f"`publisherKey` is what `keygen` prints, `{PUBLISHER_KEY_PREFIX}` and 64 lowercase hex digits"
    versions = entry.get("versions", [])
    if not isinstance(versions, list) or not all(isinstance(v, str) and v for v in versions):
        return "`versions` is a list of version strings"
    reason = entry.get("reason")
    if isinstance(reason, dict):
        if not reason or not all(
            isinstance(k, str) and k.strip() and isinstance(v, str) and v
            for k, v in reason.items()
        ):
            return "`reason` is a text, or one by locale"
    elif not (isinstance(reason, str) and reason):
        return "`reason` is a text, or one by locale"
    return None


MAX_REVOCATION_LIST_BYTES = 256 << 10


def _validate_revocations_envelope(doc: object) -> None:
    if not isinstance(doc, dict):
        raise RuntimeError("revocations.json must be a JSON object")
    expected_keys = {"list", "key", "signature"}
    if set(doc.keys()) != expected_keys:
        raise RuntimeError("revocations.json must contain only `list`, `key`, and `signature`")
    for field in ("list", "key", "signature"):
        val = doc.get(field)
        if not isinstance(val, str) or not val:
            raise RuntimeError(f"revocations.json missing non-empty string `{field}`")
    if len(json.dumps(doc, ensure_ascii=False).encode("utf-8")) > 2 * MAX_REVOCATION_LIST_BYTES:
        raise RuntimeError(f"revocations.json envelope exceeds {2 * MAX_REVOCATION_LIST_BYTES} bytes")
    raw_list = doc["list"]
    if len(raw_list.encode("utf-8")) > MAX_REVOCATION_LIST_BYTES:
        raise RuntimeError(f"revocations.json `list` exceeds {MAX_REVOCATION_LIST_BYTES} bytes")
    parsed = json.loads(raw_list)
    issued = parsed.get("issued") if isinstance(parsed, dict) else None
    if (
        not isinstance(parsed, dict)
        or not isinstance(issued, int)
        or isinstance(issued, bool)
        or not (0 <= issued < (1 << 64))
    ):
        raise RuntimeError("revocations.json `list` must have uint64 `issued`")
    entries = parsed.get("entries")
    if not isinstance(entries, list):
        raise RuntimeError("revocations.json `list` must have array `entries`")
    for entry in entries:
        if why := _revocation_error(entry):
            raise RuntimeError(f"revocations.json entry invalid: {why}: {entry!r}")


def cmd_sign_revocations(args: argparse.Namespace) -> int:
    """Signs the list of withdrawn packages the catalog carries
    (`crates/sbm_app_runtime/src/revocation.rs`)."""
    entries = json.loads(args.entries.read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise RuntimeError(f"{args.entries}: a list of entries")
    for entry in entries:
        if why := _revocation_error(entry):
            raise RuntimeError(f"{args.entries}: {why}: {entry!r}")
    text = json.dumps({"issued": int(time.time()), "entries": entries}, ensure_ascii=False)
    if len(text.encode("utf-8")) > MAX_REVOCATION_LIST_BYTES:
        raise RuntimeError(f"revocations list exceeds {MAX_REVOCATION_LIST_BYTES} bytes")
    digest = hashlib.sha256(b"serverbox-revocations\n" + text.encode("utf-8")).digest()
    signed = json.loads(_sign_digest(digest, _load_signing_key_der(), key_id=args.key_id))
    envelope = {"list": text, **signed}
    _validate_revocations_envelope(envelope)
    serialized = json.dumps(envelope, ensure_ascii=False) + "\n"
    if len(serialized.encode("utf-8")) > 2 * MAX_REVOCATION_LIST_BYTES:
        raise RuntimeError(f"revocations envelope exceeds {2 * MAX_REVOCATION_LIST_BYTES} bytes")
    args.output.write_text(serialized, encoding="utf-8")
    print(f"wrote {args.output} ({len(entries)} entries)")
    return 0


def _load_publisher_key(path: Path) -> bytes:
    if os.name == "posix" and path.stat().st_mode & 0o077:
        raise RuntimeError(f"{path} can be read by others: chmod 600 {path}")
    return base64.b64decode(path.read_text(encoding="ascii").strip(), validate=True)


def _sign_as_publisher(files: dict[str, bytes], key_der: bytes) -> bytes:
    """Signs with a publisher's own key, spelled out in `key` (`sign.rs`)."""
    pub_spki = _publisher_public_key_der(key_der)
    key_id = PUBLISHER_KEY_PREFIX + base64.b64encode(pub_spki[len(MLDSA87_SPKI_PREFIX):]).decode("ascii")
    raw = _sign_package_files(files, key_der, key_id=key_id, verify_repo_key=False)
    signature = base64.b64decode(json.loads(raw)["signature"], validate=True)
    _verify_signature_with_pubkey(_canonical_listing_digest(files), signature, pub_spki)
    return raw


def _publisher_fingerprint(pub_spki: bytes) -> str:
    """How a host names a publisher's own key (`sign.rs`), and a list of withdrawn
    packages does; the App and Monitor show the start of the digits."""
    return PUBLISHER_KEY_PREFIX + hashlib.sha256(pub_spki[len(MLDSA87_SPKI_PREFIX):]).hexdigest()


def cmd_keygen(args: argparse.Namespace) -> int:
    """Makes a publisher's own ML-DSA-87 key, in a file only its owner reads."""
    if not _openssl_supports_mldsa87():
        raise RuntimeError("OpenSSL >= 3.5 with FIPS 204 ML-DSA-87 support is required")
    res = subprocess.run(
        ["openssl", "genpkey", "-algorithm", "ML-DSA-87", "-outform", "DER"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=_sanitized_build_env(),
    )
    if res.returncode != 0:
        raise RuntimeError(f"openssl genpkey failed: {res.stderr.decode('utf-8', errors='replace').strip()}")
    fingerprint = _publisher_fingerprint(_publisher_public_key_der(res.stdout))
    try:
        fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError as exc:
        raise RuntimeError(f"{args.output} already exists") from exc
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(base64.b64encode(res.stdout) + b"\n")
    except Exception:
        Path(args.output).unlink(missing_ok=True)
        raise
    print(f"wrote {args.output}: keep it, every later version has to be signed with it")
    print(f"publisher key {fingerprint}")
    return 0


def _sign_digest(
    digest: bytes,
    key_der: bytes,
    key_id: str = DEFAULT_SIGNING_KEY_ID,
    *,
    verify_repo_key: bool = True,
) -> bytes:
    if not _openssl_supports_mldsa87():
        raise RuntimeError(
            "OpenSSL >= 3.5 with FIPS 204 ML-DSA-87 support is required for signing"
        )
    with tempfile.TemporaryDirectory() as tmpdir:
        dig_path = Path(tmpdir) / "digest.bin"
        dig_path.write_bytes(digest)
        try:
            res = subprocess.run(
                [
                    "openssl",
                    "pkeyutl",
                    "-sign",
                    "-rawin",
                    "-keyform",
                    "DER",
                    "-inkey",
                    "/dev/stdin",
                    "-in",
                    str(dig_path),
                ],
                input=key_der,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=_sanitized_build_env(),
            )
        except FileNotFoundError as exc:
            raise RuntimeError("`openssl` binary not found in PATH") from exc
        if res.returncode != 0:
            raise RuntimeError(
                f"openssl ML-DSA-87 sign failed: {res.stderr.decode('utf-8', errors='replace').strip()}"
            )
        sig = res.stdout
    if len(sig) != MLDSA87_SIG_LEN:
        raise RuntimeError(
            f"expected {MLDSA87_SIG_LEN}-byte ML-DSA-87 signature, got {len(sig)} bytes"
        )
    if verify_repo_key:
        pub_spki = _first_party_public_key_der(key_id)
        if pub_spki is None:
            raise RuntimeError(f"unknown signing key id {key_id!r} in sign.rs")
        _verify_signature_with_pubkey(digest, sig, pub_spki)
    payload = {"key": key_id, "signature": base64.b64encode(sig).decode("ascii")}
    return (json.dumps(payload) + "\n").encode("utf-8")


def _sign_package_files(
    files: dict[str, bytes],
    key_der: bytes,
    key_id: str = DEFAULT_SIGNING_KEY_ID,
    *,
    verify_repo_key: bool = True,
) -> bytes:
    """Signs the canonical sorted `<sha256>  <path>\\n` listing matching
    `crates/sbm_app_runtime/src/sign.rs`."""
    return _sign_digest(
        _canonical_listing_digest(files),
        key_der,
        key_id=key_id,
        verify_repo_key=verify_repo_key,
    )


def _parse_signature_envelope(
    raw_sig: bytes | None,
    plugin_id: str,
) -> tuple[str, bytes, bytes]:
    if raw_sig is None:
        raise RuntimeError(f"{plugin_id}: missing SIGNATURE in package")
    sig_doc = json.loads(raw_sig.decode("utf-8"))
    if not isinstance(sig_doc, dict) or set(sig_doc.keys()) != {"key", "signature"}:
        raise RuntimeError(f"{plugin_id}: malformed SIGNATURE JSON object")
    key_id = sig_doc["key"]
    sig_b64 = sig_doc["signature"]
    if not isinstance(key_id, str) or not isinstance(sig_b64, str):
        raise RuntimeError(f"{plugin_id}: SIGNATURE fields must be strings")
    sig = base64.b64decode(sig_b64.strip(), validate=True)
    pub_spki = _first_party_public_key_der(key_id)
    if pub_spki is None:
        raise RuntimeError(f"{plugin_id}: unknown signing key id {key_id!r}")
    return key_id, sig, pub_spki


def _verify_fsba_bytes_signature(
    data: bytes,
    plugin_id: str,
    *,
    is_desk: bool = False,
    toolchain: str | None = None,
    offline: bool = False,
) -> None:
    files = _extract_verified_tar_files(data, plugin_id)
    _key_id, sig, pub_spki = _parse_signature_envelope(files.get("SIGNATURE"), plugin_id)
    digest = _canonical_listing_digest(files)
    try:
        if _openssl_supports_mldsa87():
            _verify_signature_with_pubkey(digest, sig, pub_spki)
        else:
            _verify_fsba_with_rust_verifier(
                data, plugin_id, toolchain=toolchain, offline=offline
            )
    except RuntimeError as exc:
        lockfiles = "monitor/frontend/package-lock.json or Cargo.lock" if is_desk else "Cargo.lock"
        cmd = "build-desk" if is_desk else "build-bundled"
        raise RuntimeError(
            f"{plugin_id}: {exc}. If source, WIT, or {lockfiles} changed, rebuild "
            f"with `{cmd} --docker --emit-listings` and re-sign with `sign-listings`."
        ) from exc


def _validate_manifest_hosts(manifest: dict, required_host: str, manifest_path: Path) -> None:
    raw = manifest.get("hosts")
    if raw is not None:
        if not isinstance(raw, list) or len(raw) > len(KNOWN_HOSTS):
            raise RuntimeError(f"{manifest_path}: invalid hosts field {raw!r}")
        seen: set[str] = set()
        for h in raw:
            if not isinstance(h, str) or h not in KNOWN_HOSTS or h in seen:
                raise RuntimeError(f"{manifest_path}: invalid hosts entry {h!r}")
            seen.add(h)
        if seen:
            if required_host not in seen:
                raise RuntimeError(f"{manifest_path}: package hosts {sorted(seen)} do not include {required_host!r}")
            return
    if required_host == "app" and manifest.get("kind") != "wasm":
        raise RuntimeError(f"{manifest_path}: kind {manifest.get('kind')!r} does not support host {required_host!r}")


def _read_pinned_toolchain(repo_root: Path, requested: str | None) -> str:
    if requested:
        return requested
    tc_file = repo_root / "crates" / "sbm_ffi" / "rust-toolchain.toml"
    m = re.search(r'^\s*channel\s*=\s*"([^"]+)"', tc_file.read_text(encoding="utf-8"), re.M)
    if not m:
        raise RuntimeError(f"could not read pinned toolchain from {tc_file}")
    return m.group(1)


def _proxy_docker_args(offline: bool) -> list[str]:
    if offline:
        return ["--network=none"]
    out: list[str] = []
    for var in ("HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"):
        if var in os.environ:
            out.extend(["-e", var])
    return out


def _build_desk_ui_local(
    repo_root: Path,
    app_name: str,
    *,
    desk_dir: Path | None = None,
) -> None:
    frontend_dir = repo_root / "monitor" / "frontend"
    env = _sanitized_build_env()
    env["SBM_APP"] = app_name
    if desk_dir is not None:
        env["SBM_APPS_DIR"] = str(desk_dir.resolve())
    print(f"[ui] building {app_name} with vite", flush=True)
    res = subprocess.run(
        ["npx", "vite", "build", "-c", "vite.app.config.ts"],
        cwd=frontend_dir,
        env=env,
    )
    if res.returncode != 0:
        raise RuntimeError(f"vite build failed for {app_name} with exit code {res.returncode}")


def _run_build_desk_ui_in_docker(
    repo_root: Path,
    app_names: list[str],
    ui_image: str,
    *,
    offline: bool,
    desk_dir: Path | None = None,
) -> int:
    uid = os.getuid() if hasattr(os, "getuid") else 0
    gid = os.getgid() if hasattr(os, "getgid") else 0
    resolved_desk = (desk_dir or (repo_root / "monitor" / "apps")).resolve()
    _rel_desk, desk_container_path = _repo_rel_container_path(resolved_desk, repo_root, "--desk-dir")
    q_desk_container = shlex.quote(desk_container_path)
    q_apps = " ".join(shlex.quote(n) for n in app_names)
    npm_cmd = "npm ci --offline --no-audit --no-fund" if offline else "npm ci --no-audit --no-fund"
    # Stage sources under /tmp inside the container so Linux node_modules never
    # collide with a developer's host node_modules and stale UI assets are wiped.
    parts = [
        "rm -rf /tmp/sb-desk-ui",
        "mkdir -p /tmp/sb-desk-ui/monitor/frontend /tmp/sb-desk-ui/monitor/sdk /tmp/sb-desk-ui/monitor/apps",
        "tar -C /src/monitor/frontend --exclude=node_modules --exclude=dist -cf - . | tar -C /tmp/sb-desk-ui/monitor/frontend -xf -",
        "tar -C /src/monitor/sdk -cf - serverbox-desk | tar -C /tmp/sb-desk-ui/monitor/sdk -xf -",
        f"tar -C {q_desk_container} --exclude='./target' --exclude='*/target' -cf - . | tar -C /tmp/sb-desk-ui/monitor/apps -xf -",
        f"cd /tmp/sb-desk-ui/monitor/frontend && {npm_cmd}",
        f"for app in {q_apps}; do "
        "SBM_APP=\"$app\" npx vite build -c vite.app.config.ts; "
        f"mkdir -p {q_desk_container}/\"$app\"/target; "
        f"rm -rf {q_desk_container}/\"$app\"/target/ui; "
        f"cp -R \"/tmp/sb-desk-ui/monitor/apps/$app/target/ui\" {q_desk_container}/\"$app\"/target/ui; "
        "done",
    ]
    ui_cache_mounts: list[str] = []
    ui_chown_targets: list[str] = []
    if uid:
        ui_chown_targets.extend(f"{desk_container_path}/{n}/target" for n in app_names)
    npm_cache_dir = os.environ.get("SBM_DOCKER_NPM_CACHE_DIR", "").strip()
    if npm_cache_dir:
        Path(npm_cache_dir).mkdir(parents=True, exist_ok=True)
        ui_cache_mounts.extend(["-v", f"{Path(npm_cache_dir).resolve()}:/root/.npm"])
        if uid:
            ui_chown_targets.append("/root/.npm")
    ui_cmd = " && ".join(parts)
    if uid and ui_chown_targets:
        quoted_ui_chown = " ".join(shlex.quote(p) for p in ui_chown_targets)
        trap_action = shlex.quote(f"chown -R {uid}:{gid} {quoted_ui_chown} 2>/dev/null || true")
        ui_cmd = f"trap {trap_action} EXIT INT TERM; {ui_cmd}"
    docker_cmd = [
        "docker",
        "run",
        "--rm",
        *(["--platform", DEFAULT_BUILDER_PLATFORM] if ui_image.endswith(f"@{DEFAULT_UI_BUILDER_DIGEST}") else []),
        "-v",
        f"{repo_root}:/src",
        "-w",
        "/src",
        *ui_cache_mounts,
        *_proxy_docker_args(offline),
        ui_image,
        "sh",
        "-ceu",
        ui_cmd,
    ]
    print(f"[docker] building desk app UIs in {ui_image}", flush=True)
    return subprocess.run(docker_cmd, env=_sanitized_build_env()).returncode


def _build_from_source_forced() -> bool:
    return os.environ.get("BUILD_FROM_SOURCE", "").strip().lower() in ("1", "true", "yes")


def _parse_only_names(raw: str | None) -> list[str] | None:
    if not raw:
        return None
    names = [part.strip() for part in raw.split(",") if part.strip()]
    return names or None


def _select_package_names(
    plugins_dir: Path,
    *,
    only_app: str | None = None,
    only_names: list[str] | None = None,
) -> list[str]:
    available = [
        child.name
        for child in sorted(plugins_dir.iterdir())
        if child.is_dir() and (child / "manifest.json").is_file()
    ]
    if only_app is not None:
        if only_app not in available:
            raise RuntimeError(f"package {only_app!r} not found under {plugins_dir}")
        available = [only_app]
    if only_names is not None:
        missing = [n for n in only_names if n not in available]
        if missing:
            raise RuntimeError(f"packages {missing!r} not found under {plugins_dir}")
        wanted = set(only_names)
        available = [n for n in available if n in wanted]
    if not available:
        raise RuntimeError(f"no packages found under {plugins_dir}")
    return available


_LFS_POINTER_PREFIX = b"version https://git-lfs.github.com/spec/v1"


class _LfsPointerError(RuntimeError):
    pass


def _assert_not_lfs_pointer(path: Path) -> None:
    try:
        st = path.stat()
    except OSError:
        return
    if st.st_size > 1024:
        return
    with path.open("rb") as f:
        head = f.read(len(_LFS_POINTER_PREFIX) + 2)
    if head.startswith(_LFS_POINTER_PREFIX + b"\n") or head.startswith(
        _LFS_POINTER_PREFIX + b"\r\n"
    ):
        raise _LfsPointerError(
            f"Git LFS pointer found in prebuilt inputs: {path} (run `git lfs pull`)"
        )


def _hash_input_tree(
    repo_root: Path,
    root: Path,
    out: dict[str, str],
    *,
    skip_dirs: frozenset[str],
    skip_names: frozenset[str] = frozenset(),
    skip_suffixes: tuple[str, ...] = (),
    digests: dict[Path, str] | None = None,
) -> None:
    def digest_of(path: Path) -> str:
        if digests is None:
            _assert_not_lfs_pointer(path)
            return _blake3_file_hex(path)
        if path not in digests:
            _assert_not_lfs_pointer(path)
            digests[path] = _blake3_file_hex(path)
        return digests[path]

    if root.is_symlink():
        raise RuntimeError(f"refused symlink in prebuilt inputs: {root}")
    resolved_root = root.resolve()
    if not resolved_root.is_relative_to(repo_root):
        raise RuntimeError(f"prebuilt input escapes repo root: {root}")
    if resolved_root.is_file():
        rel = resolved_root.relative_to(repo_root).as_posix()
        out[rel] = digest_of(resolved_root)
        return
    if not resolved_root.is_dir():
        raise RuntimeError(f"missing prebuilt input path: {root}")
    stack = [resolved_root]
    while stack:
        cur = stack.pop()
        with os.scandir(cur) as it:
            entries = sorted(it, key=lambda e: e.name)
        for entry in entries:
            name = entry.name
            if name in (".DS_Store", "__pycache__") or name.startswith("._"):
                continue
            if entry.is_symlink():
                raise RuntimeError(f"refused symlink in prebuilt inputs: {entry.path}")
            ep = Path(entry.path)
            if entry.is_dir(follow_symlinks=False):
                if name in skip_dirs:
                    continue
                stack.append(ep)
            elif entry.is_file(follow_symlinks=False):
                if name in skip_names:
                    continue
                if skip_suffixes and name.endswith(skip_suffixes):
                    continue
                rel = ep.resolve().relative_to(repo_root).as_posix()
                out[rel] = digest_of(ep)
            else:
                raise RuntimeError(f"refused special file in prebuilt inputs: {entry.path}")


def _compute_package_inputs_blake3(
    repo_root: Path,
    pkg_dir: Path,
    *,
    is_desk: bool,
    toolchain: str | None = None,
    builder_image: str = DEFAULT_BUILDER_IMAGE,
    ui_builder_image: str = DEFAULT_UI_BUILDER_IMAGE,
    digests: dict[Path, str] | None = None,
) -> str:
    """Computes a deterministic BLAKE3 digest over every input affecting a package build.

    `digests` keeps each file's own digest from one package to the next, most of
    which share their inputs. For one run over files that do not change in it.
    """
    repo_resolved = repo_root.resolve()
    pkg_resolved = pkg_dir.resolve()
    workspace_dir = pkg_resolved.parent
    resolved_toolchain = _read_pinned_toolchain(repo_resolved, toolchain)
    file_hashes: dict[str, str] = {}
    _hash_input_tree(
        repo_resolved,
        pkg_resolved,
        file_hashes,
        skip_dirs=frozenset({"target", "node_modules", "__pycache__"}),
        skip_names=frozenset({"backend.wasm"}),
        skip_suffixes=(".fsba",),
        digests=digests,
    )
    required_paths: list[Path] = [
        repo_resolved / "LICENSE",
        repo_resolved / "crates" / "sbm_ffi" / "rust-toolchain.toml",
        repo_resolved / "crates" / "sbm_plugin_sdk",
        workspace_dir / "Cargo.toml",
        workspace_dir / "Cargo.lock",
    ]
    optional_paths: list[Path] = []
    if is_desk:
        required_paths.extend([
            repo_resolved / "crates" / "sbm_parser",
            repo_resolved / "monitor" / "wit",
            repo_resolved / "monitor" / "wit-monitor",
            repo_resolved / "monitor" / "sdk" / "serverbox-desk",
            repo_resolved / "monitor" / "frontend" / "package.json",
            repo_resolved / "monitor" / "frontend" / "package-lock.json",
            repo_resolved / "monitor" / "frontend" / "vite.app.config.ts",
            repo_resolved / "monitor" / "frontend" / "src" / "desk" / "lk",
        ])
        optional_paths.extend([
            workspace_dir / "tsconfig.json",
            workspace_dir / "common",
            repo_resolved / "monitor" / "frontend" / "tsconfig.json",
            repo_resolved / "monitor" / "frontend" / "svelte.config.js",
        ])
    else:
        required_paths.extend([
            repo_resolved / "crates" / "sbm_app_runtime" / "wit",
            repo_resolved / "crates" / "sbm_app_runtime" / "wit-monitor",
        ])
    # What a crate's tests read is in no package.
    skip_shared = frozenset({"target", "node_modules", "dist", "__pycache__", "tests", "benches", "examples"})
    for p in required_paths:
        if not (p.exists() or p.is_symlink()):
            raise RuntimeError(f"missing required prebuilt input: {p}")
        _hash_input_tree(repo_resolved, p, file_hashes, skip_dirs=skip_shared, digests=digests)
    for p in optional_paths:
        if p.exists() or p.is_symlink():
            _hash_input_tree(repo_resolved, p, file_hashes, skip_dirs=skip_shared, digests=digests)
    builder_tag = (
        DEFAULT_BUILDER_DIGEST
        if builder_image == DEFAULT_BUILDER_IMAGE
        else builder_image
    )
    ui_builder_tag = (
        DEFAULT_UI_BUILDER_DIGEST
        if ui_builder_image == DEFAULT_UI_BUILDER_IMAGE
        else ui_builder_image
    )
    h = _Blake3Hasher()
    h.update(f"recipe={BUILD_RECIPE}\0".encode("utf-8"))
    h.update(f"kind={'desk' if is_desk else 'bundled'}\0".encode("utf-8"))
    h.update(f"toolchain={resolved_toolchain}\0".encode("utf-8"))
    h.update(f"builder={builder_tag}\0".encode("utf-8"))
    if is_desk:
        h.update(f"ui_builder={ui_builder_tag}\0".encode("utf-8"))
    for rel in sorted(file_hashes):
        h.update(f"{rel}\0{file_hashes[rel]}\n".encode("utf-8"))
    return h.hexdigest()


class _PrebuiltUrlError(RuntimeError):
    """Non-retryable prebuilt URL / redirect safety violation."""


def _validate_prebuilt_rel_url(rel_url: str) -> str:
    parsed = urllib.parse.urlparse(rel_url)
    if (
        not rel_url
        or parsed.scheme
        or parsed.netloc
        or parsed.query
        or parsed.fragment
        or rel_url.startswith("/")
        or "\\" in rel_url
        or any(seg in ("", ".", "..") for seg in rel_url.split("/"))
    ):
        raise _PrebuiltUrlError(f"prebuilt entry url must be a safe relative path: {rel_url!r}")
    return rel_url


class _NoHttpsDowngradeRedirect(urllib.request.HTTPRedirectHandler):
    def __init__(self, budget: _DownloadBudget | None = None) -> None:
        super().__init__()
        self._budget = budget

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        orig = urllib.parse.urlparse(req.full_url)
        resolved = urllib.parse.urljoin(req.full_url, newurl)
        _validate_prebuilt_url(resolved)
        dest = urllib.parse.urlparse(resolved)
        if orig.scheme == "https" and dest.scheme != "https":
            raise _PrebuiltUrlError(f"refused HTTPS->HTTP redirect: {resolved}")
        new_req = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new_req is not None and self._budget is not None:
            remaining = self._budget.timeout()
            # CPython's `HTTPRedirectHandler.http_error_302` passes `req.timeout`
            # (the previous request's timeout) into `self.parent.open(new, ...)`.
            req.timeout = remaining
            new_req.timeout = remaining
        return new_req

    def http_error_302(self, req, fp, code, msg, headers):
        # Close the redirect response without draining an arbitrarily slow/large
        # redirect body before following the hop.
        with contextlib.suppress(Exception):
            fp.close()
        return super().http_error_302(req, fp, code, msg, headers)

    # CPython binds 301/303/307/308 directly to HTTPRedirectHandler.http_error_302
    # at class definition time, so rebind all four aliases to our override.
    http_error_301 = http_error_303 = http_error_307 = http_error_308 = http_error_302


def _validate_prebuilt_url(url: str) -> str:
    parsed = urllib.parse.urlparse(url)
    if parsed.username is not None or parsed.password is not None:
        raise _PrebuiltUrlError(f"refused prebuilt URL with credentials: {url}")
    host = (parsed.hostname or "").lower()
    if parsed.scheme == "https" and host:
        return url
    if parsed.scheme == "http" and host in ("127.0.0.1", "localhost", "::1"):
        return url
    raise _PrebuiltUrlError(f"refused non-HTTPS prebuilt URL: {url}")


class _DownloadBudget:
    """How long the downloads of one run may take together.

    What is not downloaded is built from source, or reported as missing: a
    server that takes connections and does not answer, or answers a few bytes at
    a time, must leave the job the time for that.
    """

    TOTAL_SECS = 300.0
    READ_SECS = 30.0

    def __init__(self, total: float = TOTAL_SECS, read: float = READ_SECS) -> None:
        self._deadline = time.monotonic() + total
        self._read = read
        self._silent = False

    def remaining(self) -> float:
        """Seconds left in the total budget (may be <= 0)."""
        return self._deadline - time.monotonic()

    def timeout(self) -> float:
        """The limit of the next wait. Raises when there is to be none."""
        if self._silent:
            raise RuntimeError("the server did not answer for an earlier package")
        left = self.remaining()
        if left <= 0:
            raise RuntimeError("the time for all downloads is up")
        return min(self._read, left)

    def give_up(self) -> None:
        """The server did not answer for a whole package: none after it is tried."""
        self._silent = True


def _is_timeout(exc: Exception) -> bool:
    return isinstance(exc, TimeoutError) or isinstance(getattr(exc, "reason", None), TimeoutError)


class _PrebuiltSizeError(RuntimeError):
    """Non-retryable prebuilt archive size limit violation."""


class _DeadlineSocketGuard:
    """Aborts any active HTTP(S) socket once the shared download deadline hits.

    Bounds response header reads, TLS handshakes, redirects, and chunked
    framing even when a peer trickles one byte before each per-read socket
    timeout.
    """

    def __init__(self, budget: _DownloadBudget) -> None:
        self._budget = budget
        self._lock = threading.Lock()
        self._sockets: list[socket.socket] = []
        self._expired = threading.Event()
        self._timer: threading.Timer | None = None

    def register(self, sock: socket.socket | None) -> None:
        if sock is None:
            return
        with self._lock:
            if self._expired.is_set():
                with contextlib.suppress(OSError):
                    sock.close()
                return
            self._sockets.append(sock)

    def _on_deadline(self) -> None:
        self._expired.set()
        with self._lock:
            sockets = list(self._sockets)
            self._sockets.clear()
        for sock in sockets:
            with contextlib.suppress(OSError):
                sock.shutdown(socket.SHUT_RDWR)
            with contextlib.suppress(OSError):
                sock.close()

    def __enter__(self) -> _DeadlineSocketGuard:
        rem = self._budget.remaining()
        if rem <= 0:
            self._expired.set()
            return self
        self._timer = threading.Timer(rem, self._on_deadline)
        self._timer.daemon = True
        self._timer.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        if self._timer is not None:
            self._timer.cancel()
        with self._lock:
            self._sockets.clear()

    @property
    def expired(self) -> bool:
        return self._expired.is_set()


def _make_deadline_handlers(guard: _DeadlineSocketGuard) -> tuple[urllib.request.HTTPHandler, urllib.request.HTTPSHandler]:
    class _GuardedHTTPConnection(http.client.HTTPConnection):
        def connect(self) -> None:
            super().connect()
            guard.register(self.sock)

    class _GuardedHTTPSConnection(http.client.HTTPSConnection):
        def connect(self) -> None:
            super().connect()
            guard.register(self.sock)

    class _HTTPHandler(urllib.request.HTTPHandler):
        def http_open(self, req):
            return self.do_open(_GuardedHTTPConnection, req)

    class _HTTPSHandler(urllib.request.HTTPSHandler):
        def https_open(self, req):
            return self.do_open(
                _GuardedHTTPSConnection,
                req,
                context=self._context,
            )

    return _HTTPHandler(), _HTTPSHandler()


def _download_prebuilt_bytes(
    url: str,
    *,
    max_bytes: int = MAX_STORE_PACKAGE_BYTES,
    budget: _DownloadBudget | None = None,
) -> bytes:
    _validate_prebuilt_url(url)
    budget = budget or _DownloadBudget()
    last_err: Exception | None = None
    for attempt in range(3):
        timeout = budget.timeout()
        req = urllib.request.Request(
            url,
            headers={"User-Agent": PREBUILT_USER_AGENT},
        )
        guard = _DeadlineSocketGuard(budget)
        http_h, https_h = _make_deadline_handlers(guard)
        opener = urllib.request.build_opener(
            http_h,
            https_h,
            _NoHttpsDowngradeRedirect(budget),
        )
        try:
            with guard:
                with opener.open(req, timeout=timeout) as resp:
                    raw_cl = resp.headers.get("Content-Length") if resp.headers else None
                    if raw_cl is not None:
                        try:
                            if int(raw_cl.strip()) > max_bytes:
                                raise _PrebuiltSizeError(
                                    f"prebuilt download exceeded {max_bytes} bytes: {url}"
                                )
                        except ValueError:
                            pass
                    buf = bytearray()
                    while True:
                        if resp.fp is None or getattr(resp, "closed", False):
                            break
                        step_timeout = budget.timeout()
                        sock = getattr(getattr(resp.fp, "raw", None), "_sock", None)
                        if sock is not None and sock.fileno() != -1:
                            sock.settimeout(step_timeout)
                        # What there is, rather than a whole chunk however long that
                        # takes to come.
                        chunk = resp.read1(65536)
                        if not chunk:
                            break
                        buf.extend(chunk)
                        if len(buf) > max_bytes:
                            raise _PrebuiltSizeError(
                                f"prebuilt download exceeded {max_bytes} bytes: {url}"
                            )
                    if guard.expired:
                        raise RuntimeError("the time for all downloads is up")
                    remaining_len = getattr(resp, "length", None)
                    if remaining_len not in (None, 0):
                        raise http.client.IncompleteRead(bytes(buf), remaining_len)
                    return bytes(buf)
        except (_PrebuiltUrlError, _PrebuiltSizeError):
            raise
        except urllib.error.HTTPError as exc:
            if guard.expired:
                raise RuntimeError("the time for all downloads is up") from exc
            last_err = exc
            if exc.code < 500 and exc.code != 429:
                raise RuntimeError(f"HTTP {exc.code} fetching {url}") from exc
        except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as exc:
            if guard.expired:
                raise RuntimeError("the time for all downloads is up") from exc
            last_err = exc
        if attempt < 2:
            remaining = budget.timeout()
            time.sleep(min(0.5 * (attempt + 1), remaining))
    if last_err is not None and _is_timeout(last_err):
        budget.give_up()
    raise RuntimeError(f"failed to fetch {url}: {last_err}")


def _extract_verified_tar_files(data: bytes, plugin_id: str) -> dict[str, bytes]:
    files: dict[str, bytes] = {}
    total = 0
    member_count = 0
    max_unpacked = 2 * MAX_STORE_PACKAGE_BYTES
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        while (member := tf.next()) is not None:
            member_count += 1
            if member_count > MAX_TAR_MEMBERS:
                raise RuntimeError(f"{plugin_id}: archive exceeds {MAX_TAR_MEMBERS} tar members")
            name = member.name
            if member.isdir():
                clean_dir = name.rstrip("/")
                if (
                    not clean_dir
                    or clean_dir.startswith("/")
                    or "\\" in clean_dir
                    or any(seg in ("", ".", "..") for seg in clean_dir.split("/"))
                ):
                    raise RuntimeError(f"{plugin_id}: unsafe tar member path {name!r}")
                continue
            parts = name.split("/")
            if (
                not name
                or name.startswith("/")
                or name.endswith("/")
                or "\\" in name
                or any(seg in ("", ".", "..") for seg in parts)
            ):
                raise RuntimeError(f"{plugin_id}: unsafe tar member path {name!r}")
            if not member.isfile():
                raise RuntimeError(f"{plugin_id}: refused non-regular tar member {name!r}")
            if name in files:
                raise RuntimeError(f"{plugin_id}: duplicate tar member {name!r}")
            remaining = max_unpacked - total
            if member.size < 0 or member.size > remaining:
                raise RuntimeError(f"{plugin_id}: unpacked archive exceeds {max_unpacked} bytes")
            f = tf.extractfile(member)
            if f is None:
                raise RuntimeError(f"{plugin_id}: unreadable tar member {name!r}")
            content = f.read(remaining + 1)
            if len(content) > remaining:
                raise RuntimeError(f"{plugin_id}: unpacked archive exceeds {max_unpacked} bytes")
            total += len(content)
            files[name] = content
    return files


def _load_and_validate_manifest(
    child: Path,
    *,
    is_desk: bool,
    seen_ids: set[str],
) -> tuple[dict, str, str, str]:
    manifest_path = child / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    publisher = str(manifest["publisher"])
    if publisher == "example":
        raise RuntimeError(f"refused to bundle example/demo plugin from {child}")
    plugin_id = f"{publisher}.{manifest['name']}"
    if not PLUGIN_ID_RE.match(plugin_id):
        raise RuntimeError(f"invalid plugin id {plugin_id!r} in {manifest_path}")
    if plugin_id in seen_ids:
        raise RuntimeError(f"duplicate plugin id {plugin_id!r} in {manifest_path}")
    seen_ids.add(plugin_id)
    version = str(manifest["version"]).strip()
    if not version or "/" in version or "\\" in version or ".." in version:
        raise RuntimeError(f"invalid plugin version {version!r} in {manifest_path}")
    _validate_manifest_hosts(manifest, "monitor" if is_desk else "app", manifest_path)
    return manifest, publisher, plugin_id, version


def _verify_prebuilt_fsba(
    data: bytes,
    *,
    pkg_dir: Path,
    plugin_id: str,
    version: str,
    expected_blake3: str,
    expected_output_blake3: str | None,
    is_desk: bool,
) -> bytes:
    """Validates a prebuilt archive against git-pinned BLAKE3 digests, tar
    safety, repo `manifest.json` bytes, required files, and committed `SIGNATURE`.

    When host OpenSSL >= 3.5 is available, also verifies ML-DSA-87 in-process as
    defense-in-depth without spawning Docker or Cargo.
    """
    actual_b3 = _blake3_hex(data)
    if actual_b3 != expected_blake3:
        raise RuntimeError(
            f"{plugin_id}: BLAKE3 mismatch (expected {expected_blake3}, got {actual_b3})"
        )
    files = _extract_verified_tar_files(data, plugin_id)
    raw_manifest = files.get("manifest.json")
    if raw_manifest is None:
        raise RuntimeError(f"{plugin_id}: prebuilt archive missing manifest.json")
    repo_manifest_bytes = (pkg_dir / "manifest.json").read_bytes()
    if raw_manifest != repo_manifest_bytes:
        raise RuntimeError(f"{plugin_id}: prebuilt manifest.json bytes do not match repo")
    manifest = json.loads(raw_manifest.decode("utf-8"))
    if f"{manifest.get('publisher')}.{manifest.get('name')}" != plugin_id:
        raise RuntimeError(f"{plugin_id}: prebuilt manifest id mismatch")
    if str(manifest.get("version", "")).strip() != version:
        raise RuntimeError(f"{plugin_id}: prebuilt manifest version mismatch")
    _validate_manifest_hosts(manifest, "monitor" if is_desk else "app", pkg_dir / "manifest.json")
    if "backend.wasm" not in files:
        raise RuntimeError(f"{plugin_id}: prebuilt archive missing backend.wasm")
    if is_desk and "ui/index.html" not in files:
        raise RuntimeError(f"{plugin_id}: prebuilt desk archive missing ui/index.html")
    sig_path = pkg_dir / "SIGNATURE"
    if not sig_path.is_file() or sig_path.is_symlink():
        raise RuntimeError(f"{plugin_id}: missing committed SIGNATURE")
    committed_sig = sig_path.read_bytes()
    embedded_sig = files.get("SIGNATURE")
    if embedded_sig is None:
        raise RuntimeError(f"{plugin_id}: prebuilt archive missing SIGNATURE")
    listing_digest = _canonical_listing_digest(files)
    _, embedded_sig_bytes, embedded_pub = _parse_signature_envelope(embedded_sig, plugin_id)
    checks: list[tuple[bytes, bytes, bytes]] = [(listing_digest, embedded_sig_bytes, embedded_pub)]
    if embedded_sig == committed_sig:
        final_bytes = data
    else:
        if expected_output_blake3 is None:
            raise RuntimeError(
                f"{plugin_id}: embedded SIGNATURE differs from committed SIGNATURE "
                "without a pinned outputBlake3 in prebuilt.json"
            )
        _, committed_sig_bytes, committed_pub = _parse_signature_envelope(committed_sig, plugin_id)
        checks.append((listing_digest, committed_sig_bytes, committed_pub))
        repacked_files = dict(files)
        repacked_files["SIGNATURE"] = committed_sig
        final_bytes = pack_fsba(pkg_dir, files=repacked_files)
    if expected_output_blake3 is not None:
        final_b3 = _blake3_hex(final_bytes)
        if final_b3 != expected_output_blake3:
            raise RuntimeError(
                f"{plugin_id}: normalized output BLAKE3 mismatch "
                f"(expected {expected_output_blake3}, got {final_b3})"
            )
    if _openssl_supports_mldsa87():
        for digest, sig_bytes, pub in checks:
            _verify_signature_with_pubkey(digest, sig_bytes, pub)
    return final_bytes


def _load_prebuilt_manifest(plugins_dir: Path) -> tuple[str, dict[str, dict]]:
    path = plugins_dir / "prebuilt.json"
    if not path.is_file():
        return DEFAULT_PREBUILT_BASE_URL, {}
    doc = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(doc, dict) or doc.get("schema") != 1:
        raise RuntimeError(f"{path}: invalid prebuilt manifest schema")
    base_url = doc.get("baseUrl") or DEFAULT_PREBUILT_BASE_URL
    if not isinstance(base_url, str) or not base_url.strip():
        raise RuntimeError(f"{path}: invalid baseUrl")
    pkgs = doc.get("packages")
    if not isinstance(pkgs, dict):
        raise RuntimeError(f"{path}: packages must be a JSON object")
    return base_url.strip(), pkgs


def _atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            fd = -1
            f.write(data)
            f.flush()
        os.chmod(tmp_name, 0o644)
        os.replace(tmp_name, path)
    except BaseException:
        if fd != -1:
            os.close(fd)
        Path(tmp_name).unlink(missing_ok=True)
        raise


def _write_prebuilt_manifest(
    plugins_dir: Path,
    entries: dict[str, dict[str, str]],
    *,
    base_url: str | None = None,
    merge_existing: bool = False,
) -> Path:
    path = plugins_dir / "prebuilt.json"
    if path.is_symlink():
        raise RuntimeError(f"refused symlinked prebuilt manifest: {path}")
    merged: dict[str, dict[str, str]] = {}
    existing_base: str | None = None
    if merge_existing and path.is_file():
        existing_base, existing = _load_prebuilt_manifest(plugins_dir)
        for k, v in existing.items():
            if isinstance(v, dict):
                merged[k] = v
    resolved_base = (base_url or existing_base or DEFAULT_PREBUILT_BASE_URL).strip()
    _validate_prebuilt_url(resolved_base)
    merged.update(entries)
    doc = {
        "schema": 1,
        "baseUrl": resolved_base,
        "packages": {k: merged[k] for k in sorted(merged)},
    }
    raw = (json.dumps(doc, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    _atomic_write_bytes(path, raw)
    print(f"[prebuilt] wrote {path} ({len(merged)} packages)")
    return path


def _check_registration(
    repo_root: Path,
    *,
    plugin_id: str,
    version: str,
    is_desk: bool,
) -> None:
    if is_desk:
        desk_catalog_rs = repo_root / "monitor" / "src" / "apps" / "catalog.rs"
        if desk_catalog_rs.is_file():
            desk_catalog_src = desk_catalog_rs.read_text(encoding="utf-8")
            desk_match = re.search(r"const\s+BUNDLED:.*?=\s*desk!\[(.*?)\];", desk_catalog_src, re.S)
            if not desk_match:
                raise RuntimeError(f"could not parse BUNDLED desk![] list in {desk_catalog_rs}")
            desk_registered = set(re.findall(r'"([^"]+)"', desk_match.group(1)))
            if not desk_registered:
                raise RuntimeError(f"parsed empty BUNDLED desk![] list in {desk_catalog_rs}")
            if plugin_id not in desk_registered:
                raise RuntimeError(
                    f"{plugin_id} is not registered in {desk_catalog_rs.name}; "
                    "add it to BUNDLED before building"
                )
    else:
        bundled_dart = repo_root / "lib" / "core" / "plugin" / "plugin_bundled.dart"
        if bundled_dart.is_file():
            bundled_src = bundled_dart.read_text(encoding="utf-8")
            m = re.search(
                rf"id:\s*'{re.escape(plugin_id)}'\s*,\s*version:\s*'([^']+)'",
                bundled_src,
            )
            if not m:
                raise RuntimeError(
                    f"{plugin_id} is not registered in {bundled_dart.name}; "
                    "add it to kBundledPlugins before bundling"
                )
            if m.group(1) != version:
                raise RuntimeError(
                    f"version mismatch for {plugin_id}: manifest.json has {version} "
                    f"but {bundled_dart.name} has {m.group(1)}"
                )


def _warn_stale_prebuilt(stale_packages: list[str]) -> None:
    """Emits a single GitHub Actions warning on `main` or tags when any pinned
    prebuilt package is missing or out of date."""
    if not stale_packages:
        return
    ref = os.environ.get("GITHUB_REF", "")
    if ref != "refs/heads/main" and not ref.startswith("refs/tags/"):
        return
    print(
        "::warning title=Prebuilt packages out of date::"
        f"{', '.join(stale_packages)} built from source; "
        "run `scripts/release/release-plugins.sh --write-prebuilt` to refresh pins",
        flush=True,
    )


def _try_fetch_prebuilt_packages(
    repo_root: Path,
    plugins_dir: Path,
    out_dir: Path,
    selected_names: list[str],
    *,
    is_desk: bool,
    base_url_override: str | None = None,
    toolchain: str | None = None,
    builder_image: str = DEFAULT_BUILDER_IMAGE,
    ui_builder_image: str = DEFAULT_UI_BUILDER_IMAGE,
    emit_stale_warning: bool = True,
) -> tuple[list[str], set[Path]]:
    """Attempts to satisfy selected packages from git-pinned `prebuilt.json` + remote URL.

    Trust is anchored in git-committed `prebuilt.json` (`blake3`, optional
    `outputBlake3`, and `inputsBlake3`) plus tar safety and repo `manifest.json`
    / `SIGNATURE` matching (with in-process ML-DSA-87 verification when host
    OpenSSL >= 3.5 is present).

    Returns `(missing_dir_names, expected_output_paths)`.
    """
    out_dir.mkdir(parents=True, exist_ok=True)
    default_base, entries = _load_prebuilt_manifest(plugins_dir)
    base_url = (base_url_override or default_base).rstrip("/") + "/"
    _validate_prebuilt_url(base_url)
    missing: list[str] = []
    stale_packages: list[str] = []
    expected_outputs: set[Path] = set()
    seen_ids: set[str] = set()
    digests: dict[Path, str] = {}
    budget = _DownloadBudget()

    for name in selected_names:
        child = plugins_dir / name
        _manifest, _publisher, plugin_id, version = _load_and_validate_manifest(
            child, is_desk=is_desk, seen_ids=seen_ids
        )
        _check_registration(repo_root, plugin_id=plugin_id, version=version, is_desk=is_desk)
        out_path = out_dir / f"{plugin_id}.fsba"
        expected_outputs.add(out_path.resolve())
        entry = entries.get(plugin_id)
        if not isinstance(entry, dict):
            print(f"[prebuilt] miss {plugin_id}: not listed in {plugins_dir.name}/prebuilt.json", flush=True)
            stale_packages.append(f"{plugin_id} v{version} (not listed)")
            missing.append(name)
            continue
        pinned_ver = str(entry.get("version", "")).strip()
        pinned_b3 = str(entry.get("blake3", "")).strip().lower()
        raw_out_b3 = entry.get("outputBlake3")
        pinned_out_b3: str | None = None
        if raw_out_b3 is not None:
            cand_out_b3 = str(raw_out_b3).strip().lower()
            if not HEX64_RE.fullmatch(cand_out_b3):
                print(f"[prebuilt] miss {plugin_id}: invalid outputBlake3 metadata", flush=True)
                missing.append(name)
                continue
            pinned_out_b3 = cand_out_b3
        pinned_inputs = str(entry.get("inputsBlake3", "")).strip().lower()
        rel_url = str(entry.get("url", f"{plugin_id}-{version}.fsba")).strip()
        try:
            _validate_prebuilt_rel_url(rel_url)
        except _PrebuiltUrlError as exc:
            print(f"[prebuilt] miss {plugin_id}: {exc}", flush=True)
            missing.append(name)
            continue
        if (
            pinned_ver != version
            or not HEX64_RE.fullmatch(pinned_b3)
            or not HEX64_RE.fullmatch(pinned_inputs)
        ):
            print(f"[prebuilt] miss {plugin_id}: version or entry metadata mismatch", flush=True)
            if pinned_ver != version:
                stale_packages.append(f"{plugin_id} v{version} (pinned {pinned_ver or 'none'})")
            missing.append(name)
            continue
        try:
            live_inputs = _compute_package_inputs_blake3(
                repo_root,
                child,
                is_desk=is_desk,
                toolchain=toolchain,
                builder_image=builder_image,
                ui_builder_image=ui_builder_image,
                digests=digests,
            )
        except _LfsPointerError:
            raise
        except Exception as exc:
            print(f"[prebuilt] miss {plugin_id}: input scan failed ({exc})", flush=True)
            missing.append(name)
            continue
        if live_inputs != pinned_inputs:
            print(f"[prebuilt] miss {plugin_id}: local inputs changed ({live_inputs[:12]} != {pinned_inputs[:12]})", flush=True)
            stale_packages.append(f"{plugin_id} v{version} (inputs changed)")
            missing.append(name)
            continue

        # Fast-path: reuse already-present local output without hitting the network.
        if out_path.is_file() and not out_path.is_symlink():
            try:
                existing = out_path.read_bytes()
                existing_b3 = _blake3_hex(existing)
                expected_local_b3 = pinned_out_b3 or pinned_b3
                if existing_b3 == expected_local_b3:
                    final_bytes = _verify_prebuilt_fsba(
                        existing,
                        pkg_dir=child,
                        plugin_id=plugin_id,
                        version=version,
                        expected_blake3=expected_local_b3,
                        expected_output_blake3=pinned_out_b3,
                        is_desk=is_desk,
                    )
                    if final_bytes != existing:
                        _atomic_write_bytes(out_path, final_bytes)
                    print(f"[prebuilt] hit {plugin_id} v{version} (local cache, blake3={expected_local_b3[:12]})", flush=True)
                    continue
                if pinned_out_b3 is not None and existing_b3 == pinned_b3:
                    final_bytes = _verify_prebuilt_fsba(
                        existing,
                        pkg_dir=child,
                        plugin_id=plugin_id,
                        version=version,
                        expected_blake3=pinned_b3,
                        expected_output_blake3=pinned_out_b3,
                        is_desk=is_desk,
                    )
                    if final_bytes != existing:
                        _atomic_write_bytes(out_path, final_bytes)
                    print(f"[prebuilt] hit {plugin_id} v{version} (local cache, blake3={pinned_out_b3[:12]})", flush=True)
                    continue
            except Exception:
                pass

        fetch_url = urllib.parse.urljoin(base_url, rel_url)
        try:
            raw = _download_prebuilt_bytes(fetch_url, budget=budget)
            final_bytes = _verify_prebuilt_fsba(
                raw,
                pkg_dir=child,
                plugin_id=plugin_id,
                version=version,
                expected_blake3=pinned_b3,
                expected_output_blake3=pinned_out_b3,
                is_desk=is_desk,
            )
            _atomic_write_bytes(out_path, final_bytes)
            print(f"[prebuilt] hit {plugin_id} v{version} ({len(final_bytes)} bytes, blake3={pinned_b3[:12]})", flush=True)
        except Exception as exc:
            print(f"[prebuilt] miss {plugin_id}: {exc}", flush=True)
            missing.append(name)

    if emit_stale_warning:
        _warn_stale_prebuilt(stale_packages)

    return missing, expected_outputs


MAX_MANIFEST_JSON_BYTES = 256 * 1024


def _outdated_packages(
    plugins_dir: Path,
    out_dir: Path,
    *,
    is_desk: bool,
    repo_root: Path | None = None,
) -> list[str]:
    """The packages under `plugins_dir` that `out_dir` has not, has corrupt,
    has in another version or stale prebuilt content, or stale `.fsba` files
    whose source package no longer exists."""
    outdated: list[str] = []
    seen_ids: set[str] = set()
    root = repo_root or (
        plugins_dir.resolve().parent.parent if is_desk else plugins_dir.resolve().parent
    )
    prebuilt_entries: dict[str, dict] = {}
    if (plugins_dir / "prebuilt.json").is_file():
        try:
            _, prebuilt_entries = _load_prebuilt_manifest(plugins_dir)
        except Exception:
            prebuilt_entries = {}
    digests: dict[Path, str] = {}

    for name in _select_package_names(plugins_dir):
        child = plugins_dir / name
        _manifest, _publisher, plugin_id, version = _load_and_validate_manifest(
            child, is_desk=is_desk, seen_ids=seen_ids
        )
        package = out_dir / f"{plugin_id}.fsba"
        if package.is_symlink():
            outdated.append(f"{plugin_id}: symlink, expected regular file")
            continue
        if not package.is_file():
            outdated.append(f"{plugin_id}: missing, {version} in the source")
            continue
        try:
            if package.stat().st_size > MAX_STORE_PACKAGE_BYTES:
                raise ValueError(f"exceeds {MAX_STORE_PACKAGE_BYTES} bytes")
            raw_pkg = package.read_bytes()
            with tarfile.open(fileobj=io.BytesIO(raw_pkg), mode="r:gz") as tf:
                member = tf.getmember("manifest.json")
                if not member.isfile() or member.size > MAX_MANIFEST_JSON_BYTES:
                    raise ValueError("invalid manifest.json entry")
                packed = tf.extractfile(member)
                if packed is None:
                    raise ValueError("unreadable manifest.json")
                doc = json.loads(packed.read(MAX_MANIFEST_JSON_BYTES + 1).decode("utf-8"))
                if not isinstance(doc, dict) or "version" not in doc:
                    raise ValueError("manifest.json missing version")
                pub = str(doc.get("publisher", "")).strip()
                pkg_name = str(doc.get("name", "")).strip()
                if not pub or not pkg_name:
                    raise ValueError("manifest.json missing publisher or name")
                has_id = f"{pub}.{pkg_name}"
                has = str(doc["version"]).strip()
                required_payloads = (
                    ("backend.wasm", "ui/index.html") if is_desk else ("backend.wasm",)
                )
                for req_name in required_payloads:
                    req_member = tf.getmember(req_name)
                    if not req_member.isfile() or req_member.size <= 0:
                        raise ValueError(f"invalid {req_name} entry")
        except (
            tarfile.TarError,
            KeyError,
            json.JSONDecodeError,
            UnicodeDecodeError,
            OSError,
            EOFError,
            ValueError,
            TypeError,
        ) as exc:
            outdated.append(f"{plugin_id}: unreadable archive ({exc})")
            continue
        if has_id != plugin_id:
            outdated.append(f"{plugin_id}: archive id {has_id!r}, expected {plugin_id!r}")
            continue
        if has != version:
            outdated.append(f"{plugin_id}: {has}, {version} in the source")
            continue
        # When the working tree matches `prebuilt.json`'s pinned inputs (e.g.
        # after `git pull`), also verify the local archive digest so same-
        # version fixes or re-signed packages are not silently reused.
        # Skip when BUILD_FROM_SOURCE is forced (local non-Docker builds).
        entry = None if _build_from_source_forced() else prebuilt_entries.get(plugin_id)
        if isinstance(entry, dict) and str(entry.get("version", "")).strip() == version:
            pinned_inputs = str(entry.get("inputsBlake3", "")).strip().lower()
            pinned_b3 = str(entry.get("blake3", "")).strip().lower()
            raw_out_b3 = entry.get("outputBlake3")
            pinned_out_b3: str | None = None
            out_b3_valid = True
            if raw_out_b3 is not None:
                cand = str(raw_out_b3).strip().lower()
                if HEX64_RE.fullmatch(cand):
                    pinned_out_b3 = cand
                else:
                    out_b3_valid = False
            if (
                out_b3_valid
                and HEX64_RE.fullmatch(pinned_inputs)
                and HEX64_RE.fullmatch(pinned_b3)
            ):
                try:
                    live_inputs = _compute_package_inputs_blake3(
                        root,
                        child,
                        is_desk=is_desk,
                        digests=digests,
                    )
                except Exception:
                    live_inputs = ""
                if live_inputs == pinned_inputs:
                    expected_b3 = pinned_out_b3 or pinned_b3
                    if _blake3_hex(raw_pkg) != expected_b3:
                        outdated.append(
                            f"{plugin_id}: content differs from prebuilt {version}"
                        )

    if out_dir.is_dir():
        for stale in sorted(out_dir.glob("*.fsba")):
            if stale.stem not in seen_ids:
                outdated.append(f"{stale.stem}: stale archive not in {plugins_dir.name}/")
    return outdated


def _repo_rel_container_path(path: Path, repo_root: Path, flag: str) -> tuple[Path, str]:
    resolved = path.resolve()
    try:
        rel = resolved.relative_to(repo_root)
    except ValueError as exc:
        raise RuntimeError(f"{flag} path {resolved} must live inside repository root {repo_root}") from exc
    return rel, ("/src" if rel == Path(".") else f"/src/{rel.as_posix()}")


def _run_build_in_docker(
    args: argparse.Namespace,
    *,
    is_desk: bool,
    is_store: bool = False,
) -> int:
    repo_root = Path(__file__).resolve().parent.parent
    # The container runs the build scripts and macros of every dependency as
    # root, and what a process was started with stays readable there
    # (`/proc/<pid>/environ`): the private key never goes in.
    if args.sign or (not is_store and args.write_signatures):
        build_cmd = (
            "`build-bundled --docker --emit-listings` / `build-desk --docker --emit-listings`"
            if is_store
            else "`--docker --emit-listings`"
        )
        raise RuntimeError(
            f"--docker never takes the signing key: build with {build_cmd}, sign on the "
            "host with `sign-listings`, then build with the committed SIGNATURE files"
            + (" (`build-store --signed`)" if is_store else "")
        )
    store_desk_dir: Path | None = None
    if is_store and not args.no_desk:
        if args.desk_dir is not None:
            candidate = args.desk_dir.resolve()
            if not candidate.is_dir():
                raise RuntimeError(f"--desk-dir does not exist or is not a directory: {candidate}")
            store_desk_dir = candidate
        elif args.plugins_dir.resolve() == (repo_root / "plugins").resolve():
            candidate = (repo_root / "monitor" / "apps").resolve()
            if candidate.is_dir():
                store_desk_dir = candidate
    needs_desk_ui = (is_desk and not args.skip_ui) or (is_store and store_desk_dir is not None and not args.skip_ui)
    if needs_desk_ui and args.offline and args.ui_builder_image == DEFAULT_UI_BUILDER_IMAGE:
        raise RuntimeError(
            "desk UI --docker --offline requires --skip-ui (with prebuilt target/ui) "
            "or a custom --ui-builder-image with a pre-seeded npm cache"
        )
    if is_desk and not args.skip_ui:
        only_names = _parse_only_names(getattr(args, "only", None))
        app_names = _select_package_names(
            args.plugins_dir.resolve(),
            only_app=args.app,
            only_names=only_names,
        )
        rc = _run_build_desk_ui_in_docker(
            repo_root,
            app_names,
            args.ui_builder_image,
            offline=args.offline,
            desk_dir=args.plugins_dir.resolve(),
        )
        if rc != 0:
            return rc
    elif is_store and store_desk_dir is not None and not args.skip_ui:
        app_names = _select_package_names(store_desk_dir)
        rc = _run_build_desk_ui_in_docker(
            repo_root,
            app_names,
            args.ui_builder_image,
            offline=args.offline,
            desk_dir=store_desk_dir,
        )
        if rc != 0:
            return rc
    toolchain = _read_pinned_toolchain(repo_root, args.toolchain)
    cmd_name = "build-desk" if is_desk else ("build-store" if is_store else "build-bundled")
    inner_args = [cmd_name, "--toolchain", toolchain]
    if is_desk:
        inner_args.append("--skip-ui")
        if args.app:
            inner_args.extend(["--app", args.app])
    if is_store:
        if store_desk_dir is not None:
            inner_args.append("--skip-ui")
        else:
            inner_args.append("--no-desk")
    if getattr(args, "only", None):
        inner_args.extend(["--only", args.only])
    if args.offline:
        inner_args.append("--offline")
    if is_store and args.signed:
        inner_args.append("--signed")
    if getattr(args, "write_prebuilt", False):
        inner_args.append("--write-prebuilt")
    if getattr(args, "prebuilt_url", None):
        inner_args.extend(["--prebuilt-url", args.prebuilt_url])
    if args.builder_image != DEFAULT_BUILDER_IMAGE:
        inner_args.extend(["--builder-image", args.builder_image])
    if (is_desk or is_store) and args.ui_builder_image != DEFAULT_UI_BUILDER_IMAGE:
        inner_args.extend(["--ui-builder-image", args.ui_builder_image])
    if not is_store:
        if args.no_signature:
            inner_args.append("--no-signature")
        if args.skip_verify_signature:
            inner_args.append("--skip-verify-signature")
    if args.key_id:
        inner_args.extend(["--key-id", args.key_id])
    chown_paths: list[str] = []
    if not is_store and args.emit_listings is not None:
        rel_emit, emit_path = _repo_rel_container_path(args.emit_listings, repo_root, "--emit-listings")
        inner_args.extend(["--emit-listings", emit_path])
        chown_paths.append(
            f"/src/{rel_emit.parent.as_posix()}"
            if rel_emit.parent != Path(".")
            else emit_path
        )
    rel_out, out_container_path = _repo_rel_container_path(args.out_dir, repo_root, "--out-dir")
    inner_args.extend(["--out-dir", out_container_path])
    if rel_out != Path("."):
        chown_paths.append(out_container_path)
    rel_plugins, plugins_container_path = _repo_rel_container_path(args.plugins_dir, repo_root, "--plugins-dir")
    inner_args.extend(["--plugins-dir", plugins_container_path])
    if getattr(args, "write_prebuilt", False) and rel_plugins != Path("."):
        chown_paths.append(plugins_container_path)
    if is_store and store_desk_dir is not None:
        rel_desk, desk_container_path = _repo_rel_container_path(store_desk_dir, repo_root, "--desk-dir")
        inner_args.extend(["--desk-dir", desk_container_path])
        if getattr(args, "write_prebuilt", False) and rel_desk != Path("."):
            chown_paths.append(desk_container_path)
    uid = os.getuid() if hasattr(os, "getuid") else 0
    gid = os.getgid() if hasattr(os, "getgid") else 0
    q_tc = shlex.quote(toolchain)
    parts: list[str] = []
    if args.offline:
        parts.append(
            "(command -v python3 >/dev/null && command -v openssl >/dev/null || { echo 'offline build requires python3 and openssl in image' >&2; exit 1; })"
        )
    else:
        parts.append(
            "sh -ceu "
            + shlex.quote(
                "(command -v python3 >/dev/null && command -v openssl >/dev/null || "
                "if command -v apk >/dev/null; then apk add --no-cache python3 openssl >/dev/null; "
                "else DEBIAN_FRONTEND=noninteractive apt-get update -qq && "
                "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends python3 openssl >/dev/null; fi) && "
                f"(rustup toolchain list | grep -Eq {shlex.quote('^' + re.escape(toolchain) + '(-|$| )')} || rustup toolchain install {q_tc} --profile minimal --no-self-update) && "
                f"(rustup target list --installed --toolchain {q_tc} | grep -q '^wasm32-wasip2$' || rustup target add --toolchain {q_tc} wasm32-wasip2)"
            )
        )
    parts.append(
        "CARGO_TARGET_DIR=/tmp/sb-plugin-target python3 scripts/plugin-dev.py "
        + " ".join(shlex.quote(a) for a in inner_args)
    )
    cache_mounts: list[str] = []
    for env_key, container_path in (
        ("SBM_DOCKER_CARGO_CACHE_DIR", "/usr/local/cargo/registry"),
        ("SBM_DOCKER_CARGO_GIT_CACHE_DIR", "/usr/local/cargo/git"),
        ("SBM_DOCKER_TARGET_CACHE_DIR", "/tmp/sb-plugin-target"),
    ):
        host_dir = os.environ.get(env_key, "").strip()
        if host_dir:
            Path(host_dir).mkdir(parents=True, exist_ok=True)
            cache_mounts.extend(["-v", f"{Path(host_dir).resolve()}:{container_path}"])
            chown_paths.append(container_path)
    inner_cmd = " && ".join(parts)
    if uid and chown_paths:
        quoted_chown = " ".join(shlex.quote(p) for p in chown_paths)
        trap_action = shlex.quote(
            f"chown -R {uid}:{gid} {quoted_chown} 2>/dev/null || true"
        )
        inner_cmd = f"trap {trap_action} EXIT INT TERM; {inner_cmd}"
    docker_cmd = [
        "docker",
        "run",
        "--rm",
        *(["--platform", DEFAULT_BUILDER_PLATFORM] if args.builder_image.endswith(f"@{DEFAULT_BUILDER_DIGEST}") else []),
        "-v",
        f"{repo_root}:/src",
        "-w",
        "/src",
        *cache_mounts,
        *_proxy_docker_args(args.offline),
    ]
    docker_env = _sanitized_build_env()
    docker_cmd.extend([args.builder_image, "sh", "-ceu", inner_cmd])
    print(f"[docker] running {cmd_name} in {args.builder_image}", flush=True)
    return subprocess.run(docker_cmd, env=docker_env).returncode


def _check_wasm_no_host_paths(
    wasm_bytes: bytes,
    plugin_id: str,
    *,
    toolchain: str | None = None,
) -> None:
    env = _sanitized_build_env()
    repo_root = Path(__file__).resolve().parent.parent
    home = Path.home().resolve()
    cargo_home = Path(env.get("CARGO_HOME", str(home / ".cargo"))).resolve()
    rustup_home = Path(env.get("RUSTUP_HOME", str(home / ".rustup"))).resolve()
    sysroot = _rustc_sysroot(toolchain, env)
    candidates: list[bytes] = [b"/.rustup/", b"/.cargo/"]
    # Skip exact placeholder destinations (`/src`, `/cargo`, `/rustup`, `/user`)
    # used by `--remap-path-prefix` when building inside the pinned container.
    for path, placeholder in (
        (repo_root, "/src"),
        (cargo_home, "/cargo"),
        (rustup_home, "/rustup"),
    ):
        if str(path).rstrip("/\\") != placeholder:
            candidates.append(str(path).encode("utf-8"))
    for stage_path in (REPRODUCIBLE_STAGE_ROOT, REPRODUCIBLE_STAGE_ROOT.resolve()):
        candidates.append(str(stage_path).encode("utf-8"))
    home_str = str(home).rstrip("/\\")
    if home_str not in ("/user", "/root"):
        candidates.append((home_str + "/").encode("utf-8"))
    if sysroot is not None and str(sysroot).rstrip("/\\") != "/rustc":
        candidates.append(str(sysroot).encode("utf-8"))
    hits = sorted({c.decode("utf-8", errors="replace") for c in candidates if len(c) > 2 and c in wasm_bytes})
    # For `/root/` and `/home/<name>/`, match toolchain/build subpaths because
    # LLVM merges adjacent Linux FHS literals (e.g. `"/home"` + `"/lib/"` -> `/home/lib/`,
    # `"/root"` + `"/run/"` -> `/root/run/`, `"/home/deploy"` + `"..."`).
    leak_subdirs = (
        rb"(?:\.cargo|\.rustup|\.local|\.cache|\.config|_work|actions-runner|fdroiddata|"
        rb"src|target|work|workspace|runner|build|proj|projects|dev|code|git|repos|repo|"
        rb"flutter_server_box)"
    )
    for pat in (
        rb"/Users/[^/\x00]+/",
        rb"/(?:root|home/[^/\x00]+)/" + leak_subdirs + rb"/",
        rb"[A-Za-z]:[\\/]Users[\\/][^\\/\x00]+[\\/]",
    ):
        m = re.search(pat, wasm_bytes)
        if m:
            hits.append(m.group(0).decode("utf-8", errors="replace"))
    if hits:
        raise RuntimeError(f"host path leaked into {plugin_id} backend.wasm: {sorted(set(hits))}")


_ALLOWED_SVG_TAGS = frozenset({
    "svg", "g", "defs", "symbol", "use", "title", "desc", "metadata",
    "path", "rect", "circle", "ellipse", "line", "polyline", "polygon",
    "text", "tspan", "textpath",
    "lineargradient", "radialgradient", "stop", "pattern", "clippath", "mask",
    "marker", "filter",
    "feblend", "fecolormatrix", "fecomponenttransfer", "fecomposite",
    "feconvolvematrix", "fediffuselighting", "fedisplacementmap", "fedistantlight",
    "fedropshadow", "feflood", "fefunca", "fefuncb", "fefuncg", "fefuncr",
    "fegaussianblur", "femerge", "femergenode", "femorphology", "feoffset",
    "fepointlight", "fespecularlighting", "fespotlight", "fetile", "feturbulence",
})
_DISALLOWED_SVG_ATTRS = frozenset({"src", "action", "formaction", "data", "ping"})


def _svg_local_name(tag: str) -> str:
    if "}" in tag:
        tag = tag.rsplit("}", 1)[1]
    if ":" in tag:
        tag = tag.rsplit(":", 1)[1]
    return tag.lower()


def _has_only_fragment_css_urls(val: str) -> bool:
    lower = val.lower()
    idx = 0
    while True:
        pos = lower.find("url(", idx)
        if pos == -1:
            return True
        end = lower.find(")", pos + 4)
        if end == -1:
            return False
        inner = lower[pos + 4 : end].strip().strip("'\"").strip()
        if not inner.startswith("#"):
            return False
        idx = end + 1


_MAX_RASTER_DIMENSION = 4096
_MAX_RASTER_PIXELS = 4 * 1024 * 1024


def _parse_raster_dimensions(ext: str, data: bytes) -> tuple[int, int] | None:
    if ext == ".png":
        if len(data) < 24 or not data.startswith(b"\x89PNG\r\n\x1a\n") or data[12:16] != b"IHDR":
            return None
        w, h = struct.unpack(">II", data[16:24])
        return (w, h)
    if ext == ".gif":
        if len(data) < 10 or not (data.startswith(b"GIF87a") or data.startswith(b"GIF89a")):
            return None
        w, h = struct.unpack("<HH", data[6:10])
        return (w, h)
    if ext == ".webp":
        if len(data) < 16 or not data.startswith(b"RIFF") or data[8:12] != b"WEBP":
            return None
        chunk = data[12:16]
        if chunk == b"VP8 ":
            if len(data) < 30 or data[23:26] != b"\x9d\x01\x2a":
                return None
            raw_w, raw_h = struct.unpack("<HH", data[26:30])
            return (raw_w & 0x3FFF, raw_h & 0x3FFF)
        if chunk == b"VP8L":
            if len(data) < 25 or data[20] != 0x2F:
                return None
            bits = struct.unpack("<I", data[21:25])[0]
            return ((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1)
        if chunk == b"VP8X":
            if len(data) < 30:
                return None
            w = 1 + (data[24] | (data[25] << 8) | (data[26] << 16))
            h = 1 + (data[27] | (data[28] << 8) | (data[29] << 16))
            return (w, h)
        return None
    if ext in (".jpg", ".jpeg"):
        if len(data) < 4 or data[0:2] != b"\xff\xd8" or data[2] != 0xFF:
            return None
        pos = 2
        n = len(data)
        while pos < n:
            if data[pos] != 0xFF:
                return None
            while pos < n and data[pos] == 0xFF:
                pos += 1
            if pos >= n:
                return None
            marker = data[pos]
            pos += 1
            if marker == 0x00:
                return None
            if marker in (0xD9, 0xDA):
                return None
            if marker == 0x01 or 0xD0 <= marker <= 0xD7:
                continue
            if pos + 2 > n:
                return None
            seg_len = struct.unpack(">H", data[pos : pos + 2])[0]
            if seg_len < 2 or pos + seg_len > n:
                return None
            if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                if seg_len < 7:
                    return None
                h, w = struct.unpack(">HH", data[pos + 3 : pos + 7])
                return (w, h)
            pos += seg_len
        return None
    return None


_MAX_SVG_FILTERS = 16
_MAX_SVG_FILTER_PRIMITIVES = 32
_MAX_SVG_FILTER_LAYERS = 64
_MAX_SVG_FILTER_NESTING = 1
_BUILTIN_SVG_FILTER_INPUTS = frozenset({
    "SourceGraphic",
    "SourceAlpha",
    "BackgroundImage",
    "BackgroundAlpha",
    "FillPaint",
    "StrokePaint",
})
_BINARY_FILTER_PRIMITIVES = frozenset({"feblend", "fecomposite", "fedisplacementmap"})
_COMPONENT_TRANSFER_CHILDREN = frozenset({"fefuncr", "fefuncg", "fefuncb", "fefunca"})
_LIGHTING_CHILDREN = frozenset({"fedistantlight", "fepointlight", "fespotlight"})
_FILTER_META_CHILDREN = frozenset({"title", "desc", "metadata"})


def _strict_filter_attrs(el: ET.Element) -> tuple[str | None, str | None, str | None] | None:
    in1: str | None = None
    in2: str | None = None
    result: str | None = None
    for k, v in el.attrib.items():
        has_ns = "}" in k
        local = k.split("}", 1)[1] if has_ns else k
        lower = local.lower()
        if lower not in ("in", "in2", "result"):
            continue
        if has_ns or local != lower:
            return None
        if not v or any(ch.isspace() for ch in v):
            return None
        if lower == "in":
            if in1 is not None:
                return None
            in1 = v
        elif lower == "in2":
            if in2 is not None:
                return None
            in2 = v
        else:
            if result is not None:
                return None
            result = v
    return (in1, in2, result)


def _svg_child_elements(el: ET.Element) -> list[ET.Element]:
    return [c for c in el if isinstance(c.tag, str)]


def _is_bounded_svg_filter(filter_el: ET.Element) -> bool:
    children = _svg_child_elements(filter_el)
    if len(children) > _MAX_SVG_FILTER_PRIMITIVES:
        return False
    declared_results: set[str] = set()
    parsed: list[tuple[ET.Element, str, tuple[str | None, str | None, str | None]]] = []
    for child in children:
        tag = _svg_local_name(child.tag)
        if tag in _FILTER_META_CHILDREN:
            if _svg_child_elements(child):
                return False
            continue
        if not tag.startswith("fe"):
            return False
        attrs = _strict_filter_attrs(child)
        if attrs is None:
            return False
        res = attrs[2]
        if res is not None:
            if res in declared_results:
                return False
            declared_results.add(res)
        parsed.append((child, tag, attrs))

    counts: dict[str, int] = {}
    prev_count = 1
    total_layers = 0

    def resolve_input(ref: str | None) -> int | None:
        if ref is None:
            return prev_count
        if ref in counts:
            return counts[ref]
        if ref in _BUILTIN_SVG_FILTER_INPUTS:
            return 1
        return None

    for child, tag, (in1_ref, in2_ref, res) in parsed:
        sub_elements = _svg_child_elements(child)
        if tag == "femerge":
            if len(sub_elements) > _MAX_SVG_FILTER_LAYERS:
                return False
            if not sub_elements:
                layer_count = 1
            else:
                total = 0
                for mnode in sub_elements:
                    if _svg_local_name(mnode.tag) != "femergenode" or _svg_child_elements(mnode):
                        return False
                    m_attrs = _strict_filter_attrs(mnode)
                    if m_attrs is None:
                        return False
                    c = resolve_input(m_attrs[0])
                    if c is None:
                        return False
                    total += c
                    if total > _MAX_SVG_FILTER_LAYERS:
                        return False
                layer_count = total
        else:
            if tag == "fecomponenttransfer":
                for sub in sub_elements:
                    if _svg_local_name(sub.tag) not in _COMPONENT_TRANSFER_CHILDREN or _svg_child_elements(sub):
                        return False
            elif tag in ("fediffuselighting", "fespecularlighting"):
                for sub in sub_elements:
                    if _svg_local_name(sub.tag) not in _LIGHTING_CHILDREN or _svg_child_elements(sub):
                        return False
            elif sub_elements:
                return False
            in1 = resolve_input(in1_ref)
            if in1 is None:
                return False
            if tag in _BINARY_FILTER_PRIMITIVES or in2_ref is not None:
                in2 = resolve_input(in2_ref)
                if in2 is None:
                    return False
                layer_count = in1 + in2
            else:
                layer_count = in1
            if layer_count > _MAX_SVG_FILTER_LAYERS:
                return False
        total_layers += layer_count
        if total_layers > _MAX_SVG_FILTER_LAYERS:
            return False
        prev_count = layer_count
        if res is not None:
            counts[res] = layer_count
    return True


def _validate_icon_bytes(plugin_id: str, norm_icon: str, ext: str, data: bytes) -> None:
    if ext in (".png", ".webp", ".jpg", ".jpeg", ".gif"):
        dims = _parse_raster_dimensions(ext, data)
        if dims is None:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` has invalid or truncated {ext} header")
        w, h = dims
        if w <= 0 or h <= 0 or w > _MAX_RASTER_DIMENSION or h > _MAX_RASTER_DIMENSION or w * h > _MAX_RASTER_PIXELS:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` dimensions {w}x{h} exceed allowed bounds")
    elif ext == ".svg":
        if b"\x00" in data:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains NUL byte")
        try:
            text = data.decode("utf-8").lstrip("\ufeff").strip()
        except UnicodeDecodeError as e:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` is not valid UTF-8: {e}") from e
        lower_raw = text.lower()
        if "<!doctype" in lower_raw or "<!entity" in lower_raw or "<?xml-stylesheet" in lower_raw:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains disallowed DTD/PI")
        if re.search(r"<\?(?!xml[\s?])", lower_raw):
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains disallowed processing instruction")
        class _SvgTreeBuilder(ET.TreeBuilder):
            def __init__(self) -> None:
                super().__init__(insert_comments=True)
                self._depth = 0
                self.outside_comments = 0

            def start(self, tag: str, attrs: dict[str, str]) -> ET.Element:
                self._depth += 1
                return super().start(tag, attrs)

            def end(self, tag: str) -> ET.Element:
                self._depth -= 1
                return super().end(tag)

            def comment(self, data: str) -> ET.Element:
                if self._depth == 0:
                    self.outside_comments += 1
                return super().comment(data)

        builder = _SvgTreeBuilder()
        try:
            # DTD, entities, and processing instructions are rejected above.
            root = ET.fromstring(text, parser=ET.XMLParser(target=builder))  # noqa: S314
        except ET.ParseError as e:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` invalid SVG XML: {e}") from e
        if not isinstance(root.tag, str) or _svg_local_name(root.tag) != "svg":
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` root element must be <svg>")
        # Start at 1 for the XML Document node plus any top-level comments outside <svg>
        # so the count matches roxmltree/DOMParser/package:xml.
        count = 1 + builder.outside_comments
        if count > 4096:
            raise RuntimeError(f"{plugin_id}: `{norm_icon}` exceeds max SVG node count")
        filter_count = 0
        stack: list[tuple[ET.Element, int, bool]] = [(root, 0, False)]
        while stack:
            el, filter_attr_depth, in_filter = stack.pop()
            count += 1
            is_comment = el.tag is ET.Comment
            if not is_comment and el.text:
                count += 1
            if el is not root and el.tail:
                count += 1
            if count > 4096:
                raise RuntimeError(f"{plugin_id}: `{norm_icon}` exceeds max SVG node count")
            if is_comment:
                continue
            if not isinstance(el.tag, str):
                raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains unsupported XML node")
            tag = _svg_local_name(el.tag)
            if tag not in _ALLOWED_SVG_TAGS:
                raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains disallowed SVG element <{tag}>")
            next_depth = filter_attr_depth
            next_in_filter = in_filter
            if tag == "filter":
                if in_filter:
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains nested <filter>")
                filter_count += 1
                if filter_count > _MAX_SVG_FILTERS or not _is_bounded_svg_filter(el):
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` exceeds SVG filter layer budget")
                next_in_filter = True
            elif tag.startswith("fe") and not in_filter:
                raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains <{tag}> outside <filter>")
            applies_filter = False
            for k, v in el.attrib.items():
                name = _svg_local_name(k)
                if name.startswith("on") or name in _DISALLOWED_SVG_ATTRS:
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains disallowed SVG attribute `{name}`")
                compact = re.sub(r"[\x00-\x20\x7f]+", "", v).lower()
                if "javascript:" in compact or "vbscript:" in compact or "data:" in compact:
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains forbidden URI scheme")
                if name == "filter" and compact and compact != "none":
                    applies_filter = True
                if name == "href" and v.strip() and not v.strip().startswith("#"):
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains external href")
                if name == "style":
                    if "\\" in v or "@import" in compact or "expression(" in compact or not _has_only_fragment_css_urls(v):
                        raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains disallowed CSS in style")
                    if "filter:" in compact:
                        applies_filter = True
                elif "\\" in v and "(" in compact:
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains escaped CSS function")
                elif "url(" in compact and not _has_only_fragment_css_urls(v):
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` contains external CSS url()")
            if applies_filter:
                next_depth += 1
                if next_depth > _MAX_SVG_FILTER_NESTING:
                    raise RuntimeError(f"{plugin_id}: `{norm_icon}` nests filtered elements")
            for child in el:
                stack.append((child, next_depth, next_in_filter))


def _collect_package_files(
    plugin_dir: Path,
    *,
    include_signature: bool = True,
    force_repo_license: bool = False,
    ui_dir: Path | None = None,
) -> dict[str, bytes]:
    root = plugin_dir.resolve()
    manifest = root / "manifest.json"
    if not manifest.is_file():
        raise RuntimeError(f"missing manifest.json in {root}")

    files: dict[str, bytes] = {}
    rels = ("manifest.json", "backend.wasm", "LICENSE", "SIGNATURE") if include_signature else ("manifest.json", "backend.wasm", "LICENSE")
    for rel in rels:
        p = root / rel
        if p.exists() or p.is_symlink():
            _safe_regular_file(p, root)
            if p.is_file():
                files[rel] = p.read_bytes()
    if "LICENSE" not in files and ("SIGNATURE" not in files or force_repo_license):
        repo_root = Path(__file__).resolve().parent.parent
        repo_license = repo_root / "LICENSE"
        if (
            root.is_relative_to(repo_root)
            and repo_license.is_file()
            and not repo_license.is_symlink()
        ):
            files["LICENSE"] = repo_license.read_bytes()
    resolved_ui = ui_dir if ui_dir is not None else (root / "ui")
    if resolved_ui.is_symlink():
        raise RuntimeError(f"refused symlinked ui/ directory: {resolved_ui}")
    if resolved_ui.is_dir():
        ui_root = resolved_ui.resolve()
        if ui_dir is None and not ui_root.is_relative_to(root):
            raise RuntimeError(f"ui directory escapes plugin root: {resolved_ui}")
        for file in sorted(ui_root.rglob("*")):
            if file.is_symlink():
                raise RuntimeError(f"refused symlink in ui/: {file}")
            if file.is_file():
                _safe_regular_file(file, ui_root)
                rel_parts = file.relative_to(ui_root).parts
                if any(part.startswith(".") for part in rel_parts):
                    continue
                arc = "ui/" + file.relative_to(ui_root).as_posix()
                files[arc] = file.read_bytes()
    elif ui_dir is not None:
        raise RuntimeError(f"missing built ui directory: {resolved_ui}")
    assets_dir = root / "assets"
    if assets_dir.is_symlink():
        raise RuntimeError(f"refused symlinked assets/ directory: {assets_dir}")
    if assets_dir.is_dir():
        assets_root = assets_dir.resolve()
        if not assets_root.is_relative_to(root):
            raise RuntimeError(f"assets directory escapes plugin root: {assets_dir}")
        for file in sorted(assets_root.rglob("*")):
            if file.is_symlink():
                raise RuntimeError(f"refused symlink in assets/: {file}")
            if file.is_file():
                _safe_regular_file(file, assets_root)
                rel_parts = file.relative_to(assets_root).parts
                if any(part.startswith(".") for part in rel_parts):
                    continue
                arc = "assets/" + file.relative_to(assets_root).as_posix()
                if not re.fullmatch(r"[A-Za-z0-9._/-]{1,200}", arc) or any(
                    seg in ("", ".", "..") or seg.startswith(".") for seg in arc.split("/")
                ):
                    raise RuntimeError(f"unsafe asset entry path `{arc}` in {assets_dir}")
                files[arc] = file.read_bytes()
    return files


def pack_fsba(
    plugin_dir: Path,
    *,
    signing_key_der: bytes | None = None,
    key_id: str = DEFAULT_SIGNING_KEY_ID,
    publisher_key_der: bytes | None = None,
    files: dict[str, bytes] | None = None,
) -> bytes:
    if files is None:
        files = _collect_package_files(
            plugin_dir,
            include_signature=True,
            force_repo_license=signing_key_der is not None,
        )
    else:
        files = dict(files)

    if signing_key_der is not None:
        files["SIGNATURE"] = _sign_package_files(files, signing_key_der, key_id=key_id)
    elif publisher_key_der is not None:
        files["SIGNATURE"] = _sign_as_publisher(files, publisher_key_der)

    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, compresslevel=9, mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.PAX_FORMAT) as tf:
            for arc in sorted(files):
                data = files[arc]
                ti = tarfile.TarInfo(arc)
                ti.size = len(data)
                _normalize_tarinfo(ti)
                tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def _validate_header_value(name: str, value: str) -> None:
    if "\r" in value or "\n" in value:
        raise ValueError(f"invalid CR/LF in {name}")


def push_reload(base_url: str, token: str, fsba: bytes) -> dict:
    _validate_header_value("token", token)
    url = base_url.rstrip("/") + "/reload"
    req = urllib.request.Request(
        url,
        data=fsba,
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/gzip",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"HTTP {e.code}: {detail}") from None


class _BufferedSocket:
    def __init__(self, sock: socket.socket, initial: bytes = b"") -> None:
        self._sock = sock
        self._buf = bytearray(initial)

    def recv_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self._sock.recv(max(4096, n - len(self._buf)))
            if not chunk:
                raise EOFError("websocket closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out


def _send_ws_frame(sock: socket.socket, opcode: int, payload: bytes = b"") -> None:
    mask = secrets.token_bytes(4)
    header = bytearray([0x80 | opcode])
    length = len(payload)
    if length < 126:
        header.append(0x80 | length)
    elif length < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", length))
    header.extend(mask)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + masked)


def _print_log_text(text: str) -> None:
    try:
        evt = json.loads(text)
        lvl = str(evt.get("level", "info")).upper()
        pid = evt.get("pluginId", "?")
        msg = evt.get("message", "")
        print(f"[{lvl}] [{pid}] {msg}", flush=True)
    except json.JSONDecodeError:
        print(f"[LOG] {text}", flush=True)


def stream_logs_loop(base_url: str, token: str, stop_event: threading.Event) -> None:
    _validate_header_value("token", token)
    parsed = urllib.parse.urlparse(base_url)
    scheme = parsed.scheme.lower()
    use_tls = scheme in ("https", "wss")
    host = parsed.hostname or "127.0.0.1"
    _validate_header_value("host", host)
    port = parsed.port or (443 if use_tls else 80)
    prefix = parsed.path.rstrip("/")
    ws_path = f"{prefix}/logs"
    _validate_header_value("path", ws_path)

    while not stop_event.is_set():
        sock: socket.socket | None = None
        try:
            raw_sock = socket.create_connection((host, port), timeout=5)
            if use_tls:
                ctx = ssl.create_default_context()
                sock = ctx.wrap_socket(raw_sock, server_hostname=host)
            else:
                sock = raw_sock
            sock.settimeout(30)

            key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
            handshake = (
                f"GET {ws_path} HTTP/1.1\r\n"
                f"Host: {host}:{port}\r\n"
                f"Upgrade: websocket\r\n"
                f"Connection: Upgrade\r\n"
                f"Sec-WebSocket-Key: {key}\r\n"
                f"Sec-WebSocket-Version: 13\r\n"
                f"Authorization: Bearer {token}\r\n\r\n"
            )
            sock.sendall(handshake.encode("ascii"))

            raw = bytearray()
            while b"\r\n\r\n" not in raw:
                chunk = sock.recv(1024)
                if not chunk:
                    raise EOFError("handshake closed")
                raw.extend(chunk)
                if len(raw) > MAX_HANDSHAKE_BYTES:
                    raise RuntimeError("handshake headers exceed limit")

            sep = raw.index(b"\r\n\r\n")
            head = bytes(raw[:sep]).decode("latin1")
            rest = bytes(raw[sep + 4 :])
            lines = head.splitlines()
            if not lines or " 101 " not in lines[0]:
                raise RuntimeError(f"WS upgrade rejected: {lines[0] if lines else 'empty'}")

            headers: dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            expected_accept = base64.b64encode(
                hashlib.sha1((key + WS_GUID).encode("ascii")).digest()
            ).decode("ascii")
            if headers.get("sec-websocket-accept") != expected_accept:
                raise RuntimeError("invalid Sec-WebSocket-Accept")

            reader = _BufferedSocket(sock, rest)
            fragments = bytearray()
            in_text_msg = False
            print("[logs] connected", flush=True)

            while not stop_event.is_set():
                try:
                    b0, b1 = reader.recv_exact(2)
                except TimeoutError:
                    continue
                fin = (b0 & 0x80) != 0
                opcode = b0 & 0x0F
                masked = (b1 & 0x80) != 0
                length = b1 & 0x7F
                if length == 126:
                    length = struct.unpack("!H", reader.recv_exact(2))[0]
                elif length == 127:
                    length = struct.unpack("!Q", reader.recv_exact(8))[0]
                if length > MAX_WS_MESSAGE_BYTES:
                    raise RuntimeError(f"WS frame too large: {length}")
                mask_key = reader.recv_exact(4) if masked else b""
                payload = reader.recv_exact(length)
                if masked:
                    payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))

                if opcode == 0x8:  # close
                    try:
                        _send_ws_frame(sock, 0x8, payload[:2])
                    except OSError:
                        pass
                    break
                if opcode == 0x9:  # ping
                    _send_ws_frame(sock, 0xA, payload)
                    continue
                if opcode == 0xA:  # pong
                    continue
                if opcode == 0x1:  # text start
                    if fin:
                        _print_log_text(payload.decode("utf-8", errors="replace"))
                    else:
                        fragments = bytearray(payload)
                        in_text_msg = True
                elif opcode == 0x0 and in_text_msg:  # continuation
                    if len(fragments) + len(payload) > MAX_WS_MESSAGE_BYTES:
                        raise RuntimeError("fragmented WS message exceeds limit")
                    fragments.extend(payload)
                    if fin:
                        _print_log_text(fragments.decode("utf-8", errors="replace"))
                        fragments.clear()
                        in_text_msg = False
        except Exception as e:
            if not stop_event.is_set():
                print(f"[logs] disconnected ({e}); retrying in 2s...", flush=True)
                stop_event.wait(2.0)
        finally:
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass


def snapshot_mtimes(plugin_dir: Path, watch_src: bool) -> dict[str, int]:
    out: dict[str, int] = {}
    # In --build mode, `backend.wasm` is generated by `build_wasm`; watching it
    # would re-trigger an infinite rebuild/push loop after every build.
    roots = [plugin_dir / "manifest.json", plugin_dir / "ui", plugin_dir / "assets"]
    if watch_src:
        roots.extend([
            plugin_dir / "src",
            plugin_dir / "wit",
            plugin_dir / "Cargo.toml",
            plugin_dir / "l10n.toml",
        ])
    else:
        roots.append(plugin_dir / "backend.wasm")
    for root in roots:
        if root.is_file() and not root.is_symlink():
            out[str(root)] = root.stat().st_mtime_ns
        elif root.is_dir() and not root.is_symlink():
            for p in root.rglob("*"):
                if p.is_file() and not p.is_symlink():
                    out[str(p)] = p.stat().st_mtime_ns
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="ServerBox plugin dev CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_init = sub.add_parser(
        "init",
        help="Scaffold a standalone third-party ServerBox Wasm plugin project",
    )
    p_init.add_argument("dir", type=Path)
    p_init.add_argument("--publisher", required=True, help="Publisher namespace (not `serverbox`)")
    p_init.add_argument("--name", required=True, help="Plugin short name")
    p_init.add_argument("--title", default=None, help="Display title")
    p_init.add_argument("--sdk-rev", default=None, help="Optional git rev/tag to pin sbm_plugin_sdk")
    p_init.add_argument("--force", action="store_true", help="Allow scaffolding into a non-empty dir")

    p_pack = sub.add_parser("pack", help="Package plugin directory into .fsba")
    p_pack.add_argument("dir", type=Path)
    p_pack.add_argument("-o", "--output", type=Path, required=True)
    p_pack.add_argument("--build", action="store_true", help="Run cargo build first")
    p_pack.add_argument("--sign", action="store_true", help="Sign with first-party ML-DSA-87 key")
    p_pack.add_argument("--key-id", default=DEFAULT_SIGNING_KEY_ID, help="Signing key id")
    p_pack.add_argument("--publisher-key", type=Path, help="Sign with a publisher's own key (see `keygen`)")

    p_revoke = sub.add_parser("sign-revocations", help="Sign the catalog's list of withdrawn packages (first-party key)")
    p_revoke.add_argument("entries", type=Path, help="JSON list of {id?, publisherKey?, versions?, reason}")
    p_revoke.add_argument("-o", "--output", type=Path, required=True, help="e.g. plugins/revocations.json")
    p_revoke.add_argument("--key-id", default=DEFAULT_SIGNING_KEY_ID, help="Signing key id")

    p_keygen = sub.add_parser("keygen", help="Make a publisher's own ML-DSA-87 signing key")
    p_keygen.add_argument("-o", "--output", type=Path, required=True)

    p_check = sub.add_parser(
        "check-bundled",
        help="Say which packages an app or Monitor built here would lack, or have in an old version",
    )
    p_check.add_argument("--desk", action="store_true", help="The Monitor's desk apps instead of the app's plugins")

    p_verify_sums = sub.add_parser("verify-sums", help="Verify a BLAKE3SUMS file")
    p_verify_sums.add_argument("sums_file", type=Path, help="Path to BLAKE3SUMS")

    repo_root = Path(__file__).resolve().parent.parent
    for sub_name, sub_help, default_plugins, default_out in (
        (
            "build-bundled",
            "Build and pack all first-party plugins under plugins/ into assets/plugins/*.fsba",
            repo_root / "plugins",
            repo_root / "assets" / "plugins",
        ),
        (
            "build-desk",
            "Build and pack first-party Monitor desk apps under monitor/apps/ into store/desk/*.fsba",
            repo_root / "monitor" / "apps",
            repo_root / "store" / "desk",
        ),
        (
            "build-store",
            "Build, optionally sign, and generate index.json + BLAKE3SUMS + <id>-<version>.fsba for online distribution",
            repo_root / "plugins",
            repo_root / "dist" / "plugins",
        ),
    ):
        sp = sub.add_parser(sub_name, help=sub_help)
        sp.add_argument("--plugins-dir", type=Path, default=default_plugins)
        sp.add_argument("--out-dir", type=Path, default=default_out)
        sp.add_argument(
            "--offline",
            action="store_true",
            help="Pass --offline to cargo/npm build (for air-gapped / F-Droid builds)",
        )
        sp.add_argument(
            "--toolchain",
            default=None,
            help="Optional rustup toolchain to run cargo with",
        )
        sp.add_argument(
            "--sign",
            action="store_true",
            help="Sign packages with first-party ML-DSA-87 key (SBM_APP_SIGNING_KEY or 1Password)",
        )
        sp.add_argument(
            "--key-id",
            default=DEFAULT_SIGNING_KEY_ID,
            help="Signing key id written into SIGNATURE",
        )
        sp.add_argument(
            "--docker",
            action="store_true",
            help=f"Run {sub_name} inside the pinned reproducible Linux container",
        )
        sp.add_argument(
            "--builder-image",
            default=DEFAULT_BUILDER_IMAGE,
            help="Pinned Docker Rust image digest used with --docker",
        )
        sp.add_argument(
            "--write-prebuilt",
            action="store_true",
            help="Update <dir>/prebuilt.json with BLAKE3 archive and input hashes",
        )
        sp.add_argument(
            "--prebuilt-url",
            default=None,
            help="Override baseUrl for prebuilt fetch or --write-prebuilt",
        )
        if sub_name in ("build-bundled", "build-desk"):
            sp.add_argument(
                "--prebuilt",
                action="store_true",
                help="Fetch verified prebuilt .fsba matching prebuilt.json before falling back to source build",
            )
            sp.add_argument(
                "--prebuilt-only",
                action="store_true",
                help="Fetch verified prebuilt .fsba only; exit non-zero on any miss without building",
            )
            sp.add_argument(
                "--only",
                default=None,
                help="Comma-separated package directory names to process",
            )
            sp.add_argument(
                "--write-signatures",
                action="store_true",
                help="Write <package_dir>/SIGNATURE files when signing",
            )
            sp.add_argument(
                "--emit-listings",
                type=Path,
                default=None,
                help="Write canonical SHA-256 package digests to JSON for offline signing",
            )
            sp.add_argument(
                "--no-signature",
                action="store_true",
                help="Omit SIGNATURE from produced .fsba archives (unsigned dev builds)",
            )
            sp.add_argument(
                "--skip-verify-signature",
                action="store_true",
                help="Skip verifying committed SIGNATURE files against sign.rs",
            )
        if sub_name == "build-desk":
            sp.add_argument(
                "--app",
                default=None,
                help="Build only a single desk app directory under monitor/apps/",
            )
        if sub_name in ("build-desk", "build-store"):
            sp.add_argument(
                "--skip-ui",
                action="store_true",
                help="Pack existing monitor/apps/<name>/target/ui instead of running Vite",
            )
            sp.add_argument(
                "--ui-builder-image",
                default=DEFAULT_UI_BUILDER_IMAGE,
                help="Pinned Docker Node image digest used to build desk app UIs",
            )
        if sub_name == "build-store":
            sp.add_argument(
                "--signed",
                action="store_true",
                help="Fail unless every package has a committed SIGNATURE by --key-id that holds; signs nothing",
            )
            sp.add_argument(
                "--desk-dir",
                type=Path,
                default=None,
                help="Monitor desk apps directory to include in store output (default: monitor/apps when using default --plugins-dir)",
            )
            sp.add_argument(
                "--no-desk",
                action="store_true",
                help="Exclude Monitor desk apps from build-store output",
            )

    p_sign = sub.add_parser(
        "sign-listings",
        help="Sign canonical package digests emitted by build-bundled/build-desk --emit-listings",
    )
    p_sign.add_argument("listings", type=Path, nargs="+")
    p_sign.add_argument(
        "--plugins-dir",
        type=Path,
        default=repo_root / "plugins",
    )
    p_sign.add_argument("--key-id", default=DEFAULT_SIGNING_KEY_ID)

    for name in ("push", "watch", "dev"):
        sp = sub.add_parser(name, help=f"{name.title()} plugin hot reload")
        sp.add_argument("dir", type=Path)
        sp.add_argument("--url", required=True, help="Dev server base URL, e.g. http://192.168.1.5:12345")
        sp.add_argument(
            "--token",
            default=None,
            help="Ephemeral Bearer token shown in ServerBox (prefer SBM_DEV_TOKEN env or --token-stdin)",
        )
        sp.add_argument(
            "--token-stdin",
            action="store_true",
            help="Read the ephemeral Bearer token from stdin instead of argv",
        )
        if name != "dev":
            sp.add_argument("--build", action="store_true", help="Build wasm32-wasip2 before pushing")
        if name in ("watch", "dev"):
            sp.add_argument("--no-logs", action="store_true", help="Do not stream WebSocket logs")

    args = parser.parse_args()

    if args.cmd == "sign-revocations":
        return cmd_sign_revocations(args)

    if args.cmd == "keygen":
        return cmd_keygen(args)

    if args.cmd == "check-bundled":
        source, built, build = (
            ("monitor/apps", "store/desk", "build-desk") if args.desk else ("plugins", "assets/plugins", "build-bundled")
        )
        outdated = _outdated_packages(
            repo_root / source,
            repo_root / built,
            is_desk=args.desk,
            repo_root=repo_root,
        )
        if not outdated:
            return 0
        print(f"{built}/ is not what {source}/ is now:", file=sys.stderr)
        for line in outdated:
            print(f"  {line}", file=sys.stderr)
        print(f"Bring it up to date with: python3 scripts/plugin-dev.py {build} --prebuilt --docker", file=sys.stderr)
        return 1

    if args.cmd == "verify-sums":
        count = _verify_blake3sums_file(args.sums_file)
        print(f"[verify-sums] verified {count} BLAKE3 entries in {args.sums_file}")
        return 0

    if args.cmd == "init":
        publisher = args.publisher.strip()
        name = args.name.strip()
        if publisher == "serverbox":
            raise RuntimeError("publisher `serverbox` is reserved for first-party signed plugins")
        plugin_id = f"{publisher}.{name}"
        if not PLUGIN_ID_RE.match(plugin_id):
            raise RuntimeError(f"invalid plugin id {plugin_id!r}")
        title = (args.title or name.replace("_", " ").title()).strip()
        target = args.dir.resolve()
        if target.exists() and any(target.iterdir()) and not args.force:
            raise RuntimeError(f"target directory {target} is not empty (pass --force to overwrite)")
        (target / "src").mkdir(parents=True, exist_ok=True)
        (target / "wit").mkdir(parents=True, exist_ok=True)
        (target / ".github" / "workflows").mkdir(parents=True, exist_ok=True)
        repo_wit = Path(__file__).resolve().parent.parent / "crates" / "sbm_app_runtime" / "wit" / "app.wit"
        if repo_wit.is_file():
            deps_dir = target / "wit" / "deps" / "sbm-app"
            deps_dir.mkdir(parents=True, exist_ok=True)
            (deps_dir / "app.wit").write_bytes(repo_wit.read_bytes())
        crate_name = f"{publisher}-{name}".replace("_", "-")
        wit_pub = publisher.replace("_", "-")
        wit_name = name.replace("_", "-")
        # TODO: switch default to a release tag once `plugin-system` merges to `main`.
        sdk_dep = (
            f'{{ git = "https://github.com/lollipopkit/ServerBox", rev = {json.dumps(args.sdk_rev)}, package = "sbm_plugin_sdk" }}'
            if args.sdk_rev
            else '{ git = "https://github.com/lollipopkit/ServerBox", branch = "main", package = "sbm_plugin_sdk" }'
        )
        title_lit = json.dumps(title, ensure_ascii=False)
        hello_en = json.dumps(f"Hello from {plugin_id}", ensure_ascii=False)
        hello_zh = json.dumps(f"来自 {plugin_id}", ensure_ascii=False)
        hello_tw = json.dumps(f"來自 {plugin_id}", ensure_ascii=False)
        (target / "manifest.json").write_text(
            json.dumps(
                {
                    "publisher": publisher,
                    "name": name,
                    "version": "0.1.0",
                    "api": 2,
                    "kind": "wasm",
                    "title": {"en": title},
                    "description": {"en": f"{title} plugin for ServerBox."},
                    "glyph": "extension",
                    "tone": "sky",
                    "permissions": [],
                    "os": [],
                    "hosts": ["app", "monitor"],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        (target / "Cargo.toml").write_text(
            f"""[package]
name = "{crate_name}"
version = "0.1.0"
edition = "2024"

[workspace]

[lib]
crate-type = ["cdylib", "rlib"]

[dependencies]
sbm_plugin_sdk = {sdk_dep}
serde_json = "1"

[target.'cfg(target_arch = "wasm32")'.dependencies]
wit-bindgen = {{ version = "0.63", default-features = false, features = ["macros", "realloc"] }}

[profile.release]
opt-level = "s"
lto = true
strip = true
codegen-units = 1
panic = "abort"

[profile.release.build-override]
strip = false
""",
            encoding="utf-8",
        )
        (target / "wit" / "plugin.wit").write_text(
            f"""package {wit_pub}:{wit_name}@0.1.0;

world plugin {{
  include sbm:app/imports@0.1.0;
  export sbm:app/ui@0.1.0;
}}
""",
            encoding="utf-8",
        )
        (target / "src" / "lib.rs").write_text(
            f"""use sbm_plugin_sdk::{{UiActionResult, UiNode, UiSpec, i18n::{{Lang, pick_zh_tw}}}};

#[cfg(target_arch = "wasm32")]
mod bindings {{
    wit_bindgen::generate!({{
        world: "plugin",
        path: ["wit"],
        generate_all,
    }});
}}

fn build_spec(lang: Lang) -> UiSpec {{
    UiSpec::new(UiNode::card(
        Some(pick_zh_tw(lang, {title_lit}, {title_lit}, {title_lit})),
        vec![UiNode::text(pick_zh_tw(lang, {hello_en}, {hello_zh}, {hello_tw})).build()],
    ))
}}

#[cfg(target_arch = "wasm32")]
struct Plugin;

#[cfg(target_arch = "wasm32")]
impl bindings::exports::sbm::app::ui::Guest for Plugin {{
    fn spec() -> Result<String, bindings::sbm::app::types::Error> {{
        let lang = Lang::from_tag(&bindings::sbm::app::host::locale());
        build_spec(lang)
            .to_json()
            .map_err(|e| bindings::sbm::app::types::Error::Internal(e.to_string()))
    }}

    fn action(_action_id: String, _payload: String) -> Result<String, bindings::sbm::app::types::Error> {{
        UiActionResult::new()
            .to_json()
            .map_err(|e| bindings::sbm::app::types::Error::Internal(e.to_string()))
    }}

    fn card() -> Result<String, bindings::sbm::app::types::Error> {{
        serde_json::to_string(&UiNode::hidden())
            .map_err(|e| bindings::sbm::app::types::Error::Internal(e.to_string()))
    }}
}}

#[cfg(target_arch = "wasm32")]
bindings::export!(Plugin with_types_in bindings);
""",
            encoding="utf-8",
        )
        (target / "README.md").write_text(
            f"""# {title} (`{plugin_id}`)

Standalone ServerBox Wasm Component plugin.

## Development

1. Copy `crates/sbm_app_runtime/wit/app.wit` into `wit/deps/sbm-app/app.wit` (or point `wit/plugin.wit` at your checkout).
2. Enable Developer Hot-Reload inside ServerBox -> Plugins.
3. Run:

```sh
python3 path/to/scripts/plugin-dev.py dev . --url http://<host>:<port> --token <token>
```
""",
            encoding="utf-8",
        )
        (target / ".github" / "workflows" / "plugin.yml").write_text(
            """name: Build plugin

on: [push, pull_request]

jobs:
  build:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7
      - uses: dtolnay/rust-toolchain@stable
        with:
          targets: wasm32-wasip2
      - run: cargo build --release --target wasm32-wasip2
""",
            encoding="utf-8",
        )
        print(f"[init] scaffolded {plugin_id} in {target}")
        return 0

    if args.cmd == "sign-listings":
        allowed_bases = {
            "plugins": (repo_root / "plugins").resolve(),
            "monitor/apps": (repo_root / "monitor" / "apps").resolve(),
        }
        default_plugins_dir = args.plugins_dir.resolve()
        if default_plugins_dir not in allowed_bases.values():
            raise RuntimeError(
                f"--plugins-dir must be one of {[str(p) for p in allowed_bases.values()]}, got {default_plugins_dir}"
            )
        signing_key_der = _load_signing_key_der()
        os.environ.pop("SBM_APP_SIGNING_KEY", None)
        for listing_path in args.listings:
            listings = json.loads(listing_path.read_text(encoding="utf-8"))
            if not isinstance(listings, list):
                raise RuntimeError(f"{listing_path}: expected JSON array of listings")
            for item in listings:
                if not isinstance(item, dict):
                    raise RuntimeError(f"{listing_path}: expected object entry, got {type(item).__name__}")
                item_id = item.get("id")
                if not isinstance(item_id, str) or not PLUGIN_ID_RE.match(item_id):
                    raise RuntimeError(f"{listing_path}: invalid listing id {item_id!r}")
                base_name = item.get("base")
                if base_name is None:
                    base_dir = default_plugins_dir
                elif isinstance(base_name, str) and base_name in allowed_bases:
                    base_dir = allowed_bases[base_name]
                else:
                    raise RuntimeError(f"disallowed listing base: {base_name!r}")
                rel_dir = item.get("dir")
                if (
                    not isinstance(rel_dir, str)
                    or not rel_dir
                    or rel_dir in (".", "..")
                    or "/" in rel_dir
                    or "\\" in rel_dir
                ):
                    raise RuntimeError(f"invalid listing dir: {rel_dir!r}")
                raw_plugin_dir = base_dir / rel_dir
                if raw_plugin_dir.is_symlink() or not raw_plugin_dir.is_dir():
                    raise RuntimeError(f"refused non-directory or symlink listing dir: {raw_plugin_dir}")
                plugin_dir = raw_plugin_dir.resolve()
                manifest_path = plugin_dir / "manifest.json"
                if (
                    plugin_dir == base_dir
                    or not plugin_dir.is_relative_to(base_dir)
                    or manifest_path.is_symlink()
                    or not manifest_path.is_file()
                ):
                    raise RuntimeError(f"invalid listing dir: {rel_dir!r}")
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest_pub = str(manifest.get("publisher", ""))
                manifest_id = f"{manifest_pub}.{manifest.get('name', '')}"
                if manifest_pub != "serverbox" or manifest_id != item_id:
                    raise RuntimeError(
                        f"listing id {item_id!r} does not match first-party manifest {manifest_id!r} at {manifest_path}"
                    )
                digest_b64 = item.get("digestB64")
                if not isinstance(digest_b64, str):
                    raise RuntimeError(f"missing digestB64 for {item_id}")
                digest = base64.b64decode(digest_b64, validate=True)
                if len(digest) != 32:
                    raise RuntimeError(f"invalid SHA-256 digest length ({len(digest)}) for {item_id}")
                sig_bytes = _sign_digest(digest, signing_key_der, key_id=args.key_id)
                sig_path = plugin_dir / "SIGNATURE"
                if sig_path.is_symlink():
                    raise RuntimeError(f"refused symlinked SIGNATURE path: {sig_path}")
                _atomic_write_bytes(sig_path, sig_bytes)
                print(f"[signed] {item_id} -> {sig_path}")
        return 0

    if args.cmd in ("build-bundled", "build-desk", "build-store"):
        is_store = args.cmd == "build-store"
        is_desk = args.cmd == "build-desk"
        plugins_dir: Path = args.plugins_dir.resolve()
        out_dir: Path = args.out_dir.resolve()
        only_app = args.app if is_desk else None
        initial_only_names = _parse_only_names(getattr(args, "only", None))
        is_full_selection = only_app is None and initial_only_names is None
        prebuilt_expected_outputs: set[Path] | None = None

        if is_store and args.sign and args.signed:
            raise RuntimeError("--signed cannot be combined with --sign")
        if is_store and args.sign and args.write_prebuilt:
            raise RuntimeError(
                "--write-prebuilt cannot be combined with --sign on build-store; "
                "sign committed SIGNATURE files with `sign-listings` first"
            )
        if not is_store and args.write_prebuilt:
            if args.no_signature or args.skip_verify_signature or args.emit_listings is not None:
                raise RuntimeError(
                    "--write-prebuilt cannot be combined with --no-signature, "
                    "--skip-verify-signature, or --emit-listings"
                )
            if args.sign and not args.write_signatures:
                raise RuntimeError(
                    "--write-prebuilt with --sign requires --write-signatures so "
                    "committed SIGNATURE files stay in sync with prebuilt.json"
                )
        if args.write_prebuilt and args.toolchain and args.toolchain != _read_pinned_toolchain(repo_root, None):
            raise RuntimeError(
                f"--write-prebuilt requires the pinned toolchain ({_read_pinned_toolchain(repo_root, None)}), "
                f"got {args.toolchain!r}"
            )

        if not is_store and (args.prebuilt or args.prebuilt_only):
            disable_reason: str | None = None
            if _build_from_source_forced():
                disable_reason = "BUILD_FROM_SOURCE is set"
            elif args.offline:
                disable_reason = "--offline"
            elif args.toolchain and args.toolchain != _read_pinned_toolchain(repo_root, None):
                disable_reason = f"--toolchain override ({args.toolchain})"
            elif args.sign or args.write_signatures:
                disable_reason = "signing requested"
            elif args.emit_listings is not None:
                disable_reason = "--emit-listings"
            elif args.no_signature:
                disable_reason = "--no-signature"
            elif args.write_prebuilt:
                disable_reason = "--write-prebuilt"
            if disable_reason is not None:
                if args.prebuilt_only:
                    print(f"[prebuilt] disabled ({disable_reason})", file=sys.stderr)
                    return 1
                print(f"[prebuilt] disabled ({disable_reason}); building from source", flush=True)
            else:
                selected_names = _select_package_names(
                    plugins_dir,
                    only_app=only_app,
                    only_names=initial_only_names,
                )
                missing, expected_outputs = _try_fetch_prebuilt_packages(
                    repo_root,
                    plugins_dir,
                    out_dir,
                    selected_names,
                    is_desk=is_desk,
                    base_url_override=args.prebuilt_url,
                    toolchain=args.toolchain,
                    builder_image=args.builder_image,
                    ui_builder_image=getattr(args, "ui_builder_image", DEFAULT_UI_BUILDER_IMAGE),
                    emit_stale_warning=not args.prebuilt_only,
                )
                prebuilt_expected_outputs = expected_outputs
                if args.prebuilt_only:
                    if missing:
                        print(
                            f"[prebuilt] {len(missing)} package(s) missed prebuilt: {', '.join(missing)}",
                            file=sys.stderr,
                        )
                        return 1
                    if is_full_selection:
                        for stale in sorted(out_dir.glob("*.fsba")):
                            if stale.resolve() not in expected_outputs:
                                stale.unlink()
                                print(f"removed stale {stale}")
                    return 0
                if not missing:
                    if is_full_selection:
                        for stale in sorted(out_dir.glob("*.fsba")):
                            if stale.resolve() not in expected_outputs:
                                stale.unlink()
                                print(f"removed stale {stale}")
                    return 0
                print(
                    f"[prebuilt] falling back to source build for {len(missing)} package(s): {', '.join(missing)}",
                    flush=True,
                )
                args.only = ",".join(missing)

        if args.docker:
            rc = _run_build_in_docker(args, is_desk=is_desk, is_store=is_store)
            if rc == 0 and prebuilt_expected_outputs is not None and is_full_selection:
                for stale in sorted(out_dir.glob("*.fsba")):
                    if stale.resolve() not in prebuilt_expected_outputs:
                        stale.unlink()
                        print(f"removed stale {stale}")
            return rc

        out_dir.mkdir(parents=True, exist_ok=True)
        # Strip signing key from os.environ immediately so child processes
        # (cargo, rustc, openssl, vite, verify_fsba) never inherit it.
        env_signing_key = os.environ.pop("SBM_APP_SIGNING_KEY", None)
        do_sign = args.sign or (not is_store and args.write_signatures)
        signing_key_der: bytes | None = None
        if not is_store and do_sign:
            signing_key_der = _load_signing_key_der(env_signing_key)
            env_signing_key = None
        emitted_listings: list[dict[str, str]] = []
        only_names = _parse_only_names(getattr(args, "only", None))

        sources: list[tuple[Path, bool]] = []
        if is_store:
            sources.append((plugins_dir, False))
            if not args.no_desk:
                if args.desk_dir is not None:
                    candidate_desk = args.desk_dir.resolve()
                    if not candidate_desk.is_dir():
                        raise RuntimeError(
                            f"--desk-dir does not exist or is not a directory: {candidate_desk}"
                        )
                    sources.append((candidate_desk, True))
                elif plugins_dir == (repo_root / "plugins").resolve():
                    candidate_desk = (repo_root / "monitor" / "apps").resolve()
                    if candidate_desk.is_dir():
                        sources.append((candidate_desk, True))
        else:
            sources.append((plugins_dir, is_desk))

        built = 0
        expected_outputs: set[Path] = set(prebuilt_expected_outputs or ())
        seen_ids: set[str] = set()
        store_entries: list[dict] = []
        checksum_pairs: list[tuple[str, str]] = []
        prebuilt_updates: dict[Path, dict[str, dict[str, str]]] = {}
        input_digests: dict[Path, str] = {}

        for src_dir, src_is_desk in sources:
            selected_set = (
                set(_select_package_names(src_dir, only_app=only_app, only_names=only_names))
                if not is_store
                else set(_select_package_names(src_dir))
            )
            for child in sorted(src_dir.iterdir()):
                manifest_path = child / "manifest.json"
                if not child.is_dir() or not manifest_path.is_file():
                    continue
                if child.name not in selected_set:
                    continue
                manifest, publisher, plugin_id, version = _load_and_validate_manifest(
                    child, is_desk=src_is_desk, seen_ids=seen_ids
                )
                if not is_store:
                    _check_registration(
                        repo_root,
                        plugin_id=plugin_id,
                        version=version,
                        is_desk=src_is_desk,
                    )
                if src_is_desk and not args.skip_ui:
                    _build_desk_ui_local(repo_root, child.name, desk_dir=src_dir)
                is_offline = args.offline or os.environ.get("CARGO_NET_OFFLINE", "").lower() == "true"
                wasm_tmp = build_wasm(
                    child,
                    locked=True,
                    offline=is_offline,
                    toolchain=args.toolchain,
                    reproducible=True,
                )
                signed_by_id: str | None = None
                try:
                    _check_wasm_no_host_paths(
                        wasm_tmp.read_bytes(),
                        plugin_id,
                        toolchain=args.toolchain,
                    )
                    ui_dir = (child / "target" / "ui") if src_is_desk else None
                    no_signature = (not is_store) and args.no_signature
                    if no_signature and signing_key_der is not None:
                        raise RuntimeError("--no-signature cannot be combined with --sign or --write-signatures")
                    if is_store:
                        # Reuse the committed SIGNATURE whenever it already verifies
                        # against the built files (and matches --key-id when --sign,
                        # --signed, or --write-prebuilt is requested) so store archives
                        # stay byte-identical to `build-bundled` / `build-desk` outputs.
                        pkg_files = _collect_package_files(
                            child,
                            include_signature=True,
                            force_repo_license=True,
                            ui_dir=ui_dir,
                        )
                        if src_is_desk and "ui/index.html" not in pkg_files:
                            raise RuntimeError(f"{plugin_id}: missing ui/index.html in {ui_dir}")
                        reused_sig = False
                        if "SIGNATURE" in pkg_files:
                            candidate = pack_fsba(child, files=pkg_files)
                            try:
                                _verify_fsba_bytes_signature(
                                    candidate,
                                    plugin_id,
                                    is_desk=src_is_desk,
                                    toolchain=args.toolchain,
                                    offline=is_offline,
                                )
                                sig_doc = json.loads(pkg_files["SIGNATURE"].decode("utf-8"))
                                committed_key_id = str(sig_doc["key"])
                                if not (args.sign or args.signed or args.write_prebuilt) or committed_key_id == args.key_id:
                                    signed_by_id = committed_key_id
                                    data = candidate
                                    reused_sig = True
                                else:
                                    pkg_files.pop("SIGNATURE", None)
                            except (RuntimeError, ValueError, UnicodeDecodeError, KeyError):
                                if not args.sign:
                                    raise
                                pkg_files.pop("SIGNATURE", None)
                        if not reused_sig:
                            if args.write_prebuilt or args.signed:
                                cmd = "build-desk" if src_is_desk else "build-bundled"
                                flag = "--write-prebuilt" if args.write_prebuilt else "--signed"
                                raise RuntimeError(
                                    f"{plugin_id}: {flag} requires a valid committed SIGNATURE "
                                    f"matching key {args.key_id!r}; run `{cmd} --docker --emit-listings` "
                                    "and `sign-listings` first"
                                )
                            if args.sign:
                                if signing_key_der is None:
                                    signing_key_der = _load_signing_key_der(env_signing_key)
                                    env_signing_key = None
                                data = pack_fsba(
                                    child,
                                    signing_key_der=signing_key_der,
                                    key_id=args.key_id,
                                    files=pkg_files,
                                )
                                signed_by_id = args.key_id
                            else:
                                pkg_files.pop("SIGNATURE", None)
                                data = pack_fsba(child, files=pkg_files)
                    else:
                        pkg_files = _collect_package_files(
                            child,
                            include_signature=(signing_key_der is None and not no_signature),
                            force_repo_license=True,
                            ui_dir=ui_dir,
                        )
                        if src_is_desk and "ui/index.html" not in pkg_files:
                            raise RuntimeError(f"{plugin_id}: missing ui/index.html in {ui_dir}")
                        if signing_key_der is not None:
                            sig_bytes = _sign_package_files(
                                pkg_files, signing_key_der, key_id=args.key_id
                            )
                            pkg_files["SIGNATURE"] = sig_bytes
                            if args.write_signatures:
                                sig_path = child / "SIGNATURE"
                                if sig_path.is_symlink():
                                    raise RuntimeError(f"refused symlinked SIGNATURE path: {sig_path}")
                                sig_path.write_bytes(sig_bytes)
                            data = pack_fsba(child, files=pkg_files)
                        else:
                            if args.emit_listings is not None:
                                listing_item = {
                                    "id": plugin_id,
                                    "dir": child.name,
                                    "digestB64": base64.b64encode(
                                        _canonical_listing_digest(pkg_files)
                                    ).decode("ascii"),
                                }
                                if src_dir == (repo_root / "monitor" / "apps").resolve():
                                    listing_item["base"] = "monitor/apps"
                                elif src_dir == (repo_root / "plugins").resolve():
                                    listing_item["base"] = "plugins"
                                emitted_listings.append(listing_item)
                            data = pack_fsba(
                                child,
                                signing_key_der=signing_key_der,
                                key_id=args.key_id,
                                files=pkg_files,
                            )
                        if (
                            signing_key_der is None
                            and not no_signature
                            and args.emit_listings is None
                            and not args.skip_verify_signature
                        ):
                            if publisher == "serverbox" and "SIGNATURE" not in pkg_files:
                                rel_parent = "monitor/apps" if src_is_desk else "plugins"
                                raise RuntimeError(
                                    f"{plugin_id}: missing committed {rel_parent}/{child.name}/SIGNATURE"
                                )
                            if "SIGNATURE" in pkg_files:
                                _verify_fsba_bytes_signature(
                                    data,
                                    plugin_id,
                                    is_desk=src_is_desk,
                                    toolchain=args.toolchain,
                                    offline=is_offline,
                                )
                finally:
                    wasm_tmp.unlink(missing_ok=True)
                if len(data) > MAX_STORE_PACKAGE_BYTES:
                    raise RuntimeError(
                        f"{plugin_id} package exceeds {MAX_STORE_PACKAGE_BYTES} bytes ({len(data)})"
                    )
                filename = f"{plugin_id}-{version}.fsba" if is_store else f"{plugin_id}.fsba"
                out_path = out_dir / filename
                _atomic_write_bytes(out_path, data)
                expected_outputs.add(out_path.resolve())
                blake3_hex = _blake3_hex(data)
                sha256_hex = hashlib.sha256(data).hexdigest()
                print(f"wrote {out_path} ({len(data)} bytes, blake3={blake3_hex[:12]})")
                if args.write_prebuilt:
                    prebuilt_updates.setdefault(src_dir, {})[plugin_id] = {
                        "version": version,
                        "url": f"{plugin_id}-{version}.fsba",
                        "blake3": blake3_hex,
                        "inputsBlake3": _compute_package_inputs_blake3(
                            repo_root,
                            child,
                            is_desk=src_is_desk,
                            toolchain=args.toolchain,
                            builder_image=args.builder_image,
                            ui_builder_image=getattr(args, "ui_builder_image", DEFAULT_UI_BUILDER_IMAGE),
                            digests=input_digests,
                        ),
                    }
                if is_store:
                    checksum_pairs.append((filename, blake3_hex))
                    entry: dict = {
                        "id": plugin_id,
                        "version": version,
                        "kind": manifest.get("kind", "wasm"),
                        "url": filename,
                        "blake3": blake3_hex,
                        # TODO(#2369): remove legacy sha256 once older App/Monitor releases are retired.
                        "sha256": sha256_hex,
                        "size": len(data),
                        "glyph": manifest.get("glyph", "extension"),
                        "tone": manifest.get("tone", "sky"),
                        "os": manifest.get("os", []),
                        "title": manifest.get("title", plugin_id),
                        "permissions": manifest.get("permissions", []),
                    }
                    icon_rel = manifest.get("icon")
                    if isinstance(icon_rel, str) and icon_rel.strip():
                        norm_icon = icon_rel.strip().removeprefix("./")
                        if (
                            not norm_icon.startswith("assets/")
                            or not re.fullmatch(r"[A-Za-z0-9._/-]{1,200}", norm_icon)
                            or any(
                                seg in ("", ".", "..") or seg.startswith(".")
                                for seg in norm_icon.split("/")
                            )
                        ):
                            raise RuntimeError(
                                f"{plugin_id}: manifest icon `{norm_icon}` must be a safe path under assets/"
                            )
                        icon_bytes = pkg_files.get(norm_icon)
                        if icon_bytes is None:
                            raise RuntimeError(
                                f"{plugin_id}: manifest icon `{norm_icon}` missing from package"
                            )
                        if len(icon_bytes) == 0 or len(icon_bytes) > 128 * 1024:
                            raise RuntimeError(
                                f"{plugin_id}: manifest icon `{norm_icon}` must be 1..131072 bytes"
                            )
                        icon_ext = Path(norm_icon).suffix.lower()
                        if icon_ext not in (".png", ".webp", ".jpg", ".jpeg", ".gif", ".svg"):
                            raise RuntimeError(
                                f"{plugin_id}: unsupported manifest icon extension `{icon_ext}`"
                            )
                        _validate_icon_bytes(plugin_id, norm_icon, icon_ext, icon_bytes)
                        icons_dir = out_dir / "icons"
                        icons_dir.mkdir(parents=True, exist_ok=True)
                        icon_name = f"{plugin_id}-{version}{icon_ext}"
                        icon_out = icons_dir / icon_name
                        _atomic_write_bytes(icon_out, icon_bytes)
                        expected_outputs.add(icon_out.resolve())
                        icon_b3 = _blake3_hex(icon_bytes)
                        icon_sha = hashlib.sha256(icon_bytes).hexdigest()
                        icon_rel_url = f"icons/{icon_name}"
                        checksum_pairs.append((icon_rel_url, icon_b3))
                        entry["iconUrl"] = icon_rel_url
                        entry["iconBlake3"] = icon_b3
                        # TODO(#2369): remove legacy iconSha256 once older App/Monitor releases are retired.
                        entry["iconSha256"] = icon_sha
                    for field in ("hosts", "minHostVersion", "maxHostVersion"):
                        if field in manifest:
                            entry[field] = manifest[field]
                    if "description" in manifest:
                        entry["description"] = manifest["description"]
                    if signed_by_id is not None:
                        entry["signedBy"] = signed_by_id
                    store_entries.append(entry)
                built += 1
        os.environ.pop("SBM_APP_SIGNING_KEY", None)
        if built == 0:
            print(f"no plugins found in {plugins_dir}", file=sys.stderr)
            return 1
        if is_store or is_full_selection:
            for stale in sorted(out_dir.glob("*.fsba")):
                if stale.resolve() not in expected_outputs:
                    stale.unlink()
                    print(f"removed stale {stale}")
            icons_dir = out_dir / "icons"
            if icons_dir.is_dir():
                for stale_icon in sorted(icons_dir.iterdir()):
                    if stale_icon.is_file() and stale_icon.resolve() not in expected_outputs:
                        stale_icon.unlink()
                        print(f"removed stale {stale_icon}")
        if args.write_prebuilt:
            for src_dir, entries_map in prebuilt_updates.items():
                _write_prebuilt_manifest(
                    src_dir,
                    entries_map,
                    base_url=args.prebuilt_url,
                    merge_existing=(not is_store and not is_full_selection),
                )
        if not is_store and args.emit_listings is not None:
            args.emit_listings.parent.mkdir(parents=True, exist_ok=True)
            args.emit_listings.write_text(
                json.dumps(emitted_listings, indent=2) + "\n",
                encoding="utf-8",
            )
            print(f"wrote {args.emit_listings} ({len(emitted_listings)} listings)")
        if is_store:
            generated_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            index_doc = {
                "schema": 1,
                "generatedAt": generated_at,
                "plugins": sorted(store_entries, key=lambda e: e["id"]),
            }
            revocations = args.plugins_dir / "revocations.json"
            if revocations.is_file():
                rev_doc = json.loads(revocations.read_text(encoding="utf-8"))
                _validate_revocations_envelope(rev_doc)
                index_doc["revocations"] = rev_doc
            index_path = out_dir / "index.json"
            index_path.write_text(
                json.dumps(index_doc, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            sums_path = out_dir / "BLAKE3SUMS"
            sums_path.write_text(
                "".join(f"{digest}  {fname}\n" for fname, digest in sorted(checksum_pairs)),
                encoding="utf-8",
            )
            print(f"wrote {index_path} ({len(store_entries)} plugins) and {sums_path}")
        return 0

    plugin_dir: Path = args.dir.resolve()

    if args.cmd == "pack":
        env_signing_key = os.environ.pop("SBM_APP_SIGNING_KEY", None)
        if args.build:
            build_wasm(plugin_dir)
        if args.sign and args.publisher_key:
            parser.error("--sign and --publisher-key are two different signers")
        signing_key_der = _load_signing_key_der(env_signing_key) if args.sign else None
        env_signing_key = None
        publisher_key_der = _load_publisher_key(args.publisher_key) if args.publisher_key else None
        data = pack_fsba(
            plugin_dir,
            signing_key_der=signing_key_der,
            key_id=args.key_id,
            publisher_key_der=publisher_key_der,
        )
        args.output.write_bytes(data)
        print(f"wrote {args.output} ({len(data)} bytes)")
        return 0

    do_build = True if args.cmd == "dev" else args.build

    env_dev_token = os.environ.pop("SBM_DEV_TOKEN", "").strip()
    if args.token_stdin:
        dev_token = sys.stdin.read().strip()
    elif args.token is not None:
        dev_token = args.token.strip()
    else:
        dev_token = env_dev_token
    if not dev_token:
        parser.error("provide token via SBM_DEV_TOKEN, --token-stdin, or --token")

    def deploy_once() -> bool:
        try:
            if do_build:
                build_wasm(plugin_dir)
            data = pack_fsba(plugin_dir)
            reply = push_reload(args.url, dev_token, data)
            print(
                f"[reload] {reply.get('id')} v{reply.get('version')} "
                f"gen={reply.get('generation')} pending={reply.get('pendingPermissions', [])}",
                flush=True,
            )
            return True
        except Exception as e:
            print(f"[error] {e}", file=sys.stderr, flush=True)
            return False

    if args.cmd == "push":
        return 0 if deploy_once() else 1

    stop = threading.Event()
    if not args.no_logs:
        threading.Thread(
            target=stream_logs_loop,
            args=(args.url, dev_token, stop),
            daemon=True,
        ).start()

    deploy_once()
    prev = snapshot_mtimes(plugin_dir, do_build)
    try:
        while True:
            time.sleep(0.5)
            cur = snapshot_mtimes(plugin_dir, do_build)
            if cur != prev:
                prev = cur
                deploy_once()
    except KeyboardInterrupt:
        stop.set()
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
