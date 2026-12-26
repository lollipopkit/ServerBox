//! The numbers: `/status`, `/metrics`, `/metrics/history`, `/velocity*`.

use crate::{
    api::authz,
    monitoring::{self, SystemMetrics},
    monitoring::velocity::{NetworkSpeedInfo, VelocityAnalysisResponse},
    utils::error::Result,
};
use chrono::{DateTime, Utc};
use futures::TryStreamExt;
use ntex::web::{self, HttpRequest, HttpResponse};
use serde::Serialize;
use sqlx::{Row, sqlite::SqliteRow};
use std::cell::Cell;
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;
use super::*;

#[derive(Serialize)]
pub(crate) struct StatusResponse {
    name: String,
    cpu: String,
    memory: String,
    disk: String,
    network: String,
    temperature: Option<String>,
    timestamp: String,
}

pub(super) async fn get_status(
    req: HttpRequest,
    app_state: Arc<AppState>,
) -> Result<HttpResponse> {
    require_read_access!(&req, &app_state);
    touch_viewer_heartbeat(&app_state).await;

    let metrics = app_state.current_metrics.read().await;

    if let Some(ref metrics) = *metrics {
        Ok(HttpResponse::Ok().json(&status_view(metrics)))
    } else {
        Ok(HttpResponse::ServiceUnavailable().json(&ErrorResponse {
            error: "Metrics not available yet".to_string(),
        }))
    }
}

/// `/status`' body: one machine's readings, as a line shows them. What the
/// MCP tool of the same name answers, so the two never drift.
pub(crate) fn status_view(metrics: &SystemMetrics) -> StatusResponse {
    StatusResponse {
        name: metrics.server_name.clone(),
        cpu: format!("{:.1}%", metrics.cpu_usage),
        memory: format!(
            "{:.1}% ({} / {})",
            metrics.memory.usage_percent,
            format_bytes(metrics.memory.used),
            format_bytes(metrics.memory.total)
        ),
        disk: format!(
            "{:.1}% ({} / {})",
            metrics.disk.usage_percent,
            format_bytes(metrics.disk.used),
            format_bytes(metrics.disk.total)
        ),
        network: format!(
            "RX: {} / TX: {}",
            format_bytes(metrics.network.rx_bytes),
            format_bytes(metrics.network.tx_bytes)
        ),
        temperature: metrics.temperature.map(|t| format!("{:.1}°C", t)),
        timestamp: metrics.timestamp.to_rfc3339(),
    }
}

pub(super) async fn get_metrics(
    req: HttpRequest,
    app_state: Arc<AppState>,
) -> Result<HttpResponse> {
    require_read_access!(&req, &app_state);
    touch_viewer_heartbeat(&app_state).await;

    let metrics = app_state.current_metrics.read().await;

    if let Some(ref metrics) = *metrics {
        let body = metrics_json(metrics)?;
        Ok(HttpResponse::Ok().json(&body))
    } else {
        Ok(HttpResponse::ServiceUnavailable().json(&ErrorResponse {
            error: "Metrics not available yet".to_string(),
        }))
    }
}

/// Keep the established numeric fields for existing clients, while exposing
/// exact decimal forms for browser clients that cannot represent every u64.
pub(crate) fn metrics_json(metrics: &SystemMetrics) -> serde_json::Result<serde_json::Value> {
    let mut value = serde_json::to_value(metrics)?;
    add_exact_counters(
        &mut value,
        &metrics.network,
        &metrics.ifaces,
        &metrics.diskio,
    );
    Ok(value)
}

pub(super) fn add_exact_counters(
    value: &mut serde_json::Value,
    network_metrics: &monitoring::NetworkMetrics,
    iface_metrics: &[monitoring::IfaceMetrics],
    diskio_metrics: &[sbm_parser::types::DiskIoPiece],
) {
    if let Some(network) = value.get_mut("network").and_then(serde_json::Value::as_object_mut) {
        network.insert(
            "rx_bytes_exact".to_string(),
            serde_json::Value::String(network_metrics.rx_bytes.to_string()),
        );
        network.insert(
            "tx_bytes_exact".to_string(),
            serde_json::Value::String(network_metrics.tx_bytes.to_string()),
        );
    }

    if let Some(ifaces) = value.get_mut("ifaces").and_then(serde_json::Value::as_array_mut) {
        for (wire, source) in ifaces.iter_mut().zip(iface_metrics) {
            if let Some(wire) = wire.as_object_mut() {
                wire.insert(
                    "rx_bytes_exact".to_string(),
                    serde_json::Value::String(source.rx_bytes.to_string()),
                );
                wire.insert(
                    "tx_bytes_exact".to_string(),
                    serde_json::Value::String(source.tx_bytes.to_string()),
                );
            }
        }
    }

    if let Some(diskio) = value.get_mut("diskio").and_then(serde_json::Value::as_array_mut) {
        for (wire, source) in diskio.iter_mut().zip(diskio_metrics) {
            if let Some(wire) = wire.as_object_mut() {
                wire.insert(
                    "sectors_read_exact".to_string(),
                    serde_json::Value::String(source.sectors_read.to_string()),
                );
                wire.insert(
                    "sectors_write_exact".to_string(),
                    serde_json::Value::String(source.sectors_write.to_string()),
                );
            }
        }
    }
}

