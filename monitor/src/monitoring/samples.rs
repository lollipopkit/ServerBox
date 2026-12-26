//! The samples' way to the database.
//!
//! A commit is a sync of the disk, and rewrites a page of every table and
//! index it adds to however little it adds: with one for each sample, an agent
//! nobody looks at wrote about a gigabyte a day, for samples that come to a few
//! megabytes. So they wait here, [`HOLD`] at most, and go in together. What
//! reads the tables calls [`SampleLog::flush`] first, and so does what ends the
//! process.

use std::collections::VecDeque;
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, Utc};
use sqlx::SqlitePool;
use tokio::sync::Mutex;
use tokio::time::Instant;

use super::detail::{self, DetailSample};
use super::metrics::SystemMetrics;
use crate::utils::error::{MonitorError, Result};

/// How long a sample waits for others: what a power cut costs the history.
const HOLD: Duration = Duration::from_secs(60);

/// How many are kept while the database cannot be written. The oldest go first.
const MAX_WAITING: usize = 200;

pub struct SampleLog {
    db: SqlitePool,
    /// Held while they are written, so that a flush does not return while
    /// another one's samples are not yet there to be read.
    waiting: Mutex<Waiting>,
}

#[derive(Default)]
struct Waiting {
    samples: VecDeque<Sample>,
    /// When the last ones went in. `None` until the first, which does not wait.
    written: Option<Instant>,
}

/// What is kept of one sample: the aggregate row, and each device's reading.
/// Per-core samples stay in the current in-memory snapshot, as no history query
/// asks for them.
struct Sample {
    at: DateTime<Utc>,
    server_name: String,
    cpu_usage: f32,
    memory_total: i64,
    memory_used: i64,
    memory_free: i64,
    swap_total: i64,
    swap_used: i64,
    disk_total: i64,
    disk_used: i64,
    disk_free: i64,
    network_rx_bytes: i64,
    network_tx_bytes: i64,
    temperature: Option<f32>,
    diskio_read_bytes: i64,
    diskio_write_bytes: i64,
    detail: DetailSample,
}

impl SampleLog {
    pub fn new(db: SqlitePool) -> Self {
        Self { db, waiting: Mutex::default() }
    }

    /// Takes a sample, the one before it being [prev] and the next one coming
    /// in [interval], and writes what waits if that would be too late.
    pub async fn record(self: &Arc<Self>, metrics: &SystemMetrics, prev: Option<&SystemMetrics>, interval: Duration) -> Result<()> {
        let sample = Sample::of(metrics, prev)?;
        let due = {
            let mut waiting = self.waiting.lock().await;
            if waiting.samples.len() >= MAX_WAITING {
                waiting.samples.pop_front();
            }
            waiting.samples.push_back(sample);
            !waiting.written.is_some_and(|at| at.elapsed().saturating_add(interval) <= HOLD)
        };
        if due { self.flush().await } else { Ok(()) }
    }

    /// Writes held samples when waiting another [interval] would exceed [`HOLD`],
    /// keeping the hold bound even across repeated collection failures.
    pub async fn flush_if_due(self: &Arc<Self>, interval: Duration) -> Result<()> {
        let due = {
            let waiting = self.waiting.lock().await;
            !waiting.samples.is_empty()
                && !waiting.written.is_some_and(|at| at.elapsed().saturating_add(interval) <= HOLD)
        };
        if due { self.flush().await } else { Ok(()) }
    }

    /// Writes what waits. In a task of its own: a client that hangs up does
    /// not end it between the commit and forgetting what was committed.
    pub async fn flush(self: &Arc<Self>) -> Result<()> {
        let log = self.clone();
        tokio::spawn(async move { log.waiting.lock().await.write(&log.db).await })
            .await
            .map_err(|e| MonitorError::Monitoring(format!("writing the samples failed: {e}")))?
    }

    /// Best-effort bounded flush for shutdown and self-restart paths so a busy
    /// database cannot stall exit indefinitely.
    pub async fn flush_with_timeout(self: &Arc<Self>, limit: Duration) {
        match tokio::time::timeout(limit, self.flush()).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => tracing::warn!("the latest samples are lost: {e}"),
            Err(_) => tracing::warn!("the latest samples are lost: the database is busy"),
        }
    }
}

