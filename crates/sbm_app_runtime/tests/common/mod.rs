use std::path::PathBuf;
use std::process::Command;
use std::sync::OnceLock;

/// `monitor/tests/apps/probe` built for wasm32-wasip2, once per test binary,
/// where the agent's tests build it and CI caches it.
pub fn probe_wasm() -> &'static [u8] {
    static WASM: OnceLock<Vec<u8>> = OnceLock::new();
    WASM.get_or_init(|| {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
        let target = root.join("target/app-guests");
        let status = Command::new(env!("CARGO"))
            .args(["build", "--release", "--target", "wasm32-wasip2", "--manifest-path"])
            .arg(root.join("monitor/tests/apps/probe/Cargo.toml"))
            .arg("--target-dir")
            .arg(&target)
            .env_remove("RUSTFLAGS")
            .status()
            .expect("cargo");
        assert!(status.success(), "building the probe needs `rustup target add wasm32-wasip2`");
        std::fs::read(target.join("wasm32-wasip2/release/sbm_app_probe.wasm")).unwrap()
    })
}
