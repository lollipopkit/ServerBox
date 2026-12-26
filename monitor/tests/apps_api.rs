//! `/api/v1/apps*`: desk app packages an admin installs and approves, and
//! the sandboxed UI they are served as.

mod common;

use std::io::Read;
use std::sync::Arc;

use aws_lc_rs::signature::{KeyPair, ML_DSA_87_SIGNING, PqdsaKeyPair};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use ntex::http::Method;
use ntex::service::map_state_factory;
use ntex::web::test::{self as web_test, TestServer};
use ntex::web::{self, App};
use serde_json::json;
use sbm_app_runtime::guards::{GuardedAction, PowerAction, TargetAction};
use sbm_app_runtime::metrics::{MetricSample, MetricValue};
use sha2::{Digest, Sha256};
use server_box_monitor::api::{app_backend, app_settings, apps, fs};
use server_box_monitor::api::auth::generate_token;
use server_box_monitor::agent_mode::config;
use server_box_monitor::apps::{agent, guards, hooks};
use server_box_monitor::apps::sign::{PUBLISHER_KEY_PREFIX, listing};
use server_box_monitor::api::server::{Agent, AppState};
use server_box_monitor::core::config::Config;
use server_box_monitor::utils::http::install_crypto;

const PLAIN: &str = "line one\nline two\nline three";
const SECRET: &str = "test-secret-that-is-long-enough-32ch";

async fn server() -> TestServer {
    server_on(common::database().await).await
}

async fn server_on(db: sqlx::SqlitePool) -> TestServer {
    server_and_state(db).await.0
}

async fn server_and_state(db: sqlx::SqlitePool) -> (TestServer, Arc<AppState>) {
    install_crypto();
    let config = Config { jwt_secret: Some(SECRET.to_string()), ..Default::default() };
    common::add_owner(&db).await;
    let state: Arc<AppState> = AppState::new(Arc::new(config), db);
    let kept = state.clone();
    let srv = web_test::server(async move |_| {
        let state = state.clone();
        map_state_factory(Agent(state), App::<Agent>::new().service(
                web::scope("/api/v1")
                    .service(
                        web::resource("/apps")
                            .route(web::get().to(apps::list))
                            .route(web::post().to(apps::install)),
                    )
                    .service(web::resource("/apps/catalog").route(web::get().to(apps::catalog)))
                    .service(
                        web::resource("/apps/catalog/sources")
                            .route(web::get().to(apps::list_catalog_sources))
                            .route(web::post().to(apps::add_catalog_source))
                            .route(web::delete().to(apps::remove_catalog_source)),
                    )
                    .service(web::resource("/apps/metrics").route(web::get().to(app_backend::metrics_latest)))
                    .service(web::resource("/apps/metrics/series").route(web::get().to(app_backend::metrics_series)))
                    // What a backend's HTTP reaches in `http` tests.
                    .service(web::resource("/plain").route(web::get().to(|| async { web::HttpResponse::Ok().body(PLAIN) })))
                    .service(web::resource("/moved").route(web::get().to(|| async { web::HttpResponse::Found().header("location", "/api/v1/plain").build() })))
                    .service(web::resource("/apps/catalog/{id}/install").route(web::post().to(apps::install_offered)))
                    .service(web::resource("/apps/{id}").route(web::delete().to(apps::remove)))
                    .service(web::resource("/apps/{id}/approval").route(web::put().to(apps::approve)))
                    .service(web::resource("/apps/{id}/rollback").route(web::post().to(apps::rollback)))
                    .service(web::resource("/apps/{id}/usage").route(web::get().to(apps::usage)))
                    .service(web::resource("/apps/{id}/agent").route(web::put().to(apps::allow_agent)))
                    .service(web::resource("/apps/{id}/commands/{command}").route(web::post().to(app_backend::command)))
                    .service(
                        web::resource("/apps/{id}/settings")
                            .route(web::get().to(app_settings::get))
                            .route(web::put().to(app_settings::put)),
                    )
                    .route("/fs/remove", web::delete().to(fs::remove))
                    .service(web::resource("/apps/{id}/resume").route(web::post().to(apps::resume)))
                    .service(web::resource("/apps/{id}/launch").route(web::get().to(apps::launch)))
                    .service(web::resource("/apps/{id}/call").route(web::post().to(app_backend::call)))
                    .service(web::resource("/apps/{id}/ui").route(web::post().to(app_backend::ui)))
                    .service(
                        web::resource("/apps/{id}/jobs").route(web::get().to(app_backend::job)).route(web::post().to(app_backend::start_job)),
                    )
                    .service(web::resource("/apps/{id}/jobs/cancel").route(web::post().to(app_backend::cancel_job)))
                    .service(web::resource("/apps/{id}/ui/{ticket}/{path}*").route(web::get().to(apps::ui))),
            ))
    });
    (srv, kept)
}

struct Reply {
    status: u16,
    json: serde_json::Value,
    headers: ntex::http::HeaderMap,
    bytes: Vec<u8>,
}

async fn call(srv: &TestServer, signed: bool, method: Method, path: &str, body: Option<(Vec<u8>, &str)>) -> Reply {
    let mut req = srv
        .request(method, srv.url(path))
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .timeout(std::time::Duration::from_secs(30));
    if signed {
        req = req.header("Authorization", format!("Bearer {}", generate_token(SECRET).unwrap()));
    }
    let started = std::time::Instant::now();
    let resp = match body {
        Some((body, kind)) => req.header("content-type", kind).send_body(body).await,
        None => req.send().await,
    }
    .unwrap_or_else(|e| panic!("{path}: {e:?} after {:?}", started.elapsed()));
    let bytes = resp.body().limit(32 << 20).await.unwrap_or_default().to_vec();
    Reply {
        status: resp.status().as_u16(),
        json: serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null),
        headers: resp.headers().clone(),
        bytes,
    }
}

fn manifest(permissions: &[&str]) -> serde_json::Value {
    json!({
        "publisher": "acme", "name": "notes", "version": "1.0.0", "api": 1, "kind": "web",
        "title": { "en": "Notes" }, "glyph": "sticky_note_2", "tone": "amber",
        "permissions": permissions,
    })
}

/// A package of [entries]: (path, bytes) as regular files, or a symlink when
/// the bytes start with `->`.
fn package(entries: &[(&str, Vec<u8>)]) -> Vec<u8> {
    let mut builder = tar::Builder::new(flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast()));
    for (path, data) in entries {
        let mut header = tar::Header::new_gnu();
        if let Some(target) = data.strip_prefix(b"->") {
            header.set_entry_type(tar::EntryType::Symlink);
            header.set_size(0);
            header.set_mode(0o777);
            builder.append_link(&mut header, path, std::str::from_utf8(target).unwrap()).unwrap();
        } else {
            header.set_size(data.len() as u64);
            header.set_mode(0o644);
            header.set_entry_type(tar::EntryType::Regular);
            // Written raw, so the paths a builder would refuse reach the agent.
            let name = path.as_bytes();
            header.as_old_mut().name[..name.len()].copy_from_slice(name);
            header.set_cksum();
            builder.append(&header, data.as_slice()).unwrap();
        }
    }
    builder.into_inner().unwrap().finish().unwrap()
}

fn good(permissions: &[&str]) -> Vec<u8> {
    package(&[
        ("manifest.json", manifest(permissions).to_string().into_bytes()),
        ("ui/index.html", b"<!doctype html><script type=module src=app.js></script>".to_vec()),
        ("ui/app.js", b"parent.postMessage({ type: 'ready' }, '*')".to_vec()),
    ])
}

async fn install(srv: &TestServer, bytes: Vec<u8>) -> Reply {
    call(srv, true, Method::POST, "/api/v1/apps", Some((bytes, "application/gzip"))).await
}

/// Approves what is installed now as acme.notes, naming its package.
async fn approve(srv: &TestServer, permissions: &[&str], password: &str) -> Reply {
    let apps = call(srv, true, Method::GET, "/api/v1/apps", None).await.json;
    let sha = apps["apps"][0]["sha256"].as_str().unwrap_or_default().to_string();
    approve_package(srv, &sha, permissions, password).await
}

async fn approve_package(srv: &TestServer, sha256: &str, permissions: &[&str], password: &str) -> Reply {
    let body = json!({ "sha256": sha256, "permissions": permissions, "current_password": password }).to_string().into_bytes();
    call(srv, true, Method::PUT, "/api/v1/apps/acme.notes/approval", Some((body, "application/json"))).await
}

#[ntex::test]
async fn an_app_is_served_only_once_approved_and_only_with_a_ticket() {
    let srv = server().await;

    let r = install(&srv, good(&["notifications"])).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert!(r.json["approved_permissions"].is_null());

    // Waiting: listed, and nothing serves it.
    let r = call(&srv, true, Method::GET, "/api/v1/apps", None).await;
    assert_eq!(r.json["apps"][0]["id"], "acme.notes");
    assert_eq!(call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/launch", None).await.status, 404);

    // Approval asks for the password and for exactly what the manifest lists.
    assert_eq!(approve(&srv, &["notifications"], "wrong").await.status, 403);
    assert_eq!(approve(&srv, &[], common::PASSWORD).await.status, 409);
    let r = approve(&srv, &["notifications"], common::PASSWORD).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!(r.json["approved_permissions"], json!(["notifications"]));

    let r = call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/launch", None).await;
    assert_eq!(r.status, 200);
    let url = r.json["url"].as_str().unwrap().to_string();
    assert!(url.ends_with("/index.html"));

    // The UI: no bearer needed, the ticket is the key; sandboxed, no network.
    let r = call(&srv, false, Method::GET, &url, None).await;
    assert_eq!(r.status, 200);
    let csp = r.headers.get("content-security-policy").unwrap().to_str().unwrap();
    assert!(csp.starts_with("sandbox allow-scripts"), "{csp}");
    assert!(csp.contains("connect-src 'none'"), "{csp}");
    assert_eq!(r.headers.get("x-content-type-options").unwrap(), "nosniff");
    assert!(String::from_utf8_lossy(&r.bytes).contains("app.js"));
    let js = call(&srv, false, Method::GET, &url.replace("index.html", "app.js"), None).await;
    assert_eq!(js.headers.get("content-type").unwrap(), "text/javascript; charset=utf-8");

    // A ticket whose MAC is not the agent's opens nothing.
    let ticket = url.split('/').nth(6).unwrap();
    let expiry = ticket.split('.').next().unwrap();
    let forged = url.replace(ticket, &format!("{expiry}.{}", "0".repeat(64)));
    assert_eq!(call(&srv, false, Method::GET, &forged, None).await.status, 403);
    for path in ["../manifest.json", "%2e%2e/manifest.json", "missing.js"] {
        let r = call(&srv, false, Method::GET, &url.replace("index.html", path), None).await;
        assert_eq!(r.status, 404, "{path}");
    }
    // The manifest is not part of the UI.
    let r = call(&srv, false, Method::GET, &url.replace("index.html", "../manifest.json"), None).await;
    assert!(!String::from_utf8_lossy(&r.bytes).contains("\"publisher\""));
}

#[ntex::test]
async fn new_code_waits_for_approval_again() {
    let srv = server().await;
    install(&srv, good(&["notifications"])).await;
    approve(&srv, &["notifications"], common::PASSWORD).await;

    let r = install(&srv, good(&["notifications"])).await;
    assert_eq!(r.json["approved_permissions"], json!(["notifications"]), "the same package: still approved");
    // Other code under the same version and asks: an upload needs no
    // password, so it never inherits an approval.
    let mut other = manifest(&["notifications"]);
    other["title"] = json!("Notes 2");
    let r = install(&srv, package(&[("manifest.json", other.to_string().into_bytes()), ("ui/index.html", b"x".to_vec())])).await;
    assert!(r.json["approved_permissions"].is_null(), "new code: waits");
    assert_eq!(call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/launch", None).await.status, 404);
}

#[ntex::test]
async fn an_approval_names_the_package_it_was_given_for() {
    let srv = server().await;
    let first = install(&srv, good(&[])).await.json["sha256"].as_str().unwrap().to_string();
    // Replaced while the admin was reading the first.
    let mut other = manifest(&[]);
    other["title"] = json!("Other");
    install(&srv, package(&[("manifest.json", other.to_string().into_bytes()), ("ui/index.html", b"x".to_vec())])).await;
    let r = approve_package(&srv, &first, &[], common::PASSWORD).await;
    assert_eq!(r.status, 409);
    let r = call(&srv, true, Method::GET, "/api/v1/apps", None).await;
    assert!(r.json["apps"][0]["approved_permissions"].is_null());
}

#[ntex::test]
async fn a_built_in_apps_id_is_not_taken() {
    let srv = server().await;
    let mut m = manifest(&[]);
    m["publisher"] = json!("serverbox");
    m["name"] = json!("terminal");
    let r = install(&srv, package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec())])).await;
    assert_eq!(r.json["error"], "invalidId");
}

