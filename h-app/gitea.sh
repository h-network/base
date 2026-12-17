#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 h-network
#
# h-gitea — manage the optional, minimal local Gitea server bundled in base.
#
# Installed to /usr/local/bin/h-gitea. Gitea itself is an add-on that is not in
# the default image: `h-addon install gitea` (GITEA_ENABLED=1 does that on first
# boot). Off by default; enable at container startup with GITEA_ENABLED=1 (via
# h-entrypoint), or control it
# manually with:
#
#   h-gitea start | stop | restart | status | run | logs
#
# Connectivity (ports, networks, HTTP_ADDR/HTTP_PORT/ROOT_URL, optional SSH) is
# intended to be configured by the consuming project's compose file.
set -euo pipefail

# gitea is an add-on (`h-addon install gitea`): on PATH when installed at build
# time or at runtime, else in the runtime add-on dir.
GITEA_BIN="${GITEA_BIN:-$(command -v gitea 2>/dev/null || true)}"
if [ -z "$GITEA_BIN" ] && [ -x "${H_ADDON_DIR:-${HOME}/.addons}/bin/gitea" ]; then
    GITEA_BIN="${H_ADDON_DIR:-${HOME}/.addons}/bin/gitea"
fi
GITEA_WORK_DIR="${GITEA_WORK_DIR:-${HOME}/.local/share/gitea}"
GITEA_CUSTOM="${GITEA_CUSTOM:-/usr/share/h-gitea/custom}"
GITEA_CONFIG="${GITEA_CONFIG:-}"

GITEA_APP_NAME="${GITEA_APP_NAME:-h-network/base}"
GITEA_HTTP_ADDR="${GITEA_HTTP_ADDR:-0.0.0.0}"
GITEA_HTTP_PORT="${GITEA_HTTP_PORT:-3000}"
GITEA_DOMAIN="${GITEA_DOMAIN:-localhost}"
GITEA_ROOT_URL="${GITEA_ROOT_URL:-http://${GITEA_DOMAIN}:${GITEA_HTTP_PORT}/}"
GITEA_SSH_ENABLED="${GITEA_SSH_ENABLED:-0}"
GITEA_SSH_PORT="${GITEA_SSH_PORT:-2222}"
GITEA_LOG_LEVEL="${GITEA_LOG_LEVEL:-Warn}"

# Set GITEA_ADMIN_USER="" to skip seeding a default admin account.
GITEA_ADMIN_USER="${GITEA_ADMIN_USER-admin}"
GITEA_ADMIN_PASSWORD="${GITEA_ADMIN_PASSWORD-h-network-local}"
GITEA_ADMIN_EMAIL="${GITEA_ADMIN_EMAIL-admin@local.dev}"

PID_FILE="${GITEA_WORK_DIR}/gitea.pid"
CONFIG_FILE="${GITEA_CONFIG:-${GITEA_WORK_DIR}/conf/app.ini}"
SECRETS_FILE="${GITEA_WORK_DIR}/conf/secrets.env"
LOG_FILE="${GITEA_WORK_DIR}/log/gitea.log"
STDERR_LOG="${GITEA_WORK_DIR}/log/stdout.log"

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES|on|ON) return 0 ;;
        *) return 1 ;;
    esac
}

