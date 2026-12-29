---
title: Developing Plugins
description: Build, hot-reload, and package cross-platform WebAssembly (.fsba) plugins for ServerBox App and Monitor
---

ServerBox plugins are **WebAssembly Component Model** packages (`.fsba`, gzipped tar) compiled for `wasm32-wasip2`. One package runs in both the Flutter App (Linux, Windows, Android via Cranelift; iOS and macOS via Wasmtime Pulley64 bytecode) and [ServerBox Monitor](/docs/advanced/monitor-agent/).

For custom web-only iframe apps on Monitor's desktop panel, see [Developing Desk Apps](/docs/development/desk-apps/).

## Project structure

Every first-party plugin under [`plugins/`](https://github.com/lollipopkit/ServerBox/tree/main/plugins) follows the same standalone layout:

```text
my-plugin/
  manifest.json      metadata, permissions, os, cardSlot
  Cargo.toml         standalone crate (`crate-type = ["cdylib", "rlib"]`)
  wit/my_plugin.wit  WIT world importing `sbm:app/imports@0.1.0`
  src/lib.rs         Wasm exports (`ui`, optional `probes` / `hooks` / `api` / `jobs`)
  src/model.rs       pure parsers tested natively with `cargo test`
```

## Manifest (`manifest.json`)

```json
{
  "publisher": "acme",
  "name": "sensors",
  "version": "0.1.0",
  "api": 2,
  "kind": "wasm",
  "title": { "en": "Sensors", "zh": "传感器" },
  "description": { "en": "Hardware temperatures and fan speeds." },
  "glyph": "thermostat",
  "tone": "amber",
  "permissions": ["process", "metrics"],
  "os": ["linux", "windows"],
  "hosts": ["app", "monitor"],
  "cardSlot": "hardware"
}
```

| Field | Rules |
|---|---|
| `publisher`, `name` | Lowercase `[a-z][a-z0-9_]*` (publisher 2–24 chars, name 1–24 chars). ID is `<publisher>.<name>`. `"serverbox"` is reserved for signed first-party packages. |
| `version` | 1–64 bytes in the App (trimmed non-empty; no semver regex enforced) and 1–32 chars (no control chars) in Monitor. |
| `api`, `kind` | Must be `2` and `"wasm"`. |
| `title`, `description` | Plain string or locale map (`{"en": "...", "zh": "..."}`; Monitor requires the `"en"` key). |
| `glyph`, `tone` | Material icon key and Monitor-allowlisted tone (`berry`, `soft`, `ink`, `sky`, `teal`, `violet`, `amber`, `leaf`, `pale`, `bright`, `mist`). |
| `permissions` | Allowlisted capabilities: `status`, `metrics`, `process`, `exec-argv`, `root`, `network`, `notifications`, `background`, `providers`, `events`. |
| `execAllow` | The programs `sbm:app/argv` may run with the `exec-argv` permission: up to 64 names (`smartctl`) or absolute paths. Shells, interpreters and programs that run others (`env`, `sudo`, `xargs`, ...) are refused. |
| `httpAllow` | Optional: the only places `network` reaches. `public`, `loopback`, `private`, a host or IP, or `*.example.com`, each with an optional `:port`. An update that widens this or `execAllow` waits for approval again. |
| `os` | Optional target OS filter (`linux`, `macos`, `darwin`, `windows`, `freebsd`, `bsd`, `other`); empty = all OSes. |
| `hosts` | Optional target host runtimes (`"app"`, `"monitor"`). Empty or omitted keeps backward compatibility (inferred as `["monitor"]` for `"web"`, or both for `"wasm"`). Packages declaring `hosts` or `cardSlot` require Monitor >= 0.6.0. |
| `minHostVersion`, `maxHostVersion` | Optional oldest and newest release of each host, both included, as `major.minor.patch`: `{"app": "1.0.2206", "monitor": "0.7.0"}`. Checked before an install or update; an installed plugin goes on running. Older App releases and Monitor 0.6.x ignore them; Monitor < 0.6.0 rejects unknown manifest fields. |
| `cardSlot` | Optional server-detail placement: `"compute"`, `"storage"`, `"network"`, `"hardware"`, `"system"`, or `"card"` (standalone). |
| `dependencies` | Optional list (max 32) of server-side CLI tools the plugin uses (`tool`, `required`, `group`, `purpose`, `os`, `packages`, `manualOnly`). The host probes missing/outdated tools without root, previews the distro package manager command, and handles privileged installation with user confirmation so plugins do not need `root` permission just to install prerequisites. Plugins can open the host dependency sheet via `UiActionSpec::open_deps` or `UiEffect::open_deps` (set `minHostVersion` to `app: "1.0.2304"` / `monitor: "0.7.0"` when emitting `openDeps`). |

## WIT contracts (`sbm:app@0.1.0` & `sbm:monitor@0.1.0`)

The canonical contracts live in `crates/sbm_app_runtime/wit/app.wit` and `crates/sbm_app_runtime/wit-monitor/monitor.wit` (mirrored to `monitor/wit/app.wit` and `monitor/wit-monitor/monitor.wit` and drift-checked by tests):

- **Cross-client (`sbm:app@0.1.0`)** — supported in both App (including SSH-only servers) and Monitor:
  - Shared types (`use sbm:app/types@0.1.0.{...}`): `error`, `os`, `output`.
  - Imports (import only what you need from `sbm:app/*@0.1.0`): `host` (`log`, `locale`), `shell` (`exec`), `root` (`exec`), `http` (`fetch`), `job` (`line`, `run`, `run-root`), `metrics` (`publish`, `query-latest`, `query-series`), and `store` (isolated bucketed persistent KV with TTL and quotas — SQLite on Monitor, per-plugin/server files on App).
  - Exports: `sbm:app/ui@0.1.0` (`spec`, `action`, `card`), `sbm:app/probes@0.1.0` (`spec`, `parse`), `sbm:app/hooks@0.1.0` (`subscribed`, `on-event`), plus optional plugin-named `api` / `jobs`.
  - Lifecycle hooks (`sbm:app/hooks`): see [Lifecycle hooks](#lifecycle-hooks).
- **Monitor-only (`sbm:monitor@0.1.0`)**: `agent`, streaming/download `http`, persistent `series`, `notify`, `schedule`, and `background` export.

Install-time import checking enforces that components importing `sbm:app/shell`, `sbm:app/root`, `sbm:app/http`, `sbm:monitor/http`, `sbm:monitor/notify`, `sbm:monitor/schedule`, or exporting `sbm:monitor/background` declare the matching permission in `manifest.json`.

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

## Lifecycle hooks

A plugin exporting `sbm:app/hooks@0.1.0` names the kinds it wants in `subscribed` and gets each event in `on-event`:

| Event | When | Payload besides `server-id` | App | Monitor |
|---|---|---|---|---|
| `server-connected` | A server starts answering, also after a failure | `transport` | yes | yes |
| `server-status` | Its status was read, at most every 10 seconds per server | `transport` | yes | yes |
| `server-disconnected` | A server that was answering no longer is | `reason`: `closed`, `edited`, `failed` | yes | `failed` |
| `server-error` | It could not be reached or read; once per outage, and again when the kind changes | `kind`: `unreachable`, `authentication`, `verification`, `interaction`, `configuration`, `status` | yes | `status` |
| `server-added`, `server-removed` | A server was added to or removed from the App, a sync included | — | yes | — |
| `session-opened`, `session-closed` * | A terminal got its first shell, and was closed; a reconnect is neither | — | yes | — |
| `command-finished` * | A command in a terminal ended, where the shell says so (OSC 133) | `exit-code`, `duration-ms` | yes | — |
| `transfer-finished` * | A file transfer succeeded or failed; a cancelled one is not told | `from-server` and `to-server` in place of `server-id`, `directory`, `ok` | yes | — |
| `container-changed` * | A container was started, stopped, restarted or removed from ServerBox, its MCP server included | `target`, `action`, `ok` | yes | yes |
| `stack-changed` * | A web app was installed, updated or removed, went down or came back | `target`, `action`, `ok` | — | yes |
| `alert-firing`, `alert-resolved` * | An alert rule started firing, and stopped | `rule`, `metric`, `value`, `threshold` | — | yes |
| `app-foreground`, `app-background` | The App came to the front, and left it | no `server-id` | yes | — |
| `plugin-enabled` | This plugin was turned on, installed or approved | `version` (no `server-id`) | yes | yes |
| `plugin-updated` | This plugin runs as another version than before, also one gone back to | `previous`, `version` (no `server-id`) | yes | yes |
| `plugin-disabling` | This plugin is about to be turned off or removed, which waits for it for at most 3 seconds | `version` (no `server-id`) | yes | on removal |

\* Needs the `events` permission, and at most 30 of a kind are sent in a minute. `server-id` is none for a terminal or a file on the App's own device.

- An event ends after 10 seconds, is not retried, and runs with the approved permissions and no sudo password. Events may run at the same time in the App; on Monitor an app gets one after the other.
- Payloads hold ids and kinds only: no address, name, command, path or error text. The exceptions are the container or web app of a change and the rule of an alert. A plugin limited to some servers hears of those alone, and of a transfer between two servers only when it is allowed on both.
- In the App, commands (`shell`, `argv`, `root`) run in `server-connected` and `server-status`, and in the events marked * while the server is connected. Everywhere else they answer `unavailable("serverNotConnected")`.
- `store` in an event is that of the event's server, where a transfer went when both its ends are servers. In `server-removed` that store is gone, and in an event without a server there is none: `store` is then the plugin's own, shared by no server.
- Monitor tells of its own machine: `server-id` and `transport` are `local`. An app approved or updated while it runs gets `server-connected` once more.
- Hosts released before the `events` permission existed refuse a package that asks for it: set `minHostVersion`.
- A host skips kinds it does not know. Hosts released before `server-disconnected` existed drop the whole subscription instead, so subscribe to `server-connected` and `server-status` alone when a plugin has to work there.

In Rust, `sbm_plugin_sdk::define_hooks!` takes one handler per event and subscribes to exactly those:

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

`monitor/examples/plugin-native-demo` uses it to keep the last event it was told of.

## Compatibility

Packages containing `hosts`, `cardSlot`, `minHostVersion`, or `maxHostVersion` require **Monitor >= 0.6.0** (older releases reject unknown manifest fields). The App's database schema is upgraded to **v56** (non-downgradeable), legacy native pages (processes, services, users, firewall, storage/S.M.A.R.T., sensors, GPU, battery, file shares, cron tasks, `iperf`, benchmarks) are served by `serverbox.*` plugins, and the Crisp status layout style has been removed.

## Declarative native UI (`sbm_plugin_sdk`)

Depend on `crates/sbm_plugin_sdk` (`0.2+`, zero host dependencies) to return typed `UiSpec`, `UiActionResult`, and `UiNode` JSON. All public protocol structs, enums, and struct variants in `sbm_plugin_sdk` are `#[non_exhaustive]` so future optional fields and primitives remain source-compatible across minor releases — construct nodes and specs with the typed builders instead of struct literals:

- **`ui.spec()`** returns a `UiSpec::new(root)` with `.state(...)` (`MAX_STORE_KEYS = 64`), `.derived(UiDerived::new(...).op(...))` (0 ms client-side `UiDerivedOp::search`/`filter_eq`/`sort`/`count`/`sum`/`find_by` DAG — derived IDs must not collide with `initial_state` keys), `.sheet(id, UiSheetSpec::new(...))`, `.page(id, UiPageSpec::new(...))`, `.header_action(UiHeaderAction::new(...))`, `.fab(UiFabSpec::new(...))`, `.init_action(...)`, `.refresh_action(...)`, and optional `.poll(interval_ms, action)`.
- **`ui.action(action_id, payload)`** executes remote work (parse `payload` with `serde_json::from_str` and wrap it in `Payload(&val)` for `str`, `opt_str`, `required_str`, `bool_loose`, `i64_loose`, `u64_loose`, `f64_loose`, `str_vec`) and returns `UiActionResult::new().set(...).toast(...)` (sparse state `patch` plus `UiEffect` helpers: `toast`, `open_sheet`, `close_sheet`, `push_page`, `pop_page`, `copy`, `trigger`, `run_job`).
- **`ui.card()`** returns a compact `UiNode` summary for `ServerDetailPage` (return `UiNode::hidden()` when unsupported or empty).
- Use `UiNode::item_list(...)` or `UiNode::data_table(...)` for long lists — the Flutter App virtualizes them directly into full-page slivers without nested scroll caps.
- Use trailing `UiNode::empty_builder(title).subtitle(...).action(label, action).build()` for blocking states such as missing tools or `Root required` prompts so the host centers them cleanly.
- Use `sbm_plugin_sdk::define_store!` for typed default-bucket and named-bucket access over `sbm:app/store`.

### Localization (`l10n.toml`)

Read the active host locale via `Lang::from_tag(&host::locale())` (`sbm_plugin_sdk::i18n::Lang` supports all 17 ServerBox locales). Plugins store all 17 translations in `l10n.toml` (with `{name}` placeholders and `{{`/`}}` escapes for literal braces) and load them directly at compile time via `sbm_plugin_sdk::define_l10n!` — no generated Rust files to commit, zero runtime TOML overhead, and automatic rebuilds whenever `l10n.toml` changes:

```rust
mod l10n {
    sbm_plugin_sdk::define_l10n!("l10n.toml");
}

let t = l10n::L10n(lang);
let c = t.common(); // shared UI strings from crates/sbm_plugin_sdk/l10n.toml
```

Missing locales, unknown locales, invalid identifiers, and placeholder mismatches fail compilation immediately. For first-party bundled plugins, also audit glossary compliance, unused keys, manifest translations, and legacy calls with:

```sh
python3 scripts/check-l10n.py --plugins-only
```

## Build, test, package, and hot reload

Ensure the `wasm32-wasip2` target is installed (`rustup target add wasm32-wasip2`), then:

```sh
# Unit tests on host + Wasm clippy
cargo test --manifest-path ./my-plugin/Cargo.toml
cargo clippy --manifest-path ./my-plugin/Cargo.toml --target wasm32-wasip2 -- -D warnings

# Build and package .fsba
python3 scripts/plugin-dev.py pack --build ./my-plugin -o my-plugin.fsba

# Watch source files, rebuild, push live hot reload, and stream logs to a running App
python3 scripts/plugin-dev.py watch --url http://<host>:<port> --token <hex> --build ./my-plugin
```

To rebuild and verify first-party plugins (`assets/plugins/`) and Monitor desk apps (`store/desk/`) inside the pinned containers — `.fsba` artifacts are gitignored build outputs while `SIGNATURE` files are committed under `plugins/*/SIGNATURE` and `monitor/apps/*/SIGNATURE`:

```sh
python3 scripts/plugin-dev.py build-bundled --docker
python3 scripts/plugin-dev.py build-desk --docker
```

### Sign your packages

```sh
python3 scripts/plugin-dev.py keygen -o publisher.key       # once; prints the key's fingerprint
python3 scripts/plugin-dev.py pack --build ./my-plugin -o my-plugin.fsba --publisher-key publisher.key
```

Publish the fingerprint (`mldsa87:` and 64 hex digits; the App and Monitor show the first 16) where users can compare it. Once a user has installed a plugin of yours signed with it, the App and Monitor refuse your other plugins and updates when they are unsigned or signed with another key, until every plugin of yours is removed there. Keep the key: it cannot be recovered. OpenSSL 3.5 or later is required. Hosts from before publisher keys show such a package as unsigned.

### Withdraw a package

The official catalog can carry a signed list of packages that must not run. `sign-revocations` signs `[{ "id", "versions", "publisherKey", "reason" }]` (an `id` or a `publisherKey`, or both; `publisherKey` is the fingerprint as `keygen` prints it, with `mldsa87:`; every version when `versions` is empty) with the first-party key, and `build-store` puts `plugins/revocations.json` into the index:

```sh
python3 scripts/plugin-dev.py sign-revocations entries.json -o plugins/revocations.json
```

The App and Monitor check the signature, keep the newest list, turn off what it names, and refuse to install, approve or go back to it. A list that does not verify, or from a custom catalog, is ignored.

First-party signatures are computed offline via `--emit-listings` and `sign-listings` so the signing key never enters build containers or CI.

AI coding agents can install the built-in `serverbox-plugin` skill directly from this repository (`npx skills add lollipopkit/ServerBox`) for a complete authoring checklist.
