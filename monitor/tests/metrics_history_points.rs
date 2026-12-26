//! `?max_points=` on `GET /api/v1/metrics/history`.
//!
//! How many points come back is the caller's decision, because it is a
//! property of what is drawing them: a home widget a few hundred pixels wide
//! cannot render 300, and asking for 300 means carrying them over a phone's
//! radio to throw most of them away. What the agent does with the number is
//! widen its buckets, so the answer still covers the whole window and still
//! averages every row in it — a spike survives thinning here that would not
//! survive a client dropping every Nth point.
//!
//! Two things are easy to get wrong and are asserted below: the count is a
//! ceiling rather than a suggestion, including for windows that do not divide
//! by it evenly; and a caller that names no count still gets the 300 this
//! endpoint has always answered with, since watches and widgets in the field
//! are asking exactly as they always did.

mod common;

use std::sync::{Arc, Once};

use chrono::{DateTime, Duration, Utc};
use ntex::service::map_state_factory;
use ntex::web::App;
use ntex::web::test::{self as web_test, TestServer};
use server_box_monitor::api::auth::generate_token;
use server_box_monitor::api::cors::Cors;
use server_box_monitor::api::server::{Agent, AppState, configure_api};
use server_box_monitor::core::config::Config;
use server_box_monitor::utils::http::install_crypto;

const SECRET: &str = "test-secret-that-is-long-enough-32ch";

/// The test client speaks TLS whether or not this server does, and rustls
/// refuses to pick a provider for itself.
fn ensure_crypto_provider() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        install_crypto();
    });
}

/// One row every 10 seconds over the last [`minutes`], which is denser than
/// any point count asked for below — so a short answer is the bucketing and
/// not a shortage of rows.
async fn state_with_samples(minutes: i64) -> Arc<AppState> {
    state_with_samples_every(minutes * 60, 10).await
}

/// One row every [`step_secs`] over the last [`span_secs`].
///
/// The step matters to the two tests below that are about bucket *width*: a
/// bucket narrower than the gap between rows holds one row like any other, so
/// a fixture at 10-second spacing answers identically whether the width was
/// rounded up or down and proves nothing either way.
async fn state_with_samples_every(span_secs: i64, step_secs: i64) -> Arc<AppState> {
    let rows = span_secs / step_secs;
    let now = Utc::now();
    let at: Vec<_> = (0..rows)
        .map(|i| now - Duration::seconds((rows - i) * step_secs))
        .collect();
    state_with(&at).await
}

/// One row per instant given, in the order given.
async fn state_with(at: &[DateTime<Utc>]) -> Arc<AppState> {
    ensure_crypto_provider();
    let config = Config {
        jwt_secret: Some(SECRET.to_string()),
        ..Default::default()
    };

    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();

    for (i, at) in at.iter().enumerate() {
        insert_sample(&db, *at, i as i64).await;
    }

    common::add_owner(&db).await;
    AppState::new(Arc::new(config), db)
}

/// One row, timestamped the way `store_metrics` timestamps one.
///
/// The column is written by binding a `DateTime<Utc>`, which sqlx encodes as
/// RFC 3339 (`2026-09-08T08:28:18.493098803+00:00`). A fixture that reached
/// for `datetime('now', ...)` instead — as this one did — writes
/// `2026-09-08 07:28:22`, a shape nothing in the agent produces, and the two
/// do not compare against each other as either one compares against itself.
/// That is what let a broken window bound sit here unnoticed: the fixture and
/// the query agreed with each other and with nothing that ships.
/// One row on a machine that has swap, for the series that is a percentage of
/// a total most machines leave at zero.
async fn insert_sample_with_swap(
    db: &sqlx::SqlitePool,
    at: DateTime<Utc>,
    total: i64,
    used: i64,
) {
    sqlx::query(
        "INSERT INTO system_metrics (
            timestamp, server_name, cpu_usage,
            memory_total, memory_used, swap_total, swap_used,
            disk_total, disk_used, network_rx_bytes, network_tx_bytes
         ) VALUES (?1, 'test', 1, 100, 50, ?2, ?3, 100, 50, 0, 0)",
    )
    .bind(at)
    .bind(total)
    .bind(used)
    .execute(db)
    .await
    .unwrap();
}

async fn insert_sample(db: &sqlx::SqlitePool, at: DateTime<Utc>, i: i64) {
    sqlx::query(
        "INSERT INTO system_metrics (
            timestamp, server_name, cpu_usage,
            memory_total, memory_used, disk_total, disk_used,
            network_rx_bytes, network_tx_bytes
         ) VALUES (?1, 'test', ?2, 100, 50, 100, 50, ?3, ?3)",
    )
    .bind(at)
    .bind(i as f64 % 100.0)
    .bind(i * 1000)
    .execute(db)
    .await
    .unwrap();
}

async fn test_server(state: Arc<AppState>) -> TestServer {
    web_test::server(async move |_| {
        let state = state.clone();
        map_state_factory(Agent(state), App::<Agent>::new().configure(configure_api))
    })
}

async fn history(srv: &TestServer, query: &str) -> Vec<serde_json::Value> {
    let token = generate_token(SECRET).unwrap();
    let resp = srv
        .get(format!("/api/v1/metrics/history?{query}"))
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {token}"))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "GET ?{query} failed");
    resp.json().await.unwrap()
}

/// GET [path] taking [encoding]: what the answer says it is encoded as, and its
/// body as sent.
async fn get_encoded(srv: &TestServer, path: &str, encoding: &str) -> (Option<String>, Vec<u8>) {
    let token = generate_token(SECRET).unwrap();
    let resp = srv
        .get(path)
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {token}"))
        .header("Accept-Encoding", encoding)
        .no_decompress()
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "GET {path}: {}", resp.status());
    let encoded = resp.headers().get("content-encoding").map(|v| v.to_str().unwrap().to_string());
    (encoded, resp.body().limit(4 << 20).await.unwrap().to_vec())
}