usage() {
    cat <<'EOF'
Usage: h-gitea <command>

Manage the optional minimal Gitea server bundled in h-network/base.

Commands:
  start     Initialize (if needed) and start Gitea in the background
  stop      Stop the background Gitea server
  restart   Restart the background Gitea server
  status    Show whether Gitea is running (exits 0 if running, 1 if stopped)
  run       Initialize (if needed) and run Gitea in the foreground
  logs      Show Gitea logs (passes extra args to tail, e.g. h-gitea logs -f)
  help      Show this help message

Environment variables:
  GITEA_ENABLED         Set to 1 to auto-start on container boot (default: 0)
  GITEA_HTTP_ADDR       Bind address (default: 0.0.0.0)
  GITEA_HTTP_PORT       HTTP port (default: 3000)
  GITEA_DOMAIN          External domain (default: localhost)
  GITEA_ROOT_URL        External root URL (default: http://<domain>:<port>/)
  GITEA_SSH_ENABLED     Set to 1 to enable built-in SSH server (default: 0)
  GITEA_SSH_PORT        Built-in SSH server port (default: 2222)
  GITEA_APP_NAME        Site title shown in the UI (default: h-network/base)
  GITEA_ADMIN_USER      Seeded admin username; empty disables (default: admin)
  GITEA_ADMIN_PASSWORD  Seeded admin password (default: h-network-local)
  GITEA_ADMIN_EMAIL     Seeded admin email (default: admin@local.dev)
  GITEA_WORK_DIR        Runtime data dir (default: ~/.local/share/gitea)
  GITEA_CUSTOM          Custom assets/templates dir (default: /usr/share/h-gitea/custom)
  GITEA_CONFIG          Path to a user-managed app.ini (skips auto-generation)
  GITEA_LOG_LEVEL       Log level: Trace, Debug, Info, Warn, Error (default: Warn)
EOF
}

require_bin() {
    if [ -z "$GITEA_BIN" ] || [ ! -x "$GITEA_BIN" ]; then
        echo "h-gitea: gitea is not installed — run: h-addon install gitea" >&2
        exit 1
    fi
}

gitea_cmd() {
    GITEA_WORK_DIR="$GITEA_WORK_DIR" GITEA_CUSTOM="$GITEA_CUSTOM" \
        "$GITEA_BIN" -c "$CONFIG_FILE" "$@"
}

get_pid() {
    [ -f "$PID_FILE" ] || return 1
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    [ -n "$pid" ] || return 1
    if kill -0 "$pid" 2>/dev/null; then
        # Guard against PID reuse across container restarts.
        if [ -r "/proc/${pid}/comm" ] && [ "$(cat "/proc/${pid}/comm" 2>/dev/null || true)" != "gitea" ]; then
            return 1
        fi
        printf '%s\n' "$pid"
        return 0
    fi
    return 1
}

ensure_secrets() {
    if [ ! -f "$SECRETS_FILE" ]; then
        local secret_key internal_token jwt_secret
        secret_key="$("$GITEA_BIN" generate secret SECRET_KEY)"
        internal_token="$("$GITEA_BIN" generate secret INTERNAL_TOKEN)"
        jwt_secret="$("$GITEA_BIN" generate secret JWT_SECRET)"
        (
            umask 077
            cat > "$SECRETS_FILE" <<EOF
SECRET_KEY=${secret_key}
INTERNAL_TOKEN=${internal_token}
JWT_SECRET=${jwt_secret}
EOF
        )
    fi
    # shellcheck disable=SC1090
    . "$SECRETS_FILE"
}

render_config() {
    # Respect an explicit user-supplied config file verbatim.
    if [ -n "$GITEA_CONFIG" ]; then
        if [ ! -f "$GITEA_CONFIG" ]; then
            echo "h-gitea: GITEA_CONFIG not found: $GITEA_CONFIG" >&2
            exit 1
        fi
        return 0
    fi

    ensure_secrets

    local disable_ssh="true"
    local start_ssh="false"
    if is_truthy "$GITEA_SSH_ENABLED"; then
        disable_ssh="false"
        start_ssh="true"
    fi

    (
        umask 077
        cat > "$CONFIG_FILE" <<EOF
; Generated by h-gitea. Override via GITEA_* env vars or set GITEA_CONFIG.
APP_NAME = ${GITEA_APP_NAME}
RUN_MODE = prod
WORK_PATH = ${GITEA_WORK_DIR}

[server]
PROTOCOL = http
HTTP_ADDR = ${GITEA_HTTP_ADDR}
HTTP_PORT = ${GITEA_HTTP_PORT}
DOMAIN = ${GITEA_DOMAIN}
ROOT_URL = ${GITEA_ROOT_URL}
DISABLE_SSH = ${disable_ssh}
START_SSH_SERVER = ${start_ssh}
SSH_PORT = ${GITEA_SSH_PORT}
SSH_LISTEN_HOST = ${GITEA_HTTP_ADDR}
SSH_LISTEN_PORT = ${GITEA_SSH_PORT}
SSH_CREATE_AUTHORIZED_KEYS_FILE = false
SSH_CREATE_AUTHORIZED_PRINCIPALS_FILE = false
APP_DATA_PATH = ${GITEA_WORK_DIR}/data
OFFLINE_MODE = true
LFS_START_SERVER = false
LANDING_PAGE = home

[database]
DB_TYPE = sqlite3
PATH = ${GITEA_WORK_DIR}/data/gitea.db

[repository]
ROOT = ${GITEA_WORK_DIR}/data/repositories
DEFAULT_BRANCH = main
DEFAULT_REPO_UNITS = repo.code,repo.issues,repo.pulls,repo.releases
DISABLED_REPO_UNITS = repo.actions,repo.packages,repo.wiki,repo.projects,repo.ext_wiki,repo.ext_issues
DISABLE_MIGRATIONS = true
DISABLE_STARS = true

[security]
INSTALL_LOCK = true
SECRET_KEY = ${SECRET_KEY}
INTERNAL_TOKEN = ${INTERNAL_TOKEN}
DISABLE_GIT_HOOKS = true
DISABLE_WEBHOOKS = true

[oauth2]
JWT_SECRET = ${JWT_SECRET}

[service]
DISABLE_REGISTRATION = true
ENABLE_NOTIFY_MAIL = false
REGISTER_EMAIL_CONFIRM = false
ALLOW_ONLY_INTERNAL_REGISTRATION = false
ENABLE_TIMETRACKING = false
DEFAULT_ENABLE_TIMETRACKING = false
SHOW_MILESTONES_DASHBOARD_PAGE = false

[mirror]
ENABLED = false

[mailer]
ENABLED = false

[openid]
ENABLE_OPENID_SIGNIN = false
ENABLE_OPENID_SIGNUP = false

[actions]
ENABLED = false

[packages]
ENABLED = false

[federation]
ENABLED = false

[indexer]
REPO_INDEXER_ENABLED = false
ISSUE_INDEXER_TYPE = db

[session]
PROVIDER = file
PROVIDER_CONFIG = ${GITEA_WORK_DIR}/data/sessions

[queue]
TYPE = channel

[ui]
DEFAULT_THEME = gitea-dark
SHOW_USER_EMAIL = false

[other]
SHOW_FOOTER_VERSION = false
SHOW_FOOTER_TEMPLATE_LOAD_TIME = false
SHOW_FOOTER_POWERED_BY = false

[log]
MODE = file
LEVEL = ${GITEA_LOG_LEVEL}
ROOT_PATH = ${GITEA_WORK_DIR}/log
EOF
    )
}

init_gitea() {
    mkdir -p "${GITEA_WORK_DIR}/conf" "${GITEA_WORK_DIR}/data" "${GITEA_WORK_DIR}/log"
    render_config

    gitea_cmd migrate >>"$STDERR_LOG" 2>&1

    if [ -n "$GITEA_ADMIN_USER" ]; then
        if ! gitea_cmd admin user list --admin 2>>"$STDERR_LOG" \
            | awk -v u="$GITEA_ADMIN_USER" 'NR>1 && $2 == u { found=1 } END { exit !found }'; then
            gitea_cmd admin user create \
                --username "$GITEA_ADMIN_USER" \
                --password "$GITEA_ADMIN_PASSWORD" \
                --email "$GITEA_ADMIN_EMAIL" \
                --admin \
                --must-change-password=false >>"$STDERR_LOG" 2>&1
        fi
    fi
}

probe_host() {
    case "$GITEA_HTTP_ADDR" in
        ""|0.0.0.0|"::"|"[::]") printf '127.0.0.1' ;;
        *) printf '%s' "$GITEA_HTTP_ADDR" ;;
    esac
}

