//! The macOS app is signed with the hardened runtime, under which executing a
//! page the process wrote is a SIGKILL. An ad-hoc or unsigned build never sees
//! that, so this test signs a copy of itself the way the release is signed.
#![cfg(all(target_os = "macos", feature = "pulley"))]

use std::path::PathBuf;
use std::process::Command;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use tempfile::tempdir;

use sbm_app_runtime::runtime::{AppHost, ComponentBackend, ExportKind};

struct NoHost;

#[async_trait]
impl AppHost for NoHost {}

fn probe_wasm() -> Vec<u8> {
    let probe_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../monitor/tests/apps/probe");
    let wasm_path = probe_dir.join("target/wasm32-wasip2/release/sbm_app_probe.wasm");
    if !wasm_path.exists() {
        let status = Command::new("cargo")
            .args(["build", "--release", "--target", "wasm32-wasip2"])
            .current_dir(&probe_dir)
            .status()
            .expect("cargo build probe wasm");
        assert!(status.success(), "building sbm_app_probe failed");
    }
    std::fs::read(&wasm_path).expect("read sbm_app_probe.wasm")
}

/// Run by the test below, in the signed copy.
#[tokio::test]
#[ignore]
async fn shared_engine_runs_a_plugin() {
    let cache = tempdir().unwrap();
    let backend = ComponentBackend::load(&probe_wasm(), "hardened-runtime", cache.path()).unwrap();
    let args = json!({
        "text": "hi",
        "count": 1,
        "tags": [],
        "maybeNote": null,
        "shade": "light",
        "shape": { "tag": "circle", "val": 3 },
    });
    let out = backend
        .invoke(ExportKind::Api, "echo", &args, vec![], Arc::new(NoHost), None)
        .await
        .unwrap();
    assert_eq!(out["text"], "hi");
}

#[test]
fn plugins_run_under_the_hardened_runtime() {
    probe_wasm();
    let dir = tempdir().unwrap();
    let signed = dir.path().join("hardened");
    std::fs::copy(std::env::current_exe().unwrap(), &signed).unwrap();
    let sign = Command::new("codesign")
        .args(["--force", "--sign", "-", "--options", "runtime"])
        .arg(&signed)
        .output()
        .unwrap();
    assert!(sign.status.success(), "{}", String::from_utf8_lossy(&sign.stderr));

    let run = Command::new(&signed)
        .args(["--exact", "shared_engine_runs_a_plugin", "--ignored"])
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&run.stdout);
    assert!(
        run.status.success() && stdout.contains("1 passed"),
        "{}\n{stdout}\n{}",
        run.status,
        String::from_utf8_lossy(&run.stderr),
    );
}