#[ntex::test]
async fn a_long_json_answer_is_compressed_for_a_client_that_takes_it() {
    let srv = test_server(state_with_samples(60).await).await;
    let path = "/api/v1/metrics/history?minutes=60";
    let (encoded, packed) = get_encoded(&srv, path, "gzip, br").await;
    assert_eq!(encoded.as_deref(), Some("gzip"));
    let mut json = Vec::new();
    std::io::Read::read_to_end(&mut flate2::read::GzDecoder::new(packed.as_slice()), &mut json).unwrap();
    assert!(packed.len() * 4 < json.len(), "{} of {}", packed.len(), json.len());
    assert!(serde_json::from_slice::<Vec<serde_json::Value>>(&json).unwrap().len() > 290);

    // Not asked for, refused, or too short to be worth it.
    for (path, offered) in [(path, "identity"), (path, "gzip;q=0"), ("/api/v1/health", "gzip")] {
        let (encoded, body) = get_encoded(&srv, path, offered).await;
        assert_eq!(encoded, None, "{path} {offered}");
        assert!(serde_json::from_slice::<serde_json::Value>(&body).is_ok());
    }
}

#[ntex::test]
async fn a_file_is_sent_as_it_is() {
    let srv = test_server(state_with_samples(1).await).await;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("a.json");
    let text = format!("[{}0]", "0,".repeat(4096));
    std::fs::write(&file, &text).unwrap();
    let path = format!("/api/v1/fs/read?path={}", file.display());
    assert_eq!(get_encoded(&srv, &path, "gzip").await, (None, text.into_bytes()));
}

#[ntex::test]
async fn cors_and_compress_preserve_both_vary_tokens() {
    let state = state_with_samples(60).await;
    let srv = web_test::server(async move |_| {
        let state = state.clone();
        map_state_factory(
            Agent(state),
            App::<Agent>::new()
                .middleware(Cors::new(vec!["https://panel.example".to_string()]))
                .configure(configure_api),
        )
    });
    let token = generate_token(SECRET).unwrap();
    let resp = srv
        .get("/api/v1/metrics/history?minutes=60")
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {token}"))
        .header("Origin", "https://panel.example")
        .header("Accept-Encoding", "gzip")
        .no_decompress()
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success());
    assert_eq!(
        resp.headers().get("content-encoding").and_then(|v| v.to_str().ok()),
        Some("gzip")
    );
    assert_eq!(
        resp.headers().get("access-control-allow-origin").and_then(|v| v.to_str().ok()),
        Some("https://panel.example")
    );
    let vary_tokens: Vec<String> = resp
        .headers()
        .get_all("vary")
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(','))
        .map(|s| s.trim().to_ascii_lowercase())
        .collect();
    assert!(vary_tokens.iter().any(|t| t == "accept-encoding"), "vary={vary_tokens:?}");
    assert!(vary_tokens.iter().any(|t| t == "origin"), "vary={vary_tokens:?}");
}

#[ntex::test]
async fn gpu_stretches_pick_latest_name_and_memory_total_out_of_order() {
    let base_secs = 1_700_000_000i64 - (1_700_000_000i64 % 600) + 600;
    let base = DateTime::from_timestamp(base_secs, 0).unwrap();
    let state = state_with(&[base + Duration::seconds(60)]).await;
    // Insert newest first, oldest second, middle third to ensure result does
    // not depend on SQLite scan order.
    for (start, end, name, mem_total) in [
        (400, 500, "GPU v2", None),
        (0, 200, "GPU v1", Some(8192i64)),
        (200, 400, "GPU v1.5", Some(16384i64)),
    ] {
        sqlx::query(
            "INSERT INTO metrics_gpu (id, start, end, name, usage_percent, memory_used, memory_total)
             VALUES ('card0', ?1, ?2, ?3, 50.0, 1024, ?4)",
        )
        .bind(base + Duration::seconds(start))
        .bind(base + Duration::seconds(end))
        .bind(name)
        .bind(mem_total)
        .execute(&state.db)
        .await
        .unwrap();
    }
    let srv = test_server(state).await;
    let points = history(
        &srv,
        &format!("from={}&to={}&max_points=2", base.timestamp(), (base + Duration::seconds(1200)).timestamp()),
    )
    .await;
    assert_eq!(points.len(), 1);
    let gpus = points[0]["gpus"].as_array().unwrap();
    assert_eq!(gpus.len(), 1);
    assert_eq!(gpus[0]["name"], "GPU v2");
    assert_eq!(gpus[0]["memory_total"], 16384);
}

#[ntex::test]
async fn wide_explicit_window_clamps_bucket_end_and_includes_to_sample() {
    let to_ts = 1_700_000_000i64;
    let to = DateTime::from_timestamp(to_ts, 0).unwrap();
    let state = state_with(&[to]).await;
    let srv = test_server(state).await;
    let points = history(&srv, &format!("from=-1000000000000&to={to_ts}&max_points=2")).await;
    assert_eq!(points.len(), 1);
    assert_eq!(points[0]["timestamp"], to.to_rfc3339());
}

