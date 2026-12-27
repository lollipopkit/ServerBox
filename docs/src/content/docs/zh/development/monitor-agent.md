---
title: Monitor API 与访问模型
description: Capability 上报、指标历史和 remote access 行为
---

本页说明 App 连接 Monitor 时依赖的 API 行为。安装和配置见
[Monitor](/docs/zh/advanced/monitor-agent/)。

## 协议版本

App 和 Monitor 使用同一个协议版本号（`sbm_parser::protocol`）。只有 API 发生破坏性变化时才会递增，例如删除或重命名字段、改变字段含义或删除 route。新增功能不改变协议版本，而是列在 `features` 中。

- `GET /api/v1/health` 不需要登录，返回 `protocol` 和 `min_client_protocol`，不返回发布版本（发布版本在 `/capabilities` 中）。没有这两个字段的 Monitor 视为协议 1。
- 每个请求都带有 `X-SBM-Protocol: <n>`，没有这个 header 的请求视为协议 1。客户端低于 `min_client_protocol` 时，Monitor 返回 `426` 和 `{"error": "client_too_old", "protocol", "min_client_protocol"}`。`/health`、preflight 和 WebSocket upgrade 不检查；upgrade 之前的 `/ws-ticket` 请求会检查。
- App 登录前先读取 `/health`。Monitor 的协议版本过旧时，App 会提示更新 Monitor；如果 Monitor 要求更高版本的协议，则会提示更新 App。
- Monitor 按旧一个协议版本的客户端的格式回应它，除非该变更收紧了权限而无法保留旧格式：协议 5 要求修改 token 或全局 MCP 策略时重新输入密码，协议 4 客户端不会发送该字段，因此 `min_client_protocol` 为 5，这些客户端会被提示更新。App 不读取协议 2 以下的 Monitor，会提示更新 Monitor。

## 连接

- 客户端发送 `Accept-Encoding: gzip` 时，1 KiB 及以上的 JSON 响应会被压缩。文件和事件流按原样发送。
- 空闲连接保留 75 秒；没有 `keep_alive` feature 的 Monitor 只保留 5 秒。复用连接的客户端必须在此之前停止使用该连接：如果请求发出时 Monitor 正好关闭连接，请求会失败。

## Capability discovery

App 通过 `GET /api/v1/capabilities` 查询 Monitor 支持的功能，以及当前调用者能否使用它们。返回内容包括：

- `access`：`ok`，为 false 时还带有 `why`。`insecure_transport` 表示请求需要 TLS、loopback 或 Tailscale 调用方、来自 `[server] trusted_proxies` 且转发 HTTPS 的反向代理，或 `[remote_access] allow_insecure`。watch token 的 `access` 是 `{"ok": false}`。
- `features`：Monitor 提供的机器管理 endpoint，例如 `power`。名称在列表中且 `access.ok` 时，客户端才提供对应页面。`container_exec`、`iperf` 和 `tmux` 是终端的 target，不是页面；各自只在列出时提供。`alerts`、`audit` 和 `live` 对应 Monitor 标签页的各部分（`GET /alerts`、`GET /audit`、`/live*`），`desk` 对应其中的通知。`update` 对应 `GET /update`：Monitor 的版本、读到的最新 release（`?check=1` 重新读取）、`outdated`、安装方式（`install`：`script`、`container`、`nix`、`other`），`script` 时还有用于更新的 `command`、启动更新是否需要 sudo 密码，以及上一次更新的 `run`（状态和输出）。`POST /update/run` 在 Monitor 之外启动更新，更新不受 Monitor 重启影响。

不要仅根据 Monitor 版本或默认配置推断功能是否可用；应读取运行中 Monitor
返回的 capabilities。

## 指标历史 API

Capabilities response 会报告：

- `retention_days`：`[monitoring.data_retention] metrics_days` 中配置的数据保留上限。
- `oldest_sample`：当前实际保存的最早一条指标样本的时间。

App 只提供符合数据保留限制和最早样本时间的图表 preset，并在时间范围选择器中显示这两个值。较旧且不报告 retention 的 Monitor 仍使用固定图表范围。

App 可通过以下 endpoint 请求精确时间段：

```text
GET /api/v1/metrics/history?from=<epoch-seconds>&to=<epoch-seconds>
```

