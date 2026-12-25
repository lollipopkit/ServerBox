#!/usr/bin/env bash
# Local release script for first-party ServerBox Wasm plugins and Monitor desk
# apps (`.fsba`).
#
# Builds deterministically with the pinned Rust/Node toolchains, reuses valid
# committed first-party ML-DSA-87 signatures (signing with
# `serverbox-plugin-mldsa87-2026` when needed), self-verifies signatures against
# `crates/sbm_app_runtime/src/sign.rs`, and publishes to Cloudflare R2
# (`s3://<bucket>/plugins/`, served at `serverbox.lollipopkit.com`), uploading
# immutable `<id>-<version>.fsba` first and mutable `BLAKE3SUMS` + `index.json`
# last.
#
# Credentials (never stored in GitHub Actions secrets; loaded once via 1Password
# `op run` or pre-populated env vars, and unexported immediately so `cargo` /
# `rustup` never inherit them):
#   - ML-DSA-87 signing key: `op://$OP_VAULT/$OP_SIGNING_ITEM/password`
#     (default: `op://Dev/serverbox-plugin-signing/password`)
#   - Cloudflare R2 (API Credential item in vault $OP_VAULT, default `serverbox-r2`):
#       username   -> R2 Access Key ID
#       credential -> R2 Secret Access Key
#       account_id -> Cloudflare Account ID (or env R2_ACCOUNT_ID)
#       bucket     -> R2 Bucket name        (or env R2_BUCKET)
#
# Usage:
#   scripts/release/release-plugins.sh [--dry-run] [--overwrite] [--write-prebuilt]
#                                      [--no-desk] [--out-dir DIR] [--r2-item ITEM] [--unsigned]

set -euo pipefail

CALLER_PWD="$(pwd)"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"

# Immediately unexport any injected secrets so child processes (`rustup`,
# `cargo` build scripts / proc-macros) never inherit them unless scoped.
export -n SBM_APP_SIGNING_KEY OP_SERVICE_ACCOUNT_TOKEN R2_ACCOUNT_ID R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY
for _op_sess in $(compgen -v OP_SESSION_ || true); do
  export -n "$_op_sess"
done
unset _op_sess

ORIG_ARGS=("$@")
OUT_DIR=""
KEEP_OUT_DIR=0
DRY_RUN=0
OVERWRITE=0
SIGN=1
WRITE_PREBUILT=0
INCLUDE_DESK=1
OP_VAULT="${OP_VAULT:-Dev}"
OP_SIGNING_ITEM="${OP_SIGNING_ITEM:-serverbox-plugin-signing}"
R2_OP_ITEM="${R2_OP_ITEM:-serverbox-r2}"

usage() {
  cat <<'EOF'
Usage: scripts/release/release-plugins.sh [options]
  --out-dir <dir>     Write built artifacts into <dir> (must be inside repo root) and keep them
  --r2-item <name>    1Password item for Cloudflare R2 (default: serverbox-r2)
  --dry-run           Build, sign, and verify locally without uploading
  --overwrite         Use short cache TTL when replacing an existing .fsba version on R2
  --write-prebuilt    Update plugins/prebuilt.json and monitor/apps/prebuilt.json
  --no-desk           Exclude Monitor desk apps (only allowed with --dry-run)
  --unsigned          Build without signing (only allowed with --dry-run)
  -h, --help          Show this help
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out-dir) OUT_DIR="${2:?missing value for --out-dir}"; KEEP_OUT_DIR=1; shift 2 ;;
    --r2-item) R2_OP_ITEM="${2:?missing value for --r2-item}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --overwrite) OVERWRITE=1; shift ;;
    --write-prebuilt) WRITE_PREBUILT=1; shift ;;
    --no-desk) INCLUDE_DESK=0; shift ;;
    --unsigned) SIGN=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Resolve relative --out-dir against the caller's working directory before cd.