/// Every stretch of the window was read into memory first: a week of a busy
/// container host took the agent from 50 MiB to over 400, and more at each
/// request.
#[cfg(target_os = "linux")]
#[ntex::test]
async fn a_long_window_does_not_cost_memory() {
    fn anonymous_mib() -> u64 {
        let status = std::fs::read_to_string("/proc/self/status").unwrap();
        let line = status.lines().find_map(|l| l.strip_prefix("RssAnon:")).unwrap();
        line.trim().trim_end_matches(" kB").parse::<u64>().unwrap() / 1024
    }

    // What is measured is the whole process, and `cargo test` runs the others
    // of this file in it at the same time (under `cargo nextest`, each test
    // already runs in its own process).
    const ALONE: &str = "SBM_TEST_ALONE";
    if std::env::var_os(ALONE).is_none() && std::env::var_os("NEXTEST").is_none() {
        let ran = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "a_long_window_does_not_cost_memory"])
            .env(ALONE, "1")
            .output()
            .unwrap();
        assert!(
            ran.status.success(),
            "stdout:\n{}\nstderr:\n{}",
            String::from_utf8_lossy(&ran.stdout),
            String::from_utf8_lossy(&ran.stderr),
        );
        return;
    }

    let state = state_with_samples_every(7 * 24 * 3600, 600).await;
    // 20 interfaces, a stretch a minute for a week.
    sqlx::query(
        "WITH RECURSIVE m(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM m WHERE i < 10079),
                        n(k) AS (SELECT 1 UNION ALL SELECT k + 1 FROM n WHERE k < 20)
         INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         SELECT 'veth' || k,
                strftime('%Y-%m-%dT%H:%M:%S+00:00', 'now', '-' || i || ' minutes'),
                strftime('%Y-%m-%dT%H:%M:%S+00:00', 'now', '-' || (i - 1) || ' minutes'),
                100000 + i, 200000 + i
         FROM m, n",
    )
    .execute(&state.db)
    .await
    .unwrap();
    let srv = test_server(state).await;
    let before = anonymous_mib();
    for _ in 0..2 {
        let (_, body) = get_encoded(&srv, "/api/v1/metrics/history?minutes=10080", "identity").await;
        let points: Vec<serde_json::Value> = serde_json::from_slice(&body).unwrap();
        let ifaces = points[150]["ifaces"].as_array().unwrap();
        assert_eq!(ifaces.len(), 20);
        assert!(ifaces.is_sorted_by_key(|i| i["name"].as_str().unwrap().to_string()));
    }
    let grown = anonymous_mib().saturating_sub(before);
    assert!(grown < 64, "{grown} MiB for two charts");
}

/// A stretch is drawn in every bucket it overlaps, with the value it held —
/// once per bucket, and never in a bucket it does not reach.
#[ntex::test]
async fn a_stretch_appears_in_every_bucket_it_covers() {
    // Samples across the window, since the detail rows are attached to
    // points and a window with no samples has none.
    let now = Utc::now();
    let mut at: Vec<_> = (0..10).map(|i| now - Duration::minutes(19 - i * 2)).collect();
    at.push(now - Duration::seconds(5));
    let state = state_with(&at).await;
    // One stretch: the disk sat at 40 % for the last half hour.
    sqlx::query(
        "INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/data', ?1, ?2, 40, 100)",
    )
    .bind(now - Duration::minutes(30))
    .bind(now)
    .execute(&state.db)
    .await
    .unwrap();
    // And an interface busy for the last minute only.
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth0', ?1, ?2, 1000, 2000)",
    )
    .bind(now - Duration::minutes(1))
    .bind(now)
    .execute(&state.db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO metrics_gpu (id, start, end, name, usage_percent, memory_used, memory_total)
         VALUES ('card0', ?1, ?2, 'Test GPU', 25, 512, 2048)",
    )
    .bind(now - Duration::minutes(30))
    .bind(now)
    .execute(&state.db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO metrics_temp (device, start, end, celsius) VALUES ('coretemp', ?1, ?2, 41.5)",
    )
    .bind(now - Duration::minutes(30))
    .bind(now)
    .execute(&state.db)
    .await
    .unwrap();

    let srv = test_server(state).await;
    let points = history(&srv, "minutes=20&max_points=4").await;
    assert_eq!(points.len(), 4);
    for (idx, p) in points.iter().enumerate() {
        let mounts = p.get("mounts").and_then(|v| v.as_array()).unwrap_or_else(|| panic!("point {idx} missing mounts"));
        assert_eq!(mounts.len(), 1);
        assert_eq!(mounts[0]["mount"], "/data");
        assert_eq!(mounts[0]["used"], 40);
        assert_eq!(mounts[0]["total"], 100);

        let gpus = p.get("gpus").and_then(|v| v.as_array()).unwrap_or_else(|| panic!("point {idx} missing gpus"));
        assert_eq!(gpus.len(), 1);
        assert_eq!(gpus[0]["id"], "card0");
        assert_eq!(gpus[0]["name"], "Test GPU");
        assert_eq!(gpus[0]["usage_percent"], 25.0);

        let temps = p.get("temps").and_then(|v| v.as_array()).unwrap_or_else(|| panic!("point {idx} missing temps"));
        assert_eq!(temps.len(), 1);
        assert_eq!(temps[0]["device"], "coretemp");
        assert_eq!(temps[0]["celsius"], 41.5);
    }
    // The interface moved only in the last minute: it is at zero where its line
    // starts and just before it moved, and left out in between.
    let rates: Vec<Option<f64>> = points
        .iter()
        .map(|p| p.get("ifaces").map(|i| i[0]["rx_bytes_per_sec"].as_f64().unwrap()))
        .collect();
    // That minute may have begun in the bucket before the last.
    let busy = rates.iter().position(|r| r.is_some_and(|r| r > 0.0)).unwrap();
    assert!(busy >= 2, "{rates:?}");
    assert_eq!((rates[0], rates[busy - 1]), (Some(0.0), Some(0.0)));
    assert!(rates[1..busy - 1].iter().all(Option::is_none), "{rates:?}");
    let last_ifaces = points.last().unwrap()["ifaces"].as_array().unwrap();
    assert_eq!(last_ifaces.len(), 1);
    assert_eq!(last_ifaces[0]["name"], "eth0");
}

