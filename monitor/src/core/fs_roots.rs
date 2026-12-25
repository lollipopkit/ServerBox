//! Where `/api/v1/fs/*` resolves a path, and what it never reaches.
//!
//! The file API reads and writes as the system account the agent runs as,
//! like its shell: what that account may reach is the boundary, and the
//! operating system enforces it. Two things are this module's:
//!
//! 1. A request path is resolved to a **canonical** path — every symlink
//!    followed, every `..` refused — before anything is done with it, so
//!    what is checked is where the path really lands.
//! 2. The agent's own state — its database, `jwt.secret`, `config.toml`, its
//!    TLS key, the custom-commands directory — is never reached, whatever the
//!    path. Each of those is a way past the password: the JWT secret signs a
//!    token, a custom command runs on every status cycle. See [`Protected`].
//!
//! ## What this does not defend against
//!
//! Resolution and use are two steps, so a symlink swapped in between them
//! would be followed — the classic TOCTOU. Closing that needs `openat` with
//! `O_NOFOLLOW` at every component, which is not portable across the platforms
//! monitor runs on. It matters only for the protected state: anything else a
//! swapped link reaches, the account could reach anyway.

use crate::utils::lock::RwLockExt;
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
    name.to_str().is_some_and(|s| PROC_SAFE_FILES.contains(&s))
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

/// Walks [path] left-to-right following POSIX/kernel `path_lookupat` semantics
/// (up to 40 symlink hops) *before* `canonicalize` so magic symlinks such as
/// `/proc/self/exe`, `/proc/self/cwd`, `/proc/self/fd/N`, `/dev/fd/0`, or
/// multi-hop symlinks (including `<symlink>/..` targets) are rejected before
/// they resolve to an ordinary path outside procfs/devfs.
#[cfg(unix)]
fn reject_sensitive_hops(path: &Path, follow_final: bool) -> Result<(), FsDenied> {
    use std::collections::VecDeque;
    const MAX_HOPS: usize = 40;

    let mut queue = VecDeque::new();
    push_components_front(&mut queue, path);

    let mut cur = PathBuf::new();
    let mut hops = 0usize;
    let mut missing = false;
    while let Some(comp) = queue.pop_front() {
        match comp {
            LookupComp::Root => {
                cur.clear();
                cur.push("/");
                missing = false;
            }
            LookupComp::Parent => {
                // `cur` is always symlink-free because every preceding normal
                // component was already expanded, matching kernel `..` semantics.
                cur.pop();
            }
            LookupComp::Normal(name) => {
                cur.push(&name);
                if is_sensitive_virtual_path(&cur) {
                    return Err(FsDenied::OutsideRoots);
                }
                if missing || (!follow_final && queue.is_empty()) {
                    continue;
                }
                match std::fs::symlink_metadata(&cur) {
                    Ok(meta) if meta.file_type().is_symlink() => {
                        hops += 1;
                        if hops > MAX_HOPS {
                            return Err(FsDenied::OutsideRoots);
                        }
                        let target = std::fs::read_link(&cur).map_err(|_| FsDenied::OutsideRoots)?;
                        if target.is_absolute() {
                            cur.clear();
                        } else {
                            cur.pop();
                        }
                        push_components_front(&mut queue, &target);
                    }
                    Ok(_) => {}
                    Err(_) => {
                        // Target does not exist (e.g. dangling link or `/proc` on macOS):
                        // keep scanning remaining components so dangling links into
                        // sensitive virtual paths are still rejected.
                        missing = true;
                    }
                }
            }
        }
    }
    Ok(())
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

    /// Refuses [path] — already resolved — when renaming, removing or
    /// chmod-ing it would move or remove the agent's own state.
    pub fn check_mutable(&self, path: &Path) -> Result<(), FsDenied> {
        if self.protected.holds(path) || is_sensitive_virtual_path(path) {
            Err(FsDenied::OutsideRoots)
        } else {
            Ok(())
        }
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
            let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
            let fs_kind = if unsafe { libc::fstatfs(fd, &mut stat) } == 0 {
                Some(classify_fs_magic(i128::from(stat.f_type)))
            } else {
                None
            };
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

    /// Resolves a path that must already exist.
    ///
    /// Sensitive virtual paths (and symlinks hopping through them, such as
    /// `/proc/self/exe`, `/proc/self/cwd`, `/dev/fd/0`) are refused *before*
    /// canonicalisation, and every symlink is then followed so what is checked
    /// is where the path really lands.
    pub fn resolve_existing(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        let path = Self::check_absolute(requested)?;
        #[cfg(unix)]
        reject_sensitive_hops(&path, true)?;
        let canonical = std::fs::canonicalize(&path).map_err(|_| {
            // Deliberately not distinguishing "not there" from "cannot be
            // reached": saying which would let a caller outside the roots map
            // the filesystem one 404 at a time.
            FsDenied::OutsideRoots
        })?;
        self.check_within(canonical)
    }

    /// Resolves an existing directory entry without following its final
    /// symlink. This is for operations such as remove and rename, which must
    /// mutate the link itself while still resolving and confining its parent.
    pub fn resolve_entry(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        let path = Self::check_absolute(requested)?;
        #[cfg(unix)]
        reject_sensitive_hops(&path, false)?;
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
            // Canonicalize non-symlinks so case-insensitive filesystems and
            // Windows 8.3 short names resolve to their true on-disk name before
            // re-checking `Protected` and roots.
            let canonical = std::fs::canonicalize(&resolved).map_err(|_| FsDenied::OutsideRoots)?;
            return self.check_within(canonical);
        }
        Ok(resolved)
    }

    /// Resolves a path that may not exist yet — a file about to be written, a
    /// directory about to be made, the far end of a rename.
    ///
    /// The deepest existing ancestor is canonicalised and the rest appended,
    /// which is the only way to check something that cannot be resolved yet.
    /// The appended tail must be plain names: a `..` in it would undo the
    /// resolution that was just done.
    pub fn resolve_new(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        let path = Self::check_absolute(requested)?;
        #[cfg(unix)]
        reject_sensitive_hops(&path, true)?;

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
                // Walked off the top without finding anything real. Only
                // reachable when even `/` cannot be canonicalised.
                _ => return Err(FsDenied::OutsideRoots),
            }
        };

        // Built from the anchor outwards, so nothing in the tail can climb
        // back out of it; check `Protected` at every step so no intermediate
        // protected filename (like `.env` or `config.toml.bak`) can be created
        // as a directory.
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
