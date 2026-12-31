//! `/api/v1/fs/*` — list, read, write and rearrange files as the system
//! account the agent runs as.
//!
//! The app's third file backend. It already browses a server's files over SFTP
//! whenever it can reach sshd, so this endpoint exists for a host running the
//! agent with no reachable sshd, and for the panel.
//!
//! **Every path goes through `core::fs_roots`**, which resolves it through
//! open directory descriptors (`sbm_fs::cap_dir::CapDir` on Unix) and refuses
//! the agent's own state. Nothing in this file interprets a path itself; if a
//! handler here takes a `&str` from a client and hands it to `tokio::fs`
//! without going through [`FsRoots`], that is the bug.
//! What the account may not read or write, the operating system refuses.

use crate::api::WebError;
use sbm_fs::cap_dir::{CapDir, EntryKind, EntryMeta};
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::path::Path;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use futures::StreamExt;
use ntex::util::Bytes;
use ntex::web::{self, HttpRequest, HttpResponse};
use sbm_app_runtime::guards::{GuardedAction, Objection};
use serde::{Deserialize, Serialize};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

use super::server::AppState;
use super::ws::audit::{Action, Event, Kind, Outcome, client_ip};
use crate::apps::guards;
use crate::utils::secrets::random_hex;
use crate::core::fs_roots::{EntryStat, FsDenied, FsOpError, FsRoots, ResolvedParent};

/// How much of a file is read per chunk. The same 32 KiB the SFTP path uses,
/// for the same reason: big enough that the per-chunk overhead disappears,
/// small enough that a slow reader does not park megabytes in a buffer.
const CHUNK: usize = 32 * 1024;

/// Held from a write's version check to its rename, and by `remove` and
/// `rename`: the steps in this agent that replace or take away a file. One
/// lock for all paths because it is held for a stat and a rename, never for an
/// upload, so contention is not worth a lock per path.
static REPLACE: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[derive(Serialize)]
struct EntryView {
    name: String,
    /// `file` | `dir` | `link` | `other`, matching the app's `FileKind`.
    kind: &'static str,
    /// Null where the platform did not say, which the app renders as "no
    /// size" rather than as zero.
    size: Option<u64>,
    /// Seconds since the epoch, as SFTP reports them, so the app's two
    /// backends need no second unit.
    modified: Option<i64>,
    /// Permission bits only — no type bits. The app's `FileEntry.mode` is
    /// defined the same way, so `chmod` can take it back unchanged.
    mode: Option<u32>,
    /// Where a link points, unresolved. Null for anything else.
    link_target: Option<String>,
    /// An opaque token for this exact state of the file, for a write's
    /// `if_version`: the modification time in nanoseconds plus the size. A
    /// whole second is coarse enough that two writes inside one get past a
    /// guard built on it. Null where the platform does not say.
    version: Option<String>,
}

#[derive(Deserialize)]
pub struct PathQuery {
    path: String,
    /// Byte to start reading at, so an interrupted read can be resumed.
    #[serde(default)]
    offset: Option<u64>,
}

#[derive(Deserialize)]
pub struct WriteQuery {
    path: String,
    /// The `version` the caller last saw for this path, as the listing or
    /// `stat` reported it. Present only for an edit that read the file first: a
    /// plain upload states nothing and overwrites.
    #[serde(default)]
    if_version: Option<String>,
    /// Refuse, with 409 `exists`, a destination that is there when the write
    /// lands, rather than replace it.
    #[serde(default)]
    no_replace: bool,
}

#[derive(Deserialize)]
pub struct PathBody {
    path: String,
}

#[derive(Deserialize)]
pub struct RemoveBody {
    path: String,
    #[serde(default)]
    recursive: bool,
}

#[derive(Deserialize)]
pub struct RenameBody {
    from: String,
    to: String,
    /// As [`WriteQuery::no_replace`].
    #[serde(default)]
    no_replace: bool,
}

#[derive(Deserialize)]
pub struct ChmodBody {
    path: String,
    /// Octal permission bits as a number — `0o755` is 493.
    mode: u32,
}

async fn record_fs(state: &AppState, remote_ip: Option<String>, action: &str, subject: &str) {
    Event::new(Kind::Fs, Action::Open, Outcome::Ok)
        .remote_ip(remote_ip)
        .subject(format!("{action} {subject}"))
        .record(&state.db)
        .await;
}

/// Whether the installed apps let [path], as the machine names it, be deleted; a
/// refusal is recorded.
async fn deletable(state: &Arc<AppState>, remote_ip: Option<String>, path: &Path) -> Result<(), Vec<Objection>> {
    let path = exposed_path(path);
    let subject = format!("remove {path}");
    let answer = guards::check(state, &GuardedAction::FileDelete(vec![path])).await;
    if let Err(objections) = &answer {
        Event::new(Kind::Fs, Action::Denied, Outcome::Denied)
            .remote_ip(remote_ip)
            .subject(subject)
            .detail(guards::ids(objections))
            .record(&state.db)
            .await;
    }
    answer
}

/// Authorises the request and reports why not.
///
/// Every handler starts here. Re-checked per request rather than trusted from
/// the capabilities the client was told earlier, for the same reason `/exec`
/// re-checks: that answer is a UI hint, and the UI is not a boundary.
fn request_ip(req: &HttpRequest, state: &AppState) -> Option<String> {
    client_ip(req, &state.trusted_proxies)
}