如果 `from` 早于最早保留样本，Monitor 会返回现存记录，不会平移请求的开始时间，也不会报错。图表会将缺少数据的时间显示为空档。没有 `from` 时，`?minutes=` 指定窗口长度（默认 60 分钟，最少 5 分钟，最多 7 天），结束时间为 `to` 或当前时间。App 每次请求都会携带 `minutes`，因此不支持 `from` 和 `to` 的旧版 Monitor 仍能处理请求。

### 分设备明细

自 migration 044 起，每个时间点除了聚合值之外，还包含对应的设备明细：`mounts`（已用与总字节数）、`ifaces`（速率，见下文）、`gpus`（使用率与显存 MiB）和 `temps`（全部温度传感器）。如果该分桶没有明细（包括 migration 044 之前的历史窗口以及不支持它的旧版 Monitor），相应字段会**缺失**，不会返回空数组，以免客户端将其误判为“没有挂载点”。绘制这些数据时，客户端应将缺失字段视为空档，而不是零值。

明细按**持续区间（stretch）而非逐条样本**存储。`metrics_disk_usage`、`metrics_iface`、`metrics_gpu` 和 `metrics_temp` 每行记录一台设备维持相近读数的一段时间：`start`、`end` 与值。读数不变时（例如磁盘全天停留在 10%），每小时只写一行（`MAX_SEGMENT`），而不是每个采样周期写一行；只有读数变化超过该表阈值时才开启新行。持续时间不足 30 秒的区间会按经过时间融合延长而非频繁切分，且单个区间最长不超过一小时，因此持续负载不会撑爆数据表，缓慢变化的值也能保留足够的绘图点。

阈值：磁盘使用率 1 个百分点（挂载点总量的 1%，按字节计算）、网卡速率双向变化 50%、GPU 使用率 5 个百分点与显存总量的 5%、温度 1 °C。网卡仅在任一方向速率至少达到 10 KB/s 时记录；空闲链路不产生明细。

只有上一轮采样延续了该区间时，区间才保持打开：设备消失（挂载点卸载、网卡移除）会关闭区间，设备重新出现时则开启新区间，即使读数与离开时相同。网卡区间结束于最后一次有流量的采样，中间的空闲周期不属于任何区间。

查询返回时，一条区间会出现在它**覆盖的每个分桶**中，并携带该区间的值：例如持续六小时的区间在 1 小时分桶查询中会出现在六个点上，而不会只在起点出现一个尖峰。同一设备的多个区间覆盖同一分桶时，会按时长加权合并为一条记录，确保每个时间点里每台设备最多出现一次。

网卡数据已经是速率（`rx_bytes_per_sec`、`tx_bytes_per_sec`），客户端无需根据可能不完整的计数器重新计算。该速率是网卡自上一个时间点以来的流量除以**全部**经过时间（包含空闲时间），与 `net_rx_speed` 的口径一致：乘以与上一个时间点的间隔，就是传输的字节数。窗口内有过流量的网卡，会在窗口的首尾两个时间点以及每段活动的前后各以零值列出，其间的空闲时间点则省略，因此客户端直接连接已有的点即可得到正确的曲线。低于 10 KB/s 的流量按零计算。

## 访问模型

Monitor 只有一个账号，只用密码登录；它可以做 Monitor 运行所用的系统账户能做的一切。没有角色、权限或文件 roots。Monitor、Web 面板和 App 共用下面的约定。

读取状态、指标、历史、velocity、capabilities 和卡片顺序，需要登录或 watch token。watch token 不能做其他任何事；其他 endpoint 对它返回 `401`。

### 登录和密码

| Endpoint | 请求体 |
|---|---|
| `POST /api/v1/login` | `password`、`device`（可选）、`name`（可选）；`username` 字段会被忽略。返回 `token`；如果 Monitor 不认识该设备，还会返回新的 `device` token |
| `POST /api/v1/login/renew` | 无需请求体（`session_renew` feature）。用当前有效的面板 JWT 换取新 `token`，最长可续期至最近一次密码登录后的 12 小时；修改密码会立即使其失效 |
| `PUT /api/v1/me/password` | `current_password`、`new_password`（至少 8 个字符）；返回 `204` |

客户端会按 Monitor 保存 `device` token（App 保存在 Keychain 或 Keystore，面板保存在 `localStorage`），并在之后每次登录时发送。`name` 是设备在 `GET /live` 中显示的名称；未提供时使用 User-Agent，最多 80 个字符，并会丢弃控制字符。每次登录，无论成功或被拒绝，都会写入 audit（`login`、地址，以及 `device known`、`new device`、`wrong password` 或 `throttled`）；其中不保存密码或 token。

