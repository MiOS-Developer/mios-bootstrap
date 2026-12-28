#!/usr/bin/env bash
# AI-hint: Regression checks for build-mios.sh redirection/bootc detection, piped invocation, and mios-install config port resolution.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
check() {
    local label="$1"
    shift
    if "$@"; then
        PASS=$((PASS + 1))
        printf 'PASS: %s\n' "$label"
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s\n' "$label" >&2
    fi
}

# 1. build-mios.sh stays a thin redirector under 100 lines with no inline bootc switch/root-merge logic.
line_count="$(wc -l < "$REPO_ROOT/build-mios.sh")"
check "build-mios.sh under 100 lines ($line_count)" test "$line_count" -lt 100
check "build-mios.sh has no inline root-merge/bootc switch" bash -c '! grep -Eq "bootc switch|root-merge|do_install_core" "$1"' _ "$REPO_ROOT/build-mios.sh"

# 2. bootc status with "booted": null must pick fedora; real booted object must pick bootc.
mkdir -p "$TMP/bin-null" "$TMP/bin-empty" "$TMP/bin-booted" "$TMP/bin-nobrowser"
cat > "$TMP/bin-null/bootc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"status":{"booted":null,"rollback":null}}'
EOF
cat > "$TMP/bin-empty/bootc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"status":{"booted":{}}}'
EOF
cat > "$TMP/bin-booted/bootc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"status":{"booted":{"image":{"image":"ghcr.io/example/mios:latest"}}}}'
EOF
chmod +x "$TMP/bin-null/bootc" "$TMP/bin-empty/bootc" "$TMP/bin-booted/bootc"

out_null="$(env -u INSTALL_MODE PATH="$TMP/bin-null:$PATH" bash "$REPO_ROOT/build-mios.sh" --dry-run 2>&1)"
check "booted:null selects target=fedora" grep -q "target=fedora" <<< "$out_null"

out_empty="$(env -u INSTALL_MODE PATH="$TMP/bin-empty:$PATH" bash "$REPO_ROOT/build-mios.sh" --dry-run 2>&1)"
check "booted:{} selects target=fedora" grep -q "target=fedora" <<< "$out_empty"

out_booted="$(env -u INSTALL_MODE PATH="$TMP/bin-booted:$PATH" bash "$REPO_ROOT/build-mios.sh" --dry-run 2>&1)"
check "booted:{image} selects target=bootc" grep -q "target=bootc" <<< "$out_booted"

out_env="$(env INSTALL_MODE=bootc PATH="$TMP/bin-null:$PATH" bash "$REPO_ROOT/build-mios.sh" --dry-run 2>&1)"
check "INSTALL_MODE=bootc selects target=bootc" grep -q "target=bootc" <<< "$out_env"

# 3. Piped build-mios.sh reaches mios-install.sh without checkout context; absent explicit path fails closed.
out_piped="$(env -u INSTALL_MODE MIOS_BOOTSTRAP_REPO="$REPO_ROOT" PATH="$TMP/bin-null:$PATH" bash -s -- --dry-run < "$REPO_ROOT/build-mios.sh" 2>&1)"
check "piped build-mios.sh reaches mios-install.sh" grep -q "target=fedora" <<< "$out_piped"
check "piped build-mios.sh fails on absent explicit path" bash -c '! MIOS_BOOTSTRAP_REPO="$1" bash -s -- --dry-run < "$2" >/dev/null 2>&1' _ "$TMP/does-not-exist" "$REPO_ROOT/build-mios.sh"

# 4. mios-install.sh config resolves 3-arg mios_ssot_value ports agent_pipe override and has no literal 8640.
check "mios-install.sh has no literal 8640" bash -c '! grep -q "8640" "$1"' _ "$REPO_ROOT/installation/mios-install.sh"
check "post-bootstrap-smoke.sh has no literal 8640" bash -c '! grep -q "8640" "$1"' _ "$REPO_ROOT/tests/post-bootstrap-smoke.sh"

mkdir -p "$TMP/home/.config/mios"
cat > "$TMP/home/.config/mios/mios.toml" <<'EOF'
[ports]
agent_pipe = 8912
EOF
out_cfg="$(HOME="$TMP/home" bash "$REPO_ROOT/installation/mios-install.sh" config --dry-run 2>&1)"
check "config resolves custom [ports].agent_pipe=8912" grep -q "http://localhost:8912/configure" <<< "$out_cfg"

# 5. No-browser host falls back to offline configurator HTML when present.
for cmd in bash dirname cd pwd readlink awk grep cat mktemp sed tr tail head echo printf env; do
    if p="$(command -v "$cmd" 2>/dev/null)"; then
        ln -sf "$p" "$TMP/bin-nobrowser/$cmd"
    fi
done
mkdir -p "$TMP/fake-root/installation" "$TMP/fake-root/usr/share/mios/configurator"
cp "$REPO_ROOT/installation/mios-install.sh" "$REPO_ROOT/installation/mios-common.sh" "$TMP/fake-root/installation/"
touch "$TMP/fake-root/usr/share/mios/configurator/mios.html"
out_offline="$(HOME="$TMP/empty-home" PATH="$TMP/bin-nobrowser" bash "$TMP/fake-root/installation/mios-install.sh" config --dry-run 2>&1)"
check "no-browser host emits offline configurator HTML" grep -q "offline HTML available at $TMP/fake-root/usr/share/mios/configurator/mios.html" <<< "$out_offline"

# 6. Windows mios-install.ps1 retains special==configure guard and uses Get-MiosSsotValue.
check "mios-install.ps1 guards special==configure" grep -q "\$entry\['special'\] -eq 'configure'" "$REPO_ROOT/installation/mios-install.ps1"
check "mios-install.ps1 uses Get-MiosSsotValue" grep -q "Get-MiosSsotValue -Section 'ports' -Key 'agent_pipe'" "$REPO_ROOT/installation/mios-install.ps1"
check "mios-install.ps1 does not call Get-MiosTomlValue" bash -c '! grep -vE "^[[:space:]]*#" "$1" | grep -q "Get-MiosTomlValue"' _ "$REPO_ROOT/installation/mios-install.ps1"

printf 'Summary: %d passed, %d failed\n' "$PASS" "$FAIL"
test "$FAIL" -eq 0