/// One numeric query parameter, or `None` when it is absent or unreadable.
///
/// Read by hand rather than deserialised into a struct: these are integers
/// with no encoding to undo, and every one of them is clamped at the use site
/// anyway, so a bad value and a missing value have the same answer.
pub(super) fn query_param<T: std::str::FromStr>(query: &str, name: &str) -> Option<T> {
    raw_param(query, name).and_then(|v| v.parse().ok())
}

/// The parameter as it was written, or `None` when it was not written at all.
///
/// The difference matters wherever a default is not the same answer as a
/// refusal: `?from=yesterday` is a caller asking for a window, and reading it
/// as "no window given" answers with the default hour and calls it what was
/// asked for.
pub(super) fn raw_param<'a>(query: &'a str, name: &str) -> Option<&'a str> {
    query
        .split('&')
        .find_map(|kv| kv.strip_prefix(name)?.strip_prefix('='))
}

#[derive(Serialize)]
pub(super) struct HistoryPoint {
    timestamp: String,
    cpu: f64,
    memory: f64,
    /// Percent, or absent on a machine with no swap — which is not the same
    /// as swap sitting at zero, and is the one a chart must not draw a line
    /// for.
    swap: Option<f64>,
    disk: f64,
    net_rx_speed: f64,
    net_tx_speed: f64,
    temperature: Option<f64>,
    diskio_read_speed: f64,
    diskio_write_speed: f64,
    battery_percent: Option<f64>,
    /// Per-mount byte usage (`used` and `total`) overlapping the bucket
    /// (migration 044). Absent for a window older than that migration, and for
    /// points that fell in a bucket with no detail rows.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    mounts: Vec<HistoryMount>,
    /// Per-interface rates (`rx_bytes_per_sec`, `tx_bytes_per_sec`) averaged
    /// over the full bucket span (idle time included). Interfaces active in
    /// the window are anchored with `0.0` at the window ends and beside each
    /// active bucket, and omitted on idle points between; absent before
    /// migration 044.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    ifaces: Vec<HistoryIface>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    gpus: Vec<HistoryGpu>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    temps: Vec<HistoryTemp>,
}

#[derive(Serialize)]
pub(super) struct HistoryMount {
    mount: String,
    used: i64,
    total: i64,
}

#[derive(Serialize)]
pub(super) struct HistoryIface {
    name: String,
    rx_bytes_per_sec: f64,
    tx_bytes_per_sec: f64,
}

/// GPU usage and memory (in MiB) over a bucket.
#[derive(Serialize)]
pub(super) struct HistoryGpu {
    id: String,
    name: String,
    usage_percent: Option<f64>,
    memory_used: Option<i64>,
    memory_total: Option<i64>,
}

#[derive(Serialize)]
pub(super) struct HistoryTemp {
    device: String,
    celsius: f64,
}