登录会按调用方限流：已知设备（其 token 以 SHA-256 形式保存，自上次使用起保留 180 天，最多保留最近使用的 64 个设备）使用独立计数器；已登录调用方再次输入密码时，使用这些调用方共用的计数器；其他客户端同时使用两个计数器，一个按来源地址，一个由它们共用。因此，未知客户端的失败不会锁定之前登录过的设备。请求来自本机代理或 `[server] trusted_proxies` 中的代理时，来源地址取 `X-Forwarded-For` 或 `Forwarded` 中最后一个不是代理的地址，否则取连接自身的地址。每个地址和设备可有 3 次失败，共享计数器可有 20 次；超过后延迟从 1 秒开始逐次翻倍，最高 5 分钟。修改密码会清除所有设备。

`server_box_monitor password` 在命令行中直接修改数据库中的密码（`--password-env VAR` 从环境变量读取），没有账号时会创建它。

部分修改需要在请求体中再次提供当前密码（`current_password`）：修改密码、修改 API token 或全局 MCP 策略、部署 Web 应用、修改其设置或移除它、查看它的初始登录信息、恢复或删除容器备份，以及批准或移除 desk 应用。它也受上述登录限流约束。缺失或错误时返回 `403 reauth`；连续输错会返回 `429 throttled` 和 `Retry-After`。

错误格式为 `{"error": "<code>", "message": "..."}`：

| Code | 状态码 | 含义 |
|---|---|---|
| `bad_request` | 400 | 请求体格式不对 |
| `unauthorized` | 401 | 没有有效登录、token 签发于最近一次修改密码之前，或 watch token 超出其范围 |
| `forbidden` | 403 | 传输规则拒绝了请求 |
| `reauth` | 403 | `current_password` 缺失或错误 |
| `throttled` | 429 | 失败次数过多 |
| `not_found` | 404 | 未知的 `/api/v1/*` 路径 |

### API tokens and MCP

MCP 客户端（Claude Code、Claude Desktop 或任何 Streamable HTTP 客户端）可通过 `POST /api/v1/mcp` 配合 **API token**（`sbt_` 加 64 位十六进制字符）控制当前主机。token 仅在创建时显示一次，服务端只保存其 BLAKE3 摘要。

| Endpoint | 请求体 |
|---|---|
| `GET /api/v1/api-tokens` | 列出全部 token：`id`、`name`、`scopes`、`commands`、`created_at`、`expires_at`、`expired`、`last_used_at`、`last_used_ip` |
| `POST /api/v1/api-tokens` | `name`、`password`（需再次验证）、可选 `scopes`（默认全部）、可选 `commands`（默认 `allow_all`）、可选 `days`（默认 90，最大 3650）。返回记录与一次性 `token_value` |
| `PUT /api/v1/api-tokens/{id}` | 更新 `name`、`scopes` 与 `commands`；需 `current_password`（再次验证）。会写入 audit |
| `DELETE /api/v1/api-tokens/{id}` | 返回 `204`；不存在时返回 `404`。会写入 audit |
| `GET /api/v1/api-tokens/policy` | 全局 MCP 权限上限（`scopes`、`commands`、`config_scopes`） |
| `PUT /api/v1/api-tokens/policy` | 更新全局 `scopes` 与 `commands`；需 `current_password`（再次验证），无需重启立即生效。会写入 audit |

权限默认开放（全部 scope 与 `allow_all` 命令策略），并可在三层交集中收紧：`config.toml`（`[mcp]`）、界面管理的全局策略（`mcp_policy`）以及单个 token 自身的权限。不存在用于管理 token 或账号本身的 scope。与写操作一致，使用 API token 需要 TLS、loopback 或 Tailscale 调用方；修改密码会删除全部 token，列表会记录每个 token 的最近使用时间（最多每分钟更新一次）。

协议、token 格式、scope、工具目录以及经由 shell 访问的通用工具（`containers`、`tmux`、`run_command` 及相关操作）均由 `crates/sbm_mcp` 实现，与 App 内置 MCP server 共享。

`POST /api/v1/mcp` 使用无状态 JSON 形式的 Streamable HTTP：每次 POST 携带一条 JSON-RPC 消息并返回一个 `application/json` 响应体，通知返回 `202`，`GET` 或 `DELETE` 返回 `405`（`Allow: POST`）。客户端必须发送 `Accept: application/json` 与 `Content-Type: application/json`；超过 4 MiB 的请求体在读取前直接返回 `413`；不在 `cors_allowed_origins`（且非同源）的 `Origin` 返回 `403`。不强制要求协议头，MCP 协议版本在 `initialize` 阶段协商。