async fn admit(
    req: &HttpRequest,
    state: &Arc<AppState>,
    action: &str,
    subject: &str,
) -> Result<(), HttpResponse> {
    super::machine::gate_as(Kind::Fs, req, state, action).await?;
    // Logged by what was asked for, before it is attempted: an operation that
    // kills the agent still has to appear here.
    record_fs(state, request_ip(req, state), action, subject).await;
    Ok(())
}

/// Turns a refusal into a response.
///
/// 403 for every kind of refusal, with the same body: telling a caller that a
/// path exists but is out of bounds, as against not existing, would let
/// somebody map the filesystem one status code at a time.
fn denied(e: FsDenied) -> HttpResponse {
    HttpResponse::Forbidden().json(&serde_json::json!({ "error": e.to_string() }))
}

fn failed(e: std::io::Error) -> HttpResponse {
    match e.kind() {
        std::io::ErrorKind::NotFound => {
            HttpResponse::NotFound().json(&serde_json::json!({ "error": "not found" }))
        }
        std::io::ErrorKind::PermissionDenied => {
            HttpResponse::Forbidden().json(&serde_json::json!({ "error": "permission denied" }))
        }
        // A file asked to be listed (a path typed by hand): the caller's
        // mistake, said as such so it can open the file instead.
        std::io::ErrorKind::NotADirectory => {
            HttpResponse::BadRequest().json(&serde_json::json!({ "error": "not_a_directory" }))
        }
        std::io::ErrorKind::Unsupported => {
            HttpResponse::NotImplemented().json(&serde_json::json!({ "error": e.to_string() }))
        }
        _ => {
            HttpResponse::InternalServerError().json(&serde_json::json!({ "error": e.to_string() }))
        }
    }
}

fn op_failed(e: FsOpError) -> HttpResponse {
    match e {
        FsOpError::Denied(d) => denied(d),
        FsOpError::NotRegularFile => {
            HttpResponse::BadRequest().json(&serde_json::json!({ "error": "not a regular file" }))
        }
        FsOpError::Io(io) => failed(io),
    }
}

fn op_err_string(e: FsOpError) -> String {
    match e {
        FsOpError::Denied(d) => d.to_string(),
        FsOpError::NotRegularFile => "not a regular file".into(),
        FsOpError::Io(io) => io.to_string(),
    }
}

fn visible_roots(roots: &FsRoots) -> Vec<String> {
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .and_then(|home| std::fs::canonicalize(home).ok())
        .filter(|home| !roots.hides(home));
    // Once each: an account without a home of its own has `/` for one.
    let mut shown: Vec<String> = Vec::new();
    for path in home.iter().chain(roots.as_slice()).map(|p| exposed_path(p)) {
        if !shown.contains(&path) {
            shown.push(path);
        }
    }
    shown
}

/// Where a file browser starts: the account's home directory, then the
/// filesystem's roots (`/`, or each drive on Windows).
pub async fn roots(
    req: HttpRequest,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "roots", "").await {
        return Ok(res);
    }
    let st = state.clone();
    let roots = match tokio::task::spawn_blocking(move || visible_roots(&st.remote_access.fs.roots)).await {
        Ok(roots) => roots,
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };
    Ok(HttpResponse::Ok().json(&serde_json::json!({ "roots": roots })))
}

/// Opens [raw_path] as a [`CapDir`], lists its entries, filters out protected
/// state, sensitive virtual paths, and in-progress staging files, and stats
/// each visible entry directly against the open directory FD on a blocking
/// thread.
fn list_entry_views(roots: &FsRoots, raw_path: &str) -> Result<Vec<EntryView>, FsOpError> {
    let (dir, dir_path) = roots.open_dir(raw_path)?;
    let listed = FsRoots::listed(&dir);
    let names = dir.list_names().map_err(FsOpError::Io)?;
    let mut entries = Vec::with_capacity(names.len());
    for entry in names {
        let entry_path = dir_path.join(&entry.name);
        let meta = dir.stat_nofollow(&entry.name).ok();
        if is_staging_name(&entry.name.to_string_lossy()) && !abandoned(meta.as_ref()) {
            continue;
        }
        if roots.hides_in_dir(&listed, &entry.name, &entry_path, meta.as_ref()) {
            continue;
        }
        entries.push(view_from_cap(&dir, &entry.name, meta.as_ref()));
    }
    Ok(entries)
}

pub async fn list(
    req: HttpRequest,
    query: web::types::Query<PathQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "list", &query.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = query.path.clone();
    let entries = match tokio::task::spawn_blocking(move || {
        list_entry_views(&st.remote_access.fs.roots, &raw)
    })
    .await
    {
        Ok(Ok(entries)) => entries,
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };
    Ok(HttpResponse::Ok().json(&entries))
}

pub async fn stat(
    req: HttpRequest,
    query: web::types::Query<PathQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "stat", &query.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = query.path.clone();
    let stat = match tokio::task::spawn_blocking(move || st.remote_access.fs.roots.stat_path(&raw)).await {
        Ok(Ok(stat)) => stat,
        // Absence and refusal are one answer here, as they are everywhere
        // else in this module; the app treats a 404 as "not there".
        Ok(Err(FsOpError::Denied(FsDenied::OutsideRoots))) => {
            return Ok(HttpResponse::NotFound().json(&serde_json::json!({ "error": "not found" })));
        }
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };
    Ok(HttpResponse::Ok().json(&view_from_stat(stat)))
}

