//! What only happens over HTTP/2, which a browser speaks to an agent with
//! TLS.

mod common;

use std::time::Duration;

use common::machine::{SECRET, server_h2};
use sbm_parser::protocol::{HEADER, PROTOCOL};
use serde_json::json;
use server_box_monitor::api::auth::generate_token;

/// ntex drops the handler of a request whose page was closed, and the command
/// went with it: `api::to_the_end`, around every route.
#[cfg(unix)]
#[ntex::test]
async fn a_command_goes_on_when_its_page_is_closed() {
    let srv = server_h2().await;
    let dir = tempfile::tempdir().unwrap();
    let (begun, ended) = (dir.path().join("begun"), dir.path().join("ended"));
    let cmd = format!("touch '{}'; sleep 0.3; touch '{}'", begun.display(), ended.display());
    let client = reqwest::Client::builder().no_proxy().http2_prior_knowledge().build().unwrap();
    let request = client
        .post(srv.url("/api/v1/exec"))
        .bearer_auth(generate_token(SECRET).unwrap())
        .header(HEADER, PROTOCOL.to_string())
        .json(&json!({ "cmd": cmd }));
    let appears = async |path: &std::path::Path| {
        while !path.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    tokio::select! {
        answer = request.send() => panic!("{answer:?}"),
        () = appears(&begun) => {}
    }
    tokio::time::timeout(Duration::from_secs(10), appears(&ended)).await.expect("the command ended with its page");
}
