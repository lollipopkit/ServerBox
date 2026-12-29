//! Standalone `serverbox.iperf` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: iPerf3/iPerf environment probing, strict input validation,
//! streaming client/server `jobs`, and reactive UI live entirely inside this
//! `wasm32-wasip2` plugin.

mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}
pub mod model;

use l10n::L10n;
use model::IperfProbe;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiHeaderAction, UiNode, UiOption, UiSpec, UiTone,
    i18n::Lang,
};
use serde_json::{Value, json};

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let t = L10n(lang);
    let c = t.common();
    let client_tab = UiNode::card(
        Some(t.client_test()),
        vec![
            UiNode::cond("isV2")
                .equals(json!(true))
                .then(vec![
                    UiNode::banner("iperf v2")
                        .icon("warning")
                        .title(t.v2_reverse_warning())
                        .tone(UiTone::Warning)
                        .build(),
                ])
                .build(),
            UiNode::input("iperf_host")
                .label(t.target_host())
                .placeholder(t.host_placeholder())
                .bind("host")
                .build(),
            UiNode::grid(
                2,
                8.0,
                vec![
                    UiNode::input("iperf_port")
                        .label(t.port())
                        .placeholder("5201")
                        .value("5201")
                        .bind("port")
                        .build(),
                    UiNode::select(
                        "iperf_protocol",
                        vec![UiOption::new("tcp", "TCP"), UiOption::new("udp", "UDP")],
                    )
                    .label(c.protocol())
                    .value("tcp")
                    .bind("protocol")
                    .build(),
                    UiNode::select(
                        "iperf_duration",
                        vec![
                            UiOption::new("5", t.duration_seconds(5)),
                            UiOption::new("10", t.duration_seconds(10)),
                            UiOption::new("20", t.duration_seconds(20)),
                            UiOption::new("30", t.duration_seconds(30)),
                            UiOption::new("60", t.duration_seconds(60)),
                        ],
                    )
                    .label(t.duration())
                    .value("10")
                    .bind("duration")
                    .build(),
                    UiNode::select(
                        "iperf_streams",
                        vec![
                            UiOption::new("1", t.one_stream()),
                            UiOption::new("2", t.streams_count(2)),
                            UiOption::new("4", t.streams_count(4)),
                            UiOption::new("8", t.streams_count(8)),
                        ],
                    )
                    .label(t.parallel_streams())
                    .value("1")
                    .bind("streams")
                    .build(),
                ],
            ),
            UiNode::input("iperf_bitrate")
                .label(t.target_bitrate())
                .placeholder(t.bitrate_placeholder())
                .bind("bitrate")
                .build(),
            UiNode::switch("iperf_reverse", t.reverse_mode())
                .subtitle(t.reverse_mode_subtitle())
                .bind("reverse")
                .build(),
            UiNode::button("iperf_start_client", t.start_client_test())
                .icon("play_arrow")
                .primary(true)
                .disabled_key("unavailable")
                .action(UiActionSpec::remote("start_client").with_send_keys([
                    "host",
                    "port",
                    "protocol",
                    "duration",
                    "streams",
                    "reverse",
                    "bitrate",
                ]))
                .build(),
        ],
    );

    let server_tab = UiNode::card(
        Some(t.server_listener()),
        vec![
            UiNode::cond("isV2")
                .equals(json!(true))
                .then(vec![
                    UiNode::banner("iperf v2")
                        .icon("warning")
                        .title(t.v2_oneoff_warning())
                        .tone(UiTone::Warning)
                        .build(),
                ])
                .build(),
            UiNode::grid(
                2,
                8.0,
                vec![
                    UiNode::input("iperf_srv_port")
                        .label(t.listen_port())
                        .placeholder("5201")
                        .value("5201")
                        .bind("serverPort")
                        .build(),
                    UiNode::input("iperf_srv_bind")
                        .label(t.bind_address())
                        .placeholder(t.all_interfaces())
                        .bind("bindAddr")
                        .build(),
                ],
            ),
            UiNode::switch("iperf_srv_oneoff", t.oneoff_mode())
                .subtitle(t.oneoff_mode_subtitle())
                .value(true)
                .bind("oneOff")
                .build(),
            UiNode::button("iperf_start_server", t.start_server())
                .icon("play_arrow")
                .primary(true)
                .disabled_key("unavailable")
                .action(UiActionSpec::remote("start_server").with_send_keys([
                    "serverPort",
                    "bindAddr",
                    "oneOff",
                ]))
                .build(),
        ],
    );

    let root = UiNode::column(
        10.0,
        vec![
            UiNode::cond("unavailable")
                .truthy(true)
                .then(vec![
                    UiNode::empty_builder(t.iperf3_not_installed())
                        .subtitle(t.iperf3_install_hint())
                        .icon("speed")
                        .action(
                            c.install(),
                            UiActionSpec::open_deps(["iperf3", "iperf"]),
                        )
                        .build(),
                ])
                .otherwise(vec![
                    UiNode::cond("versionText")
                        .truthy(true)
                        .then(vec![
                            UiNode::badge_bound("versionText")
                                .icon("speed")
                                .tone(UiTone::Success)
                                .build(),
                        ])
                        .build(),
                    UiNode::tabs(
                        "iperf_mode_tabs",
                        vec![
                            UiOption::new("client", t.tab_client()),
                            UiOption::new("server", t.tab_server()),
                        ],
                    )
                    .selected("client")
                    .bind("mode")
                    .build(),
                    UiNode::cond("mode")
                        .equals(json!("client"))
                        .then(vec![client_tab])
                        .otherwise(vec![server_tab])
                        .build(),
                ])
                .build(),
        ],
    );

    UiSpec::new(root)
        .state("mode", json!("client"))
        .state("unavailable", json!(false))
        .state("isV2", json!(false))
        .state("versionText", json!(""))
        .state("host", json!(""))
        .state("port", json!("5201"))
        .state("protocol", json!("tcp"))
        .state("duration", json!("10"))
        .state("streams", json!("1"))
        .state("bitrate", json!(""))
        .state("reverse", json!(false))
        .state("serverPort", json!("5201"))
        .state("bindAddr", json!(""))
        .state("oneOff", json!(true))
        .header_action(UiHeaderAction::new(
            "refresh",
            c.refresh(),
            "refresh",
            UiActionSpec::remote("load"),
        ))
        .init_action("load")
        .refresh_action("load")
}