pub async fn read(
    req: HttpRequest,
    query: web::types::Query<PathQuery>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "read", &query.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = query.path.clone();
    let opened = tokio::task::spawn_blocking(move || st.remote_access.fs.roots.open_read(&raw)).await;
    let mut file = match opened {
        Ok(Ok((file, _))) => tokio::fs::File::from_std(file),
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };
    let offset = query.offset.unwrap_or(0);
    if offset > 0
        && let Err(e) = file.seek(std::io::SeekFrom::Start(offset)).await
    {
        return Ok(failed(e));
    }
    // Streamed rather than read into memory: this is the endpoint that has to
    // move a file bigger than the agent's own footprint, and `/exec`'s 1 MiB
    // cap is exactly why it could not be that endpoint.
    let stream = async_stream::stream! {
        let mut buf = vec![0u8; CHUNK];
        loop {
            match file.read(&mut buf).await {
                Ok(0) => break,
                Ok(n) => yield Ok::<_, std::io::Error>(Bytes::copy_from_slice(&buf[..n])),
                Err(e) => {
                    yield Err(e);
                    break;
                }
            }
        }
    };

    // No `content-length`. `streaming` frames the body as chunked, and a
    // response carrying both is one strict clients reject and proxies treat as
    // a smuggling hazard — and the length would have come from a second `stat`
    // that a file appended to between the two calls makes wrong anyway.
    // Callers that want a size ask `/fs/stat`.
    //
    // Boxed because an `async_stream` generator holds a self-referential
    // future and so is not `Unpin`, which is what `streaming` asks for.
    Ok(HttpResponse::Ok()
        .content_type("application/octet-stream")
        .streaming(Box::pin(stream)))
}

enum CommitWriteError {
    Modified,
    Exists,
    Io(std::io::Error),
}

/// Gives the staged [file] the owner and safe permission bits of [existing],
/// the regular file it is about to replace. The open file descriptor is
/// modified, never the staging name, so a symlink swapped in by another writer
/// in the directory cannot be affected.
///
/// Setuid/setgid bits (`0o6000`) are always stripped so rewriting a file can
/// never preserve or mint a set-id binary. If the original group cannot be
/// preserved by `fchown`, group permission bits (`0o0070`) are cleared so the
/// agent's primary group does not gain access meant for another group.
#[cfg(unix)]
fn carry_over(existing: &EntryMeta, file: &File) -> std::io::Result<()> {
    use std::os::unix::fs::{MetadataExt, fchown};
    let (Some(mode), Some(uid), Some(gid)) = (existing.mode, existing.uid, existing.gid) else {
        return Ok(());
    };
    let made = file.metadata()?;
    let mut kept_gid = made.gid() == gid;
    if (made.uid(), made.gid()) != (uid, gid) {
        // The owner is root's alone to give away; the group, one of its members' too.
        match fchown(file, Some(uid), Some(gid)).or_else(|_| fchown(file, None, Some(gid))) {
            Ok(()) => kept_gid = file.metadata()?.gid() == gid,
            Err(e) => tracing::debug!("a replaced file keeps safe permissions, not its owner: {e}"),
        }
    }
    let group = if kept_gid { 0 } else { 0o0070 };
    CapDir::fchmod_file(file, mode & 0o0777 & !group)
}

/// Windows files carry no owner or mode over.
#[cfg(not(unix))]
fn carry_over(_existing: &EntryMeta, _file: &File) -> std::io::Result<()> {
    Ok(())
}

/// Commits a staged [file] inside `parent` under [`REPLACE`]: checks
/// `if_version`, carries over the existing file's owner and permissions when
/// replacing, renames atomically relative to `parent`, and reads back the
/// post-commit version.
fn commit_staged_write(
    parent: &CapDir,
    file: File,
    staging_name: &OsStr,
    leaf_name: &OsStr,
    if_version: Option<&str>,
    no_replace: bool,
) -> Result<Option<String>, CommitWriteError> {
    if let Some(expected) = if_version {
        let current = parent
            .stat_nofollow(leaf_name)
            .ok()
            .and_then(|m| meta_version(&m));
        if current.as_deref() != Some(expected) {
            return Err(CommitWriteError::Modified);
        }
    }

    if no_replace {
        drop(file);
        match parent.rename_to(staging_name, parent, leaf_name, true) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                return Err(CommitWriteError::Exists);
            }
            Err(e) => return Err(CommitWriteError::Io(e)),
        }
    } else {
        // A restricted file (e.g. `0600`) is never replaced with an open one.
        if let Ok(existing) = parent.stat_nofollow(leaf_name)
            && existing.kind == EntryKind::File
            && let Err(e) = carry_over(&existing, &file)
        {
            tracing::warn!("Could not carry {leaf_name:?}'s permissions over: {e}");
            return Err(CommitWriteError::Io(e));
        }
        drop(file);
        parent
            .rename_to(staging_name, parent, leaf_name, false)
            .map_err(CommitWriteError::Io)?;
    }

    Ok(parent
        .stat_nofollow(leaf_name)
        .ok()
        .and_then(|m| meta_version(&m)))
}

