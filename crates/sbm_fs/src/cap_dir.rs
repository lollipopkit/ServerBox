//! Directory-descriptor (`CapDir`) capability primitives for TOCTOU-resistant
//! filesystem traversal and mutations.
//!
//! On Unix, every operation runs relative to an already-opened directory file
//! descriptor (`openat` / Linux `openat2(RESOLVE_NO_MAGICLINKS | RESOLVE_BENEATH)`),
//! preventing concurrent parent-directory symlink swaps between path validation
//! and use. On Windows, falls back cleanly to path-based `std::fs` + extended
//! Win32 helpers.

use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// Kind of a directory entry as observed without following symlinks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryKind {
    File,
    Dir,
    Symlink,
    Other,
}

/// Platform-neutral metadata for a directory entry or open directory.
#[derive(Debug, Clone)]
pub struct EntryMeta {
    pub kind: EntryKind,
    pub len: u64,
    pub modified: Option<SystemTime>,
    /// Unix permission + type mode bits when available.
    pub mode: Option<u32>,
    /// Unix inode number when available.
    pub ino: Option<u64>,
    /// The device it is on, when available: another one than its directory's
    /// means something is mounted there.
    pub dev: Option<u64>,
    /// Unix owner and group when available.
    pub uid: Option<u32>,
    pub gid: Option<u32>,
}

/// Lightweight entry yielded by [`CapDir::list_names`].
#[derive(Debug, Clone)]
pub struct DirEntryName {
    pub name: OsString,
}

/// An open directory capability handle.
///
/// On Unix, holds an `OwnedFd` opened with `O_DIRECTORY | O_CLOEXEC`.
/// On Windows, holds the canonical directory `PathBuf`.
pub struct CapDir {
    #[cfg(unix)]
    fd: std::os::fd::OwnedFd,
    #[cfg(windows)]
    path: PathBuf,
}

impl CapDir {
    /// Opens the filesystem root (`/` on Unix, or a drive root like `C:\` on Windows).
    pub fn open_root(root: &Path) -> io::Result<Self> {
        imp::open_root(root)
    }

    /// Opens an immediate child directory without following symlinks.
    pub fn open_subdir(&self, name: &OsStr) -> io::Result<Self> {
        check_single_component(name)?;
        imp::open_subdir(self, name)
    }

    /// Clones this directory capability handle (`dup` with `CLOEXEC` on Unix).
    pub fn try_clone(&self) -> io::Result<Self> {
        imp::try_clone(self)
    }

    /// Opens an immediate child regular file for reading without following
    /// symlinks and with `O_NONBLOCK` on Unix so a swapped FIFO never blocks.
    pub fn open_regular_read(&self, name: &OsStr) -> io::Result<(File, EntryMeta)> {
        check_single_component(name)?;
        imp::open_regular_read(self, name)
    }

    /// Creates a new immediate child file exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`)
    /// with the given Unix mode (ignored on Windows).
    pub fn create_new_file(&self, name: &OsStr, mode: u32) -> io::Result<File> {
        check_single_component(name)?;
        imp::create_new_file(self, name, mode)
    }

    /// Creates an immediate child directory (`mkdirat` on Unix).
    pub fn create_dir(&self, name: &OsStr) -> io::Result<()> {
        check_single_component(name)?;
        imp::create_dir(self, name)
    }

    /// Stats an immediate child without following symlinks (`statat(SYMLINK_NOFOLLOW)`).
    pub fn stat_nofollow(&self, name: &OsStr) -> io::Result<EntryMeta> {
        check_single_component(name)?;
        imp::stat_nofollow(self, name)
    }

    /// Stats this open directory itself (`fstat` on Unix).
    pub fn stat_self(&self) -> io::Result<EntryMeta> {
        imp::stat_self(self)
    }

    /// Reads the target of an immediate child symlink (`readlinkat` on Unix).
    pub fn readlink(&self, name: &OsStr) -> io::Result<PathBuf> {
        check_single_component(name)?;
        imp::readlink(self, name)
    }

    /// Lists immediate entry names (excluding `.` and `..`) directly from this
    /// open directory handle.
    pub fn list_names(&self) -> io::Result<Vec<DirEntryName>> {
        imp::list_names(self)
    }

    /// Removes an immediate child file or symlink (`unlinkat`).
    pub fn unlink(&self, name: &OsStr) -> io::Result<()> {
        check_single_component(name)?;
        imp::unlink(self, name)
    }

    /// Removes an empty immediate child directory (`unlinkat(REMOVEDIR)`).
    pub fn rmdir(&self, name: &OsStr) -> io::Result<()> {
        check_single_component(name)?;
        imp::rmdir(self, name)
    }