pub fn build_probe_patch(probe: &IperfProbe) -> UiActionResult {
    let available = probe.binary.is_some();
    let is_v2 = probe.binary.as_deref() == Some("iperf");
    let version = probe
        .version
        .clone()
        .or_else(|| probe.binary.clone())
        .unwrap_or_default();
    patch_from(json!({
        "unavailable": !available,
        "isV2": is_v2,
        "versionText": version,
    }))
}

pub fn error_message(err: model::IperfError, lang: Lang) -> &'static str {
    let t = L10n(lang);
    match err {
        model::IperfError::EmptyHost => t.err_empty_host(),
        model::IperfError::InvalidHost => t.err_invalid_host(),
        model::IperfError::InvalidPort => t.err_invalid_port(),
        model::IperfError::InvalidProtocol => t.err_invalid_protocol(),
        model::IperfError::InvalidDuration => t.err_invalid_duration(),
        model::IperfError::InvalidStreams => t.err_invalid_streams(),
        model::IperfError::InvalidBitrate => t.err_invalid_bitrate(),
    }
}

pub fn u32_field(payload: &Value, key: &str, default: u32) -> u32 {
    match payload.get(key) {
        Some(Value::Number(n)) => n
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .unwrap_or(default),
        Some(Value::String(s)) => s.trim().parse::<u32>().unwrap_or(default),
        _ => default,
    }
}

#[cfg(target_arch = "wasm32")]
mod wasm_entry {
    use super::*;

    wit_bindgen::generate!({
        world: "serverbox:iperf/iperf@0.1.0",
        path: ["../../crates/sbm_app_runtime/wit", "wit"],
        generate_all,
    });

    use exports::serverbox::iperf::{api, jobs};
    use exports::sbm::app::ui;
    use sbm::app::{host, job, shell, types::Error};

    fn current_lang() -> Lang {
        Lang::from_tag(&host::locale())
    }

    struct IperfPlugin;

    fn probe_live() -> Result<IperfProbe, Error> {
        let out = shell::exec(model::PROBE_COMMAND, None)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        Ok(model::parse_probe(&stdout))
    }

