#!/usr/bin/env bash
# AI-hint: Thin redirector for build-mios.sh delegating to installation/mios-install.sh
# AI-related: installation/mios-install.sh, installation/mios-common.sh
set -euo pipefail

if [[ ! -f "${BASH_SOURCE[0]:-}" ]]; then
    # Started from a download, with no checkout around it: use the one install.sh uses.
    repo="${MIOS_BOOTSTRAP_REPO:-${MIOS_URLS_BOOTSTRAP_REPO:-${MIOS_BOOTSTRAP_REPO_URL:-https://github.com/mios-dev/mios-bootstrap.git}}}"
    if [[ -d "$repo" ]]; then
        root="$(cd -P -- "$repo" && pwd -P)"
    elif [[ "$repo" == /* || "$repo" == ./* || "$repo" == ../* ]]; then
        echo "[mios] Error: explicit bootstrap repository is absent: $repo" >&2
        exit 1
    else
        root="${MIOS_BOOTSTRAP_ROOT:-${HOME:?}/mios-bootstrap}"
        if [[ ! -e "$root" ]]; then
            git clone --depth 1 -- "$repo" "$root"
        elif [[ "$(git -C "$root" config --get remote.origin.url)" != "$repo" ]]; then
            echo "[mios] Error: $root is a checkout of another repository than $repo" >&2
            exit 1
        elif ! git -C "$root" pull -q --ff-only; then
            echo "[mios] WARNING: could not update $root; continuing with the installer it holds" >&2
        fi
        root="$(cd -P -- "$root" && pwd -P)"
    fi
    entry="$root/build-mios.sh"
    if [[ ! -f "$entry" || "$(readlink -f -- "$entry")" != "$entry" ]]; then
        echo "[mios] Error: canonical build-mios.sh is absent or escapes its checkout: $entry" >&2
        exit 1
    fi
    exec bash "$entry" "$@"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_SH="${SCRIPT_DIR}/installation/mios-install.sh"

if [[ ! -f "$INSTALL_SH" ]]; then
    echo "[mios] Error: ${INSTALL_SH} not found at ${INSTALL_SH}" >&2
    exit 1
fi

is_bootc_booted() {
    command -v bootc >/dev/null 2>&1 || return 1
    local status_json
    status_json="$(bootc status --format=json 2>/dev/null)" || return 1
    if command -v python3 >/dev/null 2>&1; then
        printf '%s' "$status_json" | python3 -c \
            'import json, sys; d = json.load(sys.stdin); b = (d.get("status") or {}).get("booted"); sys.exit(0 if isinstance(b, dict) and bool(b) else 1)' \
            2>/dev/null
    else
        printf '%s' "$status_json" | tr -d '[:space:]' | grep -Eq '"booted":\{[^}]'
    fi
}

target="fedora"
if [[ "${INSTALL_MODE:-}" == "bootc" ]] || is_bootc_booted; then
    target="bootc"
fi

exec bash "$INSTALL_SH" "$target" "$@"