#[ntex::test]
async fn archive_headers_are_bounded_too() {
    let srv = server().await;
    // A GNU long-name header declaring 30 MiB: tar reads such a header whole.
    let mut builder = tar::Builder::new(flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast()));
    let mut header = tar::Header::new_gnu();
    header.set_entry_type(tar::EntryType::GNULongName);
    header.set_size(30 << 20);
    header.as_old_mut().name[..13].copy_from_slice(b"././@LongLink");
    header.set_cksum();
    builder.append(&header, std::io::repeat(b'a').take(30 << 20)).unwrap();
    let bytes = builder.into_inner().unwrap().finish().unwrap();
    let r = install(&srv, bytes).await;
    assert_eq!(r.status, 400, "{}", r.json);
}

#[ntex::test]
async fn removing_asks_for_the_password() {
    let srv = server().await;
    install(&srv, good(&[])).await;
    let wrong = json!({ "current_password": "nope" }).to_string().into_bytes();
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((wrong, "application/json"))).await;
    assert_eq!(r.status, 403);
    let right = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((right.clone(), "application/json"))).await;
    assert_eq!(r.status, 204);
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((right, "application/json"))).await;
    assert_eq!(r.status, 404);
}

#[ntex::test]
async fn a_package_is_refused_whole_for_any_bad_entry() {
    let srv = server().await;
    let m = manifest(&[]).to_string().into_bytes();
    let index = b"<p>hi</p>".to_vec();
    let cases: Vec<(Vec<u8>, u16, &str)> = vec![
        (b"not a package".to_vec(), 400, "notAPackage"),
        (package(&[("ui/index.html", index.clone())]), 400, "noManifest"),
        (package(&[("manifest.json", m.clone())]), 400, "noEntry"),
        (package(&[("manifest.json", m.clone()), ("ui/index.html", index.clone()), ("ui/../../etc/x", b"x".to_vec())]), 400, "invalidPath"),
        (package(&[("manifest.json", m.clone()), ("ui/index.html", index.clone()), ("/etc/x", b"x".to_vec())]), 400, "invalidPath"),
        (package(&[("manifest.json", m.clone()), ("ui/index.html", index.clone()), ("ui/link", b"->/etc/passwd".to_vec())]), 400, "notAFile"),
        (package(&[("manifest.json", m.clone()), ("ui/index.html", index.clone()), ("bin/run", b"x".to_vec())]), 400, "unexpectedFile"),
        (package(&[("manifest.json", b"{".to_vec()), ("ui/index.html", index.clone())]), 400, "invalidManifest"),
        // Small on the wire, past the bound once inflated.
        (package(&[("manifest.json", m.clone()), ("ui/index.html", index.clone()), ("ui/big.bin", vec![0u8; 21 << 20])]), 413, "tooLarge"),
    ];
    for (bytes, status, code) in cases {
        let r = install(&srv, bytes).await;
        assert_eq!((r.status, r.json["error"].as_str()), (status, Some(code)), "{}", r.json);
    }
    let r = call(&srv, true, Method::GET, "/api/v1/apps", None).await;
    assert_eq!(r.json["apps"], json!([]), "nothing kept of a refused package");
}

// ---------------------------------------------------------------------------
// Backends (`kind: wasm`, API 2: a component)
// ---------------------------------------------------------------------------

/// `tests/apps/probe` built for wasm32-wasip2, once per test binary.
fn probe() -> Vec<u8> {
    static WASM: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
    WASM.get_or_init(|| {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/apps/probe");
        let target = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../target/app-guests");
        let status = std::process::Command::new(env!("CARGO"))
            .args(["build", "--release", "--target", "wasm32-wasip2", "--manifest-path"])
            .arg(dir.join("Cargo.toml"))
            .arg("--target-dir")
            .arg(&target)
            .env_remove("RUSTFLAGS")
            .status()
            .expect("cargo");
        assert!(status.success(), "building the probe needs `rustup target add wasm32-wasip2`");
        std::fs::read(target.join("wasm32-wasip2/release/sbm_app_probe.wasm")).unwrap()
    })
    .clone()
}

fn wasm_package(wasm: Vec<u8>, permissions: &[&str]) -> Vec<u8> {
    wasm_package_with_http_allow(wasm, permissions, &[])
}

fn wasm_package_with_http_allow(
    wasm: Vec<u8>,
    permissions: &[&str],
    http_allow: &[&str],
) -> Vec<u8> {
    let mut m = manifest(permissions);
    m["kind"] = json!("wasm");
    m["api"] = json!(2);
    if !http_allow.is_empty() {
        m["httpAllow"] = json!(http_allow);
    }
    package(&[
        ("manifest.json", m.to_string().into_bytes()),
        ("ui/index.html", b"<p>backend</p>".to_vec()),
        ("backend.wasm", wasm),
    ])
}

/// Permissions imported by the all-in-one `probe.wasm` fixture (`shell`, `root`, `http`).
const PROBE_REQUIRED_PERMS: &[&str] = &["process", "root", "network"];

async fn installed_backend(srv: &TestServer, extra_permissions: &[&str]) {
    installed_backend_with_http_allow(srv, extra_permissions, &[]).await;
}

async fn installed_backend_with_http_allow(
    srv: &TestServer,
    extra_permissions: &[&str],
    http_allow: &[&str],
) {
    let mut perms: Vec<&str> = PROBE_REQUIRED_PERMS.to_vec();
    for p in extra_permissions {
        if !perms.contains(p) {
            perms.push(p);
        }
    }
    let r = install(srv, wasm_package_with_http_allow(probe(), &perms, http_allow)).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!(approve(srv, &perms, common::PASSWORD).await.status, 200);
}

async fn call_fn(srv: &TestServer, function: &str, args: serde_json::Value) -> Reply {
    let body = json!({ "function": function, "args": args }).to_string().into_bytes();
    call(srv, true, Method::POST, "/api/v1/apps/acme.notes/call", Some((body, "application/json"))).await
}

async fn start_job(srv: &TestServer, function: &str, args: serde_json::Value) -> Reply {
    let body = json!({ "function": function, "args": args }).to_string().into_bytes();
    call(srv, true, Method::POST, "/api/v1/apps/acme.notes/jobs", Some((body, "application/json"))).await
}

/// The job once it is no longer running.
async fn ended(srv: &TestServer) -> serde_json::Value {
    for _ in 0..200 {
        let r = call(srv, true, Method::GET, "/api/v1/apps/acme.notes/jobs", None).await;
        if r.json["state"] != "running" {
            return r.json;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    panic!("the job did not end");
}

#[ntex::test]
async fn a_backend_answers_typed_calls_in_json() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    let args = json!({ "text": "hi", "count": 3, "tags": ["a"], "maybeNote": null, "shade": "veryDark", "shape": { "tag": "circle", "val": 2 } });
    let r = call_fn(&srv, "echo", args.clone()).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!(r.json["value"], args);

    let r = call_fn(&srv, "echo", json!({ "text": "hi", "count": -1, "tags": [], "shade": "light", "shape": { "tag": "noneAtAll" } })).await;
    assert_eq!((r.status, r.json["error"].as_str()), (400, Some("invalidArgument")), "{}", r.json);
    assert_eq!(r.json["message"], "$.count: not an integer in range");
    let r = call_fn(&srv, "echo", json!({ "nope": 1 })).await;
    assert_eq!((r.status, r.json["message"].as_str()), (400, Some("$: unknown parameter nope")));
    assert_eq!(call_fn(&srv, "missing", json!(null)).await.json["error"], "unknownFunction");
    // A job is not a call.
    assert_eq!(call_fn(&srv, "count", json!({ "lines": 1 })).await.status, 404);

    // The app's own error, by gRPC's code.
    let r = call_fn(&srv, "refuse", json!(null)).await;
    assert_eq!((r.status, r.json.clone()), (409, json!({ "error": "failedPrecondition", "message": "notScanned" })));
}

#[ntex::test]
async fn what_an_apps_calls_used_is_told() {
    let srv = server().await;
    let usage = async || call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/usage", None).await;
    assert_eq!(usage().await.status, 404);
    installed_backend(&srv, &[]).await;
    call_fn(&srv, "refuse", json!(null)).await;
    let shown = usage().await.json;
    let total = &shown["usage"]["total"];
    assert_eq!((&total["unanswered"], &shown["probes"]), (&json!(0), &json!([])));
    // With the hook that told it of its approval, which may be on its way.
    for more in [&total["calls"], &total["cpu_us"], &shown["usage"]["peak_memory"]] {
        assert!(more.as_u64().unwrap() > 0, "{shown}");
    }
    assert_eq!(call(&srv, false, Method::GET, "/api/v1/apps/acme.notes/usage", None).await.status, 401);
}

#[ntex::test]
async fn a_backend_is_stopped_by_its_bounds() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    // 64 MiB of memory.
    let r = call_fn(&srv, "grow", json!(null)).await;
    assert_eq!((r.status, r.json["error"].as_str()), (422, Some("trap")), "{}", r.json);
    // 10 s of its own work.
    let r = call_fn(&srv, "spin", json!(null)).await;
    assert_eq!((r.status, r.json["error"].as_str()), (422, Some("trap")), "{}", r.json);
    // The agent is still here.
    assert_eq!(call_fn(&srv, "refuse", json!(null)).await.status, 409);
}

#[ntex::test]
async fn an_update_can_be_rolled_back_with_what_was_approved_then() {
    let (srv, state) = server_and_state(common::database().await).await;
    let version = |v: &str, page: &str, permissions: &[&str]| {
        let mut m = manifest(permissions);
        m["version"] = json!(v);
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", page.as_bytes().to_vec())])
    };
    let app = async || call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0].clone();
    let rollback = async |password: &str| {
        let body = json!({ "current_password": password }).to_string().into_bytes();
        call(&srv, true, Method::POST, "/api/v1/apps/acme.notes/rollback", Some((body, "application/json"))).await
    };
    let page = async || -> Vec<u8> {
        let sha: String = sqlx::query_scalar("SELECT sha256 FROM desk_app_file WHERE path = 'ui/index.html'").fetch_one(&state.db).await.unwrap();
        state.blobs.read(&sha).await.unwrap().expect("the page is still there")
    };

    install(&srv, version("1.0.0", "one", &["notifications"])).await;
    approve(&srv, &["notifications"], common::PASSWORD).await;
    assert_eq!(rollback(common::PASSWORD).await.status, 404);

    // Not approved: the version that ran is what is kept, whatever comes after.
    install(&srv, version("2.0.0", "two", &["background"])).await;
    install(&srv, version("3.0.0", "three", &["background"])).await;
    assert_eq!(app().await["previous_version"], "1.0.0");
    approve(&srv, &["background"], common::PASSWORD).await;
    state.blobs.collect(&state.db).await.unwrap();

    assert_eq!(rollback("not the password").await.status, 403);
    // Stale expected_version is rejected with 409 versionChanged without mutating state.
    let stale_body = json!({ "current_password": common::PASSWORD, "expected_version": "0.9.9" })
        .to_string()
        .into_bytes();
    let stale = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/acme.notes/rollback",
        Some((stale_body, "application/json")),
    )
    .await;
    assert_eq!((stale.status, stale.json["error"].as_str()), (409, Some("versionChanged")));
    assert_eq!(app().await["version"], "3.0.0");

    let r = rollback(common::PASSWORD).await;
    assert_eq!(r.status, 200, "{}", r.json);
    let a = app().await;
    assert_eq!(
        (a["version"].as_str(), a["previous_version"].as_str(), a["rolled_back_from"].as_str()),
        (Some("1.0.0"), Some("3.0.0"), Some("3.0.0"))
    );
    assert_eq!(a["approved_permissions"], json!(["notifications"]));
    assert_eq!(page().await, b"one");

    // Forward again, and an install by hand forgets it.
    state.blobs.collect(&state.db).await.unwrap();
    assert_eq!(rollback(common::PASSWORD).await.json["version"], "3.0.0");
    assert_eq!(page().await, b"three");
    install(&srv, version("4.0.0", "four", &["background"])).await;
    let a = app().await;
    assert_eq!((a["previous_version"].as_str(), &a["rolled_back_from"]), (Some("3.0.0"), &json!(null)));
}

/// A key of a publisher's own.
fn publisher_key() -> PqdsaKeyPair {
    PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap()
}

/// A page of [publisher]'s, signed with [key] when there is one.
fn signed(publisher: &str, name: &str, version: &str, key: Option<&PqdsaKeyPair>) -> Vec<u8> {
    let mut m = manifest(&[]);
    (m["publisher"], m["name"], m["version"]) = (json!(publisher), json!(name), json!(version));
    let mut files = std::collections::BTreeMap::from([
        ("manifest.json".to_string(), m.to_string().into_bytes()),
        ("ui/index.html".to_string(), b"<p>hi</p>".to_vec()),
    ]);
    if let Some(pair) = key {
        let mut signature = vec![0; ML_DSA_87_SIGNING.signature_len()];
        pair.sign(&Sha256::digest(listing(&files).as_bytes()), &mut signature).unwrap();
        let key = format!("{PUBLISHER_KEY_PREFIX}{}", STANDARD.encode(pair.public_key().as_ref()));
        files.insert("SIGNATURE".into(), json!({ "key": key, "signature": STANDARD.encode(signature) }).to_string().into_bytes());
    }
    let entries: Vec<(&str, Vec<u8>)> = files.iter().map(|(p, d)| (p.as_str(), d.clone())).collect();
    package(&entries)
}