/// Bucketed time series from system_metrics.
///
/// `?minutes=` selects a window ending now (default 60, clamped to 5..=10080),
/// or `?from=` and `?to=` name one outright, as epoch seconds — `to` defaults
/// to now, and `minutes` is ignored when `from` is given. `?max_points=` says
/// how many points to answer with (default 300, clamped to 2..=300). Rows are
/// averaged into that many buckets and network rates are derived from
/// consecutive cumulative counters.
///
/// An explicit window is not clamped to the `minutes` ceiling. A client asking
/// for more than this agent kept is not a client to correct: it gets the rows
/// there are, and the gap between what it asked for and what came back is
/// something only it can draw. Silently narrowing the window would report a
/// full one.
///
/// The count is the caller's to pick because it is a property of what is
/// drawing the result, not of what is stored: a home widget a few hundred
/// pixels wide cannot render 300 points, and asking for them means carrying
/// them over the network to throw them away. Thinning here is also better
/// than thinning on the client — an average over a wider bucket keeps the
/// spikes that dropping every third row loses.
pub(super) async fn get_metrics_history(
    req: HttpRequest,
    app_state: Arc<AppState>,
) -> Result<HttpResponse> {
    require_read_access!(&req, &app_state);

    let query = req.query_string();
    let now = chrono::Utc::now();
    // Both bounds are bound as `DateTime<Utc>`, so sqlx encodes them with the
    // same RFC 3339 form `SampleLog` writes the column with and the
    // comparison is between values of one shape.
    //
    // It was `datetime('now', '-N minutes')`, whose output is
    // `2026-09-08 07:28:22` while the column holds
    // `2026-09-08T08:28:18.493098803+00:00`. Both are text, so SQLite compares
    // them as text, and `'T'` sorts above `' '`: every row sharing the
    // boundary's *date* compared greater regardless of its time. The window
    // was therefore "since midnight UTC" whenever that was the longer of the
    // two — 4255 rows scanned for a 60-minute window holding 496, and the
    // factor grows through the UTC day to 24x.

    // A bound that was given but cannot be read is a refusal, not a default:
    // the caller is asking for a window, and answering with a different one is
    // how a client bug becomes a chart nobody questions.
    let bound = |name: &str| -> std::result::Result<Option<i64>, ()> {
        match raw_param(query, name) {
            None => Ok(None),
            Some(raw) => raw.parse::<i64>().map(Some).map_err(|_| ()),
        }
    };
    let bad_request = |message: &str| {
        Ok(HttpResponse::BadRequest().json(&ErrorResponse {
            error: message.to_string(),
        }))
    };
    let (Ok(from_param), Ok(to_param)) = (bound("from"), bound("to")) else {
        return bad_request("from/to must be epoch seconds");
    };

    // The window, as either of the two ways of naming one.
    let (cutoff, until) = match from_param {
        Some(from) => {
            let to = to_param.unwrap_or(now.timestamp());
            let from = chrono::DateTime::from_timestamp(from, 0);
            let to = chrono::DateTime::from_timestamp(to, 0);
            match (from, to) {
                // Refused rather than swapped or widened: an inverted window is
                // a caller bug, and answering it with something plausible is
                // how it stays one.
                (Some(from), Some(to)) if to > from => (from, Some(to)),
                _ => {
                    return bad_request("from/to must be epoch seconds with to > from");
                }
            }
        }
        None => {
            let minutes: i64 = query_param(query, "minutes")
                .unwrap_or(60)
                .clamp(5, 7 * 24 * 60);
            // `to` without `from` is a length ending somewhere other than now
            // — "the hour before the alert" — and dropping it answered with
            // the hour before *this request* instead, which looks like an
            // answer to the question that was asked.
            match to_param {
                None => (now - chrono::Duration::minutes(minutes), None),
                Some(to) => match chrono::DateTime::from_timestamp(to, 0) {
                    Some(to) => (to - chrono::Duration::minutes(minutes), Some(to)),
                    None => return bad_request("to must be epoch seconds"),
                },
            }
        }
    };
    let span_secs = (until.unwrap_or(now) - cutoff).num_seconds().max(1);

    /// What this endpoint has always answered with, and still does for a
    /// caller that names no count.
    const MAX_POINTS: i64 = 300;
    let max_points: i64 = query_param(query, "max_points")
        .unwrap_or(MAX_POINTS)
        .clamp(2, MAX_POINTS);

    // Rounded up, so the window divides into no more buckets than were asked
    // for. Rounding down leaves buckets narrower than the window/count ratio
    // and answers with more points than the caller said it could take —
    // `minutes=7&max_points=100` is 4-second buckets and 105 of them.
    // `i64::div_ceil` is still unstable; both operands are positive here.
    let bucket_secs = ((span_secs + max_points - 1) / max_points).max(1);

    // A bucket at a time, each a range of the timestamp index. Grouped by one
    // query, every sample of the window goes through a sort first: a week of
    // them held 15 MiB for each connection that had answered one.
    macro_rules! bucket_sql {
        ($op:literal) => {
            concat!(
                "SELECT min(timestamp) AS ts,
                    max(timestamp) AS last,
                    avg(cpu_usage) AS cpu,
                    avg(CASE WHEN memory_total > 0 THEN memory_used * 100.0 / memory_total END) AS mem,
                    avg(CASE WHEN swap_total > 0 THEN swap_used * 100.0 / swap_total END) AS swap,
                    avg(CASE WHEN disk_total > 0 THEN disk_used * 100.0 / disk_total END) AS disk,
                    avg(network_rx_bytes) AS rx,
                    avg(network_tx_bytes) AS tx,
                    avg(temperature) AS temp,
                    avg(diskio_read_bytes) AS dio_r,
                    avg(diskio_write_bytes) AS dio_w,
                    avg(battery_percent) AS battery
             FROM system_metrics
             WHERE timestamp >= ?1 AND timestamp ",
                $op,
                " ?2",
            )
        };
    }
    if let Err(e) = app_state.samples.flush().await {
        tracing::warn!("answering without the latest samples: {e}");
    }
    let mut rows = Vec::new();
    // One snapshot: a cleanup between two buckets would leave a gap no moment had.
    let mut db = app_state.db.begin().await?;
    let last = until.unwrap_or(now);
    for bucket in cutoff.timestamp().div_euclid(bucket_secs)..=last.timestamp().div_euclid(bucket_secs) {
        let at = |b: i64| b.checked_mul(bucket_secs).and_then(|s| DateTime::from_timestamp(s, 0));
        let lower = at(bucket).map_or(cutoff, |s| s.max(cutoff));
        // Clamp any bucket end beyond `last` (including year > 9999 where RFC
        // 3339 `+YYYYY-...` would sort below 4-digit years in SQLite text
        // order) to `<= last`, keeping samples right at `to` included.
        let (sql, upper) = match at(bucket + 1) {
            Some(end) if end <= last => (bucket_sql!("<"), end),
            _ => (bucket_sql!("<="), last),
        };
        let row = sqlx::query(sql)
            .bind(lower)
            .bind(upper)
            .fetch_one(&mut *db)
            .await?;
        // An average over no samples is a row too.
        if row.get::<Option<String>, _>("ts").is_some() {
            rows.push((bucket, row));
        }
    }

    let mut points = Vec::with_capacity(rows.len());
    let mut buckets = Vec::with_capacity(rows.len());
    // When the last sample of all was taken.
    let mut last_sample = last;
    // (bucket, rx, tx, diskio_read, diskio_write)
    let mut prev: Option<(i64, f64, f64, f64, f64)> = None;
    for (bucket, row) in rows {
        let rx: f64 = row.try_get("rx").unwrap_or(0.0);
        let tx: f64 = row.try_get("tx").unwrap_or(0.0);
        let dio_r: f64 = row.try_get("dio_r").unwrap_or(0.0);
        let dio_w: f64 = row.try_get("dio_w").unwrap_or(0.0);
        let (net_rx_speed, net_tx_speed, diskio_read_speed, diskio_write_speed) = match prev {
            Some((pb, prx, ptx, pdr, pdw)) if bucket > pb => {
                let dt = ((bucket - pb) * bucket_secs) as f64;
                (
                    ((rx - prx) / dt).max(0.0),
                    ((tx - ptx) / dt).max(0.0),
                    ((dio_r - pdr) / dt).max(0.0),
                    ((dio_w - pdw) / dt).max(0.0),
                )
            }
            _ => (0.0, 0.0, 0.0, 0.0),
        };
        prev = Some((bucket, rx, tx, dio_r, dio_w));
        buckets.push(bucket);
        last_sample = row.get("last");
        points.push(HistoryPoint {
            timestamp: row.get("ts"),
            cpu: row.try_get("cpu").unwrap_or(0.0),
            memory: row.try_get("mem").unwrap_or(0.0),
            swap: row.try_get::<Option<f64>, _>("swap").ok().flatten(),
            disk: row.try_get("disk").unwrap_or(0.0),
            net_rx_speed,
            net_tx_speed,
            temperature: row.try_get::<Option<f64>, _>("temp").ok().flatten(),
            diskio_read_speed,
            diskio_write_speed,
            battery_percent: row.try_get::<Option<f64>, _>("battery").ok().flatten(),
            mounts: Vec::new(),
            ifaces: Vec::new(),
            gpus: Vec::new(),
            temps: Vec::new(),
        });
    }

    // How many are dropped below, over what was asked for.
    let extra = points.len().saturating_sub(max_points as usize);
    let window = Window::new(bucket_secs, cutoff, last, &buckets);
    attach_history_detail(&mut db, &window, &mut points).await?;
    attach_ifaces(&mut db, &window, last_sample, extra, &mut points).await?;
    db.commit().await?;

    // A bucket boundary is an absolute multiple of `bucket_secs` while the
    // window's start is wherever "now minus N minutes" falls, so the first
    // bucket is a partial one and the count can come out one over. Drop from
    // the old end: the rates above are derived from consecutive buckets, so
    // they have to be computed over the whole series before anything is cut.
    points.drain(..extra);

    Ok(HttpResponse::Ok().json(&points))
}

