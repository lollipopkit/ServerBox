//! What a component's calls used is counted by entry point, whichever way each
//! of them ended.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value, json};
use tempfile::tempdir;

use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::guards::{GuardedAction, PowerAction};
use sbm_app_runtime::runtime::{ComponentBackend, ExportKind, InvokeError, PureSpecHost};

fn probe_wasm() -> Vec<u8> {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let target = root.join("target/app-guests");
    let status = std::process::Command::new(env!("CARGO"))
        .args(["build", "--release", "--target", "wasm32-wasip2", "--manifest-path"])
        .arg(root.join("monitor/tests/apps/probe/Cargo.toml"))
        .arg("--target-dir")
        .arg(&target)
        .env_remove("RUSTFLAGS")
        .status()
        .expect("cargo");
    assert!(status.success(), "building the probe needs `rustup target add wasm32-wasip2`");
    std::fs::read(target.join("wasm32-wasip2/release/sbm_app_probe.wasm")).unwrap()
}

#[tokio::test]
async fn calls_are_counted_by_entry_point_and_by_how_they_ended() {
    let cache = tempdir().unwrap();
    let engine = build_engine(cfg!(feature = "pulley")).unwrap();
    let backend = ComponentBackend::load_with_engine(engine, &probe_wasm(), "usage", cache.path()).unwrap();
    let before = backend.usage();
    assert_eq!((before.peak_memory, before.entries.len()), (0, 0));

    let wall = Duration::from_millis(300);
    let call = async |kind: ExportKind, name: &str, args: Value| {
        backend.invoke_with_wall(kind, name, &args, vec![], Arc::new(PureSpecHost), None, wall).await
    };
    // An error of the plugin's own is an answer.
    assert!(matches!(call(ExportKind::Api, "refuse", json!({})).await, Err(InvokeError::App(_))));
    assert!(matches!(call(ExportKind::Api, "spin", json!({})).await, Err(InvokeError::DeadlineExceeded)));
    let action = GuardedAction::Power(PowerAction::Suspend);
    assert!(call(ExportKind::Guard, "check", action.params("s")).await.is_ok());
    // Nothing ran.
    assert!(matches!(call(ExportKind::Api, "nope", json!({})).await, Err(InvokeError::UnknownMethod)));

    let usage = backend.usage();
    let (api, guard) = (usage.entries[&ExportKind::Api], usage.entries[&ExportKind::Guard]);
    assert_eq!((usage.entries.len(), api.calls, api.unanswered), (2, 2, 1));
    assert_eq!((guard.calls, guard.unanswered), (1, 0));
    // The one that span ran for nearly all of its time.
    assert!(api.max_cpu_us > 150_000 && api.max_cpu_us <= api.cpu_us, "{api:?}");
    assert!(api.max_wall_us >= 300_000 && api.wall_us >= api.cpu_us, "{api:?}");
    assert!(guard.cpu_us < api.cpu_us, "{guard:?}");
    // Also of the one that never ended.
    assert!(usage.peak_memory >= 64 << 10, "{}", usage.peak_memory);
    let total = usage.total();
    assert_eq!((total.calls, total.unanswered, total.max_cpu_us), (3, 1, api.max_cpu_us));

    // A caller that goes away ends its call, which still counts.
    let gone = call(ExportKind::Api, "spin", json!({}));
    assert!(tokio::time::timeout(Duration::from_millis(50), gone).await.is_err());
    assert_eq!(backend.usage().entries[&ExportKind::Api].unanswered, 2);
}
