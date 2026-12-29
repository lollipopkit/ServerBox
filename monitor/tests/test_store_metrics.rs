mod common;

use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use chrono::Utc;
use server_box_monitor::monitoring::{
    timeseries::CpuCoreTime, DiskMetrics, MemoryMetrics, NetworkMetrics,
    SampleLog, SwapMetrics, SystemMetrics,
};
use sqlx::{Row, SqlitePool};

async fn setup_test_db() -> Result<SqlitePool> {
    let pool = SqlitePool::connect("sqlite::memory:").await?;
    sqlx::migrate!("./migrations").run(&pool).await?;
    Ok(pool)
}

fn sample_metrics() -> SystemMetrics {
    SystemMetrics {
        timestamp: Utc::now(),
        extended_updated_at: Utc::now(),
        server_name: "test-server".to_string(),
        cpu_usage: 12.5,
        // The per-core table was removed. A non-empty snapshot proves storage
        // does not still attempt to write it.
        cpu_cores: vec![CpuCoreTime { used: 25, total: 100, usage_percent: Some(25.0) }],
        memory: MemoryMetrics { total: 100, used: 50, free: 50, usage_percent: 50.0 },
        swap: SwapMetrics { total: 0, used: 0, usage_percent: 0.0 },
        disk: DiskMetrics { total: 100, used: 50, free: 50, usage_percent: 50.0 },
        network: NetworkMetrics { rx_bytes: 0, tx_bytes: 0 },
        temperature: None,
        temps: vec![],
        sys: None,
        os_id: None,
        os_id_like: Vec::new(),
        cpu_brand: None,
        disk_details: vec![],
        block_devices: vec![],
        swap_areas: vec![],
        mem_hw: None,
        ifaces: vec![],
        uptime: None,
        conn: None,
        diskio: vec![
            sbm_parser_types_diskio("sda", 2000, 1000),
            sbm_parser_types_diskio("sdb", 1000, 500),
        ],
        diskio_rate: vec![],
        ips: vec![],
        load_avg: None,
        cpu_freq_mhz: None,
        kernel: None,
        arch: None,
        top_procs: vec![],
        tcp_states: vec![],
        iface_addrs: vec![],
        iface_speeds: vec![],
        custom_cmds: vec![],
    }
}

// Small local constructor so this test doesn't need to import sbm_parser
// directly just to build one field's worth of nested structs
fn sbm_parser_types_diskio(dev: &str, read: i64, write: i64) -> sbm_parser::types::DiskIoPiece {
    sbm_parser::types::DiskIoPiece { dev: dev.to_string(), sectors_read: read, sectors_write: write }
}

/// One sample, written at once.
async fn store(pool: &SqlitePool, metrics: &SystemMetrics, prev: Option<&SystemMetrics>) -> Result<()> {
    Ok(Arc::new(SampleLog::new(pool.clone())).record(metrics, prev, Duration::ZERO).await?)
}

/// diskio_read_bytes/diskio_write_bytes should be the SUM across all
/// devices (sectors * 512).
#[tokio::test]
async fn a_sample_has_its_diskio_columns() -> Result<()> {
    let pool = setup_test_db().await?;
    let metrics = sample_metrics();

    store(&pool, &metrics, None).await?;

    let row = sqlx::query("SELECT diskio_read_bytes, diskio_write_bytes, battery_percent FROM system_metrics")
        .fetch_one(&pool)
        .await?;

    let read_bytes: i64 = row.get("diskio_read_bytes");
    let write_bytes: i64 = row.get("diskio_write_bytes");
    let battery_percent: Option<f64> = row.get("battery_percent");

    // (2000 + 1000) sectors * 512 bytes/sector
    assert_eq!(read_bytes, 3000 * 512);
    // (1000 + 500) sectors * 512 bytes/sector
    assert_eq!(write_bytes, 1500 * 512);
    assert_eq!(battery_percent, None);

    Ok(())
}

