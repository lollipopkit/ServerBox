---
title: 插件系统
description: 在 ServerBox 中安装、管理与自定义 WebAssembly（.fsba）插件
---

ServerBox 内置了 App 端与 [ServerBox Monitor](/docs/zh/advanced/monitor-agent/) 统一的 **WebAssembly Component Model** 插件系统（`.fsba`）。

插件运行在沙箱化的 `wasmtime` 运行时中：Monitor 以及 Linux、Windows 与 64 位 Android 10+ 上的 App 使用 Cranelift 编译执行，iOS、macOS、32 位 Android 以及 Android 9 及以下 `aarch64` 设备上的 App 通过 Pulley 字节码解释器运行（无 JIT、不下载原生二进制）。导出声明式 `sbm:app/ui@0.1.0` 接口的插件在 App 中直接使用原生 Flutter 组件渲染，在 Monitor 中使用原生 `desk/lk` 组件渲染。

## 内置插件

ServerBox 首次启动默认安装 13 款官方内置插件：

| 插件 | ID | 默认详情页槽位 | 用途 |
|---|---|---|---|
| 定时任务 | `serverbox.cron` | `system` | 管理 crontab 条目与计划任务 |
| 用户与组 | `serverbox.users` | `system` | 查看系统用户、用户组与 sudoers |
| 系统服务 | `serverbox.services` | `system` | 管理 `systemd`、`Procd` 与 `OpenRC` 服务及日志 |
| 防火墙 | `serverbox.firewall` | `network` | 管理 `ufw` 与 `firewalld` 规则 |
| 存储 | `serverbox.storage` | `storage` | 查看磁盘、S.M.A.R.T.、RAID（`mdadm`）与 ZFS |
| 传感器 | `serverbox.sensors` | `hardware` | 采集温度、风扇、电压与功耗（`lm-sensors`、sysfs、WMI） |
| GPU | `serverbox.gpu` | `hardware` | 查看 NVIDIA / AMD / Intel 显卡占用、显存与温度 |
| 电池 | `serverbox.battery` | `hardware` | 查看笔记本与 UPS 电池健康与电量 |
| 内存硬件 | `serverbox.memory` | `hardware` | 查看物理内存插槽、内存条厂商、型号、容量、频率、ECC 与电压 |
| 网络共享 | `serverbox.shares` | `storage` | 管理 SMB 与 NFS 共享 |
| iPerf | `serverbox.iperf` | `network` | 运行 `iperf3` 网络吞吐测速 |
| 进程 | `serverbox.process` | `compute` | 搜索、排序与管理实时进程 |
| 性能基准 | `serverbox.benchmark` | `system` | 运行 CPU、磁盘与网络基准测试 |

内置插件可随时禁用或卸载；手动卸载后，后续启动不会自动重新安装。

## 安装插件

在 App 的**插件**页面支持以下安装方式：

- **商店（Catalog）**：浏览并一键安装已发布的 `.fsba` 插件包。
- **从 URL 安装**：通过 HTTPS 地址下载并安装 `.fsba` 包。
- **安装 `.fsba`**：从本机选择本地 `.fsba` 归档文件。
- **挂载开发目录**：桌面端直接挂载本地插件源码目录并监听变更热重载，或开启内置 Dev Server 通过局域网向手机/桌面端实时推送热重载。

### Dev Server 安全模型

从插件页面启动内置 Dev Server 时，若检测到 Tailscale IPv4（`100.64.0.0/10`）接口则默认绑定该地址，否则回退到 `127.0.0.1` 回环地址；显式开启局域网模式时才会以明文 HTTP 绑定 `0.0.0.0`。每次启动都会生成独立的临时 256 位 Bearer token，拒绝携带浏览器 `Origin` 请求头的请求，并在空闲 30 分钟后自动关闭。推送的热重载包以 `approvePermissions: false` 安装，不会静默升级权限。

## 权限与安全