struct StagedWrite {
    parent: Arc<CapDir>,
    leaf_name: OsString,
    staging_name: OsString,
    file: tokio::fs::File,
    staged: Staged,
}

/// Resolves a write destination and creates its staging sibling inside the
/// pinned [`CapDir`], constructing the [`Staged`] cleanup guard immediately so
/// cancelling the caller's `await` still unlinks the staging file on drop.
fn stage_write(roots: &FsRoots, raw: &str, no_replace: bool) -> Result<StagedWrite, FsOpError> {
    let target = roots.open_write_target(raw, no_replace)?;
    let parent = Arc::new(target.parent);
    let staging_name = staging_file_name();
    // Stage with `0o600` when overwriting an existing file so replacing a
    // restricted file never exposes its new contents before `commit_staged_write`
    // copies the original permissions; brand-new files keep process umask (`0o666`).
    let create_mode = if parent.stat_nofollow(&target.name).is_ok() {
        0o600
    } else {
        0o666
    };
    let std_file = parent
        .create_new_file(&staging_name, create_mode)
        .map_err(FsOpError::Io)?;
    let staged = Staged::new(Arc::clone(&parent), staging_name.clone());
    Ok(StagedWrite {
        parent,
        leaf_name: target.name,
        staging_name,
        file: tokio::fs::File::from_std(std_file),
        staged,
    })
}

pub async fn write(
    req: HttpRequest,
    query: web::types::Query<WriteQuery>,
    mut body: web::types::Payload,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "write", &query.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = query.path.clone();
    let no_replace = query.no_replace;
    let StagedWrite {
        parent,
        leaf_name,
        staging_name,
        mut staged,
        mut file,
    } = match tokio::task::spawn_blocking(move || {
        stage_write(&st.remote_access.fs.roots, &raw, no_replace)
    })
    .await
    {
        Ok(Ok(opened)) => opened,
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };

    let limit = state.remote_access.fs.max_write_bytes;
    let mut written: u64 = 0;
    let mut failure: Option<HttpResponse> = None;
    while let Some(chunk) = body.next().await {
        let chunk = match chunk {
            Ok(chunk) => chunk,
            Err(_) => {
                failure = Some(HttpResponse::BadRequest().build());
                break;
            }
        };
        written += chunk.len() as u64;
        if written > limit {
            failure = Some(HttpResponse::PayloadTooLarge().json(&serde_json::json!({
                "error": format!("file exceeds the {limit} byte limit"),
            })));
            break;
        }
        if let Err(e) = file.write_all(&chunk).await {
            failure = Some(failed(e));
            break;
        }
    }

    if failure.is_none()
        && let Err(e) = file.flush().await
    {
        failure = Some(failed(e));
    }

    if let Some(res) = failure {
        return Ok(res);
    }

    // From here to the rename is one step for every writer in this agent, so
    // two saves of one file cannot both pass the check below and then replace
    // each other.
    let _replacing = REPLACE.lock().await;
    let expected = query.if_version.clone();
    let commit_parent = Arc::clone(&parent);
    let file = file.into_std().await;
    let version = match tokio::task::spawn_blocking(move || {
        commit_staged_write(
            &commit_parent,
            file,
            &staging_name,
            &leaf_name,
            expected.as_deref(),
            no_replace,
        )
    })
    .await
    {
        Ok(Ok(version)) => version,
        Ok(Err(CommitWriteError::Modified)) => {
            return Ok(HttpResponse::Conflict().json(&serde_json::json!({ "error": "modified" })));
        }
        Ok(Err(CommitWriteError::Exists)) => return Ok(exists()),
        Ok(Err(CommitWriteError::Io(e))) => return Ok(failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };
    staged.keep();
    Ok(HttpResponse::Ok().json(&serde_json::json!({ "bytes": written, "version": version })))
}

pub async fn mkdir(
    req: HttpRequest,
    body: web::types::Json<PathBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "mkdir", &body.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = body.path.clone();
    match tokio::task::spawn_blocking(move || st.remote_access.fs.roots.create_dir_all(&raw)).await {
        Ok(Ok(())) => Ok(HttpResponse::Ok().build()),
        Ok(Err(e)) => Ok(op_failed(e)),
        Err(e) => Ok(failed(std::io::Error::other(e))),
    }
}

/// Removes [target] under the writers' lock, so a guarded write never checks a
/// file this is halfway through removing. Not for as long as a whole tree takes:
/// every save would wait.
async fn remove_target(target: ResolvedParent, recursive: bool) -> std::io::Result<()> {
    let replacing = REPLACE.lock().await;
    tokio::task::spawn_blocking(move || {
        let tree = recursive && target.parent.stat_nofollow(&target.name)?.kind == EntryKind::Dir;
        let _replacing = (!tree).then_some(replacing);
        target.parent.remove_entry(&target.name, recursive)
    })
    .await?
}

pub async fn remove(
    req: HttpRequest,
    body: web::types::Json<RemoveBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "remove", &body.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = body.path.clone();
    let target = match tokio::task::spawn_blocking(move || st.remote_access.fs.roots.prepare_remove(&raw)).await {
        Ok(Ok(target)) => target,
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };

    if let Err(objections) = deletable(&state, request_ip(&req, &state), &target.canonical).await {
        return Ok(guards::refused(&objections));
    }

    match remove_target(target, body.recursive).await {
        Ok(()) => Ok(HttpResponse::Ok().build()),
        Err(e) => Ok(failed(e)),
    }
}

pub async fn rename(
    req: HttpRequest,
    body: web::types::Json<RenameBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "rename", &body.from).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw_from = body.from.clone();
    let raw_to = body.to.clone();
    let (src, dst) = match tokio::task::spawn_blocking(move || {
        st.remote_access.fs.roots.prepare_rename(&raw_from, &raw_to)
    })
    .await
    {
        Ok(Ok(pair)) => pair,
        Ok(Err(e)) => return Ok(op_failed(e)),
        Err(e) => return Ok(failed(std::io::Error::other(e))),
    };

    // Under the writers' lock, like a write's own rename.
    let _replacing = REPLACE.lock().await;
    let no_replace = body.no_replace;
    match tokio::task::spawn_blocking(move || {
        src.parent
            .rename_to(&src.name, &dst.parent, &dst.name, no_replace)
    })
    .await
    {
        Ok(Ok(())) => Ok(HttpResponse::Ok().build()),
        Ok(Err(e)) if no_replace && e.kind() == std::io::ErrorKind::AlreadyExists => Ok(exists()),
        Ok(Err(e)) => Ok(failed(e)),
        Err(e) => Ok(failed(std::io::Error::other(e))),
    }
}

