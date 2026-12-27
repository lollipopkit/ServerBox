//! Where `/api/v1/fs/*` resolves a path, and what it never reaches.
//!
//! The file API reads and writes as the system account the agent runs as,
//! like its shell: what that account may reach is the boundary, and the
//! operating system enforces it. Two things are this module's:
//!
//! 1. On Unix, every request path is walked component-by-component through
//!    open directory file descriptors (`sbm_fs::cap_dir::CapDir`, backed by
//!    Linux `openat2(RESOLVE_NO_MAGICLINKS | RESOLVE_BENEATH)` with `openat` +
//!    `O_NOFOLLOW` fallback on older kernels and non-Linux Unixes), and every
//!    operation (`list`, `stat`, `read`, `write`, `mkdir`, `remove`, `rename`,
//!    `chmod`) executes directly against the resolved `CapDir` handle so a
//!    concurrently swapped parent symlink cannot redirect it. On Windows,
//!    paths are canonicalised and validated before each operation.
//! 2. The agent's own state — its database, `jwt.secret`, `config.toml`, its
//!    TLS key, the custom-commands directory — is never reached, whatever the
//!    path. Each of those is a way past the password: the JWT secret signs a
//!    token, a custom command runs on every status cycle. See [`Protected`].

use crate::utils::lock::RwLockExt;
#[cfg(unix)]
use sbm_fs::cap_dir::EntryKind;
use sbm_fs::cap_dir::{CapDir, EntryMeta};
use std::ffi::{OsStr, OsString};
use std::path::{Component, Path, PathBuf};

/// Read-only system-wide procfs files safe to expose through `/api/v1/fs/*`
/// and MCP `fs_read` (no per-process memory/fd/env, no kernel memory/keys/KASLR).
#[cfg(unix)]
const PROC_SAFE_FILES: &[&str] = &[
    "cpuinfo",
    "meminfo",
    "uptime",
    "loadavg",
    "version",
    "stat",
    "filesystems",
    "diskstats",
    "vmstat",
    "swaps",
    "partitions",
    "cgroups",
    "devices",
];

#[cfg(unix)]
fn is_proc_safe_name(name: &OsStr) -> bool {
    name.to_str().is_some_and(|s| PROC_SAFE_FILES.contains(&s))
}

/// Whether a path relative to a complete `procfs` mount root (e.g. `/proc`)
/// is allowed: either the root directory itself (so listing works while `hides`
/// filters entries) or a single top-level file in [`PROC_SAFE_FILES`].
/// Everything else under procfs (all `<pid>`, `self`, `thread-self`, `curproc`,
/// `kcore`, `vmcore`, `kallsyms`, `keys`, `sysrq-trigger`, etc.) is denied by
/// default.
#[cfg(unix)]
fn is_proc_relative_allowed<'a>(mut rest: impl Iterator<Item = Component<'a>>) -> bool {
    let Some(first) = rest.next() else {
        return true;
    };
    if rest.next().is_some() {
        return false;
    }
    let Component::Normal(name) = first else {
        return false;
    };
    is_proc_safe_name(name)
}

#[cfg(unix)]
fn is_dev_sensitive(name: &OsStr) -> bool {
    let Some(s) = name.to_str() else {
        return false;
    };
    s.eq_ignore_ascii_case("fd")
        || s.eq_ignore_ascii_case("stdin")
        || s.eq_ignore_ascii_case("stdout")
        || s.eq_ignore_ascii_case("stderr")
        || s.eq_ignore_ascii_case("mem")
        || s.eq_ignore_ascii_case("kmem")
        || s.eq_ignore_ascii_case("port")
}

/// Whether [path] refers to a denied virtual filesystem path:
/// - anything under `/proc` (or BSD `/compat/linux/proc`) outside [`PROC_SAFE_FILES`],
/// - `/dev/{fd,stdin,stdout,stderr,mem,kmem,port}`,
/// - `/sys/kernel/{debug,tracing}`.
///
/// Note: on Linux, `/proc/mounts` and `/proc/net` are symlinks to `self/mounts`
/// and `self/net`; allow-listing procfs intentionally refuses them as well.
#[cfg(unix)]
fn is_static_sensitive_virtual_path(path: &Path) -> bool {
    let mut parts = path.components();
    if !matches!(parts.next(), Some(Component::RootDir)) {
        return false;
    }
    let Some(Component::Normal(first)) = parts.next() else {
        return false;
    };
    let Some(first_str) = first.to_str() else {
        return false;
    };
    if first_str.eq_ignore_ascii_case("proc") {
        return !is_proc_relative_allowed(parts);
    }
    if first_str.eq_ignore_ascii_case("dev") {
        return matches!(parts.next(), Some(Component::Normal(entry)) if is_dev_sensitive(entry));
    }
    if first_str.eq_ignore_ascii_case("sys")
        && matches!(parts.next(), Some(Component::Normal(s)) if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("kernel")))
    {
        return matches!(
            parts.next(),
            Some(Component::Normal(s))
                if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("debug") || v.eq_ignore_ascii_case("tracing"))
        );
    }
    // FreeBSD Linuxulator procfs mount (`/compat/linux/proc/...`).
    if first_str.eq_ignore_ascii_case("compat")
        && matches!(parts.next(), Some(Component::Normal(s)) if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("linux")))
        && matches!(parts.next(), Some(Component::Normal(s)) if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("proc")))
    {
        return !is_proc_relative_allowed(parts);
    }
    false
}

#[cfg(any(target_os = "linux", target_os = "android"))]
const DEBUGFS_MAGIC: i128 = 0x6462_6720;
#[cfg(any(target_os = "linux", target_os = "android"))]
const TRACEFS_MAGIC: i128 = 0x7472_6163;

#[cfg(any(target_os = "linux", target_os = "android"))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum VirtualFsKind {
    Procfs,
    DebugOrTracefs,
    Other,
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn classify_fs_magic(f_type: i128) -> VirtualFsKind {
    if f_type == i128::from(libc::PROC_SUPER_MAGIC) {
        VirtualFsKind::Procfs
    } else if f_type == DEBUGFS_MAGIC || f_type == TRACEFS_MAGIC {
        VirtualFsKind::DebugOrTracefs
    } else {
        VirtualFsKind::Other
    }
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn statfs_kind(path: &Path) -> VirtualFsKind {
    use std::os::unix::ffi::OsStrExt;
    let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return VirtualFsKind::Other;
    };
    let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(c_path.as_ptr(), &mut stat) } != 0 {
        return VirtualFsKind::Other;
    }
    classify_fs_magic(i128::from(stat.f_type))
}

/// Checks whether [path] resides inside any `procfs`, `debugfs`, or `tracefs`
/// mount (even mounted outside `/proc` or `/sys/kernel/{debug,tracing}`, e.g.
/// `/host/proc` or a bind-mounted `/proc/<pid>` or `/proc/<pid>/mem`).
///
/// Uses `symlink_metadata` to pick the deepest non-symlink ancestor so symlinks
/// like `/host/proc/self/exe` or `/mnt/p/cwd` never escape `statfs` into ext4.
#[cfg(any(target_os = "linux", target_os = "android"))]
fn is_mounted_virtual_fs_sensitive(path: &Path) -> bool {
    let Some(existing) = path
        .ancestors()
        .find(|p| std::fs::symlink_metadata(p).is_ok_and(|m| !m.file_type().is_symlink()))
    else {
        return false;
    };
    match statfs_kind(existing) {
        VirtualFsKind::Other => return false,
        VirtualFsKind::DebugOrTracefs => return true,
        VirtualFsKind::Procfs => {}
    }
    // Walk up to the procfs mount root so numeric components in the host path
    // *above* the mount point (e.g. `/mnt/1234/proc/cpuinfo`) are not matched.
    let mut mount_root = existing;
    while let Some(parent) = mount_root.parent() {
        if parent == mount_root
            || std::fs::symlink_metadata(parent).is_ok_and(|m| m.file_type().is_symlink())
            || statfs_kind(parent) != VirtualFsKind::Procfs
        {
            break;
        }
        mount_root = parent;
    }
    // A complete procfs root on Linux/Android always has inode `PROC_ROOT_INO == 1`.
    // Any single-file bind-mount (`/proc/self/mem`), per-PID bind-mount
    // (`/proc/<pid>`), or procfs subdirectory bind-mount (`map_files`, `ns`,
    // `attr`) has a different inode (or is not a directory) -> fail closed.
    {
        use std::os::unix::fs::MetadataExt;
        let Ok(root_meta) = std::fs::symlink_metadata(mount_root) else {
            return true;
        };
        if !root_meta.is_dir() || root_meta.ino() != 1 {
            return true;
        }
    }
    let Ok(rel) = path.strip_prefix(mount_root) else {
        return true;
    };
    !is_proc_relative_allowed(rel.components())
}

/// Whether [path] is a `procfs` mount root itself (`/proc`,
/// `/compat/linux/proc`, or any directory on Linux/Android whose `statfs`
/// reports `PROC_SUPER_MAGIC`). Readable/listable, but never mutable.
fn is_proc_mount_or_fs(path: &Path) -> bool {
    #[cfg(unix)]
    {
        let mut parts = path.components();
        if matches!(parts.next(), Some(Component::RootDir))
            && let Some(Component::Normal(first)) = parts.next()
            && let Some(first_str) = first.to_str()
        {
            if first_str.eq_ignore_ascii_case("proc") && parts.next().is_none() {
                return true;
            }
            if first_str.eq_ignore_ascii_case("compat")
                && matches!(parts.next(), Some(Component::Normal(s)) if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("linux")))
                && matches!(parts.next(), Some(Component::Normal(s)) if s.to_str().is_some_and(|v| v.eq_ignore_ascii_case("proc")))
                && parts.next().is_none()
            {
                return true;
            }
        }
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        // Never follow a final symlink: removing or renaming an ordinary
        // symlink pointing into `/proc` (e.g. `~/cpu -> /proc/cpuinfo`) acts
        // on the link itself, not on procfs.
        if std::fs::symlink_metadata(path).is_ok_and(|m| m.file_type().is_symlink()) {
            return false;
        }
        statfs_kind(path) == VirtualFsKind::Procfs
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        #[cfg(not(unix))]
        let _ = path;
        false
    }
}