/// The detail tables hold stretches, not samples: a reading that does not
/// move occupies one row however often it is sampled, and one that moves
/// opens a new row.
#[tokio::test]
async fn a_detail_reading_that_does_not_move_is_one_row() -> Result<()> {
    use chrono::Duration;

    let pool = setup_test_db().await?;
    let mut metrics = sample_metrics();
    metrics.disk_details = vec![server_box_monitor::monitoring::DiskDetail {
        path: "/dev/sda1".into(),
        mount: "/".into(),
        fs_type: Some("ext4".into()),
        used: 40,
        total: 100,
        usage_percent: 40.0,
    }];

    // Ten samples a minute apart, every one of them at 40 %: the whole run is
    // one stretch. The loop's prev is the cycle before, as the monitor's own
    // sampling loop passes it.
    let start = Utc::now();
    let mut prev: Option<SystemMetrics> = None;
    for i in 0..10 {
        metrics.timestamp = start + Duration::minutes(i);
        let prev_ref = prev.as_ref();
        store(&pool, &metrics, prev_ref).await?;
        prev = Some(metrics.clone());
    }

    let (count,): (i64,) = sqlx::query_as("SELECT count(*) FROM metrics_disk_usage")
        .fetch_one(&pool)
        .await?;
    assert_eq!(count, 1, "ten unchanged samples are one stretch");

    let (end,): (chrono::DateTime<Utc>,) =
        sqlx::query_as("SELECT end FROM metrics_disk_usage LIMIT 1")
            .fetch_one(&pool)
            .await?;
    assert_eq!(end, start + Duration::minutes(9), "the stretch runs to the last sample");

    // And one that moves opens a second row, while extending the closed row to
    // the transition instant so there is no gap between them.
    metrics.timestamp = start + Duration::minutes(10);
    metrics.disk_details[0].used = 90;
    let prev_ref = prev.as_ref();
    store(&pool, &metrics, prev_ref).await?;
    let (count,): (i64,) = sqlx::query_as("SELECT count(*) FROM metrics_disk_usage")
        .fetch_one(&pool)
        .await?;
    assert_eq!(count, 2, "a moved reading opens a new stretch");

    let rows: Vec<(chrono::DateTime<Utc>, chrono::DateTime<Utc>, i64)> =
        sqlx::query_as("SELECT start, end, used FROM metrics_disk_usage ORDER BY start")
            .fetch_all(&pool)
            .await?;
    assert_eq!(rows[0].1, rows[1].0, "contiguous cut leaves no gap");
    assert_eq!(rows[1].2, 90);

    Ok(())
}

#[tokio::test]
async fn duplicate_mounts_do_not_fail_and_young_ifaces_blend() -> Result<()> {
    use chrono::Duration;
    use server_box_monitor::monitoring::{DiskDetail, IfaceMetrics};

    let pool = setup_test_db().await?;
    let start = Utc::now();

    let mut m0 = sample_metrics();
    m0.timestamp = start;
    m0.disk_details = vec![
        DiskDetail {
            path: "/dev/sda1".into(),
            mount: "/".into(),
            fs_type: Some("ext4".into()),
            used: 40,
            total: 100,
            usage_percent: 40.0,
        },
        DiskDetail {
            path: "overmount".into(),
            mount: "/".into(),
            fs_type: Some("overlay".into()),
            used: 80,
            total: 100,
            usage_percent: 80.0,
        },
    ];
    m0.ifaces = vec![IfaceMetrics {
        name: "eth0".into(),
        rx_bytes: 0,
        tx_bytes: 0,
    }];
    store(&pool, &m0, None).await?;

    // Cycle 1 (+7s): just above IFACE_FLOOR (~11 KB/s) -> opens [start, start+7s].
    let mut m1 = m0.clone();
    m1.timestamp = start + Duration::seconds(7);
    m1.ifaces[0].rx_bytes = 77_000;
    store(&pool, &m1, Some(&m0)).await?;

    // Cycle 2 (+14s): ramps to 1 MB/s within MIN_SEGMENT -> blends rather than freezing 11 KB/s.
    let mut m2 = m1.clone();
    m2.timestamp = start + Duration::seconds(14);
    m2.ifaces[0].rx_bytes = 77_000 + 7_000_000;
    store(&pool, &m2, Some(&m1)).await?;

    let (disk_count,): (i64,) = sqlx::query_as("SELECT count(*) FROM metrics_disk_usage")
        .fetch_one(&pool)
        .await?;
    assert_eq!(disk_count, 1, "duplicate mount is deduplicated without error");

    let (iface_start, iface_end, rx): (chrono::DateTime<Utc>, chrono::DateTime<Utc>, f64) =
        sqlx::query_as(
            "SELECT start, end, rx_bytes_per_sec FROM metrics_iface WHERE name = 'eth0'",
        )
        .fetch_one(&pool)
        .await?;
    assert_eq!(iface_start, start);
    assert_eq!(iface_end, start + Duration::seconds(14));
    assert!(
        rx > 400_000.0 && rx < 600_000.0,
        "expected blended ramp rate around 505 KB/s, got {rx}"
    );

    Ok(())
}

