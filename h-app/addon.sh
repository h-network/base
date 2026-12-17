#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 h-network
#
# h-addon — install the optional servers that are NOT in the default image.
#
#   h-addon list
#   h-addon install gitea|bao [...]
#   h-addon remove  gitea|bao [...]
#
# Every download is pinned to a version and verified against the upstream
# SHA-256 checksum before it is installed. The same script runs at build time
# (docker build --build-arg ADDONS="gitea bao", as root, into /usr/local/bin)
# and at runtime (as the ubuntu user, into $H_ADDON_DIR/bin, which is on PATH).
# Run it at runtime with a volume on $H_ADDON_DIR and the binaries survive
# container restarts.
set -euo pipefail

GITEA_VERSION="${GITEA_VERSION:-28.4.0}"
GITEA_CLI_VERSION="${GITEA_CLI_VERSION:-2.1.0}"
BAO_VERSION="${BAO_VERSION:-2.7.3}"

H_ADDON_DIR="${H_ADDON_DIR:-${HOME}/.addons}"

ADDONS="gitea bao"

usage() {
    cat <<'EOF'
Usage: h-addon <command> [addon...]

Install the optional servers that are not part of the default image.

Commands:
  list              Show the add-ons and whether each is installed
  install ADDON...  Download, verify and install (no-op if already installed)
  remove ADDON...   Remove the binaries (data directories are left alone)
  help              Show this help message

Add-ons:
  gitea   Gitea server + `gt` CLI   (then: h-gitea start, or GITEA_ENABLED=1)
  bao     OpenBao secrets server    (then: h-bao start,   or BAO_ENABLED=1)

Environment variables:
  H_ADDON_DIR         Runtime install root (default: ~/.addons); binaries go in
                      $H_ADDON_DIR/bin. As root they go in /usr/local/bin.
  GITEA_VERSION       Gitea release to install (default: 28.4.0)
  GITEA_CLI_VERSION   `gt` release to install (default: 2.1.0)
  BAO_VERSION         OpenBao release to install (default: 2.7.3)
EOF
}

die() {
    echo "h-addon: $*" >&2
    exit 1
}

bin_dir() {
    if [ "$(id -u)" -eq 0 ]; then
        printf '/usr/local/bin'
    else
        printf '%s/bin' "$H_ADDON_DIR"
    fi
}

arch() {
    case "$(uname -m)" in
        x86_64|amd64) printf 'amd64' ;;
        aarch64|arm64) printf 'arm64' ;;
        *) die "unsupported architecture: $(uname -m)" ;;
    esac
}

# Where an add-on's main binary is, whichever way it was installed.
find_bin() {
    local name="$1" p
    if p="$(command -v "$name" 2>/dev/null)"; then
        printf '%s' "$p"
        return 0
    fi
    [ -x "$(bin_dir)/${name}" ] && { printf '%s/%s' "$(bin_dir)" "$name"; return 0; }
    [ -x "${H_ADDON_DIR}/bin/${name}" ] && { printf '%s/bin/%s' "$H_ADDON_DIR" "$name"; return 0; }
    return 1
}

TMP_ROOT=""
tmp=""
cleanup() { [ -z "$TMP_ROOT" ] || rm -rf "$TMP_ROOT"; }
trap cleanup EXIT

# Sets the global $tmp to a fresh scratch directory (not a subshell, so the
# EXIT trap sees TMP_ROOT).
new_tmp() {
    [ -n "$TMP_ROOT" ] || TMP_ROOT="$(mktemp -d)"
    tmp="$(mktemp -d "${TMP_ROOT}/x.XXXXXX")"
}

# fetch URL DEST
fetch() {
    curl -fsSL --retry 3 -o "$2" "$1" || die "download failed: $1"
}

install_gitea() {
    local dest a file base tmp
    dest="$(bin_dir)"
    if find_bin gitea >/dev/null && find_bin gt >/dev/null; then
        echo "h-addon: gitea already installed ($(find_bin gitea))" >&2
        return 0
    fi
    command -v xz >/dev/null 2>&1 || die "xz is required to unpack gitea (apt-get install xz-utils)"
    a="$(arch)"
    file="gitea-${GITEA_VERSION}-linux-${a}.xz"
    base="https://github.com/go-gitea/gitea/releases/download/v${GITEA_VERSION}"
    mkdir -p "$dest"
    new_tmp

    echo "h-addon: installing gitea ${GITEA_VERSION} (${a})" >&2
    fetch "${base}/${file}" "${tmp}/${file}"
    fetch "${base}/${file}.sha256" "${tmp}/${file}.sha256"
    (cd "$tmp" && sha256sum -c "${file}.sha256" >/dev/null) \
        || die "gitea checksum mismatch"
    xz -dc "${tmp}/${file}" > "${tmp}/gitea"
    install -m 755 "${tmp}/gitea" "${dest}/gitea"

    echo "h-addon: installing gt ${GITEA_CLI_VERSION}" >&2
    curl -fsSL "https://gitea.com/gitea/cli/raw/tag/v${GITEA_CLI_VERSION}/scripts/install.sh" \
        | GITEA_CLI_VERSION="$GITEA_CLI_VERSION" GITEA_CLI_INSTALL_DIR="$dest" sh >/dev/null \
        || die "gt install failed"
}

install_bao() {
    local dest a file base tmp
    dest="$(bin_dir)"
    if find_bin bao >/dev/null; then
        echo "h-addon: bao already installed ($(find_bin bao))" >&2
        return 0
    fi
    a="$(arch)"
    file="openbao_${BAO_VERSION}_linux_${a}.tar.gz"
    base="https://github.com/openbao/openbao/releases/download/v${BAO_VERSION}"
    mkdir -p "$dest"
    new_tmp

    echo "h-addon: installing bao ${BAO_VERSION} (${a})" >&2
    fetch "${base}/${file}" "${tmp}/${file}"
    fetch "${base}/checksums.txt" "${tmp}/checksums.txt"
    (cd "$tmp" && awk -v f="$file" '$2 == f' checksums.txt | sha256sum -c - >/dev/null) \
        || die "bao checksum mismatch"
    tar -xzf "${tmp}/${file}" -C "$tmp" bao
    install -m 755 "${tmp}/bao" "${dest}/bao"
}

remove_addon() {
    local dest
    dest="$(bin_dir)"
    case "$1" in
        gitea) rm -f "${dest}/gitea" "${dest}/gt" ;;
        bao)   rm -f "${dest}/bao" ;;
    esac
    echo "h-addon: removed $1 from ${dest}" >&2
}

known() {
    case " $ADDONS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

cmd_list() {
    local a state
    for a in $ADDONS; do
        if state="$(find_bin "$a")"; then
            printf '%-6s installed  %s\n' "$a" "$state"
        else
            printf '%-6s not installed\n' "$a"
        fi
    done
}

need_names() {
    [ "$#" -gt 0 ] || { usage >&2; exit 2; }
    local n
    for n in "$@"; do
        known "$n" || die "unknown add-on: ${n} (known: ${ADDONS})"
    done
}

case "${1:-help}" in
    list) cmd_list ;;
    install)
        shift
        need_names "$@"
        for n in "$@"; do "install_${n}"; done
        ;;
    remove)
        shift
        need_names "$@"
        for n in "$@"; do remove_addon "$n"; done
        ;;
    -h|--help|help) usage ;;
    *)
        echo "h-addon: unknown command: $1" >&2
        usage >&2
        exit 2
        ;;
esac