/// Accumulates one or more stretches of the same device within a single bucket
/// using overlap duration weights, falling back to an unweighted mean when all
/// overlapping stretches are zero-length points.
struct BucketMerge<T> {
    list: Vec<(String, T)>,
    by_key: HashMap<String, usize>,
}

impl<T> Default for BucketMerge<T> {
    fn default() -> Self {
        Self {
            list: Vec::new(),
            by_key: HashMap::new(),
        }
    }
}

impl<T> BucketMerge<T> {
    fn entry_or_insert(&mut self, key: &str, init: impl FnOnce() -> T) -> &mut T {
        if let Some(&idx) = self.by_key.get(key) {
            &mut self.list[idx].1
        } else {
            let idx = self.list.len();
            self.by_key.insert(key.to_string(), idx);
            self.list.push((key.to_string(), init()));
            &mut self.list[idx].1
        }
    }

    /// Every key with what was merged under it, by name: the rows come in no
    /// order.
    fn by_name(mut self) -> impl Iterator<Item = (String, T)> {
        self.list.sort_unstable_by(|(a, _), (b, _)| a.cmp(b));
        self.list.into_iter()
    }
}

#[derive(Default)]
struct MetricAccum {
    weighted: f64,
    weight_ms: f64,
    sum: f64,
    count: usize,
    first: f64,
}

impl MetricAccum {
    fn add(&mut self, value: f64, overlap_ms: f64) {
        if self.count == 0 {
            self.first = value;
        }
        self.count += 1;
        self.sum += value;
        if overlap_ms > 0.0 {
            self.weighted += value * overlap_ms;
            self.weight_ms += overlap_ms;
        }
    }

    fn finish(self) -> f64 {
        if self.count <= 1 {
            self.first
        } else if self.weight_ms > 0.0 {
            self.weighted / self.weight_ms
        } else {
            self.sum / self.count as f64
        }
    }
}

#[derive(Default)]
struct MountAccum {
    used: MetricAccum,
    total: MetricAccum,
}

#[derive(Default)]
struct GpuAccum {
    name: String,
    last_name_at: Option<(DateTime<Utc>, DateTime<Utc>)>,
    usage: MetricAccum,
    has_usage: bool,
    mem_used: MetricAccum,
    has_mem_used: bool,
    mem_total: Option<i64>,
    last_mem_total_at: Option<(DateTime<Utc>, DateTime<Utc>)>,
}

