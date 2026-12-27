//! `GET/PUT /api/v1/push` end to end, against the real route table and a real
//! `config.toml`.
//!
//! The unit tests in `api::push` cover the merge rules on their own values.
//! What they cannot show is the property the whole design exists for: that a
//! stored credential is not in the bytes the agent sends back, and that an
//! editor which never saw one can still save an edit without destroying it.
//! Both of those are about the response body and the file on disk, so they are
//! asserted here on both.
//!
//! `config_file::CONFIG_PATH` is relative to the process working directory on
//! purpose, so this file chdirs into a temp directory — once, since cargo gives
//! each integration test file its own process — and serialises its tests, which
//! all write the same `config.toml`.

mod common;

use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Once, OnceLock};
use std::time::Duration;

use ntex::service::map_state_factory;
use ntex::web::App;
use ntex::web::test::{self as web_test, TestServer};
use serde_json::{Value, json};
use server_box_monitor::api::auth::generate_token;
use server_box_monitor::api::server::{Agent, AppState, configure_api};
use server_box_monitor::core::config::{Config, PushConfig};
use server_box_monitor::monitoring::push::push_firing;
use server_box_monitor::monitoring::rules::Firing;
use server_box_monitor::utils::http::install_crypto;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{Mutex, MutexGuard, mpsc};

const SECRET: &str = "test-secret-that-is-long-enough-32ch";
const BARK_KEY: &str = "bark-key-not-to-be-disclosed";
const HOOK_HEADER: &str = "Bearer hook-token-not-to-be-disclosed";

fn ensure_crypto_provider() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        install_crypto();
    });
}