/// Whether [path] reaches process memory, open file descriptors, kernel memory,
/// or kernel debug/trace filesystems through virtual paths.
fn is_sensitive_virtual_path(path: &Path) -> bool {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        is_static_sensitive_virtual_path(path) || is_mounted_virtual_fs_sensitive(path)
    }
    #[cfg(all(unix, not(any(target_os = "linux", target_os = "android"))))]
    {
        is_static_sensitive_virtual_path(path)
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        false
    }
}

/// Strips the kernel's `" (deleted)"` suffix from `/proc/self/fd/<fd>` link
/// targets so checks cannot be bypassed when a procfs entry or file is unlinked
/// after `open`.
#[cfg(any(target_os = "linux", target_os = "android", all(test, unix)))]
fn strip_deleted_suffix(path: &Path) -> Option<PathBuf> {
    let bytes = path.as_os_str().as_encoded_bytes();
    let stripped = bytes.strip_suffix(b" (deleted)")?;
    // SAFETY: `bytes` came from `OsStr::as_encoded_bytes` and `b" (deleted)"`
    // is pure ASCII, so stripping it preserves the OsStr encoding invariant.
    let os = unsafe { OsStr::from_encoded_bytes_unchecked(stripped) };
    Some(PathBuf::from(os))
}

#[cfg(unix)]
enum LookupComp {
    Root,
    Parent,
    Normal(OsString),
}

#[cfg(unix)]
fn path_requires_dir(path: &Path) -> bool {
    let bytes = path.as_os_str().as_encoded_bytes();
    bytes.len() > 1 && (bytes.ends_with(b"/") || bytes.ends_with(b"/."))
}

#[cfg(unix)]
fn push_components_front(queue: &mut std::collections::VecDeque<LookupComp>, path: &Path) {
    let mut items = Vec::new();
    for c in path.components() {
        match c {
            Component::RootDir => items.push(LookupComp::Root),
            Component::CurDir => {}
            Component::ParentDir => items.push(LookupComp::Parent),
            Component::Normal(s) => items.push(LookupComp::Normal(s.to_os_string())),
            Component::Prefix(_) => {}
        }
    }
    for item in items.into_iter().rev() {
        queue.push_front(item);
    }
}

#[cfg(unix)]
enum WalkOutcome {
    /// Traversal landed on `/` itself.
    Root {
        dir: CapDir,
        canonical: PathBuf,
    },
    /// Traversal landed on an existing immediate entry inside `parent`.
    Existing {
        parent: CapDir,
        name: OsString,
        meta: EntryMeta,
        canonical: PathBuf,
    },
    /// Traversal reached the deepest existing directory `anchor`, with one or
    /// more non-existent plain names `tail` beneath it.
    Missing {
        anchor: CapDir,
        anchor_path: PathBuf,
        tail: Vec<OsString>,
        canonical: PathBuf,
    },
}

/// Error returned by capability-based [`FsRoots`] filesystem operations.
#[derive(Debug)]
pub enum FsOpError {
    Denied(FsDenied),
    NotRegularFile,
    Io(std::io::Error),
}

/// A resolved parent [`CapDir`] capability plus immediate child leaf name and
/// its canonical path.
pub struct ResolvedParent {
    pub parent: CapDir,
    pub name: OsString,
    pub canonical: PathBuf,
}

/// Metadata returned by [`FsRoots::stat_path`].
pub struct EntryStat {
    pub name: String,
    pub meta: EntryMeta,
    pub link_target: Option<PathBuf>,
}

#[cfg(unix)]
fn is_cap_escape_err(e: &std::io::Error) -> bool {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        e.raw_os_error() == Some(libc::ELOOP) || e.raw_os_error() == Some(libc::EXDEV)
    }
    #[cfg(target_os = "freebsd")]
    {
        e.raw_os_error() == Some(libc::ELOOP) || e.raw_os_error() == Some(libc::EMLINK)
    }
    #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "freebsd")))]
    {
        e.raw_os_error() == Some(libc::ELOOP)
    }
}

#[cfg(unix)]
fn map_cap_io_err(e: std::io::Error) -> FsOpError {
    if is_cap_escape_err(&e) {
        return FsOpError::Denied(FsDenied::OutsideRoots);
    }
    FsOpError::Io(e)
}

fn map_read_open_err(e: std::io::Error) -> FsOpError {
    #[cfg(unix)]
    if is_cap_escape_err(&e) {
        return FsOpError::Denied(FsDenied::OutsideRoots);
    }
    if e.kind() == std::io::ErrorKind::InvalidInput {
        return FsOpError::NotRegularFile;
    }
    FsOpError::Io(e)
}

/// Why a path was refused. Kept apart from "the operation failed" so the API
/// can answer 403 for the first and 404/500 for the second — a client that
/// cannot tell them apart cannot tell "not allowed" from "not there".
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FsDenied {
    /// Not absolute. Relative paths have no meaning here: there is no working
    /// directory a client and this agent would agree on.
    NotAbsolute,
    /// Resolved to nothing reachable: absent, or the agent's own state.
    OutsideRoots,
    /// A `..` that no root could absorb, or one in a path that does not exist
    /// yet and so cannot be canonicalised.
    Traversal,
}

impl std::fmt::Display for FsDenied {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotAbsolute => write!(f, "path must be absolute"),
            Self::OutsideRoots => write!(f, "path is not reachable"),
            Self::Traversal => write!(f, "path escapes its root"),
        }
    }
}

/// The filesystem's roots (`/`, or each drive on Windows), and the agent's
/// own state, which no path reaches.
#[derive(Debug, Clone, Default)]
pub struct FsRoots {
    roots: Vec<PathBuf>,
    protected: Protected,
}

/// What the file API never reaches, inside the roots or not: the agent's own
/// state.
///
/// Per file rather than per directory, because the database usually sits in
/// the agent's working directory and that can be somebody's home: refusing
/// the whole directory would refuse the operator's own files there. What is
/// refused instead:
///
/// - a protected file itself, by its canonical path — so a symlink to it is
///   refused too, since it resolves there;
/// - in a protected file's directory, any name that starts with its name:
///   `serverbox_monitor.db` covers `-wal`, `-shm` and `-journal`, and
///   `config.toml` the `config.toml.bak-*` backups and the temporary file a
///   save is written through;
/// - everything under a protected tree (the custom-commands directory, whose
///   every file the status script runs);
/// - changing any directory one of those sits in — renaming, removing or
///   chmod-ing it. The paths are worked out at startup, and a renamed
///   directory would carry the files out from under them.
#[derive(Debug, Clone, Default)]
pub struct Protected {
    trees: Vec<PathBuf>,
    /// A directory and every sibling entry in the same parent whose name starts
    /// with the same prefix (e.g. `custom_cmds` covering `.bak`, `.old`, `.new`,
    /// `.lock` and all of their subtrees).
    tree_prefixes: Vec<(PathBuf, OsString)>,
    named: Vec<(PathBuf, OsString)>,
    /// A name in every subdirectory of a directory (`stacks/*/.env`).
    each: Vec<(PathBuf, OsString)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ComponentKey {
    Utf8(String),
    Raw(Vec<u8>),
    RootDir,
    CurDir,
    ParentDir,
}

fn component_key(component: Component<'_>) -> ComponentKey {
    match component {
        Component::Normal(s) => match s.to_str() {
            Some(utf8) => ComponentKey::Utf8(utf8.to_lowercase()),
            None => ComponentKey::Raw(s.as_encoded_bytes().to_vec()),
        },
        Component::Prefix(p) => {
            #[cfg(windows)]
            {
                use std::path::Prefix;
                match p.kind() {
                    Prefix::VerbatimDisk(d) | Prefix::Disk(d) => {
                        return ComponentKey::Utf8(format!("{}:", (d as char).to_ascii_lowercase()));
                    }
                    _ => {}
                }
            }
            match p.as_os_str().to_str() {
                Some(utf8) => ComponentKey::Utf8(utf8.to_lowercase()),
                None => ComponentKey::Raw(p.as_os_str().as_encoded_bytes().to_vec()),
            }
        }
        Component::RootDir => ComponentKey::RootDir,
        Component::CurDir => ComponentKey::CurDir,
        Component::ParentDir => ComponentKey::ParentDir,
    }
}

fn path_eq_ci(a: &Path, b: &Path) -> bool {
    let mut ca = a.components();
    let mut cb = b.components();
    loop {
        match (ca.next(), cb.next()) {
            (Some(x), Some(y)) if component_key(x) == component_key(y) => {}
            (None, None) => return true,
            _ => return false,
        }
    }
}

fn path_starts_with_ci(path: &Path, prefix: &Path) -> bool {
    let mut cp = path.components();
    for want in prefix.components() {
        let Some(got) = cp.next() else {
            return false;
        };
        if component_key(got) != component_key(want) {
            return false;
        }
    }
    true
}

fn name_starts_with_ci(name: &OsStr, prefix: &OsStr) -> bool {
    match (name.to_str(), prefix.to_str()) {
        (Some(n), Some(p)) => n.to_lowercase().starts_with(&p.to_lowercase()),
        _ => name.as_encoded_bytes().starts_with(prefix.as_encoded_bytes()),
    }
}

impl Protected {
    /// Protects [file] and every name in its directory that begins with its
    /// name. Relative paths are taken against the working directory, as the
    /// agent opens them.
    pub fn file(&mut self, file: &Path) {
        let path = settled(file);
        if let (Some(dir), Some(name)) = (path.parent(), path.file_name()) {
            self.named.push((dir.to_path_buf(), name.to_os_string()));
        }
    }

