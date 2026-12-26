//! A component that keeps running out of memory is turned off, stays off over a
//! restart, and runs again once it is turned on or replaced.

mod common;

use std::path::Path;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::json;
use tempfile::tempdir;

use sbm_app_runtime::breaker::{FaultKind, TRIP_AFTER, Tripped};
use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::manager::{InvokeFailure, ManagerError, PluginManager};
use sbm_app_runtime::runtime::{AppHost, ExportKind};

use common::probe_wasm;

struct Host;

#[async_trait]
impl AppHost for Host {}

async fn call(mgr: &PluginManager, method: &str) -> Result<serde_json::Value, InvokeFailure> {
    mgr.invoke("example.probe", ExportKind::Api, method, &json!({}), Arc::new(Host)).await
}

fn manager(root: &Path) -> PluginManager {
    PluginManager::with_engine(root.to_path_buf(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap()
}

#[tokio::test]
async fn a_plugin_that_keeps_trapping_is_turned_off() {
    let dev = tempdir().unwrap();
    let manifest = json!({
        "publisher": "example", "name": "probe", "version": "1.0.0", "api": 2, "kind": "wasm",
        "title": "Probe", "permissions": ["process", "root", "network"],
    });
    std::fs::write(dev.path().join("manifest.json"), manifest.to_string()).unwrap();
    std::fs::write(dev.path().join("backend.wasm"), probe_wasm()).unwrap();
    let root = tempdir().unwrap();
    let mgr = manager(root.path());
    mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true).unwrap();

    // Its own refusal is an answer, and starts the count over.
    for _ in 1..TRIP_AFTER {
        assert!(call(&mgr, "grow").await.is_err());
    }
    assert!(call(&mgr, "refuse").await.is_err());
    for _ in 1..TRIP_AFTER {
        assert!(call(&mgr, "grow").await.is_err());
    }
    assert!(mgr.list("en")[0].enabled);
    assert!(call(&mgr, "grow").await.is_err());

    let why = Some(Tripped { entry: ExportKind::Api, fault: FaultKind::Trap });
    let off = &mgr.list("en")[0];
    assert_eq!((off.enabled, off.tripped), (false, why));
    let refused = call(&mgr, "refuse").await;
    assert!(matches!(refused, Err(InvokeFailure::Manager(ManagerError::Disabled(_)))), "{refused:?}");

    // Still off, and still known why, after a restart.
    drop(mgr);
    let mgr = manager(root.path());
    let off = &mgr.list("en")[0];
    assert_eq!((off.enabled, off.tripped), (false, why));

    mgr.set_enabled("example.probe", true, "en").unwrap();
    let on = &mgr.list("en")[0];
    assert_eq!((on.enabled, on.tripped), (true, None));

    // Turned off by a person: a reload leaves it off. By the host: new code runs.
    mgr.set_enabled("example.probe", false, "en").unwrap();
    assert!(!mgr.reload("example.probe", "en").unwrap().enabled);
    mgr.set_enabled("example.probe", true, "en").unwrap();
    for _ in 0..TRIP_AFTER {
        assert!(call(&mgr, "grow").await.is_err());
    }
    assert!(!mgr.list("en")[0].enabled);
    let reloaded = mgr.reload("example.probe", "en").unwrap();
    assert_eq!((reloaded.enabled, reloaded.tripped), (true, None));
}
