#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 h-network
#
# h-bao — manage the optional, minimal local OpenBao secrets server.
#
# Not installed by default: `h-addon install bao` (or the ADDONS build arg, or
# BAO_ENABLED=1 which installs it on first boot). Off until started:
#
#   h-bao start | stop | restart | status | run | logs | env | token
#
# One single-node raft store, one KV v2 mount (secret/), one policy (`agents`:
# read-only on secret/agents/*) and one token for it. The first start
# initialises the vault with a single unseal key and root token, kept in
# $BAO_DATA_DIR/init.json (mode 0600), and unseals it on every later start.
#
# This is a central, encrypted-at-rest secret store with an API, for scripts and
# agents to use instead of .env files. It is NOT isolation from the agents: they
# run as the same user as the vault and can read init.json. To keep the keys out
# of the agents' reach, run the vault as its own container (`h-bao run` as the
# command) with BAO_AUTO_UNSEAL=0 and unseal it by hand.
set -euo pipefail

BAO_DATA_DIR="${BAO_DATA_DIR:-${HOME}/.local/share/bao}"
BAO_LISTEN="${BAO_LISTEN:-127.0.0.1:8200}"
BAO_LOG_LEVEL="${BAO_LOG_LEVEL:-warn}"
BAO_AUTO_UNSEAL="${BAO_AUTO_UNSEAL:-1}"
BAO_AGENT_PATH="${BAO_AGENT_PATH:-secret/agents}"
BAO_AGENT_TOKEN_TTL="${BAO_AGENT_TOKEN_TTL:-8760h}"
BAO_CONFIG="${BAO_CONFIG:-}"

CONFIG_FILE="${BAO_CONFIG:-${BAO_DATA_DIR}/conf/bao.hcl}"
INIT_FILE="${BAO_DATA_DIR}/init.json"
AGENT_TOKEN_FILE="${BAO_DATA_DIR}/agent.token"
PID_FILE="${BAO_DATA_DIR}/bao.pid"
LOG_FILE="${BAO_DATA_DIR}/log/bao.log"

# The address this script talks to: always the local listener, whatever
# BAO_ADDR says for the client commands a user runs.
LOCAL_PORT="${BAO_LISTEN##*:}"
LOCAL_ADDR="http://127.0.0.1:${LOCAL_PORT}"

# Client address printed by `h-bao env`. Override it for a vault in another
# container: BAO_ADDR=http://vault:8200 h-bao env
CLIENT_ADDR="${BAO_ADDR:-$LOCAL_ADDR}"

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES|on|ON) return 0 ;;
        *) return 1 ;;
    esac
}

usage() {
    cat <<'EOF'
Usage: h-bao <command>

Manage the optional minimal OpenBao secrets server (install it first with
`h-addon install bao`).

Commands:
  start     Initialise/unseal if needed and start OpenBao in the background
  stop      Stop the background server
  restart   Restart the background server
  status    Show whether OpenBao is running (exits 0 if running, 1 if stopped)
  run       Initialise/unseal if needed and run in the foreground (container CMD)
  logs      Show server logs (extra args go to tail, e.g. h-bao logs -f)
  env       Print `export` lines for scripts: BAO_ADDR and the agents' token
  token     Print a token: `h-bao token agent` (default) or `h-bao token root`
  help      Show this help message

Put a secret in, read it back (use `h-bao token root` for the root token):
  BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=<root> bao kv put secret/agents/db password=...
  eval "$(h-bao env)" && bao kv get secret/agents/db

Environment variables:
  BAO_ENABLED           Set to 1 to auto-start on container boot (default: 0)
  BAO_LISTEN            Listen address:port (default: 127.0.0.1:8200;
                        use 0.0.0.0:8200 when the vault is its own container)
  BAO_ADDR              Address `h-bao env` prints for clients (default: local)
  BAO_AUTO_UNSEAL       1 unseals from init.json on start (default); 0 = by hand
  BAO_AGENT_PATH        KV path the agents' token can read (default: secret/agents)
  BAO_AGENT_TOKEN_TTL   Agents' token lifetime (default: 8760h)
  BAO_DATA_DIR          Storage, keys, logs (default: ~/.local/share/bao)
  BAO_CONFIG            Path to a user-managed bao.hcl (skips auto-generation)
  BAO_LOG_LEVEL         trace, debug, info, warn, error (default: warn)

The listener is plain HTTP. Keep it on localhost or a private container network.
EOF
}

die() {
    echo "h-bao: $*" >&2
    exit 1
}

