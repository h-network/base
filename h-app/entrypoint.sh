#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 h-network
#
# Container entrypoint for h-network/base.
#
# By default this does nothing and execs the requested command directly.
# Optional services are enabled via environment variables when spinning up the
# container: GITEA_ENABLED=1 and BAO_ENABLED=1 install the add-on on first boot
# (needs network; use a volume on ~/.addons to keep it) and start it.
set -euo pipefail

first="${1:-}"

# enable_addon ADDON COMMAND ENABLED — when enabled, install the add-on if it is
# missing (a no-op when present) and start it. If the container command is that
# very command (`h-gitea run` / `h-bao run` as a CMD) it is only installed: the
# command starts the server itself.
enable_addon() {
    local addon="$1" cmd="$2" enabled="$3"
    case "$enabled" in
        1|true|TRUE|yes|YES|on|ON) ;;
        *) return 0 ;;
    esac
    h-addon install "$addon"
    [ "$first" = "$cmd" ] || "$cmd" start
}

enable_addon gitea h-gitea "${GITEA_ENABLED:-0}"
enable_addon bao h-bao "${BAO_ENABLED:-0}"

exec "$@"