fn exists() -> HttpResponse {
    HttpResponse::Conflict().json(&serde_json::json!({ "error": "exists" }))
}

pub async fn chmod(
    req: HttpRequest,
    body: web::types::Json<ChmodBody>,
    state: Arc<AppState>,
) -> Result<HttpResponse, WebError> {
    if let Err(res) = admit(&req, &state, "chmod", &body.path).await {
        return Ok(res);
    }
    let st = state.clone();
    let raw = body.path.clone();
    let mode = body.mode;
    match tokio::task::spawn_blocking(move || st.remote_access.fs.roots.chmod_path(&raw, mode)).await {
        Ok(Ok(())) => Ok(HttpResponse::Ok().build()),
        Ok(Err(e)) => Ok(op_failed(e)),
        Err(e) => Ok(failed(std::io::Error::other(e))),
    }
}

fn view_from_meta(name: String, meta: &EntryMeta, link_target: Option<String>) -> EntryView {
    let kind = match meta.kind {
        EntryKind::Symlink => "link",
        EntryKind::Dir => "dir",
        EntryKind::File => "file",
        EntryKind::Other => "other",
    };

    EntryView {
        name,
        kind,
        size: (meta.kind == EntryKind::File).then_some(meta.len),
        modified: meta
            .modified
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64),
        mode: meta.mode.map(|m| m & 0o7777),
        link_target,
        // A link's own time and size are not what a write compares (it
        // resolves the path and checks the file it lands on), so a token for
        // the link could never match; and following it here could describe
        // the agent's own state. A client editing through a link asks
        // `/fs/stat`, which resolves and checks the path first.
        version: meta_version(meta),
    }
}

fn view_from_stat(stat: EntryStat) -> EntryView {
    let link_target = stat.link_target.map(|p| exposed_path(&p));
    view_from_meta(stat.name, &stat.meta, link_target)
}

/// One entry, described by the [meta] read from its parent [`CapDir`] without
/// following symlinks.
fn view_from_cap(dir: &CapDir, name: &OsStr, meta: Option<&EntryMeta>) -> EntryView {
    let display = name.to_string_lossy().into_owned();
    let Some(meta) = meta else {
        return EntryView {
            name: display,
            kind: "other",
            size: None,
            modified: None,
            mode: None,
            link_target: None,
            version: None,
        };
    };
    let link_target = if meta.kind == EntryKind::Symlink {
        dir.readlink(name).ok().map(|p| exposed_path(&p))
    } else {
        None
    };
    view_from_meta(display, meta, link_target)
}

/// This exact state of a non-symlink entry, as an opaque token: modification
/// time in nanoseconds since the epoch and the size. `None` for symlinks or
/// where the platform does not report a time.
fn meta_version(meta: &EntryMeta) -> Option<String> {
    if meta.kind == EntryKind::Symlink {
        return None;
    }
    Some(version_token(meta.modified?, meta.len))
}

/// [`meta_version`]'s token from its parts. A time before the epoch is a valid
/// time (`touch -d 1960-01-01`) and gets a `-`, rather than no token and so no
/// guard at all.
fn version_token(modified: std::time::SystemTime, size: u64) -> String {
    match modified.duration_since(std::time::UNIX_EPOCH) {
        Ok(after) => format!("{}-{size}", after.as_nanos()),
        Err(before) => format!("-{}-{size}", before.duration().as_nanos()),
    }
}

/// Paths crossing the HTTP boundary use `/` on every platform, matching the
/// app's `FileBackend` contract. Windows canonical paths also carry a `\\?\`
/// prefix that is useful to the OS but not a path a user should have to see or
/// send back.
fn exposed_path(path: &Path) -> String {
    let raw = path.to_string_lossy();
    #[cfg(windows)]
    {
        let without_verbatim = if let Some(rest) = raw.strip_prefix(r"\\?\UNC\") {
            format!(r"\\{rest}")
        } else if let Some(rest) = raw.strip_prefix(r"\\?\") {
            rest.to_string()
        } else {
            raw.into_owned()
        };
        without_verbatim.replace('\\', "/")
    }
    #[cfg(not(windows))]
    {
        raw.into_owned()
    }
}

