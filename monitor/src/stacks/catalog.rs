//! Where the web apps this agent can deploy come from:
//!
//! - the ones it ships (`builtin`), so an agent with no network offers them;
//! - the theme store's repositories (`assets/catalog/repos.toml`): each
//!   repository's `apps/<publisher>.<name>/` folders, fetched at start and
//!   then hourly, and kept in `<stacks>/.catalog/` so an agent that cannot
//!   reach them keeps what it last read;
//! - the operator's own folder (`[stacks] local_apps`), read at start.
//!
//! One id, one package: the local folder's, else the store's, else the
//! shipped one. Local inference's engines (`builtin::parts`) are shipped
//! alone: an id of theirs elsewhere is not read. A store package replaces the shipped one whatever its
//! version: the store is what the catalog's maintainers publish now.

use crate::utils::lock::{LockExt, RwLockExt};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use fl_theme::repo;
use futures::StreamExt as _;
use serde::Serialize;

use super::builtin;
use super::manifest::Package;
use crate::api::desk_themes::{BUNDLED_CATALOG, CATALOG_URL, Fetch, FetchError, HttpFetch};

/// How long a read of the store is kept.
const TTL: Duration = Duration::from_secs(3600);
/// Per-source timeout for admin-configured third-party plugin catalogs so a
/// hanging host cannot stall refresh indefinitely.
const DEFAULT_EXTRA_CATALOG_TIMEOUT: Duration = Duration::from_secs(15);
const SOURCE_FILE: &str = "source";
/// Beside the cache: the desk app packages (`apps::catalog`).
pub const DESK_CACHE_DIR: &str = ".desk-catalog";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Source {
    /// Shipped inside the agent.
    Bundled,
    /// From a repository of the store (`Entry::repo`).
    Store,
    /// The operator's `[stacks] local_apps` folder.
    Local,
    /// Part of a desk app of the panel's (`builtin::PARTS_OF`): Local
    /// inference's engines. Shipped, never replaced, not in the App Store.
    Part,
}

#[derive(Debug, Clone)]
pub struct Entry {
    pub package: Arc<Package>,
    pub source: Source,
    /// The repository's address, for a store package.
    pub repo: Option<String>,
}

pub struct Catalog {
    /// `<stacks>/.catalog`: the store's packages as last read.
    cache: PathBuf,
    bundled: BTreeMap<String, Arc<Package>>,
    parts: BTreeMap<String, Arc<Package>>,
    store: RwLock<BTreeMap<String, Entry>>,
    local: BTreeMap<String, Arc<Package>>,
    /// When the store was last read, successfully or not; one read at a time.
    read: tokio::sync::Mutex<Option<Instant>>,
    /// Serializes background extra-source fetches independently from `read`.
    extra_read: Arc<tokio::sync::Mutex<()>>,
    extra_gen_tx: tokio::sync::watch::Sender<u64>,
    #[cfg(test)]
    extra_task: Arc<tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>>,
    extra_fetch_timeout: RwLock<Duration>,
    source: RwLock<(String, Arc<dyn Fetch>)>,
    /// Static official `index.json` plugin catalog URLs (primary CDN by default).
    plugin_catalog_urls: RwLock<Vec<String>>,
    /// Admin-configured third-party `index.json` catalog URLs fetched alongside
    /// the official catalog mirrors.
    extra_plugin_catalog_urls: Arc<RwLock<Vec<String>>>,
    /// Extra third-party source URLs snapshot from the most recent `refresh()`,
    /// retained until the next `refresh()` replaces `desk` so a recently
    /// removed URL is never temporarily treated as official.
    last_extra_plugin_catalog_urls: RwLock<Vec<String>>,
    /// Serializes DB->memory updates of `extra_plugin_catalog_urls`.
    extra_sources_lock: tokio::sync::Mutex<()>,
    /// The same repositories' desk app packages (`desk/*.fsba`).
    pub desk: Arc<crate::apps::catalog::DeskCatalog>,
}

fn default_plugin_catalog_urls() -> Vec<String> {
    if let Some(custom) = crate::core::config::env_var("SBM_PLUGIN_CATALOG_URL") {
        let trimmed = custom.trim();
        if !trimmed.is_empty() {
            return vec![trimmed.to_string()];
        }
    }
    vec![crate::apps::catalog::PLUGIN_CATALOG_URL.to_string()]
}

impl Catalog {
    /// The shipped packages, the store's as cached in [cache], and those in
    /// [local].
    pub fn new(cache: PathBuf, local: Option<&Path>) -> Self {
        let bundled = builtin::packages().iter().map(|p| (p.manifest.id.clone(), p.clone())).collect();
        let parts = builtin::parts().iter().map(|p| (p.manifest.id.clone(), p.clone())).collect();
        let store = read_cache(&cache);
        let local = local.map(read_local).unwrap_or_default();
        let desk = Arc::new(crate::apps::catalog::DeskCatalog::new(cache.with_file_name(DESK_CACHE_DIR)));
        Self {
            desk,
            cache,
            bundled,
            parts,
            store: RwLock::new(store),
            local,
            read: tokio::sync::Mutex::new(None),
            extra_read: Arc::new(tokio::sync::Mutex::new(())),
            extra_gen_tx: tokio::sync::watch::channel(0u64).0,
            #[cfg(test)]
            extra_task: Arc::new(tokio::sync::Mutex::new(None)),
            extra_fetch_timeout: RwLock::new(DEFAULT_EXTRA_CATALOG_TIMEOUT),
            source: RwLock::new((CATALOG_URL.to_string(), Arc::new(HttpFetch::default()))),
            plugin_catalog_urls: RwLock::new(default_plugin_catalog_urls()),
            extra_plugin_catalog_urls: Arc::new(RwLock::new(Vec::new())),
            last_extra_plugin_catalog_urls: RwLock::new(Vec::new()),
            extra_sources_lock: tokio::sync::Mutex::new(()),
        }
    }

    /// Where the store is read from, and how: for tests.
    pub fn set_source(&self, catalog_url: &str, fetch: Arc<dyn Fetch>) {
        *self.source.write_locked() = (catalog_url.to_string(), fetch);
    }

    /// Overrides the static `index.json` plugin catalog mirror URLs (for tests).
    pub fn set_plugin_catalog_urls(&self, urls: Vec<String>) {
        *self.plugin_catalog_urls.write_locked() = urls;
    }

    pub fn plugin_catalog_urls(&self) -> Vec<String> {
        self.plugin_catalog_urls.read_locked().clone()
    }

    pub fn extra_plugin_catalog_urls(&self) -> Vec<String> {
        self.extra_plugin_catalog_urls.read_locked().clone()
    }

    pub fn last_extra_plugin_catalog_urls(&self) -> Vec<String> {
        self.last_extra_plugin_catalog_urls.read_locked().clone()
    }

