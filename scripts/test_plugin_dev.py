#!/usr/bin/env python3
"""Unit tests for BLAKE3 hashing, BLAKE3SUMS verification, and prebuilt fetch-or-build in scripts/plugin-dev.py."""

from __future__ import annotations

import argparse
import contextlib
import gzip
import http.server
import importlib.util
import inspect
import io
import json
import os
import re
import socket
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "plugin-dev.py"

spec = importlib.util.spec_from_file_location("plugin_dev", SCRIPT_PATH)
assert spec is not None and spec.loader is not None
pd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pd)


class _ServingHandler(http.server.BaseHTTPRequestHandler):
    files: dict[str, bytes] = {}
    redirects: dict[str, str] = {}
    hits: list[str] = []

    def do_GET(self) -> None:
        self.hits.append(self.path)
        if self.path in self.redirects:
            self.send_response(302)
            self.send_header("Location", self.redirects[self.path])
            self.end_headers()
            return
        data = self.files.get(self.path)
        if data is None:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format: str, *args) -> None:  # noqa: A002
        pass


def _make_raw_tar_gz(entries: list[tuple[str, bytes, int]]) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as gz:
        with tarfile.open(fileobj=gz, mode="w") as tf:
            for name, payload, ttype in entries:
                ti = tarfile.TarInfo(name=name)
                ti.type = ttype
                if ttype == tarfile.SYMTYPE:
                    ti.linkname = "/etc/passwd"
                    tf.addfile(ti)
                elif ttype == tarfile.DIRTYPE:
                    tf.addfile(ti)
                else:
                    ti.size = len(payload)
                    tf.addfile(ti, io.BytesIO(payload))
    return buf.getvalue()


class Blake3Tests(unittest.TestCase):
    def test_official_vectors(self) -> None:
        vectors = [
            (0, "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"),
            (1, "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213"),
            (64, "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98"),
            (1024, "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7"),
            (1025, "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444"),
            # Multi-chunk tree-merge vectors (2, 4, and 100 chunks) locking `_add_chunk_cv`.
            (2048, "e776b6028c7cd22a4d0ba182a8bf62205d2ef576467e838ed6f2529b85fba24a"),
            (4096, "015094013f57a5277b59d8475c0501042c0b642e531b0a1c8f58d2163229e969"),
            (102400, "bc3e3d41a1146b069abffad3c0d44860cf664390afce4d9661f7902e7943e085"),
        ]
        for length, expected in vectors:
            with self.subTest(length=length):
                self.assertEqual(pd._blake3_hex(bytes(i % 251 for i in range(length))), expected)

    def test_streaming_matches_oneshot(self) -> None:
        data = bytes((i * 131 + 17) & 0xFF for i in range(7777))
        h = pd._Blake3Hasher()
        for off in range(0, len(data), 97):
            h.update(data[off : off + 97])
        self.assertEqual(h.hexdigest(), pd._blake3_hex(data))

    def test_verify_blake3sums_file_and_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            a = root / "a.fsba"
            a.write_bytes(b"hello blake3")
            b_dir = root / "icons"
            b_dir.mkdir()
            b = b_dir / "icon.png"
            b.write_bytes(b"pngdata")
            sums = root / "BLAKE3SUMS"
            sums.write_text(
                f"{pd._blake3_hex(a.read_bytes())}  a.fsba\n"
                f"{pd._blake3_hex(b.read_bytes())}  icons/icon.png\n",
                encoding="utf-8",
            )
            self.assertEqual(pd._verify_blake3sums_file(sums), 2)

            # Tampered content must fail.
            a.write_bytes(b"tampered")
            with self.assertRaises(RuntimeError):
                pd._verify_blake3sums_file(sums)

            # Path traversal must fail.
            sums.write_text(f"{'0' * 64}  ../escape.fsba\n", encoding="utf-8")
            with self.assertRaises(RuntimeError):
                pd._verify_blake3sums_file(sums)

            # Intermediate symlink directory must fail.
            link_dir = root / "linkdir"
            link_dir.symlink_to(b_dir)
            sums.write_text(
                f"{pd._blake3_hex(b.read_bytes())}  linkdir/icon.png\n",
                encoding="utf-8",
            )
            with self.assertRaises(RuntimeError):
                pd._verify_blake3sums_file(sums)


class TarHardeningTests(unittest.TestCase):
    def test_rejects_unsafe_paths_symlinks_duplicates_and_oversized(self) -> None:
        for bad_name in ("../escape", "/abs/path", "./manifest.json", "a//b", "dir/"):
            arc = _make_raw_tar_gz([(bad_name, b"x", tarfile.REGTYPE)])
            with self.assertRaises(RuntimeError, msg=bad_name):
                pd._extract_verified_tar_files(arc, "serverbox.test")

        # Standard tar directory header should be safely skipped.
        dir_arc = _make_raw_tar_gz([
            ("ui/", b"", tarfile.DIRTYPE),
            ("ui/index.html", b"<html/>", tarfile.REGTYPE),
        ])
        self.assertEqual(
            pd._extract_verified_tar_files(dir_arc, "serverbox.test"),
            {"ui/index.html": b"<html/>"},
        )

        sym_arc = _make_raw_tar_gz([("link", b"", tarfile.SYMTYPE)])
        with self.assertRaises(RuntimeError):
            pd._extract_verified_tar_files(sym_arc, "serverbox.test")

        dup_arc = _make_raw_tar_gz([
            ("manifest.json", b"{}", tarfile.REGTYPE),
            ("manifest.json", b"{}", tarfile.REGTYPE),
        ])
        with self.assertRaises(RuntimeError):
            pd._extract_verified_tar_files(dup_arc, "serverbox.test")

        # Highly compressible payload exceeding 2 * MAX_STORE_PACKAGE_BYTES must be rejected.
        huge = _make_raw_tar_gz([("bomb.bin", b"\x00" * (2 * pd.MAX_STORE_PACKAGE_BYTES + 1), tarfile.REGTYPE)])
        with self.assertRaises(RuntimeError):
            pd._extract_verified_tar_files(huge, "serverbox.test")


