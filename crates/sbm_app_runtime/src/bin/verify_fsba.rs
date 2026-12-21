//! Verifies `.fsba` package signatures using `sbm_app_runtime::package::unpack_fsba_files`
//! and `sbm_app_runtime::sign::signer`.
//!
//! Used by `scripts/plugin-dev.py` as an offline fallback when the host's
//! `openssl` CLI predates 3.5 and lacks FIPS 204 ML-DSA support.

use std::fs::File;
use std::io::Read;
use std::process::ExitCode;

use sbm_app_runtime::{package, sign};

fn verify_one(path: &str) -> Result<&'static str, String> {
    let file = File::open(path).map_err(|e| format!("{path}: {e}"))?;
    let limit = package::MAX_PACKAGE_BYTES as u64;
    let mut bytes = Vec::new();
    file.take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("{path}: {e}"))?;
    if bytes.len() > package::MAX_PACKAGE_BYTES {
        return Err(format!("{path}: archive exceeds {limit} bytes"));
    }
    let files = package::unpack_fsba_files(&bytes).map_err(|e| format!("{path}: {e}"))?;
    match sign::signer(&files) {
        Ok(Some(key_id)) => Ok(key_id),
        Ok(None) => Err(format!("{path}: unsigned or unknown signing key")),
        Err(err) => Err(format!("{path}: signature verification failed ({err})")),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        eprintln!("usage: verify_fsba <package.fsba>...");
        return ExitCode::from(2);
    }
    for path in &args {
        match verify_one(path) {
            Ok(key_id) => println!("{path}: ok ({key_id})"),
            Err(err) => {
                eprintln!("{err}");
                return ExitCode::FAILURE;
            }
        }
    }
    ExitCode::SUCCESS
}