    /// Protects everything under [dir].
    pub fn tree(&mut self, dir: &Path) {
        self.trees.push(settled(dir));
    }

    /// Protects [dir] and every sibling file or directory in the same parent
    /// whose name begins with [dir]'s leaf name (and everything under them).
    pub fn tree_prefix(&mut self, dir: &Path) {
        let path = settled(dir);
        if let (Some(parent), Some(name)) = (path.parent(), path.file_name()) {
            self.tree_prefixes.push((parent.to_path_buf(), name.to_os_string()));
        } else {
            self.trees.push(path);
        }
    }

    /// Protects [name] (and names beginning with it) in every subdirectory of
    /// [dir], those made later included: one per deployed web app.
    pub fn in_each(&mut self, dir: &Path, name: &str) {
        self.each.push((settled(dir), OsString::from(name)));
    }

    /// Whether [path] — canonical — is protected state.
    pub fn covers(&self, path: &Path) -> bool {
        if self.trees.iter().any(|tree| path_starts_with_ci(path, tree))
            || runtime_trees().iter().any(|tree| path_starts_with_ci(path, tree))
        {
            return true;
        }
        // Check every ancestor as well as the leaf so a caller cannot create
        // directories beneath a non-existent protected file name (e.g.
        // `stacks/app/.env/sub` or `config.toml.bak/sub`).
        path.ancestors().any(|anc| {
            let (Some(dir), Some(name)) = (anc.parent(), anc.file_name()) else {
                return false;
            };
            self.tree_prefixes
                .iter()
                .any(|(prot_parent, prefix)| path_eq_ci(dir, prot_parent) && name_starts_with_ci(name, prefix))
                || self
                    .named
                    .iter()
                    .any(|(protected_dir, prefix)| path_eq_ci(dir, protected_dir) && name_starts_with_ci(name, prefix))
                || self.each.iter().any(|(parent, prefix)| {
                    dir.parent().is_some_and(|p| path_eq_ci(p, parent)) && name_starts_with_ci(name, prefix)
                })
        })
    }

    /// Whether changing [path] — canonical — would move or remove protected
    /// state: it is protected, or a directory something protected is in.
    pub fn holds(&self, path: &Path) -> bool {
        self.covers(path)
            || self.trees.iter().any(|tree| path_starts_with_ci(tree, path))
            || runtime_trees().iter().any(|tree| path_starts_with_ci(tree, path))
            || self.tree_prefixes.iter().any(|(parent, _)| path_starts_with_ci(parent, path))
            || self.named.iter().any(|(dir, _)| path_starts_with_ci(dir, path))
            || self
                .each
                .iter()
                .any(|(dir, _)| path_starts_with_ci(dir, path) || path.parent().is_some_and(|p| path_eq_ci(p, dir)))
    }
}

/// Trees that become the agent's state while it runs (a backup folder the
/// operator chose on a backup disk), protected as [`Protected::tree`] is.
static RUNTIME_TREES: std::sync::RwLock<Vec<PathBuf>> = std::sync::RwLock::new(Vec::new());

fn runtime_trees() -> std::sync::RwLockReadGuard<'static, Vec<PathBuf>> {
    RUNTIME_TREES.read_locked()
}

/// Protects everything under [dir] from now on; [previous] (the folder it
/// replaces, if any) no longer.
pub fn protect_at_runtime(dir: &Path, previous: Option<&Path>) {
    let mut trees = RUNTIME_TREES.write_locked();
    if let Some(previous) = previous {
        let previous = settled(previous);
        trees.retain(|t| *t != previous);
    }
    let dir = settled(dir);
    if !trees.contains(&dir) {
        trees.push(dir);
    }
}

/// [path] made absolute against the working directory and canonicalised as
/// far as it exists: a protected file may not be there yet (the first backup,
/// a database about to be created), and its directory is what must match.
fn settled(path: &Path) -> PathBuf {
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map(|cwd| cwd.join(path))
            .unwrap_or_else(|_| path.to_path_buf())
    };
    let mut tail = Vec::new();
    let mut cursor = absolute.as_path();
    loop {
        if let Ok(canonical) = std::fs::canonicalize(cursor) {
            let mut settled = canonical;
            for name in tail.into_iter().rev() {
                settled.push(name);
            }
            return settled;
        }
        match (cursor.file_name(), cursor.parent()) {
            (Some(name), Some(parent)) => {
                tail.push(name.to_os_string());
                cursor = parent;
            }
            _ => return absolute,
        }
    }
}

/// See [`FsRoots::listed`].
pub struct ListedDir {
    #[cfg(unix)]
    procfs: bool,
    /// The device it is on, when that is known to be no virtual file system.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    plain_dev: Option<u64>,
}

impl FsRoots {
    /// Every root the filesystem has: `/`, or each drive on Windows.
    pub fn whole_filesystem() -> Self {
        #[cfg(windows)]
        let roots = (b'A'..=b'Z')
            .map(|drive| PathBuf::from(format!("{}:\\", drive as char)))
            .filter_map(|drive| std::fs::canonicalize(&drive).ok())
            .collect();
        #[cfg(not(windows))]
        let roots = vec![PathBuf::from("/")];
        Self {
            roots,
            protected: Protected::default(),
        }
    }

    /// For tests and for callers that already hold canonical paths.
    pub fn from_canonical(roots: Vec<PathBuf>) -> Self {
        Self {
            roots,
            protected: Protected::default(),
        }
    }

    /// These roots, never reaching [protected] — see [`Protected`].
    pub fn protecting(mut self, protected: Protected) -> Self {
        self.protected = protected;
        self
    }

    fn is_blocked(&self, path: &Path) -> bool {
        self.protected.covers(path) || is_sensitive_virtual_path(path)
    }

    /// Whether a directory listing should leave out [path] — an entry of a
    /// directory already resolved, so canonical but for its own name.
    pub fn hides(&self, path: &Path) -> bool {
        self.is_blocked(path)
    }

    /// Whether an open [`CapDir`] resides on Linux/Android `procfs`.
    pub fn is_procfs_dir(dir: &CapDir) -> bool {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        {
            dir.fs_magic().ok().map(classify_fs_magic) == Some(VirtualFsKind::Procfs)
        }
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        {
            let _ = dir;
            false
        }
    }

    /// What a listing of [dir] asks once for all of its entries.
    pub fn listed(dir: &CapDir) -> ListedDir {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        {
            let kind = dir.fs_magic().ok().map(classify_fs_magic);
            ListedDir {
                procfs: kind == Some(VirtualFsKind::Procfs),
                plain_dev: (kind == Some(VirtualFsKind::Other)).then(|| dir.stat_self().ok()?.dev).flatten(),
            }
        }
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        {
            let _ = dir;
            ListedDir {
                #[cfg(unix)]
                procfs: false,
            }
        }
    }

    /// Whether a listing of the already opened [dir] should omit an entry, of
    /// which [meta] was read there.
    ///
    /// On `procfs` by [`PROC_SAFE_FILES`] alone. Elsewhere an entry on the
    /// directory's own device is on its file system, and only what is mounted
    /// over an entry is asked about: `statfs` is a round trip each on a
    /// network one.
    pub fn hides_in_dir(&self, dir: &ListedDir, entry_name: &OsStr, entry_path: &Path, meta: Option<&EntryMeta>) -> bool {
        #[cfg(unix)]
        if dir.procfs {
            return self.protected.covers(entry_path) || !is_proc_safe_name(entry_name);
        }
        #[cfg(any(target_os = "linux", target_os = "android"))]
        if dir.plain_dev.is_some() && meta.and_then(|m| m.dev) == dir.plain_dev {
            return self.protected.covers(entry_path) || is_static_sensitive_virtual_path(entry_path);
        }
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let _ = (dir, entry_name, meta);
        self.hides(entry_path)
    }

    /// Refuses [path] — already resolved — when renaming, removing or
    /// chmod-ing it would move or remove the agent's own state, or mutate a
    /// sensitive virtual filesystem (including a `procfs` mount root itself).
    pub fn check_mutable(&self, path: &Path) -> Result<(), FsDenied> {
        if self.protected.holds(path)
            || is_sensitive_virtual_path(path)
            || is_proc_mount_or_fs(path)
        {
            Err(FsDenied::OutsideRoots)
        } else {
            Ok(())
        }
    }

    fn is_root_path(&self, path: &Path) -> bool {
        self.roots.iter().any(|root| {
            #[cfg(windows)]
            {
                path_eq_ci(root, path)
            }
            #[cfg(not(windows))]
            {
                root == path
            }
        })
    }

