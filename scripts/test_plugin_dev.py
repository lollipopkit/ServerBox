#!/usr/bin/env python3
"""Unit tests for BLAKE3 hashing, BLAKE3SUMS verification, and prebuilt fetch-or-build in scripts/plugin-dev.py."""

from __future__ import annotations

import argparse
import gzip
import http.server
import importlib.util
import io
import json
import os
import socketserver
import subprocess
import sys
import tarfile
import tempfile
import threading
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

    def test_inputs_blake3_tracks_sources_toolchain_script_and_missing_required(self) -> None:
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

            # Editing plugin-dev.py, UI, shared SDK, or SIGNATURE MUST invalidate inputsBlake3.
            (root / "scripts" / "plugin-dev.py").write_text("# modified build script\n", encoding="utf-8")
            h_script = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h_script, h0)

            (pkg_dir / "ui" / "App.svelte").write_text("<span/>\n", encoding="utf-8")
            h1 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h1, h_script)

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

    def test_write_prebuilt_preserves_custom_base_url_on_merge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            custom_url = "https://mirror.example.com/plugins/"
            pd._write_prebuilt_manifest(pdir, {"serverbox.a": {"version": "1.0.0"}}, base_url=custom_url)
            pd._write_prebuilt_manifest(pdir, {"serverbox.b": {"version": "2.0.0"}}, merge_existing=True)
            loaded_url, pkgs = pd._load_prebuilt_manifest(pdir)
            self.assertEqual(loaded_url, custom_url)
            self.assertEqual(sorted(pkgs.keys()), ["serverbox.a", "serverbox.b"])

    def test_docker_build_store_write_prebuilt_never_injects_signing_key(self) -> None:
        ns = argparse.Namespace(
            sign=True,
            write_prebuilt=True,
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
        fake_res = subprocess.CompletedProcess(args=["docker"], returncode=0)
        with (
            mock.patch.dict(os.environ, {}, clear=False),
            mock.patch.object(pd.subprocess, "run", return_value=fake_res) as run_mock,
        ):
            os.environ.pop("SBM_APP_SIGNING_KEY", None)
            rc = pd._run_build_in_docker(ns, is_desk=False, is_store=True)
        self.assertEqual(rc, 0)
        docker_cmd = run_mock.call_args.args[0]
        self.assertNotIn("SBM_APP_SIGNING_KEY", docker_cmd)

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
