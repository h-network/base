#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 h-network
#
# Container entrypoint for h-network/base.
#
# By default this does nothing and execs the requested command directly.
# Optional bundled services (such as Gitea) are enabled via environment
# variables when spinning up the container.
set -euo pipefail

case "${GITEA_ENABLED:-0}" in
    1|true|TRUE|yes|YES|on|ON)
        # Avoid double-starting when the container command itself invokes h-gitea.
        if [ "${1:-}" != "h-gitea" ]; then
            h-gitea start
        fi
        ;;
esac

exec "$@"
