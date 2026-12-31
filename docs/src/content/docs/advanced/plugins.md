---
title: Plugins
description: Install, manage, and customize WebAssembly (.fsba) plugins in ServerBox
---

ServerBox includes a unified **WebAssembly Component Model** plugin system (`.fsba`) shared between the Flutter App and [ServerBox Monitor](/docs/advanced/monitor-agent/).

Plugins execute inside a sandboxed `wasmtime` runtime — using Cranelift in Monitor and in the App on Linux, Windows, and 64-bit Android 10+, and the Pulley bytecode interpreter in the App on iOS, macOS, 32-bit Android, and Android 9 or earlier on `aarch64` (no JIT, no downloaded native binaries). Plugins exporting the declarative `sbm:app/ui@0.1.0` interface render directly with native Flutter widgets in the App and native `desk/lk` components in Monitor.

## Built-in plugins

ServerBox ships with 13 first-party plugins installed on first launch:

| Plugin | ID | Default detail slot | Purpose |
|---|---|---|---|
| Cron Tasks | `serverbox.cron` | `system` | Manage crontab entries and schedules |
| Users & Groups | `serverbox.users` | `system` | Inspect system users, groups, and sudoers |
| Services | `serverbox.services` | `system` | Control `systemd`, `Procd`, and `OpenRC` services and inspect logs |
| Firewall | `serverbox.firewall` | `network` | Manage `ufw` and `firewalld` rules |
| Storage | `serverbox.storage` | `storage` | Inspect block devices, S.M.A.R.T., RAID (`mdadm`), and ZFS |
| Sensors | `serverbox.sensors` | `hardware` | Hardware temperatures, fan speeds, voltages, and power (`lm-sensors`, sysfs, WMI) |
| GPU | `serverbox.gpu` | `hardware` | NVIDIA, AMD, and Intel GPU utilization, VRAM, and thermals |
| Battery | `serverbox.battery` | `hardware` | Laptop and UPS battery health and charge state |
| Memory | `serverbox.memory` | `hardware` | Inspect physical memory slots, DIMM vendor, part number, capacity, speed, ECC, and voltage |
| File Shares | `serverbox.shares` | `storage` | Manage SMB and NFS exports |
| iPerf | `serverbox.iperf` | `network` | Run `iperf3` throughput tests |
| Processes | `serverbox.process` | `compute` | Search, sort, and signal live processes |
| Benchmark | `serverbox.benchmark` | `system` | Run server CPU, disk, and network benchmarks |

Built-in plugins can be disabled or removed at any time. Removing a built-in plugin records your choice so future launches will not reinstall it automatically.

## Installing plugins

Open **Plugins** in the app to install from:

- **Catalog**: browse published `.fsba` packages.
- **Install from URL**: fetch a `.fsba` archive over HTTPS.
- **Install `.fsba`**: pick a local package file from your device.
- **Mount Dev Folder**: mount an unpacked plugin folder directly for local development with live hot reload (desktop) or push updates over LAN via the built-in Dev Server (mobile and desktop).

### Dev Server security

When started from the Plugins page, the built-in Dev Server binds to a Tailscale IPv4 (`100.64.0.0/10`) address when available and otherwise falls back to `127.0.0.1` loopback; explicit LAN mode binds plaintext HTTP on `0.0.0.0`. Each session generates an ephemeral 256-bit Bearer token, rejects requests containing a browser `Origin` header, and shuts down automatically after 30 minutes of inactivity. Pushed updates are installed with `approvePermissions: false`, so hot reload cannot silently escalate permissions.

## Permissions and security

Every plugin declares the capabilities it needs in `manifest.json`. The runtime verifies imported WIT interfaces against declared permissions at install time and requires your explicit approval before granting new or escalated permissions.

| Permission | Allows |
|---|---|
| `status` | Reading host `core.*` telemetry metrics |
| `metrics` | Publishing custom `plugin.<id>.*` metrics |
| `process` | Running shell commands as the target server account |
| `exec-argv` | Running the programs the plugin lists, directly and without a shell, as the target server account |
| `root` | Running commands as `root` with host-confirmed sudo prompts |
| `network` | Making outbound HTTP/HTTPS requests |
| `notifications` | Sending structured notifications (Monitor) |
| `background` | Registering periodic watches and calendar schedules (Monitor) |
| `providers` | Accessing Monitor AI Agent providers and endpoints |
| `events` | Hearing of terminal sessions, the end of their commands and of file transfers, and container changes; on Monitor of container and web app changes and alerts. Never the commands, files or output themselves |
| `guard` | Being asked before containers, files or power on a server are acted on, and on Monitor web apps, and refusing. A plugin that refuses is named with its reason; turn it off to go on |

- Plugins never receive raw SSH private keys, SSH passwords, sudo passwords, or LK Cloud tokens.
- Root actions always prompt through the host sudo dialog; the plugin never sees the password.
- Persistent plugin data lives in an isolated bucketed KV store (`sbm:app/store`) with a hard byte quota (SQLite on Monitor, per-plugin/server files on the Flutter App).
- A plugin whose calls crash, run out of memory or CPU time, or time out 5 times in a row is turned off, and its card says why (except failing guard checks with `onFailure: "deny"`, which stay active and keep refusing actions until you turn the plugin off). Turn it on again there, or install an update.
- **Diagnostics** in the plugin's menu shows the CPU time and memory the plugin used since it was loaded, by what called it, how often its probes run, and the commands it ran.
- An update keeps the version it replaced when it is still eligible and not withdrawn. **Go back to v…** in the plugin's menu puts it back with the permissions it had; automatic updates then skip the version you left until a newer one is out.
- A publisher may sign its plugins with its own key; the approval sheet shows the first characters of the key's fingerprint. After the first such plugin, updates and other plugins of that publisher have to be signed with the same key.
- ServerBox can withdraw a malicious or dangerously broken version through its signed catalog: the plugin is turned off and its card says why. Installing a version that is not withdrawn turns it on again.

## Server detail card blending and quick picker

Plugins that export `ui.card` surface live summaries directly on each server's detail page. Under **Settings → Server → Sequence → Detail page cards**, you can customize each plugin's placement:

- **Inline**: blends the summary directly inside the matching native host card (`compute`, `storage`, `network`, `hardware`, or `system`).
- **Card**: renders as its own standalone card on the server detail page.
- **Hide**: keeps the plugin accessible from the action bar without showing a summary on the detail page.

On mobile server detail pages, tap the plugins button on the floating bottom action bar to open the plugin picker sheet, which supports instant search (by title, ID, or description) and sorting by **Frequent**, **Installed**, or **Name** (ascending or descending).

## Developing plugins

See [Developing Plugins](/docs/development/plugins/) to build, hot-reload, and package your own `.fsba` plugin.
