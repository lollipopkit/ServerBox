//! The lists the agent keeps whole, against the real route table: a write made
//! from a list that another browser has replaced since is refused, and one
//! that names no list is taken as before (`api::revision`).

mod common;

use ntex::http::Method;
use serde_json::{Value, json};

use common::machine::{call, server};

/// A path, the write that changes it, another one, and the field of the answer
/// that holds what is kept (`None` for one whose write answers no list).
fn lists() -> Vec<(&'static str, Value, Value, Option<&'static str>)> {
    let snippet = |name: &str| json!({ "snippets": [{ "id": "a", "name": name, "script": "ls" }] });
    let desktop = |name: &str| {
        json!({ "desktops": [{
            "id": "a", "name": name, "protocol": "vnc", "host": "127.0.0.1", "port": 5900,
            "username": "", "domain": "", "view_only": false, "shared": true,
        }] })
    };
    let bmc = |name: &str| {
        json!({ "targets": [{
            "id": "a", "name": name, "url": "https://192.0.2.1", "username": "admin", "password": "p", "cert_sha256": null,
        }] })
    };
    let mcp = |name: &str| json!({ "servers": [{ "name": name, "url": "https://mcp.example/", "enabled": false }] });
    let permissions = |rule: &str| json!({ "defaultMode": "manual", "rules": { "allow": [rule], "ask": [], "deny": [] } });
    vec![
        ("/api/v1/snippets", snippet("one"), snippet("two"), Some("snippets")),
        ("/api/v1/desktops", desktop("one"), desktop("two"), Some("desktops")),
        ("/api/v1/bmc", bmc("one"), bmc("two"), Some("targets")),
        ("/api/v1/agent/mcp", mcp("one"), mcp("two"), Some("servers")),
        ("/api/v1/agent/permissions", permissions("Bash(ls)"), permissions("Bash(df)"), Some("permissions")),
        ("/api/v1/agent/settings", json!({ "model": null, "maxRunning": 1 }), json!({ "model": null, "maxRunning": 2 }), Some("maxRunning")),
    ]
}

#[ntex::test]
async fn a_list_replaced_since_it_was_read_is_not_replaced_again() {
    let (srv, _) = server().await;
    for (path, one, two, kept) in lists() {
        let (status, first) = call(&srv, true, Method::GET, path, None).await;
        assert_eq!(status, 200, "{path}: {first}");
        let read = first["revision"].as_str().unwrap_or_else(|| panic!("{path}: {first}")).to_string();

        // Made from what was read, and it answers what the next is made from.
        let (status, saved) = call(&srv, true, Method::PUT, &format!("{path}?revision={read}"), Some(one.clone())).await;
        assert_eq!(status, 200, "{path}: {saved}");
        let now = saved["revision"].as_str().unwrap().to_string();
        assert_ne!(now, read, "{path}");
        let (_, again) = call(&srv, true, Method::GET, path, None).await;
        assert_eq!(again["revision"], saved["revision"], "{path}: a read and a write name one list alike");

        // The other browser, which still has the first.
        let (status, refused) = call(&srv, true, Method::PUT, &format!("{path}?revision={read}"), Some(two.clone())).await;
        assert_eq!((status, &refused["error"]), (409, &json!("changed_elsewhere")), "{path}");
        let (_, unchanged) = call(&srv, true, Method::GET, path, None).await;
        if let Some(field) = kept {
            assert_eq!(unchanged[field], again[field], "{path}");
        }

        let (status, _) = call(&srv, true, Method::PUT, &format!("{path}?revision={now}"), Some(two)).await;
        assert_eq!(status, 200, "{path}");
        // A client from before revisions.
        let (status, _) = call(&srv, true, Method::PUT, path, Some(one)).await;
        assert_eq!(status, 200, "{path}");
    }
}

#[ntex::test]
async fn of_two_writes_from_one_list_one_is_taken() {
    let (srv, _) = server().await;
    let path = "/api/v1/snippets";
    let (_, view) = call(&srv, true, Method::GET, path, None).await;
    let put = format!("{path}?revision={}", view["revision"].as_str().unwrap());
    let body = |id: &str| Some(json!({ "snippets": [{ "id": id, "name": id, "script": "ls" }] }));
    let ((a, _), (b, _)) = tokio::join!(
        call(&srv, true, Method::PUT, &put, body("a")),
        call(&srv, true, Method::PUT, &put, body("b")),
    );
    let mut both = [a, b];
    both.sort_unstable();
    assert_eq!(both, [200, 409]);
}

#[ntex::test]
async fn without_a_model_the_other_agent_settings_stay() {
    let (srv, _) = server().await;
    let path = "/api/v1/agent/settings";
    let wanted = json!({ "model": null, "thinkingLevel": "high", "maxRunning": 3, "piSessions": true });
    let (status, body) = call(&srv, true, Method::PUT, path, Some(wanted)).await;
    assert_eq!(status, 200, "{body}");
    let (_, view) = call(&srv, true, Method::GET, path, None).await;
    assert_eq!(view["model"], Value::Null);
    assert_eq!((&view["thinkingLevel"], &view["maxRunning"], &view["piSessions"]), (&json!("high"), &json!(3), &json!(true)));
}
