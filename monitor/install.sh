#!/bin/sh
# (Un)Install script for ServerBox Monitor
# Release source: this monorepo's GitHub Releases (tag `monitor-v*`), asset
# server-box-monitor_v<ver>_linux_<arch>.tar.gz, containing the server_box_monitor
# binary + frontend/dist + migrations + plugins + example config.
#
# The agent runs as an ordinary account by default. That matters beyond
# tidiness: whoever signs in to the agent may do what the account it runs as
# may do — a shell, its files — and as root that is the whole machine. Pass
# --system for the old root-owned service.
#
# systemd and OpenRC both, because the second is what Alpine has and the binary
# is a static musl build that runs there perfectly well. They arrive at the
# same place by different means: a `systemctl --user` service, or a script in
# /etc/init.d with `command_user` set. What differs is who may install one —
# see the branch below, which is the only place the two really diverge.
set -u

REPO="lollipopkit/ServerBox"
SERVICE="server_box_monitor.service"
RC_SERVICE="server-box-monitor"
TMP_DIR=""
TEMP_SCRIPT=""
STAGE_DIR=""
# TODO(migration residue; remove once no legacy users remain): bare binary location of legacy installs
LEGACY_BIN="/usr/local/bin/server_box_monitor"
INSTALL_URL="https://raw.githubusercontent.com/$REPO/main/monitor/install.sh"