/// The per-device stretches that overlap each bucket, attached to the point
/// whose instant they cover. Interfaces are [`attach_ifaces`]'.
///
/// A bucket that covers no stretch (everything before migration 044) keeps
/// its vectors empty, which `skip_serializing_if` turns into a missing
/// field: a client sees "this window has no mount detail", never an empty
/// list it might read as "a machine with no mounts".
///
/// A stretch that spans several buckets appears in each of them with the
/// value it held. When multiple stretches of the same device overlap one
/// bucket, they are merged into a single duration-weighted entry per device so
/// wide buckets remain bounded and each point lists each device at most once.
async fn attach_history_detail(
    db: &mut sqlx::SqliteConnection,
    window: &Window<'_>,
    points: &mut [HistoryPoint],
) -> Result<()> {
    if points.is_empty() {
        return Ok(());
    }

    // One query a table: every stretch overlapping the window, which is the
    // stretches that started before its end and ended after its start.
    let mounts = window
        .merged(
            db,
            "SELECT mount AS key, start, end, used, total FROM metrics_disk_usage
             WHERE start <= ?1 AND end >= ?2",
            |row| (row.get::<i64, _>("used"), row.get::<i64, _>("total")),
            |acc: &mut MountAccum, &(used, total), overlap_ms| {
                // Same weights for both, so the merged pair is a ratio some
                // stretch could have held.
                acc.used.add(used as f64, overlap_ms);
                acc.total.add(total as f64, overlap_ms);
            },
        )
        .await?;
    for (point, merge) in points.iter_mut().zip(mounts) {
        point.mounts = merge
            .by_name()
            .map(|(mount, acc)| HistoryMount {
                mount,
                used: acc.used.finish().round() as i64,
                total: acc.total.finish().round() as i64,
            })
            .collect();
    }

    let gpus = window
        .merged(
            db,
            // No `ORDER BY start` (no `(start)` index on `metrics_gpu`): track
            // the latest `(start, end)` per bucket in memory so rows stream
            // without a temporary SQLite B-tree sort.
            "SELECT id AS key, name, start, end, usage_percent, memory_used, memory_total FROM metrics_gpu
             WHERE start <= ?1 AND end >= ?2",
            |row| {
                (
                    row.get::<DateTime<Utc>, _>("start"),
                    row.get::<DateTime<Utc>, _>("end"),
                    row.get::<String, _>("name"),
                    row.get::<Option<f64>, _>("usage_percent"),
                    row.get::<Option<i64>, _>("memory_used"),
                    row.get::<Option<i64>, _>("memory_total"),
                )
            },
            |acc: &mut GpuAccum, (start, end, name, usage, mem_used, mem_total), overlap_ms| {
                let at = (*start, *end);
                if acc.last_name_at.is_none_or(|prev| at >= prev) {
                    acc.last_name_at = Some(at);
                    acc.name.clone_from(name);
                }
                if let Some(usage) = usage {
                    acc.has_usage = true;
                    acc.usage.add(*usage, overlap_ms);
                }
                if let Some(mem_used) = mem_used {
                    acc.has_mem_used = true;
                    acc.mem_used.add(*mem_used as f64, overlap_ms);
                }
                if mem_total.is_some() && acc.last_mem_total_at.is_none_or(|prev| at >= prev) {
                    acc.last_mem_total_at = Some(at);
                    acc.mem_total = *mem_total;
                }
            },
        )
        .await?;
    for (point, merge) in points.iter_mut().zip(gpus) {
        point.gpus = merge
            .by_name()
            .map(|(id, acc)| HistoryGpu {
                id,
                name: acc.name,
                usage_percent: acc.has_usage.then(|| acc.usage.finish()),
                memory_used: acc.has_mem_used.then(|| acc.mem_used.finish().round() as i64),
                memory_total: acc.mem_total,
            })
            .collect();
    }

    let temps = window
        .merged(
            db,
            "SELECT device AS key, start, end, celsius FROM metrics_temp
             WHERE start <= ?1 AND end >= ?2",
            |row| row.get::<f64, _>("celsius"),
            |acc: &mut MetricAccum, &celsius, overlap_ms| acc.add(celsius, overlap_ms),
        )
        .await?;
    for (point, merge) in points.iter_mut().zip(temps) {
        point.temps =
            merge.by_name().map(|(device, acc)| HistoryTemp { device, celsius: acc.finish() }).collect();
    }

    Ok(())
}

