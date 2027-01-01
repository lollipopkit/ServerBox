# CLAUDE.md

ServerBox is a cross-platform Flutter app for managing servers inside a Rust workspace monorepo, paired with the Rust + Svelte Monitor agent (`monitor/`) and a WebAssembly Component Model plugin system (`plugins/`). Deep-dive notes live in feature-local `CLAUDE.md` files listed at the end.

## Commands & Workflow

`make help` lists all targets: `make deps`, `make run`, `make analyze`, `make gen` (`build_runner` + `gen-l10n`), `make test`, `make test-one TEST=...`, `make build PLATFORM=<android|ios|macos|linux|windows>`, `make monitor-dev` (API `:3770` + panel `:3000`), `make monitor-deploy HOST=...`.

### Development

- **The app is usually already running from the user's IDE — do not start a second `flutter run`.** Use the dart MCP server: `dtd` → `listDtdUris` → `connect` → `hot_reload` (`hot_restart` for anything before `runApp`).
- Run `dart run build_runner build` after changing an annotated model (freezed, json_serializable, riverpod). A stale build cache hangs silently (`make gen-build-clean`); a killed run leaves `.dart_tool/build/lock/build_runner.lock`.
- `flutter run --release -PallowDebugReleaseSigning=true` is for local Android release checks only.

### Testing

- Core suites: `flutter test --timeout 30s` (`make test-one TEST=...`), `cargo test --workspace`, plugin unit tests `cargo test --manifest-path plugins/Cargo.toml`, Kotlin unit tests from `android/`: `./gradlew :app:testDebugUnitTest -x :app:compileFlutterBuildDebug`.
- CI runs Rust tests with `cargo nextest run` (one process per test): a `static` lock does not serialize across tests, so anything sharing an external resource (port, fixed path) belongs in a test group in `.config/nextest.toml`.
- `test/unit/` is organized by **feature** (`ssh/`, `terminal/`, `file/`, `server/`, `virt/`, `monitor/`, `plugin/`, `route/`, `cloudflare/`, `tailscale/`, `bmc/`, `ai/`, …); `store/` holds storage infrastructure, `app/` holds cross-cutting app tests, `arch/` holds architectural guardrails. Shared helpers live in `test/helpers/`.
- **Opt-in E2E suites** (skipped unless their env vars are set or invoked via script):
  - Real SSH parser/virt: `SBM_E2E_SSH_HOST` in `.env` + `cargo test -p sbm_parser --test ssh_e2e -- --ignored` (libvirt: `-p sbm_virt`).
  - Post-quantum SSH (`mlkem768x25519-sha256`, `mlkem768nistp256-sha256`, `sntrup761x25519-sha512`, `ssh-mldsa44-ed25519`, `ssh-mldsa87-p384` + certs) against OpenSSH 10.7p2: `scripts/ssh-pqc-e2e.sh` (runs `test/e2e/ssh_pqc_openssh_e2e_test.dart`).
  - Multi-hop routing & transport failover: `scripts/routes-e2e.sh`; dual-transport failover over fault-injecting TCP proxies: `cargo build -p server_box_monitor && flutter test --timeout 60s test/e2e/dual_transport_failover_e2e_test.dart` (manual workflow: `.github/workflows/dual-transport-e2e.yml`).
  - Backups & encrypted agent chats (loopback harnesses): `scripts/monitor-backup-e2e.sh`, `scripts/app-backup-e2e.sh`, `scripts/agent-chat-encryption-e2e.sh OLD_BINARY NEW_BINARY`.
  - Proxmox VE VM harnesses (`scripts/e2e-vm.sh`): `scripts/monitor-upgrade-e2e.sh <node>`, `scripts/storage-e2e.sh <node>`, `scripts/desk-vm-e2e.sh <node> <case>`.
  - Container action without runtime: `SBM_E2E_NO_RUNTIME=1` with a `PATH` lacking docker/podman, `cargo test --test containers_api --test mcp_api` in `monitor/`.
  - Remote desktop (VNC + RDP): `scripts/remote-desktop-e2e.sh` (Alpine container running `test/e2e/remote_desktop_e2e_test.dart`), or standalone RDP with `SBM_E2E_RDP_{HOST,PORT,USER,PASSWORD}` + `cargo test -p sbm_ffi --lib rdp_e2e -- --ignored`.
  - App MCP over real SSH (`$SSH_AUTH_SOCK`): `flutter test test/e2e/app_mcp_real_test.dart` (or containerized `scripts/app-mcp-ssh-e2e.sh`).
  - Virtualization over real SSH: `flutter test test/e2e/virt_real_test.dart` (env vars in header; `dartssh2` has no ssh-agent, so use `SBM_E2E_SSH_IDENTITY` or `SBM_E2E_SSH_KEY_PASSPHRASE`).