# How to spell "run this again" back at the user. The documented install pipes
# this file into sh, and there $0 is `sh` — so a message built from it reads
# "sudo sh install", which is not a command that does anything. A file at $0 is
# the only case where $0 is that command.
if [ -z "${SBM_INVOKED_BY_AGENT:-}" ] && [ -f "$0" ]; then
    case "$0" in
        /tmp/*|/var/tmp/*|"${TMPDIR:-/tmp}"/*)
            SELF="curl -fsSL $INSTALL_URL | sh -s --"
            SELF_ROOT="curl -fsSL $INSTALL_URL | sudo sh -s --"
            ;;
        *)
            SELF="$0"
            SELF_ROOT="sudo $0"
            ;;
    esac
else
    SELF="curl -fsSL $INSTALL_URL | sh -s --"
    SELF_ROOT="curl -fsSL $INSTALL_URL | sudo sh -s --"
fi

MODE="user"
# Set by --user or --system. Without either, `upgrade` upgrades the form
# that is installed rather than assuming the default.
MODE_GIVEN=""
CMD=""
USAGE="Usage: $SELF [install|uninstall|upgrade] [--user|--system]"
while [ $# -gt 0 ]; do
    case "$1" in
        --system) MODE="system"; MODE_GIVEN=1 ;;
        --user) MODE="user"; MODE_GIVEN=1 ;;
        install|uninstall|upgrade) CMD="$1" ;;
        *)
            echo "Unknown argument: $1"
            echo "$USAGE"
            exit 1
            ;;
    esac
    shift
done

# Which init system will be asked to keep the agent running.
#
# `/run/systemd/system` rather than the presence of `systemctl`: a container
# image can carry the binary while something else is pid 1, and there the
# commands below fail in ways that read as a broken install.
detect_init() {
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        INIT="systemd"
    elif command -v rc-update >/dev/null 2>&1 &&
         command -v rc-service >/dev/null 2>&1 &&
         command -v openrc-run >/dev/null 2>&1; then
        INIT="openrc"
    else
        echo "No supported init system found."
        echo
        echo "  Looked for systemd (/run/systemd/system) and OpenRC"
        echo "  (rc-update, rc-service, openrc-run)."
        echo
        echo "  The agent itself is a static binary and runs anywhere; what"
        echo "  this script cannot do is arrange for it to be started. Run it"
        echo "  by hand with: server_box_monitor serve"
        exit 1
    fi
}

detect_init

# Where the service and its files go, and who may put them there.
#
# A function rather than the top level, because it refuses: asking for the
# usage text is not a reason to need root, and the OpenRC branch below needs
# it even for the default mode.
resolve_target() {
if [ "$INIT" = "systemd" ]; then
    if [ "$MODE" = "system" ] && [ -e /etc/NIXOS ]; then
        # /etc/systemd/system is a read-only symlink into the store here, so a
        # system service cannot be installed imperatively by anyone, root
        # included. Said before the attempt rather than after: the failure is
        # otherwise a bare "Read-only file system" from the unit write, which
        # reads as a broken installer rather than as the wrong tool.
        echo "NixOS keeps /etc/systemd/system in the read-only store, so a"
        echo "system service cannot be installed this way."
        echo
        echo "  Use the module in monitor/nix/module.nix instead:"
        echo "    imports = [ /path/to/monitor/nix/module.nix ];"
        echo "    services.server-box-monitor.enable = true;"
        echo
        echo "  Or drop --system: the user service works here unchanged."
        exit 1
    fi
    if [ "$MODE" = "system" ]; then
        APP_DIR="/opt/server-box-monitor"
        UNIT="/etc/systemd/system/$SERVICE"
        SYSTEMCTL="systemctl"
        RUN_USER="root"
        if [ "$(id -u)" -ne 0 ]; then
            echo "--system needs root; re-run with sudo."
            exit 1
        fi
    else
        APP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/server-box-monitor"
        UNIT="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$SERVICE"
        SYSTEMCTL="systemctl --user"
        RUN_USER="$(id -un)"
        # An installed agent is where its unit says. XDG_DATA_HOME may be set
        # in a login shell alone, and the panel's update runs without one:
        # looked for in the default place, the agent was not found and a second
        # one was installed there, with an empty database.
        if [ -f "$UNIT" ]; then
            installed_dir=$(sed -n 's/^WorkingDirectory=//p' "$UNIT" | head -n 1 | tr -d '\r')
            case "$installed_dir" in
                \"*\") installed_dir=${installed_dir#\"}; installed_dir=${installed_dir%\"} ;;
            esac
            [ -n "$installed_dir" ] && APP_DIR="$installed_dir"
        fi
        if [ "$(id -u)" -eq 0 ]; then
            # Silently installing a root service under `sudo` is how the agent
            # ends up owning the machine; make the choice explicit instead.
            echo "Running as root installs a user service for root, which is"
            echo "probably not what you want."
            echo
            echo "  Drop sudo to install for your own account, or pass --system"
            echo "  to deliberately install the system-wide, root-owned service."
            exit 1
        fi
    fi
else
    # OpenRC has no per-user services: every script lives in /etc/init.d and is
    # started by root. What it does have is `command_user`, so the account the
    # agent runs as is still a choice — which is the part that matters, since
    # `remote_access.full_access` turns a panel login into a shell as whoever
    # that is.
    #
    # So the two modes mean the same thing they mean under systemd, and only
    # the privilege needed to *install* them differs: here both need root,
    # which is the opposite of the rule above and is why it is spelled out.
    UNIT="/etc/init.d/$RC_SERVICE"
    if [ "$(id -u)" -ne 0 ]; then
        echo "OpenRC service scripts live in /etc/init.d, so installing one"
        echo "needs root — including the default, which runs the agent as an"
        echo "ordinary account rather than as root."
        echo
        echo "  Re-run with sudo (or doas) from your own account."
        exit 1
    fi
    if [ "$MODE" = "system" ]; then
        APP_DIR="/opt/server-box-monitor"
        RUN_USER="root"
    else
        # Whoever reached root from their own account. Running the script as
        # root outright leaves nothing to infer, and guessing here would pick
        # the account the agent runs as — not a thing to guess.
        RUN_USER="${SUDO_USER:-${DOAS_USER:-}}"
        # An installed agent keeps the account its script names: an upgrade
        # by another admin, or by root outright, does not move it.
        if [ "$CMD" != "install" ] && [ -f "$UNIT" ]; then
            installed_user=$(sed -n 's/^command_user="\(.*\)"$/\1/p' "$UNIT")
            [ -n "$installed_user" ] && RUN_USER="$installed_user"
        fi
        if [ -z "$RUN_USER" ]; then
            echo "Cannot tell which account the agent should run as."
            echo
            echo "  Re-run as '$SELF_ROOT $CMD' from that account, or pass"
            echo "  --system to deliberately run the agent as root."
            exit 1
        fi
        # It is expanded by `eval` below: an account name and nothing else.
        case "$RUN_USER" in
            *[!A-Za-z0-9._-]* | -*)
                echo "Not an account name: $RUN_USER"
                exit 1
                ;;
        esac
        RUN_HOME=$(eval echo "~$RUN_USER")
        APP_DIR="$RUN_HOME/.local/share/server-box-monitor"
    fi
fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64) arch=amd64 ;;
        aarch64) arch=arm64 ;;
        *)
            echo "Unsupported arch: $(uname -m)"
            exit 1
            ;;
    esac
}

# The tag to install into $tag, and why none was found into $why.
#
# Only monitor-v* tags; isolated from the app's v1.0.x releases. Not
# /releases/latest, which is a single release for the whole repository and is
# the app's — the agent is versioned separately and the workflow deliberately
# does not claim that slot.
#
# The listing is newest-first, so the first monitor tag on it is the current
# one. But it lists *every* release, and the app publishes far more often than
# the agent: enough app releases between two monitor ones and the monitor
# release falls off the first page, which reads as "no release exists" rather
# than as "look further". So walk pages until one turns up.
#
# The API is unauthenticated: 60 requests an hour per address, 403 after. The
# limit, a shared address and a network that cannot reach it all fail the same
# way here, and reporting any of them as "no such release" sends people looking
# for a release that is published — so the reason is kept and printed. The
# feed is the second source: github.com serves it, it carries the newest
# releases under the same tags and it is not limited, but it holds only the
# last ten, fewer than one page of the API, so it is the fallback.
resolve_tag() {
    tag=""
    why=""
    page=1
    while [ "$page" -le 10 ]; do
        # Bounded: an address that drops the packets instead of refusing them
        # leaves curl waiting, and an installer that hangs on its first request
        # is no better than one that lies about why it failed.
        code=$(curl -s --connect-timeout 10 --max-time 30 \
            -o "$TMP_DIR/releases.json" -w '%{http_code}' \
            "https://api.github.com/repos/${REPO}/releases?per_page=100&page=${page}")
        if [ "$code" != "200" ]; then
            case "$code" in
                000) why="api.github.com could not be reached." ;;
                403|429) why="The GitHub API refused: hourly request limit for this address." ;;
                *) why="The GitHub API answered HTTP ${code}." ;;
            esac
            break
        fi
        tag=$(grep -o '"tag_name": *"monitor-v[^"]*"' "$TMP_DIR/releases.json" \
            | head -n 1 | cut -d '"' -f 4)
        if [ -n "$tag" ]; then
            return
        fi
        # A short page is the last one, so there is nothing further to walk.
        count=$(grep -c '"tag_name":' "$TMP_DIR/releases.json")
        if [ "$count" -lt 100 ]; then
            break
        fi
        page=$((page + 1))
    done

    feed=$(curl -fsSL --connect-timeout 10 --max-time 30 \
        "https://github.com/${REPO}/releases.atom" 2>/dev/null)
    tag=$(printf '%s' "$feed" \
        | grep -o 'releases/tag/monitor-v[^"]*' | head -n 1 | sed 's|releases/tag/||')
    if [ -n "$tag" ]; then
        return
    fi
    if [ -n "$why" ]; then
        why="$why Its release feed lists no monitor release either (it holds the last ten releases; an older one is not in it)."
    else
        why="No monitor-v* release is published."
    fi
}

download() {
    # A package already on the machine, instead of one fetched from GitHub:
    # either the unpacked `server-box-monitor/` directory or the tarball. For
    # a server that cannot reach GitHub, and for exercising everything below
    # this line without a release to point at.
    if [ -n "${SBM_INSTALL_PKG:-}" ]; then
        cleanup
        ensure_tmp_dir
        if [ -d "$SBM_INSTALL_PKG" ]; then
            cp -R "$SBM_INSTALL_PKG" "$TMP_DIR/server-box-monitor" || refuse "Copying the package failed."
        elif [ -f "$SBM_INSTALL_PKG" ]; then
            tar -xzf "$SBM_INSTALL_PKG" -C "$TMP_DIR" || refuse "Unpacking the package failed."
        else
            echo "SBM_INSTALL_PKG is neither a directory nor a file: $SBM_INSTALL_PKG"
            exit 1
        fi
        if [ ! -f "$TMP_DIR/server-box-monitor/server_box_monitor" ]; then
            echo "Unexpected package layout in $SBM_INSTALL_PKG"
            exit 1
        fi
        echo "Installing from $SBM_INSTALL_PKG"
        return
    fi

    detect_arch

    if ! command -v curl >/dev/null 2>&1; then
        echo "Please install curl"
        exit 1
    fi

    cleanup
    ensure_tmp_dir
    resolve_tag
    if [ -z "$tag" ]; then
        echo "Failed to find a monitor-v* release of ${REPO}."
        echo "  $why"
        exit 1
    fi
    ver=${tag#monitor-v}
    asset="server-box-monitor_v${ver}_linux_${arch}.tar.gz"
    base_url="https://github.com/${REPO}/releases/download/${tag}"
    url="$base_url/$asset"

    echo "Downloading $url"
    if ! curl -fsSL "$url" -o "$TMP_DIR/pkg.tar.gz"; then
        echo "Download failed"
        exit 1
    fi

    if ! command -v sha256sum >/dev/null 2>&1; then
        echo "Please install sha256sum (usually provided by coreutils)"
        exit 1
    fi
    if ! curl -fsSL "$base_url/SHA256SUMS" -o "$TMP_DIR/SHA256SUMS"; then
        echo "Checksum download failed"
        exit 1
    fi
    expected=$(awk -v asset="$asset" '$2 == asset || $2 == "*" asset { print $1; exit }' "$TMP_DIR/SHA256SUMS")
    if [ -z "$expected" ]; then
        echo "No checksum published for $asset"
        exit 1
    fi
    if ! printf '%s  %s\n' "$expected" "$TMP_DIR/pkg.tar.gz" | sha256sum -c -; then
        echo "Package checksum verification failed"
        exit 1
    fi

    tar -xzf "$TMP_DIR/pkg.tar.gz" -C "$TMP_DIR" || refuse "Unpacking the package failed."
    if [ ! -f "$TMP_DIR/server-box-monitor/server_box_monitor" ]; then
        echo "Unexpected package layout"
        exit 1
    fi
}

ensure_tmp_dir() {
    if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
        return
    fi
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/server-box-monitor-install.XXXXXX") || exit 1
}

needs_drop_priv() {
    [ "$(id -u)" -eq 0 ] && [ "${RUN_USER:-root}" != "root" ]
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# Runs a POSIX shell command as $RUN_USER when this script is root for an
# ordinary account (OpenRC --user), so root never creates, modifies, or deletes
# paths inside a directory controlled by an unprivileged user.
run_as_owner_cmd() {
    if needs_drop_priv; then
        su -s /bin/sh "$RUN_USER" -c "$1"
    else
        sh -c "$1"
    fi
}

cleanup() {
    if [ -n "$STAGE_DIR" ]; then
        run_as_owner_cmd "rm -rf $(sh_quote "$STAGE_DIR")" 2>/dev/null || true
        STAGE_DIR=""
    fi
    if [ -n "$TMP_DIR" ]; then
        rm -rf "$TMP_DIR"
        TMP_DIR=""
    fi
    if [ -n "$TEMP_SCRIPT" ]; then
        rm -f "$TEMP_SCRIPT"
        TEMP_SCRIPT=""
    fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Ends the script before anything installed was touched.
refuse() {
    echo "$1"
    echo "Nothing was changed."
    if [ -n "${APP_DIR:-}" ]; then
        run_as_owner_cmd "rm -rf $(sh_quote "$APP_DIR/.new")" 2>/dev/null || true
        STAGE_DIR=""
    fi
    exit 1
}

# Overwrite program files, keep .env and the database.
#
# All of them are copied beside their targets first, and the new binary is run
# once: a full disk or a package for another machine must leave the agent that
# is there. Each is then renamed over the old one, so the running agent keeps
# its own until the restart: copying onto a running binary fails ("Text file
# busy"), and stopping the agent first would end an upgrade run from a terminal
# the agent itself opened, before anything started it again.
#
# Under OpenRC --user (root running on behalf of an ordinary account), the
# entire staging, verification, .env generation, and swap runs as $RUN_USER so
# root never touches symlinks or files inside an unprivileged user's directory.
install_files() {
    pkg="$TMP_DIR/server-box-monitor"
    STAGE_DIR="$APP_DIR/.new"

    if needs_drop_priv; then
        # Let $RUN_USER read (never write) the extracted release files.
        chmod 755 "$TMP_DIR" || refuse "Preparing temporary directory failed."
        chmod -R a+rX "$pkg" || refuse "Preparing package permissions failed."
    fi

    {
        printf 'APP_DIR=%s\nPKG=%s\nINIT=%s\n' \
            "$(sh_quote "$APP_DIR")" \
            "$(sh_quote "$pkg")" \
            "$(sh_quote "$INIT")"
        cat <<'SBM_STAGE_EOF'
set -u
new="$APP_DIR/.new"
refuse_inner() {
    echo "$1"
    echo "Nothing was changed."
    rm -rf "$new"
    exit 1
}

mkdir -p "$APP_DIR" && rm -rf "$new" || refuse_inner "$APP_DIR cannot be written."
if ! cp -R "$PKG" "$new" || ! chmod 755 "$new" "$new/server_box_monitor"; then
    refuse_inner "Copying the new version to $APP_DIR failed. Is the disk full?"
fi

for req in server_box_monitor config.example.toml .env.example; do
    if [ ! -f "$new/$req" ]; then
        refuse_inner "Package is missing required file: $req"
    fi
done

ver_err=$("$new/server_box_monitor" --version 2>&1 >/dev/null)
if [ $? -ne 0 ]; then
    if [ -n "$ver_err" ]; then
        printf '%s\n' "$ver_err" | tail -n 5 >&2
    fi
    refuse_inner "The new version does not run on this machine."
fi

if [ ! -f "$APP_DIR/.env" ]; then
    # Generate a random JWT_SECRET to avoid deploying a weak default; expand
    # with shell builtins only so the secret never appears in child argv.
    secret=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
    [ ${#secret} -eq 64 ] || refuse_inner "No random secret could be made."
    if ! (
        umask 077
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                JWT_SECRET=*) printf 'JWT_SECRET=%s\n' "$secret" ;;
                *) printf '%s\n' "$line" ;;
            esac
        done < "$new/.env.example" > "$new/.env"
    ) || ! mv "$new/.env" "$APP_DIR/.env"; then
        refuse_inner "Writing $APP_DIR/.env failed. Is the disk full?"
    fi
fi

for dir in frontend migrations plugins; do
    [ -d "$new/$dir" ] || continue
    rm -rf "$APP_DIR/.$dir.old"
    had_old=0
    if [ -e "$APP_DIR/$dir" ] || [ -L "$APP_DIR/$dir" ]; then
        had_old=1
        mv "$APP_DIR/$dir" "$APP_DIR/.$dir.old" || exit 1
    fi
    if ! mv "$new/$dir" "$APP_DIR/$dir"; then
        [ "$had_old" -eq 1 ] && mv "$APP_DIR/.$dir.old" "$APP_DIR/$dir" 2>/dev/null
        exit 1
    fi
    rm -rf "$APP_DIR/.$dir.old"
done

for file in server_box_monitor config.example.toml .env.example; do
    mv -f "$new/$file" "$APP_DIR/$file" || exit 1
done
rm -rf "$new"

# OpenRC has no journal, so the agent's own log is the only record there
# is; the run user has to be able to write it.
if [ "$INIT" = "openrc" ]; then
    mkdir -p "$APP_DIR/log" || exit 1
fi
SBM_STAGE_EOF
    } | if needs_drop_priv; then
        su -s /bin/sh "$RUN_USER" -c 'sh'
    else
        sh
    fi || exit 1

    STAGE_DIR=""

    # Clean up the bare binary of legacy installs
    if [ "$MODE" = "system" ] && [ -f "$LEGACY_BIN" ]; then
        echo "Removing legacy binary $LEGACY_BIN"
        rm -f "$LEGACY_BIN"
    fi

    cleanup
}

# The six things this script asks of an init system, and nothing more.
svc_enable() {
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL enable "$SERVICE"
    else
        rc-update add "$RC_SERVICE" default
    fi
}

svc_disable() {
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL disable "$SERVICE" 2>/dev/null
    else
        rc-update del "$RC_SERVICE" default 2>/dev/null
    fi
}

svc_restart() {
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL restart "$SERVICE"
    else
        rc-service "$RC_SERVICE" restart
    fi
}

# Whether the agent is still up a moment after it was started. A service manager
# answers for having started it, also when it ended at once; it is tried again
# only after 3 seconds (`RestartSec`, `respawn_delay`).
svc_stayed_up() {
    sleep 2
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL is-active --quiet "$SERVICE"
    else
        rc-service "$RC_SERVICE" status >/dev/null 2>&1 || return 1
        # `supervise-daemon` stays alive during `respawn_delay=3` even when the
        # agent exited at once; verify the supervised child process is alive too.
        if [ -r "/run/supervise-${RC_SERVICE}.pid" ]; then
            sup_pid=$(cat "/run/supervise-${RC_SERVICE}.pid" 2>/dev/null)
            if [ -n "$sup_pid" ] && command -v pgrep >/dev/null 2>&1; then
                pgrep -P "$sup_pid" >/dev/null 2>&1 || return 1
            fi
        fi
        return 0
    fi
}

require_up() {
    svc_stayed_up && return
    echo "The agent was started and ended again. What it said:"
    if [ "$INIT" = "openrc" ]; then
        echo "  $APP_DIR/log/agent.err"
    elif [ "$MODE" = "user" ]; then
        echo "  journalctl --user -u $SERVICE"
    else
        echo "  journalctl -u $SERVICE"
    fi
    exit 1
}

svc_stop() {
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL stop "$SERVICE" 2>/dev/null
    else
        rc-service "$RC_SERVICE" stop 2>/dev/null
    fi
}

svc_reload() {
    # OpenRC reads /etc/init.d on each command, so there is nothing to tell.
    [ "$INIT" = "systemd" ] && $SYSTEMCTL daemon-reload
    return 0
}

svc_status() {
    if [ "$INIT" = "systemd" ]; then
        $SYSTEMCTL --no-pager status "$SERVICE"
    else
        rc-service "$RC_SERVICE" status
    fi
}

write_openrc_script() {
    {
        echo "#!/sbin/openrc-run"
        echo
        echo "name=\"ServerBox Monitor\""
        echo "description=\"ServerBox Monitor agent\""
        echo
        echo "command=\"$APP_DIR/server_box_monitor\""
        echo "command_args=\"serve\""
        # The account only. `user:group` here would assume a group of the same
        # name exists, which is a Debian-ism rather than a rule — left off,
        # OpenRC uses the account's own primary group.
        echo "command_user=\"$RUN_USER\""
        echo "directory=\"$APP_DIR\""
        # The equivalent of systemd's Restart=always. Without a supervisor
        # OpenRC starts the agent once and never looks again.
        echo "supervisor=\"supervise-daemon\""
        echo "respawn_delay=3"
        # There is no journal to fall back on, so an agent that logs nowhere
        # logs nothing at all — including the remote-access summary and its
        # security warnings. Inside APP_DIR because the run user owns that and
        # may not own /var/log.
        echo "output_log=\"$APP_DIR/log/agent.log\""
        echo "error_log=\"$APP_DIR/log/agent.err\""
        echo
        # Same reason as the systemd unit's Environment=: the default filter
        # is ERROR only.
        echo "export RUST_LOG=info"
        echo
        echo "depend() {"
        echo "    need net"
        echo "}"
    } > "$UNIT"
    chmod 755 "$UNIT"

    run_as_owner_cmd "mkdir -p $(sh_quote "$APP_DIR/log")" || exit 1
}

install_service() {
    if [ "$INIT" = "openrc" ]; then
        write_openrc_script
        svc_enable || { echo "Enable service failed"; exit 1; }
        svc_restart || { echo "Start service failed"; exit 1; }
        require_up
        svc_status
        return
    fi

    mkdir -p "$(dirname "$UNIT")"
    {
        echo "[Unit]"
        echo "Description=ServerBox Monitor"
        echo "After=network.target"
        echo
        echo "[Service]"
        echo "Type=simple"
        echo "WorkingDirectory=$APP_DIR"
        echo "ExecStart=$APP_DIR/server_box_monitor serve"
        # Without this the default filter is ERROR only, so nothing the agent
        # reports about itself at startup reaches the journal — including the
        # remote-access summary and its security warnings. docker-compose.yaml
        # already defaults to info.
        echo "Environment=RUST_LOG=info"
        # The agent collects by running ordinary tools — `sh` first, then
        # whatever the command manifest asks for: cat, df, uptime, lsblk.
        # A unit that sets no PATH gets systemd's compiled-in one, and that is
        # a per-distribution value: on most it is the FHS list below and this
        # line changes nothing, but NixOS builds systemd with its own store
        # path instead, so the service saw *only* systemd's own bin directory.
        # `sh` was then not on PATH at all and every cycle failed with
        # "Status script error: No such file or directory (os error 2)" —
        # measured on NixOS 25.11, where /bin/sh exists but /bin does not.
        #
        # The NixOS entry first and the rest unchanged: a directory that does
        # not exist costs nothing to have on PATH.
        echo "Environment=PATH=/run/current-system/sw/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        if [ "$MODE" = "system" ]; then
            echo "User=root"
        fi
        echo "Restart=always"
        echo "RestartSec=3"
        echo
        echo "[Install]"
        if [ "$MODE" = "system" ]; then
            echo "WantedBy=multi-user.target"
        else
            echo "WantedBy=default.target"
        fi
    } > "$UNIT"

    svc_reload
    svc_enable || { echo "Enable service failed"; exit 1; }
    svc_restart || { echo "Start service failed"; exit 1; }

    if [ "$MODE" = "user" ]; then
        # Without lingering, a user service stops at logout — surprising for
        # something whose whole job is to keep watching the machine.
        if ! loginctl enable-linger "$(id -un)" 2>/dev/null; then
            echo
            echo "Note: could not enable lingering, so the service will stop"
            echo "when you log out. Run this once as root to fix that:"
            echo "  loginctl enable-linger $(id -un)"
        fi
    fi

    require_up
    svc_status
}

installed() {
    [ -f "$APP_DIR/server_box_monitor" ] && [ -f "$UNIT" ]
}

install() {
    if installed; then
        echo "Already installed, use 'upgrade' or 'uninstall'."
        exit 0
    fi

    download
    install_files
    install_service
    echo "Install success ($MODE service). Config: $APP_DIR/.env"
    if [ "$MODE" = "system" ]; then
        echo
        echo "This runs as root: signing in to the agent is a root shell."
    fi
}

upgrade() {
    if ! installed; then
        echo "Not installed. Installing..."
        install
        exit 0
    fi

    download
    install_files
    echo "Restarting the agent. Connections through it (a terminal it opened, the"
    echo "panel, the app) drop now; the agent is back in a few seconds."
    # The restart ends the agent, and with it a terminal the agent opened,
    # which may be the one running this. Its hangup must not cut the restart
    # short: OpenRC's rc-service stops and starts from this process tree
    # (systemd's job runs in the service manager either way).
    trap '' HUP
    svc_restart || { echo "Restart service failed"; exit 1; }
    require_up
    echo "Upgrade success"
}

# For `upgrade` without --user or --system: which form is installed.
#
# The default form, assumed, found nothing on a machine with the other one and
# installed a second agent beside it — and so did one in a container. The
# account's own service first, then the system one; OpenRC has one script for
# both, told apart by where the binary is. With none, nothing is changed.
detect_installed_mode() {
    if [ -z "${HOME:-}" ]; then
        HOME=$(awk -F: -v u="$(id -u)" '$3 == u { print $6; exit }' /etc/passwd 2>/dev/null || true)
        [ -n "$HOME" ] && export HOME
    fi
    if [ "$INIT" = "systemd" ]; then
        if [ "$(id -u)" -ne 0 ] && [ -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$SERVICE" ]; then
            MODE="user"
            return
        fi
        if [ -f "/etc/systemd/system/$SERVICE" ]; then
            MODE="system"
            return
        fi
    elif [ -f "/etc/init.d/$RC_SERVICE" ]; then
        if [ -f /opt/server-box-monitor/server_box_monitor ]; then
            MODE="system"
        else
            MODE="user"
        fi
        return
    fi
    echo "No agent installed by this script was found for $(id -un)."
    echo
    echo "  One in Docker is updated by pulling its image and recreating the"
    echo "  container. To install one here: $SELF install"
    exit 1
}

# Runs this `upgrade` again as root when the installed form needs it (a
# system service, or any OpenRC script), through sudo, which asks on the
# terminal. sudo keeps the invoking account in SUDO_USER, which is who an
# OpenRC agent of the default form runs as.
upgrade_as_root_if_needed() {
    if [ "$INIT" = "systemd" ] && [ "$MODE" = "user" ]; then return; fi
    if [ "$(id -u)" -eq 0 ]; then return; fi
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Upgrading this agent needs root: $SELF_ROOT upgrade --$MODE"
        exit 1
    fi
    if [ -f "$0" ]; then
        exec sudo sh "$0" upgrade "--$MODE"
    fi
    # Piped into sh: there is no file to hand sudo, so fetch one.
    TEMP_SCRIPT=$(mktemp) || exit 1
    curl -fsSL "$INSTALL_URL" -o "$TEMP_SCRIPT" || { echo "Download of $INSTALL_URL failed"; exit 1; }
    sudo sh "$TEMP_SCRIPT" upgrade "--$MODE"
    exit $?
}

uninstall() {
    if [ -f "$UNIT" ]; then
        svc_stop
        svc_disable
        rm -f "$UNIT"
        svc_reload
    fi
    [ "$MODE" = "system" ] && rm -f "$LEGACY_BIN"

    if [ -d "$APP_DIR" ]; then
        # Ask the terminal, not stdin. Piped into sh, stdin *is* this script,
        # so a bare `read` consumes the lines below instead of an answer. With
        # no terminal to ask, keep the directory — the reversible direction.
        # Opening it is the test: /dev/tty is there and readable without a
        # controlling terminal too, and only fails when opened.
        if (: </dev/tty) 2>/dev/null; then
            printf "Remove %s (including database and .env)? [y/N] " "$APP_DIR"
            read -r ans < /dev/tty || ans=""
        else
            ans=""
        fi
        case "$ans" in
            y|Y) run_as_owner_cmd "rm -rf $(sh_quote "$APP_DIR")" ;;
            *) echo "Kept $APP_DIR (remove it by hand to drop the database and .env)" ;;
        esac
    fi
    echo "Uninstall success"
}

case "$CMD" in
    install) resolve_target; install ;;
    uninstall) resolve_target; uninstall ;;
    upgrade)
        if [ -z "$MODE_GIVEN" ]; then
            detect_installed_mode
            upgrade_as_root_if_needed
        fi
        resolve_target
        upgrade
        ;;
    *)
        echo "$USAGE"
        echo
        echo "  --user    (default) the agent runs as an ordinary account"
        echo "  --system  the agent runs as root"
        echo
        echo "Init system detected: $INIT"
        if [ "$INIT" = "systemd" ]; then
            echo "  --user installs a 'systemctl --user' service in \$HOME."
            echo "  Run it as yourself; --system needs sudo."
        else
            echo "  OpenRC has no user services, so both install a script in"
            echo "  /etc/init.d and both need root. --user is still the"
            echo "  default: the script sets command_user to the account you"
            echo "  sudo'd from, so the agent is not root either way."
        fi
        exit 1
        ;;
esac