#[ntex::test]
async fn an_app_does_not_go_back_from_a_signed_version_to_an_unsigned_one() {
    let (srv, state) = server_and_state(common::database().await).await;
    let key = publisher_key();
    for (version, key) in [("1.0.0", None), ("2.0.0", None), ("3.0.0", Some(&key))] {
        assert_eq!(install(&srv, signed("acme", "notes", version, key)).await.status, 200);
        assert_eq!(approve(&srv, &[], common::PASSWORD).await.status, 200);
    }
    assert_eq!(call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0]["previous_version"], json!(null));
    assert_eq!(roll_back(&srv).await.status, 404);

    // One left there all the same is held to what an install is.
    assert_eq!(install(&srv, signed("acme", "notes", "4.0.0", Some(&key))).await.status, 200);
    assert_eq!(approve(&srv, &[], common::PASSWORD).await.status, 200);
    sqlx::query("UPDATE desk_app_previous SET publisher_key = NULL").execute(&state.db).await.unwrap();
    let r = roll_back(&srv).await;
    assert_eq!((r.status, r.json["error"].as_str()), (409, Some("publisherKeyChanged")));
}

#[ntex::test]
async fn a_publisher_goes_on_signing_with_its_first_key() {
    let (srv, state) = server_and_state(common::database().await).await;
    let (one, other) = (publisher_key(), publisher_key());
    let first = install(&srv, signed("acme", "notes", "1.0.0", Some(&one))).await;
    assert_eq!(first.status, 200, "{}", first.json);
    let key = first.json["publisher_key"].as_str().unwrap().to_string();
    assert_eq!(first.json["signed_by"], json!(null));
    for (name, key) in [("notes", None), ("notes", Some(&other)), ("todo", None), ("todo", Some(&other))] {
        let r = install(&srv, signed("acme", name, "2.0.0", key)).await;
        assert_eq!((r.status, r.json["error"].as_str()), (409, Some("publisherKeyChanged")), "{name}");
    }
    assert_eq!(install(&srv, signed("acme", "todo", "2.0.0", Some(&one))).await.json["publisher_key"], key.as_str());
    // A publisher whose name only begins the same is another one.
    assert_eq!(install(&srv, signed("acme_labs", "notes", "1.0.0", None)).await.status, 200);

    // What was set stays with the publisher it was given to, not with the id.
    for app in ["acme.notes", "acme_labs.notes"] {
        sqlx::query("INSERT INTO desk_app_secret (app_id, key, secret) VALUES (?, 'token', 'x')").bind(app).execute(&state.db).await.unwrap();
    }
    assert_eq!(install(&srv, signed("acme", "notes", "2.0.0", Some(&one))).await.status, 200);
    assert_eq!(install(&srv, signed("acme_labs", "notes", "2.0.0", Some(&other))).await.status, 200);
    let kept: Vec<String> = sqlx::query_scalar("SELECT app_id FROM desk_app_secret").fetch_all(&state.db).await.unwrap();
    assert_eq!(kept, ["acme.notes"]);

    for name in ["notes", "todo"] {
        let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
        let r = call(&srv, true, Method::DELETE, &format!("/api/v1/apps/acme.{name}"), Some((body, "application/json"))).await;
        assert_eq!(r.status, 204);
    }
    assert_eq!(install(&srv, signed("acme", "notes", "3.0.0", Some(&other))).await.status, 200);
}

#[ntex::test]
async fn a_withdrawn_version_neither_runs_nor_installs() {
    use sbm_app_runtime::revocation::Revocations;

    let (srv, state) = server_and_state(common::database().await).await;
    installed_backend(&srv, &[]).await;
    let launch = async || call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/launch", None).await.status;
    assert_eq!(launch().await, 200);
    start_job(&srv, "forever", json!(null)).await;

    // A list ServerBox did not sign says nothing.
    state.stacks.catalog.desk.revocations.lock().unwrap().push(
        json!({ "list": "{\"issued\":9,\"entries\":[{\"id\":\"acme.notes\",\"reason\":\"x\"}]}", "key": "serverbox-plugin-mldsa87-2026", "signature": "AAAA" }).to_string(),
    );
    apps::apply_revocations(&state).await;
    assert_eq!(launch().await, 200);

    let reason = json!({ "en": "Leaks keys", "zh-CN": "泄露密钥" });
    state.apps.set_revocations(Revocations::unsigned(1, json!([{ "id": "acme.notes", "versions": ["1.0.0"], "reason": reason }]))).unwrap();
    apps::apply_revocations(&state).await;
    apps::apply_revocations(&state).await;
    let app = call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0].clone();
    assert_eq!(app["revoked"], reason);
    assert_eq!(launch().await, 403);
    let r = call_fn(&srv, "refuse", json!(null)).await;
    assert_eq!((r.status, r.json["error"].as_str()), (403, Some("appRevoked")));
    assert_eq!(call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/jobs", None).await.status, 404, "its job was ended");
    hooks::sampled_at(&state, true, std::time::Instant::now()).await;
    let notices: Vec<String> = sqlx::query_scalar("SELECT kind FROM desk_notification").fetch_all(&state.db).await.unwrap();
    assert_eq!(notices, ["app.revoked"], "told once");
    let r = install(&srv, wasm_package(probe(), PROBE_REQUIRED_PERMS)).await;
    assert_eq!((r.status, r.json["error"].as_str()), (403, Some("appRevoked")));

    // A version the list does not name takes its place and runs.
    let mut m = manifest(PROBE_REQUIRED_PERMS);
    (m["kind"], m["api"], m["version"]) = (json!("wasm"), json!(2), json!("1.0.1"));
    let fixed = package(&[
        ("manifest.json", m.to_string().into_bytes()),
        ("ui/index.html", b"<p>fixed</p>".to_vec()),
        ("backend.wasm", probe()),
    ]);
    assert_eq!(install(&srv, fixed).await.status, 200);
    assert_eq!(approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await.status, 200);
    assert_eq!(call_fn(&srv, "refuse", json!(null)).await.status, 409);
    assert_eq!(told(&srv).await, Vec::<String>::new(), "no hook ran while it was withdrawn");
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::POST, "/api/v1/apps/acme.notes/rollback", Some((body, "application/json"))).await;
    assert_eq!(r.status, 404, "what was withdrawn is not kept to go back to: {}", r.json);
}

/// Revocations of [version]s of acme.notes, in force.
async fn withdraw(state: &AppState, issued: u64, versions: &[&str]) {
    use sbm_app_runtime::revocation::Revocations;
    let list = Revocations::unsigned(issued, json!([{ "id": "acme.notes", "versions": versions, "reason": "Leaks keys" }]));
    state.apps.set_revocations(list).unwrap();
    apps::check_revoked(state).await;
}

fn page_package(version: &str) -> Vec<u8> {
    let mut m = manifest(&["notifications"]);
    m["version"] = json!(version);
    package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", version.as_bytes().to_vec())])
}

async fn installed_page(srv: &TestServer, version: &str) {
    assert_eq!(install(srv, page_package(version)).await.status, 200);
    assert_eq!(approve(srv, &["notifications"], common::PASSWORD).await.status, 200);
}

async fn roll_back(srv: &TestServer) -> Reply {
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    call(srv, true, Method::POST, "/api/v1/apps/acme.notes/rollback", Some((body, "application/json"))).await
}

async fn times_told(state: &AppState) -> i64 {
    sqlx::query_scalar("SELECT COUNT(*) FROM desk_notification WHERE kind = 'app.revoked'").fetch_one(&state.db).await.unwrap()
}

#[ntex::test]
async fn a_withdrawal_is_told_once_and_holds_after_a_restart() {
    let db = common::database().await;
    let (srv, state) = server_and_state(db.clone()).await;
    installed_page(&srv, "1.0.0").await;
    withdraw(&state, 1, &["1.0.0"]).await;
    withdraw(&state, 2, &["1.0.0", "0.9.0"]).await;
    assert_eq!(times_told(&state).await, 1);

    // Another agent over the same database, with the list it kept.
    let config = Config { jwt_secret: Some(SECRET.to_string()), ..Default::default() };
    let again: Arc<AppState> = AppState::new(Arc::new(config), db);
    withdraw(&again, 2, &["1.0.0", "0.9.0"]).await;
    assert!(again.apps.halted("acme.notes"));
    assert_eq!(times_told(&again).await, 1, "told before the restart");

    // Taken back, then withdrawn after all: another withdrawal.
    withdraw(&again, 3, &["9.9.9"]).await;
    assert!(!again.apps.halted("acme.notes"));
    withdraw(&again, 4, &["1.0.0"]).await;
    assert_eq!(times_told(&again).await, 2);
}

#[ntex::test]
async fn a_withdrawn_version_is_not_approved_and_leaves_with_its_app() {
    let (srv, state) = server_and_state(common::database().await).await;
    install(&srv, page_package("1.0.0")).await;
    withdraw(&state, 1, &["1.0.0"]).await;
    let r = approve(&srv, &["notifications"], common::PASSWORD).await;
    assert_eq!((r.status, r.json["error"].as_str()), (403, Some("appRevoked")));

    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((body, "application/json"))).await;
    assert_eq!(r.status, 204);
    assert!(state.apps.revoked("acme.notes").is_none(), "a later install under the id is another package");
}

#[ntex::test]
async fn only_a_version_that_may_run_is_kept_to_go_back_to() {
    let (srv, state) = server_and_state(common::database().await).await;
    let previous = async || call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0]["previous_version"].clone();
    for version in ["1.0.0", "2.0.0"] {
        installed_page(&srv, version).await;
    }
    assert_eq!(previous().await, "1.0.0");
    // Withdrawn while it is only kept.
    withdraw(&state, 1, &["1.0.0"]).await;
    assert_eq!(previous().await, json!(null));
    assert_eq!(roll_back(&srv).await.status, 404);

    // Withdrawn while it runs, and replaced.
    withdraw(&state, 2, &["2.0.0"]).await;
    installed_page(&srv, "3.0.0").await;
    assert_eq!(previous().await, json!(null));

    // Kept from before the agent was updated past what it is for.
    installed_page(&srv, "4.0.0").await;
    sqlx::query("UPDATE desk_app_previous SET manifest = json_set(manifest, '$.maxHostVersion', json('{\"monitor\":\"0.0.1\"}'))")
        .execute(&state.db)
        .await
        .unwrap();
    let r = roll_back(&srv).await;
    assert_eq!((r.status, r.json["error"].as_str()), (409, Some("unsupportedHostVersion")), "{}", r.json);
    assert_eq!(call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0]["version"], "4.0.0");
}

