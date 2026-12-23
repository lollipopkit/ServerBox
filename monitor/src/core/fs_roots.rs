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

    /// Whether a directory listing should leave out [path] — an entry of a
    /// directory already resolved, so canonical but for its own name.
    pub fn hides(&self, path: &Path) -> bool {
        self.protected.covers(path)
    }

    /// Refuses [path] — already resolved — when renaming, removing or
    /// chmod-ing it would move or remove the agent's own state.
    pub fn check_mutable(&self, path: &Path) -> Result<(), FsDenied> {
        if self.protected.holds(path) {
            Err(FsDenied::OutsideRoots)
        } else {
            Ok(())
        }
    }

    pub fn is_empty(&self) -> bool {
        self.roots.is_empty()
    }

    pub fn as_slice(&self) -> &[PathBuf] {
        &self.roots
    }

    /// Resolves a path that must already exist.
    ///
    /// Every symlink is followed first, so what is checked is where the path
    /// really lands rather than what it was spelled as.
    pub fn resolve_existing(&self, requested: &str) -> Result<PathBuf, FsDenied> {
        let path = Self::check_absolute(requested)?;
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
        if self.protected.covers(&resolved) {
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
            if self.protected.covers(&resolved) {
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
    /// The agent's own state is refused here too, with the same answer as
    /// anything outside the roots: which of the two it was is nothing a
    /// caller needs to learn.
    fn check_within(&self, path: PathBuf) -> Result<PathBuf, FsDenied> {
        if self.protected.covers(&path) {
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
}