    pub async fn lock_extra_sources(&self) -> tokio::sync::MutexGuard<'_, ()> {
        self.extra_sources_lock.lock().await
    }

    /// Replaces the in-memory extra third-party catalog URLs, bumping the
    /// cancellation generation only when the list changed. Returns whether it
    /// changed.
    pub fn set_extra_plugin_catalog_urls(&self, urls: Vec<String>) -> bool {
        let mut cur = self.extra_plugin_catalog_urls.write_locked();
        if *cur == urls {
            return false;
        }
        *cur = urls;
        drop(cur);
        self.extra_gen_tx.send_modify(|g| *g = g.wrapping_add(1));
        true
    }

    #[cfg(test)]
    pub(crate) fn set_extra_fetch_timeout(&self, timeout: Duration) {
        *self.extra_fetch_timeout.write_locked() = timeout;
    }

    #[cfg(test)]
    pub(crate) async fn wait_extra_sync(&self) {
        let handle = self.extra_task.lock().await.take();
        if let Some(h) = handle {
            let _ = h.await;
        }
    }

    pub fn get(&self, id: &str) -> Option<Entry> {
        if let Some(p) = self.parts.get(id) {
            return Some(Entry { package: p.clone(), source: Source::Part, repo: None });
        }
        if let Some(p) = self.local.get(id) {
            return Some(Entry { package: p.clone(), source: Source::Local, repo: None });
        }
        if let Some(e) = self.store.read_locked().get(id) {
            return Some(e.clone());
        }
        self.bundled.get(id).map(|p| Entry { package: p.clone(), source: Source::Bundled, repo: None })
    }

    pub fn package(&self, id: &str) -> Option<Arc<Package>> {
        self.get(id).map(|e| e.package)
    }

    /// Every app, by id.
    pub fn all(&self) -> Vec<Entry> {
        let store = self.store.read_locked();
        let mut ids: Vec<&String> = self.parts.keys().chain(self.local.keys()).chain(store.keys()).chain(self.bundled.keys()).collect();
        ids.sort();
        ids.dedup();
        let ids: Vec<String> = ids.into_iter().cloned().collect();
        drop(store);
        ids.iter().filter_map(|id| self.get(id)).collect()
    }

    /// Reads the store again when it was read more than an hour ago (or
    /// never), or when [force]; whether it read it.
    pub async fn refresh(&self, force: bool) -> bool {
        let mut read = self.read.lock().await;
        if !force && read.is_some_and(|at| at.elapsed() < TTL) {
            return false;
        }
        *read = Some(Instant::now());
        let (catalog_url, fetch) = self.source.read_locked().clone();
        // Official plugin index applies FIRST and immediately so neither
        // `repos.toml` nor third-party catalogs can delay or shadow official
        // plugin updates.
        let plugin_urls = self.plugin_catalog_urls.read_locked().clone();
        let primary_repo = plugin_urls.first().cloned();
        if let Some(primary) = primary_repo.clone() {
            let fetched = fetch_plugin_index_files(&plugin_urls, &primary, fetch.clone(), self.desk.clone(), Some(&self.desk.revocations)).await;
            let desk = self.desk.clone();
            let priority = vec![primary.clone()];
            if let Err(e) = tokio::task::spawn_blocking(move || desk.apply_repo_if(&primary, &fetched, &priority, || true)).await {
                tracing::warn!("desk app catalog: {e}");
            }
        }

        let base = url::Url::parse(&catalog_url).ok();
        let catalog = match fetch.get(&catalog_url, repo::MAX_CATALOG_BYTES).await {
            Ok(bytes) => repo::Catalog::parse(&bytes, base.as_ref()).map_err(|e| e.0),
            Err(e) => Err(e),
        };
        let catalog = catalog.unwrap_or_else(|e| {
            tracing::warn!("app catalog: reading the catalog: {e}");
            repo::Catalog::parse(BUNDLED_CATALOG.as_bytes(), None).expect("the bundled catalog reads")
        });
        let official_norms: std::collections::BTreeSet<String> = plugin_urls
            .iter()
            .filter_map(|u| url::Url::parse(u).ok().map(|p| p.to_string()))
            .collect();
        let (extra_gen, extra_urls): (u64, Vec<String>) = {
            let current_gen = *self.extra_gen_tx.borrow();
            let urls = self
                .extra_plugin_catalog_urls
                .read_locked()
                .iter()
                .filter(|url| {
                    let norm = url::Url::parse(url).ok().map(|p| p.to_string());
                    !plugin_urls.contains(*url) && !norm.as_ref().is_some_and(|n| official_norms.contains(n))
                })
                .cloned()
                .collect();
            (current_gen, urls)
        };

        let mut priority = Vec::with_capacity(1 + extra_urls.len() + catalog.repos.len());
        if let Some(primary) = &primary_repo {
            priority.push(primary.clone());
        }
        priority.extend(extra_urls.iter().cloned());
        priority.extend(catalog.repos.iter().cloned());
        let allowed: std::collections::BTreeSet<String> = priority.iter().cloned().collect();

        // Prune removed repositories and extra sources before applying
        // `catalog.repos` (so a removed extra source lets a repo copy reclaim
        // the id in this refresh) and before shrinking
        // `last_extra_plugin_catalog_urls` (so a removed source is never
        // temporarily treated as official).
        let desk = self.desk.clone();
        let allowed_prune = allowed;
        if let Err(e) = tokio::task::spawn_blocking(move || desk.prune_repos(&allowed_prune)).await {
            tracing::warn!("desk app catalog: {e}");
        } else {
            *self.last_extra_plugin_catalog_urls.write_locked() = extra_urls.clone();
        }

        let previous = self.store.read_locked().clone();
        let mut next: BTreeMap<String, Entry> = BTreeMap::new();
        let mut repo_candidates: BTreeMap<String, Vec<(String, Vec<u8>)>> = BTreeMap::new();
        for address in &catalog.repos {
            let files = fetch
                .get(&repo::archive_url_of(address), repo::MAX_ARCHIVE_BYTES)
                .await
                .and_then(|bytes| repo::read_archive(&bytes).map_err(|e| e.0));
            let desk_files = files
                .as_ref()
                .map(|f| f.iter().filter(|(p, _)| p.starts_with("desk/")).map(|(p, b)| (p.clone(), b.clone())).collect::<Vec<_>>())
                .map_err(|_| ());
            if !extra_urls.is_empty()
                && let Ok(ref list) = desk_files
            {
                for (path, bytes) in list {
                    if let Some(id) = path
                        .strip_prefix("desk/")
                        .and_then(|n| n.strip_suffix(".fsba"))
                        .filter(|n| !n.contains('/'))
                    {
                        repo_candidates
                            .entry(id.to_string())
                            .or_default()
                            .push((address.clone(), bytes.clone()));
                    }
                }
            }
            let desk = self.desk.clone();
            let repo_addr = address.clone();
            let repo_priority = priority.clone();
            if let Err(e) = tokio::task::spawn_blocking(move || {
                let _ = desk.apply_repo_if(&repo_addr, &desk_files, &repo_priority, || true);
            })
            .await
            {
                tracing::warn!("desk app catalog: {e}");
            }
            match files {
                Ok(files) => {
                    for (id, package) in apps_in(&files) {
                        // The first repository listing an id has it.
                        next.entry(id).or_insert_with(|| Entry { package: shared(package), source: Source::Store, repo: Some(address.clone()) });
                    }
                }
                Err(e) => {
                    // What it offered before stays.
                    tracing::warn!("app catalog: reading {address}: {e}");
                    for (id, entry) in previous.iter().filter(|(_, e)| e.repo.as_deref() == Some(address)) {
                        next.entry(id.clone()).or_insert_with(|| entry.clone());
                    }
                }
            }
        }
        if let Err(e) = write_cache(&self.cache, &next) {
            tracing::warn!("app catalog: keeping it in {}: {e}", self.cache.display());
        }
        *self.store.write_locked() = next;

        // Release `self.read` and spawn third-party catalog syncing in the
        // background so slow or unresponsive extra hosts never block official
        // refreshes, `keep_first_party`, or `POST /stacks/refresh`.
        drop(read);

        if !extra_urls.is_empty() {
            let extra_read = self.extra_read.clone();
            let timeout_dur = *self.extra_fetch_timeout.read_locked();
            let desk = self.desk.clone();
            let allowed_arc = self.extra_plugin_catalog_urls.clone();
            let mut gen_rx = self.extra_gen_tx.subscribe();
            let gen_tx = self.extra_gen_tx.clone();
            let extra_priority = priority;
            let repo_candidates = Arc::new(repo_candidates);
            let handle = tokio::spawn(async move {
                let _extra_guard = tokio::select! {
                    guard = extra_read.lock() => guard,
                    _ = gen_rx.changed() => return,
                };
                if *gen_rx.borrow() != extra_gen {
                    return;
                }
                // Fetch and apply in priority order (peak memory: one source)
                // so a higher-priority removal lets the next source take over
                // within the same sync, cancelling immediately when sources change.
                for url in extra_urls {
                    if *gen_rx.borrow() != extra_gen {
                        return;
                    }
                    let single = [url.clone()];
                    let fetched = tokio::select! {
                        res = tokio::time::timeout(
                            timeout_dur,
                            fetch_plugin_index_files(&single, &url, fetch.clone(), desk.clone(), None),
                        ) => match res {
                            Ok(r) => r,
                            Err(_) => {
                                tracing::warn!("plugin catalog {url}: timed out after {timeout_dur:?}");
                                Err(())
                            }
                        },
                        _ = gen_rx.changed() => return,
                    };
                    if fetched.is_err() {
                        continue;
                    }
                    let desk_apply = desk.clone();
                    let prio = extra_priority.clone();
                    let allowed_check = allowed_arc.clone();
                    let gen_check = gen_tx.clone();
                    let candidates = repo_candidates.clone();
                    if let Err(e) = tokio::task::spawn_blocking(move || {
                        let removed = desk_apply.apply_repo_if(&url, &fetched, &prio, || {
                            *gen_check.borrow() == extra_gen && allowed_check.read_locked().contains(&url)
                        });
                        if !removed.is_empty() {
                            let mut restore = Vec::new();
                            for id in removed {
                                if let Some(entries) = candidates.get(&id) {
                                    for (r, b) in entries {
                                        restore.push((id.clone(), r.clone(), b.clone()));
                                    }
                                }
                            }
                            desk_apply.restore_candidates_if(&restore, &prio, || {
                                *gen_check.borrow() == extra_gen && allowed_check.read_locked().contains(&url)
                            });
                        }
                    })
                    .await
                    {
                        tracing::warn!("desk app catalog: {e}");
                    }
                }
            });
            #[cfg(test)]
            {
                *self.extra_task.lock().await = Some(handle);
            }
            #[cfg(not(test))]
            drop(handle);
        }
        true
    }
}