#[ntex::test]
async fn multiple_stretches_in_one_bucket_merge_to_one_entry_per_device() {
    // Anchor timestamps cleanly inside one 600s bucket [base, base + 600).
    let base_secs = 1_700_000_000i64 - (1_700_000_000i64 % 600) + 600;
    let base = DateTime::from_timestamp(base_secs, 0).unwrap();
    let from = base;
    let to = base + Duration::seconds(1200);
    let state = state_with(&[
        base + Duration::seconds(60),
        base + Duration::seconds(700),
    ])
    .await;

    // Two stretches inside the first bucket:
    // - 0..=200s at 20%, 200..=600s at 80% -> duration-weighted 60%.
    // The second stretch ends right at `base + 600`, which is the start of the
    // second bucket (zero overlap there) while a third stretch covers 600..=1200 at 90%.
    for (start, end, used) in [(0, 200, 20), (200, 600, 80), (600, 1200, 90)] {
        sqlx::query(
            "INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/data', ?1, ?2, ?3, 100)",
        )
        .bind(base + Duration::seconds(start))
        .bind(base + Duration::seconds(end))
        .bind(used)
        .execute(&state.db)
        .await
        .unwrap();
    }
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth_old', ?1, ?2, 9000.0, 9000.0), ('eth0', ?2, ?3, 1000.0, 2000.0), ('eth0', ?3, ?4, 4000.0, 8000.0)",
    )
    .bind(base - Duration::seconds(300))
    .bind(base)
    .bind(base + Duration::seconds(300))
    .bind(base + Duration::seconds(600))
    .execute(&state.db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO metrics_gpu (id, start, end, name, usage_percent, memory_used, memory_total)
         VALUES ('card0', ?1, ?2, 'GPU', 20.0, 100, 1000), ('card0', ?2, ?3, 'GPU', 80.0, 700, 1000)",
    )
    .bind(base)
    .bind(base + Duration::seconds(200))
    .bind(base + Duration::seconds(600))
    .execute(&state.db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO metrics_temp (device, start, end, celsius)
         VALUES ('coretemp', ?1, ?2, 40.0), ('coretemp', ?2, ?3, 70.0)",
    )
    .bind(base)
    .bind(base + Duration::seconds(200))
    .bind(base + Duration::seconds(600))
    .execute(&state.db)
    .await
    .unwrap();

    let srv = test_server(state).await;
    let points = history(
        &srv,
        &format!("from={}&to={}&max_points=2", from.timestamp(), to.timestamp()),
    )
    .await;
    assert_eq!(points.len(), 2);

    let b0 = &points[0];
    let mounts0 = b0["mounts"].as_array().unwrap();
    assert_eq!(mounts0.len(), 1);
    assert_eq!(mounts0[0]["used"], 60);

    let ifaces0 = b0["ifaces"].as_array().unwrap();
    assert_eq!(ifaces0.len(), 1);
    assert!((ifaces0[0]["rx_bytes_per_sec"].as_f64().unwrap() - 2500.0).abs() < 1e-6);

    let gpus0 = b0["gpus"].as_array().unwrap();
    assert_eq!(gpus0.len(), 1);
    assert!((gpus0[0]["usage_percent"].as_f64().unwrap() - 60.0).abs() < 1e-6);
    assert_eq!(gpus0[0]["memory_used"], 500);

    let temps0 = b0["temps"].as_array().unwrap();
    assert_eq!(temps0.len(), 1);
    assert!((temps0[0]["celsius"].as_f64().unwrap() - 60.0).abs() < 1e-6);

    // Second bucket must NOT pull in the 80% stretch that merely ended at its boundary.
    let b1 = &points[1];
    let mounts1 = b1["mounts"].as_array().unwrap();
    assert_eq!(mounts1.len(), 1);
    assert_eq!(mounts1[0]["used"], 90);
    let ifaces1 = b1["ifaces"].as_array().unwrap();
    assert_eq!(ifaces1.len(), 1, "one that was busy only before the window is not in it");
    assert_eq!(
        ifaces1[0]["rx_bytes_per_sec"], 0.0,
        "iface ending at bucket boundary does not leak into idle next bucket"
    );
}

/// What a client adds up from the points of an interface: each rate over the
/// time since the point before, skipping any point whose predecessor was
/// missing (matching Dart `cumulativeBytes`).
fn moved(points: &[serde_json::Value], name: &str) -> f64 {
    let mut before: Option<DateTime<Utc>> = None;
    let mut sum = 0.0;
    for p in points {
        let at: DateTime<Utc> = p["timestamp"].as_str().unwrap().parse().unwrap();
        let found = p["ifaces"].as_array().and_then(|l| l.iter().find(|i| i["name"] == name));
        if let (Some(i), Some(prev)) = (found, before) {
            sum += i["rx_bytes_per_sec"].as_f64().unwrap() * (at - prev).num_milliseconds() as f64 / 1000.0;
        }
        before = found.map(|_| at);
    }
    sum
}

