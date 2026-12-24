# tests/test_install_portal_app.ps1
# Two-sided tests for the Windows MiOS Portal App in src/install-host-tools.ps1
# (Install-MiosPortalApp / Remove-MiosPortalApp and their helpers): the REAL MiOS Portal
# packed by MiOS's usr/libexec/mios/mios-portal-winpack, not Zen.
#
# Runs the REAL production functions (taken from the script's AST) against a scratch tree:
# fake %LOCALAPPDATA% / %APPDATA% roots, a fake MiOS checkout whose packer is a stub Python
# script (writes app/ + manifest.json in the packer's documented shape; MIOS_FAKE_PACKER
# picks ok / build-fail / verify-fail / nostart), mocked SSOT reads, and a fake registry and
# shortcut layer (hashtable / JSON .lnk). The start probe is the real Test-MiosPortalStarts
# running the stub firefox.exe (a /bin/sh script on Linux), so it is POSIX-only as written;
# on Windows the stub exe cannot run and the start cases fail -- run it on Linux/macOS pwsh.
# No real browser, network, registry, COM or Start Menu change.
#
# Positive: fresh install (app folder, marker, shortcut target/args/AppUserModelID/icon,
# StartMenuInternet + RegisteredApplications + TaskBarIDs, no default-browser write, profile
# folder created, staging cleaned), idempotent re-run, upgrade swap, enable = false removes
# only MiOS's things, foreign "MiOS Portal" shortcut backed up and restored, WSL command line.
# Negative: packer exits non-zero -> previous install untouched + error logged; verify fails
# -> no swap; new build does not start -> previous restored; a foreign install folder is never
# touched; foreign shortcut / registry entries survive enable = false; a foreign StartMenuInternet
# key of the same name is never stamped or rewritten on install; no install record still removes
# MiOS-marked registry entries; no packer / no Python.
# Link launcher (src/mios-portal-open.cs): the ProgID runs "<launcher>" "%1" when it compiles; no csc
# or a failed compile keeps the -osint command; launcher config contents; enable = false removes it.
# csc cannot run on Linux, so a stub csc.exe under a fake %WINDIR% stands in for it: the C# itself is
# NOT compiled or executed here. Its rules are checked twice instead: Test-MiosPortalOpenTarget /
# Join-MiosPortalArgv (the PowerShell mirrors) are exercised directly, and the C# source is checked to
# carry the same allowlist / refusal / quoting rules and the config keys the installer writes.
# Pillow: a stub Python answers `-c "import PIL"` from a flag file and `-m pip install` sets it.
# WSL distro: Resolve-MiosPortalWslDistro (exact, single contains-match, ambiguous, none) and a stub
# wsl.exe that writes `wsl -l -q` in UTF-16LE.
# MiOS tools as Python files (above) and as links to Linux programs (Test-PortedTools): a stub wsl.exe checks the
# `-d <distro> --exec /usr/bin/...` call and hands it to the stub tools; the real programs are not run here.
# Mutants: production edits that must each be caught by the matching scenario.
#
#   pwsh -NoProfile -File tests/test_install_portal_app.ps1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$repoRoot = Split-Path $PSScriptRoot -Parent
$target = Join-Path $repoRoot 'src/install-host-tools.ps1'
$script:passed = 0; $script:failed = 0
$python = @('python3', 'python') | Where-Object { Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue } | Select-Object -First 1

function Assert-Condition {
    param([string]$Name, [bool]$Condition, [string]$Details = '')
    if ($Condition) { Write-Host "  [+] PASS: $Name" -ForegroundColor Green; $script:passed++ }
    else { Write-Host "  [!] FAIL: $Name $(if ($Details) { "-- $Details" })" -ForegroundColor Red; $script:failed++ }
}

if (-not $python) { Write-Host '  [!] FAIL: no python3/python on PATH -- the stub packer cannot run (nothing verified)' -ForegroundColor Red; exit 1 }
if ([IO.Path]::DirectorySeparatorChar -eq '\') { Write-Host '  [!] FAIL: the stub firefox.exe is a /bin/sh script; run this file on Linux/macOS pwsh' -ForegroundColor Red; exit 1 }

$tokens = $null; $parseErrors = $null
$tree = [Management.Automation.Language.Parser]::ParseFile($target, [ref]$tokens, [ref]$parseErrors)
$names = @('Get-MiosPortalSetting', 'Expand-MiosPortalPath', 'ConvertTo-MiosPortalWslPath', 'Get-MiosPortalRunners', 'Get-MiosPortalPackerCommand',
           'Test-MiosPortalPython', 'Test-MiosPortalProgram', 'ConvertTo-MiosPortalRunnerPath', 'Get-MiosPortalToolStart',
           'Invoke-MiosPortalPacker', 'Test-MiosPortalOwned', 'Get-MiosPortalAppDigest', 'Remove-MiosPortalOwnedDir', 'Move-MiosPortalDir',
           'Test-MiosPortalStarts', 'Get-MiosPortalStartMenuDir', 'Get-MiosPortalRegistrySpec', 'Remove-MiosPortalRegistration',
           'Remove-MiosPortalApp', 'Install-MiosPortalApp', 'Install-MiosWindowsTools',
           'Get-MiosPortalWslDistros', 'Resolve-MiosPortalWslDistro', 'Invoke-MiosPortalPython', 'Confirm-MiosPortalPillow',
           'Join-MiosPortalArgv', 'Test-MiosPortalOpenTarget', 'Find-MiosPortalCsc', 'Install-MiosPortalLauncher', 'Resolve-MiosZenChromeSource',
           'Test-MiosDeveloperMode', 'Install-MiosPortalHome', 'Test-MiosPortalMachineDir', 'Reset-MiosPortalAcl')
$fns = @($tree.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name -and $null -eq $n.Parent.Parent.Parent }, $true))
if ($parseErrors.Count -or $fns.Count -ne $names.Count) { Write-Error "production functions missing or unparsable ($($fns.Count)/$($names.Count))"; exit 1 }
# A checkout has CRLF in *.ps1: neither /bin/sh stubs nor the mutants' multi-line anchors take it.
$definition = (($fns | Where-Object Name -ne 'Install-MiosWindowsTools' | ForEach-Object { $_.Extent.Text }) -join "`n`n").Replace("`r", '')

$scratch = Join-Path ([IO.Path]::GetTempPath()) ('portal-app-test-' + $PID)
$fakeMios = Join-Path $scratch 'MiOS'
$csSource = Join-Path $repoRoot 'src/mios-portal-open.cs'
$fakeBin = Join-Path $scratch 'fakebin'
New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
function New-StubExe([string]$Path, [string]$Body) {
    New-Item -ItemType Directory -Path (Split-Path $Path) -Force | Out-Null
    [IO.File]::WriteAllText($Path, ("#!/bin/sh`n" + $Body).Replace("`r", ''))
    & chmod +x $Path
}
# The stub Windows Python: `-c "import PIL"` succeeds while MIOS_FAKE_PIL_FILE exists; `-m pip ...` creates it when
# MIOS_FAKE_PIP = ok; everything else is the real interpreter (the stub packer).
$fakePy = Join-Path $fakeBin 'fakepython'
New-StubExe $fakePy (@'
if [ "$1" = "-c" ] && [ "$2" = "import PIL" ]; then echo "-c import PIL" >> "$MIOS_FAKE_PY_LOG"; [ -f "$MIOS_FAKE_PIL_FILE" ] && exit 0; echo "ModuleNotFoundError: No module named 'PIL'" >&2; exit 1; fi
if [ "$1" = "-m" ] && [ "$2" = "pip" ]; then echo "$*" >> "$MIOS_FAKE_PY_LOG"; [ "$MIOS_FAKE_PIP" = ok ] && : > "$MIOS_FAKE_PIL_FILE"; exit 0; fi
exec REALPY "$@"
'@).Replace('REALPY', (Get-Command $python -CommandType Application | Select-Object -First 1).Source)
# The stub csc.exe under a fake %WINDIR%: logs its arguments, writes the /out: file (MIOS_FAKE_CSC = ok) or exits 1.
$fakeWin = Join-Path $scratch 'Windows'
New-StubExe (Join-Path $fakeWin 'Microsoft.NET/Framework64/v4.0.30319/csc.exe') @'
echo "$*" >> "$MIOS_FAKE_CSC_LOG"
for a in "$@"; do case "$a" in /out:*) printf 'MZ fake launcher' > "${a#/out:}";; esac; done
# fail: exits 1 AFTER writing /out (a partial output must not be taken for a build)
[ "$MIOS_FAKE_CSC" = ok ] || { echo "error CS0000: fixture" ; exit 1; }
exit 0
'@
$noCscWin = Join-Path $scratch 'Windows-nocsc'
New-Item -ItemType Directory -Path $noCscWin -Force | Out-Null
$packerRel = 'usr/libexec/mios/mios-portal-winpack'
New-Item -ItemType Directory -Path (Join-Path $fakeMios 'usr/libexec/mios') -Force | Out-Null
# The stub packer: the real one's CLI and manifest shape ("windows" block from [desktop.portal.gecko.windows]).
@'
#!/usr/bin/env python3
import hashlib, json, os, stat, sys
mode = os.environ.get("MIOS_FAKE_PACKER", "ok")
ver = os.environ.get("MIOS_FAKE_FX_VERSION", "140.0")
log = os.environ.get("MIOS_FAKE_PACKER_LOG")
if log:
    with open(log, "a") as fh: fh.write(" ".join(sys.argv[1:]) + "\n")
args = sys.argv[1:]
verb = args[0]
opt = dict(zip(args[1::2], args[2::2]))
def sha(p):
    with open(p, "rb") as fh: return hashlib.sha256(fh.read()).hexdigest()
if verb == "build":
    out = opt["--out"]
    if os.path.exists(out) and os.listdir(out): sys.exit("out not fresh")
    app = os.path.join(out, "app")
    files = {}
    def put(rel, data, exe=False):
        p = os.path.join(app, *rel.split("/")); os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", newline="\n") as fh: fh.write(data)
        if exe: os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        files[rel] = sha(p)
    code = 1 if mode == "nostart" else 0
    # Like Firefox: "-app <ini>" as the first argument switches to that ini's identity (mode noidentity ignores it).
    ident = "" if mode == "noidentity" else 'if [ "$1" = "-app" ] && [ -f "$2" ]; then echo "MiOS MiOS Portal %s"; exit %d; fi\n' % (ver, code)
    put("firefox.exe", "#!/bin/sh\n" + ident + "echo 'Mozilla Firefox %s'\nexit %d\n" % (ver, code), exe=True)
    put("browser/application.ini", "[App]\nVendor=MiOS\nName=MiOS Portal\n")
    put("browser/chrome/icons/default/main-window.ico", "ico " + ver)
    put("browser/defaults/preferences/mios-portal-windows.js", "// MiOS Portal %s\n" % ver)
    inst = os.environ.get("MIOS_FAKE_INST") or "%LOCALAPPDATA%\\Programs\\MiOS Portal"
    ini = inst + "\\browser\\application.ini"
    man = {"product": "MiOS Portal", "firefox_version": ver, "identity": {"vendor": "MiOS", "name": "MiOS Portal"}, "executable": "firefox.exe", "app_dir": "app",
           "files": files, "source_commit": "fixture",
           "windows": {"install_dir": inst, "profile_dir": "%APPDATA%\\MiOS Portal\\Profile", "shortcut_name": "MiOS Portal",
                       "app_user_model_id": "MiOS.Portal", "arguments": ["-app", ini, "-profile", "%APPDATA%\\MiOS Portal\\Profile"],
                       "icon": "browser/chrome/icons/default/main-window.ico",
                       "taskbar_ids": {"key": "Software\\Mozilla\\Firefox\\TaskBarIDs", "value_name": inst, "data": "MiOS.Portal"},
                       "prefs_file": "browser/defaults/preferences/mios-portal-windows.js"}}
    with open(os.path.join(out, "manifest.json"), "w") as fh: json.dump(man, fh, indent=2)
    sys.exit(3 if mode == "build-fail" else 0)
