#!/usr/bin/env python3
"""Tests for scripts/ci/plan_tests.py native-to-Dart test narrowing."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import plan_tests  # noqa: E402


class PlanTestsNativeNarrowingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tests = [
            t
            for t in plan_tests.git_files("test/*_test.dart")
            if not t.startswith("test/e2e/")
        ]

    def _select(self, paths: list[str]) -> list[str]:
        selected, _ = plan_tests.select_dart(self.tests, paths)
        return selected

    def test_sbm_native_selects_no_dart_tests(self) -> None:
        self.assertEqual(self._select(["crates/sbm_native/src/cpu.rs"]), [])

    def test_a_file_a_test_reads_selects_that_test_and_not_most_of_them(self) -> None:
        for path, test in {
            "monitor/src/api/ws/upgrade.rs": "test/unit/monitor/monitor_ws_frames_test.dart",
            "linux/packaging/flatpak/tech.lolli.toolbox.yml": "test/core/service/desktop_startup_test.dart",
            "scripts/release/prune_android_dev_plugins.dart": "test/unit/app/prune_android_dev_plugins_test.dart",
            "scripts/release/verify_android_version_codes.dart": "test/unit/app/verify_android_version_codes_test.dart",
            ".claude/skills/serverbox-help/SKILL.md": "test/unit/ai/builtin_skill_test.dart",
            "crates/sbm_app_runtime/tests/fixtures/ui_node_golden.json": "test/unit/plugin/ui_node_contract_test.dart",
        }.items():
            selected = self._select([path])
            self.assertIn(test, selected, path)
            self.assertLess(len(selected), 300, path)

        # Declared Flutter assets outside `assets/` must stay narrow and also
        # trigger `bundled_assets_test.dart`.
        skill_sel = self._select([".claude/skills/serverbox-help/SKILL.md"])
        self.assertIn("test/unit/app/bundled_assets_test.dart", skill_sel)
        self.assertLess(len(skill_sel), 20)

        # Dart scripts imported by tests should not pull in unrelated tests that
        # merely mention `'scripts'`.
        prune_sel = self._select(["scripts/release/prune_android_dev_plugins.dart"])
        self.assertNotIn("test/platform/macos_entitlements_test.dart", prune_sel)
        self.assertLess(len(prune_sel), 10)

    def test_sbm_mcp_narrows_to_app_mcp_tests(self) -> None:
        selected = self._select(
            [
                "crates/sbm_mcp/src/access.rs",
                "crates/sbm_mcp/src/catalog.rs",
                "crates/sbm_mcp/src/machine/tools.rs",
            ]
        )
        self.assertIn("test/unit/mcp/app_mcp_test.dart", selected)
        self.assertLess(len(selected), 80)

    def test_gone_sbm_mcp_paths_still_narrow_to_sbm_mcp(self) -> None:
        normal = self._select(["crates/sbm_mcp/src/access.rs"])
        self.assertEqual(self._select(["gone:crates/sbm_mcp/src/access.rs"]), normal)
        self.assertEqual(self._select(["gone:crates/sbm_mcp/Cargo.toml"]), normal)

    def test_cmd_rules_submodule_follows_sbm_mcp(self) -> None:
        mcp = self._select(["crates/sbm_mcp/src/access.rs"])
        self.assertEqual(self._select(["packages/cmd_rules/src/lib.rs"]), mcp)
        self.assertEqual(self._select(["packages/cmd_rules"]), mcp)

    def test_mosh_and_cloudflare_and_redfish_reach_api_callers(self) -> None:
        full = self._select(["crates/sbm_ffi/src/lib.rs"])
        mosh = self._select(["packages/mosh.rs"])
        cf = self._select(["crates/sbm_cloudflare/src/lib.rs"])
        redfish = self._select(["crates/sbm_redfish/src/lib.rs"])
        self.assertGreater(len(mosh), 0)
        self.assertGreater(len(cf), 0)
        self.assertIn("test/unit/virt/virt_provider_test.dart", redfish)
        self.assertLessEqual(len(mosh), len(full))
        self.assertLessEqual(len(cf), len(full))
        self.assertLessEqual(len(redfish), len(full))

    def test_ironrdp_narrows_to_remote_desktop_tests(self) -> None:
        sub = self._select(["third_party/ironrdp/crates/ironrdp-pdu/src/lib.rs"])
        bare = self._select(["third_party/ironrdp"])
        self.assertEqual(sub, bare)
        self.assertIn(
            "test/unit/remote_desktop/remote_desktop_transport_test.dart",
            sub,
        )
        self.assertLess(len(sub), 50)

    def test_sbm_fs_narrows_to_file_tests(self) -> None:
        selected = self._select(["crates/sbm_fs/src/lib.rs"])
        self.assertIn("test/unit/file/local_file_backend_test.dart", selected)
        self.assertIn("test/unit/file/local_files_test.dart", selected)
        self.assertLess(len(selected), 150)

    def test_sbm_virt_and_super_expansion(self) -> None:
        full = self._select(["crates/sbm_ffi/src/lib.rs"])
        virt = self._select(["crates/sbm_virt/src/backup.rs"])
        virt_model = self._select(["crates/sbm_ffi/src/api/virt_model.rs"])
        self.assertIn("test/unit/virt/virt_provider_test.dart", virt)
        self.assertIn("test/unit/virt/virt_provider_test.dart", virt_model)
        self.assertLess(len(virt), len(full))
        self.assertLessEqual(len(virt_model), len(virt))

    def test_digest_api_includes_global_rust_lib_route_id_tests(self) -> None:
        selected = self._select(["crates/sbm_ffi/src/api/digest.rs"])
        self.assertIn("test/unit/route/route_storage_test.dart", selected)
        self.assertIn("test/unit/route/route_convergence_test.dart", selected)
        self.assertIn("test/unit/server/server_share_test.dart", selected)

    def test_sbm_ffi_api_module_narrows(self) -> None:
        selected = self._select(["crates/sbm_ffi/src/api/app_mcp.rs"])
        self.assertIn("test/unit/mcp/app_mcp_test.dart", selected)
        self.assertLess(len(selected), 80)

    def test_sbm_ffi_core_mod_and_gone_api_fallback_to_all_api_tests(self) -> None:
        lib_sel = self._select(["crates/sbm_ffi/src/lib.rs"])
        mod_sel = self._select(["crates/sbm_ffi/src/api/mod.rs"])
        gen_sel = self._select(["crates/sbm_ffi/src/frb_generated.rs"])
        gone_sel = self._select(["gone:crates/sbm_ffi/src/api/deleted_mod.rs"])
        self.assertGreater(len(lib_sel), 400)
        self.assertIn("test/unit/app/build_constants_test.dart", lib_sel)
        self.assertIn("test/unit/store/sync_key_test.dart", lib_sel)
        self.assertEqual(lib_sel, mod_sel)
        self.assertEqual(lib_sel, gen_sel)
        self.assertEqual(lib_sel, gone_sel)
        self.assertEqual(self._select(["crates/sbm_ffi/src/api/sub/parser.rs"]), lib_sel)

    def test_cargo_manifests_and_hook_include_api_and_tailscale_tests(self) -> None:
        full_api = self._select(["crates/sbm_ffi/src/lib.rs"])
        ts = self._select(["native/tailscale/bridge.go"])
        expected = sorted(set(full_api) | set(ts))
        self.assertEqual(self._select(["Cargo.toml"]), expected)
        self.assertEqual(self._select(["Cargo.lock"]), expected)
        self.assertEqual(self._select(["hook/tailscale_build.dart"]), expected)
        self.assertEqual(self._select(["hook/build.dart"]), expected)
        env_sel = self._select(["hook/rust_build_environment.dart"])
        self.assertIn("test/platform/rust_build_environment_test.dart", env_sel)
        self.assertTrue(set(expected).issubset(env_sel))
        target_sel = self._select(["hook/deployment_target.dart"])
        self.assertIn("test/platform/deployment_target_test.dart", target_sel)
        self.assertTrue(set(expected).issubset(target_sel))

    def test_native_tailscale_selects_tailscale_tests_only(self) -> None:
        selected = self._select(["native/tailscale/bridge.go"])
        self.assertIn("test/widget/tailscale_pages_test.dart", selected)
        self.assertIn("test/unit/tailscale/tailcat_transport_test.dart", selected)
        self.assertNotIn("test/unit/mcp/app_mcp_test.dart", selected)
        self.assertLess(len(selected), 20)

    def test_unrelated_submodule_selects_nothing(self) -> None:
        self.assertEqual(self._select(["packages/webui/src/index.ts"]), [])

    def test_unknown_crate_falls_back_to_all_api_tests(self) -> None:
        unknown = self._select(["crates/sbm_future/src/lib.rs"])
        full = self._select(["crates/sbm_ffi/src/lib.rs"])
        self.assertEqual(unknown, full)

    def test_renamed_cargo_dep_and_nested_super_or_crate_api_refs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Cargo.toml").write_text(
                '[workspace]\nmembers = ["crates/c", "crates/b", "crates/d", "crates/sbm_ffi"]\n'
                '[workspace.dependencies]\nd_ws = { path = "crates/d", package = "crate_d" }\n',
                encoding="utf-8",
            )
            for name, body in {
                "c": '[package]\nname = "crate_c"\nversion = "0.1.0"\n',
                "d": '[package]\nname = "crate_d"\nversion = "0.1.0"\n',
                "b": (
                    '[package]\nname = "crate_b"\nversion = "0.1.0"\n'
                    '[dependencies]\nc_alias = { path = "../c", package = "crate_c" }\n'
                    'd_ws = { workspace = true }\n'
                ),
                "sbm_ffi": (
                    '[package]\nname = "sbm_ffi"\nversion = "0.1.0"\n'
                    '[dependencies]\nb_alias = { path = "../b", package = "crate_b" }\n'
                ),
            }.items():
                d = root / "crates" / name
                d.mkdir(parents=True)
                (d / "Cargo.toml").write_text(body, encoding="utf-8")
            api = root / "crates/sbm_ffi/src/api"
            api.mkdir(parents=True)
            (api / "base.rs").write_text("use b_alias::Thing;\n", encoding="utf-8")
            (api / "outer.rs").write_text(
                "use super::{sub::{x, y} as z, base};\n"
                "use crate::api::{other::{w}, nested_ref};\n",
                encoding="utf-8",
            )
            (api / "sub.rs").write_text("", encoding="utf-8")
            (api / "other.rs").write_text("", encoding="utf-8")
            (api / "nested_ref.rs").write_text("", encoding="utf-8")

            sources = {
                f"lib/src/rust/api/{n}.dart": ""
                for n in ("base", "outer", "sub", "other", "nested_ref")
            }
            native_map = plan_tests._load_native_api_map(sources, root=root)
            self.assertEqual(
                native_map["crate_to_apis"]["crate_b"],
                {
                    "lib/src/rust/api/base.dart",
                    "lib/src/rust/api/outer.dart",
                },
            )
            self.assertIn("crate_b", native_map["reverse_deps"]["crate_c"])
            self.assertIn("crate_b", native_map["reverse_deps"]["crate_d"])
            self.assertIn("sbm_ffi", native_map["reverse_deps"]["crate_b"])
            refs = plan_tests._extract_api_mod_refs(
                (api / "outer.rs").read_text(encoding="utf-8")
            )
            self.assertEqual(refs, {"sub", "base", "other", "nested_ref"})

    def test_lib_dart_change_and_deletion_select_arch_guardrails(self) -> None:
        for changed in (
            ["lib/main.dart"],
            ["lib/data/model/server/dist.dart"],
            ["gone:lib/data/model/server/dist.dart"],
        ):
            selected = self._select(changed)
            self.assertIn("test/unit/arch/paths_init_test.dart", selected, changed)
            self.assertIn(
                "test/unit/arch/route_registration_guard_test.dart",
                selected,
                changed,
            )
            self.assertIn("test/unit/arch/layer_dag_guard_test.dart", selected, changed)
            self.assertIn(
                "test/unit/arch/transport_failover_guard_test.dart",
                selected,
                changed,
            )

        # Updating the shared route registry triggers both the static arch guard
        # and the widget way-back suite without firing the widget suite on
        # unrelated lib/ edits.
        route_reg = self._select(["test/helpers/pushed_page_routes.dart"])
        self.assertIn("test/unit/arch/route_registration_guard_test.dart", route_reg)
        self.assertIn("test/widget/pushed_page_way_back_test.dart", route_reg)
        self.assertNotIn(
            "test/widget/pushed_page_way_back_test.dart",
            self._select(["lib/data/model/server/dist_license.dart"]),
        )

    def test_lib_dart_exact_path_literal_triggers_reading_test(self) -> None:
        edited = self._select(["lib/data/model/server/dist_license.dart"])
        self.assertIn("test/unit/server/dist_icon_test.dart", edited)
        self.assertNotIn("test/unit/mcp/app_mcp_test.dart", edited)
        self.assertLess(len(edited), 40)

        deleted = self._select(["gone:lib/data/model/server/dist_license.dart"])
        self.assertIn("test/unit/server/dist_icon_test.dart", deleted)
        self.assertIn("test/unit/arch/paths_init_test.dart", deleted)
        self.assertNotIn("test/unit/mcp/app_mcp_test.dart", deleted)
        self.assertLess(len(deleted), 20)

    def test_transitive_test_helper_reachability(self) -> None:
        tests = ["test/a_test.dart", "test/b_test.dart"]
        test_graph = {
            "test/a_test.dart": {"test/helpers/wrapper.dart"},
            "test/helpers/wrapper.dart": {"test/helpers/ts.dart"},
            "test/helpers/ts.dart": set(),
            "test/b_test.dart": set(),
        }
        self.assertEqual(
            plan_tests._reach(tests, test_graph, {"test/helpers/ts.dart"}),
            {"test/a_test.dart"},
        )


if __name__ == "__main__":
    unittest.main()