/// A busy minute an hour is that minute's bytes, not a day at its rate nor a
/// bucket of it; and the idle time between is a line at zero.
#[ntex::test]
async fn an_interface_that_is_mostly_idle_adds_up_to_what_it_moved() {
    const STEP: i64 = 20;
    let day = DateTime::from_timestamp(1_700_000_000, 0).unwrap();
    let now = day + Duration::hours(24);
    let at: Vec<_> = (0..=86_400 / STEP).map(|i| day + Duration::seconds(i * STEP)).collect();
    let state = state_with(&at).await;
    sqlx::query("INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/', ?1, ?2, 40, 100)")
        .bind(day)
        .bind(now)
        .execute(&state.db)
        .await
        .unwrap();
    // A minute an hour, and 20 seconds every four minutes.
    let bursts = (0..24)
        .map(|hour| ("wg0", 3600 * hour + 1800, 60, 80e6))
        .chain((0..360).map(|i| ("eth1", 240 * i + 100, 20, 20e6)));
    for (name, start, secs, rate) in bursts {
        let start = day + Duration::seconds(start);
        sqlx::query("INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec) VALUES (?1, ?2, ?3, ?4, 1e6)")
            .bind(name)
            .bind(start)
            .bind(start + Duration::seconds(secs))
            .bind(rate)
            .execute(&state.db)
            .await
            .unwrap();
    }
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth0', ?1, ?2, 5e6, 5e6)",
    )
    .bind(day)
    .bind(now)
    .execute(&state.db)
    .await
    .unwrap();

    let srv = test_server(state).await;
    let points = history(&srv, &format!("from={}&to={}&max_points=300", day.timestamp(), now.timestamp())).await;
    // Two points are a whole number of samples apart, which is up to one sample
    // off the 288 s of a bucket.
    let near = |got: f64, want: f64| (got / want - 1.0).abs() <= STEP as f64 / 288.0;
    assert!(near(moved(&points, "wg0"), 24.0 * 60.0 * 80e6), "{}", moved(&points, "wg0"));
    assert!(near(moved(&points, "eth1"), 360.0 * 20.0 * 20e6), "{}", moved(&points, "eth1"));
    assert!((moved(&points, "eth0") / (86_400.0 * 5e6) - 1.0).abs() < 0.01, "{}", moved(&points, "eth0"));

    let line: Vec<Option<f64>> = points
        .iter()
        .map(|p| {
            let i = p["ifaces"].as_array()?.iter().find(|i| i["name"] == "wg0")?;
            i["rx_bytes_per_sec"].as_f64()
        })
        .collect();
    assert_eq!((line[0], *line.last().unwrap()), (Some(0.0), Some(0.0)));
    let mut busy = 0;
    for (i, v) in line.iter().enumerate() {
        if v.is_some_and(|v| v > 0.0) {
            busy += 1;
            assert!(v.unwrap() < 20e6, "a minute of a bucket is not all of it: {v:?}");
            assert!(line[i - 1].is_some() && line[i + 1].is_some(), "point {i} has no neighbour to fall to");
        }
    }
    assert!((24..=48).contains(&busy), "{busy}");
    assert!(line.iter().filter(|v| v.is_none()).count() > 150, "idle points are left out");
}

/// Before the agent kept detail nothing is known, which is no zero.
#[ntex::test]
async fn an_interface_is_not_said_to_be_idle_before_detail_was_kept() {
    let now = Utc::now();
    let at: Vec<_> = (0..120).map(|i| now - Duration::seconds((120 - i) * 30)).collect();
    let state = state_with(&at).await;
    let since = now - Duration::minutes(30);
    sqlx::query("INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/', ?1, ?2, 40, 100)")
        .bind(since)
        .bind(now)
        .execute(&state.db)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec) VALUES ('eth0', ?1, ?2, 1e6, 1e6)",
    )
    .bind(now - Duration::minutes(10))
    .bind(now - Duration::minutes(9))
    .execute(&state.db)
    .await
    .unwrap();
    let srv = test_server(state).await;
    let points = history(&srv, "minutes=60&max_points=60").await;
    for p in &points {
        let at: DateTime<Utc> = p["timestamp"].as_str().unwrap().parse().unwrap();
        if at < since - Duration::minutes(1) {
            assert!(p.get("ifaces").is_none(), "{p}");
        }
    }
    assert!(points.iter().any(|p| p["ifaces"][0]["rx_bytes_per_sec"] == 0.0));
}

#[ntex::test]
async fn tail_bucket_burst_is_not_amplified_and_boundary_last_sample_does_not_drop_to_zero() {
    // Part 1: Keep span_secs == 86_400 (`from = day + 1`, `to = day + 86_401`)
    // so `bucket_secs == 288` exactly and `last_sample` lands exactly 1 second
    // into the final bucket `[tail_boundary, tail_boundary + 288)`. A 7s burst
    // `[tail_boundary - 6, tail_boundary + 1]` must total ~560 MB, never 23 GB.
    let day = DateTime::from_timestamp(1_700_000_064, 0).unwrap(); // divisible by 288
    assert_eq!(day.timestamp() % 288, 0);
    let from = day + Duration::seconds(1);
    let tail_boundary = day + Duration::seconds(86_400);
    let last_sample = tail_boundary + Duration::seconds(1);
    let mut samples: Vec<_> = (0..86_400 / 288)
        .map(|i| day + Duration::seconds(i * 288 + 1))
        .collect();
    samples.push(last_sample);
    let state = state_with(&samples).await;
    sqlx::query("INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/', ?1, ?2, 40, 100)")
        .bind(from)
        .bind(last_sample)
        .execute(&state.db)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('burst0', ?1, ?2, 80e6, 0.0)",
    )
    .bind(tail_boundary - Duration::seconds(6))
    .bind(last_sample)
    .execute(&state.db)
    .await
    .unwrap();

    let srv = test_server(state).await;
    let points = history(
        &srv,
        &format!("from={}&to={}&max_points=300", from.timestamp(), last_sample.timestamp()),
    )
    .await;
    let total = moved(&points, "burst0");
    let expected = 7.0 * 80e6;
    assert!(
        (total / expected - 1.0).abs() < 0.05,
        "1s tail burst must not be amplified: got {total}, want {expected}"
    );

    // Part 2: When last_sample lands exactly on a bucket boundary (zero elapsed
    // time in the final bucket), a steady 5 MB/s link must not plunge to 0 B/s.
    let boundary_samples: Vec<_> = (0..=86_400 / 288).map(|i| day + Duration::seconds(i * 288)).collect();
    let state2 = state_with(&boundary_samples).await;
    sqlx::query("INSERT INTO metrics_disk_usage (mount, start, end, used, total) VALUES ('/', ?1, ?2, 40, 100)")
        .bind(day)
        .bind(tail_boundary)
        .execute(&state2.db)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('steady0', ?1, ?2, 5e6, 0.0)",
    )
    .bind(day)
    .bind(tail_boundary)
    .execute(&state2.db)
    .await
    .unwrap();

    let srv2 = test_server(state2).await;
    let points2 = history(
        &srv2,
        &format!("from={}&to={}&max_points=300", day.timestamp(), tail_boundary.timestamp()),
    )
    .await;
    let latest_rx = points2
        .iter()
        .rev()
        .find_map(|p| {
            p["ifaces"]
                .as_array()?
                .iter()
                .find(|i| i["name"] == "steady0")?["rx_bytes_per_sec"]
                .as_f64()
        })
        .expect("steady0 present");
    assert!((latest_rx - 5e6).abs() < 1e-3, "steady link dropped at boundary: {latest_rx}");
}

