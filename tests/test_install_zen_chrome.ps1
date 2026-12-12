# tests/test_install_zen_chrome.ps1
# Two-sided tests for the OPT-IN MiOS chrome in Zen in src/install-host-tools.ps1
# (Configure-MiosBrowserAI -> Find-MiosZenInstallDir / Install-MiosZenChrome). Zen is not the
# Windows MiOS Portal App (that is Install-MiosPortalApp: tests/test_install_portal_app.ps1):
# [browser_ai].mios_chrome defaults to false in the code and in mios.toml, and the cases below
# that exercise the chrome opt in explicitly.
#
# Runs the REAL production functions (taken from the script's AST) against a scratch
# tree: fake %LOCALAPPDATA% / %APPDATA% / %ProgramFiles% roots holding an empty zen.exe,
# a mocked winget (list only; an install call fails the probe), mocked SSOT reads and a
# mocked registry reader (hermetic on Windows too). No real browser, package install,
# network, registry or ACL change.
#
# Positive cases: fresh install into a fake Zen install folder (cfg bytes == mirror,
# autoconfig.js == lane Z's stub sha256), idempotent second run (no rewrite), backup of a
# foreign autoconfig.js, off-switch removes only MiOS files and restores the backup,
# off-switch leaves a foreign-only folder and a foreign cfg alone, a second foreign
# autoconfig.js is never overwritten while a backup is held, a non-MiOS source is refused, missing Zen handled, access denied
# reported as deferred, discovery order (registry, Twilight preference, install_dir
# override, winget portable folder), unsafe cfg name refused, missing source handled.
# Byte identity: the bootstrap mirror equals the MiOS render (-MiosRoot, default the
# sibling ../MiOS checkout; SKIP is reported, never counted as a pass).
# Default: with no SSOT value the chrome is off (nothing written, no repair task) and mios.toml
# says false; mutant 'code default back on' must be caught.
# Negative side: production mutants (no idempotency check, no backup, ownership-blind
# off-switch for the stub and for the cfg, no source render check, no Twilight preference) must each be caught by the matching assertion.
#
#   pwsh -NoProfile -File tests/test_install_zen_chrome.ps1 [-MiosRoot <MiOS checkout>]
[CmdletBinding()]
param([string]$MiosRoot = '')

$ErrorActionPreference = 'Continue'
$repoRoot = Split-Path $PSScriptRoot -Parent
$target = Join-Path $repoRoot 'src/install-host-tools.ps1'
$mirrorRel = 'src/mios-portal/install/mios-autoconfig.cfg'
$mirror = Join-Path $repoRoot $mirrorRel
$stubSha = 'c2e30ba61953f9514c3778170ad10dc48fa6b2f885e1b0c118e6c97afc8deb81'
$script:passed = 0; $script:failed = 0; $script:skipped = 0

function Assert-Condition {
    param([string]$Name, [bool]$Condition, [string]$Details = '')
    if ($Condition) { Write-Host "  [+] PASS: $Name" -ForegroundColor Green; $script:passed++ }
    else { Write-Host "  [!] FAIL: $Name $(if ($Details) { "-- $Details" })" -ForegroundColor Red; $script:failed++ }
}
function Get-Sha([string]$Path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant() }

$tokens = $null; $parseErrors = $null
$tree = [Management.Automation.Language.Parser]::ParseFile($target, [ref]$tokens, [ref]$parseErrors)
$names = @('Configure-MiosBrowserAI', 'Expand-MiosPortRefs', 'Register-MiosZenChromeRepair', 'Get-MiosZenRegistryInstallDirs', 'Find-MiosZenInstallDir', 'Resolve-MiosZenChromeSource', 'Install-MiosZenChrome')
$fns = @($tree.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name }, $true))
if ($parseErrors.Count -or $fns.Count -ne $names.Count) { Write-Error "production functions missing or unparsable ($($fns.Count)/$($names.Count))"; exit 1 }
$definition = ($fns | ForEach-Object { $_.Extent.Text }) -join "`n`n"

$scratch = Join-Path ([IO.Path]::GetTempPath()) ('zen-chrome-test-' + $PID)
$shadow = Join-Path $scratch 'shadow'
New-Item -ItemType Directory -Path (Join-Path $shadow 'src/mios-portal/install') -Force | Out-Null
Copy-Item -LiteralPath $mirror -Destination (Join-Path $shadow $mirrorRel)
$mirrorSha = Get-Sha $mirror