/// Moves the process into a directory of its own, once, and hands out the lock
/// that keeps these tests from writing each other's `config.toml`.
///
/// `tokio::sync::Mutex` rather than the one in `std`: every test below holds
/// this across the `await` that starts its server, which is what
/// `clippy::await_holding_lock` refuses. The lock is contended for the whole
/// length of a test by design, so "drop it before the await" is not available.
async fn workspace() -> MutexGuard<'static, PathBuf> {
    static DIR: OnceLock<Mutex<PathBuf>> = OnceLock::new();
    let dir = DIR.get_or_init(|| {
        let dir = std::env::temp_dir().join(format!("sbm-push-api-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::env::set_current_dir(&dir).unwrap();
        Mutex::new(dir)
    });
    dir.lock().await
}

fn write_config(contents: &str) {
    std::fs::write("config.toml", contents).unwrap();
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

fn jwt() -> String {
    generate_token(SECRET).unwrap()
}

/// Two channels, each holding something that must never come back out.
const CONFIG_WITH_SECRETS: &str = r#"
[server]
host = "127.0.0.1"
port = 3770
name = "test"

[monitoring]
interval_seconds = 60
rules = []
push_rate = "2/1m"

[[push]]
name = "phone"
push_type = "bark"
server = "https://api.day.app"
key = "bark-key-not-to-be-disclosed"
title = "ServerBox Monitor"

[[push]]
name = "hook"
push_type = "webhook"
url = "https://example.invalid/hook"
method = "POST"

[push.headers]
Authorization = "Bearer hook-token-not-to-be-disclosed"
Content-Type = "application/json"
"#;

/// A file that does not parse is not quoted back: the parser's message
/// names the offending line, and that line may be a credential.
#[ntex::test]
async fn an_unreadable_config_is_not_quoted_back() {
    let _dir = workspace().await;
    write_config(&CONFIG_WITH_SECRETS.replace(
        "key = \"bark-key-not-to-be-disclosed\"",
        "key = \"bark-key-not-to-be-disclosed",
    ));
    let srv = test_server().await;

    for path in ["/api/v1/push", "/api/v1/settings"] {
        let resp = srv
            .get(path)
            .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
            .header("Authorization", format!("Bearer {}", jwt()))
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status().as_u16(), 500, "{path}");
        let raw = String::from_utf8(resp.body().await.unwrap().to_vec()).unwrap();
        assert!(!raw.contains(BARK_KEY), "{path} quoted the file: {raw}");
        assert_eq!(serde_json::from_str::<Value>(&raw).unwrap(), json!({ "error": "config_unreadable" }));
    }
}

#[ntex::test]
async fn a_credential_is_withheld_and_survives_an_edit_that_never_saw_it() {
    let _dir = workspace().await;
    write_config(CONFIG_WITH_SECRETS);
    let srv = test_server().await;

    let resp = srv
        .get("/api/v1/push")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {}", jwt()))
        .send()
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    let raw = resp.body().await.unwrap();
    let raw = String::from_utf8(raw.to_vec()).unwrap();

    // The property the whole module exists for, asserted on the bytes rather
    // than on a parsed field: a key added to the redaction list later would
    // still have to pass this.
    assert!(!raw.contains(BARK_KEY), "the bark key was on the wire: {raw}");
    assert!(
        !raw.contains("hook-token-not-to-be-disclosed"),
        "the webhook's Authorization header was on the wire: {raw}"
    );

    let view: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(view["pushes"][0]["config"]["key"], Value::Null);
    assert_eq!(view["pushes"][0]["config"]["server"], "https://api.day.app");
    assert_eq!(
        view["pushes"][1]["config"]["headers"]["Authorization"],
        Value::Null
    );
    // Not a credential by decision: it is the channel's identity in an editor.
    assert_eq!(view["pushes"][1]["config"]["url"], "https://example.invalid/hook");
    // Every header value is withheld, not just the one that is obviously a
    // credential — the header *names* are what an editor needs to show a list,
    // and one rule over the whole table is easier to be sure of than a list of
    // names believed to be safe.
    assert_eq!(
        view["pushes"][1]["config"]["headers"]["Content-Type"],
        Value::Null
    );
    assert_eq!(view["push_rate"], "2/1m");
    assert_eq!(view["applies_on_restart"], true);

    // What an editor does with that: rename the channel, change a title, move
    // it second, and send back the `null` it was given.
    let resp = srv
        .put("/api/v1/push")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {}", jwt()))
        .send_json(&json!({
            "push_rate": "3/5m",
            "pushes": [
                {
                    "from_index": 1,
                    "name": "hook",
                    "push_type": "webhook",
                    "config": {
                        "url": "https://example.invalid/hook",
                        "method": "POST",
                        "headers": {
                            "Authorization": null,
                            "Content-Type": "application/json",
                        },
                    },
                },
                {
                    "from_index": 0,
                    "name": "my phone",
                    "push_type": "bark",
                    "config": {
                        "server": "https://api.day.app",
                        "key": null,
                        "title": "Alerts",
                    },
                },
            ],
        }))
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 200, "the edit should have been accepted");

    let saved = read_config();
    let pushes = saved.get_push();
    assert_eq!(pushes[0].name, "hook");
    assert_eq!(pushes[1].name, "my phone");
    assert_eq!(
        pushes[1].config["key"].as_str(),
        Some(BARK_KEY),
        "a rename and a reorder must not lose the credential"
    );
    assert_eq!(pushes[1].config["title"].as_str(), Some("Alerts"));
    assert_eq!(
        pushes[0].config["headers"]["Authorization"].as_str(),
        Some(HOOK_HEADER),
    );
    assert_eq!(saved.get_monitoring().push_rate.as_deref(), Some("3/5m"));
}

#[ntex::test]
async fn a_value_the_editor_does_supply_replaces_the_stored_one() {
    let _dir = workspace().await;
    write_config(CONFIG_WITH_SECRETS);
    let srv = test_server().await;

    let resp = srv
        .put("/api/v1/push")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {}", jwt()))
        .send_json(&json!({
            "pushes": [{
                "from_index": 0,
                "name": "phone",
                "push_type": "bark",
                "config": { "server": "https://api.day.app", "key": "a-new-key" },
            }],
        }))
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 200);

    let saved = read_config();
    assert_eq!(saved.get_push()[0].config["key"].as_str(), Some("a-new-key"));
    // The whole set is replaced, so the channel left out of the request is gone.
    assert_eq!(saved.get_push().len(), 1);
}

#[ntex::test]
async fn a_withheld_credential_with_nothing_behind_it_is_refused_whole() {
    let _dir = workspace().await;
    write_config(CONFIG_WITH_SECRETS);
    let srv = test_server().await;

    let resp = srv
        .put("/api/v1/push")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {}", jwt()))
        .send_json(&json!({
            "pushes": [{
                "from_index": null,
                "name": "phone",
                "push_type": "bark",
                "config": { "key": null },
            }],
        }))
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 400);

    // And nothing was written: a rejected set leaves the agent as it was,
    // rather than half of what the editor is showing.
    let saved = read_config();
    assert_eq!(saved.get_push().len(), 2);
    assert_eq!(saved.get_push()[0].config["key"].as_str(), Some(BARK_KEY));
}

