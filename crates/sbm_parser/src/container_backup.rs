//! Backing up and restoring what containers keep: their volumes and the
//! folders bound into them, each archived from inside a throwaway container
//! (so files the caller's account does not own go too), and put back the
//! same way.
//!
//! The commands are built here, as every other container command
//! (`container`); the agent runs them as a job (`monitor/src/container_backups.rs`).

use serde::{Deserialize, Serialize};

use crate::container::ContainerType;
use crate::script::shell_quote_unix;

/// The image the archives are made and read in.
pub const HELPER_IMAGE: &str = "docker.io/library/alpine:3";

/// Host folders never archived or written back: restoring one would replace
/// the system's own files.
///
/// Exact-only roots: the directory itself is blocked, while user subpaths such
/// as `/etc/nginx` or `/home/lk/photos` remain allowed.
const SYSTEM_DIRS: &[&str] = &["/", "/etc", "/home", "/root", "/tmp", "/var", "/var/lib"];

/// Host directories whose entire subtrees are virtual, runtime, device, or
/// system-owned and must never be archived or restored (e.g. `/dev/dri`,
/// `/var/run/docker.sock`, `/proc/*`, `/sys/*`).
const SYSTEM_PREFIXES: &[&str] = &[
    "/bin",
    "/boot",
    "/dev",
    "/lib",
    "/lib32",
    "/lib64",
    "/libx32",
    "/proc",
    "/run",
    "/sbin",
    "/sys",
    "/usr",
    "/var/run",
    "/var/lib/docker",
    "/var/lib/containers",
];

/// What the operator puts inside [`SYSTEM_PREFIXES`]: locally installed
/// software's own data and removable drives. The directories themselves stay
/// protected.
const USER_PREFIXES: &[&str] = &["/usr/local", "/run/media"];

fn is_below(path: &str, prefix: &str) -> bool {
    path.strip_prefix(prefix).is_some_and(|rest| rest.starts_with('/'))
}

/// One container, as the backup needs it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Inspected {
    pub id: String,
    /// Without the leading `/`.
    pub name: String,
    pub image: String,
    pub project: Option<String>,
    pub running: bool,
    pub mounts: Vec<Mount>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Mount {
    /// A named volume.
    Volume { name: String, destination: String },
    /// A host folder bound in.
    Bind { source: String, destination: String },
}

impl Mount {
    pub fn destination(&self) -> &str {
        match self {
            Mount::Volume { destination, .. } | Mount::Bind { destination, .. } => destination,
        }
    }

    /// What `-v` mounts it from: the volume's name or the host folder.
    pub fn source(&self) -> &str {
        match self {
            Mount::Volume { name, .. } => name,
            Mount::Bind { source, .. } => source,
        }
    }

    /// Whether this is a system folder (or inside a protected system subtree)
    /// of the host, never archived or written back.
    pub fn is_system(&self) -> bool {
        match self {
            Mount::Bind { source, .. } => {
                let trimmed = source.trim_end_matches('/');
                let norm = if trimmed.is_empty() { "/" } else { trimmed };
                // Where macOS keeps `/etc`, `/tmp` and `/var`, once resolved.
                let norm = match norm.strip_prefix("/private") {
                    Some("") => "/",
                    Some(rest) if ["/etc", "/tmp", "/var"].iter().any(|dir| rest == *dir || is_below(rest, dir)) => rest,
                    _ => norm,
                };
                // Unresolved, so where it leads cannot be told from its text.
                norm.split('/').any(|part| part == "..")
                    || SYSTEM_DIRS.contains(&norm)
                    || (SYSTEM_PREFIXES.iter().any(|prefix| norm == *prefix || is_below(norm, prefix))
                        && !USER_PREFIXES.iter().any(|prefix| is_below(norm, prefix)))
            }
            Mount::Volume { .. } => false,
        }
    }
}