插件必须在 `manifest.json` 中显式声明所需权限。运行时会在安装期校验组件导入的 WIT 接口与声明权限是否匹配；安装新插件或升级新增权限时，均需用户确认审批。

| 权限 | 说明 |
|---|---|
| `status` | 读取宿主 `core.*` 核心状态指标 |
| `metrics` | 发布自定义 `plugin.<id>.*` 指标数据 |
| `process` | 以目标服务器账号执行 shell 命令 |
| `exec-argv` | 以目标服务器账户直接运行插件所列出的程序，不经过 shell |
| `root` | 通过宿主确认的 sudo 对话框以 `root` 身份执行命令 |
| `network` | 发起对外 HTTP/HTTPS 请求 |
| `notifications` | 发送结构化通知（Monitor） |
| `background` | 注册后台定时巡检与日历计划任务（Monitor） |
| `providers` | 访问 Monitor AI Agent 配置的模型提供商与端点 |
| `events` | 接收终端会话的打开与关闭、其中命令与文件传输的结束，以及容器变更的事件；在 Monitor 上为容器与 Web 应用的变更及告警。事件不包含命令、文件或输出的内容 |
| `guard` | 在对服务器的容器、文件或电源（Monitor 上还包括 Web 应用）进行操作前接受询问，并可拒绝。拒绝时会显示插件名称与原因；停用该插件后即可继续操作 |

- 插件永远无法获取 SSH 私钥、SSH 密码、sudo 密码或 LK Cloud 令牌。
- 涉及 `root` 的操作统一经由宿主 sudo 对话框确认，插件本身不接触密码。
- 插件持久化数据存放在按插件隔离且带容量配额的分桶持久化 KV 存储（`sbm:app/store`，Monitor 端为 SQLite，App 端为按插件/服务器隔离的文件存储）中。
- 如果插件的调用连续 5 次崩溃、超出内存或 CPU 时间限制，或者超时，插件会被自动停用，插件卡片会显示原因（但配置为 `onFailure: "deny"` 的守卫检查失败时不会被自动停用，仍会持续拒绝对应操作，直到你手动停用该插件）。可以在卡片上重新启用，或安装更新版本。
- 插件菜单中的**运行诊断**会显示插件自加载以来使用的 CPU 时间和内存（按调用来源区分）、probe 的运行间隔，以及运行过的命令。
- 更新时会保留符合回退条件且未被撤回的旧版本。在插件菜单中选择 **退回到 v…** 即可恢复该版本及其当时的权限；在更新的版本发布之前，自动更新会跳过已退回的版本。
- 发布者可以使用自己的密钥为插件签名，授权面板会显示密钥指纹的前几位。首次安装此类插件后，该发布者的更新和其他插件都必须使用同一密钥签名。
- ServerBox 可以通过已签名的官方目录撤回恶意或存在严重缺陷的版本：对应插件会被停用，卡片会显示原因。安装未被撤回的版本后会重新启用。

## 详情页卡片融合与快捷插件面板

导出 `ui.card` 的插件会在服务器详情页直接展示实时摘要。你可以在**设置 → 服务器 → 顺序 → 详情页卡片**中为每个插件单独设置展示方式：

- **内嵌（Inline）**：将摘要直接融入对应的原生详情卡片（`compute`、`storage`、`network`、`hardware` 或 `system`）。
- **卡片（Card）**：在服务器详情页以独立卡片形式展示。
- **隐藏（Hide）**：不在详情页展示摘要，仅保留功能栏入口。

在移动端服务器详情页点击底部悬浮功能栏右侧的独立插件按钮，可打开插件快捷面板，支持按标题/ID/描述实时搜索，并按**常用**、**安装顺序**或**名称**（支持升降序）排序。

## 开发插件

如需编写、热重载并打包自己的 `.fsba` 插件，请参阅[插件开发指南](/docs/zh/development/plugins/)。