BAO_BIN="${BAO_BIN:-}"
resolve_bin() {
    [ -n "$BAO_BIN" ] && [ -x "$BAO_BIN" ] && return 0
    if BAO_BIN="$(command -v bao 2>/dev/null)"; then
        return 0
    fi
    if [ -x "${H_ADDON_DIR:-${HOME}/.addons}/bin/bao" ]; then
        BAO_BIN="${H_ADDON_DIR:-${HOME}/.addons}/bin/bao"
        return 0
    fi
    die "bao is not installed — run: h-addon install bao"
}

# bao_as TOKEN ARGS... — run the client against the local server.
bao_as() {
    local token="$1"
    shift
    BAO_ADDR="$LOCAL_ADDR" BAO_TOKEN="$token" "$BAO_BIN" "$@"
}

get_pid() {
    [ -f "$PID_FILE" ] || return 1
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    [ -n "$pid" ] || return 1
    if kill -0 "$pid" 2>/dev/null; then
        # Guard against PID reuse across container restarts.
        if [ -r "/proc/${pid}/comm" ] && [ "$(cat "/proc/${pid}/comm" 2>/dev/null || true)" != "bao" ]; then
            return 1
        fi
        printf '%s\n' "$pid"
        return 0
    fi
    return 1
}

render_config() {
    # Respect an explicit user-supplied config file verbatim.
    if [ -n "$BAO_CONFIG" ]; then
        [ -f "$BAO_CONFIG" ] || die "BAO_CONFIG not found: $BAO_CONFIG"
        return 0
    fi
    (
        umask 077
        cat > "$CONFIG_FILE" <<EOF
# Generated by h-bao. Override via BAO_* env vars or set BAO_CONFIG.
ui = true
log_level = "${BAO_LOG_LEVEL}"
default_lease_ttl = "768h"
max_lease_ttl = "87600h"

# Single-node integrated storage (the file backend is gone from OpenBao 2.7).
storage "raft" {
  path    = "${BAO_DATA_DIR}/data"
  node_id = "base"
}

api_addr     = "${LOCAL_ADDR}"
cluster_addr = "http://127.0.0.1:$((LOCAL_PORT + 1))"

listener "tcp" {
  address         = "${BAO_LISTEN}"
  cluster_address = "127.0.0.1:$((LOCAL_PORT + 1))"
  tls_disable     = true
}
EOF
    )
}

# Prints the server status JSON (empty while the server is not answering).
status_json() {
    BAO_ADDR="$LOCAL_ADDR" "$BAO_BIN" status -format=json 2>/dev/null || true
}

