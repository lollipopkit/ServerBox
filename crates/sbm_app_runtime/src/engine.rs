//! Shared Wasmtime engine with platform-appropriate execution backend
//! (Pulley bytecode interpreter on iOS, in the macOS app, on 32-bit targets,
//! and on pre-Android 10 `aarch64` devices; Cranelift native elsewhere) and
//! race-free disk-backed `.cwasm` caching.

use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, OnceLock};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use wasmtime::component::Component;
use wasmtime::{Config, Engine};

/// Epoch tick period used for cooperative guest preemption.
pub const EPOCH_TICK: Duration = Duration::from_millis(10);

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// Tracks active Wasmtime invocations so `sbm-wasm-epoch` parks with zero
/// background wakeups when no guest code is executing.
fn epoch_activity() -> &'static (Mutex<usize>, Condvar) {
    static ACTIVITY: OnceLock<(Mutex<usize>, Condvar)> = OnceLock::new();
    ACTIVITY.get_or_init(|| (Mutex::new(0), Condvar::new()))
}

/// RAII guard keeping the Wasmtime epoch ticker awake while guest code runs.
/// Each `Store` owns at most one, set and cleared from its call hook.
pub(crate) struct EpochActivityGuard;

pub(crate) fn enter_epoch_activity() -> EpochActivityGuard {
    let (lock, cvar) = epoch_activity();
    let mut active = lock.lock().unwrap_or_else(|e| e.into_inner());
    *active += 1;
    if *active == 1 {
        cvar.notify_all();
    }
    EpochActivityGuard
}

/// Number of stores currently executing guest code (diagnostics/tests).
#[doc(hidden)]
pub fn epoch_active_stores() -> usize {
    *epoch_activity().0.lock().unwrap_or_else(|e| e.into_inner())
}

impl Drop for EpochActivityGuard {
    fn drop(&mut self) {
        let (lock, _) = epoch_activity();
        let mut active = lock.lock().unwrap_or_else(|e| e.into_inner());
        *active = active.saturating_sub(1);
    }
}

/// First Android API level (Android 10 / Q) whose bionic seccomp allowlist
/// (`SECCOMP_ALLOWLIST_COMMON.TXT`) permits `SYS_membarrier` for app processes.
#[cfg(any(all(target_os = "android", target_arch = "aarch64"), test))]
const ANDROID_MEMBARRIER_MIN_API: u32 = 29;

#[cfg(any(all(target_os = "android", target_arch = "aarch64"), test))]
fn parse_android_api_level(raw: &str) -> Option<u32> {
    raw.trim().parse::<u32>().ok().filter(|&v| v > 0)
}

#[cfg(any(all(target_os = "android", target_arch = "aarch64"), test))]
fn android_aarch64_api_requires_pulley(api_level: Option<u32>) -> bool {
    api_level.is_none_or(|api| api < ANDROID_MEMBARRIER_MIN_API)
}

/// Queries the running Android device's API level (`ro.build.version.sdk`) via
/// bionic's `__system_property_get`, which has been exported by `libc.so`
/// since API 1 (unlike `android_get_device_api_level`, added in API 29).
#[cfg(all(target_os = "android", target_arch = "aarch64"))]
fn android_device_api_level() -> Option<u32> {
    static API_LEVEL: OnceLock<Option<u32>> = OnceLock::new();
    *API_LEVEL.get_or_init(|| {
        let mut buf = [0u8; libc::PROP_VALUE_MAX as usize];
        // SAFETY: `c"ro.build.version.sdk"` is NUL-terminated and `buf` holds
        // `PROP_VALUE_MAX` writable bytes as required by `__system_property_get`.
        let len = unsafe {
            libc::__system_property_get(
                c"ro.build.version.sdk".as_ptr(),
                buf.as_mut_ptr().cast(),
            )
        };
        if len <= 0 {
            return None;
        }
        let n = (len as usize).min(buf.len() - 1);
        std::str::from_utf8(&buf[..n])
            .ok()
            .and_then(parse_android_api_level)
    })
}