#[ntex::test]
async fn a_rate_the_loader_would_ignore_is_refused() {
    let _dir = workspace().await;
    write_config(CONFIG_WITH_SECRETS);
    let srv = test_server().await;

    let resp = srv
        .put("/api/v1/push")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {}", jwt()))
        .send_json(&json!({ "pushes": [], "push_rate": "every minute" }))
        .await
        .unwrap();
    assert_eq!(resp.status().as_u16(), 400);
    assert_eq!(
        read_config().get_monitoring().push_rate.as_deref(),
        Some("2/1m"),
        "a refused rate must not have taken the channels down with it"
    );
}

#[ntex::test]
async fn only_the_file_names_an_environment_variable() {
    let _dir = workspace().await;
    let srv = test_server().await;
    let put = |from_index: Option<usize>, key: Value| {
        let body = json!({
            "pushes": [{ "from_index": from_index, "name": "phone", "push_type": "bark",
                         "config": { "server": "https://api.day.app", "key": key } }],
        });
        let request = srv
            .put("/api/v1/push")
            .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
            .header("Authorization", format!("Bearer {}", jwt()));
        async move { request.send_json(&body).await }
    };

    // Typed in an editor: that text, escaped, never the agent's environment.
    write_config(CONFIG_WITH_SECRETS);
    let resp = put(None, json!("${PATH}")).await.unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    assert_eq!(read_config().get_push()[0].config["key"].as_str(), Some("$${PATH}"));

    // Written in config.toml: kept as the reference (`PATH` is set everywhere)...
    write_config(&CONFIG_WITH_SECRETS.replace("bark-key-not-to-be-disclosed", "${PATH}"));
    let resp = put(Some(0), Value::Null).await.unwrap();
    assert_eq!(resp.status().as_u16(), 200);
    assert_eq!(read_config().get_push()[0].config["key"].as_str(), Some("${PATH}"));

    // ...and one unset refused on save, naming it, not sent without it.
    write_config(&CONFIG_WITH_SECRETS.replace("bark-key-not-to-be-disclosed", "${SBM_TEST_UNSET_PUSH_KEY}"));
    let resp = put(Some(0), Value::Null).await.unwrap();
    assert_eq!(resp.status().as_u16(), 400);
    let body: Value = resp.json().await.unwrap();
    assert!(body.to_string().contains("SBM_TEST_UNSET_PUSH_KEY"), "{body}");
}

/// The first request is taken and never answered, as by a push server that hangs.
async fn silent_server() -> (String, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let asked = Arc::new(AtomicUsize::new(0));
    let count = asked.clone();
    tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((socket, _)) = listener.accept().await {
            count.fetch_add(1, Ordering::SeqCst);
            held.push(socket);
        }
    });
    (url, asked)
}

/// Answers every request with 200 and passes its last line on.
async fn answering_server() -> (String, mpsc::UnboundedReceiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let (tx, rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let mut request = String::new();
            let mut buffer = [0; 1024];
            // The body is the JSON object of `body_template`.
            while !request.ends_with('}') {
                let read = socket.read(&mut buffer).await.unwrap();
                if read == 0 {
                    break;
                }
                request.push_str(std::str::from_utf8(&buffer[..read]).unwrap());
            }
            if !request.ends_with('}') {
                continue;
            }
            socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").await.unwrap();
            tx.send(request.lines().last().unwrap().to_string()).unwrap();
        }
    });
    (url, rx)
}

fn webhook(name: &str, url: &str) -> PushConfig {
    let config = toml::from_str(&format!("url = \"{url}\"\nbody_template = {{ text = \"{{{{msg}}}}\" }}")).unwrap();
    PushConfig { name: name.into(), push_type: "webhook".into(), config }
}

fn fired(rule: &str) -> Firing {
    Firing {
        rule: rule.into(),
        monitor_type: "cpu".into(),
        matcher: "cpu".into(),
        threshold: ">=80%".into(),
        value: "95.00%".into(),
        message: format!("Alert: {rule}"),
    }
}