#[ntex::test]
async fn an_app_that_keeps_trapping_is_stopped_until_resumed() {
    let (srv, state) = server_and_state(common::database().await).await;
    installed_backend(&srv, &[]).await;
    let stopped = async || call(&srv, true, Method::GET, "/api/v1/apps", None).await.json["apps"][0]["stopped"].clone();
    for _ in 0..sbm_app_runtime::breaker::TRIP_AFTER {
        assert_eq!(stopped().await, json!(null));
        assert_eq!(call_fn(&srv, "grow", json!(null)).await.json["error"], "trap");
    }
    assert_eq!(stopped().await, json!({ "entry": "api", "fault": "trap" }));
    let r = call_fn(&srv, "refuse", json!(null)).await;
    assert_eq!((r.status, r.json["error"].as_str()), (503, Some("appStopped")));
    hooks::sampled_at(&state, true, std::time::Instant::now()).await;
    let (kind, params): (String, String) = sqlx::query_as("SELECT kind, params FROM desk_notification").fetch_one(&state.db).await.unwrap();
    assert_eq!((kind.as_str(), params.as_str()), ("app.stopped", r#"{"app":"acme.notes","fault":"trap"}"#));

    let resume = async || call(&srv, true, Method::POST, "/api/v1/apps/acme.notes/resume", None).await.status;
    assert_eq!(resume().await, 204);
    assert_eq!(resume().await, 404, "not stopped any more");
    assert_eq!(stopped().await, json!(null));
    // No hook ran while it was stopped.
    assert_eq!(told(&srv).await, Vec::<String>::new());

    // New code, approved, starts with a clean slate.
    for _ in 0..sbm_app_runtime::breaker::TRIP_AFTER {
        call_fn(&srv, "grow", json!(null)).await;
    }
    assert_ne!(stopped().await, json!(null));
    installed_backend(&srv, &[]).await;
    assert_eq!(call_fn(&srv, "refuse", json!(null)).await.status, 409);
}

#[ntex::test]
async fn host_functions_need_the_permission() {
    let srv = server().await;
    // Install-time import verification refuses a wasm importing `shell`/`root`/`http`
    // when its manifest omits those permissions.
    let r = install(&srv, wasm_package(probe(), &[])).await;
    assert_eq!((r.status, r.json["error"].as_str()), (400, Some("invalidBackend")), "{}", r.json);
    assert!(r.json["detail"].as_str().unwrap_or_default().contains("process"), "{}", r.json);

    let srv = server().await;
    installed_backend(&srv, &[]).await;
    let r = call_fn(&srv, "run", json!({ "script": "echo hi" })).await;
    assert_eq!(r.json["value"], if cfg!(windows) { "hi\r\n" } else { "hi\n" }, "{}", r.json);
    // Root needs the desk's sudo password with the call, whatever was
    // approved.
    let r = call_fn(&srv, "asRoot", json!({ "script": "id -u" })).await;
    assert_eq!((r.status, r.json["message"].as_str()), (403, Some("sudo")));
    // `job` is a job's own.
    let r = call_fn(&srv, "lineOutside", json!(null)).await;
    assert_eq!(r.json, json!({ "error": "failedPrecondition", "message": "notAJob" }));
}

// ---------------------------------------------------------------------------
// Lifecycle hooks (`sbm:app/hooks`)
// ---------------------------------------------------------------------------

const CONNECTED: &str = "connected local local";
const STATUS: &str = "status local local";

async fn put_fn(srv: &TestServer, key: &str, value: &str) {
    assert_eq!(call_fn(srv, "put", json!({ "key": key, "value": value })).await.status, 200);
}

async fn get_fn(srv: &TestServer, key: &str) -> String {
    call_fn(srv, "get", json!({ "key": key })).await.json["value"].as_str().unwrap_or_default().to_string()
}

/// The events of the machine the app was told of since this was last asked, and
/// not of the app's own.
async fn told(srv: &TestServer) -> Vec<String> {
    let events = get_fn(srv, "events").await.lines().filter(|e| !e.starts_with("HookEvent::Plugin")).map(str::to_string).collect();
    put_fn(srv, "events", "").await;
    events
}

/// What [expected] of the app's events is, once it was told of as many: some are
/// told beside the answer to a request.
async fn told_soon(srv: &TestServer, expected: &[&str]) {
    let mut events = String::new();
    for _ in 0..100 {
        events = get_fn(srv, "events").await;
        if events.lines().count() >= expected.len() {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert_eq!(events.lines().collect::<Vec<_>>(), expected);
    put_fn(srv, "events", "").await;
}

#[ntex::test]
async fn an_app_is_told_of_the_machine_once_a_connection_and_not_too_often() {
    let (srv, state) = server_and_state(common::database().await).await;
    // Ahead of the clock: a delivery counts from the later of its sample and the
    // real time, and installing and approving may take more than a second.
    let t0 = std::time::Instant::now() + std::time::Duration::from_secs(3600);
    let after = |secs: u64| t0 + std::time::Duration::from_secs(secs);

    // Installed and not approved: told nothing.
    assert_eq!(install(&srv, wasm_package(probe(), PROBE_REQUIRED_PERMS)).await.status, 200);
    hooks::sampled_at(&state, true, t0).await;
    assert_eq!(approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await.status, 200);
    // Wait for the background PluginEnabled delivery before clearing events so
    // it cannot race with `told()`.
    told_soon(&srv, &[r#"HookEvent::PluginEnabled(VersionChange { previous: None, version: "1.0.0" })"#]).await;

    // Approved while the agent runs: told of the connection it missed.
    hooks::sampled_at(&state, true, after(1)).await;
    assert_eq!(told(&srv).await, [CONNECTED, STATUS]);
    hooks::sampled_at(&state, true, after(4)).await;
    assert_eq!(told(&srv).await, Vec::<String>::new());
    hooks::sampled_at(&state, true, after(11)).await;
    assert_eq!(told(&srv).await, [STATUS]);

    // A sample that fails, told once; then one that succeeds: a new connection.
    hooks::sampled_at(&state, false, after(12)).await;
    assert_eq!(told(&srv).await, ["disconnected local failed", "error local status"]);
    hooks::sampled_at(&state, false, after(13)).await;
    assert_eq!(told(&srv).await, Vec::<String>::new());
    hooks::sampled_at(&state, true, after(14)).await;
    assert_eq!(told(&srv).await, [CONNECTED]);

    // A replacement waits for its approval, and is told anew.
    installed_backend(&srv, &["metrics"]).await;
    hooks::sampled_at(&state, true, after(15)).await;
    assert_eq!(told(&srv).await, [CONNECTED, STATUS]);
}

#[ntex::test]
async fn an_app_reads_what_is_set_and_no_one_reads_a_secret_back() {
    let (srv, state) = server_and_state(common::database().await).await;
    let version = |v: &str| {
        let mut m = manifest(PROBE_REQUIRED_PERMS);
        (m["kind"], m["api"], m["version"]) = (json!("wasm"), json!(2), json!(v));
        m["settings"] = json!([
            { "key": "endpoint", "title": { "en": "Endpoint" }, "type": "string" },
            { "key": "every", "title": "Every", "type": "number", "default": 30, "max": 60, "integer": true },
            { "key": "token", "title": "Token", "type": "secret", "required": true },
        ]);
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])
    };
    let get = async || call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/settings", None).await;
    let put = async |values: serde_json::Value| {
        let body = json!({ "values": values }).to_string().into_bytes();
        call(&srv, true, Method::PUT, "/api/v1/apps/acme.notes/settings", Some((body, "application/json"))).await
    };
    let read = async |key: &str| call_fn(&srv, "setting", json!({ "key": key })).await.json["value"].clone();
    assert_eq!(get().await.status, 404);

    install(&srv, version("1.0.0")).await;
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;
    told_soon(&srv, &[r#"HookEvent::PluginEnabled(VersionChange { previous: None, version: "1.0.0" })"#]).await;
    let form = get().await.json["settings"].clone();
    assert_eq!(form[0], json!({ "key": "endpoint", "title": { "en": "Endpoint" }, "type": "string", "value": null, "set": false }));
    assert_eq!((&form[1]["value"], &form[1]["set"]), (&json!(30.0), &json!(false)));
    assert_eq!((read("endpoint").await, read("every").await, read("token").await), (json!("none"), json!("number 30"), json!("none")));

    let refused = put(json!({ "endpoint": "http://a", "every": 0.5, "token": "", "other": true })).await;
    assert_eq!(refused.status, 422);
    assert_eq!(refused.json, json!({ "error": "invalidSettings", "problems": { "every": "notWhole", "token": "required", "other": "unknown" } }));
    assert_eq!(read("endpoint").await, json!("none"));

    let saved = put(json!({ "endpoint": "http://a", "every": 45, "token": "s3cret" })).await;
    assert_eq!((saved.status, &saved.json), (200, &get().await.json));
    assert_eq!((&saved.json["settings"][2]["value"], &saved.json["settings"][2]["set"]), (&json!(null), &json!(true)));
    assert!(!saved.json.to_string().contains("s3cret"));
    told_soon(&srv, &[r#"HookEvent::SettingsChanged(SettingsChange { keys: ["endpoint", "every", "token"] })"#]).await;
    assert_eq!((read("endpoint").await, read("every").await, read("token").await), (json!("text http://a"), json!("number 45"), json!("text s3cret")));
    let audited: Vec<String> = sqlx::query_scalar("SELECT detail FROM access_log WHERE detail LIKE 'app settings%'").fetch_all(&state.db).await.unwrap();
    assert_eq!(audited, ["app settings acme.notes endpoint every token"]);

    // Kept through an update; gone with the app.
    install(&srv, version("2.0.0")).await;
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;
    assert_eq!(read("token").await, json!("text s3cret"));
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    assert_eq!(call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((body, "application/json"))).await.status, 204);
    install(&srv, version("2.0.0")).await;
    assert!(get().await.json["settings"].as_array().unwrap().iter().all(|f| f["set"] == json!(false)));
}

#[ntex::test]
async fn a_command_of_the_manifest_runs_on_this_machine_and_is_audited() {
    let (srv, state) = server_and_state(common::database().await).await;
    let mut m = manifest(PROBE_REQUIRED_PERMS);
    (m["kind"], m["api"]) = (json!("wasm"), json!(2));
    m["commands"] = json!([
        { "id": "clean", "title": "Clean", "contexts": ["container"],
          "args": [{ "key": "days", "title": "Days", "type": "number", "default": 7, "min": 1 }] },
    ]);
    let run = async |command: &str, body: serde_json::Value| {
        let path = format!("/api/v1/apps/acme.notes/commands/{command}");
        call(&srv, true, Method::POST, &path, Some((body.to_string().into_bytes(), "application/json"))).await
    };
    let web = json!({ "tag": "container", "val": { "id": "c1", "name": "web" } });
    assert_eq!(run("clean", json!({ "target": web })).await.status, 404);
    install(&srv, package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])).await;
    // Installed and not approved.
    assert_eq!(run("clean", json!({ "target": web })).await.status, 404);
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;

    let ran = run("clean", json!({ "target": web })).await;
    assert_eq!((ran.status, &ran.json), (200, &json!({ "text": r#"clean local container c1 web {"days":7.0}"# })));
    let refused = run("clean", json!({ "target": web, "args": { "days": 0, "x": 1 } })).await;
    assert_eq!((refused.status, &refused.json["problems"]), (422, &json!({ "days": "outOfRange", "x": "unknown" })));
    assert_eq!(run("clean", json!({ "target": { "tag": "server" } })).await.json["error"], "wrongContext");
    assert_eq!(run("silent", json!({ "target": { "tag": "server" } })).await.json["error"], "unknownCommand");
    let audited: Vec<String> = sqlx::query_scalar("SELECT detail FROM access_log WHERE detail LIKE '%command%'").fetch_all(&state.db).await.unwrap();
    assert_eq!(audited, ["app acme.notes command clean"]);
}

#[ntex::test]
async fn an_agent_runs_the_commands_the_owner_allows() {
    let (srv, state) = server_and_state(common::database().await).await;
    let version = |v: &str, commands: serde_json::Value| {
        let mut m = manifest(PROBE_REQUIRED_PERMS);
        (m["kind"], m["api"], m["version"], m["commands"]) = (json!("wasm"), json!(2), json!(v), commands);
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])
    };
    let clean = json!({ "id": "clean", "title": "Clean", "contexts": ["server", "file"], "agent": true,
                        "args": [{ "key": "days", "title": "Days", "type": "number", "default": 7, "min": 1 }] });
    let mine = json!({ "id": "mine", "title": "Mine", "contexts": ["server"] });
    let allow = async |commands: &[&str], password: &str| {
        let body = json!({ "commands": commands, "current_password": password }).to_string().into_bytes();
        call(&srv, true, Method::PUT, "/api/v1/apps/acme.notes/agent", Some((body, "application/json"))).await
    };
    let offered = async || agent::offered(&state).await.into_iter().map(|c| c.tool).collect::<Vec<_>>();

    install(&srv, version("1.0.0", json!([clean, mine]))).await;
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;
    // Approving the app does not allow an agent anything.
    assert_eq!(offered().await, Vec::<String>::new());
    assert_eq!(allow(&["clean"], "wrong").await.status, 403);
    // One the manifest does not call fit for an agent is the person's.
    assert_eq!(allow(&["mine"], common::PASSWORD).await.json["error"], "invalidCommands");
    assert_eq!(allow(&["clean"], common::PASSWORD).await.json["agent_commands"], json!(["clean"]));
    assert_eq!(offered().await, ["app_acme__notes__clean"]);

    let command = agent::offered(&state).await.remove(0);
    let run = async |arguments: serde_json::Value| agent::run(&state, &command, &arguments).await;
    assert_eq!(run(json!({})).await.unwrap().as_deref(), Some(r#"clean local server {"days":7.0}"#));
    assert_eq!(
        run(json!({ "target": { "kind": "file", "path": "/a" }, "args": { "days": 2 } })).await.unwrap().as_deref(),
        Some(r#"clean local file /a {"days":2.0}"#)
    );
    assert_eq!(run(json!({ "args": { "days": 0 } })).await.unwrap_err(), "args.days: the value is out of range");
    assert_eq!(run(json!({ "target": { "kind": "container", "id": "c" } })).await.unwrap_err(), "the command does not apply here");

    // An update keeps what was allowed, waits for its approval, and asks again
    // for what it adds.
    let more = json!({ "id": "more", "title": "More", "contexts": ["server"], "agent": true });
    install(&srv, version("2.0.0", json!([clean, more]))).await;
    assert_eq!(offered().await, Vec::<String>::new());
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;
    assert_eq!(offered().await, ["app_acme__notes__clean"]);

    allow(&[], common::PASSWORD).await;
    assert_eq!(offered().await, Vec::<String>::new());
    assert!(run(json!({})).await.is_err());
}

#[ntex::test]
async fn an_app_that_watches_metrics_is_told_what_changed() {
    let (srv, state) = server_and_state(common::database().await).await;
    let mut perms = PROBE_REQUIRED_PERMS.to_vec();
    let watching = |perms: &[&str], patterns: &[&str]| {
        let mut m = manifest(perms);
        (m["kind"], m["api"], m["watchMetrics"]) = (json!("wasm"), json!(2), json!(patterns));
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])
    };
    let patterns = ["plugin.acme.ups.*", "plugin.acme.notes.*", "core.x"];
    assert_eq!(install(&srv, watching(&perms, &patterns)).await.json["error"], "invalidWatchMetrics");
    perms.push("status");
    install(&srv, watching(&perms, &patterns)).await;
    approve(&srv, &perms, common::PASSWORD).await;

    let publish = |plugin: &str, key: &str, value: f64| {
        let sample = MetricSample { key: key.into(), labels: vec![], value: MetricValue::Gauge(value), ts_ms: 0, unit: None };
        state.apps.metrics.publish_plugin("local", plugin, vec![sample]).unwrap();
    };
    publish("acme.ups", "plugin.acme.ups.charge", 80.0);
    publish("acme.other", "plugin.acme.other.x", 1.0);
    // Its own: it knows of those.
    publish("acme.notes", "plugin.acme.notes.x", 1.0);
    let change = r#"HookEvent::MetricsChanged(MetricsChange { server-id: "local", keys: ["plugin.acme.ups.charge"] })"#;
    let changes = async || told(&srv).await.into_iter().filter(|e| e.contains("MetricsChange")).collect::<Vec<_>>();
    let now = std::time::Instant::now();
    hooks::tell_metric_changes(&state, now).await;
    assert_eq!(changes().await, [change]);

    let later = now + sbm_app_runtime::watch::WATCH_MIN_INTERVAL;
    hooks::tell_metric_changes(&state, later).await;
    assert_eq!(changes().await, Vec::<String>::new());
    publish("acme.ups", "plugin.acme.ups.charge", 79.0);
    hooks::tell_metric_changes(&state, later).await;
    assert_eq!(changes().await, [change]);
}

#[ntex::test]
async fn an_app_that_guards_an_action_is_asked_before_it_is_done() {
    let (srv, state) = server_and_state(common::database().await).await;
    let mut perms = PROBE_REQUIRED_PERMS.to_vec();
    let guarding = |perms: &[&str], guards: serde_json::Value| {
        let mut m = manifest(perms);
        (m["kind"], m["api"], m["title"], m["guards"]) = (json!("wasm"), json!(2), json!("Keeper"), guards);
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])
    };
    let container = |target: &str| GuardedAction::Container(TargetAction { target: target.into(), action: "stop".into() });
    let asked = async |action: GuardedAction| match guards::check(&state, &action).await {
        Ok(()) => Vec::new(),
        Err(objections) => objections.iter().map(|o| o.to_string()).collect::<Vec<_>>(),
    };

    let open = json!({ "actions": ["container", "file-delete"], "timeoutMs": 500 });
    assert_eq!(install(&srv, guarding(&perms, open.clone())).await.json["error"], "invalidGuards");
    perms.push("guard");
    install(&srv, guarding(&perms, open)).await;
    // Installed and not approved.
    assert_eq!(asked(container("kept")).await, Vec::<String>::new());
    approve(&srv, &perms, common::PASSWORD).await;
    assert_eq!(asked(container("kept")).await, ["refused by Keeper: container stop kept on local"]);
    assert_eq!(asked(container("web")).await, Vec::<String>::new());
    // Not one of its actions.
    assert_eq!(asked(GuardedAction::Power(PowerAction::Reboot)).await, Vec::<String>::new());

    // A file is there until the app lets it go, and a refusal names who refused.
    let dir = tempfile::tempdir().unwrap();
    let remove = async |name: &str| {
        let path = dir.path().join(name);
        std::fs::write(&path, "x").unwrap();
        let body = json!({ "path": path, "recursive": false }).to_string().into_bytes();
        let reply = call(&srv, true, Method::DELETE, "/api/v1/fs/remove", Some((body, "application/json"))).await;
        (reply, path)
    };
    let (kept, path) = remove("a.keep").await;
    let path_text = path.canonicalize().unwrap().display().to_string();
    assert_eq!(kept.status, 409);
    assert_eq!(
        kept.json,
        json!({ "error": "guarded", "objections": [{ "id": "acme.notes", "title": "Keeper", "reason": format!("delete {path_text} on local") }] })
    );
    assert!(path.exists());
    let (gone, path) = remove("a.txt").await;
    assert_eq!(gone.status, 200, "{}", gone.json);
    assert!(!path.exists());
    let denied: Vec<(String, String)> =
        sqlx::query_as("SELECT subject, detail FROM access_log WHERE action = 'denied'").fetch_all(&state.db).await.unwrap();
    assert_eq!(denied, [(format!("remove {path_text}"), "acme.notes".to_string())]);

    // One that fails lets it be done, and is stopped once it keeps failing.
    for target in ["error", "trap", "spin", "trap", "trap", "trap", "trap"] {
        assert_eq!(asked(container(target)).await, Vec::<String>::new());
    }
    assert!(state.apps.halted("acme.notes"));
    assert_eq!(asked(container("kept")).await, Vec::<String>::new());

    // Set to refuse then, it does, and goes on being asked.
    install(&srv, guarding(&perms, json!({ "actions": ["container"], "timeoutMs": 500, "onFailure": "deny" }))).await;
    approve(&srv, &perms, common::PASSWORD).await;
    for target in ["error", "trap", "spin", "trap", "trap", "trap", "trap"] {
        assert_eq!(asked(container(target)).await, ["refused: Keeper did not answer"], "{target}");
    }
    assert!(!state.apps.halted("acme.notes"));
    assert_eq!(asked(container("web")).await, Vec::<String>::new());
}

#[ntex::test]
async fn an_app_is_told_of_its_own_changes_and_of_what_it_may_hear() {
    use sbm_app_runtime::hooks::{HookEvent, RATE_MAX};
    use server_box_monitor::monitoring::rules::Firing;

    let (srv, state) = server_and_state(common::database().await).await;
    let version = |v: &str, permissions: &[&str]| {
        let mut m = manifest(permissions);
        (m["kind"], m["api"], m["version"]) = (json!("wasm"), json!(2), json!(v));
        package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())])
    };
    install(&srv, version("1.0.0", PROBE_REQUIRED_PERMS)).await;
    approve(&srv, PROBE_REQUIRED_PERMS, common::PASSWORD).await;
    told_soon(&srv, &[r#"HookEvent::PluginEnabled(VersionChange { previous: None, version: "1.0.0" })"#]).await;

    // What people do is not told without the permission.
    let stopped = HookEvent::ContainerChanged(hooks::changed("web", "stop", true));
    hooks::tell(&state, &stopped, None).await;
    assert_eq!(told(&srv).await, Vec::<String>::new());

    let granted: Vec<&str> = PROBE_REQUIRED_PERMS.iter().copied().chain(["events"]).collect();
    install(&srv, version("2.0.0", &granted)).await;
    approve(&srv, &granted, common::PASSWORD).await;
    told_soon(&srv, &[r#"HookEvent::PluginUpdated(VersionChange { previous: Some("1.0.0"), version: "2.0.0" })"#]).await;
    hooks::tell(&state, &stopped, None).await;
    assert_eq!(
        told(&srv).await,
        [r#"HookEvent::ContainerChanged(TargetChange { server-id: "local", target: "web", action: "stop", ok: true })"#]
    );

    // A rule that starts firing, goes on, and stops.
    let fired = Firing {
        rule: "CPU".into(),
        monitor_type: "cpu".into(),
        matcher: "cpu".into(),
        threshold: ">=90%".into(),
        value: "93.20%".into(),
        message: "secret words".into(),
    };
    let (started, ended) = state.desk.rules_checked(&state.db, vec![fired.clone()]).await;
    assert_eq!((started.len(), ended.len()), (1, 0));
    hooks::spawn_alerts(&state, started, ended);
    let alert = r#"Alert { server-id: "local", rule: "CPU", metric: "cpu", value: "93.20%", threshold: ">=90%" }"#;
    told_soon(&srv, &[&format!("HookEvent::AlertFiring({alert})")]).await;
    let (started, ended) = state.desk.rules_checked(&state.db, vec![fired]).await;
    assert_eq!((started.len(), ended.len()), (0, 0));
    let (started, ended) = state.desk.rules_checked(&state.db, vec![]).await;
    hooks::spawn_alerts(&state, started, ended);
    told_soon(&srv, &[&format!("HookEvent::AlertResolved({alert})")]).await;

    // A script in a loop is not an instance each: one of these was told above.
    for _ in 0..RATE_MAX + 5 {
        hooks::tell(&state, &stopped, None).await;
    }
    assert_eq!(told(&srv).await.len(), RATE_MAX - 1);

    // Repeating approval on an already-approved package is idempotent and does
    // not fire a duplicate PluginEnabled.
    assert_eq!(approve(&srv, &granted, common::PASSWORD).await.status, 200);
    tokio::time::sleep(std::time::Duration::from_millis(80)).await;
    assert_eq!(get_fn(&srv, "events").await, "");

    // Rolling back tells the app of its version change.
    let rb_body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let rb = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/acme.notes/rollback",
        Some((rb_body, "application/json")),
    )
    .await;
    assert_eq!(rb.status, 200);
    told_soon(&srv, &[r#"HookEvent::PluginUpdated(VersionChange { previous: Some("2.0.0"), version: "1.0.0" })"#]).await;

    // Uploading a replacement when rollback is impossible (e.g. previous version
    // withdrawn) still preserves the lifecycle predecessor across approval, even
    // across multiple consecutive unapproved uploads.
    withdraw(&state, 1, &["1.0.0"]).await;
    install(&srv, version("2.5.0", &granted)).await;
    install(&srv, version("3.0.0", &granted)).await;
    assert_eq!(approve(&srv, &granted, common::PASSWORD).await.status, 200);
    told_soon(&srv, &[r#"HookEvent::PluginUpdated(VersionChange { previous: Some("1.0.0"), version: "3.0.0" })"#]).await;
}

#[ntex::test]
async fn a_hook_may_do_what_a_call_without_a_password_may() {
    let (srv, state) = server_and_state(common::database().await).await;
    installed_backend(&srv, &[]).await;
    put_fn(&srv, "hook-run", "echo hi").await;
    put_fn(&srv, "hook-root", "id -u").await;
    hooks::sampled_at(&state, true, std::time::Instant::now()).await;
    let ran = get_fn(&srv, "hook-ran").await;
    assert!(ran.starts_with("Ok(\"hi"), "{ran}");
    let rooted = get_fn(&srv, "hook-rooted").await;
    assert!(rooted.contains("PermissionDenied") && rooted.contains("sudo"), "{rooted}");
}

#[cfg(unix)]
#[ntex::test]
async fn a_hook_runs_alone_and_ends_with_its_app() {
    let (srv, state) = server_and_state(common::database().await).await;
    installed_backend(&srv, &[]).await;
    let dir = tempfile::tempdir().unwrap();
    let began = dir.path().join("began");
    put_fn(&srv, "hook-run", &format!("echo x >> '{}'; sleep 60", began.display())).await;

    let t0 = std::time::Instant::now();
    let running = {
        let state = state.clone();
        ntex::rt::spawn(async move { hooks::sampled_at(&state, true, t0).await })
    };
    while !began.exists() {
        assert!(t0.elapsed() < std::time::Duration::from_secs(8), "the hook did not begin");
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }

    // Due again, and still at it: the sample after does not wait for it.
    let next = std::time::Instant::now();
    hooks::sampled_at(&state, true, t0 + std::time::Duration::from_secs(30)).await;
    assert!(next.elapsed() < std::time::Duration::from_secs(2));

    let removed = std::time::Instant::now();
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((body, "application/json"))).await;
    assert_eq!(r.status, 204, "{}", r.json);
    running.await.unwrap();
    assert!(removed.elapsed() < std::time::Duration::from_secs(5), "{:?}", removed.elapsed());
    // Neither the second sample nor the `status` left after `connected` ran it.
    assert_eq!(std::fs::read_to_string(&began).unwrap(), "x\n");
}

#[cfg(unix)]
#[ntex::test]
async fn a_hook_is_stopped_at_its_wall() {
    let (srv, state) = server_and_state(common::database().await).await;
    installed_backend(&srv, &[]).await;
    put_fn(&srv, "hook-run", "sleep 60").await;
    let began = std::time::Instant::now();
    hooks::sampled_at(&state, true, began).await;
    // `connected`, then `status`.
    let wall = server_box_monitor::apps::runtime::HOOK_WALL;
    assert!((wall..wall * 2 + std::time::Duration::from_secs(5)).contains(&began.elapsed()), "{:?}", began.elapsed());
    assert_eq!(told(&srv).await, [CONNECTED, STATUS]);
}

#[ntex::test]
async fn providers_and_their_keys_need_their_permission() {
    let db = common::database().await;
    let settings: config::SettingsWrite = serde_json::from_value(json!({
        "model": { "provider": "local", "id": "m" },
        "providers": [{ "id": "local", "name": "Local", "api": "openai-completions", "baseUrl": "http://127.0.0.1:9/v1", "models": [{ "id": "m" }] }],
        "credentials": { "local": "sk-probe" },
    }))
    .unwrap();
    let (srv, state) = server_and_state(db).await;
    config::store(&state.db, &state.sealer, &settings).await.unwrap().unwrap();
    installed_backend(&srv, &[]).await;
    let r = call_fn(&srv, "providers", json!(null)).await;
    assert_eq!((r.status, r.json.clone()), (403, json!({ "error": "permissionDenied", "message": "providers" })));

    // The same app asking for them, approved again.
    installed_backend(&srv, &["providers"]).await;
    let r = call_fn(&srv, "providers", json!(null)).await;
    assert_eq!(r.json["value"], json!([["local"], "sk-probe"]), "{}", r.json);
}

#[ntex::test]
async fn a_backend_reaches_http_with_the_permission_and_keeps_files_in_its_folder() {
    use sha2::{Digest, Sha256};
    let srv = server().await;
    let url = srv.url("/api/v1/plain");
    // Missing `network` permission is rejected at install time because `probe` imports `http`.
    let rejected = install(&srv, wasm_package(probe(), &["process", "root"])).await;
    assert_eq!((rejected.status, rejected.json["error"].as_str()), (400, Some("invalidBackend")), "{}", rejected.json);
    assert!(rejected.json["detail"].as_str().unwrap_or_default().contains("network"), "{}", rejected.json);

    // Third-party apps without `httpAllow: ["loopback"]` are blocked from
    // reaching loopback targets by the SSRF boundary.
    installed_backend(&srv, &["network"]).await;
    let blocked = call_fn(&srv, "fetchText", json!({ "url": url })).await;
    assert_eq!((blocked.status, blocked.json["error"].as_str()), (403, Some("permissionDenied")), "{}", blocked.json);

    installed_backend_with_http_allow(&srv, &["network"], &["loopback"]).await;
    let r = call_fn(&srv, "fetchText", json!({ "url": url })).await;
    assert_eq!(r.json["value"], json!([200, PLAIN]), "{}", r.json);
    // The last line has no line break.
    let r = call_fn(&srv, "countLines", json!({ "url": url })).await;
    assert_eq!(r.json["value"], 3, "{}", r.json);
    // A plain request follows no redirect; a download does.
    let r = call_fn(&srv, "fetchText", json!({ "url": srv.url("/api/v1/moved") })).await;
    assert_eq!(r.json["value"][0], 302, "{}", r.json);
    let r = call_fn(&srv, "fetchText", json!({ "url": "file:///etc/passwd" })).await;
    assert_eq!(r.json["error"], "invalidArgument");
    let r = call_fn(&srv, "save", json!({ "url": srv.url("/api/v1/apps"), "sha256": "0".repeat(64), "name": "x" })).await;
    assert_eq!(r.json, json!({ "error": "unavailable", "message": "HTTP 401" }));

    let digest = hex::encode(Sha256::digest(PLAIN));
    let r = call_fn(&srv, "save", json!({ "url": url, "sha256": "0".repeat(64), "name": "x.json" })).await;
    assert_eq!(r.json["error"], "failedPrecondition", "{}", r.json);
    let r = call_fn(&srv, "save", json!({ "url": url, "sha256": digest, "name": "../x.json" })).await;
    assert_eq!(r.json["error"], "invalidArgument");
    let r = call_fn(&srv, "save", json!({ "url": srv.url("/api/v1/moved"), "sha256": digest, "name": "x.json" })).await;
    let path = r.json["value"].as_str().unwrap_or_else(|| panic!("a path: {}", r.json)).to_string();
    assert_eq!(std::fs::read_to_string(&path).unwrap(), PLAIN);
    let dir = call_fn(&srv, "ownDir", json!(null)).await.json["value"].as_str().unwrap().to_string();
    assert!(path.starts_with(&dir) && dir.ends_with("acme.notes"), "{path} in {dir}");

    // Removing the app takes its folder.
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((json!({ "current_password": common::PASSWORD }).to_string().into_bytes(), "application/json"))).await;
    assert!(r.status < 300, "{}", r.json);
    assert!(!std::path::Path::new(&dir).exists());
}

#[ntex::test]
async fn a_job_runs_a_script_as_the_account_with_its_lines() {
    let srv = server().await;
    installed_backend(&srv, &["process"]).await;
    assert_eq!(start_job(&srv, "shell", json!({ "script": "echo a; echo b; exit 3" })).await.status, 202);
    let done = ended(&srv).await;
    assert_eq!((done["state"].as_str(), done["value"].as_i64()), (Some("succeeded"), Some(3)), "{done}");
    let lines: Vec<&str> = done["lines"].as_array().unwrap().iter().map(|l| l["text"].as_str().unwrap()).collect();
    assert_eq!(lines, ["# [script]", "a", "b"]);
}

#[ntex::test]
async fn a_backend_keeps_what_it_stores() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    assert_eq!(call_fn(&srv, "get", json!({ "key": "k" })).await.json["value"], json!(null));
    assert_eq!(call_fn(&srv, "put", json!({ "key": "k", "value": "{\"n\":42}" })).await.status, 200);
    assert_eq!(call_fn(&srv, "get", json!({ "key": "k" })).await.json["value"], "{\"n\":42}");
    // Arbitrary UTF-8 bytes are allowed by `sbm:app/store`, while invalid keys are rejected.
    assert_eq!(call_fn(&srv, "put", json!({ "key": "raw", "value": "plain-text" })).await.status, 200);
    assert_eq!(call_fn(&srv, "get", json!({ "key": "raw" })).await.json["value"], "plain-text");
    let r = call_fn(&srv, "put", json!({ "key": "", "value": "x" })).await;
    assert_eq!((r.status, r.json["error"].as_str()), (400, Some("invalidArgument")));
    let r = call(&srv, true, Method::GET, "/api/v1/apps", None).await;
    assert_eq!(r.status, 200);
}

#[ntex::test]
async fn a_job_streams_its_lines_and_answers_once_done() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    let r = start_job(&srv, "count", json!({ "lines": 3 })).await;
    assert_eq!(r.status, 202, "{}", r.json);
    assert_eq!(r.json["function"], "count");
    let done = ended(&srv).await;
    assert_eq!(done["state"], "succeeded", "{done}");
    assert_eq!(done["value"], 3);
    let lines: Vec<&str> = done["lines"].as_array().unwrap().iter().map(|l| l["text"].as_str().unwrap()).collect();
    assert_eq!(lines, ["line 0", "line 1", "line 2"]);
    // A call is not a job.
    assert_eq!(start_job(&srv, "echo", json!(null)).await.status, 404);
}

#[ntex::test]
async fn a_job_runs_alone_and_stops_when_cancelled() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    assert_eq!(start_job(&srv, "forever", json!(null)).await.status, 202);
    let r = start_job(&srv, "count", json!({ "lines": 1 })).await;
    assert_eq!((r.status, r.json["message"].as_str()), (409, Some("busy")));
    let r = call(&srv, true, Method::POST, "/api/v1/apps/acme.notes/jobs/cancel", None).await;
    assert_eq!(r.status, 202);
    let done = ended(&srv).await;
    assert_eq!((done["state"].as_str(), done["error"]["error"].as_str()), (Some("cancelled"), Some("cancelled")), "{done}");
}

#[ntex::test]
async fn removing_an_app_ends_its_job() {
    let srv = server().await;
    installed_backend(&srv, &[]).await;
    assert_eq!(start_job(&srv, "forever", json!(null)).await.status, 202);
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::DELETE, "/api/v1/apps/acme.notes", Some((body, "application/json"))).await;
    assert!(r.status < 300, "{}", r.json);
    // Installed again: none of the old one's job.
    installed_backend(&srv, &[]).await;
    let r = call(&srv, true, Method::GET, "/api/v1/apps/acme.notes/jobs", None).await;
    assert_eq!(r.status, 404, "{}", r.json);
    assert_eq!(start_job(&srv, "count", json!({ "lines": 1 })).await.status, 202);
}

#[ntex::test]
async fn a_backend_must_be_a_component_of_api_2() {
    let srv = server().await;
    // API 1's core module.
    let mut m = manifest(&[]);
    m["kind"] = json!("wasm");
    let old = package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("backend.wasm", probe())]);
    assert_eq!(install(&srv, old).await.json["error"], "unsupportedApi");
    // Not a component.
    let r = install(&srv, wasm_package(wat::parse_str("(module)").unwrap(), &[])).await;
    assert_eq!((r.status, r.json["error"].as_str()), (400, Some("invalidBackend")), "{}", r.json);
}

#[ntex::test]
async fn a_package_brings_a_backend_only_as_wasm() {
    // Built first: it takes longer than the server keeps an idle connection.
    let backend = probe();
    let srv = server().await;
    let mut m = manifest(&[]);
    m["kind"] = json!("wasm");
    m["api"] = json!(2);
    let no_backend = package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec())]);
    assert_eq!(install(&srv, no_backend).await.json["error"], "backendMismatch");
    let stray = package(&[
        ("manifest.json", manifest(&[]).to_string().into_bytes()),
        ("ui/index.html", b"x".to_vec()),
        ("backend.wasm", backend),
    ]);
    assert_eq!(install(&srv, stray).await.json["error"], "backendMismatch");
    // A web app has no backend to call.
    install(&srv, good(&[])).await;
    approve(&srv, &[], common::PASSWORD).await;
    assert_eq!(call_fn(&srv, "x", json!(null)).await.status, 404);
}