`tools/list` 仅返回有效 scope 允许的工具。每次 `tools/call` 都会写入 audit 记录（`mcp`），记录工具名和 token，不记录参数；例外是 `run_command` 会在执行前记录调用的程序名、命令长度和 BLAKE3 摘要前缀（与 `POST /exec` 和 Agent 模式 bypass 一致，例如 `set, mysql (412 bytes, blake3 1a2b…)`，不含参数或值），`fs_*` 工具则写入 `fs` audit 记录。

| Scope | 工具 |
|---|---|
| `read` | `machine_status`、`machine_metrics`、`machine_capabilities`、`containers`、`tmux`、`virt`、`stacks` |
| `fs_read` | `fs_roots`、`fs_list`、`fs_stat`、`fs_read` |
| `fs_write` | `fs_write`、`fs_mkdir`、`fs_rename`、`fs_chmod`、`fs_remove` |
| `exec` | `run_command` |
| `container` | `container_action`（仅生命周期与镜像操作；创建或运行容器需要带 `exec` scope 的 `run_command`） |
| `virt` | `virt_power` |
| `stacks` | `stack_action` |
| `power` | `power` |

在 Monitor 账户可访问容器运行时 socket 的主机上，通过 `container_action` 启动已有的特权容器仍可能获得宿主机级权限。

#### 命令规则与 `config.toml` 上限

全局策略（`/api/v1/api-tokens/policy`）和单个 token 都包含 `commands: { mode: "allow_all" | "allowlist", allow: [...], deny: [...] }`，使用与 Agent 模式相同的模式匹配器（`packages/cmd_rules` 中的 `cmd_rules::{CommandRules, RuleVerdict}`）。默认 `allow_all` 模式下，只要命令任意部分未命中 `deny` 规则即可执行；`allowlist` 模式下，`allow` 规则必须覆盖命令的每一部分。`config.toml` 中可选的 `[mcp]` 配置段会在最顶层施加硬性上限：

```toml
[mcp]
disabled_scopes = []
allow_power = true

[mcp.commands]
mode = "allow_all"
allow = []
deny = ["rm -rf /"]
```

MCP 通道不接收 `sudo` 密码：需要 root 的操作会返回 `sudo_rejected`，由操作员在面板中执行或配置免密 `sudo`。

### 修改密码

修改密码会注销其他所有访问。修改前签发的面板 token 在所有 endpoint 都返回 `401`（同一秒签发的 token 仍然有效，因此修改后立即重新登录可以正常使用），watch token 和 LK Cloud session 都会被删除；在运行中的 Monitor 里，终端会话、未使用的 ticket、正在运行的 Agent mode 任务、Web 应用窗口、relay 和监听会收到 `{"type":"error","code":"password_changed"}` 并被关闭。在命令行中重置密码无法通知正在运行的 Monitor，已打开的连接会保持到 Monitor 重启。

### 传输安全