/// Each interface's rate at each point: what it moved since the bucket of the
/// point before ended, over all of that time, as the totals beside it are.
/// Times a point's distance to the one before, it is the bytes that were moved.
///
/// A stretch is kept only while an interface is busy, and its rate is that of
/// the busy time: averaged over the stretches alone, a minute's transfer read
/// as one of the whole bucket. The time in between counts as none moved, from
/// the first stretch of any device on ([`Window::since`], so this is read last).
///
/// An idle interface is said to be at zero only where a line needs it: at the
/// first and the last point, and on both sides of where it was busy. In
/// between it is left out, or a host with a hundred containers would answer
/// with a hundred zeros a point.
///
/// [last_sample] is where the last bucket ends, which may still be going on, and
/// [kept_from] the first point that is answered with.
async fn attach_ifaces(
    db: &mut sqlx::SqliteConnection,
    window: &Window<'_>,
    last_sample: DateTime<Utc>,
    kept_from: usize,
    points: &mut [HistoryPoint],
) -> Result<()> {
    #[derive(Default)]
    struct Moved {
        rx: f64,
        tx: f64,
    }
    let Some(last) = points.len().checked_sub(1) else { return Ok(()) };
    // Full bucket end timestamps so every rate matches the bucket span the
    // client multiplies it by (`ts[i] - ts[i - 1]`), preventing a tiny partial
    // tail bucket from amplifying a brief burst by up to `bucket_secs / ε`.
    let ends: Vec<DateTime<Utc>> = window.buckets.iter().map(|&b| window.end_of(b)).collect();
    let first_start = window.start_of(window.buckets[0]).max(window.cutoff);
    let from = |i: usize| if i == 0 { first_start } else { ends[i - 1] };
    // When the final sample lands right on (or within <1ms of) the boundary of
    // the last bucket, the final bucket has zero observed ms: keep the tail
    // anchor on `last - 1` so steady links do not drop to 0 B/s at the right edge.
    let last_obs = if last > kept_from && (last_sample - ends[last - 1]).num_milliseconds() <= 0 {
        last - 1
    } else {
        last
    };
    let sample_cap = window.upper.min(last_sample);

    let mut ifaces: BTreeMap<String, BTreeMap<usize, Moved>> = BTreeMap::new();
    window
        .each_stretch(
            db,
            "SELECT name AS key, start, end, rx_bytes_per_sec, tx_bytes_per_sec FROM metrics_iface
             WHERE start <= ?1 AND end >= ?2",
            |row, start, end| {
                let (name, rx, tx): (&str, f64, f64) = (
                    row.get("key"),
                    row.get("rx_bytes_per_sec"),
                    row.get("tx_bytes_per_sec"),
                );
                let busy = ifaces.entry(name.to_owned()).or_default();
                let start_idx = ends.partition_point(|e| *e <= start).max(kept_from);
                for (i, &bucket_end) in ends.iter().enumerate().take(last_obs + 1).skip(start_idx) {
                    let bucket_from = from(i);
                    if end <= bucket_from {
                        break;
                    }
                    let until = bucket_end.min(sample_cap);
                    let ms = (end.min(until) - start.max(bucket_from)).num_milliseconds();
                    if ms <= 0 {
                        continue;
                    }
                    let moved = busy.entry(i).or_default();
                    moved.rx += rx * ms as f64;
                    moved.tx += tx * ms as f64;
                }
            },
        )
        .await?;

    if !ifaces.values().any(|busy| !busy.is_empty()) {
        return Ok(());
    }

    // Check if migration 044 detail rows already existed before `window.cutoff`
    // via `idx_metrics_*_end` so an iface-only host (no disk/gpu/temp rows in
    // the window) still anchors idle zeros from `cutoff` instead of dropping
    // its first burst.
    let since = if window.since.get().is_some_and(|s| s <= window.cutoff) {
        Some(window.cutoff)
    } else {
        let prior_detail: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM metrics_disk_usage WHERE end < ?1 LIMIT 1)
                 OR EXISTS(SELECT 1 FROM metrics_iface WHERE end < ?1 LIMIT 1)
                 OR EXISTS(SELECT 1 FROM metrics_gpu WHERE end < ?1 LIMIT 1)
                 OR EXISTS(SELECT 1 FROM metrics_temp WHERE end < ?1 LIMIT 1)",
        )
        .bind(window.cutoff)
        .fetch_one(&mut *db)
        .await?;
        if prior_detail { Some(window.cutoff) } else { window.since.get() }
    };
    let Some(since) = since else { return Ok(()) };

    // The first point some of whose time is known about.
    let first = ends.partition_point(|end| *end <= since).max(kept_from).min(last_obs);
    // One whose stretch only touches the window was not busy in it.
    for (name, mut busy) in ifaces.into_iter().filter(|(_, busy)| !busy.is_empty()) {
        let beside: Vec<usize> = busy
            .keys()
            .flat_map(|&i| [i.saturating_sub(1).max(first), (i + 1).min(last_obs)])
            .chain([first, last_obs])
            .collect();
        for i in beside {
            busy.entry(i).or_default();
        }
        for (i, moved) in busy {
            let denom_end = if last_obs == kept_from { ends[i].min(sample_cap) } else { ends[i] };
            let ms = (denom_end - from(i).max(since)).num_milliseconds().max(1) as f64;
            points[i].ifaces.push(HistoryIface {
                name: name.clone(),
                rx_bytes_per_sec: moved.rx / ms,
                tx_bytes_per_sec: moved.tx / ms,
            });
        }
    }
    Ok(())
}

/// How many stretches are taken from the database before they are merged: one at
/// a time costs a switch between its thread and this one for each.
const CHUNK: usize = 4096;