// ---------------------------------------------------------------------------
// The catalog and first-party signatures
// ---------------------------------------------------------------------------

#[ntex::test]
async fn the_catalog_offers_the_shipped_packages_signed() {
    let srv = server().await;
    let r = call(&srv, true, Method::GET, "/api/v1/apps/catalog", None).await;
    assert_eq!(r.status, 200, "{}", r.json);
    let agents = r.json["apps"].as_array().unwrap().iter().find(|a| a["id"] == "serverbox.agent_tools").cloned().expect("AI agents is offered");
    assert_eq!((agents["signedBy"].as_str(), agents["source"].as_str()), (Some("serverbox-plugin-mldsa87-2026"), Some("bundled")));
    assert_eq!(agents["manifest"]["permissions"], json!(["process", "providers"]));
    // Only where it runs: Kernels on Debian and Ubuntu.
    let systems = server_box_monitor::api::machine::systems();
    let kernels = r.json["apps"].as_array().unwrap().iter().any(|a| a["id"] == "serverbox.kernel");
    assert_eq!(kernels, systems.iter().any(|s| s == "debian" || s == "ubuntu"), "{systems:?}");

    // Installed from it as an upload is: waiting, then approved.
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", None).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!((r.json["signed_by"].as_str(), r.json["approved_permissions"].is_null()), (Some("serverbox-plugin-mldsa87-2026"), true));
    let body = json!({ "sha256": r.json["sha256"], "permissions": ["process", "providers"], "current_password": common::PASSWORD }).to_string().into_bytes();
    let r = call(&srv, true, Method::PUT, "/api/v1/apps/serverbox.agent_tools/approval", Some((body, "application/json"))).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!(call(&srv, true, Method::POST, "/api/v1/apps/catalog/nobody.here/install", None).await.status, 404);

    // The panel's own publisher, unsigned: refused.
    let mut m = manifest(&[]);
    m["publisher"] = json!("serverbox");
    let unsigned = package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec())]);
    assert_eq!(install(&srv, unsigned).await.json["error"], "invalidId");
    // A signed app is replaced only by a package with its signature: an
    // unsigned upload of its id is refused before its publisher is.
    let mut m = manifest(&["root"]);
    m["publisher"] = json!("serverbox");
    m["name"] = json!("cleanup");
    let swapped = package(&[("manifest.json", m.to_string().into_bytes()), ("ui/index.html", b"x".to_vec()), ("SIGNATURE", br#"{"key":"other","signature":"AA=="}"#.to_vec())]);
    assert_eq!(install(&srv, swapped).await.json["error"], "invalidId");
}

/// The installed apps' ids, each with whether it is approved.
async fn installed(srv: &TestServer) -> Vec<(String, bool)> {
    let r = call(srv, true, Method::GET, "/api/v1/apps", None).await;
    r.json["apps"].as_array().unwrap().iter().map(|a| (a["id"].as_str().unwrap().to_string(), !a["approved_permissions"].is_null())).collect()
}

#[ntex::test]
async fn the_shipped_apps_are_installed_on_their_own_and_stay_removed_once_removed() {
    let (srv, state) = server_and_state(common::database().await).await;
    apps::keep_first_party(&state).await;
    let apps = installed(&srv).await;
    for id in ["serverbox.agent_tools", "serverbox.inference"] {
        assert!(apps.contains(&(id.to_string(), true)), "{id} installed and approved: {apps:?}");
    }
    // The others only on the systems they are for.
    let systems = server_box_monitor::api::machine::systems();
    let is = |name: &str| systems.iter().any(|s| s == name);
    let debian = is("debian") || is("ubuntu");
    for (id, here) in [
        ("serverbox.cleanup", is("linux")),
        ("serverbox.proxy", is("linux")),
        ("serverbox.tailscale", is("linux")),
        ("serverbox.kernel", debian),
        ("serverbox.ubuntu_pro", is("ubuntu")),
    ] {
        assert_eq!(apps.contains(&(id.to_string(), true)), here, "{id} on {systems:?}: {apps:?}");
    }

    // Removed: not back on the next pass.
    let body = json!({ "current_password": common::PASSWORD }).to_string().into_bytes();
    assert_eq!(call(&srv, true, Method::DELETE, "/api/v1/apps/serverbox.agent_tools", Some((body, "application/json"))).await.status, 204);
    apps::keep_first_party(&state).await;
    assert!(!installed(&srv).await.iter().any(|(id, _)| id == "serverbox.agent_tools"));

    // Installed again from the store without the password: it waits for the
    // admin's approval, which the agent does not give in their place.
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", None).await;
    assert_eq!((r.status, r.json["approved_permissions"].is_null()), (200, true), "{}", r.json);
    let sha = r.json["sha256"].clone();
    apps::keep_first_party(&state).await;
    assert!(installed(&srv).await.contains(&("serverbox.agent_tools".to_string(), false)));

    // With the password and what the manifest asks: installed and approved at
    // once; asking for other permissions is a screen out of date.
    let offered = |permissions: serde_json::Value| {
        json!({ "sha256": sha, "permissions": permissions, "current_password": common::PASSWORD }).to_string().into_bytes()
    };
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", Some((offered(json!(["process"])), "application/json"))).await;
    assert_eq!((r.status, r.json["error"].as_str()), (409, Some("permissionsChanged")), "{}", r.json);
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", Some((offered(json!(["process", "providers"])), "application/json"))).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert!(installed(&srv).await.contains(&("serverbox.agent_tools".to_string(), true)));
}

#[ntex::test]
async fn native_ui_wasm_app_installs_without_web_ui_and_serves_validated_tree() {
    // Before the first request: a build blocks this thread past the server's
    // keep-alive, and the client would reuse the connection it closed.
    let wasm = std::env::var("SBM_TEST_NATIVE_DEMO_WASM")
        .ok()
        .and_then(|p| std::fs::read(p).ok())
        .unwrap_or_else(|| {
            static WASM: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
            WASM.get_or_init(|| {
                let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("examples/plugin-native-demo");
                let target = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../target/app-guests");
                let status = std::process::Command::new(env!("CARGO"))
                    .args(["build", "--release", "--target", "wasm32-wasip2", "--manifest-path"])
                    .arg(dir.join("Cargo.toml"))
                    .arg("--target-dir")
                    .arg(&target)
                    .env_remove("RUSTFLAGS")
                    .status()
                    .expect("cargo");
                assert!(status.success(), "building plugin-native-demo needs `rustup target add wasm32-wasip2`");
                std::fs::read(target.join("wasm32-wasip2/release/plugin_native_demo.wasm")).unwrap()
            })
            .clone()
        });

    let srv = server().await;

    // A pure-Wasm package without `ui/index.html` and without `sbm:app/ui` is rejected.
    let mut bad_m = manifest(PROBE_REQUIRED_PERMS);
    bad_m["kind"] = json!("wasm");
    bad_m["api"] = json!(2);
    let no_ui_pkg = package(&[
        ("manifest.json", bad_m.to_string().into_bytes()),
        ("backend.wasm", probe()),
    ]);
    let rejected = install(&srv, no_ui_pkg).await;
    assert_eq!((rejected.status, rejected.json["error"].as_str()), (400, Some("invalidBackend")), "{}", rejected.json);

    let manifest_bytes = include_bytes!("../examples/plugin-native-demo/manifest.json").to_vec();
    let native_pkg = package(&[("manifest.json", manifest_bytes), ("backend.wasm", wasm)]);
    let inst = install(&srv, native_pkg).await;
    assert_eq!(inst.status, 200, "{}", inst.json);
    let sha = inst.json["sha256"].as_str().unwrap().to_string();

    // Unapproved native UI app cannot serve UI calls yet.
    let pre = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/example.native_demo/ui",
        Some((json!({ "function": "spec", "args": {} }).to_string().into_bytes(), "application/json")),
    )
    .await;
    assert_eq!(pre.status, 404);

    // Approve and verify `GET /api/v1/apps` advertises `native_ui: true`.
    let approve_body = json!({
        "sha256": sha,
        "permissions": ["status", "guard"],
        "current_password": common::PASSWORD,
    })
    .to_string()
    .into_bytes();
    let appr = call(&srv, true, Method::PUT, "/api/v1/apps/example.native_demo/approval", Some((approve_body, "application/json"))).await;
    assert_eq!(appr.status, 200, "{}", appr.json);

    let list = call(&srv, true, Method::GET, "/api/v1/apps", None).await;
    assert_eq!(list.status, 200, "{}", list.json);
    let entry = list.json["apps"].as_array().unwrap().iter().find(|a| a["id"] == "example.native_demo").expect("listed");
    assert_eq!(entry["native_ui"], json!(true));

    // `ui.spec` returns a validated reactive UiSpec with derived DAG and sheets.
    let spec_resp = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/example.native_demo/ui",
        Some((json!({ "function": "spec", "args": {} }).to_string().into_bytes(), "application/json")),
    )
    .await;
    assert_eq!(spec_resp.status, 200, "{}", spec_resp.json);
    assert_eq!(spec_resp.json["spec"]["version"], 1);
    assert!(spec_resp.json["spec"]["sheets"]["metricDetail"].is_object());

    // `ui.action` returns a validated sparse patch + effects envelope.
    let action_resp = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/example.native_demo/ui",
        Some((
            json!({
                "function": "action",
                "args": { "actionId": "save", "payload": r#"{"note":"monitor-reactive"}"# }
            })
            .to_string()
            .into_bytes(),
            "application/json",
        )),
    )
    .await;
    assert_eq!(action_resp.status, 200, "{}", action_resp.json);
    assert_eq!(action_resp.json["result"]["patch"]["note"], "monitor-reactive");
    assert_eq!(action_resp.json["result"]["effects"][0]["type"], "toast");

    // `ui.card` returns a compact validated card node.
    let card = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/example.native_demo/ui",
        Some((json!({ "function": "card", "args": {} }).to_string().into_bytes(), "application/json")),
    )
    .await;
    assert_eq!(card.status, 200, "{}", card.json);
    assert_eq!(card.json["node"]["type"], "row");
}