#[ntex::test]
async fn iface_only_host_with_prior_detail_keeps_first_burst_and_first_bucket_does_not_dilute() {
    // Part 1: Host with zero disk/gpu/temp rows, only a prior iface row before
    // cutoff and a single burst midway through the window.
    let base = DateTime::from_timestamp(1_700_000_400, 0).unwrap(); // divisible by 600
    let from = base;
    let to = base + Duration::seconds(3600);
    let samples: Vec<_> = (0..6).map(|i| base + Duration::seconds(i * 600 + 30)).collect();
    let state = state_with(&samples).await;
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth0', ?1, ?2, 1e6, 0.0), ('eth0', ?3, ?4, 10e6, 0.0)",
    )
    .bind(base - Duration::seconds(1200))
    .bind(base - Duration::seconds(600))
    .bind(base + Duration::seconds(1800))
    .bind(base + Duration::seconds(1860))
    .execute(&state.db)
    .await
    .unwrap();

    let srv = test_server(state).await;
    let points = history(&srv, &format!("from={}&to={}&max_points=6", from.timestamp(), to.timestamp())).await;
    let total = moved(&points, "eth0");
    let expected = 60.0 * 10e6;
    assert!(
        (total / expected - 1.0).abs() < 0.01,
        "first burst on iface-only host must not be dropped: got {total}, want {expected}"
    );

    // Part 2: When system_metrics start later than `from`, `points[0]` must
    // average over its own bucket `[buckets[0]*600, (buckets[0]+1)*600]`, not
    // pull in pre-bucket traffic or dilute over the empty prefix.
    let late_samples = vec![base + Duration::seconds(1230), base + Duration::seconds(1830)];
    let state2 = state_with(&late_samples).await;
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth0', ?1, ?2, 9000.0, 0.0), ('eth0', ?3, ?4, 2000.0, 0.0)",
    )
    .bind(base)
    .bind(base + Duration::seconds(1200))
    .bind(base + Duration::seconds(1200))
    .bind(base + Duration::seconds(1800))
    .execute(&state2.db)
    .await
    .unwrap();

    let srv2 = test_server(state2).await;
    let points2 = history(&srv2, &format!("from={}&to={}&max_points=6", from.timestamp(), to.timestamp())).await;
    assert_eq!(points2.len(), 2);
    let rx0 = points2[0]["ifaces"][0]["rx_bytes_per_sec"].as_f64().unwrap();
    assert!((rx0 - 2000.0).abs() < 1e-3, "first bucket must not absorb or dilute across empty prefix: {rx0}");

    // Part 3: Single-point window (`last_obs == kept_from`) averages over the
    // observed span up to `last_sample` rather than diluting over an empty tail.
    let single_samples = vec![base + Duration::seconds(10), base + Duration::seconds(60)];
    let state3 = state_with(&single_samples).await;
    sqlx::query(
        "INSERT INTO metrics_iface (name, start, end, rx_bytes_per_sec, tx_bytes_per_sec)
         VALUES ('eth0', ?1, ?2, 4000.0, 0.0)",
    )
    .bind(base)
    .bind(base + Duration::seconds(60))
    .execute(&state3.db)
    .await
    .unwrap();
    let srv3 = test_server(state3).await;
    let points3 = history(
        &srv3,
        &format!("from={}&to={}&max_points=1", base.timestamp(), (base + Duration::seconds(600)).timestamp()),
    )
    .await;
    assert_eq!(points3.len(), 1);
    let single_rx = points3[0]["ifaces"][0]["rx_bytes_per_sec"].as_f64().unwrap();
    assert!((single_rx - 4000.0).abs() < 1e-3, "single-point window should use observed span: {single_rx}");
}

#[ntex::test]
async fn max_points_is_a_ceiling() {
    let srv = test_server(state_with_samples(60).await).await;

    for max in [2, 10, 60, 100, 300] {
        let points = history(&srv, &format!("minutes=60&max_points={max}")).await;
        assert!(
            points.len() <= max,
            "asked for at most {max} points, got {}",
            points.len()
        );
    }
}

/// The case integer division gets wrong, asserted on the symptom it has.
///
/// Rounding the width down makes more buckets than were asked for, but that
/// is not what a caller sees: the handler caps the vector at the end, and it
/// drops from the *old* end, so the count is right and the window is short.
/// Five minutes over 200 points is 1.5 seconds a bucket — rounded down to 1
/// that is 300 buckets for a 200-point answer, and the 100 dropped are the
/// oldest third of the window.
///
/// Asserting `len() <= max` alone cannot fail here. The cap guarantees it
/// whether the width was computed correctly or not, which is why this test
/// passed for the whole time it was checking that and nothing else.
#[ntex::test]
async fn a_window_that_does_not_divide_evenly_is_still_covered() {
    let srv = test_server(state_with_samples_every(6 * 60, 1).await).await;

    let points = history(&srv, "minutes=5&max_points=200").await;
    assert!(
        points.len() <= 200,
        "asked for at most 200 points, got {}",
        points.len()
    );
    let span = span_secs(&points);
    assert!(
        span >= 280,
        "5 minutes at 200 points covered {span}s of the 300 asked for"
    );
}