impl Waiting {
    /// All of them in one commit. They are kept if it fails.
    async fn write(&mut self, db: &SqlitePool) -> Result<()> {
        if self.samples.is_empty() {
            return Ok(());
        }
        let mut tx = db.begin().await?;
        let mut details = Ok(());
        for sample in &self.samples {
            sample.insert(&mut tx).await?;
            // A detail that cannot be written does not take the sample with it.
            details = details.and(detail::store(&mut tx, sample.at, &sample.detail).await);
        }
        tx.commit().await?;
        self.samples.clear();
        self.written = Some(Instant::now());
        details
    }
}

impl Sample {
    fn of(metrics: &SystemMetrics, prev: Option<&SystemMetrics>) -> Result<Self> {
        let checked = |name: &str, value: u64| {
            i64::try_from(value)
                .map_err(|_| MonitorError::Monitoring(format!("{name} exceeds SQLite INTEGER range")))
        };
        // Summed across all devices, as the network's are: one aggregate trend
        // line. Each device's own is in the current snapshot only.
        let diskio_bytes = |read: bool| {
            metrics.diskio.iter().try_fold(0i64, |sum, disk| {
                let sectors = if read { disk.sectors_read } else { disk.sectors_write }.max(0);
                let bytes = sectors
                    .checked_mul(512)
                    .ok_or_else(|| MonitorError::Monitoring("disk I/O counter overflow".to_string()))?;
                sum.checked_add(bytes)
                    .ok_or_else(|| MonitorError::Monitoring("disk I/O aggregate overflow".to_string()))
            })
        };
        Ok(Self {
            at: metrics.timestamp,
            server_name: metrics.server_name.clone(),
            cpu_usage: metrics.cpu_usage,
            memory_total: checked("memory_total", metrics.memory.total)?,
            memory_used: checked("memory_used", metrics.memory.used)?,
            memory_free: checked("memory_free", metrics.memory.free)?,
            swap_total: checked("swap_total", metrics.swap.total)?,
            swap_used: checked("swap_used", metrics.swap.used)?,
            disk_total: checked("disk_total", metrics.disk.total)?,
            disk_used: checked("disk_used", metrics.disk.used)?,
            disk_free: checked("disk_free", metrics.disk.free)?,
            network_rx_bytes: checked("network_rx_bytes", metrics.network.rx_bytes)?,
            network_tx_bytes: checked("network_tx_bytes", metrics.network.tx_bytes)?,
            temperature: metrics.temperature,
            diskio_read_bytes: diskio_bytes(true)?,
            diskio_write_bytes: diskio_bytes(false)?,
            detail: detail::detail_of(metrics, prev),
        })
    }

    async fn insert(&self, tx: &mut sqlx::Transaction<'_, sqlx::Sqlite>) -> Result<()> {
        // TODO: drop legacy `battery_percent` column once migration cleanup removes it;
        // battery telemetry now lives in the `serverbox.battery` plugin's isolated store.
        let battery_percent: Option<f64> = None;
        sqlx::query!(
        r#"
        INSERT INTO system_metrics (
            timestamp, server_name, cpu_usage, memory_total, memory_used, memory_free,
            swap_total, swap_used, disk_total, disk_used, disk_free,
            network_rx_bytes, network_tx_bytes, temperature,
            diskio_read_bytes, diskio_write_bytes, battery_percent
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        "#,
            self.at,
            self.server_name,
            self.cpu_usage,
            self.memory_total,
            self.memory_used,
            self.memory_free,
            self.swap_total,
            self.swap_used,
            self.disk_total,
            self.disk_used,
            self.disk_free,
            self.network_rx_bytes,
            self.network_tx_bytes,
            self.temperature,
            self.diskio_read_bytes,
            self.diskio_write_bytes,
            battery_percent
        )
        .execute(&mut **tx)
        .await?;
        Ok(())
    }
}
