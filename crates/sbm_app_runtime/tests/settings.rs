//! A guest reads what was set, checked against its manifest, and nothing its
//! manifest does not name.

use std::path::PathBuf;
use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use tempfile::tempdir;

use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::manager::{InvokeFailure, PluginManager};
use sbm_app_runtime::runtime::{AppError, AppHost, ExportKind, InvokeError};
use sbm_app_runtime::settings::SettingDef;

struct Host(Vec<SettingDef>);

#[async_trait]
impl AppHost for Host {
    fn settings(&self) -> &[SettingDef] {
        &self.0
    }

    async fn setting(&self, key: &str, secret: bool) -> Result<Option<Value>, AppError> {
        assert_eq!(secret, key == "token");
        Ok(match key {
            "endpoint" => Some(json!("http://a")),
            // Out of the range this version takes.
            "every" => Some(json!(90)),
            "token" => Some(json!("s3cret")),
            "broken" => return Err(AppError::Unavailable("settings".into())),
            _ => None,
        })
    }
}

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
async fn a_guest_reads_its_own_settings() {
    let dev = tempdir().unwrap();
    let manifest = |settings: Value| {
        json!({ "publisher": "example", "name": "probe", "version": "1.0.0", "api": 2, "kind": "wasm",
                "title": "Probe", "permissions": ["process", "root", "network"], "settings": settings })
        .to_string()
    };
    std::fs::write(dev.path().join("backend.wasm"), probe_wasm()).unwrap();
    let mgr = PluginManager::with_engine(tempdir().unwrap().keep(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap();

    std::fs::write(dev.path().join("manifest.json"), manifest(json!([{ "key": "a", "title": "A", "type": "number", "min": 2, "max": 1 }]))).unwrap();
    assert!(mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true).is_err());

    std::fs::write(
        dev.path().join("manifest.json"),
        manifest(json!([
            { "key": "endpoint", "title": "Endpoint", "type": "string" },
            { "key": "every", "title": "Every", "type": "number", "default": 30, "max": 60 },
            { "key": "verbose", "title": "Verbose", "type": "bool" },
            { "key": "token", "title": "Token", "type": "secret" },
            { "key": "name", "title": "Name", "type": "string" },
            { "key": "broken", "title": "Broken", "type": "string", "default": "x" },
        ])),
    )
    .unwrap();
    assert!(mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true).unwrap().has_settings);

    let read = async |key: &str| {
        mgr.invoke_cancellable_with_host(
            "example.probe",
            ExportKind::Api,
            "setting",
            &json!({ "key": key }),
            |policy, _| Arc::new(Host(policy.settings.clone())),
            None,
        )
        .await
    };
    for (key, expected) in [
        ("endpoint", "text http://a"),
        ("every", "number 30"),
        ("verbose", "flag false"),
        ("token", "text s3cret"),
        ("name", "none"),
    ] {
        assert_eq!(read(key).await.unwrap().0, json!(expected), "{key}");
    }
    let refused = |r| match r {
        Err(InvokeFailure::Invoke(InvokeError::App(e))) => e,
        other => panic!("{other:?}"),
    };
    assert!(matches!(refused(read("other").await), AppError::NotFound(key) if key == "other"));
    // Not the default: that the store does not answer is not that nothing is set.
    assert!(matches!(refused(read("broken").await), AppError::Unavailable(_)));
}
