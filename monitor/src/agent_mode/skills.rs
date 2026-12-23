//! Skills for Agent mode: folders under the agent's `skills/`, each a
//! `SKILL.md` and the files it points to (`fl_pi_llm::host::skills`). Every
//! task is told the enabled ones and gets the `skill` tool to load them.
//!
//! The operator installs one from a GitHub repository as `npx skills add` takes
//! it, or puts a folder there; `agent_skill` (migration 031) remembers where
//! each came from and whether it is offered.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};

use fl_pi_llm::host::skills::{self as pi_skills, FoundSkill, GitHubSource, Skill, SkillTool, Skills};
use fl_pi_llm::host::{Fetch, FetchRequest, Tool};
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::SqlitePool;

use crate::utils::lock::LockExt;

/// What a source's archive may be, downloaded and unpacked.
const MAX_DOWNLOAD: usize = 50 << 20;
const MAX_UNPACKED: usize = 200 << 20;
const HEADER_ALLOWANCE: u64 = 32 << 20;
const MAX_ENTRIES: usize = 20_000;
/// One file of a skill, at most; a larger one is left out.
const MAX_FILE: usize = 8 << 20;
pub const MAX_SKILLS: usize = 64;

/// `skills/` in the agent's directory.
pub fn root(agent_dir: &Path) -> PathBuf {
    agent_dir.join("skills")
}

/// A skill as the settings page shows it.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SkillView {
    pub dir: String,
    pub name: String,
    pub description: String,
    pub enabled: bool,
    /// Where it was installed from (`owner/repo[/path]`); None for a folder
    /// put there by hand.
    pub source: Option<String>,
    pub files: usize,
}

async fn rows(db: &SqlitePool) -> Result<BTreeMap<String, (bool, Option<String>)>, sqlx::Error> {
    Ok(sqlx::query_as::<_, (String, bool, Option<String>)>("SELECT dir, enabled, source FROM agent_skill")
        .fetch_all(db)
        .await?
        .into_iter()
        .map(|(dir, enabled, source)| (dir, (enabled, source)))
        .collect())
}

/// Every skill in [root], with whether it is offered.
pub async fn list(db: &SqlitePool, root: &Path) -> Result<Vec<SkillView>, sqlx::Error> {
    let rows = rows(db).await?;
    let skills = Skills::new(root);
    Ok(skills
        .list()
        .into_iter()
        .map(|s| {
            let (enabled, source) = rows.get(&s.dir).cloned().unwrap_or((true, None));
            let source = source.and_then(|j| serde_json::from_str::<Value>(&j).ok()).and_then(|v| v["id"].as_str().map(String::from));
            let files = skills.files_of(&s.dir).len();
            SkillView { dir: s.dir, name: s.name, description: s.description, enabled, source, files }
        })
        .collect())
}

/// The enabled skills: what a task is told and may load.
pub async fn offered(db: &SqlitePool, root: &Path) -> Vec<Skill> {
    let rows = rows(db).await.unwrap_or_default();
    Skills::new(root).list().into_iter().filter(|s| rows.get(&s.dir).is_none_or(|(on, _)| *on)).collect()
}

/// The system prompt's part and the `skill` tool for a task; None without an
/// enabled skill.
pub async fn for_task(db: &SqlitePool, root: &Path) -> Option<(String, Arc<dyn Tool>)> {
    let offered = offered(db, root).await;
    let prompt = pi_skills::prompt(&offered)?;
    Some((prompt, Arc::new(SkillTool { skills: Skills::new(root), offered })))
}

pub async fn set_enabled(db: &SqlitePool, root: &Path, dir: &str, enabled: bool) -> Result<bool, sqlx::Error> {
    if !Skills::new(root).list().iter().any(|s| s.dir == dir) {
        return Ok(false);
    }
    sqlx::query(
        "INSERT INTO agent_skill (dir, enabled, source, installed_at) VALUES (?, ?, NULL, ?) \
         ON CONFLICT(dir) DO UPDATE SET enabled = excluded.enabled",
    )
    .bind(dir)
    .bind(enabled)
    .bind(chrono::Utc::now().to_rfc3339())
    .execute(db)
    .await?;
    Ok(true)
}

