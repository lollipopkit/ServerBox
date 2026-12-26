//! A command reaches the guest with what it was asked for on, and only one the
//! manifest declares.

use std::path::PathBuf;
use std::sync::Arc;

use serde_json::{Value, json};
use tempfile::tempdir;

use sbm_app_runtime::commands::{CommandCall, CommandError, CommandTarget};
use sbm_app_runtime::engine::build_engine;
use sbm_app_runtime::manager::{CommandFailure, InvokeFailure, ManagerError, PluginManager};
use sbm_app_runtime::package::PackageError;
use sbm_app_runtime::runtime::PureSpecHost;

/// A component that exports nothing: the preamble alone.
const MUTE: &[u8] = b"\0asm\x0d\0\x01\0";

fn probe_wasm() -> Vec<u8> {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
    let target = root.join("target/app-guests");
    let status = std::process::Command::new(env!("CARGO"))
        .args(["build", "--release", "--target", "wasm32-wasip2", "--manifest-path"])
        .arg(root.join("monitor/tests/apps/probe/Cargo.toml"))
        .arg("--target-dir")
        .arg(&target)
        .env_remove("RUSTFLAGS")
        .status()
        .expect("cargo");
    assert!(status.success(), "building the probe needs `rustup target add wasm32-wasip2`");
    std::fs::read(target.join("wasm32-wasip2/release/sbm_app_probe.wasm")).unwrap()
}

#[tokio::test]
async fn a_command_runs_on_what_it_was_asked_for() {
    let dev = tempdir().unwrap();
    let manifest = |commands: Value| {
        json!({ "publisher": "example", "name": "probe", "version": "1.0.0", "api": 2, "kind": "wasm",
                "title": "Probe", "permissions": ["process", "root", "network"], "commands": commands })
        .to_string()
    };
    let commands = json!([
        { "id": "clean", "title": { "en": "Clean", "de": "Aufräumen" }, "contexts": ["server", "file", "container", "process"],
          "args": [{ "key": "days", "title": "Days", "type": "number", "default": 7, "integer": true }] },
        { "id": "silent", "title": "Silent", "contexts": ["global"], "destructive": true },
    ]);
    std::fs::write(dev.path().join("backend.wasm"), probe_wasm()).unwrap();
    std::fs::write(dev.path().join("manifest.json"), manifest(commands.clone())).unwrap();
    let mgr = PluginManager::with_engine(tempdir().unwrap().keep(), build_engine(cfg!(feature = "pulley")).unwrap()).unwrap();
    let snap = mgr.mount_dev_dir(dev.path().to_path_buf(), "de", true).unwrap();
    assert_eq!(snap.commands.iter().map(|c| c.title_for("")).collect::<Vec<_>>(), ["Aufräumen", "Silent"]);

    let run = async |command: &str, target: CommandTarget, args: Value| {
        let call = CommandCall {
            command: command.into(),
            server_id: (target != CommandTarget::Global).then(|| "s".into()),
            target,
            args: args.as_object().unwrap().clone(),
        };
        mgr.run_command("example.probe", &call, |_, _| Arc::new(PureSpecHost), None).await
    };
    for (target, said) in [
        (CommandTarget::Server, r#"clean s server {"days":3.0}"#),
        (CommandTarget::File { path: "/a b".into(), directory: true }, r#"clean s folder /a b {"days":3.0}"#),
        (CommandTarget::Container { id: "c1".into(), name: "web".into() }, r#"clean s container c1 web {"days":3.0}"#),
        (CommandTarget::Process { pid: 7, name: "sh".into() }, r#"clean s process 7 sh {"days":3.0}"#),
    ] {
        assert_eq!(run("clean", target, json!({ "days": 3 })).await.unwrap().as_deref(), Some(said));
    }
    assert_eq!(run("silent", CommandTarget::Global, json!({})).await.unwrap(), None);

    let refused = |r| match r {
        Err(CommandFailure::Refused(e)) => e,
        other => panic!("{other:?}"),
    };
    assert_eq!(refused(run("clean", CommandTarget::Global, json!({})).await), CommandError::WrongContext);
    assert_eq!(refused(run("other", CommandTarget::Server, json!({})).await), CommandError::Unknown);
    assert!(matches!(refused(run("clean", CommandTarget::Server, json!({ "days": 0.5 })).await), CommandError::Arguments(_)));

    mgr.set_enabled("example.probe", false, "en").unwrap();
    assert!(matches!(
        run("silent", CommandTarget::Global, json!({})).await,
        Err(CommandFailure::Invoke(InvokeFailure::Manager(ManagerError::Disabled(_))))
    ));

    // One that declares commands and runs none is not installed.
    std::fs::write(dev.path().join("backend.wasm"), MUTE).unwrap();
    let mute = |r| matches!(r, Err(ManagerError::Package(PackageError::InvalidManifest(why))) if why.contains("sbm:app/commands"));
    assert!(mute(mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true)));
    std::fs::write(dev.path().join("manifest.json"), manifest(json!([]))).unwrap();
    assert!(!mute(mgr.mount_dev_dir(dev.path().to_path_buf(), "en", true)));
}