    fn str_field<'a>(payload: &'a Value, key: &str) -> &'a str {
        payload.get(key).and_then(Value::as_str).unwrap_or("")
    }

    fn bool_field(payload: &Value, key: &str) -> bool {
        payload.get(key).and_then(Value::as_bool).unwrap_or(false)
    }

    impl api::Guest for IperfPlugin {
        fn probe() -> Result<String, Error> {
            let p = probe_live()?;
            serde_json::to_string(&p).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    impl jobs::Guest for IperfPlugin {
        fn run_client(
            host_raw: String,
            port: u32,
            protocol: String,
            duration: u32,
            streams: u32,
            reverse: bool,
            bitrate: String,
        ) -> Result<i32, Error> {
            let lang = current_lang();
            let args = model::validate_client(
                &host_raw,
                port,
                &protocol,
                duration,
                streams,
                reverse,
                &bitrate,
            )
            .map_err(|e| Error::InvalidArgument(error_message(e, lang).into()))?;
            let cmd = model::client_command(&args);
            let t = L10n(lang);
            let proto = args.protocol.to_ascii_uppercase();
            let msg = if args.reverse {
                t.job_starting_client_reverse(
                    &args.host,
                    args.port,
                    &proto,
                    args.duration,
                    args.streams,
                )
            } else {
                t.job_starting_client(&args.host, args.port, &proto, args.duration, args.streams)
            };
            job::line(&msg);
            job::run(&cmd)
        }

        fn run_server(port: u32, bind_addr: String, one_off: bool) -> Result<i32, Error> {
            let lang = current_lang();
            let cmd = model::server_command(port, &bind_addr, one_off)
                .map_err(|e| Error::InvalidArgument(error_message(e, lang).into()))?;
            let t = L10n(lang);
            let msg = if one_off {
                t.job_starting_server_oneoff(port)
            } else {
                t.job_starting_server(port)
            };
            job::line(&msg);
            job::run(&cmd)
        }
    }

    impl ui::Guest for IperfPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(current_lang())
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = current_lang();
            let payload: Value =
                serde_json::from_str(&payload_json).unwrap_or(Value::Object(Default::default()));
            let result = match action_id.as_str() {
                "load" => {
                    let probe = probe_live()?;
                    build_probe_patch(&probe)
                }
                "start_client" => {
                    let port = match model::parse_port(str_field(&payload, "port")) {
                        Ok(p) => p,
                        Err(e) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, error_message(e, lang))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let duration = u32_field(&payload, "duration", 10);
                    let streams = u32_field(&payload, "streams", 1);
                    let protocol = str_field(&payload, "protocol");
                    let reverse = bool_field(&payload, "reverse");
                    let bitrate = str_field(&payload, "bitrate");
                    match model::validate_client(
                        str_field(&payload, "host"),
                        port,
                        protocol,
                        duration,
                        streams,
                        reverse,
                        bitrate,
                    ) {
                        Ok(args) => UiActionResult::new().run_job(
                            "runClient",
                            Some(json!({
                                "host": args.host,
                                "port": args.port,
                                "protocol": args.protocol,
                                "duration": args.duration,
                                "streams": args.streams,
                                "reverse": args.reverse,
                                "bitrate": args.bitrate.unwrap_or_default(),
                            })),
                            Some(format!("iPerf → {}:{}", args.host, args.port)),
                        ),
                        Err(e) => UiActionResult::new().toast(UiTone::Danger, error_message(e, lang)),
                    }
                }
                "start_server" => {
                    let port = match model::parse_port(str_field(&payload, "serverPort")) {
                        Ok(p) => p,
                        Err(e) => {
                            return UiActionResult::new()
                                .toast(UiTone::Danger, error_message(e, lang))
                                .to_json()
                                .map_err(|e| Error::Internal(e.to_string()));
                        }
                    };
                    let bind_addr = str_field(&payload, "bindAddr");
                    let one_off = bool_field(&payload, "oneOff");
                    let title = L10n(lang).job_title_server(port);
                    match model::server_command(port, bind_addr, one_off) {
                        Ok(_) => UiActionResult::new().run_job(
                            "runServer",
                            Some(json!({
                                "port": port,
                                "bindAddr": bind_addr.trim(),
                                "oneOff": one_off,
                            })),
                            Some(title),
                        ),
                        Err(e) => UiActionResult::new().toast(UiTone::Danger, error_message(e, lang)),
                    }
                }
                _ => UiActionResult::new().toast(
                    UiTone::Warning,
                    L10n(lang).unknown_action(&action_id),
                ),
            };
            result
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn card() -> Result<String, Error> {
            let probe = probe_live()?;
            let Some(binary) = probe.binary else {
                return serde_json::to_string(&UiNode::hidden())
                    .map_err(|e| Error::Internal(e.to_string()));
            };
            let node = UiNode::row(
                8.0,
                vec![
                    UiNode::badge(binary)
                        .icon("network")
                        .tone(UiTone::Success)
                        .build(),
                    UiNode::text(probe.version.unwrap_or_default())
                        .style("caption")
                        .build(),
                ],
            );
            serde_json::to_string(&node).map_err(|e| Error::Internal(e.to_string()))
        }
    }

    export!(IperfPlugin);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spec_stays_within_host_limits() {
        let spec = build_spec(Lang::En);
        assert!(spec.initial_state.len() <= 64);
        assert!(spec.derived.len() <= 32);
        assert!(spec.sheets.len() <= 16);
        let json = spec.to_json().expect("serialize");
        let rt: UiSpec = serde_json::from_str(&json).expect("deserialize");
        assert_eq!(rt, spec);
        assert!(build_spec(Lang::Zh).to_json().unwrap().contains("客户端测试"));
        assert!(build_spec(Lang::Ja).to_json().unwrap().contains("クライアントテスト"));
        assert!(build_spec(Lang::De).to_json().unwrap().contains("Client-Test"));
        assert_eq!(error_message(model::IperfError::EmptyHost, Lang::En), "Target host is required");
        assert_eq!(error_message(model::IperfError::InvalidPort, Lang::Ja), "ポートは 1〜65535 の範囲で指定してください");
    }

    #[test]
    fn u32_field_accepts_numbers_and_strings() {
        let p = json!({"duration": 30, "streams": "4"});
        assert_eq!(u32_field(&p, "duration", 10), 30);
        assert_eq!(u32_field(&p, "streams", 1), 4);
        assert_eq!(u32_field(&p, "missing", 7), 7);

        let v2_patch = build_probe_patch(&IperfProbe {
            binary: Some("iperf".into()),
            version: Some("iperf version 2.1.9".into()),
        });
        assert_eq!(v2_patch.patch.get("isV2"), Some(&json!(true)));
    }
}