if [ -n "$OUT_DIR" ] && [[ "$OUT_DIR" != /* ]]; then
  OUT_DIR="${CALLER_PWD}/${OUT_DIR}"
fi

cd "$REPO_ROOT"

if [ "$SIGN" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  echo "Refusing to publish unsigned plugins (pass --dry-run to test unsigned locally)." >&2
  exit 1
fi
if [ "$INCLUDE_DESK" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
  echo "Refusing to publish with --no-desk: shared plugins/index.json must retain Monitor desk apps (use --dry-run to test locally)." >&2
  exit 1
fi

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required command: $1" >&2; exit 1; }
}

require_cmd python3
if [ "$SIGN" -eq 1 ]; then
  require_cmd openssl
fi
if [ "$DRY_RUN" -eq 0 ]; then
  if ! command -v rclone >/dev/null 2>&1 && ! command -v aws >/dev/null 2>&1; then
    echo "Missing uploader for Cloudflare R2: install rclone or aws CLI." >&2
    exit 1
  fi
fi

# Run preflight Git checks BEFORE invoking 1Password or compiling.
if [ "${SBM_RELEASE_IN_OP:-0}" != "1" ] && [ "$DRY_RUN" -eq 0 ]; then
  dirty_paths=(
    LICENSE
    plugins
    crates/sbm_plugin_sdk
    crates/sbm_app_runtime/wit
    crates/sbm_app_runtime/wit-monitor
    crates/sbm_app_runtime/src/sign.rs
    crates/sbm_ffi/rust-toolchain.toml
    scripts/plugin-dev.py
  )
  if [ "$INCLUDE_DESK" -eq 1 ]; then
    dirty_paths+=(
      monitor/apps
      crates/sbm_parser
      monitor/wit
      monitor/wit-monitor
      monitor/sdk/serverbox-desk
      monitor/frontend/package.json
      monitor/frontend/package-lock.json
      monitor/frontend/vite.app.config.ts
      monitor/frontend/tsconfig.json
      monitor/frontend/svelte.config.js
      monitor/frontend/src/desk/lk
    )
  fi
  if [ -n "$(git status --porcelain -- "${dirty_paths[@]}")" ]; then
    echo "Uncommitted changes under ${dirty_paths[*]}; commit before publishing." >&2
    exit 1
  fi
  if [ -z "$(git branch -r --contains HEAD)" ]; then
    echo "Current HEAD ($(git rev-parse --short HEAD)) is not pushed to any remote branch." >&2
    exit 1
  fi
fi

# Determine whether 1Password (`op run`) is needed for signing key and/or R2 creds.
# All 1Password references are resolved in a single `op run` invocation so
# biometric/CLI approval is requested at most once.
NEED_OP=0
OP_ENV_ARGS=()

if [ "$SIGN" -eq 1 ] && [ "$WRITE_PREBUILT" -eq 0 ] && [ -z "${SBM_APP_SIGNING_KEY:-}" ]; then
  NEED_OP=1
  OP_ENV_ARGS+=("SBM_APP_SIGNING_KEY=op://${OP_VAULT}/${OP_SIGNING_ITEM}/password")
fi

if [ "$DRY_RUN" -eq 0 ]; then
  if [ -z "${R2_ACCOUNT_ID:-}" ]; then
    NEED_OP=1
    OP_ENV_ARGS+=("R2_ACCOUNT_ID=op://${OP_VAULT}/${R2_OP_ITEM}/account_id")
  fi
  if [ -z "${R2_BUCKET:-}" ]; then
    NEED_OP=1
    OP_ENV_ARGS+=("R2_BUCKET=op://${OP_VAULT}/${R2_OP_ITEM}/bucket")
  fi
  if [ -z "${R2_ACCESS_KEY_ID:-}" ]; then
    NEED_OP=1
    OP_ENV_ARGS+=("R2_ACCESS_KEY_ID=op://${OP_VAULT}/${R2_OP_ITEM}/username")
  fi
  if [ -z "${R2_SECRET_ACCESS_KEY:-}" ]; then
    NEED_OP=1
    OP_ENV_ARGS+=("R2_SECRET_ACCESS_KEY=op://${OP_VAULT}/${R2_OP_ITEM}/credential")
  fi
fi

if [ "$NEED_OP" -eq 1 ]; then
  if [ "${SBM_RELEASE_IN_OP:-0}" = "1" ]; then
    echo "1Password did not populate required credentials." >&2
    exit 1
  fi
  require_cmd op
  # Re-export already-populated credentials and 1Password auth vars via env
  # (never argv) so `op run` can authenticate and the re-execed process keeps
  # pre-supplied values alongside values resolved by `op run`.
  OP_UNSET_ARGS=(-u OP_SERVICE_ACCOUNT_TOKEN)
  for cred_var in OP_SERVICE_ACCOUNT_TOKEN SBM_APP_SIGNING_KEY R2_ACCOUNT_ID R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY; do
    if [ -n "${!cred_var:-}" ]; then
      export "$cred_var"
    fi
  done
  for _op_sess in $(compgen -v OP_SESSION_ || true); do
    OP_UNSET_ARGS+=(-u "$_op_sess")
    if [ -n "${!_op_sess:-}" ]; then
      export "$_op_sess"
    fi
  done
  unset _op_sess
  # Re-exec this script once under `op run` from the caller's original directory
  # so relative --out-dir resolves identically and secrets never touch disk/argv.
  # Strip OP_* auth tokens immediately after `op run` resolves the references.
  cd "$CALLER_PWD"
  exec env SBM_RELEASE_IN_OP=1 "${OP_ENV_ARGS[@]}" op run -- env "${OP_UNSET_ARGS[@]}" -- "$BASH" "$SCRIPT_PATH" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
fi

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "$REPO_ROOT/.release-plugins.XXXXXX")"
  trap 'rm -rf "$OUT_DIR"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
else
  OUT_DIR="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$OUT_DIR")"
  case "$OUT_DIR" in
    "$REPO_ROOT"|"$REPO_ROOT"/*) ;;
    *)
      echo "--out-dir ($OUT_DIR) must reside inside repository root ($REPO_ROOT) for --docker builds." >&2
      exit 1
      ;;
  esac
  mkdir -p "$OUT_DIR"
fi

require_cmd docker
RUST_TOOLCHAIN="$(sed -n -E 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
  crates/sbm_ffi/rust-toolchain.toml)"
[ -n "$RUST_TOOLCHAIN" ] || { echo "Could not read pinned Rust toolchain" >&2; exit 1; }

shopt -s nullglob

build_args=(--docker --out-dir "$OUT_DIR" --toolchain "$RUST_TOOLCHAIN")
if [ "$INCLUDE_DESK" -eq 0 ]; then
  build_args+=(--no-desk)
fi
if [ "$WRITE_PREBUILT" -eq 1 ]; then
  build_args+=(--write-prebuilt)
fi
if [ "$SIGN" -eq 1 ] && [ "$WRITE_PREBUILT" -eq 0 ]; then
  build_args+=(--sign)
  # Pass signing key ONLY to plugin-dev.py (which strips it before invoking cargo).
  SBM_APP_SIGNING_KEY="$SBM_APP_SIGNING_KEY" \
    python3 "$REPO_ROOT/scripts/plugin-dev.py" build-store "${build_args[@]}"
  unset SBM_APP_SIGNING_KEY
elif [ "$SIGN" -eq 1 ]; then
  build_args+=(--sign)
  # --write-prebuilt reuses verified committed SIGNATUREs and never signs fresh packages.
  unset SBM_APP_SIGNING_KEY
  python3 "$REPO_ROOT/scripts/plugin-dev.py" build-store "${build_args[@]}"
else
  python3 "$REPO_ROOT/scripts/plugin-dev.py" build-store "${build_args[@]}"
fi

if command -v b3sum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && b3sum -c BLAKE3SUMS)
else
  python3 "$REPO_ROOT/scripts/plugin-dev.py" verify-sums "$OUT_DIR/BLAKE3SUMS"
fi

pkgs=("$OUT_DIR"/*.fsba)
if [ "${#pkgs[@]}" -eq 0 ]; then
  echo "No .fsba packages produced in $OUT_DIR" >&2
  exit 1
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "[dry-run] Built and verified ${#pkgs[@]} plugins in $OUT_DIR"
  if [ "$KEEP_OUT_DIR" -eq 1 ]; then
    echo "Artifacts kept in: $OUT_DIR"
  fi
  exit 0
fi

endpoint="https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com"
pkg_cache_control="public, max-age=31536000, immutable"
if [ "$OVERWRITE" -eq 1 ]; then
  pkg_cache_control="public, max-age=300"
fi
icon_mime() {
  case "${1##*.}" in
    png) echo "image/png" ;;
    webp) echo "image/webp" ;;
    jpg|jpeg) echo "image/jpeg" ;;
    gif) echo "image/gif" ;;
    svg) echo "image/svg+xml" ;;
    *) echo "application/octet-stream" ;;
  esac
}
icons=()
if [ -d "$OUT_DIR/icons" ]; then
  icons=("$OUT_DIR"/icons/*)
fi
if command -v rclone >/dev/null 2>&1; then
  (
    export RCLONE_CONFIG_R2_TYPE=s3
    export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
    export RCLONE_CONFIG_R2_REGION=auto
    export RCLONE_CONFIG_R2_ENDPOINT="$endpoint"
    export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
    export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
    export RCLONE_CONFIG_R2_ACL=private
    for pkg in "${pkgs[@]}"; do
      name="$(basename "$pkg")"
      rclone copyto "$pkg" "r2:${R2_BUCKET}/plugins/${name}" \
        --config /dev/null \
        --s3-no-check-bucket \
        --header-upload "Content-Type: application/gzip" \
        --header-upload "Cache-Control: ${pkg_cache_control}"
    done
    if [ "${#icons[@]}" -gt 0 ]; then
      for icon in "${icons[@]}"; do
        [ -f "$icon" ] || continue
        iname="$(basename "$icon")"
        rclone copyto "$icon" "r2:${R2_BUCKET}/plugins/icons/${iname}" \
          --config /dev/null \
          --s3-no-check-bucket \
          --header-upload "Content-Type: $(icon_mime "$iname")" \
          --header-upload "Cache-Control: ${pkg_cache_control}"
      done
    fi
    rclone copyto "$OUT_DIR/BLAKE3SUMS" "r2:${R2_BUCKET}/plugins/BLAKE3SUMS" \
      --config /dev/null \
      --s3-no-check-bucket \
      --header-upload "Content-Type: text/plain; charset=utf-8" \
      --header-upload "Cache-Control: public, max-age=300"
    rclone copyto "$OUT_DIR/index.json" "r2:${R2_BUCKET}/plugins/index.json" \
      --config /dev/null \
      --s3-no-check-bucket \
      --header-upload "Content-Type: application/json; charset=utf-8" \
      --header-upload "Cache-Control: public, max-age=300"
  )
else
  (
    unset AWS_SESSION_TOKEN AWS_SECURITY_TOKEN AWS_PROFILE
    export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
    export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
    export AWS_DEFAULT_REGION=auto
    export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
    export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
    for pkg in "${pkgs[@]}"; do
      name="$(basename "$pkg")"
      aws s3 cp "$pkg" "s3://${R2_BUCKET}/plugins/${name}" \
        --endpoint-url "$endpoint" \
        --content-type "application/gzip" \
        --cache-control "$pkg_cache_control"
    done
    if [ "${#icons[@]}" -gt 0 ]; then
      for icon in "${icons[@]}"; do
        [ -f "$icon" ] || continue
        iname="$(basename "$icon")"
        aws s3 cp "$icon" "s3://${R2_BUCKET}/plugins/icons/${iname}" \
          --endpoint-url "$endpoint" \
          --content-type "$(icon_mime "$iname")" \
          --cache-control "$pkg_cache_control"
      done
    fi
    aws s3 cp "$OUT_DIR/BLAKE3SUMS" "s3://${R2_BUCKET}/plugins/BLAKE3SUMS" \
      --endpoint-url "$endpoint" \
      --content-type "text/plain; charset=utf-8" \
      --cache-control "public, max-age=300"
    aws s3 cp "$OUT_DIR/index.json" "s3://${R2_BUCKET}/plugins/index.json" \
      --endpoint-url "$endpoint" \
      --content-type "application/json; charset=utf-8" \
      --cache-control "public, max-age=300"
  )
fi
unset R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY
echo "[r2] Published ${#pkgs[@]} plugins + index.json to ${R2_BUCKET}/plugins/"
if [ "$OVERWRITE" -eq 1 ]; then
  echo "[r2] Warning: --overwrite was used; purge previously cached immutable .fsba URLs on the CDN edge if replacing an existing version." >&2
fi

if [ "$KEEP_OUT_DIR" -eq 1 ]; then
  echo "Artifacts kept in: $OUT_DIR"
fi