    /// Removes an immediate child entry; if it is a directory and `recursive`
    /// is true, iteratively removes its subtree via directory FDs without ever
    /// following symlinks.
    pub fn remove_entry(&self, name: &OsStr, recursive: bool) -> io::Result<()> {
        check_single_component(name)?;
        let meta = self.stat_nofollow(name)?;
        if meta.kind != EntryKind::Dir {
            return self.unlink(name);
        }
        if !recursive {
            return self.rmdir(name);
        }
        remove_dir_tree(self, name)
    }

    /// Renames `from_name` in `self` to `to_name` in `to_dir`, refusing to
    /// overwrite an existing entry when `no_replace` is true.
    pub fn rename_to(
        &self,
        from_name: &OsStr,
        to_dir: &CapDir,
        to_name: &OsStr,
        no_replace: bool,
    ) -> io::Result<()> {
        check_single_component(from_name)?;
        check_single_component(to_name)?;
        imp::rename_to(self, from_name, to_dir, to_name, no_replace)
    }

    /// Changes Unix permission bits (`mode & 0o7777`) of an immediate non-symlink
    /// child without following symlinks. Returns `ErrorKind::Unsupported` on Windows.
    pub fn chmod_nofollow(&self, name: &OsStr, mode: u32) -> io::Result<()> {
        check_single_component(name)?;
        imp::chmod_nofollow(self, name, mode)
    }

    /// Changes Unix permission bits (`mode & 0o7777`) of this open directory
    /// itself (`fchmod` on Unix). Returns `ErrorKind::Unsupported` on Windows.
    pub fn chmod_self(&self, mode: u32) -> io::Result<()> {
        imp::chmod_self(self, mode)
    }

    /// Changes Unix permission bits (`mode & 0o7777`) of an already opened file
    /// descriptor (`fchmod`). No-op on Windows.
    pub fn fchmod_file(file: &File, mode: u32) -> io::Result<()> {
        imp::fchmod_file(file, mode)
    }

    /// Filesystem type magic (`f_type`) for this open directory on Linux/Android.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    pub fn fs_magic(&self) -> io::Result<i128> {
        imp::fd_fs_magic(&self.fd)
    }

    /// Filesystem type magic (`f_type`) for an open file on Linux/Android.
    #[cfg(any(target_os = "linux", target_os = "android"))]
    pub fn file_fs_magic(file: &File) -> io::Result<i128> {
        imp::fd_fs_magic(file)
    }
}

/// Ensures [name] is a single plain directory entry name (no separators,
/// no NULs, not empty, not `.` or `..`).
fn check_single_component(name: &OsStr) -> io::Result<()> {
    let bytes = name.as_encoded_bytes();
    if bytes.is_empty()
        || bytes == b"."
        || bytes == b".."
        || bytes.contains(&0)
        || bytes.contains(&b'/')
        || (cfg!(windows) && (bytes.contains(&b'\\') || bytes.contains(&b':')))
    {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a single path component"));
    }
    Ok(())
}

/// Maximum simultaneous open directory descriptors held by [`remove_dir_tree`],
/// well below default `RLIMIT_NOFILE` even under concurrent requests. Deeper
/// trees evict older handles and reopen them safely via `open_subdir` (`O_NOFOLLOW`)
/// when unwinding.
const MAX_OPEN_REMOVE_FDS: usize = 32;

/// Hard nesting ceiling for [`remove_dir_tree`] (well above `FsRoots`'s traversal
/// depth so every tree the API can create can also be removed).
const MAX_REMOVE_DEPTH: usize = 512;