/// Not "roughly 20": a chart drawn from 3 points where 20 were asked for is a
/// bucketing bug, and a ceiling alone would not notice it.
#[ntex::test]
async fn the_window_is_still_covered() {
    let srv = test_server(state_with_samples(60).await).await;

    let points = history(&srv, "minutes=60&max_points=20").await;
    assert!(
        points.len() >= 18,
        "an hour of samples thinned to 20 gave {}",
        points.len()
    );
    // Twenty points clustered into the last few minutes would satisfy the
    // count and still be the wrong chart. One bucket is three minutes here,
    // and the oldest is a partial one, so the span is short of the full hour
    // by up to that much even when everything is right.
    let span = span_secs(&points);
    assert!(
        span >= 55 * 60,
        "20 points over an hour spanned {span}s"
    );
}

/// What every watch and widget already in the field sends.
#[ntex::test]
async fn no_count_answers_as_it_always_did() {
    let srv = test_server(state_with_samples(60).await).await;

    let points = history(&srv, "minutes=60").await;
    // 60 minutes / 300 buckets is one every 12 seconds, and the rows are 10
    // seconds apart, so this is the endpoint's own cap rather than the data's.
    assert!(
        points.len() > 200 && points.len() <= 300,
        "default answered with {} points",
        points.len()
    );
}

/// A count outside the range is clamped rather than refused — every other
/// parameter here behaves that way, and a widget is in no position to retry.
#[ntex::test]
async fn a_silly_count_is_clamped() {
    let srv = test_server(state_with_samples(60).await).await;

    let huge = history(&srv, "minutes=60&max_points=100000").await;
    assert!(huge.len() <= 300, "got {} points", huge.len());

    let zero = history(&srv, "minutes=60&max_points=0").await;
    assert!(zero.len() >= 2, "got {} points", zero.len());

    let nonsense = history(&srv, "minutes=60&max_points=abc").await;
    assert!(
        nonsense.len() > 200 && nonsense.len() <= 300,
        "an unreadable count should read as absent, got {}",
        nonsense.len()
    );
}

/// `minutes` is a window, and a row outside it is not in the answer.
///
/// The bound used to be `datetime('now', '-N minutes')`, whose `YYYY-MM-DD
/// HH:MM:SS` output compares against this column's RFC 3339 only as far as the
/// date: every row from the same UTC day passed it whatever its time. That is
/// what this places — one row at the start of the current UTC day — and it is
/// the only shape that can catch it, since a row from any *earlier* day is
/// excluded correctly by the broken bound too.
///
/// `max_points` is well above the number of rows on purpose. The handler keeps
/// the newest `max_points` buckets, so with a dense fixture it hands back a
/// window-sized answer either way and the extra rows are only extra work;
/// two rows and 300 points is where the difference reaches the response.
#[ntex::test]
async fn a_row_from_earlier_today_is_outside_a_five_minute_window() {
    const MINUTES: i64 = 5;
    let now = Utc::now();
    let day_start = now.date_naive().and_hms_opt(0, 0, 0).unwrap().and_utc();
    let stale = day_start + Duration::seconds(1);

    if now - stale <= Duration::minutes(MINUTES) {
        // The first few minutes of a UTC day: "earlier today" is inside the
        // window, so the defect has nothing to show and neither has this test.
        eprintln!("skipped: {now} is within {MINUTES} minutes of {day_start}");
        return;
    }
    let fresh = now - Duration::seconds(30);

    let srv = test_server(state_with(&[stale, fresh]).await).await;
    let points = history(&srv, &format!("minutes={MINUTES}&max_points=300")).await;

    assert_eq!(
        points.len(),
        1,
        "a {MINUTES}-minute window over one row inside it and one at {stale} \
         answered with {} points",
        points.len()
    );
    let oldest = point_time(&points[0]);
    assert!(
        now - oldest <= Duration::minutes(MINUTES),
        "oldest point {oldest} is outside the {MINUTES}-minute window ending {now}"
    );
}

/// Seconds between the first and last point.
fn span_secs(points: &[serde_json::Value]) -> i64 {
    match (points.first(), points.last()) {
        (Some(f), Some(l)) => (point_time(l) - point_time(f)).num_seconds(),
        _ => 0,
    }
}

fn point_time(point: &serde_json::Value) -> DateTime<Utc> {
    let ts = point["timestamp"].as_str().expect("point has no timestamp");
    DateTime::parse_from_rfc3339(ts)
        .unwrap_or_else(|e| panic!("point timestamp {ts:?} is not RFC 3339: {e}"))
        .with_timezone(&Utc)
}

/// Swap is a percentage of a total that most machines leave at zero, so a
/// machine without it answers with nothing rather than with 0% — which a chart
/// would draw as a flat line along the bottom and a reader as "swap is fine".
#[ntex::test]
async fn swap_is_a_percentage_and_absent_where_there_is_none() {
    let srv = test_server(state_with_samples(60).await).await;
    let points = history(&srv, "minutes=60").await;
    assert!(!points.is_empty());
    for point in &points {
        assert!(
            point["swap"].is_null(),
            "a machine with no swap reported {}",
            point["swap"]
        );
    }

    ensure_crypto_provider();
    let db = sqlx::SqlitePool::connect("sqlite::memory:").await.unwrap();
    sqlx::migrate!("./migrations").run(&db).await.unwrap();
    insert_sample_with_swap(&db, Utc::now() - Duration::seconds(30), 2048, 512).await;
    let config = Config {
        jwt_secret: Some(SECRET.to_string()),
        ..Default::default()
    };
    common::add_owner(&db).await;
    let srv = test_server(AppState::new(Arc::new(config), db)).await;

    let points = history(&srv, "minutes=60").await;
    assert_eq!(points.len(), 1);
    assert_eq!(points[0]["swap"].as_f64(), Some(25.0));
}