/// The loop that checks the rules waits for no channel, one that hangs keeps
/// the others from nothing, and a rate of one goes round the rules firing.
#[ntex::test]
async fn a_check_waits_for_no_channel_and_every_rule_is_told() {
    ensure_crypto_provider();
    let (silent, asked) = silent_server().await;
    let (answering, mut told) = answering_server().await;
    let mut config = Config {
        jwt_secret: Some(SECRET.to_string()),
        push: Some(vec![webhook("silent", &silent), webhook("answering", &answering)]),
        ..Default::default()
    };
    config.monitoring.get_or_insert_default().push_rate = Some("1/1s".into());
    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();
    let state = AppState::new(Arc::new(config), db);

    let firing = [fired("first"), fired("second")];
    let mut heard = Vec::new();
    for _ in 0..3 {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        let message = loop {
            push_firing(&state, &firing);
            match tokio::time::timeout(Duration::from_millis(250), told.recv()).await {
                Ok(Some(msg)) => break msg,
                Ok(None) => panic!("answering server closed"),
                Err(_) => {
                    assert!(
                        tokio::time::Instant::now() < deadline,
                        "held up by the silent one"
                    );
                }
            }
        };
        heard.push(message);
    }
    assert_eq!(heard, [r#"{"text":"Alert: first"}"#, r#"{"text":"Alert: second"}"#, r#"{"text":"Alert: first"}"#]);
    assert_eq!(asked.load(Ordering::SeqCst), 1, "one request waits, no other is added to it");
}

/// An alert raised once is not lost to the rate limit: it is sent when there is
/// room, in its turn, and before a rule, which is raised again anyway.
#[ntex::test]
async fn an_alert_raised_once_waits_for_room() {
    use server_box_monitor::api::desk::Level;
    use server_box_monitor::monitoring::push::{Alert, push_all, send_waiting};

    ensure_crypto_provider();
    let (answering, mut told) = answering_server().await;
    let mut config = Config {
        jwt_secret: Some(SECRET.to_string()),
        push: Some(vec![webhook("answering", &answering)]),
        ..Default::default()
    };
    config.monitoring.get_or_insert_default().push_rate = Some("1/2s".into());
    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();
    let state = AppState::new(Arc::new(config), db);
    tokio::spawn(send_waiting(state.clone()));

    // A rule that takes every slot it finds.
    let firing = [fired("disk")];
    push_firing(&state, &firing);
    let mut heard = vec![told.recv().await.unwrap()];
    let once = |message, thread| Alert { message, level: Level::Warning, thread };
    push_all(&state, once("raid degraded", "storage:md0"));
    push_all(&state, once("backup failing", "backup.failed"));
    // About the same thing: only the newer is worth sending.
    push_all(&state, once("backup failed", "backup.failed"));

    let end = tokio::time::Instant::now() + Duration::from_secs(20);
    while heard.len() < 4 {
        assert!(tokio::time::Instant::now() < end, "{heard:?}");
        push_firing(&state, &firing);
        if let Ok(Some(message)) = tokio::time::timeout(Duration::from_millis(50), told.recv()).await {
            heard.push(message);
        }
    }
    assert_eq!(
        heard,
        [
            r#"{"text":"Alert: disk"}"#,
            r#"{"text":"raid degraded"}"#,
            r#"{"text":"backup failed"}"#,
            r#"{"text":"Alert: disk"}"#
        ]
    );
}

/// Alerts raised at once cannot burst past `push_rate`.
#[ntex::test]
async fn alerts_raised_at_once_respect_push_rate() {
    use server_box_monitor::api::desk::Level;
    use server_box_monitor::monitoring::push::{Alert, push_all, send_waiting};

    ensure_crypto_provider();
    let (answering, mut told) = answering_server().await;
    let mut config = Config {
        jwt_secret: Some(SECRET.to_string()),
        push: Some(vec![webhook("answering", &answering)]),
        ..Default::default()
    };
    config.monitoring.get_or_insert_default().push_rate = Some("1/10s".into());
    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();
    let state = AppState::new(Arc::new(config), db);

    let a1 = Alert { message: "one", level: Level::Warning, thread: "t1" };
    let a2 = Alert { message: "two", level: Level::Warning, thread: "t2" };
    let a3 = Alert { message: "three", level: Level::Warning, thread: "t3" };
    tokio::spawn(send_waiting(state.clone()));
    for alert in [a1, a2, a3] {
        push_all(&state, alert);
    }
    let first = tokio::time::timeout(Duration::from_secs(2), told.recv()).await.unwrap().unwrap();
    assert!(!first.is_empty());
    assert!(
        tokio::time::timeout(Duration::from_millis(300), told.recv()).await.is_err(),
        "a second push bypassed the 1/10s rate limit"
    );
}
