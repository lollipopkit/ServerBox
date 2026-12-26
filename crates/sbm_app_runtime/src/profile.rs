//! What a component used since it was loaded: calls, CPU time and memory, by
//! kind of entry point.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::clock::Clock;
use crate::runtime::ExportKind;

/// One kind of entry point's calls.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct EntryUsage {
    pub calls: u64,
    /// Those that ended without an answer of the plugin's, also a cancelled one.
    pub unanswered: u64,
    /// Time the guest itself ran, host calls and waiting left out.
    pub cpu_us: u64,
    pub max_cpu_us: u64,
    /// Time from the call to its end.
    pub wall_us: u64,
    pub max_wall_us: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Usage {
    /// Since when, as the time that went by.
    pub loaded_secs: u64,
    /// The most memory one instance held.
    pub peak_memory: u64,
    pub entries: BTreeMap<ExportKind, EntryUsage>,
}

impl Usage {
    /// All entry points together.
    pub fn total(&self) -> EntryUsage {
        self.entries.values().fold(EntryUsage::default(), |a, b| EntryUsage {
            calls: a.calls + b.calls,
            unanswered: a.unanswered + b.unanswered,
            cpu_us: a.cpu_us + b.cpu_us,
            max_cpu_us: a.max_cpu_us.max(b.max_cpu_us),
            wall_us: a.wall_us + b.wall_us,
            max_wall_us: a.max_wall_us.max(b.max_wall_us),
        })
    }
}

/// A component's counters.
pub(crate) struct Profile {
    since: Instant,
    peak_memory: Arc<AtomicUsize>,
    entries: Mutex<BTreeMap<ExportKind, EntryUsage>>,
}

impl Default for Profile {
    fn default() -> Self {
        Self { since: Instant::now(), peak_memory: Arc::default(), entries: Mutex::default() }
    }
}

impl Profile {
    /// For an instance's limiter to raise.
    pub fn peak_memory(&self) -> Arc<AtomicUsize> {
        self.peak_memory.clone()
    }

    /// Counts a call of [kind] once the answer is dropped, also when the caller
    /// goes away before it ends.
    pub fn call(&self, kind: ExportKind, clock: Arc<Mutex<Clock>>) -> Call<'_> {
        Call { profile: self, kind, clock, began: Instant::now(), answered: false }
    }

    pub fn usage(&self) -> Usage {
        Usage {
            loaded_secs: self.since.elapsed().as_secs(),
            peak_memory: self.peak_memory.load(Ordering::Relaxed) as u64,
            entries: self.entries.lock().unwrap_or_else(|e| e.into_inner()).clone(),
        }
    }
}

pub(crate) struct Call<'a> {
    profile: &'a Profile,
    kind: ExportKind,
    clock: Arc<Mutex<Clock>>,
    began: Instant,
    pub answered: bool,
}

impl Drop for Call<'_> {
    fn drop(&mut self) {
        let us = |d: Duration| u64::try_from(d.as_micros()).unwrap_or(u64::MAX);
        let cpu = us(self.clock.lock().unwrap_or_else(|e| e.into_inner()).guest());
        let wall = us(self.began.elapsed());
        let mut entries = self.profile.entries.lock().unwrap_or_else(|e| e.into_inner());
        let entry = entries.entry(self.kind).or_default();
        entry.calls += 1;
        entry.unanswered += u64::from(!self.answered);
        entry.cpu_us = entry.cpu_us.saturating_add(cpu);
        entry.max_cpu_us = entry.max_cpu_us.max(cpu);
        entry.wall_us = entry.wall_us.saturating_add(wall);
        entry.max_wall_us = entry.max_wall_us.max(wall);
    }
}
