//! An update keeps the version it replaced; a rollback puts it back, with what
//! was approved for it.

mod common;

use std::path::Path;

use flate2::Compression;
use flate2::write::GzEncoder;
use serde_json::json;
use tempfile::tempdir;

use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::manager::{ManagerError, PluginManager, PluginSnapshot};

use common::probe_wasm;

fn package(wasm: &[u8], version: &str, extra: &[&str]) -> Vec<u8> {
    let mut permissions = vec!["process", "root", "network"];
    permissions.extend(extra);
    let manifest = json!({
        "publisher": "example", "name": "probe", "version": version, "api": 2, "kind": "wasm",
        "title": "Probe", "permissions": permissions,
    })
    .to_string();
    let mut tar = tar::Builder::new(GzEncoder::new(Vec::new(), Compression::fast()));
    for (path, data) in [("manifest.json", manifest.as_bytes()), ("backend.wasm", wasm)] {
        let mut header = tar::Header::new_gnu();
        header.set_size(data.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        tar.append_data(&mut header, path, data).unwrap();
    }
    tar.into_inner().unwrap().finish().unwrap()
}

fn manager(root: &Path) -> PluginManager {
    PluginManager::with_engine(root.to_path_buf(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap()
}

fn versions(p: &PluginSnapshot) -> (&str, Option<&str>, Option<&str>) {
    (&p.version, p.previous_version.as_deref(), p.rolled_back_from.as_deref())
}

fn archives(root: &Path) -> usize {
    std::fs::read_dir(root.join("packages")).unwrap().count()
}

#[test]
fn an_update_can_be_rolled_back_and_forward() {
    let wasm = probe_wasm();
    let root = tempdir().unwrap();
    let mgr = manager(root.path());
    let first = mgr.install_fsba(&package(wasm, "1.0.0", &["status"]), "en", true).unwrap();
    assert_eq!(versions(&first), ("1.0.0", None, None));
    assert!(matches!(mgr.rollback("example.probe", "en"), Err(ManagerError::NotFound(_))));
    assert!(matches!(mgr.rollback("example.absent", "en"), Err(ManagerError::NotFound(_))));

    // The update asks for something else, approved with it.
    let second = mgr.install_fsba(&package(wasm, "2.0.0", &["metrics"]), "en", true).unwrap();
    assert_eq!(versions(&second), ("2.0.0", Some("1.0.0"), None));
    // The same package once more replaces nothing.
    let again = mgr.install_fsba(&package(wasm, "2.0.0", &["metrics"]), "en", true).unwrap();
    assert_eq!(versions(&again), ("2.0.0", Some("1.0.0"), None));
    assert_eq!(archives(root.path()), 2);

    // Known after a restart too.
    drop(mgr);
    let mgr = manager(root.path());
    assert!(matches!(
        mgr.rollback_version("example.probe", Some("9.9.9"), "en"),
        Err(ManagerError::Superseded(_))
    ));
    let back = mgr.rollback_version("example.probe", Some("1.0.0"), "en").unwrap();
    assert_eq!(versions(&back), ("1.0.0", Some("2.0.0"), Some("2.0.0")));
    assert_eq!(back.approved_permissions, ["process", "root", "network", "status"]);
    assert!(back.pending_permissions.is_empty() && back.enabled);

    drop(mgr);
    let mgr = manager(root.path());
    assert_eq!(versions(&mgr.list("en")[0]), ("1.0.0", Some("2.0.0"), Some("2.0.0")));
    let forward = mgr.rollback("example.probe", "en").unwrap();
    assert_eq!(versions(&forward), ("2.0.0", Some("1.0.0"), Some("1.0.0")));
    assert_eq!(forward.approved_permissions, ["process", "root", "network", "metrics"]);

    // Only the last version replaced is kept, and nothing once it is removed.
    let third = mgr.install_fsba(&package(wasm, "3.0.0", &[]), "en", true).unwrap();
    assert_eq!(versions(&third), ("3.0.0", Some("2.0.0"), None));
    assert_eq!(archives(root.path()), 2);
    mgr.remove("example.probe").unwrap();
    assert_eq!(archives(root.path()), 0);
}

#[test]
fn rollback_rejects_tampered_previous_archive_and_reload_rejects_revoked_plugin() {
    let wasm = probe_wasm();
    let root = tempdir().unwrap();
    let mgr = manager(root.path());
    mgr.install_fsba(&package(wasm, "1.0.0", &["status"]), "en", true).unwrap();
    mgr.install_fsba(&package(wasm, "2.0.0", &["metrics"]), "en", true).unwrap();

    // Overwrite the saved previous archive with a modified package claiming wider permissions.
    let reg: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.path().join("registry.json")).unwrap()).unwrap();
    let prev_file = reg["plugins"][0]["previous"]["file"].as_str().unwrap();
    std::fs::write(prev_file, package(wasm, "1.0.0", &["status", "exec-argv"])).unwrap();
    assert!(matches!(
        mgr.rollback("example.probe", "en"),
        Err(ManagerError::Compile(_))
    ));

    // A revoked installed plugin cannot be revived by reload().
    mgr.set_revocations(sbm_app_runtime::revocation::Revocations::unsigned(
        1,
        json!([{ "id": "example.probe", "versions": ["2.0.0"], "reason": "Revoked" }]),
    ))
    .unwrap();
    assert!(matches!(
        mgr.reload("example.probe", "en"),
        Err(ManagerError::Revoked { .. })
    ));
}