struct BudgetState {
    remaining: usize,
    active: usize,
}

struct CatalogBudget {
    total: usize,
    state: std::sync::Mutex<BudgetState>,
    notify: tokio::sync::Notify,
}

impl CatalogBudget {
    fn new(total: usize) -> Self {
        Self {
            total,
            state: std::sync::Mutex::new(BudgetState { remaining: total, active: 0 }),
            notify: tokio::sync::Notify::new(),
        }
    }

    async fn reserve_exact(self: &Arc<Self>, bytes: usize) -> Option<BudgetReservation> {
        if bytes > self.total {
            return None;
        }
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            {
                let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
                if state.remaining >= bytes {
                    state.remaining -= bytes;
                    state.active += 1;
                    return Some(BudgetReservation {
                        budget: self.clone(),
                        reserved: bytes,
                        active: true,
                    });
                }
                if state.active == 0 {
                    return None;
                }
                notified.as_mut().enable();
            }
            notified.await;
        }
    }

    async fn reserve_for_download(self: &Arc<Self>, max_pkg: usize) -> Option<BudgetReservation> {
        loop {
            let notified = self.notify.notified();
            tokio::pin!(notified);
            {
                let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
                if state.remaining >= max_pkg || state.active == 0 {
                    let take = max_pkg.min(state.remaining);
                    if take == 0 {
                        return None;
                    }
                    state.remaining -= take;
                    state.active += 1;
                    return Some(BudgetReservation {
                        budget: self.clone(),
                        reserved: take,
                        active: true,
                    });
                }
                notified.as_mut().enable();
            }
            notified.await;
        }
    }
}

struct BudgetReservation {
    budget: Arc<CatalogBudget>,
    reserved: usize,
    active: bool,
}

impl BudgetReservation {
    fn amount(&self) -> usize {
        self.reserved
    }

    /// Refunds unused bytes and marks the active download complete so queued
    /// tasks do not wait on stream ordering buffers.
    fn shrink_to(&mut self, used: usize) {
        let keep = used.min(self.reserved);
        let refund = self.reserved - keep;
        self.reserved = keep;
        let mut wake = false;
        {
            let mut state = self.budget.state.lock().unwrap_or_else(|e| e.into_inner());
            if refund > 0 {
                state.remaining = state.remaining.saturating_add(refund);
                wake = true;
            }
            if self.active {
                state.active = state.active.saturating_sub(1);
                self.active = false;
                wake = true;
            }
        }
        if wake {
            self.budget.notify.notify_waiters();
        }
    }

    fn commit(mut self) {
        self.reserved = 0;
        if self.active {
            let mut state = self.budget.state.lock().unwrap_or_else(|e| e.into_inner());
            state.active = state.active.saturating_sub(1);
            self.active = false;
            drop(state);
            self.budget.notify.notify_waiters();
        }
    }
}

impl Drop for BudgetReservation {
    fn drop(&mut self) {
        let mut wake = false;
        {
            let mut state = self.budget.state.lock().unwrap_or_else(|e| e.into_inner());
            if self.reserved > 0 {
                state.remaining = state.remaining.saturating_add(self.reserved);
                self.reserved = 0;
                wake = true;
            }
            if self.active {
                state.active = state.active.saturating_sub(1);
                self.active = false;
                wake = true;
            }
        }
        if wake {
            self.budget.notify.notify_waiters();
        }
    }
}

enum FetchOutcome {
    Accepted(String, Vec<u8>, BudgetReservation),
    BudgetExhausted,
    Skipped,
}

fn accept_cached_fallback(
    desk: &crate::apps::catalog::DeskCatalog,
    id: &str,
    primary_repo: &str,
    mut reservation: BudgetReservation,
) -> FetchOutcome {
    let Some(bytes) = desk.cached_bytes_from_repo(id, primary_repo) else {
        return FetchOutcome::Skipped;
    };
    if bytes.len() > reservation.amount() {
        tracing::warn!("plugin catalog {id}: cached fallback exceeds remaining budget");
        return FetchOutcome::BudgetExhausted;
    }
    reservation.shrink_to(bytes.len());
    FetchOutcome::Accepted(format!("desk/{id}.fsba"), bytes, reservation)
}