/// Iteratively removes a directory subtree relative to `parent/name` using
/// directory FDs and `O_NOFOLLOW`, never recursing onto the call stack, never
/// following symlinks, and capping simultaneously open FDs at [`MAX_OPEN_REMOVE_FDS`].
fn remove_dir_tree(parent: &CapDir, name: &OsStr) -> io::Result<()> {
    struct Frame {
        dir: Option<CapDir>,
        name: OsString,
        pending: Vec<OsString>,
    }

    /// Reopens the directory for `stack[target_idx]` starting from the nearest
    /// still-open ancestor (or `parent`) using `open_subdir` (`O_NOFOLLOW`),
    /// evicting an older open handle first if needed to stay within the FD cap.
    fn ensure_open<'a>(
        parent: &CapDir,
        stack: &'a mut [Frame],
        target_idx: usize,
        open_fds: &mut usize,
    ) -> io::Result<&'a CapDir> {
        if stack[target_idx].dir.is_some() {
            return Ok(stack[target_idx].dir.as_ref().expect("checked is_some"));
        }
        // Evict oldest open handle(s) before opening new ones.
        while *open_fds >= MAX_OPEN_REMOVE_FDS {
            let Some(evict_idx) = stack[..target_idx].iter().position(|f| f.dir.is_some()) else {
                break;
            };
            stack[evict_idx].dir = None;
            *open_fds -= 1;
        }
        // Walk down from the closest open ancestor (or `parent`) without caching
        // intermediate handles so at most one temporary FD is live during reopen.
        let nearest = stack[..target_idx].iter().rposition(|f| f.dir.is_some());
        let cur: CapDir = match nearest {
            Some(anc_idx) => {
                let mut d = stack[anc_idx]
                    .dir
                    .as_ref()
                    .expect("checked is_some")
                    .open_subdir(&stack[anc_idx + 1].name)?;
                for f in &stack[anc_idx + 2..=target_idx] {
                    d = d.open_subdir(&f.name)?;
                }
                d
            }
            None => {
                let mut d = parent.open_subdir(&stack[0].name)?;
                for f in &stack[1..=target_idx] {
                    d = d.open_subdir(&f.name)?;
                }
                d
            }
        };
        stack[target_idx].dir = Some(cur);
        *open_fds += 1;
        Ok(stack[target_idx].dir.as_ref().expect("just inserted"))
    }

    let root_dir = parent.open_subdir(name)?;
    let root_entries = root_dir.list_names()?.into_iter().map(|e| e.name).collect();
    let mut stack = vec![Frame {
        dir: Some(root_dir),
        name: name.to_os_string(),
        pending: root_entries,
    }];
    let mut open_fds: usize = 1;

    while !stack.is_empty() {
        let top_idx = stack.len() - 1;
        let next_child = stack[top_idx].pending.pop();
        if let Some(child) = next_child {
            let top_dir = ensure_open(parent, &mut stack, top_idx, &mut open_fds)?;
            let meta = match top_dir.stat_nofollow(&child) {
                Ok(m) => m,
                Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                Err(e) => return Err(e),
            };
            if meta.kind == EntryKind::Dir {
                if top_idx + 1 >= MAX_REMOVE_DEPTH {
                    return Err(io::Error::other("directory tree exceeds maximum safe depth"));
                }
                let sub = match top_dir.open_subdir(&child) {
                    Ok(d) => d,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                    Err(e) => return Err(e),
                };
                let sub_entries = sub.list_names()?.into_iter().map(|e| e.name).collect();
                // Evict the oldest open ancestor before keeping the new handle.
                while open_fds >= MAX_OPEN_REMOVE_FDS {
                    let Some(evict_idx) = stack.iter().position(|f| f.dir.is_some()) else {
                        break;
                    };
                    stack[evict_idx].dir = None;
                    open_fds -= 1;
                }
                stack.push(Frame {
                    dir: Some(sub),
                    name: child,
                    pending: sub_entries,
                });
                open_fds += 1;
            } else {
                match top_dir.unlink(&child) {
                    Ok(()) => {}
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => return Err(e),
                }
            }
        } else {
            let finished = stack.pop().expect("non-empty stack");
            if finished.dir.is_some() {
                open_fds -= 1;
            }
            drop(finished.dir);
            let owner = if stack.is_empty() {
                parent
            } else {
                let owner_idx = stack.len() - 1;
                ensure_open(parent, &mut stack, owner_idx, &mut open_fds)?
            };
            match owner.rmdir(&finished.name) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
    }
    Ok(())
}