class PrebuiltTests(unittest.TestCase):
    def _make_fake_repo(self, root: Path, *, is_desk: bool = False) -> tuple[Path, Path]:
        (root / "LICENSE").write_text("GPL-3.0\n", encoding="utf-8")
        (root / "scripts").mkdir(parents=True)
        (root / "scripts" / "plugin-dev.py").write_text("# build script\n", encoding="utf-8")
        (root / "crates" / "sbm_ffi").mkdir(parents=True)
        (root / "crates" / "sbm_ffi" / "rust-toolchain.toml").write_text(
            '[toolchain]\nchannel = "1.100.1"\n', encoding="utf-8"
        )
        (root / "crates" / "sbm_plugin_sdk").mkdir(parents=True)
        (root / "crates" / "sbm_plugin_sdk" / "lib.rs").write_text("// sdk\n", encoding="utf-8")
        if is_desk:
            (root / "crates" / "sbm_parser").mkdir(parents=True)
            (root / "crates" / "sbm_parser" / "lib.rs").write_text("// parser\n", encoding="utf-8")
            (root / "monitor" / "wit").mkdir(parents=True)
            (root / "monitor" / "wit" / "a.wit").write_text("// wit\n", encoding="utf-8")
            (root / "monitor" / "wit-monitor").mkdir(parents=True)
            (root / "monitor" / "apps" / "common" / "ui").mkdir(parents=True)
            (root / "monitor" / "apps" / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
            (root / "monitor" / "apps" / "Cargo.lock").write_text("# lock\n", encoding="utf-8")
            (root / "monitor" / "sdk" / "serverbox-desk").mkdir(parents=True)
            (root / "monitor" / "frontend" / "src" / "desk" / "lk").mkdir(parents=True)
            (root / "monitor" / "frontend" / "package.json").write_text("{}\n", encoding="utf-8")
            (root / "monitor" / "frontend" / "package-lock.json").write_text("{}\n", encoding="utf-8")
            (root / "monitor" / "frontend" / "vite.app.config.ts").write_text("// vite\n", encoding="utf-8")
            base_dir = root / "monitor" / "apps"
            pkg_dir = base_dir / "alpha"
            (pkg_dir / "src").mkdir(parents=True)
            (pkg_dir / "ui").mkdir(parents=True)
            (pkg_dir / "src" / "lib.rs").write_text("// app\n", encoding="utf-8")
            (pkg_dir / "ui" / "App.svelte").write_text("<div/>\n", encoding="utf-8")
            (pkg_dir / "manifest.json").write_text(
                json.dumps(
                    {
                        "publisher": "serverbox",
                        "name": "alpha",
                        "version": "1.0.0",
                        "kind": "wasm",
                        "hosts": ["monitor"],
                    }
                ),
                encoding="utf-8",
            )
            (pkg_dir / "SIGNATURE").write_text(
                json.dumps({"key": pd.DEFAULT_SIGNING_KEY_ID, "signature": "AAAA"}) + "\n",
                encoding="utf-8",
            )
            return base_dir, pkg_dir

        (root / "crates" / "sbm_app_runtime" / "wit").mkdir(parents=True)
        (root / "crates" / "sbm_app_runtime" / "wit" / "app.wit").write_text("// wit\n", encoding="utf-8")
        (root / "crates" / "sbm_app_runtime" / "wit-monitor").mkdir(parents=True)
        base_dir = root / "plugins"
        pkg_dir = base_dir / "alpha"
        (pkg_dir / "src").mkdir(parents=True)
        (base_dir / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
        (base_dir / "Cargo.lock").write_text("# lock\n", encoding="utf-8")
        (pkg_dir / "src" / "lib.rs").write_text("// plugin\n", encoding="utf-8")
        (pkg_dir / "manifest.json").write_text(
            json.dumps(
                {
                    "publisher": "serverbox",
                    "name": "alpha",
                    "version": "0.1.0",
                    "kind": "wasm",
                    "hosts": ["app", "monitor"],
                }
            ),
            encoding="utf-8",
        )
        (pkg_dir / "SIGNATURE").write_text(
            json.dumps({"key": pd.DEFAULT_SIGNING_KEY_ID, "signature": "AAAA"}) + "\n",
            encoding="utf-8",
        )
        return base_dir, pkg_dir

    def test_inputs_blake3_tracks_sources_toolchain_recipe_and_missing_required(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base_dir, pkg_dir = self._make_fake_repo(root, is_desk=True)
            h0 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)

            # Build artifacts, dev backend.wasm, and prebuilt.json must NOT affect inputsBlake3.
            (pkg_dir / "target").mkdir()
            (pkg_dir / "target" / "junk.wasm").write_bytes(b"123")
            (pkg_dir / "backend.wasm").write_bytes(b"\x00asm")
            (pkg_dir / "scratch.fsba").write_bytes(b"456")
            (base_dir / "prebuilt.json").write_text("{}", encoding="utf-8")
            self.assertEqual(pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True), h0)

            # Custom builder image or toolchain override MUST change inputsBlake3.
            self.assertNotEqual(
                pd._compute_package_inputs_blake3(
                    root, pkg_dir, is_desk=True, builder_image="rust:custom"
                ),
                h0,
            )
            self.assertNotEqual(
                pd._compute_package_inputs_blake3(
                    root, pkg_dir, is_desk=True, toolchain="1.99.0"
                ),
                h0,
            )

            # Nor what no package is made of: this script's text, and shared crate
            # tests / benches / examples.
            (root / "scripts" / "plugin-dev.py").write_text("# modified build script\n", encoding="utf-8")
            for ignored_dir in ("tests", "benches", "examples"):
                d = root / "crates" / "sbm_plugin_sdk" / ignored_dir
                d.mkdir()
                (d / "a.rs").write_text("// ignored\n", encoding="utf-8")
            self.assertEqual(pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True), h0)
            with mock.patch.object(pd, "BUILD_RECIPE", pd.BUILD_RECIPE + 1):
                self.assertNotEqual(pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True), h0)

            # Files read once for all packages give the same digest and hit cache on reuse.
            digests: dict[Path, str] = {}
            self.assertEqual(
                pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True, digests=digests), h0
            )
            self.assertGreater(len(digests), 0)
            with mock.patch.object(pd, "_blake3_file_hex", side_effect=AssertionError("re-hashed cached file")):
                self.assertEqual(
                    pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True, digests=digests), h0
                )

            # A Git LFS pointer (LF or CRLF) in prebuilt inputs must fail loudly
            # instead of pinning pointer text or falling back to a broken source build.
            lfs_font = root / "monitor" / "frontend" / "src" / "desk" / "lk" / "font.woff2"
            for eol in ("\n", "\r\n"):
                lfs_font.write_bytes(
                    f"version https://git-lfs.github.com/spec/v1{eol}oid sha256:0000{eol}size 123{eol}".encode(
                        "utf-8"
                    )
                )
                with self.assertRaisesRegex(pd._LfsPointerError, r"git lfs pull"):
                    pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            pd._write_prebuilt_manifest(
                base_dir,
                {
                    "serverbox.alpha": {
                        "version": "1.0.0",
                        "url": "serverbox.alpha-1.0.0.fsba",
                        "blake3": "a" * 64,
                        "inputsBlake3": h0,
                    }
                },
            )
            with self.assertRaisesRegex(pd._LfsPointerError, r"git lfs pull"):
                pd._try_fetch_prebuilt_packages(
                    root, base_dir, root / "out", ["alpha"], is_desk=True
                )
            lfs_font.unlink()
            (base_dir / "prebuilt.json").write_text("{}", encoding="utf-8")

            # Editing UI, shared SDK, or SIGNATURE MUST invalidate inputsBlake3.
            (pkg_dir / "ui" / "App.svelte").write_text("<span/>\n", encoding="utf-8")
            h1 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h1, h0)

            (root / "crates" / "sbm_plugin_sdk" / "lib.rs").write_text("// changed\n", encoding="utf-8")
            h2 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h2, h1)

            (pkg_dir / "SIGNATURE").write_text('{"key":"k","signature":"BBBB"}\n', encoding="utf-8")
            h3 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h3, h2)

            # Missing required shared input must fail loudly instead of skipping.
            (root / "LICENSE").unlink()
            with self.assertRaises(RuntimeError):
                pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)

    def test_a_change_to_the_code_that_builds_packages_is_looked_at(self) -> None:
        built_by = [
            pd._rustc_sysroot,
            pd._rustc_commit_hash,
            pd._inherited_encoded_rustflags,
            pd._copy_stage_tree,
            pd._reproducible_stage,
            pd.build_wasm,
            pd._normalize_tarinfo,
            pd._canonical_listing_digest,
            pd._sign_digest,
            pd._sign_package_files,
            pd._build_desk_ui_local,
            pd._run_build_desk_ui_in_docker,
            pd._run_build_in_docker,
            pd._collect_package_files,
            pd.pack_fsba,
        ]
        constants = f"{pd.DEFAULT_BUILDER_PLATFORM}\n{pd.REPRODUCIBLE_STAGE_ROOT}\n"
        source = constants + "".join(inspect.getsource(f) for f in built_by)
        self.assertEqual(
            (pd.BUILD_RECIPE, pd._blake3_hex(source.encode("utf-8"))[:16]),
            (1, "686619be6929915e"),
            "The code that builds packages changed. If a package comes out different, raise BUILD_RECIPE and "
            "write the prebuilt pins again; then record the new pair here.",
        )

    def test_every_job_that_reads_the_inputs_has_the_real_files(self) -> None:
        """Some inputs are Git LFS objects: a checkout without them holds pointer texts, which match no pin."""
        for workflow in sorted((REPO_ROOT / ".github" / "workflows").glob("*.yml")):
            jobs = re.split(r"(?m)^(?=  [A-Za-z][\w-]*:$)", workflow.read_text(encoding="utf-8"))
            for job in jobs:
                uses_desk_inputs = bool(
                    re.search(
                        r"plugin-dev\.py build-desk\b|actions/build-desk-apps\b|scripts/build-desk-app\.sh\b",
                        job,
                    )
                ) or bool(re.search(r"plugin-dev\.py build-store\b(?![^\n]*--no-desk\b)", job))
                if uses_desk_inputs:
                    name = job.split(":", 1)[0].strip()
                    has_lfs_checkout = bool(
                        re.search(
                            r"uses:\s*actions/checkout@[^\n]+\n(?:(?![ \t]*- )[ \t]+[^\n]*\n)*?[ \t]+lfs:\s*true\b",
                            job,
                        )
                    )
                    self.assertTrue(
                        has_lfs_checkout,
                        f"{workflow.name}: {name} checks out without `lfs: true`",
                    )

    def test_stale_prebuilt_warning_emits_once_on_main_and_tags_only(self) -> None:
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"GITHUB_REF": "refs/pull/123/merge"}):
            with mock.patch("sys.stdout", buf):
                pd._warn_stale_prebuilt(["serverbox.alpha v0.1.0 (not listed)"])
        self.assertEqual(buf.getvalue(), "")

        for ref in ("refs/heads/main", "refs/tags/v1.0.2210"):
            buf = io.StringIO()
            with mock.patch.dict(os.environ, {"GITHUB_REF": ref}):
                with mock.patch("sys.stdout", buf):
                    pd._warn_stale_prebuilt([
                        "serverbox.alpha v0.2.0 (pinned 0.1.0)",
                        "serverbox.beta v0.1.0 (inputs changed)",
                    ])
            out = buf.getvalue()
            self.assertEqual(out.count("::warning title=Prebuilt packages out of date::"), 1, ref)
            self.assertIn("serverbox.alpha v0.2.0 (pinned 0.1.0)", out)
            self.assertIn("serverbox.beta v0.1.0 (inputs changed)", out)
            self.assertIn("scripts/release/release-plugins.sh --write-prebuilt", out)

    def test_validate_prebuilt_url_rel_url_and_redirects(self) -> None:
        pd._validate_prebuilt_url("https://serverbox.lollipopkit.com/plugins/a.fsba")
        pd._validate_prebuilt_url("http://127.0.0.1:8080/a.fsba")
        pd._validate_prebuilt_url("http://localhost:8080/a.fsba")
        for bad in (
            "http://evil.example.com/a.fsba",
            "https://user:pass@serverbox.lollipopkit.com/a.fsba",
            "file:///etc/passwd",
        ):
            with self.assertRaises(pd._PrebuiltUrlError, msg=bad):
                pd._validate_prebuilt_url(bad)

        pd._validate_prebuilt_rel_url("serverbox.battery-0.2.2.fsba")
        pd._validate_prebuilt_rel_url("sub/serverbox.battery-0.2.2.fsba")
        for bad_rel in (
            "",
            "https://evil.example/a.fsba",
            "//evil.example/a.fsba",
            "/abs.fsba",
            "../escape.fsba",
            "a.fsba?token=1",
            "a.fsba#frag",
            "dir\\a.fsba",
        ):
            with self.assertRaises(pd._PrebuiltUrlError, msg=bad_rel):
                pd._validate_prebuilt_rel_url(bad_rel)

        # Redirect from loopback HTTP to non-loopback HTTP must abort immediately without retry.
        handler_cls = type(
            "RedirectHandler",
            (_ServingHandler,),
            {"files": {}, "redirects": {"/redir": "http://evil.example.com/a.fsba"}, "hits": []},
        )
        httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            with self.assertRaises(pd._PrebuiltUrlError):
                pd._download_prebuilt_bytes(f"http://127.0.0.1:{port}/redir")
            self.assertEqual(len(handler_cls.hits), 1)
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_prebuilt_fetch_cache_repack_invalidation_and_tamper_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base_dir, pkg_dir = self._make_fake_repo(root, is_desk=False)
            out_dir = root / "out"
            committed_sig = (pkg_dir / "SIGNATURE").read_bytes()
            legacy_sig = (json.dumps({"key": pd.DEFAULT_SIGNING_KEY_ID, "signature": "BBBB"}) + "\n").encode("utf-8")
            base_files = {
                "manifest.json": (pkg_dir / "manifest.json").read_bytes(),
                "backend.wasm": b"\x00asm\x01\x00\x00\x00",
                "LICENSE": (root / "LICENSE").read_bytes(),
            }
            remote_fsba = pd.pack_fsba(pkg_dir, files={**base_files, "SIGNATURE": legacy_sig})
            normalized_fsba = pd.pack_fsba(pkg_dir, files={**base_files, "SIGNATURE": committed_sig})
            remote_b3 = pd._blake3_hex(remote_fsba)
            normalized_b3 = pd._blake3_hex(normalized_fsba)
            inputs_b3 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=False)
            pd._write_prebuilt_manifest(
                base_dir,
                {
                    "serverbox.alpha": {
                        "version": "0.1.0",
                        "url": "serverbox.alpha-0.1.0.fsba",
                        "blake3": remote_b3,
                        "outputBlake3": normalized_b3,
                        "inputsBlake3": inputs_b3,
                    }
                },
            )

            handler_cls = type(
                "TestHandler",
                (_ServingHandler,),
                {"files": {"/serverbox.alpha-0.1.0.fsba": remote_fsba}, "redirects": {}, "hits": []},
            )
            httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
            port = httpd.server_address[1]
            thread = threading.Thread(target=httpd.serve_forever, daemon=True)
            thread.start()
            try:
                base_url = f"http://127.0.0.1:{port}/"
                with (
                    mock.patch.object(pd, "_openssl_supports_mldsa87", return_value=True),
                    mock.patch.object(pd, "_verify_signature_with_pubkey", return_value=None) as verify_mock,
                ):
                    # 1. Cold fetch downloads legacy archive, verifies BOTH signatures, writes normalized .fsba.
                    missing, expected = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, [])
                    self.assertEqual(len(handler_cls.hits), 1)
                    self.assertEqual(verify_mock.call_count, 2)
                    self.assertEqual((out_dir / "serverbox.alpha.fsba").read_bytes(), normalized_fsba)
                    self.assertEqual(expected, {(out_dir / "serverbox.alpha.fsba").resolve()})

                    # 2. Second run hits local output cache via outputBlake3 with ZERO HTTP requests.
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, [])
                    self.assertEqual(len(handler_cls.hits), 1)

                    # 3. Pre-existing raw legacy archive in out_path is normalized and written back locally.
                    (out_dir / "serverbox.alpha.fsba").write_bytes(remote_fsba)
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, [])
                    self.assertEqual(len(handler_cls.hits), 1)
                    self.assertEqual((out_dir / "serverbox.alpha.fsba").read_bytes(), normalized_fsba)

                    # 4. Tampered remote bytes fail BLAKE3 check and fall back cleanly.
                    (out_dir / "serverbox.alpha.fsba").unlink()
                    handler_cls.files["/serverbox.alpha-0.1.0.fsba"] = remote_fsba + b"corrupt"
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])
                    self.assertFalse((out_dir / "serverbox.alpha.fsba").exists())

                    # 5. Signature verification failure rejects even BLAKE3-matching bytes when host OpenSSL >= 3.5.
                    handler_cls.files["/serverbox.alpha-0.1.0.fsba"] = remote_fsba
                    verify_mock.side_effect = RuntimeError("bad sig")
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])
                    self.assertFalse((out_dir / "serverbox.alpha.fsba").exists())
                    verify_mock.side_effect = None

                    # 6. Legacy archive without pinned outputBlake3 must be rejected.
                    pd._write_prebuilt_manifest(
                        base_dir,
                        {
                            "serverbox.alpha": {
                                "version": "0.1.0",
                                "url": "serverbox.alpha-0.1.0.fsba",
                                "blake3": remote_b3,
                                "inputsBlake3": inputs_b3,
                            }
                        },
                    )
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])

                    # 7. Entry with absolute URL trying to bypass --prebuilt-url must be rejected.
                    pd._write_prebuilt_manifest(
                        base_dir,
                        {
                            "serverbox.alpha": {
                                "version": "0.1.0",
                                "url": "https://evil.example/serverbox.alpha-0.1.0.fsba",
                                "blake3": remote_b3,
                                "outputBlake3": normalized_b3,
                                "inputsBlake3": inputs_b3,
                            }
                        },
                    )
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])

                    # 8. Local source edit invalidates inputsBlake3.
                    pd._write_prebuilt_manifest(
                        base_dir,
                        {
                            "serverbox.alpha": {
                                "version": "0.1.0",
                                "url": "serverbox.alpha-0.1.0.fsba",
                                "blake3": remote_b3,
                                "outputBlake3": normalized_b3,
                                "inputsBlake3": inputs_b3,
                            }
                        },
                    )
                    (pkg_dir / "src" / "lib.rs").write_text("// edited locally\n", encoding="utf-8")
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])
            finally:
                httpd.shutdown()
                httpd.server_close()

    def test_a_server_that_does_not_answer_is_asked_for_one_package_only(self) -> None:
        silent = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(silent.close)
        url = f"http://127.0.0.1:{silent.getsockname()[1]}/"
        budget = pd._DownloadBudget(total=60, read=0.2)
        with self.assertRaisesRegex(RuntimeError, "failed to fetch"):
            pd._download_prebuilt_bytes(url + "a.fsba", budget=budget)
        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "earlier package"):
            pd._download_prebuilt_bytes(url + "b.fsba", budget=budget)
        self.assertLess(time.monotonic() - started, 0.1)

    def test_a_server_that_answers_drop_by_drop_does_not_hold_the_run(self) -> None:
        class Dripping(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                self.send_response(200)
                self.end_headers()
                with contextlib.suppress(OSError):
                    while True:
                        self.wfile.write(b"x")
                        time.sleep(0.05)

            def log_message(self, *args: object) -> None:
                pass

        httpd = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Dripping)
        httpd.daemon_threads = True
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "time for all downloads"):
            pd._download_prebuilt_bytes(
                f"http://127.0.0.1:{httpd.server_address[1]}/a.fsba",
                budget=pd._DownloadBudget(total=1, read=0.5),
            )
        self.assertLess(time.monotonic() - started, 5)

    def test_outdated_packages_are_named(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base_dir, pkg_dir = self._make_fake_repo(root, is_desk=False)
            out_dir = root / "out"
            out_dir.mkdir()

            def outdated() -> list[str]:
                return pd._outdated_packages(base_dir, out_dir, is_desk=False, repo_root=root)

            self.assertEqual(outdated(), ["serverbox.alpha: missing, 0.1.0 in the source"])
            manifest = (pkg_dir / "manifest.json").read_bytes()
            files = {"backend.wasm": b"\x00asm\x01\x00\x00\x00", "manifest.json": manifest}
            valid_fsba = pd.pack_fsba(pkg_dir, files=files)
            (out_dir / "serverbox.alpha.fsba").write_bytes(valid_fsba)
            self.assertEqual(outdated(), [])

            # Corrupt archive and missing manifest.json must be reported, not raise.
            (out_dir / "serverbox.alpha.fsba").write_bytes(b"not-a-gzip")
            self.assertEqual(len(outdated()), 1)
            self.assertIn("unreadable archive", outdated()[0])

            no_manifest = io.BytesIO()
            with tarfile.open(fileobj=no_manifest, mode="w:gz") as tf:
                ti = tarfile.TarInfo("backend.wasm")
                ti.size = 4
                tf.addfile(ti, io.BytesIO(b"\x00asm"))
            (out_dir / "serverbox.alpha.fsba").write_bytes(no_manifest.getvalue())
            self.assertEqual(len(outdated()), 1)
            self.assertIn("unreadable archive", outdated()[0])

            # Archive containing only manifest.json (missing backend.wasm) must be flagged.
            manifest_only = io.BytesIO()
            with tarfile.open(fileobj=manifest_only, mode="w:gz") as tf:
                ti = tarfile.TarInfo("manifest.json")
                ti.size = len(manifest)
                tf.addfile(ti, io.BytesIO(manifest))
            (out_dir / "serverbox.alpha.fsba").write_bytes(manifest_only.getvalue())
            self.assertEqual(len(outdated()), 1)
            self.assertIn("unreadable archive", outdated()[0])

            # Non-regular or empty backend.wasm must be flagged.
            empty_wasm = pd.pack_fsba(pkg_dir, files={"manifest.json": manifest, "backend.wasm": b""})
            (out_dir / "serverbox.alpha.fsba").write_bytes(empty_wasm)
            self.assertEqual(len(outdated()), 1)
            self.assertIn("unreadable archive", outdated()[0])

            symlink_wasm = io.BytesIO()
            with tarfile.open(fileobj=symlink_wasm, mode="w:gz") as tf:
                ti = tarfile.TarInfo("manifest.json")
                ti.size = len(manifest)
                tf.addfile(ti, io.BytesIO(manifest))
                sym = tarfile.TarInfo("backend.wasm")
                sym.type = tarfile.SYMTYPE
                sym.linkname = "manifest.json"
                tf.addfile(sym)
            (out_dir / "serverbox.alpha.fsba").write_bytes(symlink_wasm.getvalue())
            self.assertEqual(len(outdated()), 1)
            self.assertIn("unreadable archive", outdated()[0])

            # Desk archives also require ui/index.html as a regular file.
            desk_out = root / "desk_out"
            desk_out.mkdir()
            desk_dir = root / "desk" / "apps"
            desk_pkg = desk_dir / "alpha"
            desk_pkg.mkdir(parents=True)
            (desk_pkg / "manifest.json").write_bytes(manifest)
            (desk_out / "serverbox.alpha.fsba").write_bytes(valid_fsba)
            desk_missing_ui = pd._outdated_packages(desk_dir, desk_out, is_desk=True, repo_root=root)
            self.assertEqual(len(desk_missing_ui), 1)
            self.assertIn("unreadable archive", desk_missing_ui[0])
            desk_complete = pd.pack_fsba(
                desk_pkg,
                files={
                    "manifest.json": manifest,
                    "backend.wasm": b"\x00asm\x01\x00\x00\x00",
                    "ui/index.html": b"<!doctype html>",
                },
            )
            (desk_out / "serverbox.alpha.fsba").write_bytes(desk_complete)
            self.assertEqual(
                pd._outdated_packages(desk_dir, desk_out, is_desk=True, repo_root=root),
                [],
            )

            # Wrong package ID (publisher.name mismatch) at the same version must be flagged.
            wrong_id_manifest = manifest.replace(b'"alpha"', b'"other"')
            wrong_id_fsba = pd.pack_fsba(
                pkg_dir,
                files={"backend.wasm": b"\x00asm\x01\x00\x00\x00", "manifest.json": wrong_id_manifest},
            )
            (out_dir / "serverbox.alpha.fsba").write_bytes(wrong_id_fsba)
            self.assertEqual(
                outdated(),
                ["serverbox.alpha: archive id 'serverbox.other', expected 'serverbox.alpha'"],
            )

            # Stale archive for a removed plugin must be flagged.
            (out_dir / "serverbox.alpha.fsba").write_bytes(valid_fsba)
            (out_dir / "serverbox.removed.fsba").write_bytes(valid_fsba)
            self.assertEqual(
                outdated(),
                ["serverbox.removed: stale archive not in plugins/"],
            )
            (out_dir / "serverbox.removed.fsba").unlink()

            # Same-version content drift against pinned prebuilt.json must be flagged
            # when source inputs match prebuilt.json, skipped when BUILD_FROM_SOURCE=1,
            # and allowed when local source differs.
            inputs_b3 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=False)
            alt_files = {"backend.wasm": b"\x00asm\x01\x00\x00\x01", "manifest.json": manifest}
            alt_fsba = pd.pack_fsba(pkg_dir, files=alt_files)
            pd._write_prebuilt_manifest(
                base_dir,
                {
                    "serverbox.alpha": {
                        "version": "0.1.0",
                        "url": "serverbox.alpha-0.1.0.fsba",
                        "blake3": pd._blake3_hex(alt_fsba),
                        "outputBlake3": pd._blake3_hex(alt_fsba),
                        "inputsBlake3": inputs_b3,
                    }
                },
            )
            self.assertEqual(
                outdated(),
                ["serverbox.alpha: content differs from prebuilt 0.1.0"],
            )
            with mock.patch.dict(os.environ, {"BUILD_FROM_SOURCE": "1"}, clear=False):
                self.assertEqual(outdated(), [])
            (pkg_dir / "src" / "lib.rs").write_text("// local edit\n", encoding="utf-8")
            self.assertEqual(outdated(), [])
            (out_dir / "serverbox.alpha.fsba").write_bytes(alt_fsba)
            self.assertEqual(outdated(), [])

            # Version mismatch is still reported.
            (pkg_dir / "manifest.json").write_bytes(manifest.replace(b"0.1.0", b"0.2.0"))
            self.assertEqual(outdated(), ["serverbox.alpha: 0.1.0, 0.2.0 in the source"])

    def test_download_budget_bounds_trickled_headers_and_slow_redirects(self) -> None:
        # 1. Server trickling response headers 1 byte at a time must stop at the total budget.
        def accept_trickle_headers(srv: socket.socket) -> None:
            with contextlib.suppress(OSError):
                conn, _ = srv.accept()
                with conn:
                    conn.recv(4096)
                    conn.sendall(b"HTTP/1.1 200 OK\r\nX-Slow: ")
                    for _ in range(200):
                        conn.sendall(b"a")
                        time.sleep(0.05)

        srv = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(srv.close)
        threading.Thread(target=accept_trickle_headers, args=(srv,), daemon=True).start()
        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "time for all downloads"):
            pd._download_prebuilt_bytes(
                f"http://127.0.0.1:{srv.getsockname()[1]}/hdr.fsba",
                budget=pd._DownloadBudget(total=0.5, read=5.0),
            )
        self.assertLess(time.monotonic() - started, 2.0)

        # 2. Slow redirect followed by a hanging target must still respect the total budget.
        silent = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(silent.close)
        silent_port = silent.getsockname()[1]

        class SlowRedirect(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                time.sleep(0.35)
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{silent_port}/hang.fsba")
                self.end_headers()

            def log_message(self, *args: object) -> None:
                pass

        httpd = socketserver.ThreadingTCPServer(("127.0.0.1", 0), SlowRedirect)
        httpd.daemon_threads = True
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "time for all downloads"):
            pd._download_prebuilt_bytes(
                f"http://127.0.0.1:{httpd.server_address[1]}/go.fsba",
                budget=pd._DownloadBudget(total=0.7, read=5.0),
            )
        self.assertLess(time.monotonic() - started, 2.0)

        # 3. 301/303/307/308 redirects with a slow/stalled body must close fp
        # immediately rather than draining the body before following Location.
        class FastTarget(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                body = b"redirect-target-ok"
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args: object) -> None:
                pass

        target_srv = socketserver.ThreadingTCPServer(("127.0.0.1", 0), FastTarget)
        target_srv.daemon_threads = True
        threading.Thread(target=target_srv.serve_forever, daemon=True).start()
        self.addCleanup(target_srv.server_close)
        self.addCleanup(target_srv.shutdown)
        target_url = f"http://127.0.0.1:{target_srv.server_address[1]}/ok.fsba"

        for code in (301, 303, 307, 308):
            def accept_stalled_redirect(srv_sock: socket.socket, status: int = code) -> None:
                with contextlib.suppress(OSError):
                    conn, _ = srv_sock.accept()
                    with conn:
                        conn.recv(4096)
                        conn.sendall(
                            f"HTTP/1.1 {status} Redirect\r\n"
                            f"Location: {target_url}\r\n"
                            f"Content-Length: 1000000\r\n"
                            f"\r\n".encode("ascii")
                        )
                        # Hold socket open without sending body; handler must close it.
                        time.sleep(2.0)

            r_srv = socket.create_server(("127.0.0.1", 0))
            self.addCleanup(r_srv.close)
            threading.Thread(target=accept_stalled_redirect, args=(r_srv,), daemon=True).start()
            started = time.monotonic()
            got = pd._download_prebuilt_bytes(
                f"http://127.0.0.1:{r_srv.getsockname()[1]}/go.fsba",
                budget=pd._DownloadBudget(total=1.0, read=1.0),
            )
            self.assertEqual(got, b"redirect-target-ok")
            self.assertLess(time.monotonic() - started, 0.8)

    def test_download_retries_truncated_body_and_enforces_budget_during_read(self) -> None:
        calls = {"n": 0}

        class TruncateThenOk(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                calls["n"] += 1
                self.send_response(200)
                self.send_header("Content-Length", "10")
                self.end_headers()
                if calls["n"] == 1:
                    self.wfile.write(b"1234")
                else:
                    self.wfile.write(b"0123456789")

            def log_message(self, *args: object) -> None:
                pass

        httpd = socketserver.ThreadingTCPServer(("127.0.0.1", 0), TruncateThenOk)
        httpd.daemon_threads = True
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        data = pd._download_prebuilt_bytes(
            f"http://127.0.0.1:{httpd.server_address[1]}/a.fsba",
            budget=pd._DownloadBudget(total=10, read=2),
        )
        self.assertEqual(data, b"0123456789")
        self.assertEqual(calls["n"], 2)

        # Oversized Content-Length fails fast without retrying.
        cl_calls = {"n": 0}

        class TooLarge(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                cl_calls["n"] += 1
                self.send_response(200)
                self.send_header("Content-Length", "9999")
                self.end_headers()

            def log_message(self, *args: object) -> None:
                pass

        httpd2 = socketserver.ThreadingTCPServer(("127.0.0.1", 0), TooLarge)
        httpd2.daemon_threads = True
        threading.Thread(target=httpd2.serve_forever, daemon=True).start()
        self.addCleanup(httpd2.server_close)
        self.addCleanup(httpd2.shutdown)
        with self.assertRaisesRegex(RuntimeError, "exceeded 100 bytes"):
            pd._download_prebuilt_bytes(
                f"http://127.0.0.1:{httpd2.server_address[1]}/big.fsba",
                max_bytes=100,
                budget=pd._DownloadBudget(total=10, read=2),
            )
        self.assertEqual(cl_calls["n"], 1)

    def test_write_prebuilt_preserves_custom_base_url_on_merge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            custom_url = "https://mirror.example.com/plugins/"
            pd._write_prebuilt_manifest(pdir, {"serverbox.a": {"version": "1.0.0"}}, base_url=custom_url)
            pd._write_prebuilt_manifest(pdir, {"serverbox.b": {"version": "2.0.0"}}, merge_existing=True)
            loaded_url, pkgs = pd._load_prebuilt_manifest(pdir)
            self.assertEqual(loaded_url, custom_url)
            self.assertEqual(sorted(pkgs.keys()), ["serverbox.a", "serverbox.b"])

    @staticmethod
    def _docker_args(*, is_store: bool, **changed: object) -> argparse.Namespace:
        ns = argparse.Namespace(
            sign=False,
            write_prebuilt=False,
            no_desk=True,
            desk_dir=None,
            skip_ui=True,
            offline=False,
            toolchain="1.100.1",
            key_id=pd.DEFAULT_SIGNING_KEY_ID,
            out_dir=REPO_ROOT / "dist" / "plugins",
            plugins_dir=REPO_ROOT / "plugins",
            builder_image=pd.DEFAULT_BUILDER_IMAGE,
            ui_builder_image=pd.DEFAULT_UI_BUILDER_IMAGE,
            prebuilt_url=None,
            only=None,
        )
        if is_store:
            ns.signed = False
        else:
            ns.write_signatures = False
            ns.emit_listings = None
            ns.no_signature = False
            ns.skip_verify_signature = False
        for name, value in changed.items():
            setattr(ns, name, value)
        return ns

    def test_the_build_container_never_gets_the_signing_key(self) -> None:
        fake_res = subprocess.CompletedProcess(args=["docker"], returncode=0)
        with (
            mock.patch.dict(os.environ, {"SBM_APP_SIGNING_KEY": "the-key"}),
            mock.patch.object(pd.subprocess, "run", return_value=fake_res) as run_mock,
        ):
            for is_store, changed in (
                (True, {"signed": True}),
                (True, {"signed": True, "write_prebuilt": True}),
                (False, {}),
            ):
                self.assertEqual(
                    pd._run_build_in_docker(
                        self._docker_args(is_store=is_store, **changed), is_desk=False, is_store=is_store
                    ),
                    0,
                )
                command = run_mock.call_args.args[0]
                self.assertNotIn("SIGNING_KEY", " ".join(command))
                self.assertNotIn("SBM_APP_SIGNING_KEY", run_mock.call_args.kwargs["env"])
                self.assertEqual("--signed" in command[-1].split(), "signed" in changed)

            # Asked to sign in there, it refuses and names the way that keeps the key out.
            run_mock.reset_mock()
            for is_store, changed in ((True, {"sign": True}), (False, {"sign": True}), (False, {"write_signatures": True})):
                with self.assertRaisesRegex(RuntimeError, "sign-listings"):
                    pd._run_build_in_docker(
                        self._docker_args(is_store=is_store, **changed), is_desk=False, is_store=is_store
                    )
            run_mock.assert_not_called()

    def test_build_store_signed_and_write_prebuilt_key_guards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pdir = root / "plugins"
            plugin = pdir / "alpha"
            plugin.mkdir(parents=True)
            (plugin / "manifest.json").write_text(
                json.dumps({
                    "publisher": "serverbox",
                    "name": "alpha",
                    "version": "1.0.0",
                    "api": 2,
                    "kind": "wasm",
                    "title": {"en": "Alpha"},
                    "description": {"en": "Alpha plugin"},
                }),
                encoding="utf-8",
            )
            wasm_file = plugin / "backend.wasm"
            out_dir = root / "out"

            def _make_wasm(*_a: object, **_kw: object) -> Path:
                wasm_file.write_bytes(b"\x00asm\x01\x00\x00\x00")
                return wasm_file

            def _run_store(extra_args: list[str], verify_side_effect: object = None) -> int:
                argv = [
                    "plugin-dev.py",
                    "build-store",
                    "--plugins-dir",
                    str(pdir),
                    "--out-dir",
                    str(out_dir),
                    "--no-desk",
                    *extra_args,
                ]
                with (
                    mock.patch.object(sys, "argv", argv),
                    mock.patch.object(pd, "build_wasm", side_effect=_make_wasm),
                    mock.patch.object(pd, "_check_wasm_no_host_paths"),
                    mock.patch.object(pd, "_verify_fsba_bytes_signature", side_effect=verify_side_effect),
                    mock.patch.object(pd, "_load_signing_key_der") as load_key_mock,
                    mock.patch.object(pd, "_write_prebuilt_manifest"),
                ):
                    try:
                        return pd.main()
                    finally:
                        load_key_mock.assert_not_called()

            # --sign conflicts with --signed and --write-prebuilt even outside --docker.
            with self.assertRaisesRegex(RuntimeError, "cannot be combined"):
                _run_store(["--sign", "--signed"])
            with self.assertRaisesRegex(RuntimeError, "cannot be combined"):
                _run_store(["--sign", "--write-prebuilt"])

            # Missing SIGNATURE fails under --signed.
            with self.assertRaisesRegex(RuntimeError, "--signed requires a valid committed SIGNATURE"):
                _run_store(["--signed"])

            # Valid SIGNATURE with matching key passes, writes signedBy, and never loads the private key.
            (plugin / "SIGNATURE").write_text(
                json.dumps({"key": pd.DEFAULT_SIGNING_KEY_ID, "signature": "AA=="}),
                encoding="utf-8",
            )
            self.assertEqual(_run_store(["--signed"]), 0)
            index = json.loads((out_dir / "index.json").read_text(encoding="utf-8"))
            self.assertEqual(index["plugins"][0]["signedBy"], pd.DEFAULT_SIGNING_KEY_ID)

            # Tampered / unverifiable SIGNATURE fails under --signed.
            with self.assertRaisesRegex(RuntimeError, "bad signature"):
                _run_store(["--signed"], verify_side_effect=RuntimeError("bad signature"))

            # Valid SIGNATURE for a different key fails under --signed AND under --write-prebuilt alone.
            (plugin / "SIGNATURE").write_text(
                json.dumps({"key": "other-key", "signature": "AA=="}),
                encoding="utf-8",
            )
            with self.assertRaisesRegex(RuntimeError, "--signed requires a valid committed SIGNATURE"):
                _run_store(["--signed"])
            with self.assertRaisesRegex(RuntimeError, "--write-prebuilt requires a valid committed SIGNATURE"):
                _run_store(["--write-prebuilt"])

    def test_build_from_source_env_and_write_prebuilt_guards(self) -> None:
        env = dict(os.environ, BUILD_FROM_SOURCE="1")
        res = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), "build-bundled", "--prebuilt-only"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("BUILD_FROM_SOURCE", res.stderr)

        # --write-prebuilt with --no-signature must fail fast.
        res2 = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), "build-bundled", "--write-prebuilt", "--no-signature"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn("--write-prebuilt", res2.stderr)

        # --write-prebuilt with --sign (without --write-signatures) must fail fast.
        res3 = subprocess.run(
            [sys.executable, str(SCRIPT_PATH), "build-bundled", "--write-prebuilt", "--sign"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertNotEqual(res3.returncode, 0)
        self.assertIn("--write-signatures", res3.stderr)


if __name__ == "__main__":
    unittest.main()