#[tokio::test]
async fn temps_and_disk_boundaries_store_cleanly() -> Result<()> {
    use chrono::Duration;
    use server_box_monitor::monitoring::{DiskDetail, TempReading};

    let pool = setup_test_db().await?;
    let start = Utc::now();

    let mut m0 = sample_metrics();
    m0.timestamp = start;
    m0.disk_details = vec![DiskDetail {
        path: "/dev/sda1".into(),
        mount: "/".into(),
        fs_type: Some("ext4".into()),
        used: 100,
        total: 1000,
        usage_percent: 10.0,
    }];
    m0.temps = vec![TempReading {
        device: "coretemp".into(),
        value: 40.0,
    }];
    store(&pool, &m0, None).await?;

    // +10s (within MIN_SEGMENT): disk jumps 100 -> 500, temp 40 -> 50.
    let mut m1 = m0.clone();
    m1.timestamp = start + Duration::seconds(10);
    m1.disk_details[0].used = 500;
    m1.temps[0].value = 50.0;
    store(&pool, &m1, Some(&m0)).await?;

    // Same timestamp (at <= end) must be skipped without primary key failure.
    store(&pool, &m1, Some(&m0)).await?;

    // +3610s (>= MAX_SEGMENT): cuts even if unchanged.
    let mut m2 = m1.clone();
    m2.timestamp = start + Duration::seconds(3610);
    store(&pool, &m2, Some(&m1)).await?;

    // Device missing for one cycle, then returns at same value -> new stretch, gap left open.
    let mut m3 = m2.clone();
    m3.timestamp = start + Duration::seconds(3620);
    m3.temps.clear();
    store(&pool, &m3, Some(&m2)).await?;

    let mut m4 = m2.clone();
    m4.timestamp = start + Duration::seconds(3630);
    store(&pool, &m4, Some(&m3)).await?;

    let (disk_rows,): (i64,) = sqlx::query_as("SELECT count(*) FROM metrics_disk_usage")
        .fetch_one(&pool)
        .await?;
    assert_eq!(disk_rows, 2, "blended inside MIN_SEGMENT, then cut at MAX_SEGMENT");

    let temp_rows: Vec<(chrono::DateTime<Utc>, chrono::DateTime<Utc>, f64)> =
        sqlx::query_as("SELECT start, end, celsius FROM metrics_temp ORDER BY start")
            .fetch_all(&pool)
            .await?;
    assert_eq!(temp_rows.len(), 3, "young blend -> MAX_SEGMENT cut -> gap reopen");
    assert!(
        (temp_rows[0].2 - 45.0).abs() < 1e-6,
        "expected blended 45.0C, got {}",
        temp_rows[0].2
    );
    assert_eq!(temp_rows[1].1, m2.timestamp, "ended when last seen before gap");
    assert_eq!(temp_rows[2].0, m4.timestamp, "reopened as a fresh stretch after gap");

    Ok(())
}

