//! The busiest processes on Linux, out of `/proc/<pid>/stat` alone, compared
//! as the app compares the status script's (`sbm_parser::top_procs`).
//!
//! Not through `sysinfo`, which opens four files for each process at every
//! sample: that was most of what the agent cost the machine it watches.

use std::collections::HashSet;
use std::fs::File;
use std::io::Read;

use sbm_parser::top_procs::top_between;
use sbm_parser::types::{Memory, ProcSample, ProcTicks, TopProcess};

/// `PF_KTHREAD` of the `flags` field: a thread of the kernel's own.
const KERNEL_THREAD: u64 = 0x0020_0000;

/// How many samples pass over the known kernel threads before all are read
/// again: a pid may be a program's by then.
const KERNEL_RECHECK: u32 = 100;

pub struct State {
    page: u64,
    /// The first sample has nothing to take a difference from.
    prev: Option<ProcSample>,
    /// The kernel's threads as of the previous sample. They never count, and
    /// are most of what a small server lists.
    kernel: HashSet<u32>,
    /// Double-buffered scratch set swapped with `kernel` each sample to avoid
    /// reallocating and rehashing on every tick.
    kernel_prev: HashSet<u32>,
    /// Samples until they are read again.
    recheck: u32,
}

impl State {
    pub fn new() -> Self {
        // SAFETY: takes a constant and touches no memory of ours.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        Self {
            page: u64::try_from(page).ok().filter(|&p| p > 0).unwrap_or(4096),
            prev: None,
            kernel: HashSet::new(),
            kernel_prev: HashSet::new(),
            recheck: KERNEL_RECHECK,
        }
    }
}

pub fn sample(state: &mut State, mem: Option<&Memory>) -> Vec<TopProcess> {
    let cur = read(state);
    let top = state.prev.as_ref().map(|prev| top_between(prev, &cur, mem)).unwrap_or_default();
    state.prev = Some(cur);
    top
}

fn read(state: &mut State) -> ProcSample {
    let stat = std::fs::read_to_string("/proc/stat").unwrap_or_default();
    let (total_ticks, cores) = sbm_parser::top_procs::machine_ticks(&stat);
    std::mem::swap(&mut state.kernel, &mut state.kernel_prev);
    state.kernel.clear();
    state.recheck = state.recheck.checked_sub(1).unwrap_or_else(|| {
        state.kernel_prev.clear();
        KERNEL_RECHECK
    });
    let mut procs = Vec::new();
    // The kernel answers with the whole line at once, and the fields read are
    // in its first half.
    let mut buf = [0; 1024];
    for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
        let name = entry.file_name();
        let Some(pid) = name.to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
        if state.kernel_prev.contains(&pid) {
            state.kernel.insert(pid);
            continue;
        }
        // Gone since the directory was read, or hidden by `hidepid`.
        let Ok(read) = File::open(format!("/proc/{pid}/stat")).and_then(|mut f| f.read(&mut buf)) else { continue };
        match parse(pid, &String::from_utf8_lossy(&buf[..read]), state.page) {
            Some(Stat::Kernel) => {
                state.kernel.insert(pid);
            }
            Some(Stat::Program(ticks)) => procs.push(ticks),
            None => {}
        }
    }
    ProcSample { total_ticks, cores, procs }
}

/// What a `/proc/<pid>/stat` is of.
#[derive(Debug, PartialEq)]
enum Stat {
    /// A thread of the kernel's own.
    Kernel,
    Program(ProcTicks),
}

/// One `/proc/<pid>/stat`. The name is between the first `(` and the last
/// `)`: it may hold either.
fn parse(pid: u32, stat: &str, page: u64) -> Option<Stat> {
    let (_, rest) = stat.split_once('(')?;
    let (command, rest) = rest.rsplit_once(')')?;
    // proc_pid_stat(5) numbers the fields from 1, the name being 2: these are
    // the 9th, 14th, 15th and 24th.
    let mut fields = rest.split_ascii_whitespace();
    let mut skip = |n: usize| fields.nth(n)?.parse::<u64>().ok();
    let (flags, utime, stime, rss) = (skip(6)?, skip(4)?, skip(0)?, skip(8)?);
    if flags & KERNEL_THREAD != 0 {
        return Some(Stat::Kernel);
    }
    let command = command.trim();
    if command.is_empty() {
        return None;
    }
    Some(Stat::Program(ProcTicks {
        pid,
        command: command.to_string(),
        ticks: utime.saturating_add(stime),
        rss_bytes: rss.saturating_mul(page),
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_name_whatever_is_in_it() {
        let line = "812 (tmux: (1) x) S 1 812 812 0 -1 4194560 900 0 3 0 120 45 0 0 20 0 1 0 5000 8000000 700 \
                    18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0";
        let p = parse(812, line, 4096).unwrap();
        assert_eq!(
            p,
            Stat::Program(ProcTicks { pid: 812, command: "tmux: (1) x".into(), ticks: 165, rss_bytes: 700 * 4096 })
        );
        assert_eq!(parse(2, &line.replace("4194560", "2129984"), 4096), Some(Stat::Kernel));
        // A line cut short.
        assert!(parse(812, "812 (sh) S 1 812", 4096).is_none());
        assert!(parse(812, "", 4096).is_none());
    }

    /// A pid the kernel's thread left is a program's to take.
    #[test]
    fn a_kernel_threads_pid_is_read_again() {
        let own = std::process::id();
        let mut state = State::new();
        state.kernel.insert(own);
        let has_own = |state: &State| state.prev.as_ref().unwrap().procs.iter().any(|p| p.pid == own);
        sample(&mut state, None);
        assert!(!has_own(&state), "known, so not read");
        state.recheck = 0;
        sample(&mut state, None);
        assert!(has_own(&state));
        assert!(!state.kernel.contains(&own));
        // One that ended is forgotten at once.
        state.kernel.insert(u32::MAX);
        sample(&mut state, None);
        assert!(!state.kernel.contains(&u32::MAX));
    }

    /// Its ticks rather than its place among the busiest: the machine may have
    /// busier ones.
    #[test]
    fn a_process_that_spins_gains_ticks() {
        let mut state = State::new();
        assert!(sample(&mut state, None).is_empty(), "nothing to take a difference from");
        let mut child = std::process::Command::new("sh").args(["-c", "while :; do :; done"]).spawn().unwrap();
        let mut seen = Vec::new();
        let mut top = Vec::new();
        for _ in 0..100 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            top = sample(&mut state, None);
            let procs = &state.prev.as_ref().unwrap().procs;
            seen.extend(procs.iter().find(|p| p.pid == child.id()).cloned());
            if seen.last().is_some_and(|last| last.ticks > seen[0].ticks)
                && top.iter().any(|p| p.cpu_percent > 0.0)
            {
                break;
            }
        }
        let _ = child.kill();
        let _ = child.wait();
        let last = seen.last().expect("the process was read");
        assert!(last.ticks > seen[0].ticks, "{last:?}");
        assert!(last.rss_bytes > 0, "{last:?}");
        assert!(top.iter().any(|p| p.cpu_percent > 0.0), "{top:?}");
    }
}