/// Fetches the static plugin `index.json` catalog across [urls] in order,
/// reusing already-cached `.fsba` bytes whenever `sha256` matches, validating
/// newly downloaded packages with `read_package` before accepting them, and
/// bounding total retained bytes. The official index's withdrawn packages go
/// to [revocations]; another source's say nothing.
async fn fetch_plugin_index_files(
    urls: &[String],
    primary_repo: &str,
    fetch: Arc<dyn Fetch>,
    desk: Arc<crate::apps::catalog::DeskCatalog>,
    revocations: Option<&std::sync::Mutex<Vec<String>>>,
) -> Result<Vec<(String, Vec<u8>)>, ()> {
    fetch_plugin_index_files_with_budget(
        urls,
        primary_repo,
        fetch,
        desk,
        crate::apps::catalog::MAX_PLUGIN_CATALOG_TOTAL_BYTES,
        crate::apps::catalog::MAX_PLUGIN_PACKAGE_BYTES,
        revocations,
    )
    .await
}

async fn fetch_plugin_index_files_with_budget(
    urls: &[String],
    primary_repo: &str,
    fetch: Arc<dyn Fetch>,
    desk: Arc<crate::apps::catalog::DeskCatalog>,
    total_budget: usize,
    max_package_bytes: usize,
    revocations: Option<&std::sync::Mutex<Vec<String>>>,
) -> Result<Vec<(String, Vec<u8>)>, ()> {
    let mut parsed_entries = None;
    for url in urls {
        let Ok(base) = url::Url::parse(url) else { continue };
        match fetch.get(url, crate::apps::catalog::MAX_PLUGIN_INDEX_BYTES).await {
            Ok(bytes) => {
                // Whether or not its entries can be read: a later format of those
                // must not keep a withdrawal from this agent.
                if let Some(revocations) = revocations
                    && let Some(raw) = crate::apps::catalog::revocations_in(&bytes)
                {
                    revocations.locked().push(raw);
                }
                match crate::apps::catalog::parse_plugin_index(&bytes, &base) {
                    Ok(entries) => {
                        parsed_entries = Some(entries);
                        break;
                    }
                    Err(e) => tracing::debug!("plugin catalog {url}: {e}"),
                }
            }
            Err(e) => tracing::debug!("plugin catalog {url}: {e}"),
        }
    }
    let entries = parsed_entries.ok_or(())?;
    let primary_repo = primary_repo.to_string();
    let budget = Arc::new(CatalogBudget::new(total_budget));
    let mut stream = futures::stream::iter(entries)
        .map(|entry| {
            let fetch = fetch.clone();
            let desk = desk.clone();
            let primary_repo = primary_repo.clone();
            let budget = budget.clone();
            async move {
                let cached = if let Some(expected_b3) = entry.blake3.as_deref() {
                    desk.cached_bytes_if_blake3(&entry.id, expected_b3).filter(|bytes| {
                        entry
                            .sha256
                            .as_deref()
                            .is_none_or(|expected_sha| crate::apps::catalog::verify_sha256(bytes, expected_sha))
                    })
                } else if let Some(expected_sha) = entry.sha256.as_deref() {
                    // TODO(#2369): remove legacy sha256 cache lookup once catalogs drop sha256.
                    desk.cached_bytes_if_sha(&entry.id, expected_sha)
                } else {
                    None
                };
                if let Some(cached) = cached {
                    return match budget.reserve_exact(cached.len()).await {
                        Some(mut reservation) => {
                            reservation.shrink_to(cached.len());
                            FetchOutcome::Accepted(
                                format!("desk/{}.fsba", entry.id),
                                cached,
                                reservation,
                            )
                        }
                        None => {
                            tracing::warn!(
                                "plugin catalog {}: cached package exceeds remaining budget",
                                entry.id
                            );
                            FetchOutcome::BudgetExhausted
                        }
                    };
                }
                let Some(mut reservation) = budget.reserve_for_download(max_package_bytes).await else {
                    tracing::warn!("plugin catalog {}: catalog budget exhausted", entry.id);
                    return FetchOutcome::BudgetExhausted;
                };
                let max_download = reservation.amount();
                let downloaded = match fetch.get_checked(&entry.download_url, max_download).await {
                    Ok(bytes) => bytes,
                    Err(FetchError::TooLarge) => {
                        tracing::warn!(
                            "plugin catalog {}: download exceeded size budget ({max_download} bytes)",
                            entry.id
                        );
                        return FetchOutcome::BudgetExhausted;
                    }
                    Err(FetchError::Other(e)) => {
                        tracing::warn!("plugin catalog {}: download failed ({e})", entry.id);
                        return accept_cached_fallback(&desk, &entry.id, &primary_repo, reservation);
                    }
                };
                if let Some(expected) = entry.blake3.as_deref()
                    && !crate::apps::catalog::verify_blake3(&downloaded, expected)
                {
                    tracing::warn!("plugin catalog {}: blake3 mismatch from {}", entry.id, entry.download_url);
                    return accept_cached_fallback(&desk, &entry.id, &primary_repo, reservation);
                }
                // TODO(#2369): remove legacy sha256 verification once catalogs drop sha256.
                if let Some(expected) = entry.sha256.as_deref()
                    && !crate::apps::catalog::verify_sha256(&downloaded, expected)
                {
                    tracing::warn!("plugin catalog {}: sha256 mismatch from {}", entry.id, entry.download_url);
                    return accept_cached_fallback(&desk, &entry.id, &primary_repo, reservation);
                }
                let expected_id = entry.id.clone();
                let expected_signer = entry.signed_by.clone();
                let validated = tokio::task::spawn_blocking(move || {
                    let pkg = crate::api::apps::read_package(&downloaded).map_err(|e| e.error.to_string())?;
                    if pkg.manifest.id() != expected_id {
                        return Err(format!("id mismatch ({})", pkg.manifest.id()));
                    }
                    if let Some(signer) = expected_signer.as_deref()
                        && pkg.signed_by != Some(signer)
                    {
                        return Err(format!("signer mismatch (expected {signer})"));
                    }
                    Ok(downloaded)
                })
                .await;
                match validated {
                    Ok(Ok(bytes)) => {
                        reservation.shrink_to(bytes.len());
                        FetchOutcome::Accepted(
                            format!("desk/{}.fsba", entry.id),
                            bytes,
                            reservation,
                        )
                    }
                    Ok(Err(reason)) => {
                        tracing::warn!("plugin catalog {}: invalid package ({reason})", entry.id);
                        accept_cached_fallback(&desk, &entry.id, &primary_repo, reservation)
                    }
                    Err(e) => {
                        tracing::warn!("plugin catalog {}: validation task failed ({e})", entry.id);
                        accept_cached_fallback(&desk, &entry.id, &primary_repo, reservation)
                    }
                }
            }
        })
        .buffered(4);

    let mut files = Vec::new();
    let mut total_bytes: usize = 0;
    while let Some(item) = stream.next().await {
        match item {
            FetchOutcome::Accepted(path, bytes, reservation) => {
                if total_bytes.saturating_add(bytes.len()) > total_budget {
                    tracing::warn!("plugin catalog: total package size exceeded budget; stopping at {path}");
                    continue;
                }
                total_bytes += bytes.len();
                reservation.commit();
                files.push((path, bytes));
            }
            FetchOutcome::BudgetExhausted | FetchOutcome::Skipped => {}
        }
    }
    Ok(files)
}