# One Configure-MiosBrowserAI run in a fresh or reused fake Windows tree.
function Invoke-ChromeProbe {
    param([string]$Definition, [string]$Root, [hashtable]$Toml = @{}, [string[]]$RegistryDirs = @(), [string]$Shadow = $shadow, [hashtable]$Tasks = @{}, [switch]$TaskDenied, [switch]$CodeDefault)
    $saved = @{}
    foreach ($n in @('APPDATA', 'LOCALAPPDATA', 'ProgramFiles', 'ProgramFiles(x86)')) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    $state = @{ ok = [Collections.Generic.List[string]]::new(); warn = [Collections.Generic.List[string]]::new(); tasks = $Tasks }
    try {
        $env:LOCALAPPDATA = Join-Path $Root 'LocalAppData'; $env:APPDATA = Join-Path $Root 'AppData'
        $env:ProgramFiles = Join-Path $Root 'ProgramFiles'; ${env:ProgramFiles(x86)} = Join-Path $Root 'ProgramFilesx86'
        foreach ($d in @((Join-Path $env:LOCALAPPDATA 'Programs'), $env:ProgramFiles, ${env:ProgramFiles(x86)}, (Join-Path $env:APPDATA 'zen/Profiles/fixture'))) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
        $MiosBootstrapShadow = $Shadow; $MiosRepoDir = $null
        function winget { if ($args[0] -ne 'list') { throw 'probe refused a package install' }; $global:LASTEXITCODE = 0; 'Zen-Team.Zen-Browser.Twilight' }
        function Get-Process { [CmdletBinding()] param([string]$Name) }
        function Log-Ok { param([string]$Message) $state.ok.Add($Message) }
        function Get-ScheduledTask { [CmdletBinding()] param([string]$TaskName) if ($state.tasks.ContainsKey($TaskName)) { [pscustomobject]@{ TaskName = $TaskName } } }
        function Unregister-ScheduledTask { [CmdletBinding(SupportsShouldProcess)] param([string]$TaskName) $state.tasks.Remove($TaskName) }
        function New-ScheduledTaskAction { [CmdletBinding()] param([string]$Execute, [string]$Argument) [pscustomobject]@{ Execute = $Execute; Argument = $Argument } }
        function New-ScheduledTaskTrigger { [CmdletBinding()] param([switch]$AtStartup, [switch]$AtLogOn, [switch]$Once, $At, $RepetitionInterval)
            [pscustomobject]@{ Kind = $(if ($AtStartup) { 'startup' } elseif ($AtLogOn) { 'logon' } else { 'repeat' }); Every = $RepetitionInterval } }
        function New-ScheduledTaskPrincipal { [CmdletBinding()] param([string]$UserId, [string]$LogonType, [string]$RunLevel) [pscustomobject]@{ UserId = $UserId; RunLevel = $RunLevel } }
        function Register-ScheduledTask { [CmdletBinding()] param([string]$TaskName, $Action, $Trigger, $Principal, [switch]$Force)
            if ($TaskDenied) { throw [UnauthorizedAccessException]::new('fixture task access denied') }
            $state.tasks[$TaskName] = [pscustomobject]@{ Action = $Action; Triggers = @($Trigger); Principal = $Principal } }
        function Log-Warn { param([string]$Message) $state.warn.Add($Message) }
        function Get-MiosTomlValue {
            param($Section, $Key, $Default)
            $k = "$Section|$Key"
            if ($Toml.ContainsKey($k)) { return $Toml[$k] }
            switch ($k) {
                'browser_ai|enable' { return 'true' }
                'browser_ai|package' { return 'Zen-Team.Zen-Browser.Twilight' }
                'browser_ai|provider_url' { return 'http://fixture.invalid/v1' }
                # The chrome is opt-in; these cases opt in unless they test the code's own default.
                'browser_ai|mios_chrome' { if ($CodeDefault) { return $Default } else { return 'true' } }
                default { return $Default }
            }
        }
        . ([scriptblock]::Create($Definition))
        function Get-MiosZenRegistryInstallDirs { $RegistryDirs }
        $err = $null
        try { Configure-MiosBrowserAI } catch { $err = $_.Exception.Message }
        $uj = Join-Path $env:APPDATA 'zen/Profiles/fixture/user.js'
        [pscustomobject]@{
            error = $err; ok = ($state.ok -join "`n"); warn = ($state.warn -join "`n"); tasks = $state.tasks
            user_js = if (Test-Path -LiteralPath $uj) { [IO.File]::ReadAllText($uj) } else { '' }
        }
    } finally {
        foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
    }
}

