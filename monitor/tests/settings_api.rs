//! `GET/PUT /api/v1/settings` end to end for `disk_counts_network` (#1669),
//! against the real route table and a real `config.toml`.
//!
//! The one property worth a test of its own: a PUT that does not name the
//! field — from a panel or app older than it — keeps what is stored rather
//! than switching it off.
//!
//! `config_file::CONFIG_PATH` is relative to the working directory, so this
//! file chdirs into a temp directory once (cargo gives each integration test
//! file its own process), as `push_api.rs` does.

mod common;

use std::path::PathBuf;
use std::sync::{Arc, Once, OnceLock};

use ntex::service::map_state_factory;
use ntex::web::App;
use ntex::web::test::{self as web_test, TestServer};
use serde_json::{Value, json};
use server_box_monitor::api::auth::generate_token;
use server_box_monitor::api::server::{Agent, AppState, configure_api};
use server_box_monitor::core::config::Config;
use server_box_monitor::utils::http::install_crypto;
use tokio::sync::{Mutex, MutexGuard};

const SECRET: &str = "test-secret-that-is-long-enough-32ch";

fn ensure_crypto_provider() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        install_crypto();
    });
}

async fn workspace() -> MutexGuard<'static, PathBuf> {
    static DIR: OnceLock<Mutex<PathBuf>> = OnceLock::new();
    let dir = DIR.get_or_init(|| {
        let dir = std::env::temp_dir().join(format!("sbm-settings-api-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::env::set_current_dir(&dir).unwrap();
        Mutex::new(dir)
    });
    dir.lock().await
}

fn read_config() -> Config {
    toml::from_str(&std::fs::read_to_string("config.toml").unwrap()).unwrap()
}

async fn test_server() -> TestServer {
    ensure_crypto_provider();
    let config = Config {
        jwt_secret: Some(SECRET.to_string()),
        ..Default::default()
    };
    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();
    common::add_owner(&db).await;
    let state = AppState::new(Arc::new(config), db);

    web_test::server(async move |_| {
        let state = state.clone();
        map_state_factory(Agent(state), App::<Agent>::new().configure(configure_api))
    })
}

fn bearer() -> String {
    format!("Bearer {}", generate_token(SECRET).unwrap())
}

async fn get(srv: &TestServer) -> Value {
    let resp = srv
        .get("/api/v1/settings")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", bearer())
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    resp.json().await.unwrap()
}

async fn put(srv: &TestServer, body: Value) {
    let resp = srv
        .put("/api/v1/settings")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", bearer())
        .send_json(&body)
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 200);
}

/// What an editor sends back: the GET's fields, `live_fields` and the
/// defaults aside — and, as an older one, without the new field.
fn payload_from(view: &Value, disk_counts_network: Option<bool>) -> Value {
    let mut body = json!({
        "interval_seconds": view["interval_seconds"],
        "extended_interval_secs": view["extended_interval_secs"],
        "idle_pause_enabled": view["idle_pause_enabled"],
        "idle_pause_threshold_secs": view["idle_pause_threshold_secs"],
        "rules": view["rules"],
        "data_retention": view["data_retention"],
        "cors_allowed_origins": view["cors_allowed_origins"],
    });
    if let Some(counts) = disk_counts_network {
        body["disk_counts_network"] = counts.into();
    }
    body
}

#[ntex::test]
async fn the_network_disk_switch_is_live_and_kept_by_an_editor_that_never_saw_it() {
    let _dir = workspace().await;
    std::fs::write(
        "config.toml",
        "[server]\nhost = \"127.0.0.1\"\nport = 3770\n\n[monitoring]\ninterval_seconds = 60\n",
    )
    .unwrap();
    let srv = test_server().await;

    let view = get(&srv).await;
    assert_eq!(view["disk_counts_network"], json!(false));
    assert!(
        view["live_fields"]
            .as_array()
            .unwrap()
            .contains(&json!("disk_counts_network"))
    );

    put(&srv, payload_from(&view, Some(true))).await;
    assert!(read_config().get_monitoring().disk_counts_network);
    let view = get(&srv).await;
    assert_eq!(view["disk_counts_network"], json!(true), "applied without a restart");

    // An editor from before the field saves something else.
    put(&srv, payload_from(&view, None)).await;
    assert!(read_config().get_monitoring().disk_counts_network, "kept");
    assert_eq!(get(&srv).await["disk_counts_network"], json!(true));
}