cmd_start() {
    local existing
    require_bin
    if existing="$(get_pid)"; then
        echo "h-gitea: already running (pid ${existing}, ${GITEA_ROOT_URL})" >&2
        return 0
    fi
    rm -f "$PID_FILE"

    init_gitea

    GITEA_WORK_DIR="$GITEA_WORK_DIR" GITEA_CUSTOM="$GITEA_CUSTOM" \
        nohup "$GITEA_BIN" web -c "$CONFIG_FILE" </dev/null >>"$STDERR_LOG" 2>&1 &
    local pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"

    local host url i
    host="$(probe_host)"
    url="http://${host}:${GITEA_HTTP_PORT}/api/v1/version"
    for i in $(seq 1 50); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$PID_FILE"
            echo "h-gitea: failed to start (see ${STDERR_LOG})" >&2
            tail -n 20 "$STDERR_LOG" >&2 || true
            return 1
        fi
        if curl -fsS "$url" >/dev/null 2>&1; then
            echo "h-gitea: started (pid ${pid}, ${GITEA_ROOT_URL})" >&2
            return 0
        fi
        sleep 0.2
    done

    echo "h-gitea: started (pid ${pid}), still initializing at ${GITEA_ROOT_URL}" >&2
}

cmd_run() {
    require_bin
    init_gitea
    exec env GITEA_WORK_DIR="$GITEA_WORK_DIR" GITEA_CUSTOM="$GITEA_CUSTOM" \
        "$GITEA_BIN" web -c "$CONFIG_FILE"
}

cmd_stop() {
    local pid i
    if ! pid="$(get_pid)"; then
        rm -f "$PID_FILE"
        echo "h-gitea: not running" >&2
        return 0
    fi

    kill "$pid" 2>/dev/null || true
    for i in $(seq 1 25); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$PID_FILE"
            echo "h-gitea: stopped (pid ${pid})" >&2
            return 0
        fi
        sleep 0.2
    done

    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    echo "h-gitea: killed (pid ${pid})" >&2
}

cmd_status() {
    local pid
    if pid="$(get_pid)"; then
        echo "h-gitea: running (pid ${pid}, ${GITEA_ROOT_URL}, work=${GITEA_WORK_DIR})"
        return 0
    fi
    echo "h-gitea: stopped"
    return 1
}

cmd_logs() {
    if [ -f "$LOG_FILE" ]; then
        tail "$@" "$LOG_FILE"
    elif [ -f "$STDERR_LOG" ]; then
        tail "$@" "$STDERR_LOG"
    else
        echo "h-gitea: no log files under ${GITEA_WORK_DIR}/log" >&2
        return 1
    fi
}

case "${1:-help}" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_stop; cmd_start ;;
    status)  cmd_status ;;
    run)     cmd_run ;;
    logs)    shift; cmd_logs "$@" ;;
    -h|--help|help) usage ;;
    *)
        echo "h-gitea: unknown command: $1" >&2
        usage >&2
        exit 2
        ;;
esac