function New-ZenDir([string]$Dir) {
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    New-Item -ItemType File -Path (Join-Path $Dir 'zen.exe') -Force | Out-Null
    $Dir
}
function Get-Paths([string]$Dir) {
    @{ cfg = Join-Path $Dir 'mios-zen-autoconfig.cfg'; stub = Join-Path $Dir 'defaults/pref/autoconfig.js'
       backup = Join-Path $Dir 'defaults/pref/autoconfig.js.mios-backup'; policy = Join-Path $Dir 'distribution/policies.json' }
}
$foreignStub = "pref(`"general.config.filename`", `"corp.cfg`");`n"
$foreignCfg = "// corp policy`nlockPref(`"corp.setting`", true);`n"

# Scenario helpers shared by the positive cases and the mutants: each returns $true when the behaviour holds.
function Test-RepairRestores([string]$Def, [string]$Root) {
    # Install, simulate Zen's updater wiping the MiOS files, run the generated repair.ps1 for real.
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $null = Invoke-ChromeProbe $Def $Root
    $repair = Join-Path $Root 'LocalAppData/MiOS/zen-chrome/repair.ps1'
    if (-not (Test-Path -LiteralPath $repair)) { return $false }
    foreach ($f in @($p.cfg, $p.stub, $p.policy)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
    $pwshExe = (Get-Process -Id $PID).Path
    & $pwshExe -NoProfile -NonInteractive -File $repair *> $null
    $first = (Test-Path -LiteralPath $p.cfg) -and (Get-Sha $p.cfg) -eq $mirrorSha -and (Test-Path -LiteralPath $p.stub) -and (Get-Sha $p.stub) -eq $stubSha -and (Test-Path -LiteralPath $p.policy)
    & $pwshExe -NoProfile -NonInteractive -File $repair *> $null
    $first -and (Get-Sha $p.cfg) -eq $mirrorSha -and -not (Test-Path -LiteralPath $p.backup)
}
function Test-MachineTask([string]$Def, [string]$Root) {
    $null = New-ZenDir (Join-Path $Root 'ProgramFiles/Zen Twilight')
    $r = Invoke-ChromeProbe $Def $Root
    $t = $r.tasks['MiOS Zen chrome repair']
    $stash = Join-Path $Root 'ProgramFiles/MiOS/zen-chrome'
    ($null -ne $t) -and $t.Principal.UserId -eq 'SYSTEM' -and $t.Principal.RunLevel -eq 'Highest' -and
        (Test-Path -LiteralPath (Join-Path $stash 'repair.ps1')) -and -not (Test-Path -LiteralPath (Join-Path $Root 'LocalAppData/MiOS/zen-chrome'))
}

function Test-DefaultOff([string]$Def, [string]$Root) {
    # No [browser_ai].mios_chrome value anywhere: Zen keeps its own chrome, no repair task, AI sidebar still wired.
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $r = Invoke-ChromeProbe $Def $Root -CodeDefault
    ($null -eq $r.error) -and -not (Test-Path -LiteralPath $p.cfg) -and -not (Test-Path -LiteralPath $p.stub) -and ($r.tasks.Count -eq 0) -and
        (Test-Path -LiteralPath $p.policy) -and ($r.ok -match 'nothing of MiOS') -and -not $r.user_js.Contains('toolkit.legacyUserProfileCustomizations.stylesheets')
}
function Test-Idempotent([string]$Def, [string]$Root) {
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $null = Invoke-ChromeProbe $Def $Root
    $old = [datetime]::new(2001, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    foreach ($f in @($p.cfg, $p.stub)) { if (Test-Path -LiteralPath $f) { [IO.File]::SetLastWriteTimeUtc($f, $old) } }
    $r = Invoke-ChromeProbe $Def $Root
    (Test-Path -LiteralPath $p.cfg) -and ([IO.File]::GetLastWriteTimeUtc($p.cfg) -eq $old) -and ([IO.File]::GetLastWriteTimeUtc($p.stub) -eq $old) -and
        ($r.ok -match 'already current') -and -not (Test-Path -LiteralPath $p.backup)
}
function Test-ForeignBackup([string]$Def, [string]$Root) {
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    New-Item -ItemType Directory -Path (Split-Path $p.stub) -Force | Out-Null
    [IO.File]::WriteAllText($p.stub, $foreignStub)
    $null = Invoke-ChromeProbe $Def $Root
    $null = Invoke-ChromeProbe $Def $Root   # a second run must not overwrite the backup with MiOS's stub
    (Test-Path -LiteralPath $p.backup) -and ([IO.File]::ReadAllText($p.backup) -ceq $foreignStub) -and ((Get-Sha $p.stub) -eq $stubSha)
}
function Test-OffForeignOnly([string]$Def, [string]$Root) {
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    New-Item -ItemType Directory -Path (Split-Path $p.stub) -Force | Out-Null
    [IO.File]::WriteAllText($p.stub, $foreignStub)
    $r = Invoke-ChromeProbe $Def $Root @{ 'browser_ai|mios_chrome' = 'false' }
    ($null -eq $r.error) -and (Test-Path -LiteralPath $p.stub) -and ([IO.File]::ReadAllText($p.stub) -ceq $foreignStub)
}
function Test-OffForeignCfgKept([string]$Def, [string]$Root) {
    # The off-switch must not delete a non-MiOS file that sits under the cfg name.
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    [IO.File]::WriteAllText($p.cfg, $foreignCfg)
    $r = Invoke-ChromeProbe $Def $Root @{ 'browser_ai|mios_chrome' = 'false' }
    ($null -eq $r.error) -and (Test-Path -LiteralPath $p.cfg) -and ([IO.File]::ReadAllText($p.cfg) -ceq $foreignCfg)
}
function Test-ForeignNeverLost([string]$Def, [string]$Root) {
    # A foreign autoconfig.js that appears after MiOS already holds a (different) backup
    # must not be overwritten: there is nowhere left to keep it.
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    New-Item -ItemType Directory -Path (Split-Path $p.stub) -Force | Out-Null
    [IO.File]::WriteAllText($p.stub, $foreignStub)
    $null = Invoke-ChromeProbe $Def $Root
    $second = "pref(`"general.config.filename`", `"other.cfg`");`n"
    [IO.File]::WriteAllText($p.stub, $second)
    $r = Invoke-ChromeProbe $Def $Root
    ($null -eq $r.error) -and ([IO.File]::ReadAllText($p.stub) -ceq $second) -and ([IO.File]::ReadAllText($p.backup) -ceq $foreignStub) -and ($r.warn -match 'left alone') -and ($r.ok -notmatch 'chrome installed')
}
function Test-RefusesForeignSource([string]$Def, [string]$Root) {
    # A source that is not a MiOS render (no marker / no leading comment) is never installed.
    $zen = New-ZenDir (Join-Path $Root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $sh = Join-Path $Root 'bad-shadow'; New-Item -ItemType Directory -Path (Join-Path $sh 'src/mios-portal/install') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $sh $mirrorRel), "// not a portal render`nlockPref(`"x`", 1);`n")
    $r = Invoke-ChromeProbe $Def $Root -Shadow $sh
    ($null -eq $r.error) -and ($r.warn -match 'not a MiOS Portal chrome render') -and -not (Test-Path -LiteralPath $p.cfg) -and -not (Test-Path -LiteralPath $p.stub)
}
function Test-TwilightPreferred([string]$Def, [string]$Root) {
    $stable = New-ZenDir (Join-Path $Root 'ProgramFiles/Zen Browser')
    $twi = New-ZenDir (Join-Path $Root 'ProgramFiles/Zen Twilight')
    $null = Invoke-ChromeProbe $Def $Root
    (Test-Path -LiteralPath (Get-Paths $twi).cfg) -and -not (Test-Path -LiteralPath (Get-Paths $stable).cfg)
}

Write-Host '==========================================================' -ForegroundColor Cyan
Write-Host '  Windows MiOS Portal App chrome (install-host-tools.ps1)' -ForegroundColor Cyan
Write-Host '==========================================================' -ForegroundColor Cyan
try {
    Write-Host "`n[1] mirror byte identity" -ForegroundColor Yellow
    $mirrorText = [IO.File]::ReadAllText($mirror)
    Assert-Condition 'mirror starts with a comment line (Gecko skips line 1) and carries the MiOS marker' ($mirrorText.StartsWith('//') -and $mirrorText.Contains('MiOS-Portal autoconfig'))
    Assert-Condition 'mirror is Zen-aware (lane Z render)' ($mirrorText.Contains('miosOnZen') -and $mirrorText.Contains('zen-main-app-wrapper'))
    if (-not $MiosRoot) { $MiosRoot = Join-Path (Split-Path $repoRoot -Parent) 'MiOS' }
    $render = Join-Path $MiosRoot $mirrorRel
    if (Test-Path -LiteralPath $render) {
        Assert-Condition "mirror == MiOS render ($render)" ((Get-Sha $render) -eq $mirrorSha) ("mirror $mirrorSha vs render $(Get-Sha $render)")
        $libCopy = Join-Path $MiosRoot 'usr/lib/mios/portal/mios-autoconfig.cfg'
        if (Test-Path -LiteralPath $libCopy) { Assert-Condition 'mirror == MiOS usr/lib/mios/portal render' ((Get-Sha $libCopy) -eq $mirrorSha) }
    } else {
        Write-Host "  [-] SKIP: no MiOS checkout at $MiosRoot (pass -MiosRoot); byte identity NOT verified" -ForegroundColor DarkYellow
        $script:skipped++
    }

    Write-Host "`n[1b] default: Zen keeps its own chrome (Zen is not the Portal App)" -ForegroundColor Yellow
    Assert-Condition 'no SSOT value: chrome off, no repair task, AI-sidebar policy still written' (Test-DefaultOff $definition (Join-Path $scratch 'default-off'))
    $tomlText = [IO.File]::ReadAllText((Join-Path $repoRoot 'mios.toml'))
    $mBody = [regex]::Match($tomlText, '(?ms)^\[browser_ai\][ \t]*\r?\n(?<b>.*?)(?=^\[[^\]]+\]|\z)').Groups['b'].Value
    Assert-Condition 'mios.toml [browser_ai].mios_chrome = false' ($mBody -match '(?m)^mios_chrome\s*=\s*false\b')

    Write-Host "`n[2] fresh install into a winget user-scope Zen Twilight folder" -ForegroundColor Yellow
    $root = Join-Path $scratch 'fresh'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $r = Invoke-ChromeProbe $definition $root
    Assert-Condition 'run completes' ($null -eq $r.error) $r.error
    Assert-Condition 'cfg installed at the install root, bytes == mirror' ((Test-Path -LiteralPath $p.cfg) -and (Get-Sha $p.cfg) -eq $mirrorSha)
    Assert-Condition 'defaults/pref/autoconfig.js == lane Z stub (sha256, LF)' ((Test-Path -LiteralPath $p.stub) -and (Get-Sha $p.stub) -eq $stubSha)
    Assert-Condition 'install logged as installed' ($r.ok -match 'MiOS Portal chrome installed')
    Assert-Condition 'policies.json still written beside zen.exe' (Test-Path -LiteralPath $p.policy)
    Assert-Condition 'user.js carries the chrome prefs' ($r.user_js.Contains('user_pref("toolkit.legacyUserProfileCustomizations.stylesheets", true);') -and $r.user_js.Contains('user_pref("zen.theme.acrylic-elements", true);'))
    Assert-Condition 'user.js keeps the SSOT provider' ($r.user_js.Contains('user_pref("browser.ml.chat.provider", "http://fixture.invalid/v1");'))
    Assert-Condition 'user.js does not force compact mode (fill mode is fill_mode_default)' (-not $r.user_js.Contains('compact.enable-at-startup'))

    Write-Host "`n[3] idempotent second run" -ForegroundColor Yellow
    Assert-Condition 'second run rewrites nothing and says already current' (Test-Idempotent $definition (Join-Path $scratch 'idem'))
    $root = Join-Path $scratch 'stale'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    [IO.File]::WriteAllText($p.cfg, "// MiOS-Portal autoconfig: an older render`n")
    $r = Invoke-ChromeProbe $definition $root
    Assert-Condition 'an older MiOS render is replaced without a backup' (((Get-Sha $p.cfg) -eq $mirrorSha) -and -not (Test-Path -LiteralPath "$($p.cfg).mios-backup"))

    Write-Host "`n[4] foreign autoconfig is backed up" -ForegroundColor Yellow
    Assert-Condition 'foreign autoconfig.js kept as .mios-backup, survives a second run' (Test-ForeignBackup $definition (Join-Path $scratch 'foreign'))
    $root = Join-Path $scratch 'foreign-cfg'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    [IO.File]::WriteAllText($p.cfg, "// someone else's file`n")
    $null = Invoke-ChromeProbe $definition $root
    Assert-Condition 'a non-MiOS file under the cfg name is kept as .mios-backup' ((Test-Path -LiteralPath "$($p.cfg).mios-backup") -and ((Get-Sha $p.cfg) -eq $mirrorSha))

    Write-Host "`n[5] off-switch ([browser_ai].mios_chrome = false)" -ForegroundColor Yellow
    $root = Join-Path $scratch 'off'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    New-Item -ItemType Directory -Path (Split-Path $p.stub) -Force | Out-Null
    [IO.File]::WriteAllText($p.stub, $foreignStub)
    $channel = Join-Path (Split-Path $p.stub) 'channel-prefs.js'; [IO.File]::WriteAllText($channel, 'pref("app.update.channel", "twilight");')
    $null = Invoke-ChromeProbe $definition $root
    $r = Invoke-ChromeProbe $definition $root @{ 'browser_ai|mios_chrome' = 'false' }
    Assert-Condition 'off run completes' ($null -eq $r.error) $r.error
    Assert-Condition 'MiOS cfg removed' (-not (Test-Path -LiteralPath $p.cfg))
    Assert-Condition 'foreign autoconfig.js restored from backup, backup gone' (((Test-Path -LiteralPath $p.stub) -and [IO.File]::ReadAllText($p.stub) -ceq $foreignStub) -and -not (Test-Path -LiteralPath $p.backup))
    Assert-Condition 'zen.exe, channel-prefs.js and policies.json untouched' ((Test-Path -LiteralPath (Join-Path $zen 'zen.exe')) -and (Test-Path -LiteralPath $channel) -and (Test-Path -LiteralPath $p.policy))
    Assert-Condition 'off run reports removal' ($r.ok -match 'MiOS chrome removed')
    Assert-Condition 'user.js drops the chrome prefs when off' (-not $r.user_js.Contains('toolkit.legacyUserProfileCustomizations.stylesheets'))
    $root = Join-Path $scratch 'off-clean'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $null = Invoke-ChromeProbe $definition $root
    $null = Invoke-ChromeProbe $definition $root @{ 'browser_ai|mios_chrome' = 'false' }
    Assert-Condition 'off with no foreign file removes both MiOS files' (-not (Test-Path -LiteralPath $p.cfg) -and -not (Test-Path -LiteralPath $p.stub))
    Assert-Condition 'off leaves a foreign-only autoconfig.js alone' (Test-OffForeignOnly $definition (Join-Path $scratch 'off-foreign-only'))
    Assert-Condition 'off leaves a non-MiOS file under the cfg name alone' (Test-OffForeignCfgKept $definition (Join-Path $scratch 'off-foreign-cfg'))
    Assert-Condition 'a second foreign autoconfig.js is never overwritten while a backup is held' (Test-ForeignNeverLost $definition (Join-Path $scratch 'foreign-twice'))

    Write-Host "`n[6] missing Zen / missing source / unsafe name / access denied" -ForegroundColor Yellow
    $root = Join-Path $scratch 'nozen'
    $r = Invoke-ChromeProbe $definition $root
    Assert-Condition 'no Zen: no error, explicit warning' (($null -eq $r.error) -and ($r.warn -match 'zen.exe not found'))
    Assert-Condition 'no Zen: no chrome file written anywhere' (@(Get-ChildItem -LiteralPath $root -Recurse -File -Include '*.cfg', 'autoconfig.js' -ErrorAction SilentlyContinue).Count -eq 0)
    $root = Join-Path $scratch 'nosource'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $r = Invoke-ChromeProbe $definition $root -Shadow (Join-Path $scratch 'empty-shadow')
    Assert-Condition 'no source: warning, nothing installed, policy still written' (($null -eq $r.error) -and ($r.warn -match 'source .* not found') -and -not (Test-Path -LiteralPath $p.stub) -and (Test-Path -LiteralPath $p.policy))
    $root = Join-Path $scratch 'badname'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $r = Invoke-ChromeProbe $definition $root @{ 'browser.zen|autoconfig_file' = '../evil.cfg' }
    Assert-Condition 'unsafe cfg name refused, nothing written outside' (($r.warn -match 'refusing') -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $zen) 'evil.cfg')))
    $root = Join-Path $scratch 'denied'
    $zen = New-ZenDir (Join-Path $root 'ProgramFiles/Zen Twilight'); $p = Get-Paths $zen
    New-Item -ItemType Directory -Path $p.cfg -Force | Out-Null   # writing a file over a directory raises a real UnauthorizedAccessException
    $r = Invoke-ChromeProbe $definition $root
    Assert-Condition 'access denied: deferred warning, not success, run continues' (($null -eq $r.error) -and ($r.warn -match 'MiOS chrome deferred') -and ($r.ok -notmatch 'chrome installed') -and (Test-Path -LiteralPath $p.policy))

    Assert-Condition 'a source that is not a MiOS render is refused, nothing written' (Test-RefusesForeignSource $definition (Join-Path $scratch 'foreign-source'))

    Write-Host "`n[7] install-folder discovery" -ForegroundColor Yellow
    $root = Join-Path $scratch 'registry'
    $elsewhere = New-ZenDir (Join-Path $root 'D/Apps/ZenT')
    $decoy = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $null = Invoke-ChromeProbe $definition $root -RegistryDirs @($elsewhere)
    Assert-Condition 'registry-named folder wins over the folder search' ((Test-Path -LiteralPath (Get-Paths $elsewhere).cfg) -and -not (Test-Path -LiteralPath (Get-Paths $decoy).cfg))
    $root = Join-Path $scratch 'registry-stale'
    $real = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $null = Invoke-ChromeProbe $definition $root -RegistryDirs @((Join-Path $root 'gone'))
    Assert-Condition 'a registry folder without zen.exe is skipped' (Test-Path -LiteralPath (Get-Paths $real).cfg)
    Assert-Condition 'Twilight package prefers the Twilight folder over stable (machine scope)' (Test-TwilightPreferred $definition (Join-Path $scratch 'channels'))
    $root = Join-Path $scratch 'override'
    $ovr = New-ZenDir (Join-Path $root 'custom/zen')
    $null = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $null = Invoke-ChromeProbe $definition $root @{ 'browser_ai|install_dir' = $ovr }
    Assert-Condition '[browser_ai].install_dir override wins' (Test-Path -LiteralPath (Get-Paths $ovr).cfg)
    $root = Join-Path $scratch 'portable'
    $port = New-ZenDir (Join-Path $root 'LocalAppData/Microsoft/WinGet/Packages/Zen-Team.Zen-Browser.Twilight_x/zen')
    $null = Invoke-ChromeProbe $definition $root
    Assert-Condition 'winget portable package folder found by the bounded search' (Test-Path -LiteralPath (Get-Paths $port).cfg)

    Write-Host "`n[9] repair task: puts the chrome back after a Zen update" -ForegroundColor Yellow
    $root = Join-Path $scratch 'repair-user'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight'); $p = Get-Paths $zen
    $r = Invoke-ChromeProbe $definition $root
    $t = $r.tasks['MiOS Zen chrome repair']
    $stash = Join-Path $root 'LocalAppData/MiOS/zen-chrome'
    Assert-Condition 'per-user Zen: repair task registered' ($null -eq $r.error -and $null -ne $t) $r.error
    Assert-Condition 'per-user Zen: task runs as the user, not elevated' ($t -and $t.Principal.UserId -ne 'SYSTEM' -and $t.Principal.RunLevel -eq 'Limited')
    Assert-Condition 'triggers: startup, logon and a 15 min repeat' ($t -and (($t.Triggers.Kind | Sort-Object) -join ',') -eq 'logon,repeat,startup' -and ($t.Triggers | Where-Object Kind -eq 'repeat').Every.TotalMinutes -eq 15)
    Assert-Condition 'per-user stash under LOCALAPPDATA holds the cfg (== mirror) and repair.ps1' ((Get-Sha (Join-Path $stash 'mios-zen-autoconfig.cfg')) -eq $mirrorSha -and (Test-Path -LiteralPath (Join-Path $stash 'repair.ps1')))
    Assert-Condition 'task action runs the stashed repair.ps1' ($t -and $t.Action.Argument.Contains((Join-Path $stash 'repair.ps1')))
    $okRepair = Test-RepairRestores $definition (Join-Path $scratch 'repair-run')
    Assert-Condition 'repair.ps1 restores cfg, autoconfig.js and policies.json after an update wipes them' $okRepair
    $root = Join-Path $scratch 'repair-machine'
    $zen = New-ZenDir (Join-Path $root 'ProgramFiles/Zen Twilight')
    $r = Invoke-ChromeProbe $definition $root
    Assert-Condition 'machine Zen: SYSTEM task with the stash under ProgramFiles\MiOS' (Test-MachineTask $definition (Join-Path $scratch 'repair-machine2'))
    $root = Join-Path $scratch 'repair-off'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $null = Invoke-ChromeProbe $definition $root
    $r = Invoke-ChromeProbe $definition $root @{ 'browser_ai|mios_chrome' = 'false' } -Tasks $r.tasks
    Assert-Condition 'chrome off: task removed and stash deleted' ($r.tasks.Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $root 'LocalAppData/MiOS/zen-chrome')))
    $root = Join-Path $scratch 'repair-disabled'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $r = Invoke-ChromeProbe $definition $root @{ 'browser_ai|repair_task' = 'false' }
    Assert-Condition 'repair_task = false: no task' ($null -eq $r.error -and $r.tasks.Count -eq 0)
    $root = Join-Path $scratch 'repair-denied'
    $zen = New-ZenDir (Join-Path $root 'LocalAppData/Programs/Zen Twilight')
    $r = Invoke-ChromeProbe $definition $root -TaskDenied
    Assert-Condition 'task registration denied: reported as deferred, run carries on' ($null -eq $r.error -and $r.warn -match 'repair task deferred' -and $r.ok -match 'MiOS Portal chrome installed') $r.error

    Write-Host "`n[8] negative side: production mutants must be caught" -ForegroundColor Yellow
    $mutants = @(
        @{ name = 'code default back on'; find = "-Key 'mios_chrome' -Default 'false'"; repl = "-Key 'mios_chrome' -Default 'true'"; test = 'Test-DefaultOff' },
        @{ name = 'no idempotency check'; find = '[Convert]::ToBase64String($have) -cne [Convert]::ToBase64String($want)'; repl = '$true'; test = 'Test-Idempotent' },
        @{ name = 'no foreign backup'; find = 'Copy-Item -LiteralPath $f -Destination "$f.mios-backup" -ErrorAction Stop'; repl = '$null = 0'; test = 'Test-ForeignBackup' },
        @{ name = 'ownership-blind off-switch'; find = 'if (& $isOurStub $stubPath) {'; repl = 'if (Test-Path -LiteralPath $stubPath) {'; test = 'Test-OffForeignOnly' },
        @{ name = 'ownership-blind cfg off-switch'; find = 'if (& $isOurCfg $cfgPath) {'; repl = 'if (Test-Path -LiteralPath $cfgPath) {'; test = 'Test-OffForeignCfgKept' },
        @{ name = 'no source render check'; find = '-not $utf8.GetString($want).Contains($marker)'; repl = '$false'; test = 'Test-RefusesForeignSource' },
        @{ name = 'no Twilight preference'; find = '$twilight = $Package -match ''Twilight'''; repl = '$twilight = $false'; test = 'Test-TwilightPreferred' },
        @{ name = 'repair skips the chrome'; find = '(''Install-MiosZenChrome -InstallDir $dir'; repl = '(''# Install-MiosZenChrome -InstallDir $dir'; test = 'Test-RepairRestores' },
        @{ name = 'repair skips policies.json'; find = '''    Copy-Item -LiteralPath $sp -Destination $dp;'; repl = '''    $null = $sp;'; test = 'Test-RepairRestores' },
        @{ name = 'machine task not SYSTEM'; find = "New-ScheduledTaskPrincipal -UserId 'SYSTEM'"; repl = "New-ScheduledTaskPrincipal -UserId 'fixture\\user'"; test = 'Test-MachineTask' }
    )
    $i = 0
    foreach ($m in $mutants) {
        $i++
        if (-not $definition.Contains($m.find)) { Assert-Condition "mutant '$($m.name)' anchor present in production" $false; continue }
        $mutated = $definition.Replace($m.find, $m.repl)
        $held = & $m.test $mutated (Join-Path $scratch "mutant-$i")
        Assert-Condition "mutant '$($m.name)' is caught by $($m.test)" (-not $held)
    }
} finally {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host "  Passed = $script:passed, Failed = $script:failed, Skipped = $script:skipped" -ForegroundColor Cyan
if ($script:failed -gt 0) { exit 1 }
exit 0
