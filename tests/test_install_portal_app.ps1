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
           'Invoke-MiosPortalPacker', 'Test-MiosPortalOwned', 'Get-MiosPortalAppDigest', 'Remove-MiosPortalOwnedDir', 'Move-MiosPortalDir',
           'Test-MiosPortalStarts', 'Get-MiosPortalStartMenuDir', 'Get-MiosPortalRegistrySpec', 'Remove-MiosPortalRegistration',
           'Remove-MiosPortalApp', 'Install-MiosPortalApp', 'Install-MiosWindowsTools')
$fns = @($tree.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name -and $null -eq $n.Parent.Parent.Parent }, $true))
if ($parseErrors.Count -or $fns.Count -ne $names.Count) { Write-Error "production functions missing or unparsable ($($fns.Count)/$($names.Count))"; exit 1 }
$definition = ($fns | Where-Object Name -ne 'Install-MiosWindowsTools' | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$scratch = Join-Path ([IO.Path]::GetTempPath()) ('portal-app-test-' + $PID)
$fakeMios = Join-Path $scratch 'MiOS'
$packerRel = 'usr/libexec/mios/mios-portal-winpack'
New-Item -ItemType Directory -Path (Join-Path $fakeMios 'usr/libexec/mios') -Force | Out-Null
# The stub packer: the real one's CLI and manifest shape ("windows" block from [desktop.portal.gecko.windows]).
@'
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
    inst = "%LOCALAPPDATA%\\Programs\\MiOS Portal"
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

# One Install-MiosPortalApp run in a fresh or reused fake Windows tree. Registry state is passed
# in and out so a later run (e.g. enable = false) sees what an earlier run wrote.
function Invoke-PortalProbe {
    param([string]$Definition, [string]$Root, [hashtable]$Toml = @{}, [string]$Mode = 'ok', [string]$Version = '140.0',
          [hashtable]$Registry = $null, [string]$MiosRoot = $fakeMios)
    $saved = @{}
    foreach ($n in @('APPDATA', 'LOCALAPPDATA', 'MIOS_FAKE_PACKER', 'MIOS_FAKE_FX_VERSION', 'MIOS_FAKE_PACKER_LOG')) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    if ($null -eq $Registry) { $Registry = @{} }
    $probeState = @{ ok = [Collections.Generic.List[string]]::new(); warn = [Collections.Generic.List[string]]::new(); fail = [Collections.Generic.List[string]]::new(); reg = $Registry }
    try {
        $env:LOCALAPPDATA = Join-Path $Root 'LocalAppData'; $env:APPDATA = Join-Path $Root 'AppData'
        $env:MIOS_FAKE_PACKER = $Mode; $env:MIOS_FAKE_FX_VERSION = $Version; $env:MIOS_FAKE_PACKER_LOG = Join-Path $Root 'packer-calls.log'
        foreach ($d in @($env:LOCALAPPDATA, $env:APPDATA)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
        $MiosRepoDir = $MiosRoot
        function Log-Ok { param([string]$Message) $probeState.ok.Add($Message) }
        function Log-Warn { param([string]$Message) $probeState.warn.Add($Message) }
        function Log-Fail { param([string]$Message) $probeState.fail.Add($Message) }
        function Write-Log { param([string]$M) }
        function Get-MiosTomlValue {
            param($Section, $Key, $Default)
            $k = "$Section|$Key"
            if ($Toml.ContainsKey($k)) { return $Toml[$k] }
            switch ($k) {
                'portal_app|python' { return @($python) }
                'portal_app|wsl_fallback' { return 'false' }
                'portal_app|start_timeout_s' { return 20 }
                default { return $Default }
            }
        }
        . ([scriptblock]::Create($Definition))
        # Fake registry (HKCU-relative keys -> @{ name = value }) and shortcut (.lnk = JSON) layers.
        function Get-MiosPortalRegValue { param([string]$Key, [AllowEmptyString()][string]$Name) if ($probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key][$Name] } }
        function Set-MiosPortalRegValue { param([string]$Key, [AllowEmptyString()][string]$Name, [AllowEmptyString()][string]$Value)
            if (-not $probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key] = @{} }; $probeState.reg[$Key][$Name] = $Value }
        function Remove-MiosPortalRegValue { param([string]$Key, [string]$Name) if ($probeState.reg.ContainsKey($Key)) { $probeState.reg[$Key].Remove($Name) } }
        function Remove-MiosPortalRegKey { param([string]$Key) foreach ($k in @($probeState.reg.Keys)) { if ($k -eq $Key -or $k.StartsWith("$Key\")) { $probeState.reg.Remove($k) } } }
        function Get-MiosPortalShortcutTarget { param([string]$Path) try { (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).target } catch { '' } }
        function New-MiosPortalShortcut { param([string]$Path, [string]$Target, [string]$Arguments, [string]$WorkingDirectory, [string]$Icon, [string]$Description, [string]$AppUserModelId)
            [IO.File]::WriteAllText($Path, ([ordered]@{ target = $Target; args = $Arguments; wd = $WorkingDirectory; icon = $Icon; aumid = $AppUserModelId } | ConvertTo-Json)) }
        $err = $null
        try { Install-MiosPortalApp } catch { $err = $_.Exception.Message }
        $calls = Join-Path $Root 'packer-calls.log'
        [pscustomobject]@{
            error = $err; ok = ($probeState.ok -join "`n"); warn = ($probeState.warn -join "`n"); fail = ($probeState.fail -join "`n"); reg = $probeState.reg
            calls = if (Test-Path -LiteralPath $calls) { @(Get-Content -LiteralPath $calls) } else { @() }
        }
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
    }
}

function Get-P([string]$Root) {
    $inst = Join-Path $Root 'LocalAppData/Programs/MiOS Portal'
    @{ inst = $inst; exe = Join-Path $inst 'firefox.exe'; marker = Join-Path $inst '.mios-portal-app.json'; prev = "$inst.mios-previous"
       state = Join-Path $Root 'LocalAppData/MiOS/portal-app'; lnk = Join-Path $Root 'AppData/Microsoft/Windows/Start Menu/Programs/MiOS Portal.lnk'
       profile = Join-Path $Root 'AppData/MiOS Portal/Profile' }
}
function Get-ExeVersion([string]$Exe) { if (Test-Path -LiteralPath $Exe) { if ((Get-Content -LiteralPath $Exe -Raw) -match 'Firefox ([0-9.]+)') { $Matches[1] } } }
function Get-Lnk([string]$Path) { if (Test-Path -LiteralPath $Path) { Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } }
function Get-StagingLeft([string]$Root) { @(Get-ChildItem -LiteralPath (Get-P $Root).state -Directory -ErrorAction SilentlyContinue | Where-Object Name -like 'build-*').Count }
$smi = 'Software\Clients\StartMenuInternet\MiOS Portal'
$cls = 'Software\Classes\MiOSPortalHTML'
$foreignLnk = '{ "target": "C:\\MiOS\\mios-portal-frameless\\mios-portal-frameless.exe" }'

# Scenarios shared by the positive cases and the mutants: each returns $true when the behaviour holds.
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
    Assert-Condition 'ProgID opens URLs with -osint -url "%1" and carries the AppUserModelID' ($r.reg["$cls\shell\open\command"][''] -ceq ('"{0}" -osint -url "%1"' -f $p.exe) -and $r.reg["$cls\Application"]['AppUserModelId'] -eq 'MiOS.Portal')
    Assert-Condition 'RegisteredApplications lists the Portal' ($r.reg['Software\RegisteredApplications']['MiOS Portal'] -eq "$smi\Capabilities")
    Assert-Condition 'TaskBarIDs maps the EXPANDED install folder to the AppUserModelID' ($r.reg['Software\Mozilla\Firefox\TaskBarIDs'][$p.inst] -eq 'MiOS.Portal')
    Assert-Condition 'default browser NOT forced (no UserChoice / Associations write)' (-not @($r.reg.Keys | Where-Object { $_ -match 'UserChoice|Shell\\Associations' }).Count)
    Assert-Condition 'install state recorded' (Test-Path -LiteralPath (Join-Path $p.state 'install-state.json'))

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
    # The call site: Install-MiosWindowsTools runs Install-MiosPortalApp (guarded, so a Portal failure cannot stop the
    # host setup) and still runs the Zen AI setup. Its runtime path runs in tests/test_install_host_tools.ps1.
    $site = ($fns | Where-Object Name -eq 'Install-MiosWindowsTools')
    $cmds = @($site.Body.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
    $tries = @($site.Body.FindAll({ param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match 'Install-MiosPortalApp' }, $true))
    Assert-Condition 'Install-MiosWindowsTools calls Install-MiosPortalApp inside a try and still calls Configure-MiosBrowserAI' (
        ($cmds -contains 'Install-MiosPortalApp') -and ($cmds -contains 'Configure-MiosBrowserAI') -and $tries.Count -eq 1)

    Write-Host "`n[6b] code defaults == mios.toml [portal_app] (the Windows reader may not see the bootstrap layer)" -ForegroundColor Yellow
    Assert-Condition 'every [portal_app] key the code reads has a default equal to mios.toml' (Test-DefaultsMatchToml $definition) $script:defaultDrift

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
        @{ name = 'WSL paths not mapped'; find = "if (`$Runner.Kind -eq 'wsl') { ConvertTo-MiosPortalWslPath"; repl = "if (`$false) { ConvertTo-MiosPortalWslPath"; test = 'Test-WslCommand' }
    )
    $i = 0
    foreach ($m in $mutants) {
        $i++
        if (-not $definition.Contains($m.find)) { Assert-Condition "mutant '$($m.name)' anchor present in production" $false; continue }
        $mutated = $definition.Replace($m.find, $m.repl)
        $held = if ($m.test -in @('Test-WslCommand', 'Test-DefaultsMatchToml')) { & $m.test $mutated } else { & $m.test $mutated (Join-Path $scratch "mutant-$i") }
        Assert-Condition "mutant '$($m.name)' is caught by $($m.test)" (-not $held)
    }
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host "  Passed = $script:passed, Failed = $script:failed" -ForegroundColor Cyan
if ($script:failed -gt 0) { exit 1 }
exit 0