/// What a history request covers, cut into the buckets its points stand for.
struct Window<'a> {
    bucket_secs: i64,
    cutoff: DateTime<Utc>,
    upper: DateTime<Utc>,
    /// The buckets with a sample, which are the points'.
    buckets: &'a [i64],
    /// Each one's place among the points.
    index: HashMap<i64, usize>,
    /// The start of the first stretch read: of a moment before it, nothing is
    /// known.
    since: Cell<Option<DateTime<Utc>>>,
}

impl<'a> Window<'a> {
    fn new(bucket_secs: i64, cutoff: DateTime<Utc>, upper: DateTime<Utc>, buckets: &'a [i64]) -> Self {
        Self {
            bucket_secs,
            cutoff,
            upper,
            buckets,
            index: buckets.iter().enumerate().map(|(i, &b)| (b, i)).collect(),
            since: Cell::new(None),
        }
    }

    /// When [bucket] starts; [cutoff](Self::cutoff) on overflow.
    fn start_of(&self, bucket: i64) -> DateTime<Utc> {
        bucket
            .checked_mul(self.bucket_secs)
            .and_then(|s| DateTime::from_timestamp(s, 0))
            .unwrap_or(self.cutoff)
    }

    /// When [bucket] ends; [upper](Self::upper) past the last date there is.
    fn end_of(&self, bucket: i64) -> DateTime<Utc> {
        bucket
            .checked_add(1)
            .and_then(|b| b.checked_mul(self.bucket_secs))
            .and_then(|s| DateTime::from_timestamp(s, 0))
            .unwrap_or(self.upper)
    }

    /// Hands [f] each stretch [sql] selects (`start`, `end` and its own columns).
    ///
    /// [`CHUNK`] rows at a time: a week of a host with many busy interfaces is
    /// hundreds of thousands of them, and held together they took over 300 MiB
    /// that the process did not give back.
    async fn each_stretch(
        &self,
        db: &mut sqlx::SqliteConnection,
        sql: &'static str,
        mut f: impl FnMut(&SqliteRow, DateTime<Utc>, DateTime<Utc>),
    ) -> Result<()> {
        let mut rows = sqlx::query(sql).bind(self.upper).bind(self.cutoff).fetch(&mut *db).try_chunks(CHUNK);
        while let Some(rows) = rows.try_next().await.map_err(|e| e.1)? {
            for row in &rows {
                let (start, end) = (row.get("start"), row.get("end"));
                self.since.set(Some(self.since.get().map_or(start, |s| s.min(start))));
                f(row, start, end);
            }
        }
        Ok(())
    }

    /// The stretches [sql] selects (`key`, `start`, `end` and what [read]
    /// takes), merged by key into the points they overlap.
    async fn merged<V, T: Default>(
        &self,
        db: &mut sqlx::SqliteConnection,
        sql: &'static str,
        read: impl Fn(&SqliteRow) -> V,
        add: impl Fn(&mut T, &V, f64),
    ) -> Result<Vec<BucketMerge<T>>> {
        let mut merged: Vec<BucketMerge<T>> = (0..self.index.len()).map(|_| BucketMerge::default()).collect();
        self.each_stretch(db, sql, |row, start, end| {
            let key: &str = row.get("key");
            let value = read(row);
            self.each_bucket(start, end, |i, overlap_ms| {
                add(merged[i].entry_or_insert(key, T::default), &value, overlap_ms);
            });
        })
        .await?;
        Ok(merged)
    }

    fn bucket_of(&self, instant: DateTime<Utc>) -> i64 {
        instant.timestamp().div_euclid(self.bucket_secs)
    }

    /// Every `(point_index, overlap_ms)` covered by `[start, end]`.
    /// A contiguous previous stretch whose `end` sits exactly at a later bucket's
    /// start produces `overlap_ms = 0.0`, while the new stretch starting there
    /// carries positive overlap, preventing boundary spillover when merging.
    fn each_bucket(&self, start: DateTime<Utc>, end: DateTime<Utc>, mut f: impl FnMut(usize, f64)) {
        let clamped_start = start.max(self.cutoff);
        let clamped_end = end.min(self.upper);
        let at = |bucket: i64, or: DateTime<Utc>| {
            DateTime::from_timestamp(bucket.saturating_mul(self.bucket_secs), 0).unwrap_or(or)
        };
        for bucket in self.bucket_of(clamped_start)..=self.bucket_of(clamped_end) {
            if let Some(&i) = self.index.get(&bucket) {
                let b_start = at(bucket, self.cutoff).max(self.cutoff);
                let b_end = at(bucket + 1, self.upper).min(self.upper);
                let overlap_ms = (clamped_end.min(b_end) - clamped_start.max(b_start))
                    .num_milliseconds()
                    .max(0) as f64;
                if start < end && overlap_ms <= 0.0 {
                    continue;
                }
                // A single point-stretch `(start == end)` hitting a bucket with
                // positive span still deserves inclusion when no other stretch
                // replaces it; MetricAccum keeps `count == 1` exact and falls
                // back to unweighted average when all weights are zero.
                f(i, overlap_ms);
            }
        }
    }
}