/// The detail goes in with the sample or not at all, and one that cannot be
/// written does not take the sample with it.
#[tokio::test]
async fn a_sample_is_kept_without_the_detail_that_fails() -> Result<()> {
    let pool = setup_test_db().await?;
    let mut metrics = sample_metrics();
    metrics.disk_details = vec![server_box_monitor::monitoring::DiskDetail {
        path: "/dev/sda1".into(),
        mount: "/".into(),
        fs_type: Some("ext4".into()),
        used: 50,
        total: 100,
        usage_percent: 50.0,
    }];
    metrics.temps = vec![server_box_monitor::monitoring::TempReading { device: "cpu".into(), value: 45.0 }];
    sqlx::query("DROP TABLE metrics_temp").execute(&pool).await?;

    assert!(store(&pool, &metrics, None).await.is_err());
    let samples: i64 = sqlx::query_scalar("SELECT count(*) FROM system_metrics").fetch_one(&pool).await?;
    let disks: i64 = sqlx::query_scalar("SELECT count(*) FROM metrics_disk_usage").fetch_one(&pool).await?;
    assert_eq!((samples, disks), (1, 0));
    Ok(())
}

async fn count(pool: &SqlitePool) -> Result<i64> {
    Ok(sqlx::query_scalar("SELECT count(*) FROM system_metrics").fetch_one(pool).await?)
}

/// Seven seconds apart, as the monitor takes them.
fn samples(n: i64) -> Vec<SystemMetrics> {
    let mut first = sample_metrics();
    first.temps = vec![server_box_monitor::monitoring::TempReading { device: "cpu".into(), value: 45.0 }];
    let start = first.timestamp;
    (0..n)
        .map(|i| SystemMetrics { timestamp: start + chrono::Duration::seconds(7 * i), ..first.clone() })
        .collect()
}

#[tokio::test]
async fn samples_go_in_together() -> Result<()> {
    let pool = setup_test_db().await?;
    let log = Arc::new(SampleLog::new(pool.clone()));
    let samples = samples(5);
    let mut prev = None;
    for sample in &samples[..4] {
        log.record(sample, prev, Duration::from_secs(7)).await?;
        prev = Some(sample);
    }
    assert_eq!(count(&pool).await?, 1, "the first one does not wait");

    log.flush().await?;
    log.flush().await?;
    assert_eq!(count(&pool).await?, 4);
    // Each was told apart from the one before it all the same.
    let stretches: Vec<(chrono::DateTime<Utc>, chrono::DateTime<Utc>)> =
        sqlx::query_as("SELECT start, end FROM metrics_temp").fetch_all(&pool).await?;
    assert_eq!(stretches, [(samples[0].timestamp, samples[3].timestamp)]);

    // The next one comes too late to be waited for, and an extreme interval
    // must saturate instead of panicking on Duration addition overflow.
    log.record(&samples[4], prev, Duration::MAX).await?;
    assert_eq!(count(&pool).await?, 5);
    Ok(())
}

#[tokio::test]
async fn samples_wait_for_a_database_that_refuses_them() -> Result<()> {
    let pool = setup_test_db().await?;
    let log = Arc::new(SampleLog::new(pool.clone()));
    let samples = samples(2);
    sqlx::query("ALTER TABLE system_metrics RENAME TO away").execute(&pool).await?;
    assert!(log.record(&samples[0], None, Duration::from_secs(7)).await.is_err());
    assert!(log.flush().await.is_err());
    sqlx::query("ALTER TABLE away RENAME TO system_metrics").execute(&pool).await?;
    log.record(&samples[1], Some(&samples[0]), Duration::from_secs(7)).await?;
    assert_eq!(count(&pool).await?, 2);
    Ok(())
}

#[ntex::test]
async fn the_history_has_the_samples_that_wait() {
    let (srv, state) = common::machine::server_with(Default::default()).await;
    let samples = samples(3);
    let mut prev = None;
    for sample in &samples {
        state.samples.record(sample, prev, Duration::from_secs(7)).await.unwrap();
        prev = Some(sample);
    }
    assert_eq!(count(&state.db).await.unwrap(), 1);
    let path = format!("/api/v1/metrics/history?from={}&to={}", samples[0].timestamp.timestamp() - 1, samples[2].timestamp.timestamp() + 1);
    let (status, points) = common::machine::call(&srv, true, ntex::http::Method::GET, &path, None).await;
    assert_eq!((status, points.as_array().unwrap().len()), (200, 3));
}