fn android_aarch64_requires_pulley() -> bool {
    #[cfg(all(target_os = "android", target_arch = "aarch64"))]
    {
        android_aarch64_api_requires_pulley(android_device_api_level())
    }
    #[cfg(not(all(target_os = "android", target_arch = "aarch64")))]
    {
        false
    }
}

/// Whether this process must run under the Pulley bytecode interpreter.
///
/// macOS: the app ships with the hardened runtime, which kills a process that
/// executes pages it wrote (`CODESIGNING, Invalid Page`). `allow-jit` covers
/// `MAP_JIT` memory only, which Wasmtime does not use, and
/// `allow-unsigned-executable-memory` would lift the protection for the whole
/// app. The Monitor is not hardened, builds without `pulley` and stays native.
///
/// Android (aarch64, API < 29): Cranelift's native JIT calls `SYS_membarrier`
/// (`MEMBARRIER_CMD_PRIVATE_EXPEDITED_SYNC_CORE`) after publishing code pages —
/// see wasmtime's `jit-icache-coherence` crate, `pipeline_flush_mt()`. On
/// Android 8.x and 9 (API <= 28), bionic's seccomp allowlist omits `membarrier`,
/// so the kernel terminates the process with `SIGSYS` (`SYS_SECCOMP`) before
/// wasmtime's `EPERM`/`EINVAL` fallback can run. Android 10 (API 29) added
/// `membarrier` to `SECCOMP_ALLOWLIST_COMMON.TXT`, so API 29+ stays on native
/// Cranelift while API < 29 (or an unreadable SDK property, fail-closed) falls
/// back to Pulley. `x86_64` caches are coherent (`pipeline_flush_mt()` is a
/// no-op) and 32-bit targets already use Pulley via `target_pointer_width`.
pub fn platform_requires_pulley() -> bool {
    cfg!(target_os = "ios")
        || cfg!(all(target_os = "macos", feature = "pulley"))
        || cfg!(target_pointer_width = "32")
        || android_aarch64_requires_pulley()
}

const fn pulley_target_name() -> &'static str {
    if cfg!(target_pointer_width = "32") { "pulley32" } else { "pulley64" }
}

/// Builds a fresh Wasmtime [`Engine`] configured for this platform.
pub fn build_engine(force_pulley: bool) -> wasmtime::Result<Engine> {
    let mut cfg = Config::new();
    cfg.wasm_component_model(true)
        .epoch_interruption(true)
        .wasm_gc(false)
        .gc_support(false)
        .strategy(wasmtime::Strategy::Cranelift);
    let use_pulley = force_pulley || platform_requires_pulley();
    if use_pulley {
        #[cfg(feature = "pulley")]
        {
            cfg.target(pulley_target_name())?;
            cfg.signals_based_traps(false);
            cfg.memory_guard_size(0);
            cfg.memory_reservation(0);
            cfg.memory_reservation_for_growth(0);
        }
        #[cfg(not(feature = "pulley"))]
        {
            return Err(wasmtime::format_err!(
                "pulley target requested on a build without `sbm_app_runtime/pulley` feature"
            ));
        }
    } else if cfg!(target_os = "android") {
        // Avoid colliding with Android ART's SIGSEGV signal chain and conserve
        // virtual address space on mobile while keeping Cranelift native speed.
        cfg.signals_based_traps(false);
        cfg.memory_guard_size(0);
        cfg.memory_reservation(0);
        cfg.memory_reservation_for_growth(0);
    }
    let engine = Engine::new(&cfg)?;
    let ticker = engine.weak();
    std::thread::Builder::new()
        .name("sbm-wasm-epoch".into())
        .spawn(move || {
            let (lock, cvar) = epoch_activity();
            loop {
                {
                    let mut active = lock.lock().unwrap_or_else(|e| e.into_inner());
                    while *active == 0 {
                        if ticker.upgrade().is_none() {
                            return;
                        }
                        let (guard, _) = cvar
                            .wait_timeout(active, Duration::from_secs(30))
                            .unwrap_or_else(|e| e.into_inner());
                        active = guard;
                    }
                }
                // The whole tick, whatever the count does meanwhile: a guest that
                // yields goes through the host and back, and waking for that would
                // make it yield again at once.
                std::thread::sleep(EPOCH_TICK);
                let Some(engine) = ticker.upgrade() else {
                    return;
                };
                engine.increment_epoch();
            }
        })
        .expect("spawn wasm epoch thread");
    Ok(engine)
}