/// Removes skill [dir]: its folder and its row. False when there is none.
pub async fn remove(db: &SqlitePool, root: &Path, dir: &str) -> Result<bool, String> {
    if !Skills::new(root).list().iter().any(|s| s.dir == dir) {
        return Ok(false);
    }
    tokio::fs::remove_dir_all(root.join(dir)).await.map_err(|e| e.to_string())?;
    sqlx::query("DELETE FROM agent_skill WHERE dir = ?").bind(dir).execute(db).await.map_err(|e| e.to_string())?;
    Ok(true)
}

/// Why an install did not happen, in the panel's terms.
#[derive(Debug, PartialEq, Eq)]
pub enum InstallError {
    /// Not a source this reads.
    Source(String),
    /// The download or its archive failed.
    Fetch(String),
    /// Nothing in it is a skill (or not the one asked for).
    NoSkill,
    TooMany,
    Write(String),
}

/// Installs the skills [input] names (all of the source's, or the one it
/// asks for), replacing those of the same name; answers their folders.
pub async fn install(db: &SqlitePool, root: &Path, fetch: &dyn Fetch, input: &str) -> Result<Vec<String>, InstallError> {
    let source = GitHubSource::parse(input).map_err(InstallError::Source)?;
    let files = download(fetch, &source.archive_url()).await.map_err(InstallError::Fetch)?;
    let mut found: Vec<FoundSkill> = pi_skills::find(&files, source.path.as_deref());
    if let Some(wanted) = &source.skill {
        found.retain(|s| s.name.eq_ignore_ascii_case(wanted) || pi_skills::dir_name(&s.name) == pi_skills::dir_name(wanted));
    }
    if found.is_empty() {
        return Err(InstallError::NoSkill);
    }
    let existing: Vec<String> = Skills::new(root).list().into_iter().map(|s| s.dir).collect();
    let planned: Vec<(FoundSkill, String)> = found
        .into_iter()
        .map(|s| {
            let dir = safe_skill_dir(&s.name)?;
            Ok((s, dir))
        })
        .collect::<Result<_, InstallError>>()?;
    let new = planned.iter().filter(|(_, dir)| !existing.contains(dir)).count();
    if existing.len() + new > MAX_SKILLS {
        return Err(InstallError::TooMany);
    }
    let now = chrono::Utc::now().to_rfc3339();
    let mut dirs = Vec::new();
    for (skill, dir) in planned {
        let root_owned = root.to_path_buf();
        let dir_owned = dir.clone();
        let skill_files = skill.files;
        tokio::task::spawn_blocking(move || write_staged_skill(&root_owned, &dir_owned, &skill_files))
            .await
            .map_err(|e| InstallError::Write(e.to_string()))?
            .map_err(|e| InstallError::Write(e.to_string()))?;
        let mut from = json!({ "type": "github", "owner": source.owner, "repo": source.repo, "id": source.id() });
        if let Some(r) = &source.r#ref {
            from["ref"] = json!(r);
        }
        if !skill.dir.is_empty() {
            from["path"] = json!(skill.dir);
        }
        sqlx::query(
            "INSERT INTO agent_skill (dir, enabled, source, installed_at) VALUES (?, 1, ?, ?) \
             ON CONFLICT(dir) DO UPDATE SET source = excluded.source, installed_at = excluded.installed_at",
        )
        .bind(&dir)
        .bind(from.to_string())
        .bind(&now)
        .execute(db)
        .await
        .map_err(|e| InstallError::Write(e.to_string()))?;
        dirs.push(dir);
    }
    Ok(dirs)
}