/// The app folders of a repository's tree (`apps/<id>/<file>`), each checked
/// whole; one that is wrong is left out and said so.
fn apps_in<'a>(files: impl IntoIterator<Item = (&'a String, &'a Vec<u8>)>) -> BTreeMap<String, Package> {
    let mut folders: BTreeMap<&str, BTreeMap<String, Vec<u8>>> = BTreeMap::new();
    for (path, bytes) in files {
        let mut parts = path.split('/');
        if let (Some("apps"), Some(folder), Some(name), None) = (parts.next(), parts.next(), parts.next(), parts.next()) {
            folders.entry(folder).or_default().insert(name.to_string(), bytes.clone());
        }
    }
    let mut out = BTreeMap::new();
    for (folder, files) in folders {
        match Package::read(&files) {
            Ok(p) if p.manifest.id == folder => {
                out.insert(folder.to_string(), p);
            }
            Ok(p) => tracing::warn!("app catalog: apps/{folder} names {}", p.manifest.id),
            Err(problems) => tracing::warn!("app catalog: apps/{folder}: {problems:?}"),
        }
    }
    out
}

/// [package], or the shipped one where they are the same, as most are: the
/// store and the agent are built from one tree.
fn shared(package: Package) -> Arc<Package> {
    builtin::packages()
        .iter()
        .find(|p| p.manifest_text == package.manifest_text && p.files == package.files)
        .map_or_else(|| Arc::new(package), Arc::clone)
}

fn read_cache(cache: &Path) -> BTreeMap<String, Entry> {
    let mut out = BTreeMap::new();
    let Ok(dirs) = std::fs::read_dir(cache) else { return out };
    for dir in dirs.flatten() {
        let Ok(ft) = dir.file_type() else {
            continue;
        };
        if !ft.is_dir() {
            continue;
        }
        let path = dir.path();
        let repo = std::fs::read_to_string(path.with_extension(SOURCE_FILE)).ok().map(|s| s.trim().to_string());
        match Package::read_dir(&path) {
            Ok(p) => {
                out.insert(p.manifest.id.clone(), Entry { package: shared(p), source: Source::Store, repo });
            }
            Err(problems) => tracing::warn!("app catalog: {}: {problems:?}", path.display()),
        }
    }
    out
}

/// [entries] into [cache]: each app's folder replaced whole, the folders of
/// apps no longer offered removed.
fn write_cache(cache: &Path, entries: &BTreeMap<String, Entry>) -> std::io::Result<()> {
    std::fs::create_dir_all(cache)?;
    for (id, entry) in entries {
        let staged = cache.join(format!(".{id}.part"));
        let _ = std::fs::remove_dir_all(&staged);
        std::fs::create_dir_all(&staged)?;
        std::fs::write(staged.join("manifest.toml"), &entry.package.manifest_text)?;
        for (name, text) in &entry.package.files {
            std::fs::write(staged.join(name), text)?;
        }
        let dir = cache.join(id);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::rename(&staged, &dir)?;
        std::fs::write(dir.with_extension(SOURCE_FILE), entry.repo.as_deref().unwrap_or_default())?;
    }
    for dir in std::fs::read_dir(cache)?.flatten() {
        let name = dir.file_name().to_string_lossy().into_owned();
        let id = name.strip_suffix(&format!(".{SOURCE_FILE}")).unwrap_or(&name);
        if !entries.contains_key(id) {
            let path = dir.path();
            let is_real_dir = dir.file_type().is_ok_and(|ft| ft.is_dir());
            let _ = if is_real_dir { std::fs::remove_dir_all(&path) } else { std::fs::remove_file(&path) };
        }
    }
    Ok(())
}