/// Process-wide shared [`Engine`] for Monitor and App plugin execution.
pub fn shared_engine() -> &'static Engine {
    static ENGINE: OnceLock<Engine> = OnceLock::new();
    ENGINE.get_or_init(|| build_engine(false).expect("wasmtime engine"))
}

pub(crate) fn cache_path_for(engine: &Engine, digest: &str, cache: &Path) -> PathBuf {
    if engine.is_pulley() {
        cache.join(format!("{digest}-{}.cwasm", pulley_target_name()))
    } else {
        // Keep `<digest>.cwasm` on native hosts for full compatibility with
        // existing Monitor disk caches.
        cache.join(format!("{digest}.cwasm"))
    }
}

/// Atomically writes [bytes] to [dest] using a unique per-write temporary file
/// so concurrent writers never truncate or rename each other's partial file.
pub(crate) fn atomic_write_unique(dest: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;

    if let Some(parent) = dest.parent() {
        std::fs::create_dir_all(parent)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let file_name = dest
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("tmp");
    let tmp = dest.with_file_name(format!(".{file_name}.{pid}.{seq}.part"));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let write_res = opts.open(&tmp).and_then(|mut f| {
        f.write_all(bytes)?;
        f.sync_all()
    });
    if let Err(e) = write_res {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, dest) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    Ok(())
}

/// Whether cached `.cwasm` artifacts can be mapped directly from disk with
/// `Component::deserialize_file`.
///
/// Android 10+ (`targetSdk >= 29`) SELinux forbids `untrusted_app` from
/// marking `app_data_file` mappings executable (`mprotect(..., PROT_EXEC)`).
/// Pulley artifacts stay read-only (`needs_executable == false`) and map
/// directly; native Cranelift artifacts on Android are read into anonymous
/// memory via `Component::deserialize` so disk caching still hits.
fn can_mmap_cached_component(engine: &Engine) -> bool {
    !cfg!(target_os = "android") || engine.is_pulley()
}

fn load_cached_artifact(
    engine: &Engine,
    cached: &Path,
    use_file_mmap: bool,
) -> wasmtime::Result<Component> {
    if use_file_mmap {
        // SAFETY: cached files are written exclusively by this runtime using
        // unique temporary files + atomic rename under a content-addressed key;
        // incompatible wasmtime builds are rejected by `deserialize_file`.
        unsafe { Component::deserialize_file(engine, cached) }
    } else {
        let bytes = std::fs::read(cached)?;
        // SAFETY: same provenance guarantee as above; `Component::deserialize`
        // copies into anonymous memory before `mprotect(PROT_READ | PROT_EXEC)`.
        unsafe { Component::deserialize(engine, &bytes) }
    }
}

/// Loads a component from disk cache when available, otherwise compiles
/// [wasm_bytes] and atomically caches the serialized artifact.
pub fn load_component_cached(
    engine: &Engine,
    wasm_bytes: &[u8],
    digest: &str,
    cache: &Path,
) -> Result<Component, String> {
    let cached = cache_path_for(engine, digest, cache);
    let use_file_mmap = can_mmap_cached_component(engine);
    match load_cached_artifact(engine, &cached, use_file_mmap) {
        Ok(c) => Ok(c),
        Err(_) => {
            let component = Component::from_binary(engine, wasm_bytes)
                .map_err(|e| format!("invalid component: {e}"))?;
            let written = component
                .serialize()
                .is_ok_and(|serialized| atomic_write_unique(&cached, &serialized).is_ok());
            // From the file from now on, as at the next start: its pages are the
            // system's to drop and read again, where what was just compiled is
            // this process's own memory for as long as it runs.
            if written
                && use_file_mmap
                && let Ok(mapped) = load_cached_artifact(engine, &cached, true)
            {
                return Ok(mapped);
            }
            Ok(component)
        }
    }
}

/// Removes cached `.cwasm` artifacts for [digest] across backend tags.
pub fn remove_cached_component(digest: &str, cache: &Path) {
    let _ = std::fs::remove_file(cache.join(format!("{digest}.cwasm")));
    for tag in ["native", "pulley64", "pulley32"] {
        let _ = std::fs::remove_file(cache.join(format!("{digest}-{tag}.cwasm")));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A component of nothing.
    const EMPTY: &[u8] = b"\0asm\x0d\0\x01\0";

    /// The files this process has mapped, where it can be asked.
    #[cfg(target_os = "linux")]
    fn mapped(path: &Path) -> bool {
        let maps = std::fs::read_to_string("/proc/self/maps").unwrap();
        maps.lines().any(|l| l.ends_with(path.to_str().unwrap()))
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_component_is_run_from_its_file_from_the_first_load_on() {
        let dir = tempfile::tempdir().unwrap();
        let cache = dir.path().canonicalize().unwrap();
        let engine = build_engine(false).unwrap();
        let cached = cache_path_for(&engine, "empty", &cache);

        let compiled = load_component_cached(&engine, EMPTY, "empty", &cache).unwrap();
        assert!(mapped(&cached), "not kept as this process's own memory");
        drop(compiled);
        assert!(!mapped(&cached));
        let _again = load_component_cached(&engine, b"not looked at", "empty", &cache).unwrap();
        assert!(mapped(&cached));
    }

    #[test]
    fn a_component_loads_where_nothing_can_be_cached() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("a file");
        std::fs::write(&file, "").unwrap();
        let engine = build_engine(false).unwrap();
        assert!(load_component_cached(&engine, EMPTY, "empty", &file.join("cache")).is_ok());
        assert!(load_component_cached(&engine, b"wrong", "wrong", dir.path()).is_err());
    }

    #[test]
    fn android_api_level_parsing_and_pulley_threshold() {
        assert_eq!(parse_android_api_level("27"), Some(27));
        assert_eq!(parse_android_api_level("29\n"), Some(29));
        assert_eq!(parse_android_api_level(" 35 "), Some(35));
        assert_eq!(parse_android_api_level("0"), None);
        assert_eq!(parse_android_api_level(""), None);
        assert_eq!(parse_android_api_level("invalid"), None);

        // Fail closed when the SDK property cannot be read, and stay on Pulley
        // through Android 9 (API 28) where seccomp omits `SYS_membarrier`.
        assert!(android_aarch64_api_requires_pulley(None));
        assert!(android_aarch64_api_requires_pulley(Some(24)));
        assert!(android_aarch64_api_requires_pulley(Some(26)));
        assert!(android_aarch64_api_requires_pulley(Some(27)));
        assert!(android_aarch64_api_requires_pulley(Some(28)));

        // Android 10 (API 29) and newer allow `SYS_membarrier` in app seccomp.
        assert!(!android_aarch64_api_requires_pulley(Some(29)));
        assert!(!android_aarch64_api_requires_pulley(Some(35)));
    }

    #[test]
    fn cached_artifact_loads_via_anonymous_memory_path() {
        let dir = tempfile::tempdir().unwrap();
        let cache = dir.path();
        let engine = build_engine(false).unwrap();
        let cached = cache_path_for(&engine, "empty-anon", cache);

        let _ = load_component_cached(&engine, EMPTY, "empty-anon", cache).unwrap();
        assert!(cached.is_file());
        assert!(load_cached_artifact(&engine, &cached, false).is_ok());

        // Corrupt artifact fails deserialization cleanly so callers recompile.
        std::fs::write(&cached, b"not a cwasm").unwrap();
        assert!(load_cached_artifact(&engine, &cached, false).is_err());
    }
}