pub(super) async fn get_velocity(
    req: HttpRequest,
    app_state: Arc<AppState>,
) -> Result<HttpResponse> {
    require_read_access!(&req, &app_state);

    let server_name = app_state.config.get_server_name();

    // Everything this handler needs comes from one guard. A temporary in a
    // `match` scrutinee lives to the end of the match, so taking the lock
    // there and again inside an arm deadlocks against the monitoring loop's
    // writer: tokio's RwLock is fair, so the queued writer blocks the second
    // reader while itself waiting on the first guard.
    let sampled = {
        let velocity = app_state.velocity_manager.read().await;
        match velocity.get_server_velocity(&server_name).await {
            Ok(velocity_data) => {
                let network_totals = velocity.get_network_totals(&server_name).await;
                let is_ready = velocity.is_ready(&server_name).await;
                Ok((velocity_data, network_totals, is_ready))
            }
            Err(e) => Err(e),
        }
    };

    match sampled {
        Ok((velocity_data, network_totals, is_ready)) => {
            let network_info = NetworkSpeedInfo::new(
                velocity_data.network_rx_speed,
                velocity_data.network_tx_speed,
                network_totals.map(|(rx, _)| rx),
                network_totals.map(|(_, tx)| tx),
            );

            let response = VelocityAnalysisResponse::new(
                network_info,
                velocity_data.cpu_usage_percent,
                is_ready,
            );

            Ok(HttpResponse::Ok().json(&response))
        }
        Err(e) => Ok(HttpResponse::InternalServerError().json(&ErrorResponse {
            error: format!("Failed to get velocity data: {}", e),
        })),
    }
}

pub(super) async fn get_velocity_history(
    req: HttpRequest,
    app_state: Arc<AppState>,
) -> Result<HttpResponse> {
    require_read_access!(&req, &app_state);

    let query = web::types::Query::<serde_json::Value>::from_query(req.query_string())
        .unwrap_or_else(|_| web::types::Query(serde_json::Value::Object(serde_json::Map::new())));

    let limit = query
        .get("limit")
        .and_then(|v| {
            v.as_u64().or_else(|| {
                v.as_str()
                    .and_then(|s| s.parse::<u64>().ok())
            })
        })
        .map(|l| l as usize);

    match app_state
        .velocity_manager
        .read()
        .await
        .get_server_velocity_history(&app_state.config.get_server_name(), limit)
        .await
    {
        Ok(history) => Ok(HttpResponse::Ok().json(&history)),
        Err(e) => Ok(HttpResponse::InternalServerError().json(&ErrorResponse {
            error: format!("Failed to get velocity history: {}", e),
        })),
    }
}

/// The idle-pause heartbeat: called from the endpoints the panel actually
/// polls while open (`/metrics`, `/status`), not every authenticated
/// request — a one-off `/capabilities`/`/settings` fetch shouldn't count as
/// "someone's actively watching."
pub(crate) async fn touch_viewer_heartbeat(app_state: &AppState) {
    *app_state.last_viewer_seen.write().await = chrono::Utc::now();
}

pub(super) fn format_bytes(bytes: u64) -> String {
    const UNITS: &[&str] = &["B", "KB", "MB", "GB", "TB"];
    let mut size = bytes as f64;
    let mut unit_index = 0;

    while size >= 1024.0 && unit_index < UNITS.len() - 1 {
        size /= 1024.0;
        unit_index += 1;
    }

    if unit_index == 0 {
        format!("{} {}", bytes, UNITS[unit_index])
    } else {
        format!("{:.1} {}", size, UNITS[unit_index])
    }
}

#[cfg(test)]
mod metrics_json_tests {
    use super::*;

    #[test]
    fn cumulative_counters_include_exact_decimal_strings() {
        let network = monitoring::NetworkMetrics {
            rx_bytes: 9_007_199_254_740_993,
            tx_bytes: 9_007_199_254_740_994,
        };
        let ifaces = [monitoring::IfaceMetrics {
            name: "eth0".to_string(),
            rx_bytes: 9_007_199_254_740_995,
            tx_bytes: 9_007_199_254_740_996,
        }];
        let diskio = [sbm_parser::types::DiskIoPiece {
            dev: "sda".to_string(),
            sectors_read: 9_007_199_254_740_997,
            sectors_write: 9_007_199_254_740_998,
        }];
        let mut value = serde_json::json!({
            "network": { "rx_bytes": network.rx_bytes, "tx_bytes": network.tx_bytes },
            "ifaces": [{ "name": "eth0", "rx_bytes": ifaces[0].rx_bytes, "tx_bytes": ifaces[0].tx_bytes }],
            "diskio": [{ "dev": "sda", "sectors_read": diskio[0].sectors_read, "sectors_write": diskio[0].sectors_write }],
        });

        add_exact_counters(&mut value, &network, &ifaces, &diskio);

        assert_eq!(value["network"]["rx_bytes_exact"], "9007199254740993");
        assert_eq!(value["ifaces"][0]["tx_bytes_exact"], "9007199254740996");
        assert_eq!(value["diskio"][0]["sectors_read_exact"], "9007199254740997");
    }
}