- Any test using `TestWidgetsFlutterBinding` that performs real HTTP must clear `HttpOverrides.global` (the binding answers every request with 400).
- Widget tests whose tree writes a store must call `openTestDb()` in `setUp`, `closeTestDb()` in `tearDown`, and use the store's `forTest()` — real file writes hang in fake-async.
- **UI text in tests comes from localization**, never copied string literals: read the same instance as the widget (`l10n`, `libL10n`), otherwise `AppLocalizationsEn()` / `LibLocalizationsEn()` / `LlmLocalizationsEn()` (panel: `get(LL).key()`). For text embedded in a longer string, use `startOf` (`test/helpers/l10n.dart`). Server output and fixtures stay literal.
- Breakpoints: set `tester.view.physicalSize` + `devicePixelRatio`. `pumpAndSettle` never returns when a text field is focused; use `pump(duration)`.

### CI

- `iOS Linux engine`, `macOS build`, and `Windows build` in `.github/workflows/ci.yml` are manual (`gh workflow run ci.yml --ref <branch>`): run and wait before marking a PR ready when applicable, otherwise note in the PR they were not needed.
  - iOS: `ios/`, `third_party/`, `crates/sbm_ffi/`, `native/tailscale/`, `hook/tailscale_build.dart`, `packages/{fl_tty,fl_pi_llm}`, `plain_notification_token`, `watch_connectivity`.
  - macOS / Windows: `macos/`, `windows/`, `hook/`, `crates/`, `native/tailscale/`, `Cargo.{toml,lock}`, `packages/{fl_tty,fl_pi_llm}`.
  - All three: `pubspec.{yaml,lock}`, `.github/actions/`, `.github/workflows/ci.yml`. Not required on its own for `lib/`, `test/`, a pure-Dart submodule bump, or a `pubspec` edit that only promotes an already-locked transitive pure-Dart package.
- PRs run only reachable tests planned by `scripts/ci/plan_tests.py`: Dart tests whose own transitive imports (excluding `test/flutter_test_config.dart`, whose changes run the full suite) reach a changed file, `test/unit/arch/` guardrails on any non-l10n `lib/*.dart` change, FFI/plugin tests mapped from changed Rust crates (`crates/sbm_native/` triggers no Dart tests), tests naming a changed fixture path, and affected Rust workspace packages + dependents. `main` runs the full suite; Dart shards balance using `main`'s timings. A test reading a file without naming its path literally may be missed by PR planning.
- Caches save from `main` only (`Swatinem/rust-cache` for Cargo; `.github/actions/build-hook-cache` for `sbm_ffi` built into `.dart_tool/hooks_runner` with an env allowlist excluding `RUSTC_WRAPPER`/`RUSTUP_TOOLCHAIN`).

### Rust & FFI