/// The marker [`staging_file_name`] puts in a name.
const STAGING_MARK: &str = ".sbm-part-";

/// Whether a name is a write's staged copy.
fn is_staging_name(name: &str) -> bool {
    name.contains(STAGING_MARK)
}

/// How long nothing was added to a staged copy before it is one that a killed
/// agent left: it is listed then, so that it can be seen and removed.
const ABANDONED: Duration = Duration::from_secs(24 * 60 * 60);

fn abandoned(staged: Option<&EntryMeta>) -> bool {
    staged
        .and_then(|meta| meta.modified)
        .and_then(|at| at.elapsed().ok())
        .is_some_and(|quiet| quiet > ABANDONED)
}

/// A staged file pinned to its parent [`CapDir`] that is unlinked when this is
/// dropped, unless [`Self::keep`] was called after it was renamed into place.
struct Staged {
    dir: Arc<CapDir>,
    name: OsString,
    keep: bool,
}

impl Staged {
    fn new(dir: Arc<CapDir>, name: OsString) -> Self {
        Self {
            dir,
            name,
            keep: false,
        }
    }

    fn keep(&mut self) {
        self.keep = true;
    }
}

impl Drop for Staged {
    fn drop(&mut self) {
        if !self.keep {
            // Synchronous on purpose: a drop cannot await, and this is one
            // unlinkat against the pinned `CapDir`.
            let _ = self.dir.unlink(&self.name);
        }
    }
}

/// A short sibling name inside the destination's parent directory where a
/// write parks its bytes until renamed into place.
///
/// Partly random: in a container the agent is process 1 every time, and a copy
/// that a killed one left would have the first name of the next.
fn staging_file_name() -> OsString {
    use std::sync::atomic::{AtomicU64, Ordering};
    static SEQ: AtomicU64 = AtomicU64::new(0);
    static RUN: OnceLock<String> = OnceLock::new();
    let run = RUN.get_or_init(|| random_hex(4).unwrap_or_else(|_| std::process::id().to_string()));
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    OsString::from(format!("{STAGING_MARK}{run}-{n}"))
}

/// Shared filesystem operations for the MCP tools (`api::mcp`), under the
/// exact same [`FsRoots`] confinement, [`REPLACE`] lock and [`Kind::Fs`] audit
/// as the HTTP endpoints above.
pub(crate) mod mcp_ops {
    use super::*;
    use base64::Engine;
    use sbm_parser::guard::explain;
    use serde_json::{Value, json};

    const DEFAULT_READ_MAX: usize = 256 * 1024;
    const HARD_READ_MAX: usize = 4 * 1024 * 1024;

    async fn blocking<T, F>(f: F) -> std::result::Result<T, String>
    where
        T: Send + 'static,
        F: FnOnce() -> std::result::Result<T, String> + Send + 'static,
    {
        tokio::task::spawn_blocking(f)
            .await
            .map_err(|e| format!("task join failed: {e}"))?
    }

    pub(crate) async fn roots(state: &Arc<AppState>, remote_ip: Option<String>) -> Value {
        record_fs(state, remote_ip, "roots", "").await;
        let st = state.clone();
        let roots = tokio::task::spawn_blocking(move || visible_roots(&st.remote_access.fs.roots))
            .await
            .unwrap_or_default();
        json!({ "roots": roots })
    }

    pub(crate) async fn list(
        state: &Arc<AppState>,
        raw_path: &str,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "list", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        let entries = blocking(move || {
            list_entry_views(&st.remote_access.fs.roots, &raw).map_err(op_err_string)
        })
        .await?;
        Ok(json!({ "entries": entries }))
    }

    pub(crate) async fn stat(
        state: &Arc<AppState>,
        raw_path: &str,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "stat", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        let stat = blocking(move || {
            st.remote_access
                .fs
                .roots
                .stat_path(&raw)
                .map_err(|e| match e {
                    FsOpError::Denied(FsDenied::OutsideRoots) => "not found".to_string(),
                    other => op_err_string(other),
                })
        })
        .await?;
        Ok(serde_json::to_value(view_from_stat(stat)).unwrap_or(Value::Null))
    }