除只读查询外的所有操作均要求使用 TLS 加密、本机回环（loopback，含双栈监听下的 IPv4-mapped IPv6 `::ffff:127.0.0.0/104`）或 Tailscale 对端（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`）调用，或来自 `[server] trusted_proxies` 白名单且携带 `X-Forwarded-Proto: https` / `Forwarded: proto=https` 的反向代理，除非显式配置了 `[remote_access] allow_insecure = true`（旧版单端点 `[remote_access.terminal] allow_insecure` 与 `[remote_access.fs] allow_insecure` 已废弃，不再静默提升为全局明文放行，启动时会打印迁移告警）。此外，App、手表和小组件扩展默认允许通过明文 HTTP 连接本机回环和 Tailscale 地址（`100.64.0.0/10`、`fd7a:115c:a1e0::/48`、`*.ts.net`）；连接其他远程 Monitor 地址时，还需在应用内为该服务器开启 **允许不安全 HTTP**。Tailscale 判定基于 Monitor 看到的直连 TCP 对端地址，因此 Docker 端口映射或反向代理会表现为非 Tailscale 对端，仍需 TLS 或通过 `trusted_proxies` 转发 HTTPS；经子网路由到达时最后一段无论如何都是明文。同时列入 `trusted_proxies` 的**非回环**对端按 `X-Forwarded-Proto` 判断，因此位于 tailnet 上、却以明文转发的反向代理会被拒绝；回环对端保留豁免。若未满足上述条件，`/capabilities` 接口返回的 `access` 会标记 `why: insecure_transport`，且相关写操作接口均会返回 `403 forbidden`。

### Monitor 标签页 endpoint

| Endpoint | 返回内容 | 规则 |
|---|---|---|
| `GET /api/v1/alerts` | `checked_at`、`alerts`：最近一次检查时每条触发规则的 `rule`、`monitor_type`、`matcher`、`threshold`、`value`、`since`（保存在内存中；重启后会忘记 `since`） | 任意登录 |
| `GET /api/v1/update[?check=1]` | `version`、`latest`、`checked_at`、`error`、`outdated`、`install`、`command`、`needs_password`、`run`。每 12 小时读取一次 release；`check=1` 会重新读取，最多每分钟一次。`run` 包含 `state`（`running`、`done`、`failed`、`interrupted`）、`started_at`、`exit`、`lines` | 任意登录 |
| `POST /api/v1/update/run` | `202`。`needs_password` 时接收 `password`（sudo 密码）；密码错误返回 `403 sudo_password`。若 Monitor 不是通过 `install.sh` 安装，返回 `409 not_script`；更新正在运行时返回 `409 running`。会写入 audit | 传输规则 |
| `GET /api/v1/audit?limit&before&kind&result` | 按时间倒序返回 `entries`（`id`、`timestamp`、`kind`、`action`、`result`、`subject`、`remote_ip`、`ssh_user`、`detail`），以及用于 `before` 的 `next`。未知的 `kind` 或 `result` 返回 `400 invalid_input` | 传输规则 |
| `GET /api/v1/live` | `sessions`、`connections`、`watch_tokens`、`devices` | 传输规则 |
| `DELETE /api/v1/live/{sessions,connections,devices}/{id}` | 返回 `204`；已不存在时返回 `404`。已结束的 session 或 connection 会收到 `ended`；忘记设备不会使其登出，但设备下次登录会按未知客户端计数，并获取新的 token。会写入 audit | 传输规则 |

### File API

`/api/v1/fs/*` 可以访问 Monitor 的系统账户能访问的一切，但不包括 Monitor 自身的状态：数据库及其 journal 文件、`jwt.secret`、`credentials.key`、`initial-admin-credentials.txt`、`config.toml` 及其备份、`.env`、TLS 证书和私钥、自定义命令目录、blob 存储、stack 的 `.env` 文件和容器备份。这些路径在解析 symlink 后匹配，访问时返回 `403`，不出现在列表中，其所在目录也不能重命名、删除或 chmod。

`PUT /fs/write`（query）和 `POST /fs/rename`（body）接受 `no_replace`：写入或重命名落地时目标已存在，则返回 `409 exists`，不替换（feature `fs_no_replace`）。

### 整体保存的列表

`/snippets`、`/desktops`、`/bmc`、`/custom-cmds`、`/push`、`/settings`、`/agent/settings`、`/agent/mcp` 和 `/agent/permissions` 整体读取、整体替换。`GET` 返回 `revision`，标识所读到的内容。`PUT …?revision=<revision>` 在已存储的列表与之不同时返回 `409 changed_elsewhere`；此时应重新读取，并在新的内容上修改。不带 `revision` 的 `PUT` 会直接替换已存储的内容。

### Terminal endpoint

App 和网页面板的终端都是以 Monitor 进程用户身份在 PTY 上运行的本地 shell。Monitor 不登录 sshd：携带 SSH 凭据的 `open` 会被拒绝。

### Stream relay

`GET /api/v1/stream/ws`（ticket 用途 `stream`）承载一条 TCP 连接：`{"type":"open","host":..,"port":..}` 连接 Monitor 账户可达的地址，`{"type":"accept","id":..}` 接管 remote forward 监听器持有的连接。收到 `ready` 后，二进制帧即双向的连接数据。

默认任一方向结束时整个 relay 结束。`open` 或 `accept` 带 `"halfClose": true`（feature `stream_half_close`）时两个方向各自结束：客户端发送 `{"type":"eof"}` 后，此前的数据写完即关闭发往目标的写方向，目标的返回数据照常送达；目标的 EOF 以 `{"type":"eof"}` 告知，客户端仍可继续写。两个方向都结束后发送 `exit` 并关闭。目标中途出错时报告为 code 为 `closed` 的 `error`，不会是 `exit`。
