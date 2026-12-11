#!/usr/bin/env bash
# MiOS-Field.sh -- canonical Linux/WSL launcher for MiOS.
# Implements Law 9 (ONE-CANONICAL-NAME). Dispatches verbs.

set -e

VERB="$1"
shift || true
VERBARGS=("$@")

LIB_PATH="$(dirname "${BASH_SOURCE[0]}")/lib/field.sh"
if [[ ! -f "$LIB_PATH" ]]; then
    echo "Backend library not found at $LIB_PATH" >&2
    exit 1
fi
source "$LIB_PATH"

VERBS="flash, live, stage, install, build, update, provision, verify, manual, wsl, import"

Show_MiOSFieldUsage() {
    echo "Usage: $(basename "$0") [verb] [args...]   (no verb opens the menu)" >&2
    echo "Valid verbs: ${VERBS}." >&2
}

if [[ -z "$VERB" ]]; then
    Show_MiOSFieldMenu "${VERBARGS[@]}"
    exit $?
fi

# Verb set mirrors MiOS-Field.ps1; an unknown verb is rejected, never forwarded.
case "$VERB" in
    flash|live)
        # Same as MiOS-Field.ps1: hand the verb to the canonical installer as its target.
        INSTALL_SCRIPT="${_MIOS_REPO_ROOT}/installation/mios-install.sh"
        if [[ ! -f "$INSTALL_SCRIPT" ]]; then
            echo "MiOS installer not found: $INSTALL_SCRIPT" >&2
            exit 1
        fi
        exec bash "$INSTALL_SCRIPT" "$VERB" "${VERBARGS[@]}"
        ;;
    stage)
        Invoke_MiOSFieldStage "${VERBARGS[@]}"
        ;;
    verify)
        Invoke_MiOSFieldVerify "${VERBARGS[@]}"
        ;;
    install)
        Invoke_MiOSFieldInstall "${VERBARGS[@]}"
        ;;
    wsl|import)
        echo "MiOS-Field: '$VERB' imports a WSL distribution and is Windows-only; run field/MiOS-Field.ps1 $VERB on Windows." >&2
        exit 2
        ;;
    build)
        Invoke_MiOSFieldBuild "${VERBARGS[@]}"
        ;;
    update)
        Invoke_MiOSFieldUpdate "${VERBARGS[@]}"
        ;;
    provision)
        Invoke_MiOSFieldProvision "${VERBARGS[@]}"
        ;;
    manual)
        Invoke_MiOSFieldManual "${VERBARGS[@]}"
        ;;
    *)
        echo "Unknown verb: $VERB" >&2
        Show_MiOSFieldUsage
        exit 2
        ;;
esac