    pub(crate) async fn read(
        state: &Arc<AppState>,
        raw_path: &str,
        offset: u64,
        max_bytes: Option<usize>,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "read", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        let (std_file, meta) = blocking(move || {
            st.remote_access
                .fs
                .roots
                .open_read(&raw)
                .map_err(op_err_string)
        })
        .await?;
        let mut file = tokio::fs::File::from_std(std_file);
        let total_bytes = meta.len;
        let version = meta_version(&meta);
        let cap = max_bytes.unwrap_or(DEFAULT_READ_MAX).min(HARD_READ_MAX);
        if offset > 0 {
            file.seek(std::io::SeekFrom::Start(offset))
                .await
                .map_err(|e| e.to_string())?;
        }
        let mut buf = Vec::new();
        file.take((cap as u64).saturating_add(1))
            .read_to_end(&mut buf)
            .await
            .map_err(|e| e.to_string())?;
        let mut truncated = buf.len() > cap;
        if truncated {
            buf.truncate(cap);
        }
        let (content, encoding, bytes_read) = match String::from_utf8(buf) {
            Ok(text) => {
                let len = text.len();
                (text, "utf8", len)
            }
            Err(err)
                if truncated
                    && err.utf8_error().error_len().is_none()
                    && err.utf8_error().valid_up_to() > 0 =>
            {
                // Cut inside a trailing multi-byte UTF-8 sequence: step back to
                // the character boundary so a text file stays UTF-8.
                let valid = err.utf8_error().valid_up_to();
                let mut bytes = err.into_bytes();
                bytes.truncate(valid);
                truncated = true;
                let len = bytes.len();
                (String::from_utf8(bytes).unwrap_or_default(), "utf8", len)
            }
            Err(err) => {
                let bytes = err.into_bytes();
                let len = bytes.len();
                (base64::engine::general_purpose::STANDARD.encode(bytes), "base64", len)
            }
        };
        Ok(json!({
            "content": content,
            "encoding": encoding,
            "bytes": bytes_read,
            "total_bytes": total_bytes,
            "truncated": truncated,
            "version": version,
        }))
    }

    pub(crate) async fn write(
        state: &Arc<AppState>,
        raw_path: &str,
        bytes: &[u8],
        if_version: Option<&str>,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "write", raw_path).await;
        let limit = state.remote_access.fs.max_write_bytes;
        if bytes.len() as u64 > limit {
            return Err(format!("file exceeds the {limit} byte limit"));
        }
        let st = state.clone();
        let raw = raw_path.to_owned();
        let StagedWrite {
            parent,
            leaf_name,
            staging_name,
            mut staged,
            mut file,
        } = blocking(move || {
            stage_write(&st.remote_access.fs.roots, &raw, false).map_err(op_err_string)
        })
        .await?;
        file.write_all(bytes).await.map_err(|e| e.to_string())?;
        file.flush().await.map_err(|e| e.to_string())?;
        let file = file.into_std().await;

