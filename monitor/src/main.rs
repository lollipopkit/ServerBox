// See lib.rs: deep ntex service generics exceed the default query depth
#![recursion_limit = "256"]

use anyhow::Result;
use server_box_monitor::cli::{build_cli, handle_matches};

#[ntex::main]
async fn main() -> Result<()> {
    // Load .env file into private memory (never mutating std::env)
    server_box_monitor::core::config::load_dotenv();

    // Initialize tracing using process RUST_LOG or private .env RUST_LOG
    let env_filter = server_box_monitor::core::config::env_var("RUST_LOG")
        .and_then(|spec| tracing_subscriber::EnvFilter::try_new(spec).ok())
        .unwrap_or_else(|| tracing_subscriber::EnvFilter::new("info"));
    tracing_subscriber::fmt().with_env_filter(env_filter).init();
    
    // Parse CLI arguments
    let matches = build_cli().get_matches();
    
    // Handle the CLI command
    handle_matches(matches).await?;
    
    Ok(())
}