/// A window named outright, which is what a client offering "from this day to
/// that one" has to be able to ask for.
///
/// Three things are asserted here because each of them, got wrong, produces an
/// answer that still looks like a chart: the upper bound has to actually cut
/// (a window ending an hour ago must not include the last hour), `from` has to
/// win over `minutes` rather than the two being combined, and a window longer
/// than the agent kept has to come back short rather than being narrowed to
/// something it can fill.
#[ntex::test]
async fn from_and_to_name_the_window() {
    // Six hours of rows, one a minute.
    let srv = test_server(state_with_samples_every(6 * 3600, 60).await).await;
    let now = Utc::now();
    let ts = |p: &serde_json::Value| {
        DateTime::parse_from_rfc3339(p["timestamp"].as_str().unwrap()).unwrap()
    };

    // The middle two hours: nothing outside them comes back.
    let from = now - Duration::hours(4);
    let to = now - Duration::hours(2);
    let points = history(
        &srv,
        &format!("from={}&to={}", from.timestamp(), to.timestamp()),
    )
    .await;
    assert!(!points.is_empty(), "a window with rows in it came back empty");
    let first = ts(points.first().unwrap());
    let last = ts(points.last().unwrap());
    assert!(
        first >= from - Duration::minutes(2),
        "answered with rows from before the window: {first} < {from}"
    );
    assert!(
        last <= to + Duration::minutes(2),
        "answered with rows from after the window: {last} > {to}"
    );

    // `minutes` alongside `from` is the older way of saying the same thing and
    // does not get to narrow the window.
    let both = history(
        &srv,
        &format!("from={}&to={}&minutes=5", from.timestamp(), to.timestamp()),
    )
    .await;
    assert_eq!(both.len(), points.len(), "minutes overrode an explicit window");
}

/// A window reaching back further than this agent has anything for.
///
/// It answers with what it has rather than with an error or a narrower window:
/// the difference between what was asked for and what came back is the gap a
/// client draws, and an agent that quietly moved the start reports a full one.
#[ntex::test]
async fn a_window_longer_than_the_data_comes_back_short() {
    let srv = test_server(state_with_samples_every(3600, 60).await).await;
    let now = Utc::now();

    let points = history(
        &srv,
        &format!(
            "from={}&to={}",
            (now - Duration::days(30)).timestamp(),
            now.timestamp()
        ),
    )
    .await;

    assert!(!points.is_empty());
    let first =
        DateTime::parse_from_rfc3339(points.first().unwrap()["timestamp"].as_str().unwrap())
            .unwrap();
    assert!(
        first > now - Duration::days(1),
        "answered with rows the fixture never inserted: {first}"
    );
}

/// An inverted window is a caller's bug, and answering it with something
/// plausible is how it stays one.
#[ntex::test]
async fn an_inverted_window_is_refused() {
    let srv = test_server(state_with_samples(60).await).await;
    let now = Utc::now();
    let token = generate_token(SECRET).unwrap();

    let resp = srv
        .get(format!(
            "/api/v1/metrics/history?from={}&to={}",
            now.timestamp(),
            (now - Duration::hours(1)).timestamp()
        ))
        .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
        .header("Authorization", format!("Bearer {token}"))
        .send()
        .await
        .unwrap();

    assert_eq!(resp.status().as_u16(), 400);
}

/// `to` on its own: a length ending somewhere other than now.
///
/// "The hour before the alert" is a window a client has every reason to ask
/// for, and dropping the bound answered with the hour before the request —
/// which looks exactly like an answer to what was asked.
#[ntex::test]
async fn to_without_from_ends_the_window_there() {
    let srv = test_server(state_with_samples_every(6 * 3600, 60).await).await;
    let now = Utc::now();
    let to = now - Duration::hours(3);

    let points = history(&srv, &format!("minutes=60&to={}", to.timestamp())).await;

    assert!(!points.is_empty());
    let last =
        DateTime::parse_from_rfc3339(points.last().unwrap()["timestamp"].as_str().unwrap())
            .unwrap();
    assert!(
        last <= to + Duration::minutes(2),
        "answered past the end that was named: {last} > {to}"
    );
    let first =
        DateTime::parse_from_rfc3339(points.first().unwrap()["timestamp"].as_str().unwrap())
            .unwrap();
    assert!(
        first >= to - Duration::minutes(62),
        "answered with more than the hour that was asked for: {first}"
    );
}

/// A bound that was given but cannot be read.
///
/// Refused rather than defaulted: the caller is asking for a window, and
/// answering with a different one is how a client bug becomes a chart nobody
/// questions. A bound that is simply absent still defaults, which is what
/// every caller predating `from`/`to` relies on.
#[ntex::test]
async fn a_malformed_bound_is_refused() {
    let srv = test_server(state_with_samples(60).await).await;
    let token = generate_token(SECRET).unwrap();
    let now = Utc::now().timestamp();

    for query in [
        "from=yesterday".to_string(),
        format!("from={now}&to=soon"),
        "to=".to_string(),
    ] {
        let resp = srv
            .get(format!("/api/v1/metrics/history?{query}"))
            .header(sbm_parser::protocol::HEADER, sbm_parser::protocol::PROTOCOL.to_string())
            .header("Authorization", format!("Bearer {token}"))
            .send()
            .await
            .unwrap();
        assert_eq!(resp.status().as_u16(), 400, "?{query} was not refused");
    }

    // And the window that names no bounds at all still answers.
    assert!(!history(&srv, "minutes=60").await.is_empty());
}
