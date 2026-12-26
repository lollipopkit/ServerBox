//! A plugin approved to is asked before an action, and one that fails counts as
//! its manifest says.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};
use tempfile::tempdir;

use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::guards::{GuardedAction, PowerAction, TargetAction};
use sbm_app_runtime::manager::{ManagerError, PluginManager};
use sbm_app_runtime::package::PackageError;
use sbm_app_runtime::runtime::PureSpecHost;

/// A component that exports nothing: the preamble alone.
const MUTE: &[u8] = b"\0asm\x0d\0\x01\0";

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

fn manifest(name: &str, guards: Value) -> String {
    json!({ "publisher": "example", "name": name, "version": "1.0.0", "api": 2, "kind": "wasm",
            "title": { "en": name, "de": format!("{name} (de)") },
            "permissions": ["process", "root", "network", "guard"], "guards": guards })
    .to_string()
}

#[tokio::test]
async fn those_approved_to_are_asked_and_a_failure_is_what_the_manifest_says() {
    let mgr = PluginManager::with_engine(tempdir().unwrap().keep(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap();
    let mount = |name: &str, wasm: &[u8], guards: Value, approved: bool| {
        let dir = tempdir().unwrap().keep();
        std::fs::write(dir.join("backend.wasm"), wasm).unwrap();
        std::fs::write(dir.join("manifest.json"), manifest(name, guards)).unwrap();
        mgr.mount_dev_dir(dir, "en", approved)
    };
    let all = ["container", "power", "file-delete", "stack"];
    let wasm = probe_wasm();
    mount("open", &wasm, json!({ "actions": all, "timeoutMs": 500 }), true).unwrap();
    mount("strict", &wasm, json!({ "actions": ["container"], "timeoutMs": 500, "onFailure": "deny" }), true).unwrap();
    mount("unasked", &wasm, json!({ "actions": all, "onFailure": "deny" }), false).unwrap();
    let mute = mount("mute", MUTE, json!({ "actions": all }), true);
    assert!(matches!(mute, Err(ManagerError::Package(PackageError::InvalidManifest(why))) if why.contains("sbm:app/guards")));

    let container = |target: &str| GuardedAction::Container(TargetAction { target: target.into(), action: "stop".into() });
    let ask = async |action: GuardedAction, excluded: &[&str]| {
        let excluded: BTreeSet<String> = excluded.iter().map(|id| id.to_string()).collect();
        let objections = mgr.guard("s", &action, Some(&excluded), "de", |_, _, _| Arc::new(PureSpecHost)).await;
        objections.iter().map(|o| o.to_string()).collect::<Vec<_>>()
    };
    let refused = |name: &str, what: &str| format!("refused by {name} (de): {what} on s");

    assert_eq!(ask(container("web"), &[]).await, Vec::<String>::new());
    assert_eq!(ask(container("kept"), &[]).await, [refused("open", "container stop kept"), refused("strict", "container stop kept")]);
    assert_eq!(ask(container("kept"), &["example.open"]).await, [refused("strict", "container stop kept")]);
    assert_eq!(ask(GuardedAction::Power(PowerAction::Reboot), &[]).await, [refused("open", "reboot")]);
    assert_eq!(ask(GuardedAction::Power(PowerAction::Suspend), &[]).await, Vec::<String>::new());
    let paths = vec!["/a".to_string(), "/b.keep".to_string()];
    assert_eq!(ask(GuardedAction::FileDelete(paths), &[]).await, [refused("open", "delete /b.keep")]);

    // Neither answers: one lets it be done and is turned off for it in the end,
    // the other refuses and goes on being asked.
    for target in ["error", "trap", "spin", "trap", "trap", "trap", "trap"] {
        assert_eq!(ask(container(target), &[]).await, ["refused: strict (de) did not answer"], "{target}");
    }
    let enabled = |id: &str| mgr.list("en").iter().find(|p| p.id == id).unwrap().enabled;
    assert_eq!((enabled("example.open"), enabled("example.strict")), (false, true));
    assert_eq!(ask(container("kept"), &[]).await, [refused("strict", "container stop kept")]);
}