/// Serializes on-disk skill staging, swap, and stale-dir sweep within this
/// process (always acquired inside `spawn_blocking`, never on an async worker)
/// so concurrent installs never race on `target` or sweep an in-flight backup.
static INSTALL_IO_LOCK: Mutex<()> = Mutex::new(());

/// Stages [files] into a fresh unique directory beneath [root] and swaps it into
/// `root/<dir>` on a blocking worker thread so cancellation never races `rename`
/// with cleanup and recursive removal never runs on the async handler thread.
///
/// Uses fixed-length `.skill-new.<hex>` / `.skill-old.<hex>` names (27 bytes)
/// so even maximum-length 255-byte skill directory names never exceed filesystem
/// component limits.
fn write_staged_skill(root: &Path, dir: &str, files: &BTreeMap<String, Vec<u8>>) -> std::io::Result<()> {
    let _io_guard = INSTALL_IO_LOCK.locked();
    std::fs::create_dir_all(root)?;
    sweep_stale_staging(root);
    let mut nonce = [0u8; 8];
    getrandom::fill(&mut nonce).map_err(|e| std::io::Error::other(e.to_string()))?;
    let suffix = hex::encode(nonce);
    let staged = root.join(format!(".skill-new.{suffix}"));
    // `create_dir` fails if a symlink or directory already exists at `staged`;
    // arm the guard only after this call owns the newly created directory.
    std::fs::create_dir(&staged)?;
    let mut guard = StagedGuard(Some(staged.clone()));
    for (rel, bytes) in files {
        let path = resolve_staged_path(&staged, rel)?;
        if let Some(parent) = path.parent() {
            if !parent.starts_with(&staged) {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    format!("skill parent escapes staging directory: {rel}"),
                ));
            }
            std::fs::create_dir_all(parent)?;
        }
        std::fs::write(&path, bytes)?;
    }

    let target = root.join(dir);
    let backup = root.join(format!(".skill-old.{suffix}"));
    let mut moved_old = false;
    if let Ok(meta) = std::fs::symlink_metadata(&target) {
        let ft = meta.file_type();
        #[cfg(windows)]
        let is_symlink_dir = std::os::windows::fs::FileTypeExt::is_symlink_dir(&ft);
        #[cfg(not(windows))]
        let is_symlink_dir = false;
        if ft.is_dir() {
            std::fs::rename(&target, &backup)?;
            moved_old = true;
        } else if is_symlink_dir {
            std::fs::remove_dir(&target)?;
        } else {
            std::fs::remove_file(&target)?;
        }
    }
    if let Err(e) = std::fs::rename(&staged, &target) {
        if moved_old {
            let _ = std::fs::rename(&backup, &target);
        }
        return Err(e);
    }
    guard.disarm();
    if moved_old {
        let _ = std::fs::remove_dir_all(&backup);
    }
    Ok(())
}

/// Removes the staging directory when `write_staged_skill` exits before a
/// successful rename (always runs on the `spawn_blocking` worker thread).
struct StagedGuard(Option<PathBuf>);

impl StagedGuard {
    fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for StagedGuard {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            // Only remove real directories (never follow a symlink).
            if std::fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_dir()) {
                let _ = std::fs::remove_dir_all(&path);
            }
        }
    }
}

