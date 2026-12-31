---
title: 插件开发指南
description: 构建、热重载并打包面向 ServerBox App 与 Monitor 的跨端 WebAssembly（.fsba）插件
---

ServerBox 插件是基于 **WebAssembly Component Model** 的 `.fsba` 归档包（gzipped tar），目标为 `wasm32-wasip2`。同一份插件包可同时运行在 Flutter App（Linux、Windows 与 64 位 Android 10+ 使用 Cranelift；iOS、macOS、32 位 Android 及 Android 9 及以下的 `aarch64` 设备使用 Wasmtime Pulley 字节码解释器）与 [ServerBox Monitor](/docs/zh/advanced/monitor-agent/) 中。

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
| `version` | 1–64 字节（trim 后非空，无控制字符，不做 semver 正则校验）。 |
| `api`、`kind` | 固定为 `2` 与 `"wasm"`。 |
| `title`、`description` | 字符串或按语言索引的映射表（`{"en": "...", "zh": "..."}`；Monitor 端要求必须包含 `"en"` 键）。 |
| `glyph`、`tone` | Material 图标名与 Monitor 白名单色调（`berry`、`soft`、`ink`、`sky`、`teal`、`violet`、`amber`、`leaf`、`pale`、`bright`、`mist`）。 |
| `permissions` | 权限白名单：`status`、`metrics`、`process`、`exec-argv`、`root`、`network`、`notifications`、`background`、`providers`、`events`、`guard`。 |
| `execAllow` | 拥有 `exec-argv` 权限时 `sbm:app/argv` 可以运行的程序：最多 64 项，为程序名（`smartctl`）或绝对路径。shell、解释器以及用于运行其他程序的命令（`env`、`sudo`、`xargs` 等）会被拒绝。 |
| `httpAllow` | 可选，限定 `network` 可访问的范围：`public`、`loopback`、`private`、主机名或 IP，或 `*.example.com`，均可附加 `:port`。更新扩大了该字段或 `execAllow` 的范围时，需要重新批准。 |
| `os` | 可选目标系统过滤（`linux`、`macos`、`darwin`、`windows`、`freebsd`、`bsd`、`other`）；留空表示全平台。 |
| `hosts` | 可选目标宿主运行时数组（`"app"`、`"monitor"`）。留空或省略时保持向后兼容（`"web"` 推断支持 `"monitor"`，`"wasm"` 推断支持两者）。包含 `hosts` 或 `cardSlot` 的包需要 Monitor >= 0.6.0。 |
| `minHostVersion`、`maxHostVersion` | 可选，各宿主支持的最低与最高版本（含边界），格式为 `major.minor.patch`：`{"app": "1.0.2206", "monitor": "0.7.0"}`。在安装或更新前检查；已安装的插件继续运行。早于该字段的 App 版本与 Monitor 0.6.x 会忽略它；Monitor < 0.6.0 会拒绝未知 manifest 字段。 |
| `settings` | 可选，声明供用户填写的设置项，见[设置项](#设置项)。 |
| `commands` | 可选，声明供用户在相应位置运行的命令，见[命令](#命令)。 |
| `watchMetrics` | 可选，声明变化时需要通知插件的指标，见[关注指标](#关注指标)。 |
| `guards` | 可选，声明执行前需要询问插件的操作，见[操作检查](#操作检查)。 |
| `cardSlot` | 可选详情页默认槽位：`"compute"`、`"storage"`、`"network"`、`"hardware"`、`"system"` 或 `"card"`（独立卡片）。 |
| `dependencies` | 可选，插件依赖的宿主机 CLI 工具列表（最多 32 项，含 `tool`、`required`、`group`、`purpose`、`os`、`packages`、`manualOnly`）。宿主以非 root 方式探测缺失或过旧的工具、预览发行版包管理命令，并在用户确认后完成提权安装，插件无需为装依赖额外申请 `root` 权限。插件可通过 `UiActionSpec::open_deps` 或 `UiEffect::open_deps` 唤起宿主的依赖安装弹窗（若输出 `openDeps`，需设置 `minHostVersion` 为 `app: "1.0.2304"` / `monitor: "0.7.0"`）。 |

## WIT 契约（`sbm:app@0.1.0` 与 `sbm:monitor@0.1.0`）

规范契约定义位于 `crates/sbm_app_runtime/wit/app.wit` 与 `crates/sbm_app_runtime/wit-monitor/monitor.wit`（镜像同步到 `monitor/wit/app.wit` 与 `monitor/wit-monitor/monitor.wit`，并由测试校验一致性）：

- **跨端能力（`sbm:app@0.1.0`）** — App（含纯 SSH 服务器）与 Monitor 均完整实现：
  - 共享类型（`use sbm:app/types@0.1.0.{...}`）：`error`、`os`、`output`。
  - 导入（按需导入 `sbm:app/*@0.1.0`）：`host`（`log`、`locale`）、`shell`（`exec`）、`argv`（`exec`）、`root`（`exec`、`exec-stdin`）、`http`（`fetch`）、`job`（`line`、`run`、`run-root`）、`metrics`（`publish`、`query-latest`、`query-series`）、`settings`（`get`）以及 `store`（按插件隔离、带 TTL 与容量配额的分桶持久化 KV，Monitor 端为 SQLite，App 端为按插件/服务器隔离的文件存储）。
  - 导出：`sbm:app/ui@0.1.0`（`spec`、`action`、`card`）、`sbm:app/probes@0.1.0`（`spec`、`parse`）、`sbm:app/hooks@0.1.0`（`subscribed`、`on-event`）、`sbm:app/commands@0.1.0`（`run`）、`sbm:app/guards@0.1.0`（`check`），以及可选的自定义 `api` / `jobs`。
  - 生命周期 hooks（`sbm:app/hooks`）：见[生命周期 hooks](#生命周期-hooks)。
- **Monitor 专属能力（`sbm:monitor@0.1.0`）**：`agent`、流式下载 `http`、持久化 `series`、`notify`、`schedule` 及 `background` 导出。

安装期会自动检查组件的 WIT 导入与导出：导入 `sbm:app/shell`、`sbm:app/argv`、`sbm:app/root`、`sbm:app/http`、`sbm:monitor/http`、`sbm:monitor/notify`、`sbm:monitor/schedule` 或导出 `sbm:monitor/background` 时，必须在 `manifest.json` 中声明对应权限，否则安装会被直接拒绝。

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

## 生命周期 hooks

导出 `sbm:app/hooks@0.1.0` 的插件在 `subscribed` 中声明需要的事件类型，并通过 `on-event` 接收事件：

| 事件 | 触发时机 | `server-id` 之外的 payload | App | Monitor |
|---|---|---|---|---|
| `server-connected` | 服务器开始响应，包括失败后恢复 | `transport` | 支持 | 支持 |
| `server-status` | 读取到服务器状态，每台服务器至多 10 秒一次 | `transport` | 支持 | 支持 |
| `server-disconnected` | 原本可响应的服务器断开 | `reason`：`closed`、`edited`、`failed` | 支持 | 仅 `failed` |
| `server-error` | 无法连接或读取服务器；每次中断通知一次，类型变化时再次通知 | `kind`：`unreachable`、`authentication`、`verification`、`interaction`、`configuration`、`status` | 支持 | 仅 `status` |
| `server-added`、`server-removed` | App 中新增或移除服务器，包括由同步引起的变更 | 无 | 支持 | 不触发 |
| `session-opened`、`session-closed` * | 终端首次获得 shell，以及终端关闭；重新连接不触发 | 无 | 支持 | 不触发 |
| `command-finished` * | 终端中的命令结束，由 shell 上报（OSC 133） | `exit-code`、`duration-ms` | 支持 | 不触发 |
| `transfer-finished` * | 文件传输成功或失败；取消的传输不触发 | 以 `from-server`、`to-server` 代替 `server-id`，另有 `directory`、`ok` | 支持 | 不触发 |
| `container-changed` * | 通过 ServerBox（包括其 MCP server）启动、停止、重启或删除容器 | `target`、`action`、`ok` | 支持 | 支持 |
| `stack-changed` * | Web 应用被安装、更新或移除，停止运行或恢复 | `target`、`action`、`ok` | 不触发 | 支持 |
| `alert-firing`、`alert-resolved` * | 告警规则开始触发，以及停止触发 | `rule`、`metric`、`value`、`threshold` | 不触发 | 支持 |
| `app-foreground`、`app-background` | App 进入前台，以及离开前台 | 无 `server-id` | 支持 | 不触发 |
| `plugin-enabled` | 本插件被启用、安装或批准 | `version`（无 `server-id`） | 支持 | 支持 |
| `plugin-updated` | 本插件运行的版本发生变化，包括回退 | `previous`、`version`（无 `server-id`） | 支持 | 支持 |
| `plugin-disabling` | 本插件即将被停用或移除，宿主最多等待 3 秒 | `version`（无 `server-id`） | 支持 | 仅移除时 |
| `settings-changed` | 本插件的设置被保存且发生变化 | `keys`（无 `server-id`） | 支持 | 支持 |
| `metrics-changed` | 所关注的指标值发生变化或已消失，每台服务器至多每 10 秒一次（[关注指标](#关注指标)） | `keys` | 支持 | 支持 |

\* 需要 `events` 权限，且每种类型每分钟最多发送 30 个。终端或文件位于 App 所在设备时，`server-id` 为空。

- 单个事件最多运行 10 秒，失败后不重试；使用已批准的权限，不提供 sudo 密码。App 端的事件可能同时运行；Monitor 端同一应用的事件依次运行。
- payload 只包含 id 与类型，不包含地址、名称、命令、路径或错误文本；例外为变更所涉及的容器或 Web 应用，以及告警的规则。限定了服务器范围的插件只会收到范围内服务器的事件；两台服务器之间的传输，仅在两台均允许时才会收到。
- App 端的命令调用（`shell`、`argv`、`root`）可在 `server-connected` 与 `server-status` 中运行，也可在 `metrics-changed` 及标有 * 的事件中于服务器已连接时运行；其余情况均返回 `unavailable("serverNotConnected")`。
- 事件中的 `store` 为该事件所属服务器的存储；传输的两端都是服务器时，为目标服务器的存储。`server-removed` 触发时该存储已删除，不涉及服务器的事件也没有对应的存储，此时 `store` 为插件自身的存储，不属于任何服务器。
- Monitor 上报的是自身所在机器，`server-id` 与 `transport` 均为 `local`。应用在 Monitor 运行期间获批或更新后，会再次收到 `server-connected`。
- 早于 `events` 权限的宿主版本会拒绝申请该权限的软件包，请设置 `minHostVersion`。
- 宿主会跳过无法识别的事件类型。早于 `server-disconnected` 的宿主版本会丢弃整个订阅；插件需要兼容这些版本时，请只订阅 `server-connected` 与 `server-status`。

使用 Rust 时，`sbm_plugin_sdk::define_hooks!` 为每种事件编写一个处理函数，并只订阅这些事件：

```rust
sbm_plugin_sdk::define_hooks!(MyPlugin, exports::sbm::app::hooks, {
    ServerConnected(ev) => kv::set_json("last", &ev.server_id),
    ContainerChanged(ev) => {
        if ev.ok { note(&ev.target, &ev.action)?; }
        Ok(())
    },
    AppBackground => flush(),
});
```

`monitor/examples/plugin-native-demo` 用它保存最近一次收到的事件。

## 关注指标

拥有 `status` 权限的插件可以响应宿主和其他插件的测量结果，不需要自行编写 probe：

```json
"permissions": ["status"],
"watchMetrics": ["plugin.acme.ups.*", "core.cpu.total"]
```

- 每一项为指标的 key，或以 `.*` 结尾的前缀：`core.*`、`plugin.<publisher>.<name>.*`。最多 16 项。插件自身的指标不包含在内。
- `metrics-changed` hook 会列出自上次通知以来值发生变化或已消失的 key，可以通过 `sbm:app/metrics` 的 `query-latest` 读取。首次通知包含当前所有匹配的指标。
- App 在每次刷新服务器状态后检查，Monitor 在每次采样后检查。超过 64 个 key 时分多个事件发送。
- 早于 `watchMetrics` 的宿主版本会忽略该字段。

在 Monitor 上，[告警规则](/docs/zh/advanced/monitor-agent/#告警规则)也可以比较插件的指标，触发时通过 `alert-firing` 通知拥有 `events` 权限的插件。

## 设置项

插件在 `manifest.json` 中声明设置项，由 App 和 Monitor 绘制表单、校验输入并保存，插件无需自行编写设置页面。

```json
"settings": [
  { "key": "endpoint", "type": "string", "title": "Endpoint", "required": true, "maxLength": 200 },
  { "key": "every", "type": "number", "title": { "en": "Interval (s)", "zh": "间隔（秒）" }, "default": 60, "min": 10, "max": 3600, "integer": true },
  { "key": "verbose", "type": "bool", "title": "Verbose" },
  { "key": "mode", "type": "select", "title": "Mode", "default": "push",
    "options": [{ "value": "push", "title": "Push" }, { "value": "pull", "title": "Pull" }] },
  { "key": "token", "type": "secret", "title": "API token", "description": "From the service's account page" }
]
```

- `key` 以小写字母开头，最多 32 个字符，由字母、数字和 `_` 组成。`title`（64 字符）与 `description`（300 字符）为纯文本或按语言区分的文本。最多 32 个设置项，`select` 最多 64 个选项。
- 设置了 `required` 的设置项在既没有值也没有 `default` 时，表单无法保存。文本最长 4096 个字符。
- `sbm:app/settings` 的 `get(key)` 返回 `text`、`number` 或 `flag`：优先为已设置的值，其次为 `default`（未声明默认值的 `bool` 为 `false`），否则为空。插件更新后不再接受的旧值视为未设置。使用 Rust 时可通过 `sbm_plugin_sdk::define_settings!` 按类型读取。
- 设置项属于插件，不区分服务器。保存后的变更通过 `settings-changed` 通知；请在使用时重新读取，不要自行保留副本。
- `secret` 在 App 中保存于设备的钥匙串，在 Monitor 中加密存入数据库。表单不会再次显示其内容，App 的备份与同步以及 Monitor 的 API 也不包含它。插件读取到的是明文，请勿写入日志、`store` 或界面。
- App 中的其他设置项随插件一起备份和同步。移除插件时会一并删除其设置。
- 导入该接口不需要权限。早于该接口的宿主版本无法加载导入了 `sbm:app/settings` 的插件，请设置 `minHostVersion`。

## 命令

插件在 `manifest.json` 中声明命令，并在 `sbm:app/commands` 中执行。App 与 Monitor 会在命令适用的位置显示它，收集参数，并显示返回的内容。

```json
"commands": [
  { "id": "clean", "title": "Clean up", "icon": "cleaning_services", "contexts": ["server"], "destructive": true, "shortcut": "Mod+Shift+K",
    "args": [{ "key": "days", "type": "number", "title": "Older than (days)", "default": 7, "min": 1, "integer": true }] },
  { "id": "scan", "title": "Scan", "contexts": ["file", "container"] }
]
```

| `contexts` | 显示位置 | `target` |
|---|---|---|
| `global` | 命令面板 | `global` |
| `server` | 命令面板（会询问服务器，App 中可选择多台），以及服务器的插件列表 | `server` |
| `file` | 服务器上文件或文件夹的菜单 | `file`：`path`、`directory` |
| `container` | 容器的菜单（App）或操作栏（Monitor） | `container`：`id`、`name` |
| `process` | 服务器页面中高占用进程的菜单（仅 App） | `process`：`pid`、`name` |

- 命令面板在 App 中通过 `Ctrl+Shift+P`（`⌘⇧P`）或插件页面打开，在 Monitor 中为 Spotlight（`Ctrl+K`、`⌘K`）。
- `run(command, server-id, target, args)` 收到的 `args` 为 JSON 对象，已校验并填入默认值。它是一次普通调用：最长 60 秒，使用已批准的权限，需要 root 时会询问 sudo 密码。
- 在 App 的命令面板中选择多台服务器时，`server` 命令会在每台服务器上各调用一次，最多同时运行四个。参数只需填写并校验一次，各服务器的结果会逐一列出，失败的可以重新运行。
- 返回的文本会显示给用户；返回空表示没有需要显示的内容。
- `id` 最多 32 个字符，由小写字母、数字和 `_` 组成。`args` 使用与[设置项](#设置项)相同的类型，最多 8 个。最多 32 个命令。
- `destructive` 命令运行前会请求确认。`icon` 为 Material Symbols 图标名，未设置时使用插件的 `glyph`。
- `shortcut` 可用于 `global` 或 `server` 命令，由 `Mod`（Control，Apple 键盘为 `⌘`）加上 `Shift`、`Alt` 或两者，再加一个字母或数字组成。宿主自身的快捷键优先；两个插件声明相同按键时，仅其中一个生效。终端获得键盘焦点时不响应；在 Monitor 中，浏览器可能占用部分按键。
- 声明了命令但未导出 `sbm:app/commands` 的软件包会被拒绝。

`"agent": true` 表示该命令适合由 Agent 调用。用户需要逐个允许：App 中为插件菜单的**允许 Agent 使用的命令**，仅对当前设备生效；Monitor 中为**设置 → 应用**的 **Agent…**，需要输入账户密码。允许后，命令会成为工具：

- 在 App 的 Agent 与 Monitor 的 Agent 模式中，调用时与其他变更操作一样请求确认。
- 对 App 与 Monitor 的 MCP 客户端，要求其 token 具有 `exec` scope。

工具名为 `app_<publisher>__<name>__<command>`，`title`、`description` 和 `args` 构成其描述与输入 schema，Monitor 中使用英文。Agent 以插件的权限运行命令，不提供 sudo 密码。仅在发布来源不变且未扩大权限、白名单（`execAllow`、`httpAllow`）或 `guards` 时，更新才会保留契约未变的已允许命令；若能力范围扩大则会清空已允许列表，新增或契约变更的命令都需要重新允许。带有 `secret` 参数的命令不能开放给 Agent。

## 操作检查

拥有 `guard` 权限的插件会在 ServerBox 执行其列出的操作之前收到询问，并可以拒绝：

```json
"permissions": ["guard"],
"guards": { "actions": ["container", "power"], "timeoutMs": 3000, "onFailure": "deny" }
```

| `actions` | 询问时机 | `check` 收到的内容 | App | Monitor |
|---|---|---|---|---|
| `container` | 启动、停止、重启、删除或创建容器，拉取或删除镜像，以及清理容器或镜像之前 | `target`、`action` | 是 | 是 |
| `power` | 关机、重启或挂起服务器之前 | `shutdown`、`reboot`、`suspend` | 是 | 是 |
| `file-delete` | 在文件管理器中删除文件或文件夹之前 | 路径列表；App 对所有选中项只询问一次 | 是 | 是 |
| `stack` | 安装、启动、停止、重启、更新、重新配置或移除 Web 应用之前 | `target`、`action` | — | 是 |

```rust
impl exports::sbm::app::guards::Guest for MyPlugin {
    fn check(server_id: String, action: GuardedAction) -> Result<Verdict, Error> {
        match action {
            GuardedAction::Power(_) if backup_runs(&server_id)? => Ok(Verdict::Deny("a backup is running".into())),
            _ => Ok(Verdict::Allow),
        }
    }
}
```

- 用户在界面上的操作和 MCP 客户端的工具调用都会询问；MCP 客户端会在工具结果中收到拒绝原因。`deny` 的文本为一行，最多 300 个字符，与插件标题一起显示。拒绝后无法强制继续，停用插件即可解除检查。
- 检查同一操作的所有插件会同时收到询问，全部允许后才执行。每个插件最多等待 `timeoutMs` 毫秒（100 至 10000，默认 3000）。
- `onFailure` 指定出错、崩溃或超时的处理方式：`allow`（默认）或 `deny`。设为 `deny` 的插件不会因 `check` 连续失败而被停用；因其他原因或由用户停用后，不再进行检查。
- `check` 的运行条件与 hook 相同：使用已批准的权限，不提供 sudo 密码。在 App 中，其命令要求服务器处于连接状态。
- 操作检查不是安全边界。命令产生的效果不在检查范围内，包括终端、代码片段、App 的 Agent、Monitor 的 Agent 模式、MCP 客户端的 `run_command` 以及其他插件执行的命令。App 只询问自身的插件，Monitor 只询问自身的应用；App 通过命令在 Monitor 所在服务器上执行的操作，不会询问该 Monitor 的应用。
- 声明了 `guards` 但缺少 `guard` 权限或未导出 `sbm:app/guards` 的软件包会被拒绝。早于该权限的宿主版本同样会拒绝，请设置 `minHostVersion`。

`monitor/examples/plugin-native-demo` 会拒绝删除其备注中记录的文件或容器。

## 兼容性

包含 `hosts`、`cardSlot`、`minHostVersion` 或 `maxHostVersion` 的包需要 **Monitor >= 0.6.0**（旧版本会拒绝未知 manifest 字段）。App 数据库 schema 已升至 **v56**（不支持降级打开），原原生页面（进程、服务、用户、防火墙、存储/S.M.A.R.T.、传感器、GPU、电池、共享、计划任务、`iperf`、跑分）均已迁为 `serverbox.*` 插件，并移除了 Crisp 状态布局样式。

## 声明式原生 UI（`sbm_plugin_sdk`）

引入零宿主依赖的 `crates/sbm_plugin_sdk`（`0.2+`），输出带类型校验的 `UiSpec`、`UiActionResult` 与 `UiNode` JSON。所有公开协议结构体、枚举及结构体变体均标记为 `#[non_exhaustive]`，以保证后续新增可选字段或原语时次版本源码兼容——请统一使用类型化 builder 构造节点与规格，而非结构体字面量：

- **`ui.spec()`**：返回 `UiSpec::new(root)`，支持链式配置 `.state(...)`（`MAX_STORE_KEYS = 64`）、`.derived(UiDerived::new(...).op(...))`（宿主侧 0 ms `UiDerivedOp::search`/`filter_eq`/`sort`/`count`/`sum`/`find_by` 派生 DAG，派生 ID 不得与 `initial_state` 重名）、`.sheet(id, UiSheetSpec::new(...))`、`.page(id, UiPageSpec::new(...))`、`.header_action(UiHeaderAction::new(...))`、`.fab(UiFabSpec::new(...))`、`.init_action(...)`、`.refresh_action(...)` 与可选 `.poll(interval_ms, action)`。
- **`ui.action(action_id, payload)`**：执行远端操作（推荐用 `serde_json::from_str` 解析后包装 `Payload(&val)`，调用 `str`/`opt_str`/`required_str`/`bool_loose`/`i64_loose`/`u64_loose`/`f64_loose`/`str_vec`），返回 `UiActionResult::new().set(...).toast(...)`（稀疏状态补丁 `patch` 及 `UiEffect` 副作用：`toast`、`open_sheet`、`close_sheet`、`push_page`、`pop_page`、`copy`、`trigger`、`run_job`）。
- **`ui.card()`**：返回服务器详情页摘要 `UiNode`（若目标主机不支持或无数据可返回 `UiNode::hidden()`）。
- 长列表优先使用 `UiNode::item_list(...)` 或 `UiNode::data_table(...)`，App 会自动虚拟化为整页 Sliver 滚动，无嵌套固定高度截断。
- 缺少依赖工具或需要 `Root` 解锁等阻塞态，请使用末尾的 `UiNode::empty_builder(title).subtitle(...).action(label, action).build()`，宿主会自动居中展示。
- 持久化配置与缓存推荐使用 `sbm_plugin_sdk::define_store!` 封装 `sbm:app/store`。

### 国际化（`l10n.toml`）

通过 `Lang::from_tag(&host::locale())` 读取宿主当前语言（`sbm_plugin_sdk::i18n::Lang` 支持全部 17 种 ServerBox 语言）。插件将全部 17 种语言词条写在 `l10n.toml` 中（支持 `{name}` 占位符与 `{{`/`}}` 字面花括号转义），并通过 `sbm_plugin_sdk::define_l10n!` 在编译期直接加载——无需提交生成的 Rust 代码、零运行时 TOML 解析开销，且修改 `l10n.toml` 会自动触发重编译：

```rust
mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}

let t = l10n::L10n(lang);
let c = t.common(); // 复用 crates/sbm_plugin_sdk/l10n.toml 中的共享 UI 词条
```

缺失语言、未知语言、非法标识符或占位符不一致会在编译期直接报错。内置插件还可通过以下命令对照 `lib/l10n/glossary.json` 审计词条质量、未用 key、manifest 翻译完整性与遗留调用：

```sh
python3 scripts/check-l10n.py --plugins-only
```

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

### 为软件包签名

```sh
python3 scripts/plugin-dev.py keygen -o publisher.key       # 只需执行一次；会输出密钥指纹
python3 scripts/plugin-dev.py pack --build ./my-plugin -o my-plugin.fsba --publisher-key publisher.key
```

请在用户能够核对的位置公布指纹（`mldsa87:` 加 64 位十六进制数字，App 与 Monitor 显示前 16 位）。用户安装过使用该密钥签名的插件后，App 与 Monitor 会拒绝同一发布者未签名或使用其他密钥签名的插件和更新，直到该发布者的插件在该设备上全部移除。请妥善保管密钥，丢失后无法恢复。需要 OpenSSL 3.5 或更高版本。不支持发布者密钥的旧版宿主会将此类软件包显示为未签名。

### 撤回软件包

官方目录可以附带一份已签名的禁用列表。`sign-revocations` 使用第一方密钥对 `[{ "id", "versions", "publisherKey", "reason" }]` 签名（`id` 与 `publisherKey` 至少填写一项；`publisherKey` 为 `keygen` 输出的完整指纹，包含 `mldsa87:` 前缀；`versions` 为空表示全部版本），`build-store` 会将 `plugins/revocations.json` 写入索引：

```sh
python3 scripts/plugin-dev.py sign-revocations entries.json -o plugins/revocations.json
```

App 与 Monitor 会校验签名并只保留最新的列表，停用其中列出的软件包，并拒绝安装、批准或回退到这些版本。未通过校验的列表以及来自自定义目录的列表会被忽略。

第一方签名通过 `--emit-listings` 与宿主机 `sign-listings` 离线完成，私钥不会进入构建容器或 CI。

使用 AI 编程助手开发插件时，可直接通过 `npx skills add lollipopkit/ServerBox` 安装仓库自带的 `serverbox-plugin` skill。