- FFI tests load `sbm_ffi` from `build/native_assets/<os>/` (`test/helpers/rust_lib_helper.dart`, falling back to `target/debug`). Run `cargo build -p sbm_ffi` after codegen.
- Run `flutter_rust_bridge_codegen generate` after editing `crates/sbm_ffi/src/api/` (output in `lib/src/rust/`; never hand-edit generated files). **Never run `flutter_rust_bridge_codegen integrate`.**
- Keep `flutter_rust_bridge` versions identical across `pubspec.yaml`, `crates/sbm_ffi/Cargo.toml`, and the installed `flutter_rust_bridge_codegen` binary, or `RustLib.init` fails.
- `crates/sbm_ffi/rust-toolchain.toml` lists every shipped target (a missing target silently compiles for the host). Native libraries are compiled by `hook/build.dart` and `hook/tailscale_build.dart`.

## Architecture

- **Rust owns what is said to a server; each client owns its state and UI.** Commands, parsers, and wire models live in Rust (`sbm_parser`, sibling crates, and `plugins/`); the app calls core crates over FFI (`sbm_ffi`) and runs plugins via `sbm_app_runtime`, while the panel talks to `monitor/`. Dart and Svelte never build shell commands or parse command output. Exceptions: HTTP JSON clients (PVE API) and live wire protocols (tmux control mode).
  - Core native example: containers (`crates/sbm_parser/src/container.rs` → `crates/sbm_ffi/src/api/container.rs` → `lib/data/provider/container.dart`). Large FFI models mirror Rust structs (`crates/sbm_ffi/src/api/virt_model.rs`).
  - Feature modules that manage a host capability (processes, services, users, firewall, storage, sensors, GPU, battery, shares, cron, iperf, benchmark) live as Wasm plugins under `plugins/` rather than new `sbm_parser` / `sbm_ffi` code.

### Workspace Map

- `crates/sbm_parser/` — core status script generator, parsers (pure raw counters; callers compute rates), containers, files, tmux, snippets, protocol constants; locked by `crates/sbm_parser/tests/dart_compat.rs` and `crates/sbm_parser/tests/script_compat.rs`.
  - Bump `sbm_parser::script::SCRIPT_VERSION` whenever the generated status script changes (`srvboxm_v<N>.{sh,ps1}` derive from it).
  - **Breaking agent API changes bump `sbm_parser::protocol::PROTOCOL`**: keep answering `PROTOCOL - 1` when safe; if not (e.g. password re-entry), also bump `MIN_CLIENT_PROTOCOL` so old clients prompt to update. The app refuses agents below `MIN_AGENT_PROTOCOL` (`monitor/CLAUDE.md`).