/// Reclaims abandoned `.skill-new.*` / `.skill-old.*` directories older than
/// 10 minutes left behind by a killed process, ignoring symlinks. Called under
/// [`INSTALL_IO_LOCK`], so no other in-process install owns a live backup.
fn sweep_stale_staging(root: &Path) {
    let Ok(entries) = std::fs::read_dir(root) else { return };
    let stale = std::time::Duration::from_secs(600);
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else { continue };
        if !name_str.starts_with(".skill-new.") && !name_str.starts_with(".skill-old.") {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        if !meta.file_type().is_dir() {
            continue;
        }
        if meta.modified().ok().and_then(|t| t.elapsed().ok()).is_some_and(|age| age >= stale) {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

/// [url]'s `.tar.gz`, unpacked: its files by path, without the folder the
/// archive wraps them in. Files too large for a skill are left out.
async fn download(fetch: &dyn Fetch, url: &str) -> Result<BTreeMap<String, Vec<u8>>, String> {
    let req = FetchRequest { url: url.into(), method: "GET".into(), headers: vec![("user-agent".into(), "server-box-monitor".into())], body: None };
    let mut res = fetch.fetch(req).await?;
    if res.status != 200 {
        return Err(format!("HTTP {}", res.status));
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = res.body.recv().await {
        bytes.extend(chunk?);
        if bytes.len() > MAX_DOWNLOAD {
            return Err("the archive is larger than 50 MiB".into());
        }
    }
    tokio::task::spawn_blocking(move || unpack(&bytes)).await.map_err(|e| e.to_string())?
}

/// Whether [seg] is a Windows DOS reserved device name (case-insensitive,
/// matching the stem before the first `.` after stripping trailing spaces).
pub(super) fn is_windows_reserved_name(seg: &str) -> bool {
    let stem = seg.split('.').next().unwrap_or(seg).trim_end_matches(' ');
    let upper = stem.to_ascii_uppercase();
    matches!(
        upper.as_str(),
        "CON"
            | "PRN"
            | "AUX"
            | "NUL"
            | "CONIN$"
            | "CONOUT$"
            | "COM0"
            | "COM1"
            | "COM2"
            | "COM3"
            | "COM4"
            | "COM5"
            | "COM6"
            | "COM7"
            | "COM8"
            | "COM9"
            | "COM¹"
            | "COM²"
            | "COM³"
            | "LPT0"
            | "LPT1"
            | "LPT2"
            | "LPT3"
            | "LPT4"
            | "LPT5"
            | "LPT6"
            | "LPT7"
            | "LPT8"
            | "LPT9"
            | "LPT¹"
            | "LPT²"
            | "LPT³"
    )
}

/// Validates a `/`-separated relative path using [`Path::components`] and rejects
/// empty paths, NUL/control bytes, backslashes, non-normal components (`RootDir`,
/// `Prefix`, `ParentDir`, `CurDir`), Windows-invalid characters (`:/\<>\"|?*`),
/// trailing dots/spaces (which Win32 strips silently), and DOS reserved device names.
fn validate_rel_segments(raw: &str) -> Option<Vec<&str>> {
    if raw.is_empty() || raw.contains('\0') || raw.contains('\\') || raw.starts_with('/') {
        return None;
    }
    // Reject raw empty/`.`/`..` segments before `Path::components()` elides interior
    // `.` or collapses duplicate `/`.
    if raw.split('/').any(|s| s.is_empty() || s == "." || s == "..") {
        return None;
    }
    let mut segments = Vec::new();
    for component in Path::new(raw).components() {
        match component {
            Component::Normal(seg) => {
                let s = seg.to_str()?;
                if s.is_empty()
                    || s == "."
                    || s == ".."
                    || s.ends_with('.')
                    || s.ends_with(' ')
                    || s.bytes().any(|b| {
                        b < 0x20
                            || b == 0x7f
                            || matches!(b, b':' | b'/' | b'\\' | b'<' | b'>' | b'"' | b'|' | b'?' | b'*')
                    })
                    || is_windows_reserved_name(s)
                {
                    return None;
                }
                segments.push(s);
            }
            Component::Prefix(_)
            | Component::RootDir
            | Component::ParentDir
            | Component::CurDir => return None,
        }
    }
    (!segments.is_empty()).then_some(segments)
}

fn safe_skill_dir(name: &str) -> Result<String, InstallError> {
    let dir = pi_skills::dir_name(name);
    match validate_rel_segments(&dir) {
        Some(segs) if segs.len() == 1 => Ok(dir),
        _ => Err(InstallError::Write(format!("unsafe skill directory name: {dir}"))),
    }
}

/// Resolves [rel] strictly beneath [staged] after validating every path component.
fn resolve_staged_path(staged: &Path, rel: &str) -> std::io::Result<PathBuf> {
    let segments = validate_rel_segments(rel).ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, format!("unsafe skill file path: {rel}"))
    })?;
    let mut path = staged.to_path_buf();
    for seg in segments {
        path.push(seg);
    }
    if path == staged || !path.starts_with(staged) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("skill file path escapes staging directory: {rel}"),
        ));
    }
    Ok(path)
}

