//! Every event reaches a real guest as its own WIT type, those of what people do
//! only with the permission.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::json;
use tempfile::tempdir;

use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::hooks::{
    AlertEvent, EVENTS_PERMISSION, HookEvent, HookKind, RATE_MAX, ServerEvent, TargetChange, VersionChange,
};
use sbm_app_runtime::manager::PluginManager;
use sbm_app_runtime::metrics::{MetricSample, MetricValue};
use sbm_app_runtime::runtime::{AppError, AppHost};
use sbm_app_runtime::watch::WATCH_PERMISSION;

/// Keeps the last `events` the guest wrote.
#[derive(Default)]
struct Host(Mutex<Vec<u8>>);

#[async_trait]
impl AppHost for Host {
    async fn store_get(&self, _bucket: String, _key: String) -> Result<Option<Vec<u8>>, AppError> {
        Ok(None)
    }

    async fn store_set(&self, _bucket: String, key: String, value: Vec<u8>, _ttl: Option<u32>) -> Result<(), AppError> {
        assert_eq!(key, "events");
        *self.0.lock().unwrap() = value;
        Ok(())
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
async fn every_event_reaches_the_guest_that_may_hear_it() {
    let dev = tempdir().unwrap();
    let manifest = |permissions: &[&str]| {
        json!({ "publisher": "example", "name": "probe", "version": "1.0.0", "api": 2, "kind": "wasm",
                "title": "Probe", "permissions": permissions })
        .to_string()
    };
    let bare = ["process", "root", "network"];
    std::fs::write(dev.path().join("manifest.json"), manifest(&bare)).unwrap();
    std::fs::write(dev.path().join("backend.wasm"), probe_wasm()).unwrap();
    let root = tempdir().unwrap();
    let mgr = PluginManager::with_engine(root.path().to_path_buf(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap();
    mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true).unwrap();
    mgr.hydrate_hooks().await;

    let host = Arc::new(Host::default());
    let tell = async |event: &HookEvent, only: Option<&str>| {
        host.0.lock().unwrap().clear();
        let fired = mgr.dispatch_hook_filtered_with_policy(event, only, None, |_, _, _| host.clone()).await;
        assert!(fired.iter().all(|(_, r)| r.is_ok()), "{event:?}: {fired:?}");
        (fired.len(), String::from_utf8(host.0.lock().unwrap().clone()).unwrap().trim_end().to_string())
    };
    let change = |target: &str, action: &str| TargetChange {
        server_id: "s".into(),
        target: target.into(),
        action: action.into(),
        ok: true,
    };
    let alert = AlertEvent {
        server_id: "s".into(),
        rule: "High CPU".into(),
        metric: "cpu".into(),
        value: "93.20%".into(),
        threshold: ">=90%".into(),
    };
    let sensitive = [
        (HookEvent::SessionOpened { server_id: None }, r#"SessionRef { server-id: None }"#),
        (HookEvent::SessionClosed { server_id: Some("s".into()) }, r#"SessionRef { server-id: Some("s") }"#),
        (
            HookEvent::CommandFinished { server_id: Some("s".into()), exit_code: Some(-1), duration_ms: None },
            r#"CommandEnd { server-id: Some("s"), exit-code: Some(-1), duration-ms: None }"#,
        ),
        (
            HookEvent::TransferFinished { from_server: None, to_server: Some("s".into()), directory: true, ok: false },
            r#"TransferEnd { from-server: None, to-server: Some("s"), directory: true, ok: false }"#,
        ),
        (HookEvent::ContainerChanged(change("web", "stop")), r#"TargetChange { server-id: "s", target: "web", action: "stop", ok: true }"#),
        (HookEvent::StackChanged(change("futo.immich", "down")), r#"TargetChange { server-id: "s", target: "futo.immich", action: "down", ok: true }"#),
        (HookEvent::AlertFiring(alert.clone()), r#"Alert { server-id: "s", rule: "High CPU", metric: "cpu", value: "93.20%", threshold: ">=90%" }"#),
        (
            HookEvent::MetricsChanged { server_id: "s".into(), keys: vec!["core.x".into()] },
            r#"MetricsChange { server-id: "s", keys: ["core.x"] }"#,
        ),
        (HookEvent::AlertResolved(alert), r#"Alert { server-id: "s", rule: "High CPU", metric: "cpu", value: "93.20%", threshold: ">=90%" }"#),
    ];
    for (event, _) in &sensitive {
        assert_eq!(tell(event, None).await.0, 0, "{event:?} without the permission");
    }
    let version = |previous: Option<&str>| VersionChange { previous: previous.map(Into::into), version: "2.0.0".into() };
    for (event, payload) in [
        (HookEvent::AppForeground, "HookEvent::AppForeground"),
        (HookEvent::AppBackground, "HookEvent::AppBackground"),
    ] {
        let (_, told) = tell(&event, None).await;
        assert!(told.contains(payload), "{event:?}: {told}");
    }
    for (event, payload) in [
        (HookEvent::PluginEnabled(version(None)), r#"VersionChange { previous: None, version: "2.0.0" }"#),
        (HookEvent::PluginUpdated(version(Some("1.0.0"))), r#"VersionChange { previous: Some("1.0.0"), version: "2.0.0" }"#),
        (HookEvent::PluginDisabling(version(None)), r#"VersionChange { previous: None, version: "2.0.0" }"#),
        (HookEvent::SettingsChanged { keys: vec!["a".into(), "b".into()] }, r#"SettingsChange { keys: ["a", "b"] }"#),
    ] {
        // Plugin-own lifecycle events must never broadcast when `only` is None.
        assert_eq!(tell(&event, None).await.0, 0, "{event:?} must not broadcast");
        let (count, told) = tell(&event, Some("example.probe")).await;
        assert_eq!(count, 1);
        assert!(told.contains(payload), "{event:?}: {told}");
    }
    let own = HookEvent::PluginEnabled(version(None));
    assert_eq!((tell(&own, Some("example.other")).await.0, tell(&own, Some("example.probe")).await.0), (0, 1));

    let granted: Vec<&str> = bare.iter().copied().chain([EVENTS_PERMISSION, WATCH_PERMISSION]).collect();
    std::fs::write(dev.path().join("manifest.json"), manifest(&granted)).unwrap();
    mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true).unwrap();
    // Do NOT hydrate first: concurrent cold dispatches must still obey RATE_MAX.
    let command = HookEvent::CommandFinished { server_id: None, exit_code: Some(0), duration_ms: Some(1) };
    let mut cold_runs = tokio::task::JoinSet::new();
    let mgr = Arc::new(mgr);
    for _ in 0..(RATE_MAX + 5) {
        let mgr = mgr.clone();
        let host = host.clone();
        let command = command.clone();
        cold_runs.spawn(async move {
            mgr.dispatch_hook_filtered_with_policy(&command, None, None, |_, _, _| host.clone()).await.len()
        });
    }
    let mut cold_told = 0usize;
    while let Some(res) = cold_runs.join_next().await {
        cold_told += res.unwrap();
    }
    assert_eq!(cold_told, RATE_MAX, "cold concurrent dispatches must not bypass RATE_MAX");
    // Disabling and re-enabling resets the plugin's rate-limit bucket.
    mgr.set_enabled("example.probe", false, "en").unwrap();
    mgr.set_enabled("example.probe", true, "en").unwrap();

    for (event, payload) in &sensitive {
        host.0.lock().unwrap().clear();
        let fired = mgr.dispatch_hook_filtered_with_policy(event, None, None, |_, _, _| host.clone()).await;
        assert_eq!(fired.len(), 1);
        let told = String::from_utf8(host.0.lock().unwrap().clone()).unwrap();
        assert!(told.contains(payload), "{event:?}: {told}");
    }

    // A loop of commands is not an instance each (one CommandFinished already ran in `sensitive`).
    let mut told = 1;
    while mgr.dispatch_hook_filtered_with_policy(&command, None, None, |_, _, _| host.clone()).await.len() == 1 {
        told += 1;
    }
    assert_eq!(told, RATE_MAX);
    let status = HookEvent::ServerStatus(ServerEvent { server_id: "s".into(), transport: "ssh".into() });
    let status_fired = mgr.dispatch_hook_filtered_with_policy(&status, None, None, |_, _, _| host.clone()).await;
    assert_eq!((status.kind(), status_fired.len()), (HookKind::ServerStatus, 1));
}

#[tokio::test]
async fn a_plugin_is_told_of_the_metrics_it_watches() {
    let mgr = PluginManager::with_engine(tempdir().unwrap().keep(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap();
    let mount = |watched: &[&str], permissions: &[&str]| {
        let dev = tempdir().unwrap().keep();
        let manifest = json!({ "publisher": "example", "name": "probe", "version": "1.0.0", "api": 2, "kind": "wasm",
                               "title": "Probe", "permissions": permissions, "watchMetrics": watched });
        std::fs::write(dev.join("manifest.json"), manifest.to_string()).unwrap();
        std::fs::write(dev.join("backend.wasm"), probe_wasm()).unwrap();
        mgr.mount_dev_dir(dev, "en", true)
    };
    let permissions = ["process", "root", "network", "status"];
    assert!(mount(&["core.x"], &permissions[..3]).is_err());
    mount(&["core.*"], &permissions).unwrap();

    let host = Arc::new(Host::default());
    let look = async |target: &str| mgr.dispatch_metric_changes(target, None, |_, _, _| host.clone()).await.len();
    let publish = |value: f64| {
        let sample = MetricSample { key: "core.x".into(), labels: vec![], value: MetricValue::Gauge(value), ts_ms: 0, unit: None };
        mgr.metrics().publish_core("s", vec![sample]).unwrap();
    };
    assert_eq!(look("s").await, 0);
    publish(1.0);
    assert_eq!((look("t").await, look("s").await), (0, 1));
    let told = String::from_utf8(host.0.lock().unwrap().clone()).unwrap();
    assert!(told.contains(r#"server-id: "s", keys: ["core.x"]"#), "{told}");
    // Not at once again, and not to one turned off.
    publish(2.0);
    assert_eq!(look("s").await, 0);
    mgr.set_enabled("example.probe", false, "en").unwrap();
    assert_eq!(look("s").await, 0);
    // Turned on, it hears of what there is.
    mgr.set_enabled("example.probe", true, "en").unwrap();
    assert_eq!(look("s").await, 1);
}