if verb == "verify":
    d = opt["--dir"]
    if mode == "verify-fail": sys.exit("drift: fixture")
    man = json.load(open(os.path.join(d, "manifest.json")))
    for rel, h in man["files"].items():
        if sha(os.path.join(d, "app", *rel.split("/"))) != h: sys.exit("drift: " + rel)
    sys.exit(0)
sys.exit(2)
'@ | Set-Content -LiteralPath (Join-Path $fakeMios $packerRel) -Encoding utf8NoBOM

# MiOS's portal home inputs: a stub render_spec.py (logs its arguments, writes portal-home.json with home_dir under
# the probe root) plus the register script and launcher source as plain files (Install-MiosPortalHome only checks them;
# the register call itself is mocked in the probe).
New-Item -ItemType Directory -Path (Join-Path $fakeMios 'usr/libexec/mios/win/xbox'), (Join-Path $fakeMios 'usr/share/mios/windows/portal') -Force | Out-Null
@'
#!/usr/bin/env python3
import json, os, sys
with open(os.environ["MIOS_FAKE_RENDER_LOG"], "a") as fh: fh.write(" ".join(sys.argv[1:]) + "\n")
opt = dict(zip(sys.argv[1::2], sys.argv[2::2]))
if os.environ.get("MIOS_FAKE_RENDER") == "fail": sys.exit(2)
with open(opt["--portal-home-config"], "w") as fh: json.dump({"schema": "mios-portal-home/1", "home_dir": os.environ["MIOS_FAKE_HOME_DIR"]}, fh)
'@ | Set-Content -LiteralPath (Join-Path $fakeMios 'usr/libexec/mios/win/xbox/render_spec.py') -Encoding utf8NoBOM
'# fixture' | Set-Content -LiteralPath (Join-Path $fakeMios 'usr/share/mios/windows/portal/Register-MiOSPortalHome.ps1')
'// fixture' | Set-Content -LiteralPath (Join-Path $fakeMios 'usr/share/mios/windows/portal/mios-portal-home.cs')

# The same checkout after the port, as Windows holds it: links with nothing behind them ('link'), or without symlink
# support text files that hold the link's target ('text').
$ported = @{ link = Join-Path $scratch 'MiOS-link'; text = Join-Path $scratch 'MiOS-text' }
foreach ($shape in $ported.Keys) {
    Copy-Item -LiteralPath $fakeMios -Destination $ported[$shape] -Recurse
    foreach ($t in @(@($packerRel, '../../bin/miosd'), @('usr/libexec/mios/win/xbox/render_spec.py', '../../../../bin/mios-install'))) {
        $f = Join-Path $ported[$shape] $t[0]
        Remove-Item -LiteralPath $f
        if ($shape -eq 'link') { & ln -s $t[1] $f } else { [IO.File]::WriteAllText($f, $t[1]) }
    }
}
# A wsl.exe whose one distro has the two programs. MIOS_FAKE_WSL_OLD names one that does not know its tool yet. C:\...
# paths cannot exist here, so the probe maps /x to /mnt/x and this maps it back.
$wslDir = Join-Path $scratch 'wslbin'
New-StubExe (Join-Path $wslDir 'wsl.exe') (@'
[ "$*" = "-l -q" ] && { echo podman-MiOS-DEV; exit 0; }
echo "$*" >> "$MIOS_FAKE_WSL_LOG"
[ "$1 $2 $3" = "-d podman-MiOS-DEV --exec" ] || exit 90
shift 3
if [ "$1" = /usr/bin/env ]; then root=${2#MIOS_ROOT=/mnt}; [ "$root" != "$2" ] || exit 91; shift 2; fi
case "$1 $3" in
    /usr/bin/miosd*) tool=mios-portal-winpack real='PACKER';;
    /usr/bin/mios-install*) tool=render_spec.py real='RENDER';;
    *) exit 127;;
esac
[ "$2" = run ] && [ "${1##*/}" != "$MIOS_FAKE_WSL_OLD" ] || { echo "unknown verb" >&2; exit 2; }
if [ $# = 2 ]; then echo some-tool; echo $tool; exit 0; fi
[ "$3" = $tool ] && [ -f "$root/usr/share/mios/windows/portal/mios-portal-home.cs" ] || exit 92
shift 3
n=$#
while [ $n -gt 0 ]; do set -- "$@" "${1#/mnt}"; shift; n=$((n - 1)); done
exec REALPY "$real" "$@"
'@).Replace('REALPY', (Get-Command $python -CommandType Application | Select-Object -First 1).Source).Replace(
    'PACKER', (Join-Path $fakeMios $packerRel)).Replace('RENDER', (Join-Path $fakeMios 'usr/libexec/mios/win/xbox/render_spec.py'))