wait_api() {
    local pid="$1" out i
    for i in $(seq 1 100); do
        kill -0 "$pid" 2>/dev/null || return 1
        out="$(status_json)"
        if [ -n "$out" ] && printf '%s' "$out" | jq -e '.initialized != null' >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

root_token() {
    [ -f "$INIT_FILE" ] || return 1
    jq -er '.root_token' "$INIT_FILE"
}

unseal_key() {
    [ -f "$INIT_FILE" ] || return 1
    jq -er '.unseal_keys_b64[0]' "$INIT_FILE"
}

# First start: initialise with one key share, keep the result private.
init_vault() {
    local out
    out="$(status_json)"
    if printf '%s' "$out" | jq -e '.initialized == true' >/dev/null 2>&1; then
        return 0
    fi
    if [ -f "$INIT_FILE" ]; then
        die "vault is not initialised but ${INIT_FILE} exists — move it away first"
    fi
    (
        umask 077
        BAO_ADDR="$LOCAL_ADDR" "$BAO_BIN" operator init \
            -key-shares=1 -key-threshold=1 -format=json > "${INIT_FILE}.tmp"
        mv "${INIT_FILE}.tmp" "$INIT_FILE"
    )
}

unseal_vault() {
    local out
    out="$(status_json)"
    printf '%s' "$out" | jq -e '.sealed == true' >/dev/null 2>&1 || return 0
    if ! is_truthy "$BAO_AUTO_UNSEAL"; then
        echo "h-bao: vault is sealed (BAO_AUTO_UNSEAL=0) — unseal it with: bao operator unseal" >&2
        return 0
    fi
    [ -f "$INIT_FILE" ] || die "vault is sealed and ${INIT_FILE} is missing — unseal it with your key"
    BAO_ADDR="$LOCAL_ADDR" "$BAO_BIN" operator unseal "$(unseal_key)" >/dev/null
}

# Idempotent: the KV mount, the agents' read-only policy, and its token.
configure_vault() {
    local root path_no_mount mount
    root="$(root_token)" || return 0
    mount="${BAO_AGENT_PATH%%/*}"
    path_no_mount="${BAO_AGENT_PATH#*/}"

    if ! bao_as "$root" secrets list -format=json | jq -e --arg m "${mount}/" 'has($m)' >/dev/null; then
        bao_as "$root" secrets enable -path="$mount" -version=2 kv >/dev/null
    fi

    bao_as "$root" policy write agents - >/dev/null <<EOF
path "${mount}/data/${path_no_mount}/*"     { capabilities = ["read", "list"] }
path "${mount}/metadata/${path_no_mount}/*" { capabilities = ["read", "list"] }
EOF

    ensure_agent_token "$root"
}

ensure_agent_token() {
    local root="$1" tok
    if [ -f "$AGENT_TOKEN_FILE" ]; then
        tok="$(cat "$AGENT_TOKEN_FILE")"
        if bao_as "$tok" token lookup >/dev/null 2>&1; then
            return 0
        fi
    fi
    (
        umask 077
        bao_as "$root" token create -policy=agents -orphan \
            -ttl="$BAO_AGENT_TOKEN_TTL" -display-name=agents -format=json \
            | jq -r '.auth.client_token' > "${AGENT_TOKEN_FILE}.tmp"
        mv "${AGENT_TOKEN_FILE}.tmp" "$AGENT_TOKEN_FILE"
    )
}

# Everything that has to happen once the server answers.
setup_vault() {
    init_vault
    unseal_vault
    if printf '%s' "$(status_json)" | jq -e '.sealed == false' >/dev/null 2>&1; then
        configure_vault
    fi
}

prepare() {
    resolve_bin
    mkdir -p "${BAO_DATA_DIR}/conf" "${BAO_DATA_DIR}/data" "${BAO_DATA_DIR}/log"
    chmod 700 "$BAO_DATA_DIR"
    render_config
}

cmd_start() {
    local existing pid
    resolve_bin
    if existing="$(get_pid)"; then
        echo "h-bao: already running (pid ${existing}, ${LOCAL_ADDR})" >&2
        return 0
    fi
    rm -f "$PID_FILE"
    prepare

    nohup "$BAO_BIN" server -config="$CONFIG_FILE" </dev/null >>"$LOG_FILE" 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"

    if ! wait_api "$pid"; then
        rm -f "$PID_FILE"
        echo "h-bao: failed to start (see ${LOG_FILE})" >&2
        tail -n 20 "$LOG_FILE" >&2 || true
        return 1
    fi
    setup_vault
    echo "h-bao: started (pid ${pid}, ${LOCAL_ADDR})" >&2
}

cmd_run() {
    local pid
    prepare
    "$BAO_BIN" server -config="$CONFIG_FILE" &
    pid=$!
    # shellcheck disable=SC2064
    trap "kill -TERM $pid 2>/dev/null || true" TERM INT
    if wait_api "$pid"; then
        setup_vault
    fi
    # `wait` returns early when the trap fires; keep waiting until bao is gone.
    local rc=0
    wait "$pid" || rc=$?
    while kill -0 "$pid" 2>/dev/null; do
        wait "$pid" || rc=$?
    done
    return "$rc"
}

cmd_stop() {
    local pid i
    if ! pid="$(get_pid)"; then
        rm -f "$PID_FILE"
        echo "h-bao: not running" >&2
        return 0
    fi

    kill "$pid" 2>/dev/null || true
    for i in $(seq 1 25); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$PID_FILE"
            echo "h-bao: stopped (pid ${pid})" >&2
            return 0
        fi
        sleep 0.2
    done

    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    echo "h-bao: killed (pid ${pid})" >&2
}

cmd_status() {
    local pid
    if pid="$(get_pid)"; then
        echo "h-bao: running (pid ${pid}, ${LOCAL_ADDR}, data=${BAO_DATA_DIR})"
        return 0
    fi
    echo "h-bao: stopped"
    return 1
}

cmd_logs() {
    if [ -f "$LOG_FILE" ]; then
        tail "$@" "$LOG_FILE"
    else
        echo "h-bao: no log file at ${LOG_FILE}" >&2
        return 1
    fi
}

cmd_token() {
    case "${1:-agent}" in
        agent)
            [ -s "$AGENT_TOKEN_FILE" ] || die "no agent token yet — is the vault started and unsealed?"
            cat "$AGENT_TOKEN_FILE"
            ;;
        root)
            root_token || die "no root token in ${INIT_FILE}"
            ;;
        *) die "unknown token kind: $1 (agent|root)" ;;
    esac
}

cmd_env() {
    local tok
    tok="$(cmd_token agent)"
    printf 'export BAO_ADDR=%q\n' "$CLIENT_ADDR"
    printf 'export BAO_TOKEN=%q\n' "$tok"
}

case "${1:-help}" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_stop; cmd_start ;;
    status)  cmd_status ;;
    run)     cmd_run ;;
    logs)    shift; cmd_logs "$@" ;;
    token)   shift; cmd_token "$@" ;;
    env)     cmd_env ;;
    -h|--help|help) usage ;;
    *)
        echo "h-bao: unknown command: $1" >&2
        usage >&2
        exit 2
        ;;
esac