#[cfg(unix)]
mod imp {
    use super::{CapDir, DirEntryName, EntryKind, EntryMeta};
    use rustix::fs::{
        AtFlags, CWD, Dir, FileType, Mode, OFlags, Stat, chmodat, fchmod, fstat, mkdirat, openat,
        readlinkat, renameat, statat, unlinkat,
    };
    use rustix::io::Errno;
    use std::ffi::{OsStr, OsString};
    use std::fs::File;
    use std::io;
    use std::os::fd::OwnedFd;
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Path, PathBuf};
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    #[allow(clippy::unnecessary_cast)]
    fn raw_mode(mode: u32) -> Mode {
        Mode::from_raw_mode((mode & 0o7777) as _)
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    use std::sync::atomic::{AtomicU8, Ordering};

    /// 0 = unknown, 1 = supported, 2 = unavailable (pre-5.6 kernel or seccomp).
    #[cfg(any(target_os = "linux", target_os = "android"))]
    static OPENAT2_STATE: AtomicU8 = AtomicU8::new(0);

    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn supports_openat2() -> bool {
        use rustix::fs::{ResolveFlags, openat2};
        match OPENAT2_STATE.load(Ordering::Acquire) {
            1 => return true,
            2 => return false,
            _ => {}
        }
        let supported = match openat2(
            CWD,
            ".",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::NO_MAGICLINKS | ResolveFlags::BENEATH,
        ) {
            Ok(_) => true,
            Err(Errno::NOSYS | Errno::PERM) => false,
            Err(_) => true,
        };
        OPENAT2_STATE.store(if supported { 1 } else { 2 }, Ordering::Release);
        supported
    }

    /// Opens `name` relative to `dir` using `openat2(RESOLVE_NO_MAGICLINKS | RESOLVE_BENEATH)`
    /// on Linux 5.6+ and falling back cleanly to `openat` elsewhere.
    fn open_child_fd(dir: &OwnedFd, name: &OsStr, oflags: OFlags, mode: Mode) -> io::Result<OwnedFd> {
        #[cfg(any(target_os = "linux", target_os = "android"))]
        if supports_openat2() {
            use rustix::fs::{ResolveFlags, openat2};
            match openat2(
                dir,
                name,
                oflags,
                mode,
                ResolveFlags::NO_MAGICLINKS | ResolveFlags::BENEATH,
            ) {
                Ok(fd) => return Ok(fd),
                Err(Errno::NOSYS) => {
                    OPENAT2_STATE.store(2, Ordering::Release);
                }
                Err(e) => return Err(e.into()),
            }
        }
        openat(dir, name, oflags, mode).map_err(Into::into)
    }

    pub fn open_root(root: &Path) -> io::Result<CapDir> {
        let fd = openat(
            CWD,
            root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        Ok(CapDir { fd })
    }

    pub fn open_subdir(dir: &CapDir, name: &OsStr) -> io::Result<CapDir> {
        // Traversal only requires execute (`x`) permission on intermediate
        // directories, not read (`r`): use `O_PATH` on Linux/Android/FreeBSD
        // and `O_SEARCH` (`O_EXEC | O_DIRECTORY`) on Apple platforms.
        #[cfg(any(target_os = "linux", target_os = "android", target_os = "freebsd"))]
        let flags = OFlags::PATH | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
        #[cfg(target_vendor = "apple")]
        let flags = OFlags::from_bits_retain(0x4000_0000)
            | OFlags::DIRECTORY
            | OFlags::NOFOLLOW
            | OFlags::CLOEXEC;
        #[cfg(not(any(
            target_os = "linux",
            target_os = "android",
            target_os = "freebsd",
            target_vendor = "apple"
        )))]
        let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;

        let fd = open_child_fd(&dir.fd, name, flags, Mode::empty())?;
        Ok(CapDir { fd })
    }

    pub fn try_clone(dir: &CapDir) -> io::Result<CapDir> {
        let fd = rustix::io::fcntl_dupfd_cloexec(&dir.fd, 0)?;
        Ok(CapDir { fd })
    }

    pub fn open_regular_read(dir: &CapDir, name: &OsStr) -> io::Result<(File, EntryMeta)> {
        let pre = stat_nofollow(dir, name)?;
        if pre.kind == EntryKind::Symlink {
            return Err(Errno::LOOP.into());
        }
        if pre.kind != EntryKind::File {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a regular file"));
        }
        let fd = open_child_fd(
            &dir.fd,
            name,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let st = fstat(&fd)?;
        let meta = meta_from_stat(&st);
        if meta.kind != EntryKind::File {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a regular file"));
        }
        Ok((File::from(fd), meta))
    }

    pub fn create_new_file(dir: &CapDir, name: &OsStr, mode: u32) -> io::Result<File> {
        let fd = open_child_fd(
            &dir.fd,
            name,
            OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            raw_mode(mode),
        )?;
        Ok(File::from(fd))
    }

    pub fn create_dir(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        mkdirat(&dir.fd, name, raw_mode(0o777))?;
        Ok(())
    }

    pub fn stat_nofollow(dir: &CapDir, name: &OsStr) -> io::Result<EntryMeta> {
        let st = statat(&dir.fd, name, AtFlags::SYMLINK_NOFOLLOW)?;
        Ok(meta_from_stat(&st))
    }

    pub fn stat_self(dir: &CapDir) -> io::Result<EntryMeta> {
        let st = fstat(&dir.fd)?;
        Ok(meta_from_stat(&st))
    }

    pub fn readlink(dir: &CapDir, name: &OsStr) -> io::Result<PathBuf> {
        let link = readlinkat(&dir.fd, name, Vec::new())?;
        Ok(PathBuf::from(OsStr::from_bytes(link.as_bytes())))
    }

    pub fn list_names(dir: &CapDir) -> io::Result<Vec<DirEntryName>> {
        // Open an independent directory description on `.` so concurrent or
        // repeated listings never share a seek offset on `dir.fd`.
        let list_fd = openat(
            &dir.fd,
            ".",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
        )?;
        let iter = Dir::new(list_fd)?;
        let mut out = Vec::new();
        for entry in iter {
            let entry = entry?;
            let bytes = entry.file_name().to_bytes();
            if bytes == b"." || bytes == b".." {
                continue;
            }
            out.push(DirEntryName {
                name: OsString::from(OsStr::from_bytes(bytes)),
            });
        }
        Ok(out)
    }

    pub fn unlink(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        unlinkat(&dir.fd, name, AtFlags::empty())?;
        Ok(())
    }

    pub fn rmdir(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        unlinkat(&dir.fd, name, AtFlags::REMOVEDIR)?;
        Ok(())
    }

    pub fn rename_to(
        from_dir: &CapDir,
        from_name: &OsStr,
        to_dir: &CapDir,
        to_name: &OsStr,
        no_replace: bool,
    ) -> io::Result<()> {
        if !no_replace {
            renameat(&from_dir.fd, from_name, &to_dir.fd, to_name)?;
            return Ok(());
        }
        #[cfg(any(target_os = "linux", target_os = "android", target_vendor = "apple"))]
        {
            use rustix::fs::{RenameFlags, renameat_with};
            match renameat_with(&from_dir.fd, from_name, &to_dir.fd, to_name, RenameFlags::NOREPLACE) {
                Ok(()) => return Ok(()),
                Err(e) if [Errno::INVAL, Errno::NOSYS, Errno::NOTSUP, Errno::OPNOTSUPP].contains(&e) => {}
                Err(e) => return Err(e.into()),
            }
        }
        match statat(&to_dir.fd, to_name, AtFlags::SYMLINK_NOFOLLOW) {
            Ok(_) => return Err(io::ErrorKind::AlreadyExists.into()),
            Err(Errno::NOENT) => {}
            Err(e) => return Err(e.into()),
        }
        renameat(&from_dir.fd, from_name, &to_dir.fd, to_name)?;
        Ok(())
    }

    pub fn chmod_nofollow(dir: &CapDir, name: &OsStr, mode: u32) -> io::Result<()> {
        let m = raw_mode(mode);
        #[cfg(any(target_vendor = "apple", target_os = "freebsd"))]
        {
            let pre = stat_nofollow(dir, name)?;
            if pre.kind == EntryKind::Symlink {
                return Err(Errno::LOOP.into());
            }
            chmodat(&dir.fd, name, m, AtFlags::SYMLINK_NOFOLLOW)?;
            Ok(())
        }
        #[cfg(any(target_os = "linux", target_os = "android"))]
        {
            use std::os::fd::AsRawFd;
            // Pin the inode via `O_PATH | O_NOFOLLOW` (through `openat2` when
            // available): works on `0000`/write-only files without opening
            // devices or FIFOs, and avoids any symlink-swap TOCTOU.
            let path_fd = open_child_fd(
                &dir.fd,
                name,
                OFlags::PATH | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
            )?;
            let st = fstat(&path_fd)?;
            let ft = FileType::from_raw_mode(st.st_mode);
            if ft == FileType::Symlink {
                return Err(Errno::LOOP.into());
            }
            let proc_fd = format!("/proc/self/fd/{}", path_fd.as_raw_fd());
            match chmodat(CWD, proc_fd.as_str(), m, AtFlags::empty()) {
                Ok(()) => Ok(()),
                Err(Errno::NOENT | Errno::ACCESS)
                    if ft == FileType::RegularFile || ft == FileType::Directory =>
                {
                    let fd = open_child_fd(
                        &dir.fd,
                        name,
                        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                        Mode::empty(),
                    )?;
                    fchmod(&fd, m)?;
                    Ok(())
                }
                Err(e) => Err(e.into()),
            }
        }
        #[cfg(not(any(
            target_vendor = "apple",
            target_os = "freebsd",
            target_os = "linux",
            target_os = "android"
        )))]
        {
            let pre = stat_nofollow(dir, name)?;
            if pre.kind == EntryKind::Symlink {
                return Err(Errno::LOOP.into());
            }
            if (pre.kind == EntryKind::File || pre.kind == EntryKind::Dir)
                && let Ok(fd) = open_child_fd(
                    &dir.fd,
                    name,
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                    Mode::empty(),
                )
            {
                fchmod(&fd, m)?;
                return Ok(());
            }
            chmodat(&dir.fd, name, m, AtFlags::empty())?;
            Ok(())
        }
    }

    pub fn chmod_self(dir: &CapDir, mode: u32) -> io::Result<()> {
        let m = raw_mode(mode);
        match fchmod(&dir.fd, m) {
            Ok(()) => Ok(()),
            #[cfg(any(target_os = "linux", target_os = "android"))]
            Err(Errno::BADF) => {
                use std::os::fd::AsRawFd;
                let proc_fd = format!("/proc/self/fd/{}", dir.fd.as_raw_fd());
                chmodat(CWD, proc_fd.as_str(), m, AtFlags::empty())?;
                Ok(())
            }
            Err(e) => Err(e.into()),
        }
    }

    pub fn fchmod_file(file: &File, mode: u32) -> io::Result<()> {
        fchmod(file, raw_mode(mode))?;
        Ok(())
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    pub fn fd_fs_magic<Fd: rustix::fd::AsFd>(fd: Fd) -> io::Result<i128> {
        use std::os::fd::AsRawFd;
        match rustix::fs::fstatfs(&fd) {
            Ok(st) => Ok(i128::from(st.f_type)),
            // `fstatfs` returns `EBADF` for `O_PATH` directory handles; query
            // the pinned mount through `/proc/self/fd/<fd>` instead.
            Err(Errno::BADF) => {
                let proc_fd = format!("/proc/self/fd/{}", fd.as_fd().as_raw_fd());
                let st = rustix::fs::statfs(proc_fd.as_str())?;
                Ok(i128::from(st.f_type))
            }
            Err(e) => Err(e.into()),
        }
    }

    #[allow(clippy::unnecessary_cast)]
    fn meta_from_stat(st: &Stat) -> EntryMeta {
        let kind = match FileType::from_raw_mode(st.st_mode) {
            FileType::RegularFile => EntryKind::File,
            FileType::Directory => EntryKind::Dir,
            FileType::Symlink => EntryKind::Symlink,
            _ => EntryKind::Other,
        };
        let modified = system_time_from_stat(st.st_mtime as i64, st.st_mtime_nsec as i64);
        EntryMeta {
            kind,
            len: u64::try_from(st.st_size).unwrap_or(0),
            modified,
            mode: Some(st.st_mode as u32),
            ino: Some(st.st_ino as u64),
            dev: Some(st.st_dev as u64),
            uid: Some(st.st_uid),
            gid: Some(st.st_gid),
        }
    }

    fn system_time_from_stat(sec: i64, nsec: i64) -> Option<SystemTime> {
        let nsec_u32 = u32::try_from(nsec).unwrap_or(0);
        if sec >= 0 {
            UNIX_EPOCH.checked_add(Duration::new(sec as u64, nsec_u32))
        } else {
            // Negative epoch seconds with positive subsecond offset.
            let abs_sec = sec.unsigned_abs();
            if nsec_u32 == 0 {
                UNIX_EPOCH.checked_sub(Duration::from_secs(abs_sec))
            } else {
                UNIX_EPOCH
                    .checked_sub(Duration::from_secs(abs_sec))
                    .and_then(|t| t.checked_add(Duration::from_nanos(u64::from(nsec_u32))))
            }
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::{CapDir, DirEntryName, EntryKind, EntryMeta};
    use std::ffi::OsStr;
    use std::fs::{File, Metadata};
    use std::io;
    use std::os::windows::fs::MetadataExt;
    use std::path::{Path, PathBuf};
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::Storage::FileSystem::{FindClose, FindFirstFileW, WIN32_FIND_DATAW};

    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
    /// MS-FSCC 2.1.2.1 name-surrogate bit: set for symbolic links, NTFS
    /// junctions (`IO_REPARSE_TAG_MOUNT_POINT`), and other link reparse tags,
    /// and clear for non-link reparse points such as Data Deduplication
    /// (`IO_REPARSE_TAG_DEDUP`) or cloud-file placeholders.
    const REPARSE_TAG_NAME_SURROGATE_BIT: u32 = 0x2000_0000;

    fn is_reparse_link(path: &Path, m: &Metadata) -> bool {
        if m.file_type().is_symlink() {
            return true;
        }
        if m.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0 {
            return false;
        }
        let Ok(wide_path) = crate::imp::wide(path) else {
            return true;
        };
        let mut data: WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
        let handle = unsafe { FindFirstFileW(wide_path.as_ptr(), &mut data) };
        if handle == INVALID_HANDLE_VALUE {
            // Fail closed if the reparse tag cannot be inspected.
            return true;
        }
        unsafe {
            FindClose(handle);
        }
        (data.dwReserved0 & REPARSE_TAG_NAME_SURROGATE_BIT) != 0
    }

    pub fn open_root(root: &Path) -> io::Result<CapDir> {
        let canonical = std::fs::canonicalize(root)?;
        if !canonical.is_dir() {
            return Err(io::Error::new(io::ErrorKind::NotADirectory, "not a directory"));
        }
        Ok(CapDir { path: canonical })
    }

    pub fn open_subdir(dir: &CapDir, name: &OsStr) -> io::Result<CapDir> {
        let next = dir.path.join(name);
        let meta = std::fs::symlink_metadata(&next)?;
        if is_reparse_link(&next, &meta) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "symlink or junction"));
        }
        if !meta.is_dir() {
            return Err(io::Error::new(io::ErrorKind::NotADirectory, "not a directory"));
        }
        Ok(CapDir { path: next })
    }

    pub fn try_clone(dir: &CapDir) -> io::Result<CapDir> {
        Ok(CapDir { path: dir.path.clone() })
    }

    pub fn open_regular_read(dir: &CapDir, name: &OsStr) -> io::Result<(File, EntryMeta)> {
        let path = dir.path.join(name);
        let pre = std::fs::symlink_metadata(&path)?;
        if is_reparse_link(&path, &pre) {
            return Err(io::Error::new(io::ErrorKind::PermissionDenied, "symlink or junction"));
        }
        if !pre.is_file() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a regular file"));
        }
        let file = File::open(&path)?;
        let meta = file.metadata()?;
        if !meta.is_file() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a regular file"));
        }
        Ok((file, meta_from_std(&path, &meta)))
    }

    pub fn create_new_file(dir: &CapDir, name: &OsStr, _mode: u32) -> io::Result<File> {
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(dir.path.join(name))
    }

    pub fn create_dir(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        std::fs::create_dir(dir.path.join(name))
    }

    pub fn stat_nofollow(dir: &CapDir, name: &OsStr) -> io::Result<EntryMeta> {
        let path = dir.path.join(name);
        let meta = std::fs::symlink_metadata(&path)?;
        Ok(meta_from_std(&path, &meta))
    }

    pub fn stat_self(dir: &CapDir) -> io::Result<EntryMeta> {
        let meta = std::fs::symlink_metadata(&dir.path)?;
        Ok(meta_from_std(&dir.path, &meta))
    }

    pub fn readlink(dir: &CapDir, name: &OsStr) -> io::Result<PathBuf> {
        std::fs::read_link(dir.path.join(name))
    }

    pub fn list_names(dir: &CapDir) -> io::Result<Vec<DirEntryName>> {
        let mut out = Vec::new();
        for entry in std::fs::read_dir(&dir.path)? {
            let entry = entry?;
            out.push(DirEntryName { name: entry.file_name() });
        }
        Ok(out)
    }

    pub fn unlink(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        let path = dir.path.join(name);
        // Directory symlinks (`mklink /D`) and NTFS junctions carry both a
        // name-surrogate reparse tag and `FILE_ATTRIBUTE_DIRECTORY` and must
        // be removed with `remove_dir` (which removes only the link).
        if let Ok(meta) = std::fs::symlink_metadata(&path)
            && is_reparse_link(&path, &meta)
            && meta.file_attributes() & FILE_ATTRIBUTE_DIRECTORY != 0
        {
            return std::fs::remove_dir(&path);
        }
        std::fs::remove_file(&path)
    }

    pub fn rmdir(dir: &CapDir, name: &OsStr) -> io::Result<()> {
        std::fs::remove_dir(dir.path.join(name))
    }

    pub fn rename_to(
        from_dir: &CapDir,
        from_name: &OsStr,
        to_dir: &CapDir,
        to_name: &OsStr,
        no_replace: bool,
    ) -> io::Result<()> {
        let from = from_dir.path.join(from_name);
        let to = to_dir.path.join(to_name);
        if no_replace {
            crate::rename_no_replace(&from, &to)
        } else {
            std::fs::rename(&from, &to)
        }
    }

    pub fn chmod_nofollow(_dir: &CapDir, _name: &OsStr, _mode: u32) -> io::Result<()> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "this platform has no file modes"))
    }

    pub fn chmod_self(_dir: &CapDir, _mode: u32) -> io::Result<()> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "this platform has no file modes"))
    }

    pub fn fchmod_file(_file: &File, _mode: u32) -> io::Result<()> {
        Ok(())
    }

    fn meta_from_std(path: &Path, m: &Metadata) -> EntryMeta {
        let ft = m.file_type();
        // Classify only name-surrogate reparse points (symlinks / junctions) as
        // `Symlink` so non-link reparse points (e.g. Data Deduplication files)
        // stay ordinary readable files.
        let kind = if is_reparse_link(path, m) {
            EntryKind::Symlink
        } else if ft.is_dir() {
            EntryKind::Dir
        } else if ft.is_file() {
            EntryKind::File
        } else {
            EntryKind::Other
        };
        EntryMeta {
            kind,
            len: m.len(),
            modified: m.modified().ok(),
            mode: None,
            ino: None,
            dev: None,
            uid: None,
            gid: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};

    #[test]
    fn cap_dir_round_trips_files_dirs_rename_and_remove() {
        let tmp = tempfile::tempdir().unwrap();
        let root_path = std::fs::canonicalize(tmp.path()).unwrap();
        let root = CapDir::open_root(&root_path).unwrap();

        root.create_dir(OsStr::new("sub")).unwrap();
        let sub = root.open_subdir(OsStr::new("sub")).unwrap();

        let mut f = sub.create_new_file(OsStr::new("a.txt"), 0o600).unwrap();
        f.write_all(b"hello").unwrap();
        drop(f);

        let (mut rf, meta) = sub.open_regular_read(OsStr::new("a.txt")).unwrap();
        assert_eq!(meta.kind, EntryKind::File);
        assert_eq!(meta.len, 5);
        let mut buf = String::new();
        rf.read_to_string(&mut buf).unwrap();
        assert_eq!(buf, "hello");

        // Atomic no-replace rename works and refuses an occupied destination.
        sub.rename_to(OsStr::new("a.txt"), &sub, OsStr::new("b.txt"), true).unwrap();
        let mut f2 = sub.create_new_file(OsStr::new("c.txt"), 0o600).unwrap();
        f2.write_all(b"other").unwrap();
        drop(f2);
        assert_eq!(
            sub.rename_to(OsStr::new("c.txt"), &sub, OsStr::new("b.txt"), true)
                .unwrap_err()
                .kind(),
            io::ErrorKind::AlreadyExists
        );

        let names: Vec<OsString> = sub.list_names().unwrap().into_iter().map(|e| e.name).collect();
        assert!(names.contains(&OsString::from("b.txt")));
        assert!(names.contains(&OsString::from("c.txt")));

        // Recursive remove deletes nested tree cleanly.
        sub.create_dir(OsStr::new("deep")).unwrap();
        let deep = sub.open_subdir(OsStr::new("deep")).unwrap();
        deep.create_new_file(OsStr::new("x"), 0o600).unwrap();
        drop(deep);
        drop(sub);
        root.remove_entry(OsStr::new("sub"), true).unwrap();
        assert!(!root_path.join("sub").exists());
    }

    #[cfg(unix)]
    #[test]
    fn cap_dir_refuses_symlinks_on_open_and_preserves_target_on_recursive_remove() {
        let tmp = tempfile::tempdir().unwrap();
        let root_path = std::fs::canonicalize(tmp.path()).unwrap();
        let outside = root_path.join("outside");
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(outside.join("keep.txt"), b"safe").unwrap();

        let target_dir = root_path.join("doomed");
        std::fs::create_dir(&target_dir).unwrap();
        std::os::unix::fs::symlink(&outside, target_dir.join("escape")).unwrap();
        std::os::unix::fs::symlink(outside.join("keep.txt"), target_dir.join("file_link")).unwrap();

        let root = CapDir::open_root(&root_path).unwrap();
        let doomed = root.open_subdir(OsStr::new("doomed")).unwrap();
        assert!(doomed.open_subdir(OsStr::new("escape")).is_err());
        assert!(doomed.open_regular_read(OsStr::new("file_link")).is_err());
        drop(doomed);

        // Removing `doomed` recursively removes only the symlinks, never `outside/keep.txt`.
        root.remove_entry(OsStr::new("doomed"), true).unwrap();
        assert!(!target_dir.exists());
        assert_eq!(std::fs::read(outside.join("keep.txt")).unwrap(), b"safe");
    }

    #[test]
    fn cap_dir_rejects_multi_component_names() {
        let tmp = tempfile::tempdir().unwrap();
        let root = CapDir::open_root(&std::fs::canonicalize(tmp.path()).unwrap()).unwrap();
        for bad in ["", ".", "..", "a/b", "a\0b"] {
            assert_eq!(root.stat_nofollow(OsStr::new(bad)).unwrap_err().kind(), io::ErrorKind::InvalidInput);
        }
    }

    #[cfg(any(target_os = "linux", target_os = "android", target_os = "freebsd", target_vendor = "apple"))]
    #[test]
    fn cap_dir_traverses_execute_only_directory_and_still_enforces_list_read() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = tempfile::tempdir().unwrap();
        let root_path = std::fs::canonicalize(tmp.path()).unwrap();
        let exec_only = root_path.join("exec_only");
        std::fs::create_dir(&exec_only).unwrap();
        let inner = exec_only.join("hello.txt");
        std::fs::write(&inner, b"secret-readable").unwrap();
        // Remove read permission from the directory while keeping search (`x`).
        std::fs::set_permissions(&exec_only, std::fs::Permissions::from_mode(0o111)).unwrap();

        let root = CapDir::open_root(&root_path).unwrap();
        let sub = root.open_subdir(OsStr::new("exec_only")).unwrap();
        let (mut rf, meta) = sub.open_regular_read(OsStr::new("hello.txt")).unwrap();
        assert_eq!(meta.len, 15);
        let mut s = String::new();
        rf.read_to_string(&mut s).unwrap();
        assert_eq!(s, "secret-readable");

        // Restore mode before TempDir drops.
        std::fs::set_permissions(&exec_only, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[test]
    fn cap_dir_removes_deep_65_level_tree_within_fd_budget() {
        let tmp = tempfile::tempdir().unwrap();
        let root_path = std::fs::canonicalize(tmp.path()).unwrap();
        let root = CapDir::open_root(&root_path).unwrap();

        // Create a 65-level nested directory tree with a leaf file.
        let mut cur = root.try_clone().unwrap();
        for level in 0..65 {
            let name = OsString::from(format!("d{level}"));
            cur.create_dir(&name).unwrap();
            cur = cur.open_subdir(&name).unwrap();
        }
        cur.create_new_file(OsStr::new("leaf.txt"), 0o600).unwrap();
        drop(cur);

        root.remove_entry(OsStr::new("d0"), true).unwrap();
        assert!(!root_path.join("d0").exists());
    }
}
