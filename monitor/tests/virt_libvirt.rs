//! `/api/v1/virt` on a libvirt host, with a `virsh` (and a `sudo`) that answer
//! from a folder: how long a change may take, what of it others on the machine
//! can read, and that a base image is not given to a guest.
#![cfg(unix)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use ntex::http::Method;
use serde_json::{Value, json};
use server_box_monitor::core::config::Config;

use common::machine::{call, server_with};

const GUEST: &str = "1438b9e3-f647-47ee-8ed2-6dbc3adccd68";

const VIRSH: &str = r#"#!/bin/sh
d=$(dirname "$0")
if [ -f "$d/root_only" ] && [ "$SBM_TEST_SUDO" != 1 ]; then
  echo "error: failed to connect to the hypervisor" >&2
  echo "error: Failed to connect socket to '/var/run/libvirt/libvirt-sock': Permission denied" >&2
  exit 1
fi
while :; do case "$1" in --connect) shift 2 ;; -*) shift ;; *) break ;; esac; done
echo "$*" >>"$d/log"
case "$*" in
  "pool-list --all --autostart"*) ;;
  pool-list*) echo images ;;
  pool-dumpxml*) echo "<pool type='dir'><name>images</name><target><path>/img</path></target></pool>" ;;
  vol-list*) printf ' Name   Path\n-----\n base.qcow2   /img/base.qcow2\n over.qcow2   /img/over.qcow2\n free.qcow2   /img/free.qcow2\n' ;;
  "vol-dumpxml"*over.qcow2*) echo "<volume type='file'><name>over.qcow2</name><target><path>/img/over.qcow2</path><format type='qcow2'/></target><backingStore><path>/img/base.qcow2</path></backingStore></volume>" ;;
  "vol-dumpxml"*free.qcow2*) echo "<volume type='file'><name>free.qcow2</name><target><path>/img/free.qcow2</path><format type='qcow2'/></target></volume>" ;;
  "vol-dumpxml"*) echo "<volume type='file'><name>base.qcow2</name><target><path>/img/base.qcow2</path><format type='qcow2'/></target></volume>" ;;
  "list --all --uuid --name") echo "GUEST vm" ;;
  "list --all --uuid"*) echo GUEST ;;
  domblklist*) echo " file   disk   vda   /img/vm.qcow2" ;;
  dumpxml*) echo "<domain type='kvm'><name>vm</name><uuid>GUEST</uuid><memory unit='KiB'>524288</memory><vcpu>1</vcpu><os><type arch='x86_64' machine='pc-q35-10.0'>hvm</type></os><devices><disk type='file' device='disk'><driver name='qemu' type='qcow2'/><source file='/img/vm.qcow2'/><target dev='vda' bus='virtio'/></disk></devices></domain>" ;;
  dominfo*) printf 'Id:             -\nName:           vm\nAutostart:      disable\n' ;;
  pool-refresh*) sleep 2; touch "$d/refreshed" ;;
esac
exit 0
"#;

/// Runs its command, as root would, and keeps what it was given of it.
const SUDO: &str = r#"#!/bin/sh
d=$(dirname "$0")
echo "$*" >>"$d/sudo_log"
while :; do case "$1" in -n) shift ;; *) break ;; esac; done
for a in "$@"; do [ -f "$a" ] && (stat -c %a "$a" 2>/dev/null || stat -f %Lp "$a") >>"$d/sudo_modes"; done
SBM_TEST_SUDO=1 exec "$@"
"#;

/// The folder with both, first on this process's `PATH`: one for the file, as
/// the environment is.
fn host() -> &'static Path {
    static HOST: OnceLock<PathBuf> = OnceLock::new();
    HOST.get_or_init(|| {
        let d = std::env::temp_dir().join(format!("sbm-virt-libvirt-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        for (name, text) in [("virsh", VIRSH), ("sudo", SUDO)] {
            std::fs::write(d.join(name), text.replace("GUEST", GUEST)).unwrap();
            std::fs::set_permissions(d.join(name), std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        let path = format!("{}:{}", d.display(), std::env::var("PATH").unwrap());
        // SAFETY: before any other thread of the test reads the environment.
        unsafe { std::env::set_var("PATH", path) };
        d
    })
}

fn read(name: &str) -> String {
    std::fs::read_to_string(host().join(name)).unwrap_or_default()
}

/// An operator's bound of a second on `/exec`, which a change outlasts.
fn config() -> Config {
    let mut config = Config::default();
    config.remote_access.get_or_insert_default().exec.timeout_secs = Some(1);
    config
}

/// In one test, as they share the folder and what it is told to answer.
#[ntex::test]
async fn a_libvirt_host() {
    host();
    let (srv, _) = server_with(config()).await;
    let post = async |path: &str, body: Value| call(&srv, true, Method::POST, path, Some(body)).await;
    let refresh = || json!({"change": {"op": "pool_refresh", "pool": "images"}});

    // Longer than `[remote_access.exec]` lets a command run.
    let (status, body) = post("/api/v1/virt/manage", refresh()).await;
    assert_eq!((status, &body["error"]), (200, &Value::Null), "{body}");
    assert!(host().join("refreshed").exists());

    // A base image is not a disk to attach; another volume is.
    let (_, hw) = post("/api/v1/virt/hardware", json!({"guest": GUEST})).await;
    let revision = hw["hardware"]["revision"].as_str().unwrap_or_else(|| panic!("{hw}")).to_owned();
    let attach = |volume: &str| {
        json!({"guest": GUEST, "revision": revision, "change": {"op": "attach_volume", "volume": {"pool": "images", "volume": volume}, "mount_point": null}})
    };
    let (_, body) = post("/api/v1/virt/hardware/change", attach("base.qcow2")).await;
    assert_eq!(body["error"]["detail"]["issue"], "volume_in_use", "{body}");
    assert!(!read("log").contains("attach-disk"));
    let (_, body) = post("/api/v1/virt/hardware/change", attach("free.qcow2")).await;
    assert_eq!(body["error"], Value::Null, "{body}");
    assert!(read("log").contains("attach-disk"));

    // Through sudo, nothing of the script is in its arguments: a definition
    // holds the console's password.
    std::fs::write(host().join("root_only"), "").unwrap();
    let (_, body) = post("/api/v1/virt/hardware/change", json!({"guest": GUEST, "revision": revision, "change": {"op": "set_cpu", "sockets": 1, "cores": 2, "online": null, "cpu_type": null}})).await;
    assert_eq!(body["error"], Value::Null, "{body}");
    assert!(read("log").contains("define --file"), "{}", read("log"));
    let given = read("sudo_log");
    assert!(!given.is_empty() && !given.contains("virsh") && !given.contains("<domain"), "{given}");
    let raw_modes = read("sudo_modes");
    let modes: Vec<&str> = raw_modes.lines().collect();
    assert!(!modes.is_empty() && modes.iter().all(|mode| *mode == "600"), "{modes:?}");
    let _ = std::fs::remove_dir_all(host());
}