/// [ids]' names, images, projects, states and mounts, one line each; read
/// by [`parse_inspect`].
pub fn inspect_command(runtime: ContainerType, ids: &[String]) -> String {
    let mut out = format!(
        "{} inspect --format '{{{{.Id}}}}\t{{{{.Name}}}}\t{{{{.Config.Image}}}}\t{{{{index .Config.Labels \"com.docker.compose.project\"}}}}\t{{{{.State.Running}}}}\t{{{{json .Mounts}}}}'",
        runtime.name()
    );
    for id in ids {
        out.push(' ');
        out.push_str(&shell_quote_unix(id));
    }
    out
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct RawMount {
    #[serde(rename = "Type", default)]
    kind: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    source: String,
    #[serde(default)]
    destination: String,
}

/// Reads [`inspect_command`]'s lines. Mounts other than volumes and binds
/// (tmpfs, named pipes) hold nothing to keep and are left out.
pub fn parse_inspect(stdout: &str) -> Vec<Inspected> {
    stdout
        .lines()
        .filter_map(|line| {
            let mut f = line.splitn(6, '\t');
            let (id, name, image, project, running, mounts) = (f.next()?, f.next()?, f.next()?, f.next()?, f.next()?, f.next()?);
            let raw: Vec<RawMount> = serde_json::from_str(mounts.trim()).ok()?;
            let mounts = raw
                .into_iter()
                .filter_map(|m| match m.kind.as_str() {
                    "volume" if !m.name.is_empty() => Some(Mount::Volume { name: m.name, destination: m.destination }),
                    "bind" if !m.source.is_empty() => Some(Mount::Bind { source: m.source, destination: m.destination }),
                    _ => None,
                })
                .collect();
            Some(Inspected {
                id: id.to_string(),
                name: name.trim_start_matches('/').to_string(),
                image: image.to_string(),
                project: Some(project.to_string()).filter(|p| !p.is_empty() && p != "<no value>"),
                running: running == "true",
                mounts,
            })
        })
        .collect()
}

/// The ids of compose project [project]'s containers, stopped ones included.
pub fn project_command(runtime: ContainerType, project: &str) -> String {
    format!("{} ps -aq --filter {}", runtime.name(), shell_quote_unix(&format!("label=com.docker.compose.project={project}")))
}

/// The ids of the containers named exactly [names], stopped ones included.
pub fn named_command(runtime: ContainerType, names: &[String]) -> String {
    let mut out = format!("{} ps -aq", runtime.name());
    for name in names {
        out.push_str(" --filter ");
        out.push_str(&shell_quote_unix(&format!("name=^/?{}$", name.replace('.', "\\."))));
    }
    out
}

/// Stops (or, with [start], starts) [ids].
pub fn lifecycle_command(runtime: ContainerType, ids: &[String], start: bool) -> String {
    let mut out = format!("{} {}", runtime.name(), if start { "start" } else { "stop" });
    for id in ids {
        out.push(' ');
        out.push_str(&shell_quote_unix(id));
    }
    out
}

/// How many bytes [mount] holds (`du -sb`, apparent size including sparse-file
/// holes, supported by BusyBox >= 1.36 in `alpine:3`, from inside a throwaway
/// container which reads what the caller's account cannot); the number first.
pub fn size_command(runtime: ContainerType, mount: &Mount) -> String {
    format!("{} run --rm -v {}:/sbm-src:ro {HELPER_IMAGE} du -sb /sbm-src", runtime.name(), shell_quote_unix(mount.source()))
}

/// Archives [mount] into [dir]/[file] (a `.tar.gz`), read only.
///
/// Refuses non-directory sources (e.g. single files or sockets that slipped
/// past host inspection) cleanly before invoking `tar -C`.
pub fn archive_command(runtime: ContainerType, mount: &Mount, dir: &str, file: &str) -> String {
    let script = format!("test -d /sbm-src && tar czf {} -C /sbm-src .", shell_quote_unix(&format!("/sbm-backup/{file}")));
    format!(
        "{} run --rm -v {}:/sbm-src:ro -v {}:/sbm-backup {HELPER_IMAGE} sh -c {}",
        runtime.name(),
        shell_quote_unix(mount.source()),
        shell_quote_unix(dir),
        shell_quote_unix(&script),
    )
}

/// Replaces what [mount] holds with [dir]/[file]'s contents.
///
/// Verifies the archive is readable and intact with `tar tzf` before clearing
/// `/sbm-dst` so a missing or corrupted archive never wipes existing data.
pub fn restore_command(runtime: ContainerType, mount: &Mount, dir: &str, file: &str) -> String {
    let archive = shell_quote_unix(&format!("/sbm-backup/{file}"));
    let script = format!("tar tzf {archive} >/dev/null && find /sbm-dst -mindepth 1 -delete && tar xzf {archive} -C /sbm-dst");
    format!(
        "{} run --rm -v {}:/sbm-dst -v {}:/sbm-backup:ro {HELPER_IMAGE} sh -c {}",
        runtime.name(),
        shell_quote_unix(mount.source()),
        shell_quote_unix(dir),
        shell_quote_unix(&script),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inspect_reads_volumes_and_binds() {
        let out = concat!(
            "abc\t/sbm-futo-immich-database-1\tpostgres:14\tsbm-futo-immich\ttrue\t",
            r#"[{"Type":"volume","Name":"pgdata","Source":"/var/lib/docker/volumes/pgdata/_data","Destination":"/var/lib/postgresql/data"},"#,
            r#"{"Type":"bind","Source":"/srv/photos","Destination":"/data"},{"Type":"tmpfs","Destination":"/tmp"}]"#,
            "\n",
            "def\t/plain\tnginx\t<no value>\tfalse\t[]\n",
            "garbage\n",
        );
        let found = parse_inspect(out);
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].name, "sbm-futo-immich-database-1");
        assert_eq!(found[0].project.as_deref(), Some("sbm-futo-immich"));
        assert!(found[0].running);
        assert_eq!(
            found[0].mounts,
            vec![
                Mount::Volume { name: "pgdata".into(), destination: "/var/lib/postgresql/data".into() },
                Mount::Bind { source: "/srv/photos".into(), destination: "/data".into() },
            ]
        );
        assert_eq!(found[1].project, None);
        assert!(!found[1].running);
    }

    #[test]
    fn system_folders_are_never_touched() {
        for source in [
            "/",
            "/etc",
            "/etc/",
            "/var/run",
            "/var/run/docker.sock",
            "/run/systemd",
            "/dev/dri",
            "/proc/1",
            "/sys/fs/cgroup",
            "/var/lib/docker/volumes",
            "/usr/share/zoneinfo",
            "/usr/local",
            "/usr/local/",
            "/run/media",
            "/usr/local/../share",
            "/srv/../etc",
            "/home",
            "/private",
            "/private/etc",
            "/private/var/run/docker.sock",
        ] {
            assert!(Mount::Bind { source: source.into(), destination: "/x".into() }.is_system(), "{source}");
        }
        for source in ["/srv/photos", "/home/lk/photos", "/etc/nginx", "/private/etc/nginx", "/private/photos", "/developer", "/running", "/usr/local/etc/app", "/run/media/lk/disk"] {
            assert!(!Mount::Bind { source: source.into(), destination: "/x".into() }.is_system(), "{source}");
        }
        assert!(!Mount::Volume { name: "etc".into(), destination: "/etc".into() }.is_system());
    }

    #[test]
    fn commands_quote_what_they_name() {
        let bind = Mount::Bind { source: "/srv/it's".into(), destination: "/data".into() };
        assert_eq!(
            size_command(ContainerType::Docker, &bind),
            "docker run --rm -v '/srv/it'\\''s':/sbm-src:ro docker.io/library/alpine:3 du -sb /sbm-src"
        );
        assert_eq!(
            archive_command(ContainerType::Docker, &bind, "/b/1", "m1.tar.gz"),
            "docker run --rm -v '/srv/it'\\''s':/sbm-src:ro -v '/b/1':/sbm-backup docker.io/library/alpine:3 sh -c 'test -d /sbm-src && tar czf '\\''/sbm-backup/m1.tar.gz'\\'' -C /sbm-src .'"
        );
        assert_eq!(
            restore_command(ContainerType::Podman, &Mount::Volume { name: "pg".into(), destination: "/d".into() }, "/b/1", "m1.tar.gz"),
            "podman run --rm -v 'pg':/sbm-dst -v '/b/1':/sbm-backup:ro docker.io/library/alpine:3 sh -c 'tar tzf '\\''/sbm-backup/m1.tar.gz'\\'' >/dev/null && find /sbm-dst -mindepth 1 -delete && tar xzf '\\''/sbm-backup/m1.tar.gz'\\'' -C /sbm-dst'"
        );
        assert_eq!(lifecycle_command(ContainerType::Docker, &["a".into(), "b".into()], false), "docker stop 'a' 'b'");
        assert_eq!(
            project_command(ContainerType::Docker, "sbm-x"),
            "docker ps -aq --filter 'label=com.docker.compose.project=sbm-x'"
        );
        assert!(inspect_command(ContainerType::Docker, &["abc".into()]).ends_with("{{json .Mounts}}' 'abc'"));
    }
}