/// A threshold saved is one the rules read: the parser decides, with the unit
/// its metric is measured in.
#[ntex::test]
async fn settings_changed_since_they_were_read_are_not_replaced() {
    let _dir = workspace().await;
    std::fs::write(
        "config.toml",
        "[server]\nhost = \"127.0.0.1\"\nport = 3770\n\n[monitoring]\ninterval_seconds = 60\n",
    )
    .unwrap();
    let srv = test_server().await;
    let view = get(&srv).await;
    let revision = view["revision"].as_str().unwrap().to_string();
    let put_from = async |revision: &str, interval: u64| {
        let mut body = payload_from(&view, None);
        body["interval_seconds"] = interval.into();
        srv.put(format!("/api/v1/settings?revision={revision}"))
            .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
            .header("Authorization", bearer())
            .send_json(&body)
            .await
            .unwrap()
            .status()
            .as_u16()
    };
    let interval = view["interval_seconds"].as_u64().unwrap();
    assert_eq!(put_from(&revision, interval + 1).await, 200);
    assert_eq!(put_from(&revision, interval + 2).await, 409);
    let now = get(&srv).await;
    assert_eq!(now["interval_seconds"], json!(interval + 1));
    assert_eq!(put_from(now["revision"].as_str().unwrap(), interval).await, 200);
}

#[ntex::test]
async fn a_rule_is_saved_when_its_threshold_can_fire() {
    let _dir = workspace().await;
    std::fs::write(
        "config.toml",
        "[server]\nhost = \"127.0.0.1\"\nport = 3770\n\n[monitoring]\ninterval_seconds = 60\n",
    )
    .unwrap();
    let srv = test_server().await;
    let view = get(&srv).await;
    let with = |monitor_type: &str, threshold: &str| {
        let mut body = payload_from(&view, None);
        body["rules"] = json!([{ "name": "r", "monitor_type": monitor_type, "matcher": "", "threshold": threshold }]);
        body
    };

    for (monitor_type, threshold) in
        [("cpu", ">=80.5%"), ("cpu", "80%"), ("temperature", ">=70c"), ("network", ">10m/s"), ("net", "<100m"), ("disk", "=100%")]
    {
        put(&srv, with(monitor_type, threshold)).await;
        assert_eq!(read_config().get_monitoring().rules[0].threshold, threshold);
    }

    for (monitor_type, threshold) in [
        ("cpu", ">80"),
        ("cpu", "==80%"),
        ("cpu", "!=80%"),
        ("cpu", ">nan%"),
        ("cpu", ">10m/s"),
        ("cpu", ">=70c"),
        ("temperature", ">=80%"),
        ("network", ">=80%"),
        ("network", ">nanm/s"),
        ("network", ">-5m/s"),
        ("network", ">infm/s"),
        ("network", ">10bb/s"),
        ("cpu", ""),
    ] {
        let resp = srv
            .put("/api/v1/settings")
            .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
            .header("Authorization", bearer())
            .send_json(&with(monitor_type, threshold))
            .await
            .unwrap();
        assert_eq!(resp.status().as_u16(), 400, "{monitor_type} {threshold}");
    }
    // A reading of another type.
    let mut body = with("memory", ">=80%");
    body["rules"][0]["matcher"] = json!("cpu");
    let resp = srv
        .put("/api/v1/settings")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", bearer())
        .send_json(&body)
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 400);
    assert_eq!(read_config().get_monitoring().rules[0].threshold, "=100%", "none of them was saved");

    // One written into the file before does not keep the rest from being saved.
    let stored = std::fs::read_to_string("config.toml").unwrap().replace("=100%", ">80");
    std::fs::write("config.toml", stored).unwrap();
    let mut body = with("disk", ">80");
    body["interval_seconds"] = json!(30);
    put(&srv, body).await;
    assert_eq!(read_config().get_monitoring().interval_seconds, 30);
}