#[ntex::test]
async fn metrics_bus_http_api_and_wasm_plugin_lifecycle() {
    let (srv, state) = server_and_state(common::database().await).await;

    // Unauthenticated requests are rejected.
    let unauth = call(&srv, false, Method::GET, "/api/v1/apps/metrics", None).await;
    assert_eq!(unauth.status, 401);

    // Core metrics published by Monitor are readable over HTTP with label filtering.
    state
        .apps
        .metrics
        .publish_core(
            "local",
            vec![
                sbm_app_runtime::metrics::MetricSample {
                    key: "core.cpu.total".into(),
                    labels: vec![],
                    value: sbm_app_runtime::metrics::MetricValue::Gauge(24.5),
                    ts_ms: 0,
                    unit: Some("%".into()),
                },
                sbm_app_runtime::metrics::MetricSample {
                    key: "core.disk.usage".into(),
                    labels: vec![("mount".into(), "/".into())],
                    value: sbm_app_runtime::metrics::MetricValue::Ratio(0.62),
                    ts_ms: 0,
                    unit: None,
                },
            ],
        )
        .unwrap();

    let latest = call(&srv, true, Method::GET, "/api/v1/apps/metrics?prefix=core.", None).await;
    assert_eq!(latest.status, 200, "{}", latest.json);
    assert!(latest.json["revision"].as_u64().unwrap() >= 1);
    assert_eq!(latest.json["samples"].as_array().unwrap().len(), 2);

    let series_kv = call(
        &srv,
        true,
        Method::GET,
        "/api/v1/apps/metrics/series?key=core.disk.usage&labels=mount=/",
        None,
    )
    .await;
    assert_eq!(series_kv.status, 200, "{}", series_kv.json);
    assert_eq!(series_kv.json["points"].as_array().unwrap().len(), 1);
    assert!((series_kv.json["points"][0]["value"].as_f64().unwrap() - 0.62).abs() < 1e-6);

    let bad_labels = call(
        &srv,
        true,
        Method::GET,
        "/api/v1/apps/metrics/series?key=core.disk.usage&labels=malformed",
        None,
    )
    .await;
    assert_eq!(bad_labels.status, 400);

    // Install & approve probe app (`acme.notes`) with `metrics` + `status`,
    // publish a plugin metric, verify HTTP visibility, then remove the app
    // and verify cleanup.
    installed_backend(&srv, &["metrics", "status"]).await;

    let pub_resp = call_fn(
        &srv,
        "publishMetric",
        json!({
            "key": "plugin.acme.notes.iops",
            "labelKey": "dev",
            "labelVal": "sda",
            "value": 1280.0,
            "unit": "iops"
        }),
    )
    .await;
    assert_eq!(pub_resp.status, 200, "{}", pub_resp.json);

    let plugin_latest = call(&srv, true, Method::GET, "/api/v1/apps/metrics?prefix=plugin.acme.notes.", None).await;
    assert_eq!(plugin_latest.status, 200, "{}", plugin_latest.json);
    assert_eq!(plugin_latest.json["samples"].as_array().unwrap().len(), 1);
    assert_eq!(plugin_latest.json["samples"][0]["key"], "plugin.acme.notes.iops");

    // Isolated per-plugin store file exists and accepts arbitrary buckets/keys
    // alongside auto-persisted metric series.
    let store_dir = state.apps.stores.store_dir("acme.notes").unwrap();
    assert!(store_dir.join("store.db").exists());
    state
        .apps
        .stores
        .set("acme.notes", "user_notes", "draft-1", br#"{"ok":true}"#, None)
        .await
        .unwrap();
    assert_eq!(
        state
            .apps
            .stores
            .get("acme.notes", "user_notes", "draft-1")
            .await
            .unwrap()
            .as_deref(),
        Some(&br#"{"ok":true}"#[..])
    );

    // Multi-day SQLite persistence: even after clearing the in-memory ring buffer
    // (simulating agent restart), 7-day history query still serves the persisted point.
    state.apps.metrics.remove_target("local");
    let persisted_7d = call(
        &srv,
        true,
        Method::GET,
        "/api/v1/apps/metrics/series?key=plugin.acme.notes.iops&labels=dev=sda&window_secs=604800",
        None,
    )
    .await;
    assert_eq!(persisted_7d.status, 200, "{}", persisted_7d.json);
    assert_eq!(persisted_7d.json["points"].as_array().unwrap().len(), 1);
    assert!((persisted_7d.json["points"][0]["value"].as_f64().unwrap() - 1280.0).abs() < 1e-6);

    // Re-publish core metrics to verify deletion only removes the uninstalled plugin's data.
    state
        .apps
        .metrics
        .publish_core(
            "local",
            vec![
                sbm_app_runtime::metrics::MetricSample {
                    key: "core.cpu.total".into(),
                    labels: vec![],
                    value: sbm_app_runtime::metrics::MetricValue::Gauge(42.5),
                    ts_ms: 0,
                    unit: Some("%".into()),
                },
                sbm_app_runtime::metrics::MetricSample {
                    key: "core.disk.usage".into(),
                    labels: vec![("mount".into(), "/".into())],
                    value: sbm_app_runtime::metrics::MetricValue::Ratio(0.62),
                    ts_ms: 0,
                    unit: None,
                },
            ],
        )
        .unwrap();

    // Removing the app clears both in-memory and SQLite persisted metrics while keeping `core.*`.
    let del = call(
        &srv,
        true,
        Method::DELETE,
        "/api/v1/apps/acme.notes",
        Some((json!({ "current_password": common::PASSWORD }).to_string().into_bytes(), "application/json")),
    )
    .await;
    assert_eq!(del.status, 204, "{}", del.json);

    let after_del = call(&srv, true, Method::GET, "/api/v1/apps/metrics?prefix=plugin.acme.notes.", None).await;
    assert_eq!(after_del.status, 200);
    assert!(after_del.json["samples"].as_array().unwrap().is_empty());
    let after_del_7d = call(
        &srv,
        true,
        Method::GET,
        "/api/v1/apps/metrics/series?key=plugin.acme.notes.iops&labels=dev=sda&window_secs=604800",
        None,
    )
    .await;
    assert_eq!(after_del_7d.status, 200);
    assert!(after_del_7d.json["points"].as_array().unwrap().is_empty());
    assert!(!store_dir.exists(), "uninstalling app must remove its isolated store dir");
    let core_still = call(&srv, true, Method::GET, "/api/v1/apps/metrics?prefix=core.", None).await;
    assert_eq!(core_still.json["samples"].as_array().unwrap().len(), 2);
}

#[ntex::test]
async fn catalog_sources_http_api_enforces_auth_reauth_limits_and_audit() {
    struct OfflineFetch;
    impl server_box_monitor::api::desk_themes::Fetch for OfflineFetch {
        fn get<'a>(
            &'a self,
            url: &'a str,
            _max: usize,
        ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, String>> + Send + 'a>> {
            let body = if url.ends_with("repos.toml") {
                Ok(b"schema = 1\nname = \"test\"\n".to_vec())
            } else {
                Err("offline".into())
            };
            Box::pin(async move { body })
        }
    }

    let (srv, state) = server_and_state(common::database().await).await;
    state
        .stacks
        .catalog
        .set_source("https://repos.example/repos.toml", Arc::new(OfflineFetch));
    state
        .stacks
        .catalog
        .set_plugin_catalog_urls(vec!["https://official.example/plugins/index.json".to_string()]);
    let json_body = |v: serde_json::Value| Some((v.to_string().into_bytes(), "application/json"));

    // Unauthenticated GET is rejected.
    assert_eq!(call(&srv, false, Method::GET, "/api/v1/apps/catalog/sources", None).await.status, 401);

    let initial = call(&srv, true, Method::GET, "/api/v1/apps/catalog/sources", None).await;
    assert_eq!(initial.status, 200, "{}", initial.json);
    assert_eq!(initial.json["official"][0], "https://official.example/plugins/index.json");
    assert!(initial.json["sources"].as_array().unwrap().is_empty());

    // Missing or wrong password is refused by reauth.
    let no_pw = call(&srv, true, Method::POST, "/api/v1/apps/catalog/sources", json_body(json!({ "url": "https://a.example/index.json" }))).await;
    assert_eq!(no_pw.status, 403, "{}", no_pw.json);
    assert_eq!(no_pw.json["error"], "reauth");
    let bad_pw = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "https://a.example/index.json", "current_password": "wrong" })),
    )
    .await;
    assert_eq!(bad_pw.status, 403, "{}", bad_pw.json);
    assert_eq!(bad_pw.json["error"], "reauth");

    // Query strings, bare `?`, http://, fragments, and userinfo are rejected.
    for bad in [
        "https://example.com/index.json?token=secret",
        "https://example.com/index.json?",
        "http://example.com/index.json",
        "https://example.com/index.json#frag",
        "https://user:pass@example.com/index.json",
    ] {
        let resp = call(
            &srv,
            true,
            Method::POST,
            "/api/v1/apps/catalog/sources",
            json_body(json!({ "url": bad, "current_password": common::PASSWORD })),
        )
        .await;
        assert_eq!(resp.status, 400, "{bad}: {}", resp.json);
        assert_eq!(resp.json["error"], "invalidUrl", "{bad}: {}", resp.json);
    }

    // Official mirror URL cannot be added as a third-party source.
    let dup_official = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/catalog/sources",
        json_body(json!({
            "url": "HTTPS://OFFICIAL.EXAMPLE:443/plugins/index.json",
            "current_password": common::PASSWORD
        })),
    )
    .await;
    assert_eq!(dup_official.status, 409, "{}", dup_official.json);
    assert_eq!(dup_official.json["error"], "alreadyOfficial");

    // Valid URL is canonicalized and duplicate adds stay idempotent.
    let added = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "  HTTPS://ONE.EXAMPLE:443/index.json  ", "current_password": common::PASSWORD })),
    )
    .await;
    assert_eq!(added.status, 200, "{}", added.json);
    assert_eq!(added.json["sources"].as_array().unwrap().len(), 1);
    assert_eq!(added.json["sources"][0]["url"], "https://one.example/index.json");

    // Simulate stale in-memory URL list; duplicate POST reconciles it with DB.
    state.stacks.catalog.set_extra_plugin_catalog_urls(Vec::new());
    let dup = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "https://one.example/index.json", "current_password": common::PASSWORD })),
    )
    .await;
    assert_eq!(dup.status, 200, "{}", dup.json);
    assert_eq!(dup.json["sources"].as_array().unwrap().len(), 1);
    assert_eq!(
        state.stacks.catalog.extra_plugin_catalog_urls(),
        vec!["https://one.example/index.json".to_string()]
    );

    // Fill up to 20 sources; the 21st is rejected with 409 tooManySources.
    for i in 2..=20 {
        let resp = call(
            &srv,
            true,
            Method::POST,
            "/api/v1/apps/catalog/sources",
            json_body(json!({
                "url": format!("https://s{i}.example/index.json"),
                "current_password": common::PASSWORD
            })),
        )
        .await;
        assert_eq!(resp.status, 200, "source {i}: {}", resp.json);
    }
    let overflow = call(
        &srv,
        true,
        Method::POST,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "https://overflow.example/index.json", "current_password": common::PASSWORD })),
    )
    .await;
    assert_eq!(overflow.status, 409, "{}", overflow.json);
    assert_eq!(overflow.json["error"], "tooManySources");

    // DELETE requires reauth and canonicalizes the target URL.
    let del_no_pw = call(
        &srv,
        true,
        Method::DELETE,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "https://one.example/index.json" })),
    )
    .await;
    assert_eq!(del_no_pw.status, 403, "{}", del_no_pw.json);
    assert_eq!(del_no_pw.json["error"], "reauth");

    let removed = call(
        &srv,
        true,
        Method::DELETE,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "HTTPS://ONE.EXAMPLE:443/index.json", "current_password": common::PASSWORD })),
    )
    .await;
    assert_eq!(removed.status, 200, "{}", removed.json);
    assert_eq!(removed.json["sources"].as_array().unwrap().len(), 19);

    // No-op DELETE reconciles stale in-memory URLs with DB.
    state
        .stacks
        .catalog
        .set_extra_plugin_catalog_urls(vec!["https://stale.example/index.json".to_string()]);
    let noop_del = call(
        &srv,
        true,
        Method::DELETE,
        "/api/v1/apps/catalog/sources",
        json_body(json!({ "url": "https://one.example/index.json", "current_password": common::PASSWORD })),
    )
    .await;
    assert_eq!(noop_del.status, 200, "{}", noop_del.json);
    assert!(
        !state
            .stacks
            .catalog
            .extra_plugin_catalog_urls()
            .contains(&"https://stale.example/index.json".to_string())
    );
    assert_eq!(state.stacks.catalog.extra_plugin_catalog_urls().len(), 19);

    // Audit records exist for add and remove and contain no query secrets.
    let details: Vec<String> = sqlx::query_scalar(
        "SELECT detail FROM access_log WHERE detail LIKE 'app catalog source %' ORDER BY id",
    )
    .fetch_all(&state.db)
    .await
    .unwrap();
    assert!(details.iter().any(|d| d == "app catalog source add https://one.example/index.json"));
    assert!(details.iter().any(|d| d == "app catalog source remove https://one.example/index.json"));
    assert!(!details.iter().any(|d| d.contains("token=secret")));
}

