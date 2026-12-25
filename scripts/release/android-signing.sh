#!/usr/bin/env bash
# Runs a signing command with the Android release key from 1Password: the
# keystore as the file $SBX_KEYSTORE (removed afterwards), and its passwords
# and alias as SBX_KEYSTORE_PASSWORD, SBX_KEY_PASSWORD and SBX_KEY_ALIAS.
#
#   scripts/release/android-signing.sh sh -c 'apksigner sign ...'
#
# Scope this wrapper strictly to the signing command — never wrap full builds
# (gradle/cargo/go) so third-party build scripts cannot read signing secrets.
# CI signs in with OP_SERVICE_ACCOUNT_TOKEN; elsewhere `op` asks. A build
# signed with the debug key, or not at all, runs without it.

set -euo pipefail
umask 077

[ "$#" -gt 0 ] || { echo "usage: $0 <command> [args...]" >&2; exit 2; }

OP_UNSET_ARGS=(-u OP_SERVICE_ACCOUNT_TOKEN)
for _op_sess in $(compgen -v OP_SESSION_ || true); do
  OP_UNSET_ARGS+=(-u "$_op_sess")
done
unset _op_sess

if [ "${ORG_GRADLE_PROJECT_allowDebugReleaseSigning:-}" = true ] ||
  [ "${ORG_GRADLE_PROJECT_allowUnsignedRelease:-}" = true ]; then
  exec env "${OP_UNSET_ARGS[@]}" -- "$@"
fi

item="op://ServerBox CI/serverbox-android-keystore"
dir="$(mktemp -d)"
cleanup() { rm -rf "$dir"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
chmod 700 "$dir"

op read --no-newline --out-file "$dir/app.key" "$item/keystore" >/dev/null
export SBX_KEYSTORE="$dir/app.key"
export SBX_KEYSTORE_PASSWORD="$item/password"
export SBX_KEY_PASSWORD="$item/keyPassword"
export SBX_KEY_ALIAS="$item/alias"
# No daemon: one would keep the passwords in its environment after signing.
export GRADLE_OPTS="${GRADLE_OPTS:+$GRADLE_OPTS }-Dorg.gradle.daemon=false"
op run -- env "${OP_UNSET_ARGS[@]}" -- "$@"