- `crates/sbm_ffi/` — FRB bridge (parser, SSH crypto, Mosh, RDP, virt, BMC, Cloudflare, Tailscale, plugin runtime, app MCP).
- `crates/sbm_app_runtime/` & `crates/sbm_plugin_sdk/` — Wasmtime Component Model plugin runtime (Cranelift on 64-bit Linux/Windows, Android 10+ 64-bit, and Monitor on macOS; Pulley64 on iOS, hardened-runtime macOS App builds with feature `pulley`, and Android < 10 `aarch64`; Pulley32 on 32-bit targets such as `armv7` Android), WIT contracts (`crates/sbm_app_runtime/wit/app.wit`, `crates/sbm_app_runtime/wit-monitor/monitor.wit`), reactive UI spec/derived DAG, metrics, isolated KV store, and lifecycle hooks.
- `crates/sbm_virt/` — unified virtualization model for libvirt (command layer) and Proxmox VE API (session, TOTP, tickets, cert pinning, console over caller-dialed streams: `TcpDial` in agent, `LoopbackDial` in app).
- `crates/sbm_mcp/` — shared MCP server: protocol (`serve`), transport checks, `sbt_` tokens (BLAKE3), `Scope`/`CommandPolicy` over `packages/cmd_rules` (`[patch]`ed in root `Cargo.toml` so `fl_pi_llm` shares the submodule), tool catalog, and `Machine` trait (`containers`, `tmux`, `run_command`, actions). Implemented locally in `monitor/` and via `sbm_ffi::api::app_mcp` (using `ServerNotifier`'s unattended exec) in the app.
- `crates/sbm_redfish/` — Redfish BMC client (`sbm_ffi::api::bmc`) and PVE certificate pin checks (`certPinAccepts`, SHA-256 lowercase hex).
- `crates/sbm_cloudflare/` — native Cloudflare Access / Tunnel discovery, browser login, and WebSocket tunnel (`sbm_ffi::api::cloudflare`, `lib/core/cloudflare/manager.dart`).
- `crates/sbm_fs/` — cross-platform filesystem primitives std lacks (no-replace rename), shared by app and monitor.
- `crates/sbm_native/` — native procfs/syscall sampler for `monitor/` only (never linked into `sbm_ffi`).
- `native/tailscale/` — userspace Go `tsnet` + Tailcat C ABI (`sbm_ts_*` / `sbm_tc_*`, `lib/core/tailscale/bindings.dart`, `TailscaleManager`), built by `hook/tailscale_build.dart`. One node per `TailscaleAccount` (device-local state, excluded from backups/sync, tagged by control server).
- `monitor/` — Monitor agent (Rust + Svelte desk panel), `monitor/sdk/` (`serverbox-desk` bridge + design system contract), see `monitor/CLAUDE.md`. Machine capabilities are advertised under `features` in `/capabilities`.
- `lib/` — Flutter app (`lib/core/` utilities/route/sync/plugin/tailscale/cloudflare, `lib/view/` UI, `lib/data/{model,provider,store}/`, `lib/src/rust/` generated FRB bindings, `lib/hive/` frozen legacy adapters for `HiveImport` only).
- `packages/` — submodules (`dartssh2`, `fl_lib`, `fl_build`, `fl_pi_llm`, `fl_tty`, `cmd_rules`, `mosh.rs`, …) and in-repo `packages/webui/`.
  - `packages/fl_tty`: local device shell shared with LLMBox (pty, signed rootfs manifest `packages/fl_tty/assets/rootfs_manifest.json` from `lollipopkit/shellbox-rootfs`, proot on Android, iul on iOS); wired in `lib/core/tty.dart` and `lib/core/local/device.dart`.
  - `packages/fl_pi_llm`: shared AI Agent submodule (own Cargo workspace; PR changes there). Rust owns memory/skills/MCP; app integrates in `lib/view/agent/` and `lib/data/provider/ai/agent_scope.dart`. Bundled skill `.claude/skills/serverbox-help` ships as assets (new directories must be listed in `pubspec.yaml`, and doc links are checked by `test/unit/ai/builtin_skill_test.dart`). Flutter tests load `build/native_assets/<os>/libfl_pi_llm.*`.
  - **LK Cloud** (`packages/fl_lib/rust/lkc`, `fl_lkc`): Rauthy IdP at `auth.lolli.tech` (client `serverbox`) + homebase `api.lolli.tech`; app uses `lib/core/lkc.dart` (`LkcClient`), agent uses `monitor/src/lkc.rs` (device code). **Never refresh before the access token's last 45 s (`fl_lkc::REFRESH_WINDOW`)**: Rauthy treats early refresh as token theft and revokes all sessions. Sign out on `fl_lkc::GONE` or lost post-send response; keep session on unsent/clock/disabled errors. Backup sync uses `LkcRemoteStorage` + `lib/core/sync/lkc.dart` (theme blobs kept as `blob-<random>.age`).
  - **Themes** (`packages/fl_lib/rust/theme`, `fl_theme`): `.fsbt` packages verified in Rust; app host in `lib/core/service/theme_host.dart`; official repo in `store/` (never commit `.fsbt` binaries into app assets; see `docs/src/content/docs/development/themes.md` and `serverbox-theme` skill). Flutter tests load `build/native_assets/<os>/libfl_lib_ffi.*` (`test/flutter_test_config.dart`).
- `third_party/ironrdp/` — upstream IronRDP `main` + ServerBox commits on branch `serverbox` (squash-merged; commits live on latest `patches/upstream-<sha>` tag), consumed by path in `sbm_ffi` on `aws-lc-rs`. To follow upstream: branch from upstream `main`, `git cherry-pick $(git rev-list --reverse --first-parent --no-merges <old upstream sha>..<tag>)`, `git merge -s ours origin/serverbox`, tag `patches/upstream-<sha>`. Between follows, cherry-pick onto the latest tag and tag `patches/upstream-<sha>-<n>` (never move tags / no force push).
- `website/` & `docs/` — Svelte site and Starlight docs (both managed with `npm` + `package-lock.json`).

### Wasm Plugins (`plugins/`)

- `plugins/` is a dedicated `wasm32-wasip2` workspace holding the 13 first-party plugins (`battery`, `benchmark`, `cron`, `firewall`, `gpu`, `iperf`, `memory`, `process`, `sensors`, `services`, `shares`, `storage`, `users`). App integration lives in `lib/core/plugin/` and `lib/view/page/plugin/`.
- Each plugin contains `manifest.json`, `Cargo.toml`, `wit/*.wit`, `src/lib.rs`, a host-testable domain/parser module (`src/model.rs` or `src/crontab.rs`, tested natively with `cargo test`), and a committed `SIGNATURE` (`.fsba` packages are gitignored build outputs).
- Build/verify/hot-reload via `scripts/plugin-dev.py` (`pack`, `watch`, `build-bundled --docker`, `build-desk --docker`); host signing via `sign-listings` and store publishing via `scripts/release/release-plugins.sh`. See `docs/src/content/docs/development/plugins.md` and `.claude/skills/serverbox-plugin/`.

### Connections & Failover

A server is reached through `Spi.routes`: an ordered list of destination `Node`s (`SshNode`, `MonitorNode`, `LocalNode`), each chaining optional `via` hops (`SshNode`, `MonitorNode`, `ProxyNode`, `TailscaleNode`, `TailcatNode`, `CommandNode`, `CloudflareNode`). Auth lives in separate `Credential`s (`SshCredential`, `MonitorCredential`, `ProxyCredential`, `CloudflareCredential`), either private (`ownerServerId`) or shared. Per-server SSH preferences (`fileTransport`, Mosh) live in `Spi.sshUsage`.

- **Feature parity**: anything SSH supports should also work over Monitor HTTP (add the Monitor endpoint first if missing; track intentional gaps as TODO with an issue). Known gaps: libvirt disk image upload (needs `byteStream`, SSH-only) and sudo file operations (agent runs as its own account). Cross-transport file page actions belong in `ServerFileActions`.
- **All dialing and failover go through the route layer** (enforced by `test/unit/arch/transport_failover_guard_test.dart`):
  - `RoutePlanner` (`lib/core/route/route_planner.dart`) validates and expands `Spi.routes` into hop chains (`sequential` or `race` Happy Eyeballs). Same-protocol candidates race up to host-key / TLS-cert + `/health` verification; only the winner authenticates and losers/hops are released. At least one enabled destination is required at save time.
  - `RouteDialService` / `RouteDialer` / `NodeDialer` / `RouteTransport` (`lib/core/route/`) own dialing, Monitor relay half-close, and hop pooling keyed by `(nodeId, BLAKE3 digest)`.
  - `classifyDialFailure` (`lib/core/route/failures.dart`) classifies errors: `SSHHostkeyMismatch` and `MonitorHttpErrType.certChanged` are `verificationMismatch` (no credentials sent; exclude only candidates via that node); `SSHHostkeyRejected`, cancellation, and interaction gates stop dialing immediately; unapproved `ProxyCommand` during non-interactive dials is `unapprovedCommand` (exclude those candidates, try remaining routes, report only if nothing else succeeded). Cross-transport ordering and failover go through `SpiRouteQuery.orderedTransportsOf` + `tryServerTransports` + `isTransportFailoverBlocked` (`lib/core/utils/transport_failover.dart`).
  - Record runtime state via `ServerNotifier.recordActiveRoute` / `recordAgentCapabilities`, and render UI badges from `ServerState.effectiveTransport` / `activeRouteNodeId` / `activeRouteHasVia` / `transportLabel` / `transportBadge` — never branch on static `spi.transport`, and never call `RouteDialService.dialSsh` / `dialSpi` / `dialGraph`, `ensureShellClient`, or `MonitorHttpClient` directly from new call sites (go through `ServerNotifier.ensureExec()`, `TerminalSession`, `ServerTcpDialer`, and `SpiRouteQuery.orderedTransportsOf` / `tryServerTransports`).
- **Single entry points**:
  - `ServerNotifier.ensureExec()` — command execution with transport failover (monitor-only servers never touch sshd). `ensureShellClient()` is SSH-only.
  - `ServerTcpDialer` — server-side TCP dialing (SSH direct-tcpip, agent `/stream/ws`, or local).
  - `RouteDialService.acquireMonitor` — shared Monitor client lease (one sign-in per agent); polling providers wrap it with `AgentPoll` (serialized, paused in background).
  - `ServerCapabilities` (`ofSpi` / `ofNodeKind` / `ofTransport`) — capability checks (union across enabled destinations: `byteStream`, `tcpRelay`), never raw transport checks.
- Every SSH node verifies host keys (stored per `SshNode` as `nodeId::keyType`). Mosh and external OpenSSH ControlMaster apply only to direct `SshNode` routes (`via == null`).

### Storage & Sync

Read `lib/data/store/CLAUDE.md` before changing any table, store, or migration.

- One encrypted SQLite file (`lib/data/store/db.dart`): Drift owns DDL only; queries are hand-written and synchronous. Primary keys are generated IDs, never user names; lists/maps are child tables (`server_route`, `credential_key`, `credential_identity_file`, …); enums store `.name`. Cross-table foreign keys are `DEFERRABLE INITIALLY DEFERRED`; out-of-order sync references stage in `PendingRefs`; locally referenced deletions stay `held = 1`.
- **Every schema bump is three edits**: migration class, `SchemaVersion.current` (`lib/data/store/schema.dart`), and `kSchemaMigrations` (`lib/data/store/migrations/all.dart`) — plus a permanent regression test fed by previous-release bytes (never regenerate fixtures).
- `SettingStore` keys are fixed — renaming one drops existing user preferences.
- **Sync & Backup**: log sync uses `fl_sync_engine` (`lkcLog` for LK Cloud, `fileLog` for WebDAV/iCloud), with ServerBox entities registered in `SyncedStores`, `ServerSyncRecords`, and `SyncCategory`. Backups are armored `age`-encrypted gzip (`AgeCryptor`) written under the versioned filename `Miscs.bakFileName` (**a build that cannot read a format must never see its file**); remote sync seals data to `SyncKeyring` whose `identity.age` is password-protected (**a wrong password stops sync with `SyncPasswordMismatch`**). `LKFL_ENC` (`Cryptor`) is read-only legacy (with the single narrow exception of ephemeral `ShareCarrier.qr` server shares, which stay on compact PBKDF2-600k `Cryptor` V02 to fit within `qrCapacity = 1465`, while `.sbxsrv` file shares use `AgeCryptor`); `test/fixtures/backup/` holds one fixture per envelope (never regenerate).

## Coding & UI Rules

### General

- **Never run code formatters.**
- **Never classify errors by string matching** (`e.toString().contains(...)`, exception regexes, or `Result<_, String>` across FFI when Dart branches on failure). Expose typed FRB error enums from `crates/sbm_ffi/src/api/` and typed Dart `Err<T>` / `Exception` / OS error codes, matching exhaustively (`lib/data/model/app/error.dart`). Text matching is only allowed on unstructured external CLI stdout/stderr when no structured status exists.
- **No copy that narrates the interface** (app, panel, website): do not explain what a control does once clicked, where content loads from, or what a preview omits — the UI itself must make it clear.
- Import Rust paths with `use` instead of long inline paths (`use crate::api::json::{Json, Max};`).
- Git LFS covers images, fonts, `.fsbt`, and PDFs under `monitor/`, `docs/`, `website/`, `store/` only — never anything read by the app build or `fastlane/` (F-Droid clones without LFS; enforced by `scripts/check-lfs.sh`).
- Never hand-edit `*.g.dart` / `*.freezed.dart`. Run `flutter gen-l10n` after ARB edits (check `libL10n` in `fl_lib` first).
- Use GetIt for stores/services. Split complex UI files into build / actions / utils via `extension on`.

### Security & Secrets

- **Never pollute process `std::env` with `.env` secrets**: Monitor parses `.env` into private memory (`core::config::env_var`) rather than calling `dotenvy::dotenv()`, and every subprocess boundary must sanitize inherited secrets (`core::child_env::minimal_exec_env` for Wasm plugins and monitoring scripts; inline `env_clear()` allowlists in `crates/sbm_ffi` local probes and `crates/sbm_native`; `core::child_env::sanitize_shell_env` / `sanitize_pty_env` for `/exec`, PTY, and Agent Mode commands).
- **Never pass secrets in CLI `argv`** (`ps aux` / `/proc/<pid>/cmdline`): pass credentials via stdin (`--data-binary @-`, `curl -K`, `--token-stdin`), `0600` temp files, or scoped environment variables, and use shell builtins instead of `sed "...$secret..."`.
- **Scope secrets tightly in build/release scripts & CI**: pop secrets from `os.environ` immediately upon reading (before spawning `cargo`, `rustc`, `vite`, `openssl`, `docker`), never `set -a; source .env` in build scripts, strip `OP_SERVICE_ACCOUNT_TOKEN` after `op run` (`op run -- env -u OP_SERVICE_ACCOUNT_TOKEN ...`), wrap only the signing command (never full builds), set `umask 077` + `EXIT`/`INT`/`TERM` traps for temp key files, and bind `GH_TOKEN`/secrets at the narrowest step level in GitHub Actions.
- **Redact secrets in logs, errors, and CLI output**: never use raw `ntex::web::middleware::Logger::default()` (use `api::access_log::RedactedAccessLog` which strips query strings and redacts `/ui/<ticket>`), never derive raw `Debug` or print unredacted configs holding `jwt_secret` or push credentials (`Config::redacted_for_display`), and use `reqwest::Error::without_url()` on credential-bearing HTTP clients.
- **Write secret files atomically at `0600`**: use `core::config_file::write_atomic` (or `umask 077` + `O_CREAT | O_EXCL` `0600`), never `write("")` followed by `chmod` (TOCTOU race) and never ignore permission errors.

### Flutter UI & `fl_lib`

- **Load and follow `packages/fl_lib/skills/fl-lib/SKILL.md` before creating or editing Flutter UI, forms, sheets, navigation, storage, sync, or theming.**
- Prefer `fl_lib` widgets (`SegmentedTabs`, `ContextMenuButton`/`.onSecondary`, `CardX`, `Btn.*`, `Btnx.cancelOk`, `Input`, `TipText`, `CustomAppBar`, `context.showSheet`, `DisposeWith`, `ListTile` under `ListTileTheme`) over raw Material equivalents. `fl_lib_lints` (`packages/fl_lib/packages/fl_lib_lints`, enabled in `analysis_options.yaml`) flags raw widgets, Material routes, and bare scrolling control rows; justify intentional exceptions with an inline comment above `// ignore: fl_lib_lints/<rule>`.
- **Reuse before creating**: check `lib/view/widget/`, sibling features, and `packages/fl_lib/lib/src/view/widget/` (`SearchPill`, `TagSwitcher`/`ChoiceChipX`, `GroupTitle`, `SettingsGroup`, `ServerSideTile`/`StatusSideTile`, `SideBarList`/`SideBarTile`, `Hover`, `CardX`, `MasonryList`). Extend shared widgets instead of duplicating them.

### Tabs & Navigation

- **Always use `AppRoute.go`, `AppPageRoute`, or `AppPage` (fl_lib) in `lib/` — never raw `MaterialPageRoute` / `MaterialPage`** so predictive back (Android) and edge swipe (iOS/macOS) pop only the active route. Wrap side-by-side or kept-alive navigators (tabs, workspace panes) in `BackScope(enabled:)`.
- **Every pushed page keeps a way back at every width**: decide whether to draw a bar from `ModalRoute.canPopOf`, never window width (resizing/Stage Manager changes width after push). Register every zero-arg route in `test/widget/pushed_page_way_back_test.dart`; delete unused `route` declarations.
- **A tab's single column is its subject**; the list lives behind a header switcher button (see `lib/view/page/virt/tab.dart`). Narrow one-column tab bars use `SwitcherBar` (`SessionSwitcherLabel` left, `BarAction`s right, automatically clearing iPadOS window controls; hand-built bars wrap in `WindowControlsInset`). Wide two-pane layouts keep their own headers.
- Keep `detailId` null at root; provide `leading` when there is no back destination; never call `ref.watch`/`ref.listen` inside `detailBuilder`; the subject is a widget, not a route.
- `AppTab` (`lib/data/model/app/tab.dart`) keeps `_legacyIndexTabs` frozen for older integer tab records (`5` benchmark, `7` monitorSettings → `null`).

### Sheets

- **No dialogs (`showDialog`, `AlertDialog`)**: use bottom sheets via `fl_lib` (`context.showSheet`, `showInputSheet`, `showPwdSheet`, `showPickSheet` / `showPickSingleSheet`, `showErrSheet`, `showLoadingSheet`, or `showResizableSheet` for custom surface/grip).
- `showSheet` runs on the root navigator: close with `context.popSheet()` or a returning `Btn.ok`/`Btnx.cancelOk`, never `context.pop()`. `dismissible: false` blocks barrier taps and drags.
- **No stacked sheets**: opening a sheet from inside a sheet pushes a next page onto `SheetStack` (single route). `dismissible: false` is per page; a result resolves only after exit (tests must pump past exit before awaiting). Self-closing progress sheets close via their own handle (`showSheet(onShown:)`), never `popSheet()`. `showResizableSheet(standalone: true)` requires a justifying comment.
- Sheets span window width up to 640 and height up to 90% of keyboard-free space (`PromptSheet.restLimit`); taller bodies scroll internally.
- **Traps**:
  - `Btn.ok(onTap: f)` and `Input.onSubmitted` inside a sheet must pop (`rg -U 'showSheet[\s\S]*?context\.pop\(' lib`, `rg -n 'Btnx?\.\w+\(onTap:' lib`).
  - Pages embedding `SSHPage` inherit `PopScope(canPop: false)`, so a plain `BackButton()` sends Esc; use `onPressed: () => context.pop()`.

## Feature Notes

- **Rust & Native**: `crates/sbm_ffi/CLAUDE.md` (SSH crypto) · `ios/CLAUDE.md` · `macos/CLAUDE.md` · `android/CLAUDE.md`
- **App**: `lib/data/store/CLAUDE.md` · `lib/data/file/CLAUDE.md` (SFTP/SCP) · `lib/core/service/CLAUDE.md` (watch, home widgets) · `lib/view/page/monitor/settings/CLAUDE.md`
- **Monitor & Desk**: `monitor/CLAUDE.md` · `monitor/frontend/src/desk/CLAUDE.md`
- **Docs**: `docs/src/content/docs/development/plugins.md` (Wasm plugins) · `docs/src/content/docs/development/monitor-agent.md` (Monitor API/access) · `docs/src/content/docs/development/desk-app-reference.md` (desk apps) · `docs/src/content/docs/development/themes.md` (themes)
