#!/usr/bin/env python3
"""Unit tests for BLAKE3 hashing, BLAKE3SUMS verification, and prebuilt fetch-or-build in scripts/plugin-dev.py."""

from __future__ import annotations

import http.server
import importlib.util
import json
import os
import shutil
import socketserver
import subprocess
import sys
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
    hits: list[str] = []

    def do_GET(self) -> None:
        self.hits.append(self.path)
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


class Blake3Tests(unittest.TestCase):
    def test_official_vectors(self) -> None:
        # Official BLAKE3 test vectors (empty, 1-byte, 64-byte, 1024-byte, 1025-byte).
        self.assertEqual(
            pd._blake3_hex(b""),
            "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262",
        )
        self.assertEqual(
            pd._blake3_hex(bytes([0])),
            "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213",
        )
        self.assertEqual(
            pd._blake3_hex(bytes(i % 251 for i in range(64))),
            "4eed7141ea4a5cd4b788606bd23f46e212af9cacebacdc7d1f4c6dc7f2511b98",
        )
        self.assertEqual(
            pd._blake3_hex(bytes(i % 251 for i in range(1024))),
            "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7",
        )
        self.assertEqual(
            pd._blake3_hex(bytes(i % 251 for i in range(1025))),
            "d00278ae47eb27b34faecf67b4fe263f82d5412916c1ffd97c8cb7fb814b8444",
        )

    def test_streaming_matches_oneshot(self) -> None:
        data = bytes((i * 131 + 17) & 0xFF for i in range(7777))
        h = pd._Blake3Hasher()
        for off in range(0, len(data), 97):
            h.update(data[off : off + 97])
        self.assertEqual(h.hexdigest(), pd._blake3_hex(data))

    def test_verify_blake3sums_file(self) -> None:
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


class PrebuiltTests(unittest.TestCase):
    def _make_fake_repo(self, root: Path, *, is_desk: bool = False) -> tuple[Path, Path]:
        (root / "LICENSE").write_text("GPL-3.0\n", encoding="utf-8")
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

    def test_inputs_blake3_tracks_sources_and_ignores_build_artifacts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base_dir, pkg_dir = self._make_fake_repo(root, is_desk=True)
            h0 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)

            # Build artifacts and prebuilt.json must NOT affect inputsBlake3.
            (pkg_dir / "target").mkdir()
            (pkg_dir / "target" / "junk.wasm").write_bytes(b"123")
            (pkg_dir / "scratch.fsba").write_bytes(b"456")
            (base_dir / "prebuilt.json").write_text("{}", encoding="utf-8")
            self.assertEqual(pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True), h0)

            # Editing UI, Rust source, shared SDK, or SIGNATURE MUST invalidate inputsBlake3.
            (pkg_dir / "ui" / "App.svelte").write_text("<span/>\n", encoding="utf-8")
            h1 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h1, h0)

            (root / "crates" / "sbm_plugin_sdk" / "lib.rs").write_text("// changed\n", encoding="utf-8")
            h2 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h2, h1)

            (pkg_dir / "SIGNATURE").write_text('{"key":"k","signature":"BBBB"}\n', encoding="utf-8")
            h3 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=True)
            self.assertNotEqual(h3, h2)

    def test_validate_prebuilt_url_rejects_non_https(self) -> None:
        pd._validate_prebuilt_url("https://serverbox.lollipopkit.com/plugins/a.fsba")
        pd._validate_prebuilt_url("http://127.0.0.1:8080/a.fsba")
        pd._validate_prebuilt_url("http://localhost:8080/a.fsba")
        with self.assertRaises(RuntimeError):
            pd._validate_prebuilt_url("http://evil.example.com/a.fsba")
        with self.assertRaises(RuntimeError):
            pd._validate_prebuilt_url("file:///etc/passwd")

    def test_prebuilt_fetch_cache_invalidation_and_tamper_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            base_dir, pkg_dir = self._make_fake_repo(root, is_desk=False)
            out_dir = root / "out"
            # Pack a valid archive whose embedded SIGNATURE matches pkg_dir/SIGNATURE.
            files = {
                "manifest.json": (pkg_dir / "manifest.json").read_bytes(),
                "backend.wasm": b"\x00asm\x01\x00\x00\x00",
                "LICENSE": (root / "LICENSE").read_bytes(),
                "SIGNATURE": (pkg_dir / "SIGNATURE").read_bytes(),
            }
            fsba = pd.pack_fsba(pkg_dir, files=files)
            fsba_b3 = pd._blake3_hex(fsba)
            inputs_b3 = pd._compute_package_inputs_blake3(root, pkg_dir, is_desk=False)
            pd._write_prebuilt_manifest(
                base_dir,
                {
                    "serverbox.alpha": {
                        "version": "0.1.0",
                        "url": "serverbox.alpha-0.1.0.fsba",
                        "blake3": fsba_b3,
                        "inputsBlake3": inputs_b3,
                    }
                },
            )

            handler_cls = type(
                "TestHandler",
                (_ServingHandler,),
                {"files": {"/serverbox.alpha-0.1.0.fsba": fsba}, "hits": []},
            )
            httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
            port = httpd.server_address[1]
            thread = threading.Thread(target=httpd.serve_forever, daemon=True)
            thread.start()
            try:
                base_url = f"http://127.0.0.1:{port}/"
                # Mock OpenSSL ML-DSA-87 check since test uses a dummy signature.
                with mock.patch.object(pd, "_openssl_supports_mldsa87", return_value=False):
                    # 1. Cold fetch succeeds via HTTP and writes verified .fsba.
                    missing, expected = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, [])
                    self.assertEqual(len(handler_cls.hits), 1)
                    self.assertEqual((out_dir / "serverbox.alpha.fsba").read_bytes(), fsba)
                    self.assertEqual(expected, {(out_dir / "serverbox.alpha.fsba").resolve()})

                    # 2. Second run hits local output cache without making an HTTP request.
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, [])
                    self.assertEqual(len(handler_cls.hits), 1)

                    # 3. Tampered remote bytes fail BLAKE3 check and fall back cleanly.
                    (out_dir / "serverbox.alpha.fsba").unlink()
                    handler_cls.files["/serverbox.alpha-0.1.0.fsba"] = fsba + b"corrupt"
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])
                    self.assertFalse((out_dir / "serverbox.alpha.fsba").exists())

                    # 4. Restore good remote bytes, then edit local source -> inputsBlake3 mismatch!
                    handler_cls.files["/serverbox.alpha-0.1.0.fsba"] = fsba
                    (pkg_dir / "src" / "lib.rs").write_text("// edited locally\n", encoding="utf-8")
                    missing, _ = pd._try_fetch_prebuilt_packages(
                        root, base_dir, out_dir, ["alpha"], is_desk=False, base_url_override=base_url
                    )
                    self.assertEqual(missing, ["alpha"])
            finally:
                httpd.shutdown()
                httpd.server_close()

    def test_build_from_source_env_disables_prebuilt(self) -> None:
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


if __name__ == "__main__":
    unittest.main()