# One Install-MiosPortalApp run in a fresh or reused fake Windows tree. Registry state is passed
# in and out so a later run (e.g. enable = false) sees what an earlier run wrote.
function Invoke-PortalProbe {
    param([string]$Definition, [string]$Root, [hashtable]$Toml = @{}, [string]$Mode = 'ok', [string]$Version = '140.0',
          [hashtable]$Registry = $null, [string]$MiosRoot = $fakeMios, [ValidateSet('present', 'installable', 'missing')][string]$Pil = 'present',
          [ValidateSet('ok', 'fail', 'none')][string]$Csc = 'ok',
          [switch]$PortalHome, [bool]$DevMode = $true, [bool]$Elevated = $true, [switch]$Machine, [bool]$Layout = $false, [int]$RegisterExit = 0, [string]$Render = 'ok',
          [switch]$Wsl, [string]$WslOld = '')
    $saved = @{}
    foreach ($n in @('APPDATA', 'LOCALAPPDATA', 'MIOS_FAKE_PACKER', 'MIOS_FAKE_FX_VERSION', 'MIOS_FAKE_PACKER_LOG', 'WINDIR',
                     'MIOS_FAKE_PIL_FILE', 'MIOS_FAKE_PIP', 'MIOS_FAKE_PY_LOG', 'MIOS_FAKE_CSC', 'MIOS_FAKE_CSC_LOG',
                     'MIOS_FAKE_RENDER_LOG', 'MIOS_FAKE_RENDER', 'MIOS_FAKE_HOME_DIR', 'ProgramFiles', 'ProgramW6432', 'ProgramFiles(x86)', 'MIOS_FAKE_INST',
                     'PATH', 'MIOS_FAKE_WSL_LOG', 'MIOS_FAKE_WSL_OLD')) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    if ($null -eq $Registry) { $Registry = @{} }
    $probeState = @{ ok = [Collections.Generic.List[string]]::new(); warn = [Collections.Generic.List[string]]::new(); fail = [Collections.Generic.List[string]]::new(); reg = $Registry }
    try {
        $env:LOCALAPPDATA = Join-Path $Root 'LocalAppData'; $env:APPDATA = Join-Path $Root 'AppData'
        foreach ($n in @('ProgramW6432', 'ProgramFiles(x86)')) { [Environment]::SetEnvironmentVariable($n, $null, 'Process') }
        $env:ProgramFiles = Join-Path $Root 'ProgramFiles'
        $env:MIOS_FAKE_INST = if ($Machine) { '%ProgramFiles%\MiOS Portal' } else { '' }
        $env:MIOS_FAKE_PACKER = $Mode; $env:MIOS_FAKE_FX_VERSION = $Version; $env:MIOS_FAKE_PACKER_LOG = Join-Path $Root 'packer-calls.log'
        foreach ($d in @($env:LOCALAPPDATA, $env:APPDATA)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        $env:MIOS_FAKE_PIL_FILE = Join-Path $Root 'pil-present'; $env:MIOS_FAKE_PY_LOG = Join-Path $Root 'python-calls.log'
        if ($Pil -eq 'present') { [IO.File]::WriteAllText($env:MIOS_FAKE_PIL_FILE, '') } else { Remove-Item -LiteralPath $env:MIOS_FAKE_PIL_FILE -Force -ErrorAction SilentlyContinue }
        $env:MIOS_FAKE_PIP = if ($Pil -eq 'installable') { 'ok' } else { 'broken' }
        $env:WINDIR = if ($Csc -eq 'none') { $noCscWin } else { $fakeWin }
        $env:MIOS_FAKE_CSC = $Csc; $env:MIOS_FAKE_CSC_LOG = Join-Path $Root 'csc-calls.log'
        $env:MIOS_FAKE_RENDER_LOG = Join-Path $Root 'render-calls.log'; $env:MIOS_FAKE_RENDER = $Render
        $env:MIOS_FAKE_HOME_DIR = Join-Path $Root 'PortalHome'; $registerLog = Join-Path $Root 'register-calls.log'
        if ($Layout) { New-Item -ItemType Directory -Path $env:MIOS_FAKE_HOME_DIR -Force | Out-Null; [IO.File]::WriteAllText((Join-Path $env:MIOS_FAKE_HOME_DIR 'AppxManifest.xml'), '<Package/>') }
        $env:MIOS_FAKE_WSL_LOG = Join-Path $Root 'wsl-calls.log'; $env:MIOS_FAKE_WSL_OLD = $WslOld
        if ($Wsl) { $env:PATH = $wslDir + [IO.Path]::PathSeparator + $env:PATH }
        $MiosRepoDir = $MiosRoot
        $MiosBootstrapShadow = $repoRoot
        function Log-Ok { param([string]$Message) $probeState.ok.Add($Message) }
        function Log-Warn { param([string]$Message) $probeState.warn.Add($Message) }
        function Log-Fail { param([string]$Message) $probeState.fail.Add($Message) }
        function Write-Log { param([string]$M) }
        function Get-MiosTomlValue {
            param($Section, $Key, $Default)
            $k = "$Section|$Key"
            if ($Toml.ContainsKey($k)) { return $Toml[$k] }
            switch ($k) {
                'portal_app|python' { return @($fakePy) }
                'portal_app|wsl_fallback' { return [bool]$Wsl }
                'portal_app|start_timeout_s' { return 20 }
                'portal_app|gaming_home' { return [bool]$PortalHome }
                default { return $Default }
            }
        }
        . ([scriptblock]::Create($Definition))
        if ($Wsl) { function ConvertTo-MiosPortalWslPath { param([string]$Path) "/mnt$Path" } }
        # Fake registry (HKCU-relative keys -> @{ name = value }) and shortcut (.lnk = JSON) layers.
        function Get-MiosPortalRegValue { param([string]$Key, [AllowEmptyString()][string]$Name) if ($probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key][$Name] } }
        function Set-MiosPortalRegValue { param([string]$Key, [AllowEmptyString()][string]$Name, [AllowEmptyString()][string]$Value)
            if (-not $probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key] = @{} }; $probeState.reg[$Key][$Name] = $Value }
        function Remove-MiosPortalRegValue { param([string]$Key, [string]$Name) if ($probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key].Remove($Name) } }
        function Remove-MiosPortalRegKey { param([string]$Key) foreach ($k in @($probeState.reg.Keys)) { if ($k -eq $Key -or $k.StartsWith("$Key\")) { $probeState.reg.Remove($k) } } }
        function Test-MiosDeveloperMode { $DevMode }
        function Test-MiosElevated { $Elevated }
        function Invoke-MiosPortalHomeRegister { param([string]$Script, [string[]]$Arguments) Add-Content -LiteralPath $registerLog -Value ("$Script " + ($Arguments -join ' ')); $RegisterExit }
        function Get-MiosPortalShortcutTarget { param([string]$Path) try { (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).target } catch { '' } }
        function New-MiosPortalShortcut { param([string]$Path, [string]$Target, [string]$Arguments, [string]$WorkingDirectory, [string]$Icon, [string]$Description, [string]$AppUserModelId)
            [IO.File]::WriteAllText($Path, ([ordered]@{ target = $Target; args = $Arguments; wd = $WorkingDirectory; icon = $Icon; aumid = $AppUserModelId } | ConvertTo-Json)) }
        $err = $null
        try { Install-MiosPortalApp } catch { $err = $_.Exception.Message }
        $calls = Join-Path $Root 'packer-calls.log'
        $read = { param($f) if (Test-Path -LiteralPath $f) { @(Get-Content -LiteralPath $f) } else { @() } }
        [pscustomobject]@{
            error = $err; ok = ($probeState.ok -join "`n"); warn = ($probeState.warn -join "`n"); fail = ($probeState.fail -join "`n"); reg = $probeState.reg
            calls = (& $read $calls); pycalls = (& $read $env:MIOS_FAKE_PY_LOG); csccalls = (& $read $env:MIOS_FAKE_CSC_LOG)
            rendercalls = @(& $read $env:MIOS_FAKE_RENDER_LOG); registercalls = @(& $read $registerLog)
            wslcalls = @(& $read $env:MIOS_FAKE_WSL_LOG)
        }
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
    }
}

function Get-P([string]$Root) {
    $inst = Join-Path $Root 'LocalAppData/Programs/MiOS Portal'
    @{ inst = $inst; exe = Join-Path $inst 'firefox.exe'; marker = Join-Path $inst '.mios-portal-app.json'; prev = "$inst.mios-previous"
       state = Join-Path $Root 'LocalAppData/MiOS/portal-app'; lnk = Join-Path $Root 'AppData/Microsoft/Windows/Start Menu/Programs/MiOS Portal.lnk'
       profile = Join-Path $Root 'AppData/MiOS Portal/Profile'
       bin = Join-Path $Root 'LocalAppData/MiOS/portal-app/bin'; launcher = Join-Path $Root 'LocalAppData/MiOS/portal-app/bin/mios-portal-open.exe'
       launcherCfg = Join-Path $Root 'LocalAppData/MiOS/portal-app/bin/mios-portal-open.json' }
}
function Get-ExeVersion([string]$Exe) { if (Test-Path -LiteralPath $Exe) { if ((Get-Content -LiteralPath $Exe -Raw) -match 'Firefox ([0-9.]+)') { $Matches[1] } } }
function Get-Lnk([string]$Path) { if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } }
function Get-StagingLeft([string]$Root) { @(Get-ChildItem -LiteralPath (Get-P $Root).state -Directory -ErrorAction SilentlyContinue | Where-Object Name -like 'build-*').Count }
$smi = 'Software\Clients\StartMenuInternet\MiOS Portal'
$cls = 'Software\Classes\MiOSPortalHTML'
$foreignLnk = '{ "target": "C:\\MiOS\\mios-portal-frameless\\mios-portal-frameless.exe" }'

# Scenarios shared by the positive cases and the mutants: each returns $true when the behaviour holds.
function Test-MachineWide([string]$Def, [string]$Root) {
    # install_dir under Program Files: an unelevated run installs nothing and says to run as administrator; an elevated
    # run installs there and the shortcut starts that one app folder.
    $inst = Join-Path $Root 'ProgramFiles/MiOS Portal'; $exe = Join-Path $inst 'firefox.exe'
    $u = Invoke-PortalProbe $Def (Join-Path $Root 'user') -Machine -Elevated $false
    $uInst = Join-Path $Root 'user/ProgramFiles/MiOS Portal'
    $refused = ($null -eq $u.error -and $u.warn -match 'run the installer as administrator' -and -not (Test-Path -LiteralPath $uInst) -and
                -not (Test-Path -LiteralPath (Join-Path $Root 'user/LocalAppData/Programs/MiOS Portal')))
    $a = Invoke-PortalProbe $Def (Join-Path $Root 'admin') -Machine -Elevated $true
    $aInst = Join-Path $Root 'admin/ProgramFiles/MiOS Portal'
    $lnk = Get-Lnk (Join-Path $Root 'admin/AppData/Microsoft/Windows/Start Menu/Programs/MiOS Portal.lnk')
    $installed = ($null -eq $a.error -and (Get-ExeVersion (Join-Path $aInst 'firefox.exe')) -eq '140.0' -and $lnk.target -eq (Join-Path $aInst 'firefox.exe') -and
                  -not (Test-Path -LiteralPath (Join-Path $Root 'admin/LocalAppData/Programs/MiOS Portal')))
    return ($refused -and $installed)
}
function Test-MachineDirRule([string]$Def) {
    # Inside %ProgramFiles% is machine-wide; the folder itself, a look-alike sibling and LocalAppData are not.
    . ([scriptblock]::Create($Def))
    $saved = $env:ProgramFiles
    try {
        $env:ProgramFiles = Join-Path $scratch 'pf-rule/Program Files'
        return ((Test-MiosPortalMachineDir -Dir (Join-Path $env:ProgramFiles 'MiOS Portal')) -and
                -not (Test-MiosPortalMachineDir -Dir ($env:ProgramFiles + ' (Other)/MiOS Portal')) -and
                -not (Test-MiosPortalMachineDir -Dir (Join-Path $scratch 'pf-rule/LocalAppData/Programs/MiOS Portal')))
    } finally { $env:ProgramFiles = $saved }
}
function Test-PortalHome([string]$Def, [string]$Root) {
    # elevated + Developer Mode: rendered from the built manifest at this host's install folder, then laid out,
    # registered, made the home (-SetHome) and guarded (-InstallGuard) in one register call without -RegisterOnly
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root -PortalHome
    $cfg = Join-Path $p.state 'portal-home.json'
    return ($null -eq $r.error -and -not $r.fail -and $r.rendercalls.Count -eq 1 -and
        $r.rendercalls[0] -match ("--portal-home-config {0} --pack .+build-[0-9]+-1 --portal-dir {1}$" -f [regex]::Escape($cfg), [regex]::Escape($p.inst)) -and
        $r.registercalls.Count -eq 1 -and $r.registercalls[0] -match '-SetHome -InstallGuard$' -and $r.registercalls[0] -notmatch 'RegisterOnly' -and
        $r.registercalls[0] -match ([regex]::Escape("-ConfigPath $cfg -PortalDir $($p.inst) -LauncherSource ")) -and $r.ok -match 'MiOS Portal home registered')
}
function Test-PortalHomeRefusals([string]$Def, [string]$Root) {
    # not elevated with no layout, Developer Mode off, gaming_home = false: no register call; a failing register is a failure
    $a = Invoke-PortalProbe $Def (Join-Path $Root 'a') -PortalHome -Elevated $false
    $b = Invoke-PortalProbe $Def (Join-Path $Root 'b') -PortalHome -DevMode $false
    $c = Invoke-PortalProbe $Def (Join-Path $Root 'c')
    $d = Invoke-PortalProbe $Def (Join-Path $Root 'd') -PortalHome -RegisterExit 3
    $e = Invoke-PortalProbe $Def (Join-Path $Root 'e') -PortalHome -Elevated $false -Layout $true
    return ($a.registercalls.Count -eq 0 -and $a.warn -match 'not elevated' -and
        $b.registercalls.Count -eq 0 -and $b.rendercalls.Count -eq 0 -and $b.warn -match 'Developer Mode is off' -and
        $c.registercalls.Count -eq 0 -and $c.rendercalls.Count -eq 0 -and
        $d.fail -match 'exited 3' -and $d.ok -notmatch 'MiOS Portal home registered' -and
        $e.registercalls.Count -eq 1 -and $e.registercalls[0] -match '-SetHome -InstallGuard -RegisterOnly$')
}
function Test-Idempotent([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root
    $old = [datetime]::new(2001, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    [IO.File]::SetLastWriteTimeUtc($p.exe, $old); [IO.File]::SetLastWriteTimeUtc($p.marker, $old)
    $r = Invoke-PortalProbe $Def $Root
    ($null -eq $r.error) -and ($r.ok -match 'already current') -and ([IO.File]::GetLastWriteTimeUtc($p.exe) -eq $old) -and
        ([IO.File]::GetLastWriteTimeUtc($p.marker) -eq $old) -and -not (Test-Path -LiteralPath $p.prev) -and (Get-StagingLeft $Root) -eq 0
}
function Test-BuildFailKeepsPrevious([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root -Version '140.0'
    $before = (Get-FileHash -LiteralPath $p.exe).Hash
    $r = Invoke-PortalProbe $Def $Root -Mode 'build-fail' -Version '141.0'
    ($null -eq $r.error) -and ((Get-FileHash -LiteralPath $p.exe).Hash -eq $before) -and ($r.fail -match 'build failed .*exit 3') -and
        ($r.ok -notmatch 'installed in') -and (Get-StagingLeft $Root) -eq 0 -and -not (Test-Path -LiteralPath $p.prev)
}
function Test-VerifyFailNoSwap([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root -Version '140.0'
    $r = Invoke-PortalProbe $Def $Root -Mode 'verify-fail' -Version '141.0'
    ($null -eq $r.error) -and ((Get-ExeVersion $p.exe) -eq '140.0') -and ($r.fail -match 'verify failed') -and (Get-StagingLeft $Root) -eq 0
}
function Test-IdentityProbeRollsBack([string]$Def, [string]$Root) {
    # The new build exits 0 but does not load the MiOS application.ini identity: the probe refuses it.
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root -Version '140.0'
    $r = Invoke-PortalProbe $Def $Root -Mode 'noidentity' -Version '141.0'
    ($null -eq $r.error) -and ((Get-ExeVersion $p.exe) -eq '140.0') -and ($r.fail -match 'did not start') -and ($r.ok -notmatch 'installed in')
}
function Test-StartFailRollsBack([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root -Version '140.0'
    $r = Invoke-PortalProbe $Def $Root -Mode 'nostart' -Version '141.0'
    ($null -eq $r.error) -and ((Get-ExeVersion $p.exe) -eq '140.0') -and ($r.fail -match 'did not start .*previous install is restored') -and
        ((Get-ExeVersion (Join-Path $p.state 'failed-app/firefox.exe')) -eq '141.0') -and -not (Test-Path -LiteralPath $p.prev)
}
function Test-ForeignDirRefused([string]$Def, [string]$Root) {
    $p = Get-P $Root
    New-Item -ItemType Directory -Path $p.inst -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $p.inst 'someone-elses.txt'), 'keep me')
    $r = Invoke-PortalProbe $Def $Root
    ($null -eq $r.error) -and ($r.fail -match 'not created by MiOS') -and ([IO.File]::ReadAllText((Join-Path $p.inst 'someone-elses.txt')) -eq 'keep me') -and
        -not (Test-Path -LiteralPath $p.exe) -and -not (Test-Path -LiteralPath $p.prev)
}
function Test-ForeignShortcutBackedUp([string]$Def, [string]$Root) {
    $p = Get-P $Root
    New-Item -ItemType Directory -Path (Split-Path $p.lnk) -Force | Out-Null
    [IO.File]::WriteAllText($p.lnk, $foreignLnk)
    $r = Invoke-PortalProbe $Def $Root
    $bk = Join-Path $p.state 'shortcut-backup/MiOS Portal.lnk'
    $null = Invoke-PortalProbe $Def $Root   # a second run must keep the backup and the record of it
    $installed = ((Get-Lnk $p.lnk).target -eq $p.exe) -and (Test-Path -LiteralPath $bk) -and ([IO.File]::ReadAllText($bk) -eq $foreignLnk) -and ($r.warn -match 'backed up')
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' }
    $installed -and ($null -eq $off.error) -and (Test-Path -LiteralPath $p.lnk) -and ([IO.File]::ReadAllText($p.lnk) -eq $foreignLnk) -and -not (Test-Path -LiteralPath $bk)
}
function Test-DisableRemovesOnlyOurs([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $reg = @{ 'Software\Clients\StartMenuInternet\Firefox-308046B0AF4A39CB' = @{ '' = 'Firefox' }; 'Software\RegisteredApplications' = @{ 'Firefox-308046B0AF4A39CB' = 'Software\Clients\StartMenuInternet\Firefox-308046B0AF4A39CB\Capabilities' } }
    $sibling = Join-Path $Root 'LocalAppData/Programs/Other App'; New-Item -ItemType Directory -Path $sibling -Force | Out-Null
    $r = Invoke-PortalProbe $Def $Root -Registry $reg
    [IO.File]::WriteAllText((Join-Path $p.profile 'prefs.js'), 'user data')
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' } -Registry $r.reg
    ($null -eq $off.error) -and -not (Test-Path -LiteralPath $p.inst) -and -not (Test-Path -LiteralPath $p.lnk) -and
        -not $off.reg.ContainsKey($smi) -and -not $off.reg.ContainsKey("$smi\Capabilities") -and -not $off.reg.ContainsKey($cls) -and
        -not $off.reg['Software\RegisteredApplications'].ContainsKey('MiOS Portal') -and $off.reg['Software\RegisteredApplications'].ContainsKey('Firefox-308046B0AF4A39CB') -and
        $off.reg.ContainsKey('Software\Clients\StartMenuInternet\Firefox-308046B0AF4A39CB') -and -not $off.reg['Software\Mozilla\Firefox\TaskBarIDs'].Count -and
        (Test-Path -LiteralPath (Join-Path $p.profile 'prefs.js')) -and (Test-Path -LiteralPath $sibling) -and -not (Test-Path -LiteralPath (Join-Path $p.state 'install-state.json')) -and
        ($off.ok -match 'MiOS Portal app removed')
}
function Test-DisableRegistryOwnership([string]$Def, [string]$Root) {
    # Someone else took over the names after MiOS registered them: enable = false must leave their entries.
    $r = Invoke-PortalProbe $Def $Root
    $r.reg[$smi].Remove('MiOSOwned'); $r.reg['Software\RegisteredApplications']['MiOS Portal'] = 'Software\Other\Capabilities'
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' } -Registry $r.reg
    ($null -eq $off.error) -and $off.reg.ContainsKey($smi) -and $off.reg.ContainsKey("$smi\shell\open\command") -and
        ($off.reg['Software\RegisteredApplications']['MiOS Portal'] -eq 'Software\Other\Capabilities') -and -not $off.reg.ContainsKey($cls)
}
function Test-DisableKeepsForeignShortcut([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $null = Invoke-PortalProbe $Def $Root
    [IO.File]::WriteAllText($p.lnk, $foreignLnk)   # replaced by someone else after MiOS installed
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' }
    ($null -eq $off.error) -and (Test-Path -LiteralPath $p.lnk) -and ([IO.File]::ReadAllText($p.lnk) -eq $foreignLnk) -and ($off.warn -match 'does not point at the MiOS Portal app')
}
function Test-DisableKeepsForeignDir([string]$Def, [string]$Root) {
    # No install record: the SSOT install_dir names a folder MiOS never created.
    $p = Get-P $Root
    New-Item -ItemType Directory -Path $p.inst -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $p.inst 'firefox.exe'), 'a user-installed browser')
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false'; 'desktop.portal.gecko.windows|install_dir' = '%LOCALAPPDATA%\Programs\MiOS Portal'; 'desktop.portal.gecko.windows|shortcut_name' = 'MiOS Portal' }
    ($null -eq $off.error) -and (Test-Path -LiteralPath (Join-Path $p.inst 'firefox.exe')) -and ($off.warn -match 'not created by MiOS')
}
function Test-ForeignRegKeyKept([string]$Def, [string]$Root) {
    # A StartMenuInternet key of the same name that MiOS did not create: install neither stamps nor rewrites it,
    # and enable = false then leaves it.
    $reg = @{ $smi = @{ '' = 'Someone Else'; 'Vendor' = 'x' }; "$smi\shell\open\command" = @{ '' = 'C:\other\other.exe' } }
    $r = Invoke-PortalProbe $Def $Root -Registry $reg
    $kept = ($null -eq $r.error) -and ($r.reg[$smi][''] -eq 'Someone Else') -and -not $r.reg[$smi].ContainsKey('MiOSOwned') -and
        ($r.reg["$smi\shell\open\command"][''] -eq 'C:\other\other.exe') -and ($r.warn -match 'browser registration skipped') -and (Test-Path -LiteralPath (Get-P $Root).exe)
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' } -Registry $r.reg
    $kept -and ($null -eq $off.error) -and $off.reg.ContainsKey($smi) -and ($off.reg[$smi]['Vendor'] -eq 'x')
}
function Test-DisableNoRecordRegistry([string]$Def, [string]$Root) {
    # The install record is gone: enable = false still removes the registry entries that carry MiOS's mark.
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root
    Remove-Item -LiteralPath (Join-Path $p.state 'install-state.json')
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false'; 'desktop.portal.gecko.windows|install_dir' = '%LOCALAPPDATA%\Programs\MiOS Portal'; 'desktop.portal.gecko.windows|shortcut_name' = 'MiOS Portal' } -Registry $r.reg
    ($null -eq $off.error) -and -not $off.reg.ContainsKey($smi) -and -not $off.reg.ContainsKey($cls) -and
        -not $off.reg['Software\RegisteredApplications'].ContainsKey('MiOS Portal') -and -not (Test-Path -LiteralPath $p.inst) -and -not (Test-Path -LiteralPath $p.lnk)
}
function Test-WslCommand([string]$Def) {
    . ([scriptblock]::Create($Def))
    $runner = [pscustomobject]@{ Kind = 'wsl'; Exe = 'wsl.exe'; Pre = @('-d', 'MiOS-DEV', '--', 'python3'); Label = 'wsl' }
    $argv = @(Get-MiosPortalPackerCommand -Runner $runner -Packer 'C:\MiOS\usr\libexec\mios\mios-portal-winpack' -Root 'C:\MiOS' -Verb 'build' -Dir 'C:\Users\op\AppData\Local\MiOS\portal-app\build-1')
    $unc = Get-MiosPortalPackerCommand -Runner $runner -Packer '\\srv\share\packer' -Root 'C:\MiOS' -Verb 'build' -Dir 'C:\x'
    (($argv -join '|') -ceq '-d|MiOS-DEV|--|python3|/mnt/c/MiOS/usr/libexec/mios/mios-portal-winpack|build|--out|/mnt/c/Users/op/AppData/Local/MiOS/portal-app/build-1|--root|/mnt/c/MiOS') -and
        ($null -eq $unc) -and ((ConvertTo-MiosPortalWslPath 'M:\') -ceq '/mnt/m')
}
function Test-ProgramCommand([string]$Def) {
    # A ported tool: no shell and no python3, the program by its full path, MIOS_ROOT and every path as /mnt/<drive>.
    . ([scriptblock]::Create($Def))
    $runner = [pscustomobject]@{ Kind = 'program'; Exe = 'wsl.exe'; Pre = @('-d', 'MiOS-DEV', '--exec'); Label = 'wsl'; Program = 'miosd' }
    $argv = @(Get-MiosPortalPackerCommand -Runner $runner -Packer 'M:\usr\libexec\mios\mios-portal-winpack' -Root 'M:\' -Verb 'verify' -Dir 'C:\Users\op\build-1')
    $unc = Get-MiosPortalPackerCommand -Runner $runner -Packer 'C:\MiOS\packer' -Root '\\srv\share' -Verb 'build' -Dir 'C:\x'
    (($argv -join '|') -ceq '-d|MiOS-DEV|--exec|/usr/bin/env|MIOS_ROOT=/mnt/m|/usr/bin/miosd|run|mios-portal-winpack|verify|--dir|/mnt/c/Users/op/build-1|--root|/mnt/m') -and ($null -eq $unc)
}
function Test-PortedTools([string]$Def, [string]$Root) {
    # Both shapes of the ported checkout build, verify, install and set up the home inside the distro; no Windows Python
    # runs and --portal-dir stays the Windows path. A Python checkout never asks the distro for its programs.
    foreach ($shape in @('link', 'text')) {
        $top = Join-Path $Root $shape; $p = Get-P $top
        $r = Invoke-PortalProbe $Def $top -MiosRoot $ported[$shape] -Wsl -PortalHome
        $lead = "-d podman-MiOS-DEV --exec /usr/bin/env MIOS_ROOT=/mnt$($ported[$shape]) /usr/bin"
        $script:portedWhy = "$shape $($r.error) $($r.warn) $($r.fail) $($r.wslcalls -join ' || ')"
        if (-not ($null -eq $r.error -and -not $r.fail -and -not $r.warn -and (Get-ExeVersion $p.exe) -eq '140.0' -and $r.pycalls.Count -eq 0 -and
            $r.calls.Count -eq 2 -and $r.registercalls.Count -eq 1 -and $r.ok -match 'MiOS Portal home registered' -and $r.wslcalls.Count -eq 5 -and
            $r.wslcalls[0] -ceq '-d podman-MiOS-DEV --exec /usr/bin/miosd run' -and $r.wslcalls[3] -ceq '-d podman-MiOS-DEV --exec /usr/bin/mios-install run' -and
            $r.wslcalls[1].StartsWith("$lead/miosd run mios-portal-winpack build --out /mnt") -and $r.wslcalls[2].StartsWith("$lead/miosd run mios-portal-winpack verify --dir /mnt") -and
            $r.wslcalls[4] -cmatch "^$([regex]::Escape("$lead/mios-install run render_spec.py --portal-home-config /mnt$($p.state)/portal-home.json")) --pack /mnt.+build-[0-9]+-1 --portal-dir $([regex]::Escape($p.inst))$")) { return $false }
    }
    $py = Invoke-PortalProbe $Def (Join-Path $Root 'python') -Wsl -PortalHome
    $script:portedWhy = "python checkout: $($py.error) $($py.warn) $($py.fail) $($py.wslcalls -join ' || ')"
    return ($null -eq $py.error -and -not $py.warn -and -not $py.fail -and $py.wslcalls.Count -eq 0 -and $py.calls.Count -eq 2 -and $py.rendercalls.Count -eq 1)
}
function Test-PortedRefusals([string]$Def, [string]$Root) {
    # The distro's program is older than the port: it is named and its tool never started. No WSL: nothing is built.
    $a = Invoke-PortalProbe $Def (Join-Path $Root 'a') -MiosRoot $ported.text -Wsl -PortalHome -WslOld 'miosd'
    $b = Invoke-PortalProbe $Def (Join-Path $Root 'b') -MiosRoot $ported.text -Wsl -PortalHome -WslOld 'mios-install'
    $c = Invoke-PortalProbe $Def (Join-Path $Root 'c') -MiosRoot $ported.text
    $script:portedWhy = "$($a.warn) || $($b.warn) || $($c.warn)"
    return (-not "$($a.error)$($b.error)$($c.error)" -and
        $a.warn -match "/usr/bin/miosd in WSL distro 'podman-MiOS-DEV' is missing or too old to have mios-portal-winpack" -and $a.wslcalls.Count -eq 1 -and $a.calls.Count -eq 0 -and
        $b.warn -match "/usr/bin/mios-install in WSL distro 'podman-MiOS-DEV' is missing or too old to have render_spec.py" -and $b.calls.Count -eq 2 -and
        (Test-Path -LiteralPath (Get-P (Join-Path $Root 'b')).exe) -and $b.rendercalls.Count -eq 0 -and $b.registercalls.Count -eq 0 -and
        $c.warn -match 'runs only in WSL' -and $c.pycalls.Count -eq 0 -and $c.calls.Count -eq 0)
}

function Test-LauncherProgId([string]$Def, [string]$Root) {
    # csc builds the launcher: the ProgID runs it with the one argument Windows passes; StartMenuInternet stays the app.
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root
    ($null -eq $r.error) -and (Test-Path -LiteralPath $p.launcher -PathType Leaf) -and
        ($r.reg["$cls\shell\open\command"][''] -ceq ('"{0}" "%1"' -f $p.launcher)) -and
        ($r.reg["$smi\shell\open\command"][''] -ceq ('"{0}" -app "{1}" -profile "{2}"' -f $p.exe, (Join-Path $p.inst 'browser/application.ini'), $p.profile)) -and
        ($r.ok -match 'link launcher built')
}
function Test-CscMissingFallback([string]$Def, [string]$Root, [string]$Csc = 'none') {
    # No csc (or a failed compile): the ProgID keeps today's -osint command, with a warning; no launcher written.
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root -Csc $Csc
    ($null -eq $r.error) -and -not $r.fail -and (Test-Path -LiteralPath $p.exe) -and
        ($r.reg["$cls\shell\open\command"][''] -ceq ('"{0}" -osint -url "%1"' -f $p.exe)) -and
        ($r.warn -match '-osint -url') -and -not (Test-Path -LiteralPath $p.launcher) -and -not (Test-Path -LiteralPath (Join-Path $p.bin 'mios-portal-open.new.exe'))
}
function Test-LauncherConfig([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root
    $cfg = Get-Content -LiteralPath $p.launcherCfg -Raw | ConvertFrom-Json
    $mark = Get-Content -LiteralPath (Join-Path $p.bin '.mios-portal-app.json') -Raw | ConvertFrom-Json
    $want = (Get-FileHash -LiteralPath $csSource -Algorithm SHA256).Hash.ToLowerInvariant()
    $call = "$($r.csccalls)"
    $first = ($null -eq $r.error) -and ($cfg.exe -ceq $p.exe) -and ($cfg.app_ini -ceq (Join-Path $p.inst 'browser/application.ini')) -and ($cfg.profile_dir -ceq $p.profile) -and
        ((@($cfg.url_schemes) -join '|') -ceq 'http|https') -and ((@($cfg.file_types) -join '|') -ceq '.htm|.html|.xhtml|.shtml|.svg') -and
        (@($cfg.PSObject.Properties.Name) -join '|') -ceq 'exe|app_ini|profile_dir|url_schemes|file_types' -and
        ($mark.installed_by -eq 'mios-bootstrap') -and ($mark.source_sha256 -ceq $want) -and
        @($r.csccalls).Count -eq 1 -and $call -match '/target:winexe' -and $call -match '/r:System\.Runtime\.Serialization\.dll' -and
        $call -match ([regex]::Escape('/out:' + (Join-Path $p.bin 'mios-portal-open.new.exe'))) -and $call -match ([regex]::Escape($csSource)) -and
        -not (Test-Path -LiteralPath (Join-Path $p.bin 'mios-portal-open.new.exe'))
    # A re-run with the same source does not compile again.
    $again = Invoke-PortalProbe $Def $Root
    $first -and ($null -eq $again.error) -and @($again.csccalls).Count -eq 1 -and ($again.reg["$cls\shell\open\command"][''] -ceq ('"{0}" "%1"' -f $p.launcher))
}
function Test-DisableRemovesLauncher([string]$Def, [string]$Root) {
    $p = Get-P $Root
    $r = Invoke-PortalProbe $Def $Root
    $had = (Test-Path -LiteralPath $p.launcher) -and (Test-Path -LiteralPath $p.launcherCfg)
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' } -Registry $r.reg
    $had -and ($null -eq $off.error) -and -not (Test-Path -LiteralPath $p.bin) -and -not $off.reg.ContainsKey("$cls\shell\open\command") -and ($off.ok -match 'removed the link launcher')
}
function Test-ForeignBinKept([string]$Def, [string]$Root) {
    # A bin folder MiOS did not create is never written into or removed; links fall back to -osint.
    $p = Get-P $Root
    New-Item -ItemType Directory -Path $p.bin -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $p.bin 'someone-elses.exe'), 'keep me')
    $r = Invoke-PortalProbe $Def $Root
    $kept = ($null -eq $r.error) -and ($r.reg["$cls\shell\open\command"][''] -match '-osint') -and -not (Test-Path -LiteralPath $p.launcher) -and ($r.warn -match 'not created by MiOS')
    $off = Invoke-PortalProbe $Def $Root @{ 'portal_app|enable' = 'false' } -Registry $r.reg
    $kept -and ($null -eq $off.error) -and ([IO.File]::ReadAllText((Join-Path $p.bin 'someone-elses.exe')) -eq 'keep me')
}
function Test-OpenTargetRules([string]$Def) {
    . ([scriptblock]::Create($Def))
    $S = @('http', 'https'); $T = @('.htm', '.html', '.xhtml', '.shtml', '.svg')
    $dir = Join-Path $scratch 'open-target'; New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $html = Join-Path $dir 'page one.html'; [IO.File]::WriteAllText($html, '<p>x</p>')
    $exe = Join-Path $dir 'tool.exe'; [IO.File]::WriteAllText($exe, 'MZ')
    $upper = Join-Path $dir 'UPPER.HTML'; [IO.File]::WriteAllText($upper, '<p>x</p>')
    $pct = Join-Path $dir 'a%41.html'; [IO.File]::WriteAllText($pct, '<p>x</p>')   # [Uri]::new would name a different file: aA.html
    $v = { param([string[]]$A) Test-MiosPortalOpenTarget -Arguments $A -Schemes $S -Types $T }
    $accept = ((& $v @('https://x/')) -ceq 'https://x/') -and ((& $v @('HTTP://Example.org/a?b=c')) -ceq 'http://example.org/a?b=c') -and
              ((& $v @($html)) -ceq ([Uri]::new($html)).AbsoluteUri) -and ((& $v @($html)) -like 'file:///*page%20one.html') -and
              ((& $v @($upper)) -like 'file:///*UPPER.HTML')
    # A relative path to an EXISTING allowlisted file is still refused (it would resolve against the launcher's cwd), and a
    # 'file' entry in the scheme allowlist does not open a back door around the file-type allowlist.
    $cwd = [Environment]::CurrentDirectory
    try { [Environment]::CurrentDirectory = $dir; $relLeak = Test-MiosPortalOpenTarget -Arguments @('page one.html') -Schemes $S -Types $T } finally { [Environment]::CurrentDirectory = $cwd }
    $fileScheme = Test-MiosPortalOpenTarget -Arguments @(([Uri]::new($exe)).AbsoluteUri) -Schemes @('http', 'https', 'file') -Types $T
    $accept = $accept -and ($null -eq $relLeak) -and ($null -eq $fileScheme)
    $refuse = @(
        @('-foo'), @('x" -profile y'), @('https://x/" -profile y'), @('javascript:alert(1)'), @('ftp://x/'), @("https://x/`n-profile"),
        @("https://x/`tq"), @("https://x/$([char]0x7f)"), @('https://a/', 'https://b/'), @(), @(''), @($exe), @('file:///etc/hosts'),
        @((Join-Path $dir 'missing.html')), @('relative/page.html'), @('--url=https://x/'), @($pct)
    )
    $leaks = @(foreach ($a in $refuse) { $o = & $v $a; if ($null -ne $o) { "[$($a -join ' | ')] -> $o" } })
    $script:openTargetLeaks = $leaks -join '; '
    $accept -and -not $leaks.Count
}
function ConvertFrom-WinArgv([string]$Line) {
    # Reference CommandLineToArgvW split (arguments after the program name): 2n backslashes + " -> n backslashes and
    # a quote toggle; 2n+1 backslashes + " -> n backslashes and a literal "; other backslashes are literal.
    $out = [Collections.Generic.List[string]]::new(); $cur = [Text.StringBuilder]::new(); $inQ = $false; $has = $false; $i = 0
    while ($i -lt $Line.Length) {
        $c = $Line[$i]
        if ($c -eq [char]92) {
            $n = 0; while ($i -lt $Line.Length -and $Line[$i] -eq [char]92) { $n++; $i++ }
            if ($i -lt $Line.Length -and $Line[$i] -eq [char]34) {
                [void]$cur.Append([char]92, [int][math]::Floor($n / 2))
                if ($n % 2) { [void]$cur.Append([char]34); $i++ }
            } else { [void]$cur.Append([char]92, $n) }
            $has = $true; continue
        }
        if ($c -eq [char]34) {
            if ($inQ -and $i + 1 -lt $Line.Length -and $Line[$i + 1] -eq [char]34) { [void]$cur.Append([char]34); $i += 2; continue }
            $inQ = -not $inQ; $has = $true; $i++; continue
        }
        if (-not $inQ -and ($c -eq [char]32 -or $c -eq [char]9)) {
            if ($has) { $out.Add($cur.ToString()); [void]$cur.Clear(); $has = $false }
            $i++; continue
        }
        [void]$cur.Append($c); $has = $true; $i++
    }
    if ($has) { $out.Add($cur.ToString()) }
    return , $out.ToArray()
}
function Test-ArgvRoundTrip([string]$Def) {
    . ([scriptblock]::Create($Def))
    $cases = @(
        @('-app', 'C:\Users\op\AppData\Local\Programs\MiOS Portal\browser\application.ini', '-profile', 'C:\Users\op\AppData\Roaming\MiOS Portal\Profile', '-url', 'https://x/?a=b&c=d'),
        @('a\"b', 'x\\"y', 'trailing\', 'C:\dir with space\', 'two\\', 'say "hi"', '', 'plain', "tab`tx", '\\server\share\x y.html', '"', '\', ' ')
    )
    $bad = @(foreach ($c in $cases) { $line = Join-MiosPortalArgv -Argv $c; $back = ConvertFrom-WinArgv $line
        if ($back.Count -ne $c.Count -or (($back -join "`u{1}") -cne ($c -join "`u{1}"))) { $line } })
    $plain = (Join-MiosPortalArgv -Argv @('-app', 'C:\a\b.ini')) -ceq '-app C:\a\b.ini'
    $script:argvBad = $bad -join ' || '
    $plain -and -not $bad.Count
}
function Test-CSharpRules([string]$Cs, [string]$Def) {
    # The C# launcher cannot be compiled or run on Linux: check its source carries the same rules as the PowerShell
    # mirrors, the argv the task needs, the config keys the installer writes, and only C# 5 syntax.
    $need = @(
        'if (args.Length != 1) return 2;', "a[0] == '-'", "c == '`"'", "c < ' '", "c == '\x7f'",
        'Path.IsPathRooted(a) && File.Exists(a)', "if (full.IndexOf('%') >= 0) return null;", 'Path.GetExtension(full)', 'string.Equals(t, ext, StringComparison.OrdinalIgnoreCase)', 'new Uri(full).AbsoluteUri',
        '!Uri.TryCreate(a, UriKind.Absolute, out u) || u.IsFile', 'string.Equals(s, u.Scheme, StringComparison.OrdinalIgnoreCase)',
        "new char[] { ' ', '\t', '\n', '\v', '`"' }", "sb.Append('\\', bs * 2 + 1)", "sb.Append('\\', bs * 2);",
        'new string[] { "-app", cfg.AppIni, "-profile", cfg.ProfileDir, "-url", url }', 'psi.UseShellExecute = false;'
    )
    $missing = @($need | Where-Object { -not $Cs.Contains($_) })
    $keys = @([regex]::Matches($Cs, '\[DataMember\(Name = "([a-z_]+)"\)\]') | ForEach-Object { $_.Groups[1].Value })
    $installerKeys = if ($Def -match '\$cfg = \[ordered\]@\{ ([^}]*) \}') { @([regex]::Matches($Matches[1], '([a-z_]+) = ') | ForEach-Object { $_.Groups[1].Value }) } else { @() }
    $csharp6 = @('$"', '?.', 'nameof(', ' => ', 'using static') | Where-Object { $Cs.Contains($_) }
    $osint = $Cs -match '"-osint"'
    $script:csharpGaps = "missing: $($missing -join ' ; ') keys: $($keys -join ',') vs $($installerKeys -join ',') c#6: $($csharp6 -join ',')"
    (-not $missing.Count) -and ($keys.Count -eq 5) -and (($keys -join '|') -ceq ($installerKeys -join '|')) -and -not @($csharp6).Count -and -not $osint
}
function Test-PillowInstalled([string]$Def, [string]$Root) {
    # The Python reports Pillow missing, pip installs it, the re-check passes, the build goes ahead.
    $r = Invoke-PortalProbe $Def $Root -Pil 'installable'
    ($null -eq $r.error) -and -not $r.fail -and (Test-Path -LiteralPath (Get-P $Root).exe) -and
        (($r.pycalls -join '|') -ceq '-c import PIL|-m pip install --user pillow|-c import PIL') -and ($r.ok -match 'installing it: .* -m pip install --user pillow') -and
        ($r.ok -match 'Pillow installed') -and $r.calls.Count -eq 2
}
function Test-PillowStillMissingSkips([string]$Def, [string]$Root) {
    $r = Invoke-PortalProbe $Def $Root -Pil 'missing'
    ($null -eq $r.error) -and ($r.calls.Count -eq 0) -and -not (Test-Path -LiteralPath (Get-P $Root).exe) -and
        ($r.warn -match 'still missing') -and ($r.fail -match 'no verified MiOS Portal build')
}
function Test-PillowDisabled([string]$Def, [string]$Root) {
    $r = Invoke-PortalProbe $Def $Root @{ 'portal_app|ensure_pillow' = 'false' } -Pil 'installable'
    ($null -eq $r.error) -and ($r.calls.Count -eq 0) -and -not ($r.pycalls -match 'pip') -and ($r.warn -match 'ensure_pillow = false') -and
        -not (Test-Path -LiteralPath (Get-P $Root).exe)
}
function Test-DistroResolution([string]$Def) {
    . ([scriptblock]::Create($Def))
    $exact = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @('Ubuntu', 'MiOS-DEV', 'podman-MiOS-DEV')
    $exactCase = Resolve-MiosPortalWslDistro -Wanted 'mios-dev' -Listed @('MiOS-DEV')
    $suffix = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @('Ubuntu-24.04', 'podman-MiOS-DEV', 'docker-desktop')
    $contains = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @('MiOS-DEV-old')
    $ambig = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @('podman-MiOS-DEV', 'MiOS-DEV-2')
    $none = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @('Ubuntu', 'docker-desktop')
    $empty = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @()
    $utf16 = Resolve-MiosPortalWslDistro -Wanted 'MiOS-DEV' -Listed @("$([char]0xFEFF)p`0o`0d`0m`0a`0n`0-`0M`0i`0O`0S`0-`0D`0E`0V`0`r`0", "`0")
    ($exact.Name -ceq 'MiOS-DEV') -and ($exactCase.Name -ceq 'MiOS-DEV') -and ($suffix.Name -ceq 'podman-MiOS-DEV') -and ($contains.Name -ceq 'MiOS-DEV-old') -and
        ($null -eq $ambig.Name) -and ($ambig.Message -match 'more than one .*podman-MiOS-DEV, MiOS-DEV-2') -and
        ($null -eq $none.Name) -and ($none.Message -match 'WSL lists: Ubuntu, docker-desktop') -and ($null -eq $empty.Name) -and ($empty.Message -match '\(none\)') -and
        ($utf16.Name -ceq 'podman-MiOS-DEV')
}
function Test-WslRunner([string]$Def, [string[]]$Listed, [string]$Want = 'podman-MiOS-DEV') {
    # Get-MiosPortalRunners with a stub wsl.exe on PATH that writes `wsl -l -q` as UTF-16LE (with BOM), like wsl.exe.
    $dir = Join-Path $scratch ('wsl-' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $list = Join-Path $dir 'list.txt'
    [IO.File]::WriteAllText($list, (($Listed -join "`r`n") + "`r`n"), [Text.Encoding]::Unicode)
    New-StubExe (Join-Path $dir 'wsl.exe') ("cat '$list'`n")
    $savedPath = $env:PATH
    try {
        $env:PATH = $dir + [IO.Path]::PathSeparator + $env:PATH
        $warns = [Collections.Generic.List[string]]::new()
        function Log-Warn { param([string]$Message) $warns.Add($Message) }
        function Get-MiosTomlValue { param($Section, $Key, $Default) switch ("$Section|$Key") { 'portal_app|python' { @('mios-no-such-python') } 'portal_app|wsl_fallback' { 'true' } default { $Default } } }
        . ([scriptblock]::Create($Def))
        $runners = @(Get-MiosPortalRunners -Tool (Join-Path $fakeMios $packerRel) -Program 'miosd')
        $script:wslWarn = $warns -join '; '
        if ($Want) { return ($runners.Count -eq 1 -and (($runners[0].Pre -join '|') -ceq "-d|$Want|--|python3") -and $runners[0].Label -ceq "wsl -d $Want") }
        return ($runners.Count -eq 0 -and $script:wslWarn -match 'WSL fallback skipped')
    } finally { $env:PATH = $savedPath }
}

function Test-DefaultsMatchToml([string]$Def) {
    $ssot = & $python -c 'import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],"rb"))["portal_app"]))' (Join-Path $repoRoot 'mios.toml') | ConvertFrom-Json
    $ast = [Management.Automation.Language.Parser]::ParseInput($Def, [ref]$null, [ref]$null)
    $drift = @(); $seen = @()
    foreach ($c in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Get-MiosPortalSetting' }, $true)) {
        $e = $c.CommandElements; $key = $null; $dflt = $null
        for ($i = 1; $i -lt $e.Count - 1; $i++) {
            if ($e[$i] -is [Management.Automation.Language.CommandParameterAst] -and $e[$i].ParameterName -eq 'Key') { $key = $e[$i + 1].SafeGetValue() }
            if ($e[$i] -is [Management.Automation.Language.CommandParameterAst] -and $e[$i].ParameterName -eq 'Default') { $dflt = $e[$i + 1].SafeGetValue() }
        }
        $seen += $key
        $want = $ssot.$key
        if ($null -eq $want) { $drift += "$key missing from mios.toml"; continue }
        $a = (@($dflt) | ForEach-Object { "$_" }) -join '|'; $b = (@($want) | ForEach-Object { "$_" }) -join '|'
        if ($a -cne $b) { $drift += "$key code '$a' vs toml '$b'" }
    }
    foreach ($k in $ssot.PSObject.Properties.Name) { if ($seen -notcontains $k) { $drift += "mios.toml [portal_app].$k is never read" } }
    $script:defaultDrift = $drift -join '; '
    return ($seen.Count -gt 0 -and $drift.Count -eq 0)
}

Write-Host '==========================================================' -ForegroundColor Cyan
Write-Host '  Windows MiOS Portal App (install-host-tools.ps1)' -ForegroundColor Cyan
Write-Host '==========================================================' -ForegroundColor Cyan
try {
    Write-Host "`n[1] fresh install" -ForegroundColor Yellow
    $root = Join-Path $scratch 'fresh'; $p = Get-P $root
    $r = Invoke-PortalProbe $definition $root
    Assert-Condition 'run completes without error or failure' ($null -eq $r.error -and -not $r.fail) "$($r.error) $($r.fail)"
    Assert-Condition 'packer ran build then verify on the same staging folder with --root <MiOS checkout>' (
        $r.calls.Count -eq 2 -and $r.calls[0] -match "^build --out (.+build-[0-9]+-1) --root $([regex]::Escape($fakeMios))$" -and $r.calls[1] -ceq ("verify --dir {0} --root {1}" -f $Matches[1], $fakeMios)) ($r.calls -join ' || ')
    Assert-Condition 'app folder installed at the manifest install_dir with the MiOS marker' ((Get-ExeVersion $p.exe) -eq '140.0' -and (Get-Content -LiteralPath $p.marker -Raw | ConvertFrom-Json).installed_by -eq 'mios-bootstrap')
    Assert-Condition 'staging build folder cleaned, no previous copy left' ((Get-StagingLeft $root) -eq 0 -and -not (Test-Path -LiteralPath $p.prev))
    $lnk = Get-Lnk $p.lnk
    Assert-Condition 'Start Menu shortcut -> <install>\firefox.exe -app "<install>\browser\application.ini" -profile "<profile>"' ($lnk.target -eq $p.exe -and $lnk.args -ceq ('-app "{0}" -profile "{1}"' -f (Join-Path $p.inst 'browser/application.ini'), $p.profile)) ($lnk | ConvertTo-Json -Compress)
    Assert-Condition 'shortcut carries AppUserModelID MiOS.Portal, the packed icon and the install folder' ($lnk.aumid -ceq 'MiOS.Portal' -and $lnk.icon -ceq ((Join-Path $p.inst 'browser/chrome/icons/default/main-window.ico') + ',0') -and $lnk.wd -eq $p.inst)
    Assert-Condition 'no -no-remote (a -profile instance coexists with a stock Firefox)' ($lnk.args -notmatch 'no-remote')
    Assert-Condition 'profile folder created' (Test-Path -LiteralPath $p.profile -PathType Container)
    Assert-Condition 'StartMenuInternet client key: name, MiOS mark, open command' ($r.reg[$smi][''] -eq 'MiOS Portal' -and $r.reg[$smi]['MiOSOwned'] -eq 'mios-bootstrap' -and
        $r.reg["$smi\shell\open\command"][''] -ceq ('"{0}" -app "{1}" -profile "{2}"' -f $p.exe, (Join-Path $p.inst 'browser/application.ini'), $p.profile))
    Assert-Condition 'Capabilities: http/https and .html -> MiOSPortalHTML, StartMenu points back' ($r.reg["$smi\Capabilities\URLAssociations"]['https'] -eq 'MiOSPortalHTML' -and
        $r.reg["$smi\Capabilities\URLAssociations"]['http'] -eq 'MiOSPortalHTML' -and $r.reg["$smi\Capabilities\FileAssociations"]['.html'] -eq 'MiOSPortalHTML' -and $r.reg["$smi\Capabilities\StartMenu"]['StartMenuInternet'] -eq 'MiOS Portal')
    Assert-Condition 'ProgID opens URLs through the MiOS link launcher ("<launcher>" "%1") and carries the AppUserModelID' ($r.reg["$cls\shell\open\command"][''] -ceq ('"{0}" "%1"' -f $p.launcher) -and $r.reg["$cls\Application"]['AppUserModelId'] -eq 'MiOS.Portal')
    Assert-Condition 'RegisteredApplications lists the Portal' ($r.reg['Software\RegisteredApplications']['MiOS Portal'] -eq "$smi\Capabilities")
    Assert-Condition 'TaskBarIDs maps the EXPANDED install folder to the AppUserModelID' ($r.reg['Software\Mozilla\Firefox\TaskBarIDs'][$p.inst] -eq 'MiOS.Portal')
    Assert-Condition 'default browser NOT forced (no UserChoice / Associations write)' (-not @($r.reg.Keys | Where-Object { $_ -match 'UserChoice|Shell\\Associations' }).Count)
    Assert-Condition 'install state recorded' (Test-Path -LiteralPath (Join-Path $p.state 'install-state.json'))

    Write-Host "`n[1b] machine-wide install (Program Files)" -ForegroundColor Yellow
    Assert-Condition 'install_dir under Program Files: unelevated run refuses, elevated run installs there' (Test-MachineWide $definition (Join-Path $scratch 'machine'))
    Assert-Condition 'machine-wide means inside a Program Files folder only' (Test-MachineDirRule $definition)

    Write-Host "`n[2] re-run, upgrade" -ForegroundColor Yellow
    Assert-Condition 'idempotent re-run: nothing rewritten, logged as already current' (Test-Idempotent $definition (Join-Path $scratch 'idem'))
    $root = Join-Path $scratch 'upgrade'; $p = Get-P $root
    $null = Invoke-PortalProbe $definition $root -Version '140.0'
    $r = Invoke-PortalProbe $definition $root -Version '141.0'
    Assert-Condition 'upgrade swaps in the new build and drops the previous copy after it starts' ($null -eq $r.error -and (Get-ExeVersion $p.exe) -eq '141.0' -and -not (Test-Path -LiteralPath $p.prev) -and $r.ok -match 'installed in .*141\.0')

    Write-Host "`n[3] failures leave the previous install working" -ForegroundColor Yellow
    Assert-Condition 'packer exits non-zero: previous install byte-identical, error logged, staging cleaned' (Test-BuildFailKeepsPrevious $definition (Join-Path $scratch 'buildfail'))
    Assert-Condition 'verify fails: no swap' (Test-VerifyFailNoSwap $definition (Join-Path $scratch 'verifyfail'))
    Assert-Condition 'new build does not start: previous restored, failed build kept for inspection' (Test-StartFailRollsBack $definition (Join-Path $scratch 'nostart'))
    Assert-Condition 'new build exits 0 without the MiOS app identity (-app ini): refused, previous kept' (Test-IdentityProbeRollsBack $definition (Join-Path $scratch 'noidentity'))
    $root = Join-Path $scratch 'nostart-fresh'; $p = Get-P $root
    $r = Invoke-PortalProbe $definition $root -Mode 'nostart'
    Assert-Condition 'first install that does not start: nothing left installed, no shortcut' ($null -eq $r.error -and -not (Test-Path -LiteralPath $p.inst) -and -not (Test-Path -LiteralPath $p.lnk) -and $r.fail -match 'nothing installed')
    Assert-Condition 'a foreign folder at install_dir is never touched' (Test-ForeignDirRefused $definition (Join-Path $scratch 'foreign-dir'))
    $root = Join-Path $scratch 'nopacker'
    $r = Invoke-PortalProbe $definition $root -MiosRoot (Join-Path $scratch 'empty-mios')
    Assert-Condition 'no packer in the MiOS checkout: warning, nothing written' ($null -eq $r.error -and $r.warn -match 'packer .* is not in the MiOS checkout' -and -not (Test-Path -LiteralPath (Join-Path $root 'LocalAppData/MiOS')))
    $root = Join-Path $scratch 'nopython'
    $r = Invoke-PortalProbe $definition $root @{ 'portal_app|python' = @('mios-no-such-python') }
    Assert-Condition 'no Python and no WSL fallback: warning, nothing written' ($null -eq $r.error -and $r.warn -match 'no Python' -and -not (Test-Path -LiteralPath (Join-Path $root 'LocalAppData/MiOS')))

    Write-Host "`n[4] shortcut ownership" -ForegroundColor Yellow
    Assert-Condition 'a "MiOS Portal" shortcut pointing elsewhere is backed up, replaced, and restored by enable = false' (Test-ForeignShortcutBackedUp $definition (Join-Path $scratch 'foreign-lnk'))
    Assert-Condition 'enable = false leaves a shortcut that no longer points at MiOS''s exe' (Test-DisableKeepsForeignShortcut $definition (Join-Path $scratch 'off-foreign-lnk'))

    Write-Host "`n[5] [portal_app].enable = false" -ForegroundColor Yellow
    Assert-Condition 'removes install folder, shortcut, MiOS registry entries and state; keeps profile, sibling apps and foreign registry entries' (Test-DisableRemovesOnlyOurs $definition (Join-Path $scratch 'off'))
    Assert-Condition 'keeps registry entries someone else took over' (Test-DisableRegistryOwnership $definition (Join-Path $scratch 'off-reg'))
    Assert-Condition 'without an install record, a foreign folder at the SSOT install_dir is kept' (Test-DisableKeepsForeignDir $definition (Join-Path $scratch 'off-foreign-dir'))
    Assert-Condition 'a foreign StartMenuInternet key of the same name is never stamped, rewritten or removed' (Test-ForeignRegKeyKept $definition (Join-Path $scratch 'foreign-reg'))
    Assert-Condition 'without an install record, enable = false still removes the MiOS-marked registry entries' (Test-DisableNoRecordRegistry $definition (Join-Path $scratch 'off-norecord'))
    $root = Join-Path $scratch 'off-clean'
    $r = Invoke-PortalProbe $definition $root @{ 'portal_app|enable' = 'false' }
    Assert-Condition 'enable = false on a clean machine: no error, nothing written' ($null -eq $r.error -and $r.ok -match 'nothing to remove' -and $r.calls.Count -eq 0)
    $root = Join-Path $scratch 'noreg'
    $r = Invoke-PortalProbe $definition $root @{ 'portal_app|register_browser' = 'false' }
    Assert-Condition 'register_browser = false: app + shortcut, no browser registration' ($null -eq $r.error -and (Test-Path -LiteralPath (Get-P $root).exe) -and -not $r.reg.ContainsKey($smi) -and -not $r.reg.ContainsKey('Software\RegisteredApplications'))

    Write-Host "`n[6] WSL fallback command line, call site" -ForegroundColor Yellow
    Assert-Condition 'WSL runner: wsl -d <dev_distro> -- python3 with /mnt/<drive> paths; UNC refused' (Test-WslCommand $definition)
    Assert-Condition 'ported tool: wsl -d <dev_distro> --exec env MIOS_ROOT=... /usr/bin/miosd run; UNC refused' (Test-ProgramCommand $definition)
    Assert-Condition 'ported tools (dangling links, link text files): app and home built in the distro; Python checkout unchanged' (Test-PortedTools $definition (Join-Path $scratch 'ported')) $script:portedWhy
    Assert-Condition 'ported tools: an older program in the distro is named and not started; no WSL: nothing built' (Test-PortedRefusals $definition (Join-Path $scratch 'ported-neg')) $script:portedWhy
    # The call site: Install-MiosWindowsTools runs Install-MiosPortalApp (guarded, so a Portal failure cannot stop the
    # host setup) and still runs the Zen AI setup. Its runtime path runs in tests/test_install_host_tools.ps1.
    $site = ($fns | Where-Object Name -eq 'Install-MiosWindowsTools')
    $cmds = @($site.Body.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
    $tries = @($site.Body.FindAll({ param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match 'Install-MiosPortalApp' }, $true))
    Assert-Condition 'Install-MiosWindowsTools calls Install-MiosPortalApp inside a try and still calls Configure-MiosBrowserAI' (
        ($cmds -contains 'Install-MiosPortalApp') -and ($cmds -contains 'Configure-MiosBrowserAI') -and $tries.Count -eq 1)

    Write-Host "`n[6a] link launcher (stub csc; the C# itself is not compiled or run on Linux)" -ForegroundColor Yellow
    Assert-Condition 'csc builds the launcher: ProgID = "<launcher>" "%1", StartMenuInternet stays <exe> -app -profile' (Test-LauncherProgId $definition (Join-Path $scratch 'launcher'))
    Assert-Condition 'no csc.exe: ProgID falls back to "<exe>" -osint -url "%1" with a warning, no launcher' (Test-CscMissingFallback $definition (Join-Path $scratch 'nocsc'))
    Assert-Condition 'csc fails: same -osint fallback, no half-built launcher' (Test-CscMissingFallback $definition (Join-Path $scratch 'cscfail') 'fail')
    Assert-Condition 'launcher config: exe, -app ini, profile, allowlists; marker with the source sha256; csc /target:winexe; no recompile on re-run' (Test-LauncherConfig $definition (Join-Path $scratch 'launcher-cfg'))
    Assert-Condition 'enable = false removes the launcher folder (exe, config, marker)' (Test-DisableRemovesLauncher $definition (Join-Path $scratch 'launcher-off'))
    Assert-Condition 'a foreign <state_dir>\bin is never written into or removed (links fall back to -osint)' (Test-ForeignBinKept $definition (Join-Path $scratch 'launcher-foreign'))
    Assert-Condition 'URL validation: https / allowlisted file accepted; -foo, quotes, javascript:, ftp:, control chars, two args, .exe, missing file refused' (Test-OpenTargetRules $definition) $script:openTargetLeaks
    Assert-Condition 'quoting round-trips through CommandLineToArgvW (spaces, backslashes before quotes, trailing backslash, empty)' (Test-ArgvRoundTrip $definition) $script:argvBad
    Assert-Condition 'the C# source carries the same allowlist / refusal / quoting rules, the -app/-profile/-url argv, the installer''s config keys, C# 5 only' (Test-CSharpRules ([IO.File]::ReadAllText($csSource)) $definition) $script:csharpGaps

    Write-Host "`n[6c] Pillow before a Windows Python build" -ForegroundColor Yellow
    Assert-Condition 'Pillow missing: pip install --user pillow, re-checked, build goes ahead' (Test-PillowInstalled $definition (Join-Path $scratch 'pil-install'))
    Assert-Condition 'Pillow still missing after pip: that Python is skipped with a clear message' (Test-PillowStillMissingSkips $definition (Join-Path $scratch 'pil-missing'))
    Assert-Condition 'ensure_pillow = false: no pip, that Python is skipped' (Test-PillowDisabled $definition (Join-Path $scratch 'pil-off'))

    Write-Host "`n[6d] WSL fallback distro" -ForegroundColor Yellow
    Assert-Condition 'distro resolution: exact, case, single suffix/contains match, ambiguous refused, none listed, UTF-16 leftovers' (Test-DistroResolution $definition)
    Assert-Condition 'runner: stub wsl.exe (UTF-16LE) lists podman-MiOS-DEV -> wsl -d podman-MiOS-DEV' (Test-WslRunner $definition @('Ubuntu', 'podman-MiOS-DEV')) $script:wslWarn
    Assert-Condition 'runner: two matching distros -> no WSL runner, warning' (Test-WslRunner $definition @('podman-MiOS-DEV', 'MiOS-DEV-old') '') $script:wslWarn
    Assert-Condition 'runner: no matching distro -> no WSL runner, warning lists what exists' ((Test-WslRunner $definition @('Ubuntu') '') -and $script:wslWarn -match 'WSL lists: Ubuntu') $script:wslWarn

    Write-Host "`n[6b] code defaults == mios.toml [portal_app] (the Windows reader may not see the bootstrap layer)" -ForegroundColor Yellow
    Assert-Condition 'every [portal_app] key the code reads has a default equal to mios.toml' (Test-DefaultsMatchToml $definition) $script:defaultDrift

    Write-Host "`n[6b] MiOS Portal home (Xbox mode's gaming home)" -ForegroundColor Yellow
    Assert-Condition 'elevated + Developer Mode: rendered at the install folder, laid out, registered, made the home, guarded' (Test-PortalHome $definition (Join-Path $scratch 'home'))
    Assert-Condition 'not elevated without a layout / Developer Mode off / gaming_home false: no register; register failure is a failure; layout present -> -RegisterOnly' (Test-PortalHomeRefusals $definition (Join-Path $scratch 'home-neg'))
    Write-Host "`n[7] negative side: production mutants must be caught" -ForegroundColor Yellow
    $mutants = @(
        @{ name = 'verify skipped'; find = "`$rc = Invoke-MiosPortalPacker -Runner `$r -Packer `$packer -Root `$root -Verb 'verify' -Dir `$out"; repl = '$rc = 0'; test = 'Test-VerifyFailNoSwap' },
        @{ name = 'build exit code ignored'; find = "`$rc = Invoke-MiosPortalPacker -Runner `$r -Packer `$packer -Root `$root -Verb 'build' -Dir `$out"; repl = "`$null = Invoke-MiosPortalPacker -Runner `$r -Packer `$packer -Root `$root -Verb 'build' -Dir `$out; `$rc = 0"; test = 'Test-BuildFailKeepsPrevious' },
        @{ name = 'no rollback when the new build does not start'; find = 'if ($hadPrev) { [IO.Directory]::Move($prev, $target) }'; repl = '$null = 0'; test = 'Test-StartFailRollsBack' },
        @{ name = 'previous install deleted before the start probe'; find = '            if (-not (Test-MiosPortalStarts -Exe $exe -PreArgs $probePre -Expect $probeExpect)) {'; repl = '            if ($hadPrev) { Remove-Item -LiteralPath $prev -Recurse -Force }; if (-not (Test-MiosPortalStarts -Exe $exe -PreArgs $probePre -Expect $probeExpect)) {'; test = 'Test-StartFailRollsBack' },
        @{ name = 'foreign install folder overwritten'; find = 'if ((Test-Path -LiteralPath $target) -and -not (Test-MiosPortalOwned -Dir $target -Marker $marker) -and'; repl = 'if ($false -and'; test = 'Test-ForeignDirRefused' },
        @{ name = 'ownership-blind folder removal'; find = 'if (-not $empty -and -not (Test-MiosPortalOwned -Dir $Dir -Marker $Marker)) { return $false }'; repl = '$null = $empty'; test = 'Test-DisableKeepsForeignDir' },
        @{ name = 'foreign shortcut deleted instead of backed up'; find = 'Move-Item -LiteralPath $lnk -Destination $bk -ErrorAction Stop'; repl = 'Remove-Item -LiteralPath $lnk -Force'; test = 'Test-ForeignShortcutBackedUp' },
        @{ name = 'no idempotency check'; find = '-eq $digest)'; repl = '-eq ''mutant'')'; test = 'Test-Idempotent' },
        @{ name = 'ownership-blind registry removal'; find = "if (`"`$(Get-MiosPortalRegValue -Key `$k -Name 'MiOSOwned')`" -eq 'mios-bootstrap') {"; repl = 'if ($true) {'; test = 'Test-DisableRegistryOwnership' },
        @{ name = 'ownership-blind shortcut removal'; find = 'if ($t -and $st.exe -and ([string]::Equals($t, "$($st.exe)", [StringComparison]::OrdinalIgnoreCase))) {'; repl = 'if ($true) {'; test = 'Test-DisableKeepsForeignShortcut' },
        @{ name = 'disable leaves MiOS registry behind'; find = 'Remove-MiosPortalRegistration -OwnedKeys @(@($st.owned_keys) | Where-Object { $_ }) -Shared $shared'; repl = '$null = $shared'; test = 'Test-DisableRemovesOnlyOurs' },
        @{ name = 'code default drifts from mios.toml'; find = "-Key 'start_timeout_s' -Default 60"; repl = "-Key 'start_timeout_s' -Default 30"; test = 'Test-DefaultsMatchToml' },
        @{ name = 'foreign registry key taken over on install'; find = 'if ($taken.Count -and'; repl = 'if ($false -and'; test = 'Test-ForeignRegKeyKept' },
        @{ name = 'no-record disable forgets the registry'; find = 'owned_keys = @($smi, $cls); shared = $shared }'; repl = 'owned_keys = @(); shared = @() }'; test = 'Test-DisableNoRecordRegistry' },
        @{ name = 'start probe ignores the MiOS identity'; find = 'if ($Expect -and "$($out.Result)" -notlike "*$Expect*")'; repl = 'if ($false)'; test = 'Test-IdentityProbeRollsBack' },
        @{ name = 'start probe without -app'; find = "`$probePre = @('-app', (Expand-MiosPortalPath"; repl = "`$null = @('-app', (Expand-MiosPortalPath"; test = 'Test-IdentityProbeRollsBack' },
        @{ name = 'WSL paths not mapped'; find = "if (`$Runner.Kind -ne 'python') { return (ConvertTo-MiosPortalWslPath"; repl = "if (`$false) { return (ConvertTo-MiosPortalWslPath"; test = 'Test-WslCommand' },
        @{ name = 'ported tool taken for Python'; find = '$isPython = Test-MiosPortalPython -Path $Tool'; repl = '$isPython = $true'; test = 'Test-PortedTools' },
        @{ name = 'older program in the distro not detected'; find = '} elseif (Test-MiosPortalProgram -Wsl "$($wsl.Source)" -Distro $distro -Program $Program -Tool $name) {'; repl = '} elseif ($true) {'; test = 'Test-PortedRefusals' },
        @{ name = 'ProgID ignores the launcher'; find = 'Value = $(if ($Launcher) {'; repl = 'Value = $(if ($false) {'; test = 'Test-LauncherProgId' },
        @{ name = 'no -osint fallback without csc'; find = "else { '`"{0}`" -osint -url `"%1`"' -f `$Exe }"; repl = "else { '`"{0}`" `"%1`"' -f `$Exe }"; test = 'Test-CscMissingFallback' },
        @{ name = 'csc exit code ignored'; find = 'if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp -PathType Leaf)) {'; repl = 'if (-not (Test-Path -LiteralPath $tmp -PathType Leaf)) {'; test = 'Test-CscMissingFallback'; extra = 'fail' },
        @{ name = 'launcher recompiled every run'; find = '"$((Get-Content -LiteralPath $markPath -Raw | ConvertFrom-Json).source_sha256)" -eq $srcHash'; repl = '$false'; test = 'Test-LauncherConfig' },
        @{ name = 'launcher config misses the profile'; find = 'profile_dir = $ProfileDir;'; repl = 'profile_dir = $AppIni;'; test = 'Test-LauncherConfig' },
        @{ name = 'launcher left behind on enable = false'; find = 'if (Remove-MiosPortalOwnedDir -Dir $bin -Marker $marker) { Log-Ok ("portal_app: removed the link launcher'; repl = 'if ($true) { Log-Ok ("portal_app: removed the link launcher'; test = 'Test-DisableRemovesLauncher' },
        @{ name = 'foreign bin folder written into'; find = 'if ((Test-Path -LiteralPath $bin) -and -not (Test-MiosPortalOwned -Dir $bin -Marker $Marker) -and'; repl = 'if ($false -and'; test = 'Test-ForeignBinKept' },
        # No 'leading dash' mutant: dropping that check is an equivalent mutant today -- no '-'-prefixed string is a rooted path
        # or an absolute URI with an allowlisted scheme, so the later rules refuse it anyway. The check stays as a guard of its own.
        @{ name = 'validation lets a double quote through'; find = "if (`$a -match '[`"\x00-\x1f\x7f]') { return `$null }"; repl = "if (`$a -match '[\x00-\x1f\x7f]') { return `$null }"; test = 'Test-OpenTargetRules' },
        @{ name = 'validation lets control characters through'; find = "if (`$a -match '[`"\x00-\x1f\x7f]') { return `$null }"; repl = "if (`$a -match '[`"]') { return `$null }"; test = 'Test-OpenTargetRules' },
        @{ name = 'scheme allowlist ignored'; find = 'if ([string]::Equals("$s", $u.Scheme, [StringComparison]::OrdinalIgnoreCase)) {'; repl = 'if ($true) {'; test = 'Test-OpenTargetRules' },
        @{ name = 'file-type allowlist ignored'; find = 'if ([string]::Equals("$t", $ext, [StringComparison]::OrdinalIgnoreCase)) {'; repl = 'if ($true) {'; test = 'Test-OpenTargetRules' },
        @{ name = 'relative path to an existing file accepted'; find = 'if ([IO.Path]::IsPathRooted($a) -and [IO.File]::Exists($a)) {'; repl = 'if ([IO.File]::Exists($a)) {'; test = 'Test-OpenTargetRules' },
        @{ name = 'file-type allowlist case-sensitive'; find = '$ext, [StringComparison]::OrdinalIgnoreCase)'; repl = '$ext, [StringComparison]::Ordinal)'; test = 'Test-OpenTargetRules' },
        @{ name = 'file: URIs accepted through the scheme allowlist'; find = ' -or $u.IsFile) { return $null }'; repl = ') { return $null }'; test = 'Test-OpenTargetRules' },
        @{ name = 'percent in a file path passed to [Uri]'; find = 'if ($full.IndexOf([char]37) -ge 0) { return $null }'; repl = '$null = 0'; test = 'Test-OpenTargetRules' },
        @{ name = 'C# drops the percent refusal'; cs = $true; find = "if (full.IndexOf('%') >= 0) return null;"; repl = ''; test = 'Test-CSharpRules' },
        @{ name = 'two arguments accepted'; find = 'if (@($Arguments).Count -ne 1) { return $null }'; repl = 'if (@($Arguments).Count -lt 1) { return $null }'; test = 'Test-OpenTargetRules' },
        @{ name = 'trailing backslashes not doubled'; find = '[void]$sb.Append([char]92, $bs * 2)'; repl = '[void]$sb.Append([char]92, $bs)'; test = 'Test-ArgvRoundTrip' },
        @{ name = 'backslashes before a quote not doubled'; find = '[void]$sb.Append([char]92, $bs * 2 + 1)'; repl = '[void]$sb.Append([char]92, 1)'; test = 'Test-ArgvRoundTrip' },
        @{ name = 'empty argument dropped'; find = 'if ($a.Length -and $a.IndexOfAny('; repl = 'if ($a.IndexOfAny('; test = 'Test-ArgvRoundTrip' },
        @{ name = 'Pillow never checked'; find = "if (`$r.Kind -eq 'python' -and -not (Confirm-MiosPortalPillow -Runner `$r)) { continue }"; repl = '$null = 0'; test = 'Test-PillowStillMissingSkips' },
        @{ name = 'ensure_pillow ignored'; find = "if (-not (Get-MiosPortalSetting -Key 'ensure_pillow' -Default `$true)) {"; repl = 'if ($false) {'; test = 'Test-PillowDisabled' },
        @{ name = 'Pillow not re-checked after pip'; find = "    if ((Invoke-MiosPortalPython -Runner `$Runner -Arguments @('-c', 'import PIL')) -eq 0) {`n        Log-Ok"; repl = "    if (`$true) {`n        Log-Ok"; test = 'Test-PillowStillMissingSkips' },
        @{ name = 'ambiguous distro picked'; find = 'if ($near.Count -eq 1) {'; repl = 'if ($near.Count -ge 1) {'; test = 'Test-DistroResolution' },
        @{ name = 'no suffix / contains match'; find = 'if ($near.Count -eq 1) {'; repl = 'if ($false) {'; test = 'Test-DistroResolution' },
        @{ name = 'UTF-16 NULs kept'; find = "-replace '[\x00\uFEFF\uFFFE\uFFFD]', ''"; repl = "-replace '[\uFEFF]', ''"; test = 'Test-DistroResolution' },
        @{ name = 'runner ignores the resolved distro'; find = '$distro = $res.Name'; repl = '$distro = $want'; test = 'Test-WslRunner' },
        @{ name = 'C# drops the leading-dash refusal'; cs = $true; find = "a[0] == '-'"; repl = 'false'; test = 'Test-CSharpRules' },
        @{ name = 'C# drops the scheme allowlist'; cs = $true; find = 'string.Equals(s, u.Scheme, StringComparison.OrdinalIgnoreCase)'; repl = 'true'; test = 'Test-CSharpRules' },
        @{ name = 'C# argv without -profile'; cs = $true; find = '"-profile", cfg.ProfileDir, '; repl = ''; test = 'Test-CSharpRules' },
        @{ name = 'C# config key renamed'; cs = $true; find = '[DataMember(Name = "profile_dir")]'; repl = '[DataMember(Name = "profile")]'; test = 'Test-CSharpRules' },
        @{ name = 'portal home never made the home'; find = "'-SetHome', '-InstallGuard')"; repl = "'-InstallGuard')"; test = 'Test-PortalHome' },
        @{ name = 'portal home ignores Developer Mode'; find = 'if (-not (Test-MiosDeveloperMode))'; repl = 'if ($false)'; test = 'Test-PortalHomeRefusals' },
        @{ name = 'portal home registers without a layout'; find = 'if (-not (Test-Path -LiteralPath (Join-Path $homeDir ''AppxManifest.xml'') -PathType Leaf)) {'; repl = 'if ($false) {'; test = 'Test-PortalHomeRefusals' },
        @{ name = 'machine-wide install ignores elevation'; find = 'if ($machine -and -not (Test-MiosElevated)) {'; repl = 'if ($false) {'; test = 'Test-MachineWide' },
        @{ name = 'machine-wide prefix without separator'; find = 'StartsWith($pf + $sep,'; repl = 'StartsWith($pf,'; test = 'Test-MachineDirRule' },
        @{ name = 'C# 6 syntax'; cs = $true; find = 'string r = u.AbsoluteUri;'; repl = 'string r = u?.AbsoluteUri;'; test = 'Test-CSharpRules' }
    )
    $csText = [IO.File]::ReadAllText($csSource)
    $i = 0
    foreach ($m in $mutants) {
        $i++
        $base = if ($m.cs) { $csText } else { $definition }
        if (-not $base.Contains($m.find)) { Assert-Condition "mutant '$($m.name)' anchor present in production" $false; continue }
        $mutated = $base.Replace($m.find, $m.repl)
        $held = if ($m.cs) { & $m.test $mutated $definition }
                elseif ($m.test -eq 'Test-WslRunner') { & $m.test $mutated @('Ubuntu', 'podman-MiOS-DEV') }
                elseif ($m.test -in @('Test-MachineDirRule', 'Test-WslCommand', 'Test-DefaultsMatchToml', 'Test-OpenTargetRules', 'Test-ArgvRoundTrip', 'Test-DistroResolution')) { & $m.test $mutated }
                elseif ($m.extra) { & $m.test $mutated (Join-Path $scratch "mutant-$i") $m.extra }
                else { & $m.test $mutated (Join-Path $scratch "mutant-$i") }
        Assert-Condition "mutant '$($m.name)' is caught by $($m.test)" (-not $held)
    }
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host "  Passed = $script:passed, Failed = $script:failed" -ForegroundColor Cyan
if ($script:failed -gt 0) { exit 1 }
exit 0