fn unpack(gz: &[u8]) -> Result<BTreeMap<String, Vec<u8>>, String> {
    let bad = |e: std::io::Error| format!("not a readable .tar.gz: {e}");
    let stream_limit = MAX_UNPACKED as u64 + HEADER_ALLOWANCE;
    let inflated = flate2::read::GzDecoder::new(gz).take(stream_limit + 1);
    let mut archive = tar::Archive::new(inflated);
    let mut files = BTreeMap::new();
    let (mut total, mut count) = (0u64, 0usize);
    {
        for entry in archive.entries().map_err(bad)? {
            let entry = entry.map_err(bad)?;
            count += 1;
            if count > MAX_ENTRIES {
                return Err("the archive has too many files".into());
            }
            if !entry.header().entry_type().is_file() {
                continue;
            }
            let rel = {
                let raw_bytes = entry.path_bytes();
                let Ok(raw) = std::str::from_utf8(&raw_bytes) else {
                    continue;
                };
                // The wrapping folder goes; any path that climbs out, uses backslashes,
                // carries a drive prefix/colon, or has non-normal components is skipped.
                let Some(parts) = validate_rel_segments(raw) else {
                    continue;
                };
                if parts.len() < 2 {
                    continue;
                }
                parts[1..].join("/")
            };
            let size = entry.size();
            if size > MAX_FILE as u64 {
                continue;
            }
            total = total.saturating_add(size);
            if total > MAX_UNPACKED as u64 {
                return Err("the archive unpacks to more than 200 MiB".into());
            }
            let mut content = Vec::with_capacity((size as usize).min(1 << 20));
            entry.take(MAX_FILE as u64 + 1).read_to_end(&mut content).map_err(bad)?;
            if content.len() > MAX_FILE {
                continue;
            }
            files.insert(rel, content);
        }
    }
    if archive.into_inner().limit() == 0 {
        return Err("the archive unpacks to more than 200 MiB".into());
    }
    Ok(files)
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use fl_pi_llm::host::{BoxFuture, FetchResponse};

    use super::*;

    fn raw_tar_gz(entries: &[(&[u8], &[u8])]) -> Vec<u8> {
        let mut builder = tar::Builder::new(Vec::new());
        for (path, bytes) in entries {
            assert!(path.len() <= 100, "use gnu_long_tar_gz for paths > 100 bytes");
            let mut header = tar::Header::new_gnu();
            header.set_size(bytes.len() as u64);
            header.set_mode(0o644);
            // Written raw: `set_path` refuses `..`, backslashes, and absolute/drive paths.
            header.as_old_mut().name[..path.len()].copy_from_slice(path);
            header.set_cksum();
            builder.append(&header, *bytes).unwrap();
        }
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        gz.write_all(&builder.into_inner().unwrap()).unwrap();
        gz.finish().unwrap()
    }

    /// Builds a `.tar.gz` using GNU LongName (`L`) headers so paths longer than
    /// 100 bytes or containing embedded NUL bytes can be tested verbatim.
    fn gnu_long_tar_gz(entries: &[(&[u8], tar::EntryType, &[u8])]) -> Vec<u8> {
        let mut builder = tar::Builder::new(Vec::new());
        for (path, entry_type, bytes) in entries {
            let mut long_hdr = tar::Header::new_gnu();
            long_hdr.set_entry_type(tar::EntryType::GNULongName);
            long_hdr.set_size(path.len() as u64);
            long_hdr.as_old_mut().name[..10].copy_from_slice(b"././@LongL");
            long_hdr.set_cksum();
            builder.append(&long_hdr, *path).unwrap();

            let mut hdr = tar::Header::new_gnu();
            hdr.set_entry_type(*entry_type);
            hdr.set_size(if entry_type.is_file() { bytes.len() as u64 } else { 0 });
            hdr.set_mode(0o644);
            hdr.as_old_mut().name[..4].copy_from_slice(b"stub");
            hdr.set_cksum();
            let data: &[u8] = if entry_type.is_file() { bytes } else { &[] };
            builder.append(&hdr, data).unwrap();
        }
        let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        gz.write_all(&builder.into_inner().unwrap()).unwrap();
        gz.finish().unwrap()
    }

    fn tar_gz(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let owned: Vec<(Vec<u8>, &[u8])> = entries.iter().map(|(n, b)| (format!("repo-main/{n}").into_bytes(), *b)).collect();
        let refs: Vec<(&[u8], &[u8])> = owned.iter().map(|(p, b)| (p.as_slice(), *b)).collect();
        raw_tar_gz(&refs)
    }

    struct Archive(Vec<u8>, std::sync::Mutex<Vec<String>>);

    impl Fetch for Archive {
        fn fetch(&self, req: FetchRequest) -> BoxFuture<'_, Result<FetchResponse, String>> {
            self.1.locked().push(req.url);
            let bytes = self.0.clone();
            Box::pin(async move {
                let (tx, rx) = tokio::sync::mpsc::channel(1);
                tx.send(Ok(bytes)).await.unwrap();
                Ok(FetchResponse { status: 200, status_text: "OK".into(), headers: vec![], body: rx })
            })
        }
    }

    #[tokio::test]
    async fn installed_listed_switched_off_and_removed() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("./migrations").run(&db).await.unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = root(dir.path());
        let md = |n: &str| format!("---\nname: {n}\ndescription: Does {n}.\n---\nbody\n");
        let fetch = Archive(
            tar_gz(&[
                ("skills/docker-cleanup/SKILL.md", md("Docker Cleanup").as_bytes()),
                ("skills/docker-cleanup/run.sh", b"docker system prune"),
                ("skills/logs/SKILL.md", md("Logs").as_bytes()),
            ]),
            Default::default(),
        );

        assert_eq!(install(&db, &root, &fetch, "npx skills add acme/ops --skill logs").await.unwrap(), ["logs"]);
        assert_eq!(fetch.1.locked()[0], "https://codeload.github.com/acme/ops/tar.gz/HEAD");
        assert_eq!(install(&db, &root, &fetch, "acme/ops").await.unwrap(), ["docker-cleanup", "logs"]);
        assert_eq!(install(&db, &root, &fetch, "acme/ops@nope").await, Err(InstallError::NoSkill));
        assert!(matches!(install(&db, &root, &fetch, "not a source at all").await, Err(InstallError::Source(_))));

        let listed = list(&db, &root).await.unwrap();
        assert_eq!(listed.iter().map(|s| (s.dir.as_str(), s.files)).collect::<Vec<_>>(), [("docker-cleanup", 2), ("logs", 1)]);
        assert_eq!(listed[0].source.as_deref(), Some("acme/ops"));

        assert!(set_enabled(&db, &root, "logs", false).await.unwrap());
        let offered: Vec<String> = offered(&db, &root).await.into_iter().map(|s| s.dir).collect();
        assert_eq!(offered, ["docker-cleanup"]);
        let (prompt, tool) = for_task(&db, &root).await.unwrap();
        assert!(prompt.contains("- docker-cleanup: Does Docker Cleanup.") && !prompt.contains("logs"));
        assert_eq!(tool.def().name, "skill");

        assert!(remove(&db, &root, "docker-cleanup").await.unwrap());
        assert!(!remove(&db, &root, "docker-cleanup").await.unwrap());
        assert!(for_task(&db, &root).await.is_none(), "the only one left is off");
    }

    #[test]
    fn archives_never_write_outside() {
        let files = unpack(&raw_tar_gz(&[
            (b"repo-main/a/SKILL.md", b"x"),
            (b"repo-main/a/scripts/run.sh", b"ok"),
            (b"repo-main/../../etc/x", b"y"),
            (br"repo-main/skills/foo/..\..\..\Users\me\AppData\evil.bat", b"win1"),
            (br"repo-main/skills/foo/..\evil.bat", b"win2"),
            (br"repo-main/skills/foo/sub\file.txt", b"win3"),
            (b"repo-main/skills/foo/C:/Users/me/evil", b"drive1"),
            (b"repo-main/skills/foo/C:evil", b"drive2"),
            (b"repo-main/skills/foo/alt:stream", b"ads"),
            (b"repo-main/a/SKILL.md.", b"trailing-dot"),
            (b"repo-main/a/SKILL.md ", b"trailing-space"),
            (b"repo-main/a/CON", b"dev1"),
            (b"repo-main/a/nul.md", b"dev2"),
            (b"repo-main/a/AUX/file.txt", b"dev3"),
            (b"repo-main/a/bad<name>.txt", b"win-char"),
            (b"/etc/passwd", b"abs1"),
            (b"C:/Windows/evil.dll", b"abs2"),
            (br"\\server\share\evil", b"unc"),
            (b"./repo-main/a/cur.md", b"cur1"),
            (b"repo-main/a/./cur.md", b"cur2"),
            (b"repo-main/a//empty.md", b"empty"),
        ]))
        .unwrap();
        assert_eq!(files.keys().collect::<Vec<_>>(), ["a/SKILL.md", "a/scripts/run.sh"]);

        // GNU LongName paths (>100 bytes), embedded NUL bytes, and symlinks/hardlinks.
        let deep_traversal = format!("repo-main/skills/{}/..\\..\\..\\evil.bat", "x".repeat(100));
        let long_files = unpack(&gnu_long_tar_gz(&[
            (b"repo-main/a/SKILL.md", tar::EntryType::Regular, b"safe"),
            (deep_traversal.as_bytes(), tar::EntryType::Regular, b"long-escape"),
            (b"repo-main/a/nul\0byte.txt", tar::EntryType::Regular, b"nul"),
            (b"repo-main/a/link.sh", tar::EntryType::Symlink, b""),
            (b"repo-main/a/hard.sh", tar::EntryType::Link, b""),
        ]))
        .unwrap();
        assert_eq!(long_files.keys().collect::<Vec<_>>(), ["a/SKILL.md"]);
    }

    #[test]
    fn resolve_staged_path_rejects_traversal_and_windows_paths() {
        let staged = Path::new("/tmp/agent/skills/.demo.new");
        assert_eq!(resolve_staged_path(staged, "SKILL.md").unwrap(), staged.join("SKILL.md"));
        assert_eq!(resolve_staged_path(staged, "scripts/run.sh").unwrap(), staged.join("scripts").join("run.sh"));
        for bad in [
            "",
            ".",
            "..",
            "../evil",
            "a/../evil",
            "./SKILL.md",
            "a/./SKILL.md",
            "a//SKILL.md",
            "/etc/passwd",
            r"..\evil.bat",
            r"a\..\..\evil.bat",
            r"a\b",
            "C:/Users/me/evil",
            r"C:\Users\me\evil",
            "C:evil",
            "file:ads",
            r"\\server\share\evil",
            "a/evil\0.txt",
            "SKILL.md.",
            "SKILL.md ",
            "dir./file.txt",
            "CON",
            "con.txt",
            "NUL.md",
            "LPT1",
            "COM9.sh",
            "CONIN$",
            "AUX/a.txt",
            "bad<file>.txt",
            "ctrl\x07char.txt",
        ] {
            assert!(resolve_staged_path(staged, bad).is_err(), "expected rejection for {bad:?}");
        }
    }

    #[tokio::test]
    async fn install_drops_windows_traversal_entries() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("./migrations").run(&db).await.unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = root(dir.path());
        let md = b"---\nname: Safe Skill\ndescription: Safe.\n---\nbody\n";
        let fetch = Archive(
            raw_tar_gz(&[
                (b"repo-main/skills/foo/SKILL.md", md),
                (b"repo-main/skills/foo/SKILL.md.", b"clobber"),
                (br"repo-main/skills/foo/..\..\..\escaped.bat", b"pwn"),
                (b"repo-main/skills/foo/C:/escaped.txt", b"pwn"),
            ]),
            Default::default(),
        );
        assert_eq!(install(&db, &root, &fetch, "acme/ops").await.unwrap(), ["safe-skill"]);
        assert!(!dir.path().join("escaped.bat").exists());
        assert!(!root.join("escaped.bat").exists());
        assert_eq!(Skills::new(&root).files_of("safe-skill"), ["SKILL.md"]);
        assert_eq!(std::fs::read(root.join("safe-skill/SKILL.md")).unwrap(), md);

        // Reserved DOS device name in archive path is dropped by unpack (`NoSkill`),
        // and one coming from SKILL.md frontmatter `name` is rejected by `safe_skill_dir`.
        let reserved_path = Archive(
            raw_tar_gz(&[(b"repo-main/skills/con/SKILL.md", b"---\nname: Normal\ndescription: Reserved path.\n---\n")]),
            Default::default(),
        );
        assert_eq!(install(&db, &root, &reserved_path, "acme/ops").await, Err(InstallError::NoSkill));
        let reserved_name = Archive(
            raw_tar_gz(&[(b"repo-main/skills/normal/SKILL.md", b"---\nname: CON\ndescription: Reserved name.\n---\n")]),
            Default::default(),
        );
        assert!(matches!(install(&db, &root, &reserved_name, "acme/ops").await, Err(InstallError::Write(_))));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn install_does_not_follow_preexisting_staging_or_target_symlink() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("./migrations").run(&db).await.unwrap();
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let sentinel = outside.path().join("keep.txt");
        std::fs::write(&sentinel, b"untouched").unwrap();
        let root = root(dir.path());
        std::fs::create_dir_all(&root).unwrap();
        std::os::unix::fs::symlink(outside.path(), root.join(".skill-new.stale")).unwrap();
        std::os::unix::fs::symlink(outside.path(), root.join("safe-skill")).unwrap();

        let md = b"---\nname: Safe Skill\ndescription: Safe.\n---\nbody\n";
        let fetch = Archive(raw_tar_gz(&[(b"repo-main/skills/foo/SKILL.md", md)]), Default::default());
        assert_eq!(install(&db, &root, &fetch, "acme/ops").await.unwrap(), ["safe-skill"]);
        assert_eq!(std::fs::read(&sentinel).unwrap(), b"untouched");
        assert_eq!(std::fs::read_dir(outside.path()).unwrap().count(), 1);
        assert!(std::fs::symlink_metadata(root.join("safe-skill")).unwrap().file_type().is_dir());
    }

    #[tokio::test]
    async fn install_supports_max_length_255_char_skill_name() {
        let db = SqlitePool::connect("sqlite::memory:").await.unwrap();
        sqlx::migrate!("./migrations").run(&db).await.unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = root(dir.path());
        let long_name = "a".repeat(255);
        let md = format!("---\nname: {long_name}\ndescription: Max length.\n---\nbody\n");
        let fetch = Archive(raw_tar_gz(&[(b"repo-main/skills/long/SKILL.md", md.as_bytes())]), Default::default());
        assert_eq!(install(&db, &root, &fetch, "acme/ops").await.unwrap(), [long_name.as_str()]);
        // Re-install exercises the `.skill-old.<hex>` backup path for a 255-byte name too.
        assert_eq!(install(&db, &root, &fetch, "acme/ops").await.unwrap(), [long_name.as_str()]);
        assert_eq!(Skills::new(&root).files_of(&long_name), ["SKILL.md"]);
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), 1);
    }
}
