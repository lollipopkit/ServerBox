---
title: 插件开发指南
description: 构建、热重载并打包面向 ServerBox App 与 Monitor 的跨端 WebAssembly（.fsba）插件
---

ServerBox 插件是基于 **WebAssembly Component Model** 的 `.fsba` 归档包（gzipped tar），目标为 `wasm32-wasip2`。同一份插件包可同时运行在 Flutter App（Linux、Windows、Android 使用 Cranelift；iOS 与 macOS 使用 Wasmtime Pulley64 字节码解释器）与 [ServerBox Monitor](/docs/zh/advanced/monitor-agent/) 中。

如需编写仅面向 Monitor 网页桌面的自定义 HTML/iframe 桌面应用，请参阅[开发桌面应用](/docs/zh/development/desk-apps/)。

## 目录结构

仓库 [`plugins/`](https://github.com/lollipopkit/ServerBox/tree/main/plugins) 下的官方内置插件均采用相同的独立结构：

```text
my-plugin/
  manifest.json      元数据、权限声明、目标 OS 与详情页 cardSlot
  Cargo.toml         独立 crate（`crate-type = ["cdylib", "rlib"]`）
  wit/my_plugin.wit  导入 `sbm:app/imports@0.1.0` 的 WIT world
  src/lib.rs         Wasm 导出（`ui`，可选 `probes` / `hooks` / `api` / `jobs`）
  src/model.rs       纯解析逻辑，可直接在宿主机跑 `cargo test`
```

## 清单文件（`manifest.json`）

```json
{
  "publisher": "acme",
  "name": "sensors",
  "version": "0.1.0",
  "api": 2,
  "kind": "wasm",
  "title": { "en": "Sensors", "zh": "传感器" },
  "description": { "en": "Hardware temperatures and fan speeds.", "zh": "硬件温度与风扇转速。" },
  "glyph": "thermostat",
  "tone": "amber",
  "permissions": ["process", "metrics"],
  "os": ["linux", "windows"],
  "hosts": ["app", "monitor"],
  "cardSlot": "hardware"
}
```

| 字段 | 约束说明 |
|---|---|
| `publisher`、`name` | 小写 `[a-z][a-z0-9_]*`（publisher 2–24 字符，name 1–24 字符）；插件 ID 为 `<publisher>.<name>`；`"serverbox"` 保留给官方签名包。 |
| `version` | App 端要求 1–64 字节（trim 后非空，不做 semver 正则校验）；Monitor 端要求 1–32 个无控制字符的字符。 |
| `api`、`kind` | 固定为 `2` 与 `"wasm"`。 |
| `title`、`description` | 字符串或按语言索引的映射表（`{"en": "...", "zh": "..."}`；Monitor 端要求必须包含 `"en"` 键）。 |
| `glyph`、`tone` | Material 图标名与 Monitor 白名单色调（`berry`、`soft`、`ink`、`sky`、`teal`、`violet`、`amber`、`leaf`、`pale`、`bright`、`mist`）。 |
| `permissions` | 权限白名单：`status`、`metrics`、`process`、`root`、`network`、`notifications`、`background`、`providers`。 |
| `os` | 可选目标系统过滤（`linux`、`macos`、`darwin`、`windows`、`freebsd`、`bsd`、`other`）；留空表示全平台。 |
| `hosts` | 可选目标宿主运行时数组（`"app"`、`"monitor"`）。留空或省略时保持向后兼容（`"web"` 推断支持 `"monitor"`，`"wasm"` 推断支持两者）。包含 `hosts` 或 `cardSlot` 的包需要 Monitor >= 0.6.0。 |
| `cardSlot` | 可选详情页默认槽位：`"compute"`、`"storage"`、`"network"`、`"hardware"`、`"system"` 或 `"card"`（独立卡片）。 |

## WIT 契约（`sbm:app@0.1.0` 与 `sbm:monitor@0.1.0`）

规范契约定义位于 `crates/sbm_app_runtime/wit/app.wit` 与 `crates/sbm_app_runtime/wit-monitor/monitor.wit`（镜像同步到 `monitor/wit/app.wit` 与 `monitor/wit-monitor/monitor.wit`，并由测试校验一致性）：

- **跨端能力（`sbm:app@0.1.0`）** — App（含纯 SSH 服务器）与 Monitor 均完整实现：
  - 共享类型（`use sbm:app/types@0.1.0.{...}`）：`error`、`os`、`output`。
  - 导入（按需导入 `sbm:app/*@0.1.0`）：`host`（`log`、`locale`）、`shell`（`exec`）、`root`（`exec`）、`http`（`fetch`）、`job`（`line`、`run`、`run-root`）、`metrics`（`publish`、`query-latest`、`query-series`）以及 `store`（按插件隔离、带 TTL 与容量配额的分桶持久化 KV，Monitor 端为 SQLite，App 端为按插件/服务器隔离的文件存储）。
  - 导出：`sbm:app/ui@0.1.0`（`spec`、`action`、`card`）、`sbm:app/probes@0.1.0`（`spec`、`parse`）、`sbm:app/hooks@0.1.0`（`subscribed`、`on-event`），以及可选的自定义 `api` / `jobs`。
- **Monitor 专属能力（`sbm:monitor@0.1.0`）**：`agent`、流式下载 `http`、持久化 `series`、`notify`、`schedule` 及 `background` 导出。

安装期会自动检查组件的 WIT 导入与导出：导入 `sbm:app/shell`、`sbm:app/root`、`sbm:app/http`、`sbm:monitor/http`、`sbm:monitor/notify`、`sbm:monitor/schedule` 或导出 `sbm:monitor/background` 时，必须在 `manifest.json` 中声明对应权限，否则安装会被直接拒绝。

```wit
package acme:sensors@0.1.0;

world sensors {
  import sbm:app/host@0.1.0;
  import sbm:app/shell@0.1.0;
  import sbm:app/metrics@0.1.0;
  import sbm:app/store@0.1.0;
  export sbm:app/ui@0.1.0;
  export sbm:app/probes@0.1.0;
}
```

## 兼容性

包含 `hosts` 或 `cardSlot` 的包需要 **Monitor >= 0.6.0**（旧版本会拒绝未知 manifest 字段）。App 数据库 schema 已升至 **v56**（不支持降级打开），原原生页面（进程、服务、用户、防火墙、存储/S.M.A.R.T.、传感器、GPU、电池、共享、计划任务、`iperf`、跑分）均已迁为 `serverbox.*` 插件，并移除了 Crisp 状态布局样式。

## 声明式原生 UI（`sbm_plugin_sdk`）

引入零宿主依赖的 `crates/sbm_plugin_sdk`（`0.2+`），输出带类型校验的 `UiSpec`、`UiActionResult` 与 `UiNode` JSON。所有公开协议结构体、枚举及结构体变体均标记为 `#[non_exhaustive]`，以保证后续新增可选字段或原语时次版本源码兼容——请统一使用类型化 builder 构造节点与规格，而非结构体字面量：

- **`ui.spec()`**：返回 `UiSpec::new(root)`，支持链式配置 `.state(...)`（`MAX_STORE_KEYS = 64`）、`.derived(UiDerived::new(...).op(...))`（宿主侧 0 ms `UiDerivedOp::search`/`filter_eq`/`sort`/`count`/`sum`/`find_by` 派生 DAG，派生 ID 不得与 `initial_state` 重名）、`.sheet(id, UiSheetSpec::new(...))`、`.page(id, UiPageSpec::new(...))`、`.header_action(UiHeaderAction::new(...))`、`.fab(UiFabSpec::new(...))`、`.init_action(...)`、`.refresh_action(...)` 与可选 `.poll(interval_ms, action)`。
- **`ui.action(action_id, payload)`**：执行远端操作（推荐用 `serde_json::from_str` 解析后包装 `Payload(&val)`，调用 `str`/`opt_str`/`required_str`/`bool_loose`/`i64_loose`/`u64_loose`/`f64_loose`/`str_vec`），返回 `UiActionResult::new().set(...).toast(...)`（稀疏状态补丁 `patch` 及 `UiEffect` 副作用：`toast`、`open_sheet`、`close_sheet`、`push_page`、`pop_page`、`copy`、`trigger`、`run_job`）。
- **`ui.card()`**：返回服务器详情页摘要 `UiNode`（若目标主机不支持或无数据可返回 `UiNode::hidden()`）。
- 长列表优先使用 `UiNode::item_list(...)` 或 `UiNode::data_table(...)`，App 会自动虚拟化为整页 Sliver 滚动，无嵌套固定高度截断。
- 缺少依赖工具或需要 `Root` 解锁等阻塞态，请使用末尾的 `UiNode::empty_builder(title).subtitle(...).action(label, action).build()`，宿主会自动居中展示。
- 持久化配置与缓存推荐使用 `sbm_plugin_sdk::define_store!` 封装 `sbm:app/store`。

## 构建、测试、打包与热重载

先安装 Wasm 编译目标（`rustup target add wasm32-wasip2`），然后执行：

```sh
# 宿主机单元测试 + Wasm clippy 检查
cargo test --manifest-path ./my-plugin/Cargo.toml
cargo clippy --manifest-path ./my-plugin/Cargo.toml --target wasm32-wasip2 -- -D warnings

# 构建并打包为 .fsba
python3 scripts/plugin-dev.py pack --build ./my-plugin -o my-plugin.fsba

# 监听源码变动、自动重编译、推送实时热重载并订阅日志
python3 scripts/plugin-dev.py watch --url http://<host>:<port> --token <hex> --build ./my-plugin
```

在固定容器内重新构建并验签内置插件（`assets/plugins/`）与 Monitor desk apps（`store/desk/`）；`.fsba` 产物已被 `.gitignore` 忽略，`SIGNATURE` 文件提交在 `plugins/*/SIGNATURE` 与 `monitor/apps/*/SIGNATURE` 下：

```sh
python3 scripts/plugin-dev.py build-bundled --docker
python3 scripts/plugin-dev.py build-desk --docker
```

第一方签名通过 `--emit-listings` 与宿主机 `sign-listings` 离线完成，私钥不会进入构建容器或 CI。

使用 AI 编程助手开发插件时，可直接通过 `npx skills add lollipopkit/ServerBox` 安装仓库自带的 `serverbox-plugin` skill。