    /// Post-open verification on an already opened [`std::fs::File`] descriptor.
    ///
    /// Guards against TOCTOU symlink/directory swaps to protected state,
    /// out-of-root files, `memfd`, or virtual filesystems (`procfs`, `debugfs`,
    /// `tracefs`) by inspecting the live descriptor via `fstatfs` +
    /// `/proc/self/fd/<fd>` on Linux/Android and `fcntl(F_GETPATH)` on macOS.
    pub fn verify_opened_file(&self, file: &std::fs::File, resolved_path: &Path) -> Result<(), FsDenied> {
        self.check_within(resolved_path.to_path_buf())?;
        #[cfg(any(target_os = "linux", target_os = "android"))]
        {
            use std::os::unix::io::AsRawFd;
            let fd = file.as_raw_fd();
            let fs_kind = CapDir::file_fs_magic(file).ok().map(classify_fs_magic);
            if fs_kind == Some(VirtualFsKind::DebugOrTracefs) {
                return Err(FsDenied::OutsideRoots);
            }
            match std::fs::read_link(format!("/proc/self/fd/{fd}")) {
                Ok(real_path) => {
                    if !real_path.is_absolute()
                        || real_path.as_os_str().as_encoded_bytes().starts_with(b"/memfd:")
                    {
                        return Err(FsDenied::OutsideRoots);
                    }
                    let deleted = strip_deleted_suffix(&real_path);
                    if fs_kind == Some(VirtualFsKind::Procfs) {
                        // Reject deleted or unmounted procfs fds where a path-based
                        // `statfs` check would no longer see `PROC_SUPER_MAGIC`.
                        if deleted.is_some() || statfs_kind(&real_path) != VirtualFsKind::Procfs {
                            return Err(FsDenied::OutsideRoots);
                        }
                    }
                    self.check_within(real_path)?;
                    if let Some(base) = deleted {
                        self.check_within(base)?;
                    }
                }
                // Fail closed when the fd is on procfs or its filesystem type
                // could not be determined.
                Err(_) if fs_kind != Some(VirtualFsKind::Other) => return Err(FsDenied::OutsideRoots),
                Err(_) => {}
            }
        }
        #[cfg(target_os = "macos")]
        {
            use std::os::unix::ffi::OsStrExt;
            use std::os::unix::io::AsRawFd;
            let mut buf = vec![0u8; libc::PATH_MAX as usize];
            if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buf.as_mut_ptr()) } == 0 {
                let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
                let real_path = PathBuf::from(OsStr::from_bytes(&buf[..len]));
                self.check_within(real_path)?;
            }
        }
        #[cfg(not(any(target_os = "linux", target_os = "android", target_os = "macos")))]
        let _ = file;
        Ok(())
    }

    pub fn is_empty(&self) -> bool {
        self.roots.is_empty()
    }

    pub fn as_slice(&self) -> &[PathBuf] {
        &self.roots
    }

    #[cfg(unix)]
    fn verify_opened_dir_fs(dir: &CapDir) -> Result<bool, FsDenied> {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        {
            let magic = dir.fs_magic().map_err(|_| FsDenied::OutsideRoots)?;
            match classify_fs_magic(magic) {
                VirtualFsKind::DebugOrTracefs => Err(FsDenied::OutsideRoots),
                VirtualFsKind::Procfs => {
                    // Only a complete procfs mount root (`PROC_ROOT_INO == 1`)
                    // is traversable; per-PID or subdir bind mounts fail closed.
                    let ino = dir.stat_self().ok().and_then(|m| m.ino);
                    if ino == Some(1) {
                        Ok(true)
                    } else {
                        Err(FsDenied::OutsideRoots)
                    }
                }
                VirtualFsKind::Other => Ok(false),
            }
        }
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        {
            let _ = dir;
            Ok(false)
        }
    }

    /// Single-pass directory-FD capability traversal on Unix.
    ///
    /// Walks `requested` from `/` using [`CapDir`] handles (`openat2` with
    /// `RESOLVE_NO_MAGICLINKS | RESOLVE_BENEATH` on Linux 5.6+, `openat` +
    /// `O_NOFOLLOW` elsewhere), expanding symlinks left-to-right up to 40 hops
    /// and rejecting sensitive virtual paths and procfs/debugfs/tracefs escapes
    /// at every component.
    #[cfg(unix)]
    fn walk_cap(
        &self,
        requested: &str,
        follow_final: bool,
        allow_missing: bool,
    ) -> Result<WalkOutcome, FsDenied> {
        use std::collections::VecDeque;
        const MAX_HOPS: usize = 40;
        const MAX_DEPTH: usize = 128;

        let path = Self::check_absolute(requested)?;
        let mut require_dir = path_requires_dir(&path);
        let mut queue = VecDeque::new();
        push_components_front(&mut queue, &path);

        let mut cur_dir = CapDir::open_root(Path::new("/")).map_err(|_| FsDenied::OutsideRoots)?;
        let mut cur_path = PathBuf::from("/");
        let mut cur_in_procfs = false;
        let mut ancestors: Vec<(CapDir, bool)> = Vec::new();
        let mut hops = 0usize;

        while let Some(comp) = queue.pop_front() {
            match comp {
                LookupComp::Root => {
                    if let Some((root_dir, _)) = ancestors.drain(..).next() {
                        cur_dir = root_dir;
                    }
                    cur_path.clear();
                    cur_path.push("/");
                    cur_in_procfs = false;
                }
                LookupComp::Parent => {
                    if let Some((prev_dir, prev_in_procfs)) = ancestors.pop() {
                        cur_dir = prev_dir;
                        cur_in_procfs = prev_in_procfs;
                        cur_path.pop();
                    }
                }
                LookupComp::Normal(name) => {
                    Self::check_component_name(&name)?;
                    let next_path = cur_path.join(&name);
                    if is_static_sensitive_virtual_path(&next_path)
                        || self.protected.covers(&next_path)
                    {
                        return Err(FsDenied::OutsideRoots);
                    }
                    if cur_in_procfs && (!queue.is_empty() || !is_proc_safe_name(&name)) {
                        return Err(FsDenied::OutsideRoots);
                    }

                    match cur_dir.stat_nofollow(&name) {
                        Ok(meta) => {
                            if meta.kind == EntryKind::Symlink {
                                if !follow_final && queue.is_empty() {
                                    if require_dir {
                                        return Err(FsDenied::OutsideRoots);
                                    }
                                    let canonical = self.check_within(next_path)?;
                                    return Ok(WalkOutcome::Existing {
                                        parent: cur_dir,
                                        name,
                                        meta,
                                        canonical,
                                    });
                                }
                                hops += 1;
                                if hops > MAX_HOPS {
                                    return Err(FsDenied::OutsideRoots);
                                }
                                let target = cur_dir.readlink(&name).map_err(|_| FsDenied::OutsideRoots)?;
                                // A final symlink whose target ends in `/` or `/.`
                                // requires the resolved final target to be a directory,
                                // without imposing that on subsequent components of
                                // intermediate symlinks (e.g. `alias/x` with `alias -> dir/`).
                                if queue.is_empty() && path_requires_dir(&target) {
                                    require_dir = true;
                                }
                                push_components_front(&mut queue, &target);
                                continue;
                            }

                            if queue.is_empty() {
                                if require_dir && meta.kind != EntryKind::Dir {
                                    return Err(FsDenied::OutsideRoots);
                                }
                                let canonical = self.check_within(next_path)?;
                                return Ok(WalkOutcome::Existing {
                                    parent: cur_dir,
                                    name,
                                    meta,
                                    canonical,
                                });
                            }

                            if meta.kind != EntryKind::Dir {
                                return Err(FsDenied::OutsideRoots);
                            }
                            if ancestors.len() >= MAX_DEPTH {
                                return Err(FsDenied::OutsideRoots);
                            }
                            let next_dir = cur_dir.open_subdir(&name).map_err(|_| FsDenied::OutsideRoots)?;
                            let next_in_procfs = Self::verify_opened_dir_fs(&next_dir)?;
                            ancestors.push((cur_dir, cur_in_procfs));
                            cur_dir = next_dir;
                            cur_path = next_path;
                            cur_in_procfs = next_in_procfs;
                        }
                        Err(e) if allow_missing && e.kind() == std::io::ErrorKind::NotFound => {
                            if cur_in_procfs {
                                return Err(FsDenied::OutsideRoots);
                            }
                            let mut tail = vec![name];
                            while let Some(rem) = queue.pop_front() {
                                match rem {
                                    LookupComp::Normal(seg) => tail.push(seg),
                                    LookupComp::Parent | LookupComp::Root => {
                                        return Err(FsDenied::Traversal);
                                    }
                                }
                            }
                            let anchor_path = self.check_within(cur_path)?;
                            let mut resolved = anchor_path.clone();
                            for seg in &tail {
                                if seg == ".." || seg == "." {
                                    return Err(FsDenied::Traversal);
                                }
                                Self::check_component_name(seg)?;
                                resolved.push(seg);
                                if self.is_blocked(&resolved) {
                                    return Err(FsDenied::OutsideRoots);
                                }
                            }
                            return Ok(WalkOutcome::Missing {
                                anchor: cur_dir,
                                anchor_path,
                                tail,
                                canonical: resolved,
                            });
                        }
                        Err(_) => return Err(FsDenied::OutsideRoots),
                    }
                }
            }
        }

        // Reached the end on `/` or after popping back to an ancestor via a
        // symlink target ending in `.` or `..`.
        let canonical = self.check_within(cur_path)?;
        if let Some((parent, _)) = ancestors.pop()
            && let Some(name) = canonical.file_name()
        {
            let meta = cur_dir.stat_self().map_err(|_| FsDenied::OutsideRoots)?;
            return Ok(WalkOutcome::Existing {
                parent,
                name: name.to_os_string(),
                meta,
                canonical,
            });
        }
        Ok(WalkOutcome::Root {
            dir: cur_dir,
            canonical,
        })
    }

    /// Opens an existing directory as a [`CapDir`] capability handle.
    pub fn open_dir(&self, requested: &str) -> Result<(CapDir, PathBuf), FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, false).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { dir, canonical } => {
                    Self::verify_opened_dir_fs(&dir).map_err(FsOpError::Denied)?;
                    Ok((dir, canonical))
                }
                WalkOutcome::Existing {
                    parent,
                    name,
                    meta,
                    canonical,
                } => {
                    if meta.kind != EntryKind::Dir {
                        return Err(FsOpError::Io(std::io::Error::new(
                            std::io::ErrorKind::NotADirectory,
                            "not a directory",
                        )));
                    }
                    let dir = parent.open_subdir(&name).map_err(map_cap_io_err)?;
                    Self::verify_opened_dir_fs(&dir).map_err(FsOpError::Denied)?;
                    Ok((dir, canonical))
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_existing(requested).map_err(FsOpError::Denied)?;
            let dir = CapDir::open_root(&canonical).map_err(FsOpError::Io)?;
            Ok((dir, canonical))
        }
    }

    /// Stats an existing path (following symlinks, matching `/fs/stat`).
    pub fn stat_path(&self, requested: &str) -> Result<EntryStat, FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, false).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { dir, canonical } => {
                    let meta = dir.stat_self().map_err(FsOpError::Io)?;
                    Ok(EntryStat {
                        name: canonical.to_string_lossy().into_owned(),
                        meta,
                        link_target: None,
                    })
                }
                WalkOutcome::Existing {
                    parent,
                    name,
                    meta,
                    canonical,
                } => {
                    let link_target = if meta.kind == EntryKind::Symlink {
                        parent.readlink(&name).ok()
                    } else {
                        None
                    };
                    let display = canonical
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_else(|| canonical.to_string_lossy().into_owned());
                    Ok(EntryStat {
                        name: display,
                        meta,
                        link_target,
                    })
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_existing(requested).map_err(FsOpError::Denied)?;
            let meta = match (canonical.parent(), canonical.file_name()) {
                (Some(parent), Some(name)) => CapDir::open_root(parent)
                    .and_then(|d| d.stat_nofollow(name))
                    .map_err(FsOpError::Io)?,
                _ => CapDir::open_root(&canonical)
                    .and_then(|d| d.stat_self())
                    .map_err(FsOpError::Io)?,
            };
            let display = canonical
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| canonical.to_string_lossy().into_owned());
            Ok(EntryStat {
                name: display,
                meta,
                link_target: None,
            })
        }
    }

    /// Opens an existing regular file for reading directly from its resolved
    /// parent [`CapDir`] (`O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` + `openat2` on
    /// Linux) and verifies the opened descriptor with [`Self::verify_opened_file`].
    pub fn open_read(&self, requested: &str) -> Result<(std::fs::File, EntryMeta), FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, false).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { .. } => Err(FsOpError::NotRegularFile),
                WalkOutcome::Existing {
                    parent,
                    name,
                    meta,
                    canonical,
                } => {
                    if meta.kind != EntryKind::File {
                        return Err(FsOpError::NotRegularFile);
                    }
                    let (file, opened_meta) = parent
                        .open_regular_read(&name)
                        .map_err(map_read_open_err)?;
                    self.verify_opened_file(&file, &canonical).map_err(FsOpError::Denied)?;
                    Ok((file, opened_meta))
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_existing(requested).map_err(FsOpError::Denied)?;
            let (Some(parent), Some(name)) = (canonical.parent(), canonical.file_name()) else {
                return Err(FsOpError::NotRegularFile);
            };
            let dir = CapDir::open_root(parent).map_err(FsOpError::Io)?;
            let (file, meta) = dir.open_regular_read(name).map_err(map_read_open_err)?;
            self.verify_opened_file(&file, &canonical).map_err(FsOpError::Denied)?;
            Ok((file, meta))
        }
    }

    /// Resolves the parent [`CapDir`] and leaf name for a write target.
    ///
    /// When `no_replace` is true, does not follow a final symlink so an
    /// occupied name (including a dangling symlink) is refused by the rename.
    pub fn open_write_target(&self, requested: &str, no_replace: bool) -> Result<ResolvedParent, FsOpError> {
        #[cfg(unix)]
        {
            let target = match self
                .walk_cap(requested, !no_replace, true)
                .map_err(FsOpError::Denied)?
            {
                WalkOutcome::Root { .. } => return Err(FsOpError::Denied(FsDenied::OutsideRoots)),
                WalkOutcome::Existing {
                    parent,
                    name,
                    canonical,
                    ..
                } => ResolvedParent {
                    parent,
                    name,
                    canonical,
                },
                WalkOutcome::Missing {
                    anchor,
                    tail,
                    canonical,
                    ..
                } => {
                    if tail.len() != 1 {
                        return Err(FsOpError::Io(std::io::Error::new(
                            std::io::ErrorKind::NotFound,
                            "parent directory does not exist",
                        )));
                    }
                    ResolvedParent {
                        parent: anchor,
                        name: tail.into_iter().next().expect("single tail element"),
                        canonical,
                    }
                }
            };
            if Self::is_procfs_dir(&target.parent) || is_proc_mount_or_fs(&target.canonical) {
                return Err(FsOpError::Denied(FsDenied::OutsideRoots));
            }
            Ok(target)
        }
        #[cfg(not(unix))]
        {
            let _ = no_replace;
            let canonical = self.resolve_new(requested).map_err(FsOpError::Denied)?;
            let (Some(parent), Some(name)) = (canonical.parent(), canonical.file_name()) else {
                return Err(FsOpError::Denied(FsDenied::OutsideRoots));
            };
            let dir = CapDir::open_root(parent).map_err(FsOpError::Io)?;
            Ok(ResolvedParent {
                parent: dir,
                name: name.to_os_string(),
                canonical,
            })
        }
    }

    /// Creates a directory and any missing parent components step-by-step via
    /// [`CapDir`], refusing symlinks or protected paths at every segment.
    pub fn create_dir_all(&self, requested: &str) -> Result<(), FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, true).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { .. } => Ok(()),
                WalkOutcome::Existing { meta, canonical, .. } => {
                    if is_proc_mount_or_fs(&canonical) {
                        return Err(FsOpError::Denied(FsDenied::OutsideRoots));
                    }
                    if meta.kind == EntryKind::Dir {
                        Ok(())
                    } else {
                        Err(FsOpError::Io(std::io::Error::new(
                            std::io::ErrorKind::AlreadyExists,
                            "path exists and is not a directory",
                        )))
                    }
                }
                WalkOutcome::Missing {
                    anchor,
                    anchor_path,
                    tail,
                    ..
                } => {
                    let mut cur = anchor;
                    let mut cur_path = anchor_path;
                    for seg in tail {
                        cur_path.push(&seg);
                        if self.is_blocked(&cur_path) {
                            return Err(FsOpError::Denied(FsDenied::OutsideRoots));
                        }
                        match cur.create_dir(&seg) {
                            Ok(()) => {}
                            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                            Err(e) => return Err(FsOpError::Io(e)),
                        }
                        cur = cur.open_subdir(&seg).map_err(map_cap_io_err)?;
                        Self::verify_opened_dir_fs(&cur).map_err(FsOpError::Denied)?;
                    }
                    Ok(())
                }
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_new(requested).map_err(FsOpError::Denied)?;
            std::fs::create_dir_all(&canonical).map_err(FsOpError::Io)
        }
    }

    /// Resolves and validates an existing entry (without following its final
    /// symlink) for removal, checking mutability and root protection.
    pub fn prepare_remove(&self, requested: &str) -> Result<ResolvedParent, FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, false, false).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { .. } => Err(FsOpError::Denied(FsDenied::OutsideRoots)),
                WalkOutcome::Existing {
                    parent,
                    name,
                    canonical,
                    ..
                } => {
                    self.check_mutable(&canonical).map_err(FsOpError::Denied)?;
                    if self.is_root_path(&canonical) || Self::is_procfs_dir(&parent) {
                        return Err(FsOpError::Denied(FsDenied::OutsideRoots));
                    }
                    Ok(ResolvedParent {
                        parent,
                        name,
                        canonical,
                    })
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_entry(requested).map_err(FsOpError::Denied)?;
            self.check_mutable(&canonical).map_err(FsOpError::Denied)?;
            if self.is_root_path(&canonical) {
                return Err(FsOpError::Denied(FsDenied::OutsideRoots));
            }
            let (Some(parent), Some(name)) = (canonical.parent(), canonical.file_name()) else {
                return Err(FsOpError::Denied(FsDenied::OutsideRoots));
            };
            let dir = CapDir::open_root(parent).map_err(FsOpError::Io)?;
            Ok(ResolvedParent {
                parent: dir,
                name: name.to_os_string(),
                canonical,
            })
        }
    }

    /// Resolves and validates both ends of a rename without following final
    /// symlinks, checking mutability on both ends and root protection on `from`.
    pub fn prepare_rename(
        &self,
        from: &str,
        to: &str,
    ) -> Result<(ResolvedParent, ResolvedParent), FsOpError> {
        let src = self.prepare_remove(from)?;
        let dst = self.open_write_target(to, true)?;
        self.check_mutable(&dst.canonical).map_err(FsOpError::Denied)?;
        if self.is_root_path(&dst.canonical) {
            return Err(FsOpError::Denied(FsDenied::OutsideRoots));
        }
        Ok((src, dst))
    }

    /// Changes Unix permission bits on a resolved path without following a
    /// concurrently swapped final symlink.
    pub fn chmod_path(&self, requested: &str, mode: u32) -> Result<(), FsOpError> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, false).map_err(FsOpError::Denied)? {
                WalkOutcome::Root { dir, canonical } => {
                    self.check_mutable(&canonical).map_err(FsOpError::Denied)?;
                    dir.chmod_self(mode).map_err(FsOpError::Io)
                }
                WalkOutcome::Existing {
                    parent,
                    name,
                    canonical,
                    ..
                } => {
                    self.check_mutable(&canonical).map_err(FsOpError::Denied)?;
                    if Self::is_procfs_dir(&parent) {
                        return Err(FsOpError::Denied(FsDenied::OutsideRoots));
                    }
                    parent.chmod_nofollow(&name, mode).map_err(map_cap_io_err)
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let canonical = self.resolve_existing(requested).map_err(FsOpError::Denied)?;
            self.check_mutable(&canonical).map_err(FsOpError::Denied)?;
            let _ = mode;
            Err(FsOpError::Io(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                "this platform has no file modes",
            )))
        }
    }

    /// Resolves a path that must already exist.
    ///
    /// Sensitive virtual paths (and symlinks hopping through them, such as
    /// `/proc/self/exe`, `/proc/self/cwd`, `/dev/fd/0`) are refused during
    /// traversal, and every symlink is followed so what is checked is where
    /// the path really lands.
    pub fn resolve_existing(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, false)? {
                WalkOutcome::Root { canonical, .. } | WalkOutcome::Existing { canonical, .. } => {
                    Ok(canonical)
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let path = Self::check_absolute(requested)?;
            let canonical = std::fs::canonicalize(&path).map_err(|_| FsDenied::OutsideRoots)?;
            self.check_within(canonical)
        }
    }

    /// Resolves an existing directory entry without following its final
    /// symlink. This is for operations such as remove and rename, which must
    /// mutate the link itself while still resolving and confining its parent.
    pub fn resolve_entry(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, false, false)? {
                WalkOutcome::Root { canonical, .. } | WalkOutcome::Existing { canonical, .. } => {
                    Ok(canonical)
                }
                WalkOutcome::Missing { .. } => unreachable!("allow_missing is false"),
            }
        }
        #[cfg(not(unix))]
        {
            let path = Self::check_absolute(requested)?;
            let Some(parent) = path.parent() else {
                return self.resolve_existing(requested);
            };
            let Some(name) = path.file_name() else {
                return self.resolve_existing(requested);
            };
            Self::check_component_name(name)?;
            let parent = std::fs::canonicalize(parent).map_err(|_| FsDenied::OutsideRoots)?;
            let mut resolved = self.check_within(parent)?;
            resolved.push(name);
            if self.is_blocked(&resolved) {
                return Err(FsDenied::OutsideRoots);
            }
            let meta = std::fs::symlink_metadata(&resolved).map_err(|_| FsDenied::OutsideRoots)?;
            if !meta.file_type().is_symlink() {
                let canonical = std::fs::canonicalize(&resolved).map_err(|_| FsDenied::OutsideRoots)?;
                return self.check_within(canonical);
            }
            Ok(resolved)
        }
    }

    /// Resolves a path that may not exist yet — a file about to be written, a
    /// directory about to be made, the far end of a rename.
    ///
    /// The deepest existing ancestor is resolved and the rest appended.
    /// The appended tail must be plain names: a `..` in it would undo the
    /// resolution that was just done.
    pub fn resolve_new(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        #[cfg(unix)]
        {
            match self.walk_cap(requested, true, true)? {
                WalkOutcome::Root { canonical, .. }
                | WalkOutcome::Existing { canonical, .. }
                | WalkOutcome::Missing { canonical, .. } => Ok(canonical),
            }
        }
        #[cfg(not(unix))]
        {
            let path = Self::check_absolute(requested)?;
            let mut tail = Vec::new();
            let mut cursor = path.as_path();
            let anchor = loop {
                if let Ok(canonical) = std::fs::canonicalize(cursor) {
                    break canonical;
                }
                match (cursor.file_name(), cursor.parent()) {
                    (Some(name), Some(parent)) => {
                        tail.push(name.to_os_string());
                        cursor = parent;
                    }
                    _ => return Err(FsDenied::OutsideRoots),
                }
            };
            let mut resolved = self.check_within(anchor)?;
            for name in tail.into_iter().rev() {
                if name == ".." || name == "." {
                    return Err(FsDenied::Traversal);
                }
                Self::check_component_name(&name)?;
                resolved.push(name);
                if self.is_blocked(&resolved) {
                    return Err(FsDenied::OutsideRoots);
                }
            }
            Ok(resolved)
        }
    }

    fn check_component_name(name: &OsStr) -> Result<(), FsDenied> {
        if name.as_encoded_bytes().contains(&0) {
            return Err(FsDenied::Traversal);
        }
        #[cfg(windows)]
        {
            let s = name.to_string_lossy();
            // Reject NTFS ADS / drive-colon syntax and Win32 stripped trailing
            // dots/spaces that can alias protected filenames or parent dirs.
            if s.contains(':') || s.ends_with('.') || s.ends_with(' ') {
                return Err(FsDenied::OutsideRoots);
            }
        }
        Ok(())
    }

    fn check_absolute(requested: &str) -> Result<PathBuf, FsDenied> {
        if requested.contains('\0') {
            return Err(FsDenied::Traversal);
        }
        let path = PathBuf::from(requested);
        if !path.is_absolute() {
            return Err(FsDenied::NotAbsolute);
        }
        // A `..` anywhere is refused up front rather than resolved. It is
        // never necessary — a client that knows where it wants to go can say
        // so — and refusing it keeps the two resolvers from having to agree
        // about what a partly-resolvable `..` means.
        for c in path.components() {
            match c {
                Component::ParentDir => return Err(FsDenied::Traversal),
                Component::Normal(name) => Self::check_component_name(name)?,
                _ => {}
            }
        }
        Ok(path)
    }

    /// Component-wise, not by string prefix: `/var/logs` is not inside
    /// `/var/log`, and a prefix comparison would say it is.
    ///
    /// The agent's own state — and process/kernel virtual memory paths such as
    /// `/proc/<pid>/mem` or `/dev/fd` — are refused here too, with the same
    /// answer as anything outside the roots: which of the two it was is nothing
    /// a caller needs to learn.
    fn check_within(&self, path: PathBuf) -> Result<PathBuf, FsDenied> {
        if self.is_blocked(&path) {
            return Err(FsDenied::OutsideRoots);
        }
        // Allow-list root matching stays exact on Unix so case-sensitive
        // filesystems never fail open to sibling directories with different
        // casing; Windows normalizes drive casing and `\\?\` verbatim prefixes.
        let within = self.roots.iter().any(|root| {
            #[cfg(windows)]
            {
                path_starts_with_ci(&path, root)
            }
            #[cfg(not(windows))]
            {
                path.starts_with(root)
            }
        });
        if within {
            Ok(path)
        } else {
            Err(FsDenied::OutsideRoots)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn protected_tree_prefix_covers_backup_siblings_and_holds_parent() {
        let tmp = tempfile::tempdir().unwrap();
        let cfg = tmp.path().join("server_box");
        std::fs::create_dir_all(&cfg).unwrap();
        let custom_cmds = cfg.join("custom_cmds");

        let mut protected = Protected::default();
        protected.tree_prefix(&custom_cmds);
        let roots = FsRoots::from_canonical(vec![std::fs::canonicalize(tmp.path()).unwrap()])
            .protecting(protected);

        let canon_cfg = std::fs::canonicalize(&cfg).unwrap();
        for blocked in [
            canon_cfg.join("custom_cmds"),
            canon_cfg.join("custom_cmds/00100_a"),
            canon_cfg.join("custom_cmds.bak"),
            canon_cfg.join("custom_cmds.bak/00100_a"),
            canon_cfg.join("custom_cmds.old/00100_a"),
            canon_cfg.join("custom_cmds.new/00100_a"),
            canon_cfg.join("custom_cmds.lock"),
            canon_cfg.join("CUSTOM_CMDS.BAK/00100_a"),
        ] {
            assert!(
                roots.resolve_new(blocked.to_str().unwrap()).is_err(),
                "must block {}",
                blocked.display()
            );
        }

        // Unrelated sibling in the same config directory stays reachable.
        let other = canon_cfg.join("notes.txt");
        assert!(roots.resolve_new(other.to_str().unwrap()).is_ok());
        // Renaming or removing the parent directory holding custom_cmds is blocked.
        assert!(roots.check_mutable(&canon_cfg).is_err());
    }

    #[test]
    fn protected_matching_is_case_insensitive_for_existing_and_new_entries() {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let secret = base.join("jwt.secret");
        std::fs::write(&secret, b"top-secret").unwrap();
        let stacks = base.join("stacks");
        std::fs::create_dir_all(stacks.join("app")).unwrap();

        let mut protected = Protected::default();
        protected.file(&secret);
        protected.file(&base.join("config.toml"));
        protected.in_each(&stacks, ".env");

        let roots = FsRoots::from_canonical(vec![base.clone()]).protecting(protected);

        // New paths with uppercase variants are refused.
        assert!(roots.resolve_new(base.join("CONFIG.TOML").to_str().unwrap()).is_err());
        assert!(roots.resolve_new(base.join("JWT.SECRET").to_str().unwrap()).is_err());
        assert!(roots.resolve_new(stacks.join("app/.ENV").to_str().unwrap()).is_err());
        // Subdirectories beneath non-existent protected file names are refused.
        assert!(roots.resolve_new(stacks.join("app/.env/sub").to_str().unwrap()).is_err());
        assert!(roots.resolve_new(base.join("config.toml.bak/sub").to_str().unwrap()).is_err());
        // Existing secret cannot be resolved via case variants through resolve_entry.
        assert!(roots.resolve_entry(base.join("JWT.SECRET").to_str().unwrap()).is_err());
        assert!(roots.resolve_entry(secret.to_str().unwrap()).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn sensitive_virtual_paths_are_blocked_and_hidden() {
        let roots = FsRoots::whole_filesystem();
        for blocked in [
            "/proc/self",
            "/proc/self/mem",
            "/proc/self/maps",
            "/proc/self/environ",
            "/proc/self/exe",
            "/proc/self/cwd",
            "/proc/self/fd/3",
            "/proc/thread-self/mem",
            "/proc/curproc/mem",
            "/proc/1/mem",
            "/proc/12345/environ",
            "/proc/kcore",
            "/proc/vmcore",
            "/proc/kallsyms",
            "/proc/keys",
            "/proc/kmsg",
            "/proc/iomem",
            "/proc/cpuinfo/sub",
            "/proc/sys/kernel/core_pattern",
            "/proc/sysrq-trigger",
            "/sys/kernel/debug",
            "/sys/kernel/debug/sched",
            "/sys/kernel/tracing",
            "/sys/kernel/tracing/trace",
            "/compat/linux/proc/self/mem",
            "/compat/linux/proc/1/maps",
            "/dev/fd",
            "/dev/fd/0",
            "/dev/fd/3",
            "/dev/stdin",
            "/dev/stdout",
            "/dev/stderr",
            "/dev/mem",
            "/dev/kmem",
            "/dev/port",
        ] {
            let p = Path::new(blocked);
            assert!(is_sensitive_virtual_path(p), "must block {blocked}");
            assert!(roots.hides(p), "must hide {blocked}");
            assert!(roots.check_mutable(p).is_err(), "must refuse mutation of {blocked}");
            assert_eq!(
                roots.resolve_existing(blocked),
                Err(FsDenied::OutsideRoots),
                "resolve_existing must block {blocked}"
            );
            assert_eq!(
                roots.resolve_new(blocked),
                Err(FsDenied::OutsideRoots),
                "resolve_new must block {blocked}"
            );
        }

        // Symlinks hopping through sensitive virtual paths must be refused
        // before canonicalisation, even when their final target is ordinary or
        // obscured behind `<symlink>/..` traversal.
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        for (name, target) in [
            ("to_proc_mem", "/proc/self/mem"),
            ("to_proc_cwd", "/proc/self/cwd"),
            ("to_proc_exe", "/proc/self/exe"),
            ("to_dev_fd", "/dev/fd/0"),
            ("to_dev_stdin", "/dev/stdin"),
        ] {
            let link = base.join(name);
            std::os::unix::fs::symlink(target, &link).unwrap();
            assert_eq!(
                roots.resolve_existing(link.to_str().unwrap()),
                Err(FsDenied::OutsideRoots),
                "symlink {name} -> {target} must be blocked"
            );
            // `resolve_entry` allows operating on the link itself (e.g. deleting it).
            assert!(
                roots.resolve_entry(link.to_str().unwrap()).is_ok(),
                "resolve_entry must allow deleting link {name} itself"
            );
        }

        // Two-hop `<symlink>/..` bypass: `a -> /proc/self/ns`, `b -> a/../exe`
        // must expand `a` before applying `..` and catch `/proc/self`.
        let hop_a = base.join("hop_a");
        let hop_b = base.join("hop_b");
        std::os::unix::fs::symlink("/proc/self/ns", &hop_a).unwrap();
        std::os::unix::fs::symlink("hop_a/../exe", &hop_b).unwrap();
        assert_eq!(roots.resolve_existing(hop_b.to_str().unwrap()), Err(FsDenied::OutsideRoots));
        // Parent symlink into a sensitive virtual path is rejected even by `resolve_entry`.
        assert_eq!(
            roots.resolve_entry(hop_a.join("mnt").to_str().unwrap()),
            Err(FsDenied::OutsideRoots)
        );

        // Legitimate symlink target using `<symlink>/..` inside the root must
        // resolve `alias` before applying `..` (matching kernel `path_resolution`).
        let real_sub = base.join("real").join("sub");
        std::fs::create_dir_all(&real_sub).unwrap();
        let real_item = base.join("real").join("item");
        std::fs::write(&real_item, b"ok").unwrap();
        let alias = base.join("alias");
        let item_link = base.join("item");
        std::os::unix::fs::symlink("real/sub", &alias).unwrap();
        std::os::unix::fs::symlink("alias/../item", &item_link).unwrap();
        let confined = FsRoots::from_canonical(vec![base.clone()]);
        assert_eq!(confined.resolve_existing(item_link.to_str().unwrap()), Ok(real_item.clone()));
        assert_eq!(confined.resolve_new(item_link.to_str().unwrap()), Ok(real_item));

        // Relative symlink reaching `/proc/self/mem` via `..` hops is rejected.
        let nested = base.join("nested");
        std::fs::create_dir_all(&nested).unwrap();
        let depth = nested.components().count();
        let rel_target = format!("{}proc/self/mem", "../".repeat(depth));
        let rel_link = nested.join("rel_proc");
        std::os::unix::fs::symlink(&rel_target, &rel_link).unwrap();
        assert_eq!(roots.resolve_existing(rel_link.to_str().unwrap()), Err(FsDenied::OutsideRoots));

        // Symlink loop (> 40 hops) fails closed with `OutsideRoots`.
        let loop_a = base.join("loop_a");
        let loop_b = base.join("loop_b");
        std::os::unix::fs::symlink(&loop_b, &loop_a).unwrap();
        std::os::unix::fs::symlink(&loop_a, &loop_b).unwrap();
        assert_eq!(roots.resolve_existing(loop_a.to_str().unwrap()), Err(FsDenied::OutsideRoots));

        // System-wide read-only procfs info and regular paths stay allowed.
        for allowed in [
            "/proc/cpuinfo",
            "/proc/meminfo",
            "/proc/uptime",
            "/proc/loadavg",
            "/proc/version",
            "/proc/stat",
            "/dev/null",
            "/tmp/1234/mem",
            "/var/log/syslog",
        ] {
            let p = Path::new(allowed);
            assert!(!is_static_sensitive_virtual_path(p), "must allow {allowed}");
        }

        assert_eq!(
            strip_deleted_suffix(Path::new("/proc/1/environ (deleted)")),
            Some(PathBuf::from("/proc/1/environ"))
        );
        assert_eq!(strip_deleted_suffix(Path::new("/tmp/normal")), None);
    }

    #[cfg(any(target_os = "linux", target_os = "android", target_os = "macos"))]
    #[test]
    fn verify_opened_file_enforces_protected_and_roots_on_live_fd() {
        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let allowed_dir = base.join("allowed");
        let outside_dir = base.join("outside");
        std::fs::create_dir_all(&allowed_dir).unwrap();
        std::fs::create_dir_all(&outside_dir).unwrap();

        let ok_file = allowed_dir.join("ok.txt");
        let secret_file = allowed_dir.join("jwt.secret");
        let outside_file = outside_dir.join("other.txt");
        std::fs::write(&ok_file, b"hello").unwrap();
        std::fs::write(&secret_file, b"secret").unwrap();
        std::fs::write(&outside_file, b"outside").unwrap();

        let mut protected = Protected::default();
        protected.file(&secret_file);
        let roots = FsRoots::from_canonical(vec![allowed_dir.clone()]).protecting(protected);

        let f_ok = std::fs::File::open(&ok_file).unwrap();
        assert!(roots.verify_opened_file(&f_ok, &ok_file).is_ok());

        // Disguised path claiming to be `ok_file` but backed by `jwt.secret` or out-of-root fd.
        let f_secret = std::fs::File::open(&secret_file).unwrap();
        assert_eq!(roots.verify_opened_file(&f_secret, &ok_file), Err(FsDenied::OutsideRoots));
        let f_outside = std::fs::File::open(&outside_file).unwrap();
        assert_eq!(roots.verify_opened_file(&f_outside, &ok_file), Err(FsDenied::OutsideRoots));
    }

    /// Asking once for the folder hides exactly what asking about each entry
    /// does, mounts of virtual file systems among them.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    #[test]
    fn a_listing_hides_what_each_entry_by_itself_would() {
        let roots = FsRoots::whole_filesystem();
        let tmp = tempfile::tempdir().unwrap();
        std::fs::write(tmp.path().join("a"), "a").unwrap();
        std::os::unix::fs::symlink("/proc/self/mem", tmp.path().join("link")).unwrap();
        let tmp = std::fs::canonicalize(tmp.path()).unwrap();
        for dir in [Path::new("/"), Path::new("/sys"), Path::new("/sys/kernel"), Path::new("/dev"), &tmp] {
            let Ok((open, path)) = roots.open_dir(dir.to_str().unwrap()) else { continue };
            let listed = FsRoots::listed(&open);
            for entry in open.list_names().unwrap() {
                let entry_path = path.join(&entry.name);
                let meta = open.stat_nofollow(&entry.name).ok();
                assert_eq!(
                    roots.hides_in_dir(&listed, &entry.name, &entry_path, meta.as_ref()),
                    roots.hides(&entry_path),
                    "{}",
                    entry_path.display()
                );
            }
        }
        // What is on another device is asked about.
        let (open, path) = roots.open_dir(tmp.to_str().unwrap()).unwrap();
        let mut elsewhere = open.stat_nofollow(OsStr::new("a")).unwrap();
        elsewhere.dev = elsewhere.dev.map(|d| d + 1);
        assert!(!roots.hides_in_dir(&FsRoots::listed(&open), OsStr::new("a"), &path.join("a"), Some(&elsewhere)));
    }

    #[cfg(unix)]
    #[test]
    fn cap_dir_ops_enforce_confinement_and_handle_symlinks_safely() {
        use std::io::{Read, Write};

        let tmp = tempfile::tempdir().unwrap();
        let base = std::fs::canonicalize(tmp.path()).unwrap();
        let root = base.join("root");
        let outside = base.join("outside");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("keep.txt"), b"outside").unwrap();
        let secret = root.join("jwt.secret");
        std::fs::write(&secret, b"secret").unwrap();

        let mut protected = Protected::default();
        protected.file(&secret);
        let roots = FsRoots::from_canonical(vec![root.clone()]).protecting(protected);

        // `create_dir_all` creates nested directories inside root, refuses escape
        // symlinks, and refuses creating beneath protected names.
        roots.create_dir_all(root.join("a/b/c").to_str().unwrap()).unwrap();
        assert!(root.join("a/b/c").is_dir());
        std::os::unix::fs::symlink(&outside, root.join("escape")).unwrap();
        assert!(matches!(
            roots.create_dir_all(root.join("escape/pwn").to_str().unwrap()),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));
        assert!(matches!(
            roots.create_dir_all(root.join("jwt.secret/sub").to_str().unwrap()),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // `open_write_target` distinguishes missing parent inside root (NotFound)
        // from missing parent outside root (Denied).
        assert!(matches!(
            roots.open_write_target(root.join("no_such/file.txt").to_str().unwrap(), false),
            Err(FsOpError::Io(e)) if e.kind() == std::io::ErrorKind::NotFound
        ));
        assert!(matches!(
            roots.open_write_target(outside.join("no_such/file.txt").to_str().unwrap(), false),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // Write + read + stat + chmod round trip through `CapDir`.
        let target = roots
            .open_write_target(root.join("a/note.txt").to_str().unwrap(), true)
            .unwrap();
        let mut wf = target.parent.create_new_file(&target.name, 0o600).unwrap();
        wf.write_all(b"cap-ok").unwrap();
        drop(wf);

        let (mut rf, rmeta) = roots.open_read(root.join("a/note.txt").to_str().unwrap()).unwrap();
        assert_eq!(rmeta.len, 6);
        let mut content = String::new();
        rf.read_to_string(&mut content).unwrap();
        assert_eq!(content, "cap-ok");

        // `open_dir` on a file returns NotADirectory.
        assert!(matches!(
            roots.open_dir(root.join("a/note.txt").to_str().unwrap()),
            Err(FsOpError::Io(e)) if e.kind() == std::io::ErrorKind::NotADirectory
        ));

        // `chmod_path` updates non-protected file and refuses protected file.
        roots.chmod_path(root.join("a/note.txt").to_str().unwrap(), 0o640).unwrap();
        let st = roots.stat_path(root.join("a/note.txt").to_str().unwrap()).unwrap();
        assert_eq!(st.meta.mode.map(|m| m & 0o7777), Some(0o640));
        assert!(matches!(
            roots.chmod_path(secret.to_str().unwrap(), 0o644),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // `prepare_rename` with `no_replace` refuses a dangling symlink target.
        let dangling = root.join("a/dangling");
        std::os::unix::fs::symlink(root.join("a/nonexistent"), &dangling).unwrap();
        let (src, dst) = roots
            .prepare_rename(
                root.join("a/note.txt").to_str().unwrap(),
                dangling.to_str().unwrap(),
            )
            .unwrap();
        assert_eq!(
            src.parent
                .rename_to(&src.name, &dst.parent, &dst.name, true)
                .unwrap_err()
                .kind(),
            std::io::ErrorKind::AlreadyExists
        );

        // Symlink to `.` resolves back to its directory via ancestor stack.
        let dot_link = root.join("a/self_dot");
        std::os::unix::fs::symlink(".", &dot_link).unwrap();
        assert_eq!(roots.resolve_existing(dot_link.to_str().unwrap()), Ok(root.join("a")));

        // Symlink inside a protected tree pointing back to an allowed file
        // must be refused before entering the protected tree.
        let cmds = root.join("custom_cmds");
        std::fs::create_dir_all(&cmds).unwrap();
        let allowed_file = root.join("allowed.txt");
        std::fs::write(&allowed_file, b"ok").unwrap();
        let link_inside_protected = cmds.join("escape_out");
        std::os::unix::fs::symlink(&allowed_file, &link_inside_protected).unwrap();
        let mut prot2 = Protected::default();
        prot2.tree(&cmds);
        let roots2 = FsRoots::from_canonical(vec![root.clone()]).protecting(prot2);
        assert_eq!(
            roots2.resolve_existing(link_inside_protected.to_str().unwrap()),
            Err(FsDenied::OutsideRoots)
        );
        assert!(matches!(
            roots2.open_read(link_inside_protected.to_str().unwrap()),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // Trailing `/` or `/.` on a regular file is refused (both directly and
        // through a final symlink target), while `dir/`, `dir/.`, and
        // `alias/x` (where `alias -> dir/`) continue to work.
        for bad_file_dir in [
            format!("{}/", allowed_file.display()),
            format!("{}/.", allowed_file.display()),
        ] {
            assert_eq!(roots2.resolve_existing(&bad_file_dir), Err(FsDenied::OutsideRoots));
            assert!(matches!(
                roots2.open_read(&bad_file_dir),
                Err(FsOpError::Denied(FsDenied::OutsideRoots))
            ));
        }
        let real_dir = root.join("real_dir");
        std::fs::create_dir_all(&real_dir).unwrap();
        let nested_file = real_dir.join("x.txt");
        std::fs::write(&nested_file, b"x").unwrap();

        assert_eq!(
            roots2.resolve_existing(&format!("{}/", real_dir.display())),
            Ok(real_dir.clone())
        );
        assert_eq!(
            roots2.resolve_existing(&format!("{}/.", real_dir.display())),
            Ok(real_dir.clone())
        );

        let link_file_slash = root.join("link_file_slash");
        std::os::unix::fs::symlink(format!("{}/", allowed_file.display()), &link_file_slash).unwrap();
        let link_file_dot = root.join("link_file_dot");
        std::os::unix::fs::symlink(format!("{}/.", allowed_file.display()), &link_file_dot).unwrap();
        assert_eq!(
            roots2.resolve_existing(link_file_slash.to_str().unwrap()),
            Err(FsDenied::OutsideRoots)
        );
        assert_eq!(
            roots2.resolve_existing(link_file_dot.to_str().unwrap()),
            Err(FsDenied::OutsideRoots)
        );

        let dir_alias_slash = root.join("dir_alias_slash");
        std::os::unix::fs::symlink(format!("{}/", real_dir.display()), &dir_alias_slash).unwrap();
        assert_eq!(
            roots2.resolve_existing(dir_alias_slash.join("x.txt").to_str().unwrap()),
            Ok(nested_file)
        );

        let sym_to_dir = root.join("sym_to_dir");
        std::os::unix::fs::symlink(&real_dir, &sym_to_dir).unwrap();
        for sym_dir_req in [
            format!("{}/", sym_to_dir.display()),
            format!("{}/.", sym_to_dir.display()),
        ] {
            assert_eq!(roots2.resolve_entry(&sym_dir_req), Err(FsDenied::OutsideRoots));
            assert!(matches!(
                roots2.prepare_remove(&sym_dir_req),
                Err(FsOpError::Denied(FsDenied::OutsideRoots))
            ));
            assert_eq!(roots2.resolve_existing(&sym_dir_req), Ok(real_dir.clone()));
        }

        // Mutating `/proc` mount root itself is refused even though listing is allowed.
        let whole = FsRoots::whole_filesystem();
        assert_eq!(whole.check_mutable(Path::new("/proc")), Err(FsDenied::OutsideRoots));
        assert!(matches!(
            whole.open_write_target("/proc", false),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));
        assert!(matches!(
            whole.prepare_remove("/proc"),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));
        assert!(matches!(
            whole.chmod_path("/proc", 0o755),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // Removing an ordinary symlink pointing to `/proc/cpuinfo` acts on the
        // link itself and must be permitted by `prepare_remove`.
        let link_to_proc = root.join("cpu_link");
        std::os::unix::fs::symlink("/proc/cpuinfo", &link_to_proc).unwrap();
        let rm_link = whole.prepare_remove(link_to_proc.to_str().unwrap()).unwrap();
        rm_link.parent.remove_entry(&rm_link.name, false).unwrap();
        assert!(std::fs::symlink_metadata(&link_to_proc).is_err());

        // Renaming onto a configured root is refused.
        let other_root = base.join("root2");
        std::fs::create_dir_all(&other_root).unwrap();
        let multi = FsRoots::from_canonical(vec![root.clone(), other_root.clone()]);
        assert!(matches!(
            multi.prepare_rename(allowed_file.to_str().unwrap(), other_root.to_str().unwrap()),
            Err(FsOpError::Denied(FsDenied::OutsideRoots))
        ));

        // Recursive removal via `CapDir` never follows symlinks inside the tree.
        std::os::unix::fs::symlink(&outside, root.join("a/b/escape_out")).unwrap();
        let doomed = roots.prepare_remove(root.join("a").to_str().unwrap()).unwrap();
        doomed.parent.remove_entry(&doomed.name, true).unwrap();
        assert!(!root.join("a").exists());
        assert_eq!(std::fs::read(outside.join("keep.txt")).unwrap(), b"outside");
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    #[test]
    fn linux_proc_self_is_refused_while_cpuinfo_remains_readable() {
        let roots = FsRoots::whole_filesystem();
        for blocked in [
            "/proc/self/mem",
            "/proc/self/maps",
            "/proc/self/environ",
            "/proc/self/exe",
            "/proc/self/cwd",
            "/dev/fd/0",
            "/dev/stdin",
        ] {
            assert_eq!(roots.resolve_existing(blocked), Err(FsDenied::OutsideRoots), "{blocked}");
        }
        assert_eq!(
            roots.resolve_existing(&format!("/proc/{}/mem", std::process::id())),
            Err(FsDenied::OutsideRoots)
        );
        assert!(roots.resolve_existing("/proc/cpuinfo").is_ok());
        // Symlink alias to `/proc` must allow permitted files after expansion
        // while still blocking sensitive entries.
        let tmp = tempfile::tempdir().unwrap();
        let proc_alias = std::fs::canonicalize(tmp.path()).unwrap().join("proc_alias");
        std::os::unix::fs::symlink("/proc", &proc_alias).unwrap();
        assert_eq!(
            roots.resolve_existing(proc_alias.join("cpuinfo").to_str().unwrap()),
            Ok(PathBuf::from("/proc/cpuinfo"))
        );
        assert_eq!(
            roots.resolve_existing(proc_alias.join("self/mem").to_str().unwrap()),
            Err(FsDenied::OutsideRoots)
        );
        let cpuinfo = std::fs::File::open("/proc/cpuinfo").unwrap();
        assert!(roots.verify_opened_file(&cpuinfo, Path::new("/proc/cpuinfo")).is_ok());
        if let Ok(maps) = std::fs::File::open("/proc/self/maps") {
            assert_eq!(
                roots.verify_opened_file(&maps, Path::new("/tmp/disguised")),
                Err(FsDenied::OutsideRoots)
            );
        }
    }
}