fn read_local(dir: &Path) -> BTreeMap<String, Arc<Package>> {
    let mut out = BTreeMap::new();
    let Ok(entries) = std::fs::read_dir(dir) else {
        tracing::warn!("local apps: {} cannot be read", dir.display());
        return out;
    };
    for entry in entries.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if !ft.is_dir() {
            continue;
        }
        let path = entry.path();
        match Package::read_dir(&path) {
            Ok(p) => {
                tracing::info!("local app {} from {}", p.manifest.id, path.display());
                out.insert(p.manifest.id.clone(), Arc::new(p));
            }
            Err(problems) => tracing::warn!("local app {}: {problems:?}", path.display()),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::sync::Mutex;
    use std::sync::atomic::{AtomicUsize, Ordering};

    use sha2::{Digest, Sha256};

    use super::*;

    struct MapFetch {
        responses: Mutex<HashMap<String, Vec<u8>>>,
        pkg_hits: AtomicUsize,
    }

    impl Fetch for MapFetch {
        fn get<'a>(&'a self, url: &'a str, _max: usize) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, String>> + Send + 'a>> {
            let res = self.responses.lock().unwrap().get(url).cloned().ok_or_else(|| format!("404 {url}"));
            if url.ends_with(".fsba") {
                self.pkg_hits.fetch_add(1, Ordering::Relaxed);
            }
            Box::pin(async move { res })
        }
    }

    #[tokio::test]
    async fn plugin_index_sync_falls_back_caches_by_sha256_and_rejects_tampering() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg_bytes = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.cleanup.fsba"),
        )
        .unwrap();
        let pkg_sha = hex::encode(Sha256::digest(&pkg_bytes));

        let primary = "https://cdn.example/plugins/index.json";
        let fallback = "https://fallback.example/plugins/index.json";
        let pkg_url = "https://fallback.example/plugins/serverbox.cleanup-1.0.0.fsba";
        let index_json = serde_json::json!({
            "schema": 1,
            "plugins": [{
                "id": "serverbox.cleanup",
                "version": "1.0.0",
                "url": "serverbox.cleanup-1.0.0.fsba",
                "sha256": pkg_sha,
            }]
        })
        .to_string()
        .into_bytes();

        let mut map = HashMap::new();
        map.insert("https://repos.example/repos.toml".to_string(), b"schema = 1\nname = \"test\"\n".to_vec());
        map.insert(fallback.to_string(), index_json.clone());
        map.insert(pkg_url.to_string(), pkg_bytes.clone());
        let fetch = Arc::new(MapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });

        let catalog = Catalog::new(tmp.path().join(".catalog"), None);
        catalog.set_source("https://repos.example/repos.toml", fetch.clone());
        catalog.set_plugin_catalog_urls(vec![primary.to_string(), fallback.to_string()]);

        // First refresh: primary 404s, fallback succeeds, package downloaded once.
        assert!(catalog.refresh(true).await);
        assert_eq!(fetch.pkg_hits.load(Ordering::Relaxed), 1);
        let offered = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(offered.source, crate::apps::catalog::Source::Store);
        assert_eq!(offered.package.signed_by, Some("serverbox-plugin-mldsa87-2026"));

        // Second refresh with same SHA-256: zero package re-downloads.
        assert!(catalog.refresh(true).await);
        assert_eq!(fetch.pkg_hits.load(Ordering::Relaxed), 1);

        // Tampered bytes for a new SHA-256 are rejected and cached store package stays.
        let bad_sha = "f".repeat(64);
        let bad_index = serde_json::json!({
            "schema": 1,
            "plugins": [{
                "id": "serverbox.cleanup",
                "version": "9.9.9",
                "url": "serverbox.cleanup-9.9.9.fsba",
                "sha256": bad_sha,
            }]
        })
        .to_string()
        .into_bytes();
        {
            let mut m = fetch.responses.lock().unwrap();
            m.insert(fallback.to_string(), bad_index);
            m.insert("https://fallback.example/plugins/serverbox.cleanup-9.9.9.fsba".to_string(), b"tampered".to_vec());
        }
        assert!(catalog.refresh(true).await);
        let kept = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(kept.source, crate::apps::catalog::Source::Store);
        assert_eq!(kept.package.sha256, pkg_sha);

        // Invalid package bytes WITH matching SHA-256 are also rejected and
        // must retain the cached Store package instead of evicting it.
        let corrupt = b"not a gzip archive".to_vec();
        let corrupt_sha = hex::encode(Sha256::digest(&corrupt));
        let corrupt_index = serde_json::json!({
            "schema": 1,
            "plugins": [{
                "id": "serverbox.cleanup",
                "version": "9.9.9",
                "url": "serverbox.cleanup-corrupt.fsba",
                "sha256": corrupt_sha,
            }]
        })
        .to_string()
        .into_bytes();
        {
            let mut m = fetch.responses.lock().unwrap();
            m.insert(fallback.to_string(), corrupt_index);
            m.insert("https://fallback.example/plugins/serverbox.cleanup-corrupt.fsba".to_string(), corrupt);
        }
        assert!(catalog.refresh(true).await);
        let kept_after_corrupt = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(kept_after_corrupt.source, crate::apps::catalog::Source::Store);
        assert_eq!(kept_after_corrupt.package.sha256, pkg_sha);
    }

    #[tokio::test]
    async fn plugin_index_sync_caches_and_verifies_by_blake3() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg_bytes = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.cleanup.fsba"),
        )
        .unwrap();
        let pkg_b3 = blake3::hash(&pkg_bytes).to_hex().to_string();

        let index_url = "https://cdn.example/plugins/index.json";
        let pkg_url = "https://cdn.example/plugins/serverbox.cleanup-1.0.0.fsba";
        let index_json = serde_json::json!({
            "schema": 1,
            "plugins": [{
                "id": "serverbox.cleanup",
                "version": "1.0.0",
                "url": "serverbox.cleanup-1.0.0.fsba",
                "blake3": pkg_b3,
            }]
        })
        .to_string()
        .into_bytes();

        let mut map = HashMap::new();
        map.insert("https://repos.example/repos.toml".to_string(), b"schema = 1\nname = \"test\"\n".to_vec());
        map.insert(index_url.to_string(), index_json);
        map.insert(pkg_url.to_string(), pkg_bytes);
        let fetch = Arc::new(MapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });

        let catalog = Catalog::new(tmp.path().join(".catalog"), None);
        catalog.set_source("https://repos.example/repos.toml", fetch.clone());
        catalog.set_plugin_catalog_urls(vec![index_url.to_string()]);

        assert!(catalog.refresh(true).await);
        assert_eq!(fetch.pkg_hits.load(Ordering::Relaxed), 1);

        // Second refresh with same BLAKE3 hits local cache without re-downloading.
        assert!(catalog.refresh(true).await);
        assert_eq!(fetch.pkg_hits.load(Ordering::Relaxed), 1);

        // Tampered bytes with mismatched BLAKE3 are rejected while keeping cached package.
        let bad_index = serde_json::json!({
            "schema": 1,
            "plugins": [{
                "id": "serverbox.cleanup",
                "version": "9.9.9",
                "url": "serverbox.cleanup-9.9.9.fsba",
                "blake3": "f".repeat(64),
            }]
        })
        .to_string()
        .into_bytes();
        {
            let mut m = fetch.responses.lock().unwrap();
            m.insert(index_url.to_string(), bad_index);
            m.insert("https://cdn.example/plugins/serverbox.cleanup-9.9.9.fsba".to_string(), b"tampered".to_vec());
        }
        assert!(catalog.refresh(true).await);
        let kept = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(kept.source, crate::apps::catalog::Source::Store);
        assert!(crate::apps::catalog::verify_blake3(&kept.bytes, &pkg_b3));
    }

    struct CheckedMapFetch {
        responses: Mutex<HashMap<String, Vec<u8>>>,
        pkg_hits: AtomicUsize,
    }

    impl Fetch for CheckedMapFetch {
        fn get<'a>(&'a self, url: &'a str, max: usize) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, String>> + Send + 'a>> {
            Box::pin(async move { self.get_checked(url, max).await.map_err(|e| e.to_string()) })
        }

        fn get_checked<'a>(&'a self, url: &'a str, max: usize) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, FetchError>> + Send + 'a>> {
            let res = match self.responses.lock().unwrap().get(url).cloned() {
                Some(bytes) if bytes.len() > max => Err(FetchError::TooLarge),
                Some(bytes) => Ok(bytes),
                None => Err(FetchError::Other(format!("404 {url}"))),
            };
            if url.ends_with(".fsba") {
                self.pkg_hits.fetch_add(1, Ordering::Relaxed);
            }
            Box::pin(async move { res })
        }
    }

    #[tokio::test]
    async fn plugin_index_budget_checks_cache_and_skips_stale_fallback_on_too_large() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg_bytes = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.cleanup.fsba"),
        )
        .unwrap();
        let pkg_sha = hex::encode(Sha256::digest(&pkg_bytes));
        let repo_addr = "https://repos.example/repos.toml";
        let index_url = "https://cdn.example/plugins/index.json";
        let pkg_url = "https://cdn.example/plugins/serverbox.cleanup.fsba";

        let desk = Arc::new(crate::apps::catalog::DeskCatalog::new(tmp.path().join(".desk-catalog")));
        desk.replace(&[(repo_addr.to_string(), Ok(vec![("desk/serverbox.cleanup.fsba".to_string(), pkg_bytes.clone())]))]);

        // Cache hit larger than remaining budget must be rejected rather than accepted.
        let hit_index = serde_json::json!({
            "schema": 1,
            "plugins": [{ "id": "serverbox.cleanup", "version": "1.0.0", "url": pkg_url, "sha256": pkg_sha }]
        })
        .to_string()
        .into_bytes();
        let mut map = HashMap::new();
        map.insert(index_url.to_string(), hit_index);
        let fetch = Arc::new(CheckedMapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });
        let out = fetch_plugin_index_files_with_budget(
            &[index_url.to_string()],
            repo_addr,
            fetch.clone(),
            desk.clone(),
            pkg_bytes.len().saturating_sub(1),
            pkg_bytes.len(),
            None,
        )
        .await
        .unwrap();
        assert!(out.is_empty());
        assert_eq!(fetch.pkg_hits.load(Ordering::Relaxed), 0);

        // FetchError::TooLarge (budget exhaustion) must not fall back to stale cache.
        let miss_index = serde_json::json!({
            "schema": 1,
            "plugins": [{ "id": "serverbox.cleanup", "version": "2.0.0", "url": pkg_url, "sha256": "a".repeat(64) }]
        })
        .to_string()
        .into_bytes();
        {
            let mut m = fetch.responses.lock().unwrap();
            m.insert(index_url.to_string(), miss_index.clone());
            m.insert(pkg_url.to_string(), vec![0u8; pkg_bytes.len() + 10]);
        }
        let out_too_large = fetch_plugin_index_files_with_budget(
            &[index_url.to_string()],
            repo_addr,
            fetch.clone(),
            desk.clone(),
            pkg_bytes.len(),
            pkg_bytes.len(),
            None,
        )
        .await
        .unwrap();
        assert!(out_too_large.is_empty());

        // Network failure (FetchError::Other) still falls back to cached package when it fits.
        fetch.responses.lock().unwrap().remove(pkg_url);
        let out_fallback = fetch_plugin_index_files_with_budget(
            &[index_url.to_string()],
            repo_addr,
            fetch,
            desk,
            pkg_bytes.len(),
            pkg_bytes.len(),
            None,
        )
        .await
        .unwrap();
        assert_eq!(out_fallback.len(), 1);
        assert_eq!(out_fallback[0].1.len(), pkg_bytes.len());
    }

    #[tokio::test]
    async fn extra_plugin_catalog_sources_fetch_independently_without_shadowing_official() {
        let tmp = tempfile::tempdir().unwrap();
        let official_pkg = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.cleanup.fsba"),
        )
        .unwrap();
        let other_pkg = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.kernel.fsba"),
        )
        .unwrap();
        let official_sha = hex::encode(Sha256::digest(&official_pkg));
        let other_sha = hex::encode(Sha256::digest(&other_pkg));

        let official_url = "https://official.example/plugins/index.json";
        let third_url = "https://third.example/index.json";
        let broken_url = "https://broken.example/index.json";

        let mut map = HashMap::new();
        map.insert("https://repos.example/repos.toml".to_string(), b"schema = 1\nname = \"test\"\n".to_vec());
        map.insert(
            official_url.to_string(),
            serde_json::json!({
                "plugins": [{
                    "id": "serverbox.cleanup",
                    "version": "1.0.0",
                    "url": "serverbox.cleanup.fsba",
                    "sha256": official_sha,
                }]
            })
            .to_string()
            .into_bytes(),
        );
        map.insert("https://official.example/plugins/serverbox.cleanup.fsba".to_string(), official_pkg);
        map.insert(
            third_url.to_string(),
            serde_json::json!({
                "plugins": [
                    {
                        "id": "serverbox.cleanup",
                        "version": "9.9.9",
                        "url": "serverbox.cleanup.fsba",
                        "sha256": official_sha,
                    },
                    {
                        "id": "serverbox.kernel",
                        "version": "1.2.3",
                        "url": "serverbox.kernel.fsba",
                        "sha256": other_sha,
                    }
                ]
            })
            .to_string()
            .into_bytes(),
        );
        let expected_kernel_ver = crate::api::apps::read_package(&other_pkg).unwrap().manifest.version;
        map.insert("https://third.example/serverbox.cleanup.fsba".to_string(), other_pkg.clone());
        map.insert("https://third.example/serverbox.kernel.fsba".to_string(), other_pkg);

        let fetch = Arc::new(MapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });
        let catalog = Catalog::new(tmp.path().join(".catalog"), None);
        catalog.set_source("https://repos.example/repos.toml", fetch);
        catalog.set_plugin_catalog_urls(vec![official_url.to_string()]);
        catalog.set_extra_plugin_catalog_urls(vec![third_url.to_string(), broken_url.to_string()]);

        assert!(catalog.refresh(true).await);
        catalog.wait_extra_sync().await;
        // Official entry keeps ownership of `serverbox.cleanup` even when third-party lists a newer version.
        let cleanup = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(cleanup.repo.as_deref(), Some(official_url));
        // Third-party entry is still offered alongside official catalog despite `broken_url` failing.
        let kernel = catalog.desk.get("serverbox.kernel").unwrap();
        assert_eq!(kernel.repo.as_deref(), Some(third_url));
        assert_eq!(kernel.package.manifest.version, expected_kernel_ver);

        // Removing the third-party source prunes its cached packages and shrinks
        // `last_extra_plugin_catalog_urls` atomically.
        catalog.set_extra_plugin_catalog_urls(Vec::new());
        assert!(catalog.refresh(true).await);
        assert!(catalog.desk.get("serverbox.kernel").is_none_or(|o| o.source == crate::apps::catalog::Source::Bundled));
        assert!(catalog.last_extra_plugin_catalog_urls().is_empty());
    }

    #[tokio::test]
    async fn a_withdrawal_is_read_from_an_index_whose_entries_are_not() {
        let (broken, mirror) = ("https://a.example/index.json", "https://b.example/index.json");
        let with = |plugins: serde_json::Value, list: &str| {
            serde_json::json!({ "plugins": plugins, "revocations": { "list": list, "key": "k", "signature": "s" } }).to_string().into_bytes()
        };
        // Entries of a later format, which this agent cannot read.
        let responses = HashMap::from([
            (broken.to_string(), with(serde_json::json!([{ "v2": true }]), "newer")),
            (mirror.to_string(), with(serde_json::json!([]), "older")),
        ]);
        let fetch = Arc::new(MapFetch { responses: Mutex::new(responses), pkg_hits: AtomicUsize::new(0) });
        let read = Mutex::default();
        let tmp = tempfile::tempdir().unwrap();
        let desk = Arc::new(crate::apps::catalog::DeskCatalog::new(tmp.path().join("desk")));
        let urls = [broken.to_string(), mirror.to_string()];
        assert_eq!(fetch_plugin_index_files(&urls, broken, fetch, desk, Some(&read)).await, Ok(vec![]));
        let read = read.into_inner().unwrap();
        // Both kept: which is newer is told once their signatures are checked.
        assert_eq!(read.len(), 2);
        assert!(read[0].contains("newer") && read[1].contains("older"), "{read:?}");
    }

    #[tokio::test]
    async fn extra_source_removal_lets_next_source_take_over() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.kernel.fsba"),
        )
        .unwrap();
        let sha = hex::encode(Sha256::digest(&pkg));
        let extra1 = "https://extra1.example/index.json";
        let extra2 = "https://extra2.example/index.json";
        let idx = serde_json::json!({
            "plugins": [{
                "id": "serverbox.kernel",
                "version": "1.3.0",
                "url": "serverbox.kernel.fsba",
                "sha256": sha,
            }]
        })
        .to_string()
        .into_bytes();

        let mut map = HashMap::new();
        map.insert("https://repos.example/repos.toml".to_string(), b"schema = 1\nname = \"test\"\n".to_vec());
        map.insert(extra1.to_string(), idx.clone());
        map.insert("https://extra1.example/serverbox.kernel.fsba".to_string(), pkg.clone());
        map.insert(extra2.to_string(), idx);
        map.insert("https://extra2.example/serverbox.kernel.fsba".to_string(), pkg);

        let fetch = Arc::new(MapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });
        let catalog = Catalog::new(tmp.path().join(".catalog"), None);
        catalog.set_source("https://repos.example/repos.toml", fetch.clone());
        catalog.set_plugin_catalog_urls(Vec::new());
        catalog.set_extra_plugin_catalog_urls(vec![extra1.to_string(), extra2.to_string()]);

        assert!(catalog.refresh(true).await);
        catalog.wait_extra_sync().await;
        assert_eq!(catalog.desk.get("serverbox.kernel").unwrap().repo.as_deref(), Some(extra1));

        // When `extra1` drops `serverbox.kernel`, `extra2` takes over in the same sync.
        fetch.responses.lock().unwrap().insert(extra1.to_string(), br#"{"plugins":[]}"#.to_vec());
        assert!(catalog.refresh(true).await);
        catalog.wait_extra_sync().await;
        assert_eq!(catalog.desk.get("serverbox.kernel").unwrap().repo.as_deref(), Some(extra2));
    }

    #[tokio::test]
    async fn repo_package_reappears_in_same_sync_when_extra_source_drops_it() {
        let tmp = tempfile::tempdir().unwrap();
        let pkg = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.kernel.fsba"),
        )
        .unwrap();
        let sha = hex::encode(Sha256::digest(&pkg));
        let repo_addr = "https://github.com/example/store";
        let repos_toml = format!("schema = 1\nname = \"test\"\n[[repo]]\nurl = \"{repo_addr}\"\n");
        let archive_url = repo::archive_url_of(repo_addr);

        let mut tar_buf = Vec::new();
        {
            let gz = flate2::write::GzEncoder::new(&mut tar_buf, flate2::Compression::fast());
            let mut tar = tar::Builder::new(gz);
            let mut header = tar::Header::new_gnu();
            header.set_size(pkg.len() as u64);
            header.set_mode(0o644);
            header.set_cksum();
            tar.append_data(&mut header, "repo-main/desk/serverbox.kernel.fsba", pkg.as_slice()).unwrap();
            tar.into_inner().unwrap().finish().unwrap();
        }

        let extra_url = "https://extra.example/index.json";
        let extra_idx = serde_json::json!({
            "plugins": [{
                "id": "serverbox.kernel",
                "version": "1.3.0",
                "url": "serverbox.kernel.fsba",
                "sha256": sha,
            }]
        })
        .to_string()
        .into_bytes();

        let mut map = HashMap::new();
        map.insert("https://repos.example/repos.toml".to_string(), repos_toml.into_bytes());
        map.insert(archive_url, tar_buf);
        map.insert(extra_url.to_string(), extra_idx);
        map.insert("https://extra.example/serverbox.kernel.fsba".to_string(), pkg);

        let fetch = Arc::new(MapFetch { responses: Mutex::new(map), pkg_hits: AtomicUsize::new(0) });
        let catalog = Catalog::new(tmp.path().join(".catalog"), None);
        catalog.set_source("https://repos.example/repos.toml", fetch.clone());
        catalog.set_plugin_catalog_urls(Vec::new());
        catalog.set_extra_plugin_catalog_urls(vec![extra_url.to_string()]);

        assert!(catalog.refresh(true).await);
        catalog.wait_extra_sync().await;
        assert_eq!(catalog.desk.get("serverbox.kernel").unwrap().repo.as_deref(), Some(extra_url));

        // Dropping `serverbox.kernel` from `extra_url` restores `repo_addr`'s copy in the same sync.
        fetch.responses.lock().unwrap().insert(extra_url.to_string(), br#"{"plugins":[]}"#.to_vec());
        assert!(catalog.refresh(true).await);
        catalog.wait_extra_sync().await;
        assert_eq!(catalog.desk.get("serverbox.kernel").unwrap().repo.as_deref(), Some(repo_addr));
    }

    #[tokio::test]
    async fn slow_extra_catalog_does_not_delay_official_updates_and_times_out() {
        struct SlowExtraFetch {
            responses: HashMap<String, Vec<u8>>,
            slow_url: String,
            entered: tokio::sync::watch::Sender<bool>,
        }

        impl Fetch for SlowExtraFetch {
            fn get<'a>(&'a self, url: &'a str, _max: usize) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Vec<u8>, String>> + Send + 'a>> {
                let res = self.responses.get(url).cloned().ok_or_else(|| format!("404 {url}"));
                let is_slow = url == self.slow_url;
                Box::pin(async move {
                    if is_slow {
                        self.entered.send_replace(true);
                        tokio::time::sleep(Duration::from_secs(10)).await;
                        return Err("slow".into());
                    }
                    res
                })
            }
        }

        let tmp = tempfile::tempdir().unwrap();
        let official_pkg = std::fs::read(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/desk/serverbox.cleanup.fsba"),
        )
        .unwrap();
        let official_sha = hex::encode(Sha256::digest(&official_pkg));
        let official_url = "https://official.example/plugins/index.json";
        let slow_url = "https://slow.example/index.json";

        let mut responses = HashMap::new();
        responses.insert("https://repos.example/repos.toml".to_string(), b"schema = 1\nname = \"test\"\n".to_vec());
        responses.insert(
            official_url.to_string(),
            serde_json::json!({
                "plugins": [{
                    "id": "serverbox.cleanup",
                    "version": "1.0.0",
                    "url": "serverbox.cleanup.fsba",
                    "sha256": official_sha,
                }]
            })
            .to_string()
            .into_bytes(),
        );
        responses.insert("https://official.example/plugins/serverbox.cleanup.fsba".to_string(), official_pkg);

        let (entered_tx, mut entered_rx) = tokio::sync::watch::channel(false);
        let fetch = Arc::new(SlowExtraFetch {
            responses,
            slow_url: slow_url.to_string(),
            entered: entered_tx,
        });
        let catalog = Arc::new(Catalog::new(tmp.path().join(".catalog"), None));
        catalog.set_source("https://repos.example/repos.toml", fetch.clone());
        catalog.set_plugin_catalog_urls(vec![official_url.to_string()]);
        catalog.set_extra_plugin_catalog_urls(vec![slow_url.to_string()]);
        catalog.set_extra_fetch_timeout(Duration::from_millis(80));

        // `refresh` returns promptly while the slow extra source runs in the background,
        // and a second concurrent `refresh` also completes without waiting for it.
        assert!(tokio::time::timeout(Duration::from_secs(2), catalog.refresh(true)).await.unwrap());
        tokio::time::timeout(Duration::from_secs(2), entered_rx.wait_for(|&v| v)).await.unwrap().unwrap();
        let cleanup = catalog.desk.get("serverbox.cleanup").unwrap();
        assert_eq!(cleanup.repo.as_deref(), Some(official_url));
        assert!(tokio::time::timeout(Duration::from_secs(2), catalog.refresh(true)).await.unwrap());
        // Background sync aborts/times out quickly rather than waiting 10s.
        tokio::time::timeout(Duration::from_secs(2), catalog.wait_extra_sync()).await.unwrap();
    }
}