#[ntex::test]
async fn retired_first_party_key_migrates_one_way_to_mldsa87() {
    let (srv, state) = server_and_state(common::database().await).await;
    apps::keep_first_party(&state).await;

    let current: (String, String) = sqlx::query_as(
        "SELECT version, sha256 FROM desk_app_package WHERE app_id = 'serverbox.agent_tools'",
    )
    .fetch_one(&state.db)
    .await
    .unwrap();
    let fake_old_sha = "0".repeat(64);

    // 1. Simulate a pre-#2259 installation at an older version signed with retired `serverbox-2026`.
    sqlx::query(
        "UPDATE desk_app_package SET version = '0.1.0', sha256 = ?, signed_by = 'serverbox-2026' WHERE app_id = 'serverbox.agent_tools'",
    )
    .bind(&fake_old_sha)
    .execute(&state.db)
    .await
    .unwrap();

    // Auto-upgrade migrates it seamlessly to the active ML-DSA-87 key and does not retain the retired package for rollback.
    apps::keep_first_party(&state).await;
    let migrated: (String, String, Option<String>) = sqlx::query_as(
        "SELECT version, sha256, signed_by FROM desk_app_package WHERE app_id = 'serverbox.agent_tools'",
    )
    .fetch_one(&state.db)
    .await
    .unwrap();
    assert_eq!(migrated.0, current.0);
    assert_eq!(migrated.1, current.1);
    assert_eq!(migrated.2.as_deref(), Some("serverbox-plugin-mldsa87-2026"));
    let kept_prev: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM desk_app_previous WHERE app_id = 'serverbox.agent_tools'",
    )
    .fetch_one(&state.db)
    .await
    .unwrap();
    assert_eq!(kept_prev, 0, "retired first-party package must not be retained for rollback");

    // 2. Same-version package still on `serverbox-2026` also auto-migrates (trust upgrade).
    sqlx::query(
        "UPDATE desk_app_package SET sha256 = ?, signed_by = 'serverbox-2026' WHERE app_id = 'serverbox.agent_tools'",
    )
    .bind(&fake_old_sha)
    .execute(&state.db)
    .await
    .unwrap();
    apps::keep_first_party(&state).await;
    let migrated_same: (String, Option<String>) = sqlx::query_as(
        "SELECT sha256, signed_by FROM desk_app_package WHERE app_id = 'serverbox.agent_tools'",
    )
    .fetch_one(&state.db)
    .await
    .unwrap();
    assert_eq!(migrated_same.0, current.1);
    assert_eq!(migrated_same.1.as_deref(), Some("serverbox-plugin-mldsa87-2026"));

    // 3. Manual catalog install/upgrade from `serverbox-2026` succeeds (no 409 publisherChanged).
    sqlx::query(
        "UPDATE desk_app_package SET version = '0.1.0', sha256 = ?, signed_by = 'serverbox-2026' WHERE app_id = 'serverbox.agent_tools'",
    )
    .bind(&fake_old_sha)
    .execute(&state.db)
    .await
    .unwrap();
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", None).await;
    assert_eq!(r.status, 200, "{}", r.json);
    assert_eq!(r.json["signed_by"].as_str(), Some("serverbox-plugin-mldsa87-2026"));

    // 4. An unknown signer key is still refused with 409 publisherChanged.
    sqlx::query(
        "UPDATE desk_app_package SET version = '0.1.0', sha256 = ?, signed_by = 'unknown-signer' WHERE app_id = 'serverbox.agent_tools'",
    )
    .bind(&fake_old_sha)
    .execute(&state.db)
    .await
    .unwrap();
    let r = call(&srv, true, Method::POST, "/api/v1/apps/catalog/serverbox.agent_tools/install", None).await;
    assert_eq!(r.status, 409, "{}", r.json);
    assert_eq!(r.json["error"], "publisherChanged");

    // 5. Rollback to a retired `serverbox-2026` previous row is refused with 409 publisherChanged
    //    from both an active ML-DSA-87 install and a still-retired `serverbox-2026` install.
    for current_signer in ["serverbox-plugin-mldsa87-2026", "serverbox-2026"] {
        sqlx::query(
            "UPDATE desk_app_package SET version = ?, sha256 = ?, signed_by = ? WHERE app_id = 'serverbox.agent_tools'",
        )
        .bind(&current.0)
        .bind(&current.1)
        .bind(current_signer)
        .execute(&state.db)
        .await
        .unwrap();
        sqlx::query("DELETE FROM desk_app_previous WHERE app_id = 'serverbox.agent_tools'")
            .execute(&state.db)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO desk_app_previous (app_id, version, manifest, sha256, approved_permissions, installed_at, approved_at, signed_by, publisher_key) \
             SELECT app_id, '0.1.0', manifest, ?, COALESCE(approved_permissions, '[]'), installed_at, approved_at, 'serverbox-2026', NULL \
             FROM desk_app_package WHERE app_id = 'serverbox.agent_tools'",
        )
        .bind(&fake_old_sha)
        .execute(&state.db)
        .await
        .unwrap();
        let rb = call(
            &srv,
            true,
            Method::POST,
            "/api/v1/apps/serverbox.agent_tools/rollback",
            Some((
                json!({ "current_password": common::PASSWORD })
                    .to_string()
                    .into_bytes(),
                "application/json",
            )),
        )
        .await;
        assert_eq!(rb.status, 409, "current_signer={current_signer}: {}", rb.json);
        assert_eq!(rb.json["error"], "publisherChanged");
    }

    // 6. Uploading a new package claiming `serverbox-2026` is rejected (never trusted as first-party),
    //    and an unsigned package cannot replace an installed `serverbox-2026` app.
    let mut forged_manifest = manifest(&[]);
    forged_manifest["publisher"] = json!("serverbox");
    forged_manifest["name"] = json!("forged");
    let forged = package(&[
        ("manifest.json", forged_manifest.to_string().into_bytes()),
        ("ui/index.html", b"x".to_vec()),
        ("SIGNATURE", br#"{"key":"serverbox-2026","signature":"AAAA"}"#.to_vec()),
    ]);
    let up_forged = call(&srv, true, Method::POST, "/api/v1/apps", Some((forged, "application/gzip"))).await;
    assert_eq!(up_forged.status, 400, "{}", up_forged.json);

    let mut third_manifest = manifest(&[]);
    third_manifest["publisher"] = json!("example");
    third_manifest["name"] = json!("legacy_target");
    let unsigned_pkg = package(&[
        ("manifest.json", third_manifest.to_string().into_bytes()),
        ("ui/index.html", b"x".to_vec()),
    ]);
    let up1 = call(&srv, true, Method::POST, "/api/v1/apps", Some((unsigned_pkg.clone(), "application/gzip"))).await;
    assert_eq!(up1.status, 200, "{}", up1.json);
    sqlx::query("UPDATE desk_app_package SET signed_by = 'serverbox-2026' WHERE app_id = 'example.legacy_target'")
        .execute(&state.db)
        .await
        .unwrap();
    let up2 = call(&srv, true, Method::POST, "/api/v1/apps", Some((unsigned_pkg, "application/gzip"))).await;
    assert_eq!(up2.status, 409, "{}", up2.json);
    assert_eq!(up2.json["error"], "publisherChanged");
}