        let _replacing = REPLACE.lock().await;
        let expected = if_version.map(ToOwned::to_owned);
        let commit_parent = Arc::clone(&parent);
        let version = blocking(move || {
            commit_staged_write(
                &commit_parent,
                file,
                &staging_name,
                &leaf_name,
                expected.as_deref(),
                false,
            )
            .map_err(|e| match e {
                CommitWriteError::Modified => "modified: file changed since if_version".into(),
                CommitWriteError::Exists => "exists".into(),
                CommitWriteError::Io(io) => io.to_string(),
            })
        })
        .await?;
        staged.keep();
        Ok(json!({ "bytes": bytes.len(), "version": version }))
    }

    pub(crate) async fn mkdir(
        state: &Arc<AppState>,
        raw_path: &str,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "mkdir", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        blocking(move || {
            st.remote_access
                .fs
                .roots
                .create_dir_all(&raw)
                .map_err(op_err_string)
        })
        .await?;
        Ok(json!({ "ok": true }))
    }

    pub(crate) async fn remove(
        state: &Arc<AppState>,
        raw_path: &str,
        recursive: bool,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip.clone(), "remove", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        let target = blocking(move || {
            st.remote_access
                .fs
                .roots
                .prepare_remove(&raw)
                .map_err(op_err_string)
        })
        .await?;
        deletable(state, remote_ip, &target.canonical).await.map_err(|objections| explain(&objections))?;
        remove_target(target, recursive).await.map_err(|e| e.to_string())?;
        Ok(json!({ "ok": true }))
    }

    pub(crate) async fn rename(
        state: &Arc<AppState>,
        raw_from: &str,
        raw_to: &str,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "rename", raw_from).await;
        let st = state.clone();
        let rf = raw_from.to_owned();
        let rt = raw_to.to_owned();
        let (src, dst) = blocking(move || {
            st.remote_access
                .fs
                .roots
                .prepare_rename(&rf, &rt)
                .map_err(op_err_string)
        })
        .await?;
        let _replacing = REPLACE.lock().await;
        blocking(move || {
            src.parent
                .rename_to(&src.name, &dst.parent, &dst.name, false)
                .map_err(|e| e.to_string())
        })
        .await?;
        Ok(json!({ "ok": true }))
    }

    pub(crate) async fn chmod(
        state: &Arc<AppState>,
        raw_path: &str,
        mode: u32,
        remote_ip: Option<String>,
    ) -> std::result::Result<Value, String> {
        record_fs(state, remote_ip, "chmod", raw_path).await;
        let st = state.clone();
        let raw = raw_path.to_owned();
        blocking(move || {
            st.remote_access
                .fs
                .roots
                .chmod_path(&raw, mode)
                .map_err(op_err_string)
        })
        .await?;
        Ok(json!({ "ok": true }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, UNIX_EPOCH};

    #[test]
    fn a_version_tells_both_sides_of_the_epoch_apart() {
        // Microseconds, not nanoseconds: Windows keeps `SystemTime` in 100 ns
        // ticks, so a few nanoseconds round to the epoch itself.
        let after = version_token(UNIX_EPOCH + Duration::from_micros(5), 3);
        let before = version_token(UNIX_EPOCH - Duration::from_micros(5), 3);
        assert_eq!(after, "5000-3");
        assert_eq!(before, "-5000-3");
        assert_ne!(after, before);
        assert_eq!(version_token(UNIX_EPOCH, 0), "0-0");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_replaced_file_keeps_its_group_and_mode_and_is_staged_privately() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt, chown};
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let roots = FsRoots::from_canonical(vec![root.clone()]);
        let path = root.join("app.env");
        let mode = |path: &Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o7777;
        let stage = || stage_write(&roots, path.to_str().unwrap(), false).map_err(op_err_string).unwrap();

        std::fs::write(&path, "SECRET=1").unwrap();
        // Another group this account is in, as a web server's; the owner takes root.
        let own = std::fs::metadata(&path).unwrap().gid();
        let groups = std::process::Command::new("id").arg("-G").output().unwrap().stdout;
        let other = String::from_utf8(groups).unwrap().split_whitespace().filter_map(|g| g.parse().ok()).find(|g| *g != own);
        if let Some(gid) = other {
            chown(&path, None, Some(gid)).unwrap();
        }
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o2640)).unwrap();

        // Its name put on something else meanwhile.
        let write = stage();
        let staging = root.join(&write.staging_name);
        assert_eq!(mode(&staging), 0o600);
        let (moved, victim) = (root.join("moved"), root.join("victim"));
        std::fs::write(&victim, "").unwrap();
        let victim_mode = mode(&victim);
        std::fs::rename(&staging, &moved).unwrap();
        std::os::unix::fs::symlink(&victim, &staging).unwrap();
        let existing = write.parent.stat_nofollow(&write.leaf_name).unwrap();
        carry_over(&existing, &write.file.into_std().await).unwrap();
        assert_eq!(mode(&victim), victim_mode);
        // Set-id bits are stripped, the rest of the mode is kept.
        assert_eq!(mode(&moved), 0o0640);
        assert_eq!(std::fs::metadata(&moved).unwrap().gid(), other.unwrap_or(own));

        // The whole write, onto the name itself.
        let mut write = stage();
        let file = write.file.into_std().await;
        assert!(commit_staged_write(&write.parent, file, &write.staging_name, &write.leaf_name, None, false).is_ok());
        write.staged.keep();
        assert_eq!((mode(&path), std::fs::metadata(&path).unwrap().gid()), (0o0640, other.unwrap_or(own)));
    }

    #[test]
    fn a_staged_file_goes_unless_it_was_kept() {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let cap = Arc::new(CapDir::open_root(&root).unwrap());

        let dropped_name = OsString::from("a.sbm-part-1-1");
        let dropped = root.join(&dropped_name);
        std::fs::write(&dropped, "half").unwrap();
        drop(Staged::new(Arc::clone(&cap), dropped_name));
        assert!(!dropped.exists(), "a dropped write leaves no staged file");

        let kept_name = OsString::from("b.sbm-part-1-2");
        let kept = root.join(&kept_name);
        std::fs::write(&kept, "whole").unwrap();
        let mut staged = Staged::new(cap, kept_name);
        staged.keep();
        drop(staged);
        assert!(kept.exists(), "a kept one is the renamed file's business");
    }

    /// A listed link carries no version: a write resolves the path and
    /// compares the file it lands on, which the link's own metadata is not.
    /// Its target, read through `/fs/stat`'s resolved path, has one.
    #[cfg(unix)]
    #[test]
    fn a_listed_link_has_no_version_and_its_target_does() {
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let target = root.join("note.txt");
        std::fs::write(&target, "text").unwrap();
        let link = root.join("link.txt");
        std::os::unix::fs::symlink(&target, &link).unwrap();

        let cap = CapDir::open_root(&root).unwrap();
        let listed = view_from_cap(&cap, OsStr::new("link.txt"), cap.stat_nofollow(OsStr::new("link.txt")).ok().as_ref());
        assert_eq!(listed.kind, "link");
        assert_eq!(listed.version, None);

        let roots = FsRoots::from_canonical(vec![root]);
        let resolved = view_from_stat(roots.stat_path(link.to_str().unwrap()).unwrap());
        let direct = view_from_stat(roots.stat_path(target.to_str().unwrap()).unwrap());
        assert_eq!(resolved.version, direct.version);
        assert!(resolved.version.is_some());
    }

    #[test]
    fn a_staging_name_is_recognised() {
        let staged = staging_file_name();
        assert!(is_staging_name(&staged.to_string_lossy()));
        assert!(!is_staging_name("note.txt"));
    }

    #[test]
    fn a_staged_copy_is_listed_once_nobody_writes_it() {
        let dir = tempfile::tempdir().unwrap();
        let folder = std::fs::canonicalize(dir.path()).unwrap();
        let staged = folder.join(staging_file_name());
        let file = std::fs::File::create(&staged).unwrap();
        let roots = FsRoots::from_canonical(vec![folder.clone()]);
        let names = || {
            let views = list_entry_views(&roots, folder.to_str().unwrap()).unwrap();
            views.into_iter().map(|v| v.name).collect::<Vec<_>>()
        };
        assert!(names().is_empty(), "being written");

        file.set_modified(std::time::SystemTime::now() - ABANDONED - Duration::from_secs(60)).unwrap();
        assert_eq!(names(), [staged.file_name().unwrap().to_str().unwrap()], "left by a killed agent");
    }
}
