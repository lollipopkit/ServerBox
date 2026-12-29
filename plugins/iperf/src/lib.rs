//! Standalone `serverbox.iperf` plugin for ServerBox App & Monitor.
//!
//! Zero host crate dependencies (`sbm_parser` is NOT imported) and zero `regex`
//! dependency: iPerf3/iPerf environment probing, strict input validation,
//! streaming client/server `jobs`, and reactive UI live entirely inside this
//! `wasm32-wasip2` plugin.

pub mod model;

use model::IperfProbe;
use sbm_plugin_sdk::{
    UiActionResult, UiActionSpec, UiHeaderAction, UiNode, UiOption, UiSpec, UiTone,
    i18n::{Lang, pick_zh_tw},
};
use serde_json::{Value, json};

fn patch_from(obj: Value) -> UiActionResult {
    UiActionResult::from_object(obj)
}

pub fn build_spec(lang: Lang) -> UiSpec {
    let client_tab = UiNode::card(
        Some(pick_zh_tw(lang, "Client test", "客户端测试", "用戶端測試")),
        vec![
            UiNode::cond("isV2")
                .equals(json!(true))
                .then(vec![
                    UiNode::banner("iperf v2")
                        .icon("warning")
                        .title(pick_zh_tw(
                            lang,
                            "Reverse mode (-R) requires iperf3.",
                            "反向模式 (-R) 需要 iperf3。",
                            "反向模式 (-R) 需要 iperf3。",
                        ))
                        .tone(UiTone::Warning)
                        .build(),
                ])
                .build(),
            UiNode::input("iperf_host")
                .label(pick_zh_tw(lang, "Target host", "目标主机", "目標主機"))
                .placeholder(pick_zh_tw(
                    lang,
                    "IP or hostname (e.g. 192.168.1.10)",
                    "IP 或主机名（例如 192.168.1.10）",
                    "IP 或主機名稱（例如 192.168.1.10）",
                ))
                .bind("host")
                .build(),
            UiNode::grid(
                2,
                8.0,
                vec![
                    UiNode::input("iperf_port")
                        .label(pick_zh_tw(lang, "Port", "端口", "連接埠"))
                        .placeholder("5201")
                        .value("5201")
                        .bind("port")
                        .build(),
                    UiNode::select(
                        "iperf_protocol",
                        vec![UiOption::new("tcp", "TCP"), UiOption::new("udp", "UDP")],
                    )
                    .label(pick_zh_tw(lang, "Protocol", "协议", "通訊協定"))
                    .value("tcp")
                    .bind("protocol")
                    .build(),
                    UiNode::select(
                        "iperf_duration",
                        vec![
                            UiOption::new("5", pick_zh_tw(lang, "5 seconds", "5 秒", "5 秒")),
                            UiOption::new("10", pick_zh_tw(lang, "10 seconds", "10 秒", "10 秒")),
                            UiOption::new("20", pick_zh_tw(lang, "20 seconds", "20 秒", "20 秒")),
                            UiOption::new("30", pick_zh_tw(lang, "30 seconds", "30 秒", "30 秒")),
                            UiOption::new("60", pick_zh_tw(lang, "60 seconds", "60 秒", "60 秒")),
                        ],
                    )
                    .label(pick_zh_tw(lang, "Duration", "时长", "持續時間"))
                    .value("10")
                    .bind("duration")
                    .build(),
                    UiNode::select(
                        "iperf_streams",
                        vec![
                            UiOption::new("1", pick_zh_tw(lang, "1 stream", "1 流", "1 串流")),
                            UiOption::new("2", pick_zh_tw(lang, "2 streams", "2 流", "2 串流")),
                            UiOption::new("4", pick_zh_tw(lang, "4 streams", "4 流", "4 串流")),
                            UiOption::new("8", pick_zh_tw(lang, "8 streams", "8 流", "8 串流")),
                        ],
                    )
                    .label(pick_zh_tw(
                        lang,
                        "Parallel streams (-P)",
                        "并发流 (-P)",
                        "並行串流 (-P)",
                    ))
                    .value("1")
                    .bind("streams")
                    .build(),
                ],
            ),
            UiNode::input("iperf_bitrate")
                .label(pick_zh_tw(
                    lang,
                    "Target bitrate (optional, e.g. 100M, 1G, 0 = unlimited)",
                    "目标速率（可选，如 100M、1G，0 表示不限）",
                    "目標速率（選填，如 100M、1G，0 表示不限）",
                ))
                .placeholder(pick_zh_tw(
                    lang,
                    "Leave empty for default",
                    "留空使用默认值",
                    "留空使用預設值",
                ))
                .bind("bitrate")
                .build(),
            UiNode::switch(
                "iperf_reverse",
                pick_zh_tw(lang, "Reverse mode (-R)", "反向模式 (-R)", "反向模式 (-R)"),
            )
            .subtitle(pick_zh_tw(
                lang,
                "Server sends, client receives (download test)",
                "服务端发送、客户端接收（下行测试）",
                "伺服端傳送、用戶端接收（下載測試）",
            ))
            .bind("reverse")
            .build(),
            UiNode::button(
                "iperf_start_client",
                pick_zh_tw(lang, "Start client test", "开始客户端测试", "開始用戶端測試"),
            )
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
        Some(pick_zh_tw(lang, "Server listener", "服务端监听", "伺服端監聽")),
        vec![
            UiNode::cond("isV2")
                .equals(json!(true))
                .then(vec![
                    UiNode::banner("iperf v2")
                        .icon("warning")
                        .title(pick_zh_tw(
                            lang,
                            "One-off mode (-1) requires iperf3; disable it to run iperf v2.",
                            "单次模式 (-1) 需要 iperf3；运行 iperf v2 请先关闭该选项。",
                            "單次模式 (-1) 需要 iperf3；執行 iperf v2 請先關閉此選項。",
                        ))
                        .tone(UiTone::Warning)
                        .build(),
                ])
                .build(),
            UiNode::grid(
                2,
                8.0,
                vec![
                    UiNode::input("iperf_srv_port")
                        .label(pick_zh_tw(lang, "Listen port", "监听端口", "監聽連接埠"))
                        .placeholder("5201")
                        .value("5201")
                        .bind("serverPort")
                        .build(),
                    UiNode::input("iperf_srv_bind")
                        .label(pick_zh_tw(
                            lang,
                            "Bind address (optional)",
                            "绑定地址（可选）",
                            "繫結位址（選填）",
                        ))
                        .placeholder(pick_zh_tw(lang, "All interfaces", "所有网卡", "所有介面"))
                        .bind("bindAddr")
                        .build(),
                ],
            ),
            UiNode::switch(
                "iperf_srv_oneoff",
                pick_zh_tw(
                    lang,
                    "Exit after one client test (-1)",
                    "单次测试后退出 (-1)",
                    "單次測試後退出 (-1)",
                ),
            )
            .subtitle(pick_zh_tw(
                lang,
                "Stops server automatically after a single run",
                "完成一次测试后自动停止服务端",
                "完成一次測試後自動停止伺服端",
            ))
            .value(true)
            .bind("oneOff")
            .build(),
            UiNode::button(
                "iperf_start_server",
                pick_zh_tw(
                    lang,
                    "Start iPerf3 server",
                    "启动 iPerf3 服务端",
                    "啟動 iPerf3 伺服端",
                ),
            )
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
                    UiNode::empty_builder(pick_zh_tw(
                        lang,
                        "iperf3 not installed",
                        "未安装 iperf3",
                        "未安裝 iperf3",
                    ))
                    .subtitle(pick_zh_tw(
                        lang,
                        "Install iperf3 on this host via apt, dnf, apk, or brew.",
                        "请通过 apt、dnf、apk 或 brew 在此主机上安装 iperf3。",
                        "請透過 apt、dnf、apk 或 brew 在此主機上安裝 iperf3。",
                    ))
                    .icon("speed")
                    .action(
                        pick_zh_tw(lang, "Install", "安装", "安裝"),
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
                            UiOption::new("client", pick_zh_tw(lang, "Client", "客户端", "用戶端")),
                            UiOption::new("server", pick_zh_tw(lang, "Server", "服务端", "伺服端")),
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
            pick_zh_tw(lang, "Refresh", "刷新", "重新整理"),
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

#[cfg(target_arch = "wasm32")]
fn error_message(err: model::IperfError, lang: Lang) -> &'static str {
    match err {
        model::IperfError::EmptyHost => {
            pick_zh_tw(lang, "Target host is required", "请填写目标主机", "請填寫目標主機")
        }
        model::IperfError::InvalidHost => pick_zh_tw(
            lang,
            "Invalid hostname or IP address",
            "无效的主机名或 IP 地址",
            "無效的主機名稱或 IP 位址",
        ),
        model::IperfError::InvalidPort => pick_zh_tw(
            lang,
            "Port must be between 1 and 65535",
            "端口必须在 1 到 65535 之间",
            "連接埠必須介於 1 到 65535 之間",
        ),
        model::IperfError::InvalidProtocol => pick_zh_tw(
            lang,
            "Protocol must be tcp or udp",
            "协议必须为 tcp 或 udp",
            "通訊協定必須為 tcp 或 udp",
        ),
        model::IperfError::InvalidDuration => pick_zh_tw(
            lang,
            "Duration must be between 1 and 300 seconds",
            "时长必须在 1 到 300 秒之间",
            "持續時間必須介於 1 到 300 秒之間",
        ),
        model::IperfError::InvalidStreams => pick_zh_tw(
            lang,
            "Parallel streams must be between 1 and 64",
            "并发流数必须在 1 到 64 之间",
            "並行串流數必須介於 1 到 64 之間",
        ),
        model::IperfError::InvalidBitrate => pick_zh_tw(
            lang,
            "Invalid bitrate (e.g. 100M, 1G, 500K, or 0 for unlimited)",
            "无效的速率（如 100M、1G、500K，0 表示不限）",
            "無效的速率（如 100M、1G、500K，0 表示不限）",
        ),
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
    use sbm::app::{job, shell, types::Error};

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
            let lang = Lang::from_tag(&sbm::app::host::locale());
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
            let rev_note = if args.reverse {
                pick_zh_tw(lang, ", reverse", "，反向", "，反向")
            } else {
                ""
            };
            job::line(&match lang {
                Lang::Zh => format!(
                    "正在启动 iPerf 客户端 -> {}:{} ({}，{}秒，{} 流{rev_note})",
                    args.host,
                    args.port,
                    args.protocol.to_ascii_uppercase(),
                    args.duration,
                    args.streams,
                ),
                Lang::ZhTw => format!(
                    "正在啟動 iPerf 用戶端 -> {}:{} ({}，{}秒，{} 串流{rev_note})",
                    args.host,
                    args.port,
                    args.protocol.to_ascii_uppercase(),
                    args.duration,
                    args.streams,
                ),
                _ => format!(
                    "Starting iPerf client -> {}:{} ({}, {}s, {} streams{rev_note})",
                    args.host,
                    args.port,
                    args.protocol.to_ascii_uppercase(),
                    args.duration,
                    args.streams,
                ),
            });
            job::run(&cmd)
        }

        fn run_server(port: u32, bind_addr: String, one_off: bool) -> Result<i32, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
            let cmd = model::server_command(port, &bind_addr, one_off)
                .map_err(|e| Error::InvalidArgument(error_message(e, lang).into()))?;
            let one_note = if one_off {
                pick_zh_tw(lang, " (one-off)", "（单次）", "（單次）")
            } else {
                ""
            };
            job::line(&match lang {
                Lang::Zh => format!("正在端口 {port} 启动 iPerf3 服务端{one_note}"),
                Lang::ZhTw => format!("正在連接埠 {port} 啟動 iPerf3 伺服端{one_note}"),
                _ => format!("Starting iPerf3 server on port {port}{one_note}"),
            });
            job::run(&cmd)
        }
    }

    impl ui::Guest for IperfPlugin {
        fn spec() -> Result<String, Error> {
            build_spec(Lang::from_tag(&sbm::app::host::locale()))
                .to_json()
                .map_err(|e| Error::Internal(e.to_string()))
        }

        fn action(action_id: String, payload_json: String) -> Result<String, Error> {
            let lang = Lang::from_tag(&sbm::app::host::locale());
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
                    let title = match lang {
                        Lang::Zh => format!("iPerf3 服务端 :{port}"),
                        Lang::ZhTw => format!("iPerf3 伺服端 :{port}"),
                        _ => format!("iPerf3 Server :{port}"),
                    };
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
                    format!(
                        "{}: {action_id}",
                        pick_zh_tw(lang, "Unknown action", "未知操作", "未知操作")
                    ),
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
