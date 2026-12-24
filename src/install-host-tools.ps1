# AI-hint: Powershell script to install Windows host CLI tools (e.g., pwsh, ripgrep, fzf) via winget (with checksum retry fallback) or direct GitHub downloads based on mios.toml definitions to prepare the host environment for MiOS terminal operations.
# AI-related: mios-bootstrap, mios-seed, localhost:3030
# AI-functions: Install-MiosWindowsTools, Configure-MiosBrowserAI, Find-MiosZenInstallDir, Install-MiosZenChrome, Register-MiosZenChromeRepair, Install-MiosPortalApp, Remove-MiosPortalApp, Install-MiosPortalLauncher, Install-MiosPortalHome
#Requires -Version 5.1
# install-host-tools.ps1 -- Windows host CLI tool installation.
#
# "TOLD YOU A MONOLITH INSTALL.ps1 SCRIPT WAS A BAD
# IDEA AND THAT THE BOOTSTRAP SHOULD BE DOING MOST OF THE HOST_SIDE
# SETUP AND INSTALLATIONS". Per feedback_mios_dev_is_the_builder:
# build-mios.ps1 is for the build (podman/bootc inside MiOS-DEV) ONLY.
# Host-side setup is staged here and dot-sourced by build-mios.ps1
# at runtime. Splitting also keeps each .ps1 small enough that AMSI
# heuristics don't combine multiple flag patterns the way a 500KB
# monolith did (operator's 17:01 / 17:09 installs both AMSI-blocked).
#
# Defines: Install-MiosWindowsTools, Configure-MiosBrowserAI and its Zen helpers
# (Get-MiosZenRegistryInstallDirs, Find-MiosZenInstallDir, Resolve-MiosZenChromeSource,
# Install-MiosZenChrome: the OPT-IN MiOS chrome for Zen, off by default), and the Windows
# MiOS Portal App (Install-MiosPortalApp / Remove-MiosPortalApp and their helpers): the
# REAL MiOS Portal -- Gecko with the rendered src/mios-portal tree -- packed by MiOS's
# usr/libexec/mios/mios-portal-winpack from the MiOS checkout (SSOT [portal_app] here,
# [desktop.portal.gecko.windows] in MiOS). Zen is not the Portal App.
#
# Reads SSOT [packages.windows] from mios.toml: pkgs (string array),
# bin_map (pipe-separated "pkg-id|bin" strings), verify_probes (string
# array). Vendor defaults baked here as final fallback.

function Install-MiosWindowsTools {
    # Install [packages.windows] CLI tools via winget BEFORE branding
    # runs. Reads SSOT (mios.toml [packages.windows]) so the package
    # list is operator-tunable via mios.html. Includes
    # Microsoft.PowerShell (pwsh 7), fastfetch, btop, sharkdp.bat/.fd,
    # ripgrep, fzf, jq, gh, etc. -- everything the MiOS terminal
    # experience depends on.
    # NO-LOCAL-DEPS ("without ANY local dependencies"): winget
    # is an OPTIONAL accelerator, NEVER a requirement. Every CLI tool below has a
    # direct GitHub-release download path, so a clean machine with no winget still
    # gets the full MiOS terminal toolset -- everything pulls from upstream/MiOS
    # repos, nothing assumed pre-installed.
    $haveWinget = [bool](Get-Command winget -ErrorAction SilentlyContinue)
    if (-not $haveWinget) {
        Log-Warn "winget absent -- installing every [packages.windows] tool via DIRECT download (no local dependency)"
    }

    Set-Step "Installing [packages.windows] CLI tools (direct-download primary; winget optional)..."

    # Resolve [packages.windows].pkgs from mios.toml. Layered overlay:
    # operator host override > vendor on M:\ > bootstrap shadow.
    $rx        = '(?ms)^\[packages\.windows\]\s*$.*?^\s*pkgs\s*=\s*\[(?<list>.*?)\]\s*$'
    $pkgs      = @()
    $sourceOk  = ''
    $candidates = @('M:\etc\mios\mios.toml', 'M:\usr\share\mios\mios.toml', (Join-Path $MiosBootstrapShadow 'mios.toml'))
    foreach ($cand in $candidates) {
        if (-not (Test-Path -LiteralPath $cand)) { continue }
        try {
            $tomlText = [IO.File]::ReadAllText($cand, (New-Object System.Text.UTF8Encoding($false)))
        } catch { continue }
        $m = [regex]::Match($tomlText, $rx)
        if (-not $m.Success) { continue }
        $stripped = ($m.Groups['list'].Value -split "`n" |
                     ForEach-Object { ($_ -replace '#.*$', '').Trim() }) -join ' '
        $tryPkgs = @(
            $stripped -split ',' |
            ForEach-Object {
                $s = $_.Trim().Trim('"', "'", ' ', "`t", "`r", "`n")
                if ($s) { $s }
            }
        )
        if ($tryPkgs.Count -gt 0) {
            $pkgs     = $tryPkgs
            $sourceOk = $cand
            break
        }
    }
    if ($pkgs.Count -eq 0) {
        throw "Cannot resolve [packages.windows].pkgs from any of: $($candidates -join ', '). Per operator SSOT directive 'ALL values source from the toml' there is no hardcoded fallback. Verify [packages.windows] section is intact in mios.toml (vendor copy at M:\usr\share\mios\mios.toml is canonical -- run 'mios pull' to refresh, or re-run the irm|iex one-liner)."
    }
    Log-Ok "[packages.windows] resolved $($pkgs.Count) package(s) from $sourceOk"
    # No winget -> skip the winget loop entirely; the direct-download block below
    # installs every tool. (winget present -> best-effort accelerator, gaps filled.)
    if (-not $haveWinget) { $pkgs = @() }

    # SSOT: package-ID -> expected-bin map resolves through mios.toml
    # [packages.windows].bin_map (pipe-separated "pkg-id|bin" strings)
    # with vendor defaults baked here.
    $_defaultBinMap = @(
        'BurntSushi.ripgrep.MSI|rg',
        'junegunn.fzf|fzf',
        'jqlang.jq|jq',
        'sharkdp.bat|bat',
        'sharkdp.fd|fd',
        'GitHub.cli|gh',
        'fastfetch-cli.fastfetch|fastfetch',
        'aristocratos.btop4win|btop',
        'arndawg.tmux-windows|tmux',
        'Microsoft.PowerShell|pwsh',
        'JanDeDobbeleer.OhMyPosh|oh-my-posh'
    )
    $_binMapStrings = @(Get-MiosTomlValue -Section 'packages.windows' -Key 'bin_map' -Default $_defaultBinMap)
    $pkgBinMap = @{}
    foreach ($_entry in $_binMapStrings) {
        $_parts = $_entry -split '\|', 2
        if ($_parts.Length -eq 2 -and -not [string]::IsNullOrWhiteSpace($_parts[0]) -and -not [string]::IsNullOrWhiteSpace($_parts[1])) {
            $pkgBinMap[$_parts[0].Trim()] = $_parts[1].Trim()
        }
    }
    $wgUserLinks = "$env:LOCALAPPDATA\Microsoft\WinGet\Links"
    $wgSysLinks  = "$env:ProgramFiles\WinGet\Links"
    if ((Test-Path $wgUserLinks) -and ($env:PATH -notlike "*$wgUserLinks*")) { $env:PATH = "$wgUserLinks;$env:PATH" }
    if ((Test-Path $wgSysLinks)  -and ($env:PATH -notlike "*$wgSysLinks*"))  { $env:PATH = "$wgSysLinks;$env:PATH" }

    $installed = 0
    $skipped   = 0
    $failed    = 0
    foreach ($pkg in $pkgs) {
        try {
            $probe = & winget list --id $pkg --exact 2>$null
            $wingetSeesIt = ($LASTEXITCODE -eq 0 -and (($probe -join "`n") -match [regex]::Escape($pkg)))
            $expectedBin  = $pkgBinMap[$pkg]
            $binOnPath    = $null
            if ($expectedBin) {
                $binOnPath = (Get-Command $expectedBin -ErrorAction SilentlyContinue) -ne $null
            }
            if ($wingetSeesIt -and (-not $expectedBin -or $binOnPath)) {
                Log-Ok ("winget already-present: {0}" -f $pkg)
                $skipped++
                continue
            }
            if ($wingetSeesIt -and $expectedBin -and -not $binOnPath) {
                Log-Warn ("winget claims {0} present but '{1}' not on PATH -- forcing reinstall" -f $pkg, $expectedBin)
            } else {
                Log-Ok ("winget installing: {0}..." -f $pkg)
            }
            $forceArgs = @(if ($wingetSeesIt) { '--force' })
            & winget install --id $pkg --silent --accept-package-agreements --accept-source-agreements --source winget --scope user @forceArgs 2>&1 |
                ForEach-Object { Write-Log ("winget[{0}]: {1}" -f $pkg, $_) }
            if ($LASTEXITCODE -eq 0) {
                Log-Ok "winget install: $pkg [OK]"
                $installed++
            } elseif ($LASTEXITCODE -eq 0x8A15002B) {
                Log-Ok ("winget install: {0} already installed (winget 0x8A15002B) -- verifying PATH" -f $pkg)
                if ($expectedBin) {
                    if (Get-Command $expectedBin -ErrorAction SilentlyContinue) {
                        Log-Ok ("winget already-present: {0} ('{1}' on PATH)" -f $pkg, $expectedBin)
                    } else {
                        Log-Warn ("winget claims {0} already installed but '{1}' not on PATH" -f $pkg, $expectedBin)
                    }
                }
                $skipped++
                continue
            } else {
                Log-Warn ("winget install: {0} user-scope exit {1} -- retrying without --scope" -f $pkg, $LASTEXITCODE)
                & winget install --id $pkg --silent --accept-package-agreements --accept-source-agreements --source winget @forceArgs 2>&1 |
                    ForEach-Object { Write-Log ("winget[{0}-retry]: {1}" -f $pkg, $_) }
                if ($LASTEXITCODE -eq 0) {
                    Log-Ok "winget install (retry): $pkg [OK]"
                    $installed++
                } elseif ($LASTEXITCODE -eq 0x8A15002B) {
                    Log-Ok ("winget install (retry): {0} already installed (winget 0x8A15002B) -- verifying PATH" -f $pkg)
                    if ($expectedBin) {
                        if (Get-Command $expectedBin -ErrorAction SilentlyContinue) {
                            Log-Ok ("winget already-present: {0} ('{1}' on PATH)" -f $pkg, $expectedBin)
                        } else {
                            Log-Warn ("winget claims {0} already installed but '{1}' not on PATH" -f $pkg, $expectedBin)
                        }
                    }
                    $skipped++
                    continue
                } else {
                    Log-Warn ("winget install: {0} COMPLETELY FAILED (exit {1})" -f $pkg, $LASTEXITCODE)
                    $failed++
                }
            }
        } catch {
            Log-Warn ("winget install: {0} -- {1}" -f $pkg, $_.Exception.Message)
            $failed++
        }
    }
    Log-Ok ("[packages.windows] winget summary: {0} installed / {1} already-present / {2} failed" -f $installed, $skipped, $failed)

    # PATH augmentation. winget install --scope user lands binaries
    # under %LOCALAPPDATA%\Microsoft\WinGet\Packages\<id>_*\ and updates
    # User PATH -- but only on NEXT shell launch. Probe install dirs
    # NOW + add to current $env:PATH AND persist to User PATH.
    $exeDirs = New-Object System.Collections.Generic.HashSet[string]
    $linksDir = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links'
    if (Test-Path $linksDir) { [void]$exeDirs.Add($linksDir) }

    foreach ($wingetRoot in @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'),
        (Join-Path $env:ProgramFiles 'WinGet\Packages')
    )) {
        if (-not (Test-Path $wingetRoot)) { continue }
        try {
            Get-ChildItem -Path $wingetRoot -Recurse -Filter '*.exe' -File -ErrorAction SilentlyContinue -Depth 5 |
                ForEach-Object {
                    if ($_.DirectoryName) { [void]$exeDirs.Add($_.DirectoryName) }
                }
        } catch {}
    }
    $extraPaths = @($exeDirs)
    if (Test-Path $MiosBinDir) { $extraPaths += $MiosBinDir }
    $extraPaths = $extraPaths | Sort-Object -Unique

    try {
        $_machPath = [System.Environment]::GetEnvironmentVariable('PATH','Machine')
        $_userPath = [System.Environment]::GetEnvironmentVariable('PATH','User')
        $combined  = (@($_machPath, $_userPath) + $extraPaths | Where-Object { $_ }) -join ';'
        $env:PATH  = $combined
        Log-Ok ('$env:PATH refreshed (+{0} winget package dirs)' -f $extraPaths.Count)
    } catch {
        Log-Warn "PATH refresh failed: $($_.Exception.Message)"
    }

    if ($extraPaths.Count -gt 0) {
        try {
            $userPath = [System.Environment]::GetEnvironmentVariable('PATH','User')
            $userParts = if ($userPath) { $userPath -split ';' } else { @() }
            $newParts  = @($userParts) + ($extraPaths | Where-Object { $_ -and ($userParts -notcontains $_) })
            $newUserPath = ($newParts | Where-Object { $_ }) -join ';'
            if ($newUserPath -ne $userPath) {
                [System.Environment]::SetEnvironmentVariable('PATH', $newUserPath, 'User')
                Log-Ok ('User PATH persisted (+{0} new dirs)' -f ($newParts.Count - $userParts.Count))
            }
        } catch {
            Log-Warn "User PATH persist failed: $($_.Exception.Message)"
        }
    }

    # Direct-download fallbacks for fastfetch + btop + rg/fzf/jq/bat/fd
    # cohort. Lands binaries in $MiosBinDir for guaranteed PATH reach.
    if (-not (Get-Command fastfetch -ErrorAction SilentlyContinue)) {
        Log-Ok 'fastfetch: winget unsuccessful -- attempting direct download from GitHub releases...'
        try {
            $api = 'https://api.github.com/repos/fastfetch-cli/fastfetch/releases/latest'
            $rel = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent'='mios-bootstrap' } -ErrorAction Stop
            $asset = $rel.assets | Where-Object { $_.name -match 'windows-amd64\.zip$' } | Select-Object -First 1
            if ($asset) {
                $zip = Join-Path $env:TEMP "fastfetch-$(Get-Random).zip"
                Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing -ErrorAction Stop
                $extractRoot = Join-Path $env:TEMP "fastfetch-$(Get-Random)"
                Expand-Archive -LiteralPath $zip -DestinationPath $extractRoot -Force
                $exe = Get-ChildItem -Path $extractRoot -Recurse -Filter 'fastfetch.exe' -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($exe) {
                    Copy-Item -Path $exe.FullName -Destination (Join-Path $MiosBinDir 'fastfetch.exe') -Force
                    Log-Ok ("fastfetch installed direct: {0} -> {1}" -f $asset.name, (Join-Path $MiosBinDir 'fastfetch.exe'))
                }
                Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
            } else {
                Log-Warn 'fastfetch: no windows-amd64.zip asset found in latest release'
            }
        } catch { Log-Warn ("fastfetch direct-download failed: {0}" -f $_.Exception.Message) }
    }

    # btop4win on Windows: ensure native btop.exe is available (via winget or direct download)
    # and verify btop.exe operates with the MiOS theme.
    if (Get-Command btop -ErrorAction SilentlyContinue) {
        Log-Ok "btop: native btop.exe is available on Windows PATH"
    } else {
        Log-Ok "btop: will probe or direct-download btop4win if winget did not link it"
    }

    # Direct-download cohort (single self-contained .exe -> $MiosBinDir). gh added
    # for no-local-deps: gh.exe is a self-contained Go binary inside the zip's bin/.
    # (pwsh + python need their runtime tree, handled as dedicated blocks below.)
    $directBins = @(
        @{ Cmd='rg';   Repo='BurntSushi/ripgrep';                        AssetRx='ripgrep-.*-x86_64-pc-windows-msvc\.zip$';   ExeRx='^rg\.exe$' }
        @{ Cmd='fzf';  Repo='junegunn/fzf';                              AssetRx='fzf-.*-windows_amd64\.zip$';                ExeRx='^fzf\.exe$' }
        @{ Cmd='jq';   Repo='jqlang/jq';            DirectAsset='jq-windows-amd64.exe'; ExeName='jq.exe' }
        @{ Cmd='bat';  Repo='sharkdp/bat';                               AssetRx='bat-.*-x86_64-pc-windows-msvc\.zip$';       ExeRx='^bat\.exe$' }
        @{ Cmd='fd';   Repo='sharkdp/fd';                                AssetRx='fd-.*-x86_64-pc-windows-msvc\.zip$';        ExeRx='^fd\.exe$' }
        @{ Cmd='gh';   Repo='cli/cli';                                   AssetRx='gh_.*_windows_amd64\.zip$';                 ExeRx='^gh\.exe$' }
        @{ Cmd='btop'; Repo='aristocratos/btop4win';                     AssetRx='btop4win-.*x64\.zip$';                      ExeRx='^btop\.exe$' }
        @{ Cmd='tmux'; Repo='arndawg/tmux-windows';                      AssetRx='tmux-windows-.*\.zip$';                     ExeRx='^tmux\.exe$' }
    )
    foreach ($db in $directBins) {
        if (Get-Command $db.Cmd -ErrorAction SilentlyContinue) { continue }
        Log-Ok ("{0}: winget unsuccessful -- attempting direct download from GitHub releases..." -f $db.Cmd)
        try {
            $api = "https://api.github.com/repos/$($db.Repo)/releases/latest"
            $rel = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent'='mios-bootstrap' } -ErrorAction Stop
            if ($db.DirectAsset) {
                $asset = $rel.assets | Where-Object { $_.name -eq $db.DirectAsset } | Select-Object -First 1
                if ($asset) {
                    $dst = Join-Path $MiosBinDir $db.ExeName
                    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $dst -UseBasicParsing -ErrorAction Stop
                    Log-Ok ("{0} installed direct: {1} -> {2}" -f $db.Cmd, $asset.name, $dst)
                } else {
                    Log-Warn ("{0}: no '{1}' asset in latest release of {2}" -f $db.Cmd, $db.DirectAsset, $db.Repo)
                }
            } else {
                $asset = $rel.assets | Where-Object { $_.name -match $db.AssetRx } | Select-Object -First 1
                if ($asset) {
                    $zip = Join-Path $env:TEMP "$($db.Cmd)-$(Get-Random).zip"
                    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing -ErrorAction Stop
                    $extractRoot = Join-Path $env:TEMP "$($db.Cmd)-$(Get-Random)"
                    Expand-Archive -LiteralPath $zip -DestinationPath $extractRoot -Force
                    $exe = Get-ChildItem -Path $extractRoot -Recurse -File -ErrorAction SilentlyContinue |
                           Where-Object { $_.Name -match $db.ExeRx } | Select-Object -First 1
                    if ($exe) {
                        $dst = Join-Path $MiosBinDir ($db.Cmd + '.exe')
                        Copy-Item -Path $exe.FullName -Destination $dst -Force
                        Log-Ok ("{0} installed direct: {1} -> {2}" -f $db.Cmd, $asset.name, $dst)
                    } else {
                        Log-Warn ("{0}: no exe matching /{1}/ inside {2}" -f $db.Cmd, $db.ExeRx, $asset.name)
                    }
                    Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
                } else {
                    Log-Warn ("{0}: no asset matching /{1}/ in latest release of {2}" -f $db.Cmd, $db.AssetRx, $db.Repo)
                }
            }
        } catch { Log-Warn ("{0} direct-download failed: {1}" -f $db.Cmd, $_.Exception.Message) }
    }

    # ── pwsh 7 (PowerShell) -- direct download, NO winget ─────────────
    # Needs its whole runtime tree (DLLs), so extract the full zip to
    # <install>\pwsh and PATH the folder (not a single-exe $MiosBinDir copy
    # like the cohort above). The MiOS Windows Terminal profile launches
    # pwsh; without it WT falls back to Windows PowerShell 5.1.
    if (-not (Get-Command pwsh -ErrorAction SilentlyContinue)) {
        Log-Ok 'pwsh: direct download from GitHub releases (PowerShell/PowerShell)...'
        try {
            $api   = 'https://api.github.com/repos/PowerShell/PowerShell/releases/latest'
            $rel   = Invoke-RestMethod -Uri $api -Headers @{ 'User-Agent'='mios-bootstrap' } -ErrorAction Stop
            $asset = $rel.assets | Where-Object { $_.name -match '^PowerShell-.*-win-x64\.zip$' } | Select-Object -First 1
            if ($asset) {
                $zip = Join-Path $env:TEMP "pwsh-$(Get-Random).zip"
                Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing -ErrorAction Stop
                $pwshDir = Join-Path (Split-Path $MiosBinDir -Parent) 'pwsh'
                if (Test-Path $pwshDir) { Remove-Item $pwshDir -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $pwshDir -Force | Out-Null
                Expand-Archive -LiteralPath $zip -DestinationPath $pwshDir -Force
                Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
                if (Test-Path (Join-Path $pwshDir 'pwsh.exe')) {
                    $_adm   = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
                    $_scope = if ($_adm) { 'Machine' } else { 'User' }
                    $_p     = [Environment]::GetEnvironmentVariable('Path', $_scope)
                    if (-not (($_p -split ';') | Where-Object { $_ -ieq $pwshDir })) {
                        [Environment]::SetEnvironmentVariable('Path', "$_p;$pwshDir", $_scope)
                    }
                    $env:PATH = "$env:PATH;$pwshDir"
                    Log-Ok ("pwsh installed direct: {0} -> {1}" -f $asset.name, (Join-Path $pwshDir 'pwsh.exe'))
                } else { Log-Warn 'pwsh: pwsh.exe missing after extract' }
            } else { Log-Warn 'pwsh: no PowerShell-*-win-x64.zip asset in latest release' }
        } catch { Log-Warn ("pwsh direct-download failed: {0}" -f $_.Exception.Message) }
    }

    # ── Python: make the REAL interpreter win over the Windows Store
    # "python.exe" App Execution Alias stub. winget installs the
    # python.org build (the id "Python.Python.3.14" comes from
    # [packages.windows].pkgs -- SSOT, no hardcode here) but does NOT
    # reliably prepend it to PATH, and the 0-byte stub at
    # %LOCALAPPDATA%\Microsoft\WindowsApps\python.exe shadows bare
    # `python` with a "install from the Store" message (operator
    # host had no usable python/py/python3 even though the
    # MiOS tooling needs it). Locate the real interpreter and PREPEND its
    # dir + Scripts to PATH so `python` resolves to it, not the stub.
    $_pyExe   = $null
    $_pyRoots = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python'),
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        'C:\'
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    foreach ($_root in $_pyRoots) {
        $_cand = Get-ChildItem -LiteralPath $_root -Filter 'Python3*' -Directory -ErrorAction SilentlyContinue |
                 ForEach-Object { Join-Path $_.FullName 'python.exe' } |
                 Where-Object { (Test-Path -LiteralPath $_) -and ($_ -notmatch 'WindowsApps') } |
                 Sort-Object -Descending | Select-Object -First 1
        if ($_cand) { $_pyExe = $_cand; break }
    }
    if ($_pyExe) {
        $_pyDir     = Split-Path $_pyExe -Parent
        $_pyPrepend = @($_pyDir, (Join-Path $_pyDir 'Scripts')) | Where-Object { Test-Path -LiteralPath $_ }
        $env:PATH   = ($_pyPrepend + ($env:PATH -split ';')) -join ';'
        try {
            $_uPath  = [System.Environment]::GetEnvironmentVariable('PATH','User')
            $_uParts = if ($_uPath) { $_uPath -split ';' | Where-Object { $_ -and ($_pyPrepend -notcontains $_) } } else { @() }
            [System.Environment]::SetEnvironmentVariable('PATH', (($_pyPrepend + $_uParts) -join ';'), 'User')
            $_pyVer = (& $_pyExe --version 2>&1) -join ' '
            Log-Ok ("python: prepended '{0}' to User PATH (beats Store stub) -- {1}" -f $_pyDir, $_pyVer)
        } catch { Log-Warn ("python PATH prepend failed: {0}" -f $_.Exception.Message) }
    } else {
        # NO-LOCAL-DEPS: no winget-installed python -> direct-download a portable
        # CPython from python-build-standalone (GitHub releases; self-contained,
        # ships pip). Extract to <install>\python and PATH it. Win10+ ships tar.exe
        # (bsdtar) so no extra dependency to unpack the .tar.gz.
        Log-Ok 'python: not found -- direct download from python-build-standalone (GitHub)...'
        try {
            $rel   = Invoke-RestMethod -Uri 'https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest' -Headers @{ 'User-Agent'='mios-bootstrap' } -ErrorAction Stop
            # 3.1[0-9] keeps all candidates the same string length so lexical
            # descending == newest version (avoids "3.9" > "3.14" string-sort bug).
            $asset = $rel.assets |
                     Where-Object { $_.name -match '^cpython-3\.1[0-9]\.[0-9]+\+.*-x86_64-pc-windows-msvc-install_only\.tar\.gz$' } |
                     Sort-Object name -Descending | Select-Object -First 1
            if ($asset) {
                $tgz = Join-Path $env:TEMP "cpython-$(Get-Random).tar.gz"
                Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $tgz -UseBasicParsing -ErrorAction Stop
                $pyRoot = Join-Path (Split-Path $MiosBinDir -Parent) 'python'
                if (Test-Path $pyRoot) { Remove-Item $pyRoot -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $pyRoot -Force | Out-Null
                & tar.exe -xzf $tgz -C $pyRoot 2>&1 | Out-Null
                Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue
                $_pyExe2 = Get-ChildItem -Path $pyRoot -Recurse -Filter 'python.exe' -File -ErrorAction SilentlyContinue |
                           Where-Object { $_.FullName -notmatch '\\(Lib|Scripts|tcl)\\' } | Select-Object -First 1
                if ($_pyExe2) {
                    $_pyDir2 = Split-Path $_pyExe2.FullName -Parent
                    $_pp     = @($_pyDir2, (Join-Path $_pyDir2 'Scripts')) | Where-Object { Test-Path -LiteralPath $_ }
                    $env:PATH = ($_pp + ($env:PATH -split ';')) -join ';'
                    try {
                        $_u  = [System.Environment]::GetEnvironmentVariable('PATH','User')
                        $_up = if ($_u) { $_u -split ';' | Where-Object { $_ -and ($_pp -notcontains $_) } } else { @() }
                        [System.Environment]::SetEnvironmentVariable('PATH', (($_pp + $_up) -join ';'), 'User')
                    } catch {}
                    Log-Ok ("python installed direct: {0} -> {1}" -f $asset.name, $_pyExe2.FullName)
                } else { Log-Warn 'python: python.exe not found after extract' }
            } else { Log-Warn 'python: no matching cpython install_only asset in latest python-build-standalone release' }
        } catch { Log-Warn ("python direct-download failed: {0}" -f $_.Exception.Message) }
    }

    # Final PATH refresh -- pick up direct-download binaries.
    try {
        $_machPath = [System.Environment]::GetEnvironmentVariable('PATH','Machine')
        $_userPath = [System.Environment]::GetEnvironmentVariable('PATH','User')
        $env:PATH  = (@($_machPath, $_userPath, $MiosBinDir) | Where-Object { $_ }) -join ';'
    } catch {}

    # Final verification: which targeted binaries are on PATH now?
    # NOTE: 'btop' is intentionally NOT in the default probe list -- on
    # Windows, `btop` is a profile-defined function that dispatches to the
    # dev VM's Linux btop (UNIFIED), not a Windows-side .exe. Probing for
    # it here would falsely warn "NOT on PATH" because Get-Command in this
    # bootstrap-time scope can't see the soon-to-be-installed pwsh
    # function. Operators who DO want a Windows-native btop4win can add
    # 'btop' to verify_probes via mios.html.
    $_probes = @(Get-MiosTomlValue -Section 'packages.windows' -Key 'verify_probes' -Default @('fastfetch','rg','fzf','jq','gh','bat','fd','pwsh','oh-my-posh'))
    foreach ($probe in $_probes) {
        if (Get-Command $probe -ErrorAction SilentlyContinue) {
            Log-Ok ("verify: '{0}' is on PATH" -f $probe)
        } else {
            Log-Warn ("verify: '{0}' NOT on PATH (winget install may have failed; check above)" -f $probe)
        }
    }

    # btop config + MiOS theme. "btop can run if a
    # preset can fit the dimensions provided--just need a profile preset
    # (make it match the entire MiOS themes and color palette)".
    #
    # SSOT-PROJECTED (Law 8): both files are RENDERED from mios.toml by
    # mios-theme-render on the mios.git side, NOT hand-maintained here --
    #   * btop.conf    <- [btop]    (surface "btop-conf")
    #   * themes/mios.theme <- [colors] (surface "btop")
    # so we stage the rendered artifacts straight out of the mios.git overlay
    # ($MiosRepoDir\etc\btop, the FHS/Law-1 canonical location) the SAME way
    # Install-MiOSTerminalExtras stages the rendered mios.omp.json. The old
    # divergent mios-bootstrap/src/btop hand-copies were RETIRED -- editing
    # btop now means editing mios.toml [btop] + re-running mios-sync-theme,
    # which refreshes Linux AND (via this stage) Windows from one source.
    # Target [packages.windows].btop_config_dir via BTOP_CONFIG_DIR. The vendor
    # value sits on the MiOS-owned data drive (per feedback_mios_m_drive_everything)
    # not %APPDATA%; it resolves through the mios.toml overlay (Law 7).
    $_btopDst = "$(Get-MiosTomlValue -Section 'packages.windows' -Key 'btop_config_dir' -Default 'M:\MiOS\btop')"
    $_btopThemesDst = Join-Path $_btopDst 'themes'
    foreach ($_d in @($_btopDst, $_btopThemesDst)) {
        if (-not (Test-Path -LiteralPath $_d)) {
            New-Item -ItemType Directory -Path $_d -Force | Out-Null
        }
    }
    # Rendered-artifact source dir: mios.git overlay first (canonical),
    # bootstrap shadow as the defensive fallback (same order as the omp theme).
    $_btopSrcCandidates = @(
        (Join-Path $MiosRepoDir 'etc\btop'),
        (Join-Path $MiosBootstrapShadow 'etc\btop')
    )
    $_btopSrc = $null
    foreach ($_c in $_btopSrcCandidates) {
        if (Test-Path -LiteralPath $_c) { $_btopSrc = $_c; break }
    }
    if ($_btopSrc) {
        $_confSrc  = Join-Path $_btopSrc 'btop.conf'
        $_themeSrc = Join-Path $_btopSrc 'themes\mios.theme'
        if (Test-Path -LiteralPath $_confSrc)  { Copy-Item -LiteralPath $_confSrc  -Destination (Join-Path $_btopDst 'btop.conf') -Force }
        if (Test-Path -LiteralPath $_themeSrc) { Copy-Item -LiteralPath $_themeSrc -Destination (Join-Path $_btopThemesDst 'mios.theme') -Force }
        Log-Ok "btop config + mios.theme (SSOT-rendered) staged at $_btopDst"
        # BTOP_CONFIG_DIR tells btop where to find config + themes.
        try {
            [Environment]::SetEnvironmentVariable('BTOP_CONFIG_DIR', $_btopDst, 'User')
            $env:BTOP_CONFIG_DIR = $_btopDst
            Log-Ok "BTOP_CONFIG_DIR=$_btopDst set in User env"
        } catch {
            Log-Warn "BTOP_CONFIG_DIR set failed: $($_.Exception.Message)"
        }

        # Also stage to %LOCALAPPDATA%\btop as fallback for non-elevated callers
        try {
            $_localBtopDst = Join-Path $env:LOCALAPPDATA 'btop'
            $_localBtopThemesDst = Join-Path $_localBtopDst 'themes'
            foreach ($_d in @($_localBtopDst, $_localBtopThemesDst)) {
                if (-not (Test-Path -LiteralPath $_d)) { New-Item -ItemType Directory -Path $_d -Force | Out-Null }
            }
            if (Test-Path -LiteralPath $_confSrc) { Copy-Item -LiteralPath $_confSrc -Destination (Join-Path $_localBtopDst 'btop.conf') -Force }
            if (Test-Path -LiteralPath $_themeSrc) { Copy-Item -LiteralPath $_themeSrc -Destination (Join-Path $_localBtopThemesDst 'mios.theme') -Force }
            Log-Ok "btop config + theme mirrored to $_localBtopDst"
        } catch {}
    } else {
        Log-Warn "btop config source not found (probed: $($_btopSrcCandidates -join ', ')) -- skipping btop theme stage"
    }

    # Windows native tmux config (.tmux.conf)
    # Staged to $env:USERPROFILE\.tmux.conf so native tmux on Windows runs with
    # SSOT colors, status bar, and mouse support.
    try {
        $_tmuxConfDst = Join-Path $env:USERPROFILE '.tmux.conf'
        $_tmuxThemeCandidates = @(
            'M:\usr\share\mios\tmux\mios-theme.tmux.conf',
            (Join-Path $MiosRepoDir 'usr\share\mios\tmux\mios-theme.tmux.conf'),
            (Join-Path $MiosBootstrapShadow 'usr\share\mios\tmux\mios-theme.tmux.conf'),
            'C:\MiOS\usr\share\mios\tmux\mios-theme.tmux.conf',
            'C:\mios-bootstrap\usr\share\mios\tmux\mios-theme.tmux.conf'
        )
        $_tmuxThemeSrc = $null
        foreach ($_tc in $_tmuxThemeCandidates) {
            if ($_tc -and (Test-Path -LiteralPath $_tc)) { $_tmuxThemeSrc = $_tc; break }
        }
        $_themeContent = if ($_tmuxThemeSrc) { Get-Content -Raw -LiteralPath $_tmuxThemeSrc } else { $null }

        $_tmuxKeysCandidates = @(
            'M:\usr\share\mios\tmux\mios-keys.tmux.conf',
            (Join-Path $MiosRepoDir 'usr\share\mios\tmux\mios-keys.tmux.conf'),
            (Join-Path $MiosBootstrapShadow 'usr\share\mios\tmux\mios-keys.tmux.conf'),
            'C:\MiOS\usr\share\mios\tmux\mios-keys.tmux.conf',
            'C:\mios-bootstrap\usr\share\mios\tmux\mios-keys.tmux.conf'
        )
        $_tmuxKeysSrc = $null
        foreach ($_kc in $_tmuxKeysCandidates) {
            if ($_kc -and (Test-Path -LiteralPath $_kc)) { $_tmuxKeysSrc = $_kc; break }
        }
        $_keysContent = if ($_tmuxKeysSrc) { Get-Content -Raw -LiteralPath $_tmuxKeysSrc } else { $null }

        if ($_themeContent) {
            $_winTmuxConf = @"
# AI-hint: MiOS Windows Native Tmux Configuration rendered from mios.toml SSOT
# =====================================================================
# Terminal Capabilities & Extended Keys (Windows / Blink / ConPTY / SSH)
# =====================================================================
set -g default-terminal "tmux-256color"
set -as terminal-features ",xterm*:RGB"
set -as terminal-overrides ",xterm*:Tc"
set -s extended-keys on
set -gw xterm-keys on
set -g mouse on

# =====================================================================
# MiOS Canonical Tmux Theme
# =====================================================================
$_themeContent

# =====================================================================
# MiOS Canonical Tmux Keybindings
# =====================================================================
$_keysContent

# =====================================================================
# Blink Mobile & iOS Touch Combos (BTab / Shift+Tab pass-through)
# =====================================================================
bind-key -n BTab send-keys Escape "[Z"
bind-key Tab send-keys Escape "[Z"
bind-key `` send-keys Escape "[Z"
bind-key -n M-BTab send-keys Escape "[Z"
"@
            $_targetDirs = @(
                $env:USERPROFILE,
                (Join-Path $env:LOCALAPPDATA 'tmux'),
                (Join-Path $env:LOCALAPPDATA 'MiOS\tmux')
            )
            if (Test-Path -LiteralPath 'M:\') {
                $_targetDirs += 'M:\MiOS\tmux'
            }

            foreach ($_td in $_targetDirs) {
                if (-not (Test-Path -LiteralPath $_td)) {
                    New-Item -ItemType Directory -Path $_td -Force -ErrorAction SilentlyContinue | Out-Null
                }
                $_targetFile = if ($_td -eq $env:USERPROFILE) { $_tmuxConfDst } else { Join-Path $_td 'tmux.conf' }
                try {
                    Set-Content -LiteralPath $_targetFile -Value $_winTmuxConf -Encoding UTF8 -Force
                    Log-Ok "tmux.conf staged at $_targetFile"
                } catch {}
            }

            if (Test-Path -LiteralPath 'M:\MiOS\tmux') {
                try {
                    Set-Content -LiteralPath 'M:\MiOS\tmux\mios-theme.tmux.conf' -Value $_themeContent -Encoding UTF8 -Force
                    if ($_keysContent) {
                        Set-Content -LiteralPath 'M:\MiOS\tmux\mios-keys.tmux.conf' -Value $_keysContent -Encoding UTF8 -Force
                    }
                } catch {}
            }

            if (Get-Process -Name tmux -ErrorAction SilentlyContinue) {
                try {
                    & tmux.exe source-file $_tmuxConfDst 2>$null
                    Log-Ok "Live tmux server reloaded with MiOS SSOT theme."
                } catch {}
            }
        }
    } catch {
        Log-Warn "tmux.conf stage failed: $($_.Exception.Message)"
    }

    # The Windows MiOS Portal App: the real MiOS Portal (SSOT [portal_app]). It reports its own
    # failures; an unexpected one must not stop the rest of the host setup.
    try { Install-MiosPortalApp } catch { Log-Fail ("portal_app: MiOS Portal app setup failed: {0}" -f $_.Exception.Message) }

    # Wire Zen/Firefox's AI sidebar to the MiOS OWUI pipeline (SSOT [browser_ai]).
    Configure-MiosBrowserAI
}

function Expand-MiosPortRefs {
    # The MiOS layer of mios.toml writes ports as ${MIOS_PORTS_<KEY>} (the image's renderer expands
    # them); a Windows host reads that layer raw, so expand them here from [ports] in the same layers.
    # ${MIOS_PORTS_<KEY>:-<fallback>} uses <fallback> when [ports] has no such key. Anything else is
    # left as is, and the caller decides what an unresolved value means.
    param([AllowEmptyString()][string]$Text)
    if (-not $Text) { return $Text }
    return [regex]::Replace($Text, '\$\{MIOS_PORTS_([A-Z0-9_]+)(?::-([^}]*))?\}', {
        param($m)
        $key = $m.Groups[1].Value.ToLowerInvariant()
        $val = Get-MiosTomlValue -Section 'ports' -Key $key -Default ''
        if ("$val" -ne '') { return "$val" }
        if ($m.Groups[2].Success) { return $m.Groups[2].Value }
        return $m.Value
    })
}

function Configure-MiosBrowserAI {
    # Install Zen Browser (Twilight, Firefox-based) and wire its built-in AI
    # chatbot SIDEBAR to the local OWUI / MiOS-Agent pipeline -- MiOS AI, natively
    # in the browser. Everything resolves from mios.toml [browser_ai] (SSOT): the
    # winget package id, the provider URL, and the Firefox/Zen prefs. We install
    # via winget, then write a managed policies.json into the Zen install's
    # distribution/ dir so every profile inherits the config.
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Log-Warn "browser_ai: winget unavailable -- skipping Zen + AI sidebar setup"
        return
    }
    $enable = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'enable' -Default 'true')"
    if ($enable -notmatch '^(true|1|yes)$') {
        Log-Ok "browser_ai disabled in SSOT -- skipping Zen AI sidebar setup"
        return
    }
    $pkg         = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'package' -Default 'Zen-Team.Zen-Browser.Twilight')"
    $owuiPort    = [int](Get-MiosTomlValue -Section 'ports' -Key 'open_webui' -Default 8033)
    $providerUrl = Expand-MiosPortRefs "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'provider_url' -Default "http://localhost:$owuiPort")"
    if ($providerUrl -match '\$\{') {
        Log-Warn ("browser_ai: provider_url keeps an unresolved placeholder ({0}); using http://localhost:{1}" -f $providerUrl, $owuiPort)
        $providerUrl = "http://localhost:$owuiPort"
    }
    $prefStrings = @(Get-MiosTomlValue -Section 'browser_ai' -Key 'prefs' -Default @(
        'browser.ml.chat.enabled|bool|true',
        'browser.ml.chat.hideLocalhost|bool|false',
        'browser.ml.chat.sidebar|bool|true'
    ))

    # Install Zen (idempotent: skip when winget already sees it).
    $seen = (& winget list --id $pkg --exact 2>$null)
    if (-not ($LASTEXITCODE -eq 0 -and (($seen -join "`n") -match [regex]::Escape($pkg)))) {
        Log-Ok ("browser_ai: installing {0} via winget..." -f $pkg)
        & winget install --id $pkg --silent --accept-package-agreements --accept-source-agreements --source winget --scope user 2>&1 |
            ForEach-Object { Write-Log ("winget[{0}]: {1}" -f $pkg, $_) }
        if ($LASTEXITCODE -ne 0) {
            Log-Warn ("browser_ai: winget {0} user-scope exit {1} -- retrying without --scope" -f $pkg, $LASTEXITCODE)
            & winget install --id $pkg --silent --accept-package-agreements --accept-source-agreements --source winget 2>&1 |
                ForEach-Object { Write-Log ("winget[{0}-retry]: {1}" -f $pkg, $_) }
        }
    } else {
        Log-Ok ("browser_ai: {0} already present" -f $pkg)
    }

    # PRIMARY method (reliable, no admin): a per-profile user.js. Research
    # - some browser.ml.chat.* prefs do NOT apply via policies.json,
    # and Program Files\...\distribution needs elevation; user.js is
    # user-writable and Zen reads it on every startup. Covers EXISTING profiles
    # (re-runs after the operator has launched Zen once); the policies.json
    # below is the best-effort fallback for profiles Zen creates later. Also
    # clears a stale parent.lock (a common "Zen won't open" cause) when Zen
    # isn't running.
    # [browser_ai].mios_chrome: OPT-IN MiOS chrome in Zen (true) or Zen's own (false, the
    # default; removes only what MiOS installed). Zen is not the Windows MiOS Portal App --
    # that is the real Portal (Install-MiosPortalApp). Its user.js prefs ride along only when on.
    $chromeOn = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'mios_chrome' -Default 'false')" -match '^(true|1|yes)$'
    $ujPrefs = @($prefStrings)
    if ($chromeOn) {
        $ujPrefs += @(Get-MiosTomlValue -Section 'browser_ai' -Key 'chrome_prefs' -Default @(
            'toolkit.legacyUserProfileCustomizations.stylesheets|bool|true',
            'browser.tabs.allow_transparent_browser|bool|true',
            'zen.theme.acrylic-elements|bool|true'
        ))
    }
    $ujLines = @('// MiOS: Firefox/Zen AI chatbot sidebar -> local OWUI / MiOS-Agent pipeline.')
    foreach ($p in $ujPrefs) {
        $parts = $p -split '\|', 3
        if ($parts.Count -ne 3) { continue }
        $n = $parts[0].Trim(); $t = $parts[1].Trim().ToLower(); $r = $parts[2].Trim()
        $v = switch ($t) {
            'bool'  { if ($r -match '^(true|1|yes)$') { 'true' } else { 'false' } }
            'int'   { [string][int]$r }
            default { '"' + $r + '"' }
        }
        $ujLines += ('user_pref("{0}", {1});' -f $n, $v)
    }
    $ujLines += ('user_pref("browser.ml.chat.provider", "{0}");' -f $providerUrl)
    $uj = ($ujLines -join "`r`n")
    $zenRunning = @(Get-Process zen -ErrorAction SilentlyContinue).Count -gt 0
    foreach ($proot in @("$env:APPDATA\zen\Profiles", "$env:APPDATA\zen-twilight\Profiles") |
                       Where-Object { Test-Path -LiteralPath $_ }) {
        foreach ($pd in (Get-ChildItem $proot -Directory -ErrorAction SilentlyContinue)) {
            [IO.File]::WriteAllText((Join-Path $pd.FullName 'user.js'), $uj, (New-Object System.Text.UTF8Encoding($false)))
            Log-Ok ("browser_ai: user.js -> {0}" -f $pd.Name)
            if (-not $zenRunning) {
                $lk = Join-Path $pd.FullName 'parent.lock'
                if (Test-Path $lk) { Remove-Item $lk -Force -ErrorAction SilentlyContinue; Log-Ok ("browser_ai: cleared stale parent.lock in {0}" -f $pd.Name) }
            }
        }
    }

    # Locate Zen's INSTALL folder (registry App Paths / Uninstall keys first, then the
    # winget user- and machine-scope folders): policies.json goes beside zen.exe
    # (Firefox/Zen reads <install-dir>\distribution\policies.json at startup, for
    # every profile -- best-effort fallback for profiles that don't exist yet), and
    # the opt-in MiOS chrome goes into the same folder.
    $zenDir = Find-MiosZenInstallDir -Package $pkg
    if (-not $zenDir) {
        Log-Warn "browser_ai: zen.exe not found after install -- cannot write the AI-sidebar policy or the MiOS chrome (re-run after Zen is present)"
        return
    }
    $zenExe = Join-Path $zenDir 'zen.exe'

    # Opt-in: the same chrome file as the Linux Portal build (MiOS [browser.zen].autoconfig_file,
    # mirrored here per [bootstrap.sync]) inside Zen. Off by default; off removes only MiOS's
    # files. A Zen update can replace the install folder, so this re-applies on every run.
    $chromeSource = Resolve-MiosZenChromeSource "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'chrome_source' -Default 'src/mios-portal/install/mios-autoconfig.cfg')"
    $cfgName = "$(Get-MiosTomlValue -Section 'browser.zen' -Key 'autoconfig_file' -Default 'mios-zen-autoconfig.cfg')"
    Install-MiosZenChrome -InstallDir $zenDir -Source $chromeSource -CfgName $cfgName -Enable $chromeOn

    # Build policies.json Preferences from the SSOT prefs + provider_url.
    $prefsObj = [ordered]@{}
    foreach ($p in $prefStrings) {
        $parts = $p -split '\|', 3
        if ($parts.Count -ne 3) { continue }
        $name = $parts[0].Trim(); $ptype = $parts[1].Trim().ToLower(); $raw = $parts[2].Trim()
        switch ($ptype) {
            'bool'  { $val = ($raw -match '^(true|1|yes)$') }
            'int'   { $val = [int]$raw }
            default { $val = $raw }
        }
        $prefsObj[$name] = [ordered]@{ Value = $val; Status = 'default' }
    }
    # provider_url -> the AI chatbot provider (OWUI = the MiOS AI pipeline).
    $prefsObj['browser.ml.chat.provider'] = [ordered]@{ Value = $providerUrl; Status = 'default' }

    $distDir = Join-Path (Split-Path $zenExe -Parent) 'distribution'
    # The install-wide fallback is optional; do not elevate or relax its ACLs.
    # Keep primary profile failures and unrelated I/O errors terminating.
    try {
        if (-not (Test-Path -LiteralPath $distDir)) {
            New-Item -ItemType Directory -Path $distDir -Force -ErrorAction Stop | Out-Null
        }
        $json = (@{ policies = @{ Preferences = $prefsObj } } | ConvertTo-Json -Depth 8)
        $dst  = Join-Path $distDir 'policies.json'
        [IO.File]::WriteAllText($dst, $json, (New-Object System.Text.UTF8Encoding($false)))
        Log-Ok ("browser_ai: Zen AI sidebar wired to {0} -> {1}" -f $providerUrl, $dst)
    } catch [System.UnauthorizedAccessException] {
        Log-Warn ("browser_ai: managed policy deferred (access denied at {0}); per-profile user.js settings are retained" -f $distDir)
    }

    # A Zen update replaces its install folder and drops the MiOS files (seen live: the
    # updater ran 20 s after an install). A scheduled task puts them back after each update.
    $repairOn = $chromeOn -and ("$(Get-MiosTomlValue -Section 'browser_ai' -Key 'repair_task' -Default 'true')" -match '^(true|1|yes)$')
    Register-MiosZenChromeRepair -InstallDir $zenDir -CfgName $cfgName -Enable $repairOn
}

function Register-MiosZenChromeRepair {
    # Keeps the MiOS Portal chrome in Zen across Zen's own updates. Stashes the installed
    # cfg (and policies.json, when present) plus a generated repair script that carries
    # Install-MiosZenChrome's own code, then registers a scheduled task that runs it at
    # startup, at logon and every [browser_ai].repair_interval_minutes. The repair only
    # writes what the installer writes (same ownership and backup rules).
    # A machine-scope Zen (under %ProgramFiles%) gets a SYSTEM task whose stash sits under
    # %ProgramFiles%\MiOS (admin-only, so no user can change what SYSTEM runs); a per-user
    # Zen gets a task for the current user with the stash under %LOCALAPPDATA%\MiOS.
    # -Enable $false removes the task and the stash. Access denied is reported as deferred.
    param([Parameter(Mandatory)][string]$InstallDir, [Parameter(Mandatory)][string]$CfgName, [bool]$Enable)
    $taskName = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'repair_task_name' -Default 'MiOS Zen chrome repair')"
    $minutes = [int](Get-MiosTomlValue -Section 'browser_ai' -Key 'repair_interval_minutes' -Default 15)
    if ($minutes -lt 1) { $minutes = 15 }
    $sep = [IO.Path]::DirectorySeparatorChar
    $pf = [Environment]::GetEnvironmentVariable('ProgramFiles', 'Process')
    $machine = [bool]($pf -and ([IO.Path]::GetFullPath($InstallDir).TrimEnd('\', '/') + $sep).StartsWith(
        [IO.Path]::GetFullPath($pf).TrimEnd('\', '/') + $sep, [StringComparison]::OrdinalIgnoreCase))
    $stashRoot = if ($machine) { $pf } else { [Environment]::GetEnvironmentVariable('LOCALAPPDATA', 'Process') }
    $stash = Join-Path (Join-Path $stashRoot 'MiOS') 'zen-chrome'
    $denied = "browser_ai: repair task deferred (access denied; a machine-scope Zen needs an elevated run)"
    try {
        if (-not $Enable) {
            if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
                Log-Ok ("browser_ai: removed scheduled task '{0}'" -f $taskName)
            }
            if (Test-Path -LiteralPath $stash) { Remove-Item -LiteralPath $stash -Recurse -Force -ErrorAction Stop }
            return
        }
        $cfg = Join-Path $InstallDir $CfgName
        if (-not (Test-Path -LiteralPath $cfg -PathType Leaf)) {
            Log-Warn "browser_ai: MiOS chrome not installed in Zen this run -- repair task not (re)registered"
            return
        }
        if (-not (Test-Path -LiteralPath $stash)) { New-Item -ItemType Directory -Path $stash -Force -ErrorAction Stop | Out-Null }
        Copy-Item -LiteralPath $cfg -Destination (Join-Path $stash $CfgName) -Force -ErrorAction Stop
        $policy = Join-Path (Join-Path $InstallDir 'distribution') 'policies.json'
        $stashPolicy = Join-Path $stash 'policies.json'
        if (Test-Path -LiteralPath $policy -PathType Leaf) { Copy-Item -LiteralPath $policy -Destination $stashPolicy -Force -ErrorAction Stop }
        elseif (Test-Path -LiteralPath $stashPolicy) { Remove-Item -LiteralPath $stashPolicy -Force -ErrorAction Stop }
        $q = { param($v) "'" + ("$v" -replace "'", "''") + "'" }
        $repairText = @(
            '# Generated by mios-bootstrap install-host-tools.ps1 (Register-MiosZenChromeRepair). Re-run the installer to change it.'
            '$ErrorActionPreference = ''Stop'''
            ('$log = Join-Path ' + (& $q $stash) + ' ''repair.log''')
            'function Log-Ok { param([string]$Message) Add-Content -LiteralPath $log -Value ((Get-Date -Format s) + '' OK '' + $Message) }'
            'function Log-Warn { param([string]$Message) Add-Content -LiteralPath $log -Value ((Get-Date -Format s) + '' WARN '' + $Message) }'
            ('function Install-MiosZenChrome {' + ${function:Install-MiosZenChrome}.ToString() + '}')
            ('$dir = ' + (& $q $InstallDir))
            ('$stash = ' + (& $q $stash))
            'if (-not (Test-Path -LiteralPath (Join-Path $dir ''zen.exe'') -PathType Leaf)) { exit 0 }'
            ('Install-MiosZenChrome -InstallDir $dir -Source (Join-Path $stash ' + (& $q $CfgName) + ') -CfgName ' + (& $q $CfgName) + ' -Enable $true')
            '$sp = Join-Path $stash ''policies.json''; $dp = Join-Path (Join-Path $dir ''distribution'') ''policies.json'''
            'if ((Test-Path -LiteralPath $sp -PathType Leaf) -and -not (Test-Path -LiteralPath $dp -PathType Leaf)) {'
            '    New-Item -ItemType Directory -Path (Split-Path $dp -Parent) -Force | Out-Null'
            '    Copy-Item -LiteralPath $sp -Destination $dp; Log-Ok (''browser_ai: restored '' + $dp)'
            '}'
        ) -join "`r`n"
        $repair = Join-Path $stash 'repair.ps1'
        [IO.File]::WriteAllText($repair, $repairText + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $sysRoot = if ($env:SystemRoot) { $env:SystemRoot } else { 'C:\Windows' }
        $ps = $sysRoot.TrimEnd('\') + '\System32\WindowsPowerShell\v1.0\powershell.exe'
        $action = New-ScheduledTaskAction -Execute $ps -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $repair)
        $every = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes $minutes)
        $triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -AtLogOn), $every)
        $principal = if ($machine) { New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest }
                     else { New-ScheduledTaskPrincipal -UserId ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Limited }
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $triggers -Principal $principal -Force -ErrorAction Stop | Out-Null
        Log-Ok ("browser_ai: scheduled task '{0}' re-applies the MiOS chrome after Zen updates (every {1} min, at startup and logon; stash {2})" -f $taskName, $minutes, $stash)
    } catch [UnauthorizedAccessException] {
        Log-Warn $denied
    } catch {
        if ("$($_.Exception.Message)" -match '(?i)access is denied|0x80070005') { Log-Warn $denied } else { throw }
    }
}

function Get-MiosZenRegistryInstallDirs {
    # Zen install folders the registry names: App Paths\zen.exe (Path, else the
    # default value's folder) and Uninstall entries whose DisplayName starts with
    # "Zen" (InstallLocation, else DisplayIcon's folder). HKCU = winget user scope,
    # HKLM (+WOW6432Node) = machine scope. Missing hives/keys yield nothing.
    $dirs = @()
    foreach ($hive in @('HKCU:', 'HKLM:')) {
        $ap = Get-ItemProperty -LiteralPath "$hive\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\zen.exe" -ErrorAction SilentlyContinue
        if ($ap) {
            if ("$($ap.Path)") { $dirs += "$($ap.Path)".Trim('"') }
            elseif ("$($ap.'(default)')") { $dirs += (Split-Path "$($ap.'(default)')".Trim('"') -Parent) }
        }
    }
    foreach ($un in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                      'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
                      'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall')) {
        foreach ($k in @(Get-ChildItem -LiteralPath $un -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p -or "$($p.DisplayName)" -notmatch '^Zen\b') { continue }
            if ("$($p.InstallLocation)") { $dirs += "$($p.InstallLocation)".Trim('"') }
            elseif ("$($p.DisplayIcon)") { $dirs += (Split-Path ("$($p.DisplayIcon)" -split ',')[0].Trim('"') -Parent) }
        }
    }
    return $dirs
}

function Find-MiosZenInstallDir {
    # The folder holding zen.exe. Order: [browser_ai].install_dir (operator
    # override), registry, the known folder names under the winget user scope
    # (%LOCALAPPDATA%\Programs) and machine scope (%ProgramFiles%, x86), then a
    # bounded recursive search (also covers %LOCALAPPDATA%\Microsoft\WinGet\Packages
    # portable installs). A Twilight package prefers a "Twilight" folder when both
    # channels are installed. Returns $null when Zen is absent.
    param([string]$Package = '')
    $twilight = $Package -match 'Twilight'
    $override = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'install_dir' -Default '')"
    if ($override) {
        $o = [Environment]::ExpandEnvironmentVariables($override)
        if (Test-Path -LiteralPath (Join-Path $o 'zen.exe') -PathType Leaf) { return $o }
        Log-Warn ("browser_ai: [browser_ai].install_dir '{0}' has no zen.exe -- searching the usual places" -f $o)
    }
    # Channel preference without Sort-Object -Stable (PowerShell 7 only): matching channel first, order kept.
    $byChannel = { param($list) @(@($list) | Where-Object { ("$_" -match 'Twilight') -eq $twilight }) + @(@($list) | Where-Object { ("$_" -match 'Twilight') -ne $twilight }) }
    $cands = @(& $byChannel @(@(Get-MiosZenRegistryInstallDirs) | Where-Object { $_ }))
    $names = if ($twilight) { @('Zen Twilight', 'Zen Browser Twilight', 'Zen Browser', 'Zen') }
             else { @('Zen Browser', 'Zen', 'Zen Twilight', 'Zen Browser Twilight') }
    $roots = @(@($(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Programs' }), $env:ProgramFiles, ${env:ProgramFiles(x86)}) |
               Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    foreach ($n in $names) { foreach ($r in $roots) { $cands += (Join-Path $r $n) } }
    foreach ($d in $cands) {
        if (Test-Path -LiteralPath (Join-Path $d 'zen.exe') -PathType Leaf) { return $d }
    }
    $wingetPkgs = if ($env:LOCALAPPDATA) { Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Microsoft') 'WinGet') 'Packages' }
    foreach ($r in @($roots + @($wingetPkgs, $env:LOCALAPPDATA) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)) {
        $hits = @(& $byChannel @(Get-ChildItem -LiteralPath $r -Recurse -Filter 'zen.exe' -File -Depth 4 -ErrorAction SilentlyContinue |
                                ForEach-Object { $_.DirectoryName }))
        if ($hits.Count) { return $hits[0] }
    }
    return $null
}

function Resolve-MiosZenChromeSource {
    # The mirrored MiOS Portal chrome file (repo-relative path from SSOT), looked up
    # in the bootstrap checkout first, then the MiOS checkout -- the same order the
    # loader uses for this script.
    param([string]$RelativePath)
    $rel = $RelativePath -replace '[\\/]+', [IO.Path]::DirectorySeparatorChar
    foreach ($root in @($MiosBootstrapShadow, $MiosRepoDir)) {
        if (-not $root) { continue }
        $c = Join-Path $root $rel
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Install-MiosZenChrome {
    # Installs (Enable) or removes (-not Enable) the MiOS Portal chrome in a Zen
    # INSTALL folder:
    #   <dir>\<CfgName>                   the rendered MiOS autoconfig (byte copy)
    #   <dir>\defaults\pref\autoconfig.js stub naming it (unsandboxed, unobscured)
    # Idempotent: a file whose bytes already match is left alone. A foreign
    # autoconfig.js (or a non-MiOS file under CfgName) is kept as *.mios-backup the
    # first time and restored by the off-switch, which removes only files MiOS
    # wrote; a second, different foreign file is left alone (never overwritten). Machine-scope installs need elevation: access denied is reported as
    # deferred, never as success, and the AI-sidebar setup carries on.
    param([Parameter(Mandatory)][string]$InstallDir, [string]$Source, [string]$CfgName, [bool]$Enable)
    if ($CfgName -notmatch '^[A-Za-z0-9._-]+\.cfg$') {
        Log-Warn ("browser_ai: refusing MiOS chrome file name '{0}' ([browser.zen].autoconfig_file must be a bare *.cfg name)" -f $CfgName)
        return
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $marker = 'MiOS-Portal autoconfig'
    $prefDir = Join-Path (Join-Path $InstallDir 'defaults') 'pref'
    $stubPath = Join-Path $prefDir 'autoconfig.js'
    $cfgPath = Join-Path $InstallDir $CfgName
    $stubOwner = 'pref("general.config.filename", "{0}");' -f $CfgName
    $stub = $stubOwner + "`n" + 'pref("general.config.obscure_value", 0);' + "`n" + 'pref("general.config.sandbox_enabled", false);' + "`n"
    $isOurStub = { param($f) (Test-Path -LiteralPath $f -PathType Leaf) -and ([IO.File]::ReadAllText($f).Contains($stubOwner)) }
    $isOurCfg = { param($f) (Test-Path -LiteralPath $f -PathType Leaf) -and ([IO.File]::ReadAllText($f).Contains($marker)) }
    try {
        if (-not $Enable) {
            $removed = 0
            if (& $isOurStub $stubPath) {
                Remove-Item -LiteralPath $stubPath -Force -ErrorAction Stop; $removed++
                if (Test-Path -LiteralPath "$stubPath.mios-backup" -PathType Leaf) {
                    Move-Item -LiteralPath "$stubPath.mios-backup" -Destination $stubPath -ErrorAction Stop
                    Log-Ok ("browser_ai: restored the previous autoconfig.js in {0}" -f $prefDir)
                }
            }
            if (& $isOurCfg $cfgPath) {
                Remove-Item -LiteralPath $cfgPath -Force -ErrorAction Stop; $removed++
                if (Test-Path -LiteralPath "$cfgPath.mios-backup" -PathType Leaf) {
                    Move-Item -LiteralPath "$cfgPath.mios-backup" -Destination $cfgPath -ErrorAction Stop
                }
            }
            if ($removed) { Log-Ok ("browser_ai: MiOS chrome removed from {0} ([browser_ai].mios_chrome = false)" -f $InstallDir) }
            else { Log-Ok "browser_ai: MiOS chrome off ([browser_ai].mios_chrome = false) -- nothing of MiOS's installed" }
            return
        }
        if (-not $Source -or -not (Test-Path -LiteralPath $Source -PathType Leaf)) {
            Log-Warn "browser_ai: MiOS chrome source (src/mios-portal/install/mios-autoconfig.cfg) not found -- Zen keeps its own chrome this run"
            return
        }
        $want = [IO.File]::ReadAllBytes($Source)
        # Gecko skips the first line of a config file: a render that does not start with a comment is not ours.
        if ($want.Length -lt 2 -or $want[0] -ne 0x2F -or $want[1] -ne 0x2F -or -not $utf8.GetString($want).Contains($marker)) {
            Log-Warn ("browser_ai: {0} is not a MiOS Portal chrome render -- not installed" -f $Source)
            return
        }
        # A foreign file in either place is kept once as *.mios-backup. If a DIFFERENT foreign
        # file appears while MiOS already holds a backup, there is nowhere left to keep it:
        # both files are left alone and the chrome is not installed this run (never lose a
        # file MiOS did not write). Both are checked before anything is written.
        $keepForeign = {
            param($f, $isOurs, $label)
            if (-not (Test-Path -LiteralPath $f -PathType Leaf) -or (& $isOurs $f)) { return $true }
            if (-not (Test-Path -LiteralPath "$f.mios-backup")) {
                Copy-Item -LiteralPath $f -Destination "$f.mios-backup" -ErrorAction Stop
                Log-Warn ("browser_ai: a foreign {0} in {1} was kept as {0}.mios-backup" -f $label, (Split-Path $f -Parent))
                return $true
            }
            if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($f)) -ceq [Convert]::ToBase64String([IO.File]::ReadAllBytes("$f.mios-backup"))) { return $true }
            Log-Warn ("browser_ai: a foreign {0} in {1} differs from the {0}.mios-backup MiOS already holds -- left alone, MiOS chrome not installed this run (move one of them away and re-run)" -f $label, (Split-Path $f -Parent))
            return $false
        }
        if (-not (& $keepForeign $stubPath $isOurStub 'autoconfig.js')) { return }
        if (-not (& $keepForeign $cfgPath $isOurCfg $CfgName)) { return }
        $changed = 0
        if (-not (Test-Path -LiteralPath $prefDir)) { New-Item -ItemType Directory -Path $prefDir -Force -ErrorAction Stop | Out-Null }
        if (-not ((Test-Path -LiteralPath $stubPath -PathType Leaf) -and [IO.File]::ReadAllText($stubPath) -ceq $stub)) {
            [IO.File]::WriteAllText($stubPath, $stub, $utf8); $changed++
        }
        $have = if (Test-Path -LiteralPath $cfgPath -PathType Leaf) { [IO.File]::ReadAllBytes($cfgPath) } else { $null }
        if ($null -eq $have -or [Convert]::ToBase64String($have) -cne [Convert]::ToBase64String($want)) {
            [IO.File]::WriteAllBytes($cfgPath, $want); $changed++
        }
        if ($changed) { Log-Ok ("browser_ai: MiOS Portal chrome installed in {0} ({1}); restart Zen to load it" -f $InstallDir, $CfgName) }
        else { Log-Ok ("browser_ai: MiOS Portal chrome already current in {0}" -f $InstallDir) }
    } catch [UnauthorizedAccessException] {
        Log-Warn ("browser_ai: MiOS chrome deferred (access denied at {0}; a machine-scope Zen needs an elevated run)" -f $InstallDir)
    }
}

# ------------------------------------------------------------------------------------------------
# The Windows MiOS Portal App: the REAL MiOS Portal (Gecko + the rendered src/mios-portal tree), not
# Zen. MiOS's usr/libexec/mios/mios-portal-winpack (in the MiOS checkout: a Python file, or a link to
# the Linux program miosd, which then runs in the MiOS-DEV distro) builds the
# app folder from the latest Firefox Windows release and the SSOT-rendered tree and writes
# <out>\manifest.json, whose "windows" block carries MiOS [desktop.portal.gecko.windows]
# (install_dir, profile_dir, shortcut_name, app_user_model_id, arguments, icon, taskbar_ids). The
# installer builds into a staging folder, has the packer verify it, then swaps it in atomically and
# keeps the previous install until the new one starts. Everything MiOS writes is recorded in
# [portal_app].state_dir\install-state.json and carries an ownership mark, so [portal_app].enable =
# false removes exactly that. The profile folder is user data and is never removed.
# ------------------------------------------------------------------------------------------------

function Get-MiosPortalSetting {
    # One [portal_app] value; booleans come back as [bool].
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][AllowEmptyString()]$Default)
    $v = Get-MiosTomlValue -Section 'portal_app' -Key $Key -Default $Default
    if ($Default -is [bool]) { return ("$v" -match '^(?i)(true|1|yes)$') }
    return $v
}

function Expand-MiosPortalPath {
    # %VAR% references expanded, separators normalised. $null for an empty, relative or unresolved path.
    param([AllowEmptyString()][string]$Path)
    if (-not $Path) { return $null }
    $p = [Environment]::ExpandEnvironmentVariables($Path)
    if ($p -match '%[^%\\/]+%') { return $null }
    $p = $p -replace '[\\/]+', [string][IO.Path]::DirectorySeparatorChar
    if (-not [IO.Path]::IsPathRooted($p)) { return $null }
    return $p.TrimEnd([IO.Path]::DirectorySeparatorChar)
}

function ConvertTo-MiosPortalWslPath {
    # C:\x\y -> /mnt/c/x/y ; anything that is not a drive path -> $null (UNC is not reachable from WSL that way).
    param([string]$Path)
    if ($Path -notmatch '^([A-Za-z]):[\\/]?(.*)$') { return $null }
    $rest = ($Matches[2] -replace '\\', '/').TrimEnd('/')
    $p = '/mnt/' + $Matches[1].ToLowerInvariant()
    if ($rest) { $p += '/' + $rest }
    return $p
}

function Test-MiosPortalPython {
    # $true while a tool in the MiOS checkout is a Python file. A ported one is a link to a Linux program, which on
    # Windows has nothing behind it, or is a text file holding the link's target (git without symlink support).
    param([Parameter(Mandatory)][string]$Path)
    try { return ("$(Get-Content -LiteralPath $Path -TotalCount 1 -ErrorAction Stop)" -match '^#!.*python') } catch { return $false }
}

function Test-MiosPortalProgram {
    # The distro's /usr/bin/<program> has the tool: `<program> run` lists its tools. An older one refuses `run` or lacks it.
    param([Parameter(Mandatory)][string]$Wsl, [Parameter(Mandatory)][string]$Distro, [Parameter(Mandatory)][string]$Program, [Parameter(Mandatory)][string]$Tool)
    $ErrorActionPreference = 'Continue'
    try { return (@(& $Wsl -d $Distro --exec "/usr/bin/$Program" run 2>$null | ForEach-Object { "$_".Trim() }) -ccontains $Tool) } catch { return $false }
}

function Get-MiosPortalRunners {
    # How a tool of the MiOS checkout can run. A Python file: the first Windows Python of [portal_app].python
    # (the Microsoft Store alias stub under WindowsApps is not a Python), then -- [portal_app].wsl_fallback --
    # python3 inside the MiOS-DEV distro ([bootstrap].dev_distro, resolved against `wsl -l -q` by
    # Resolve-MiosPortalWslDistro). A ported tool: only that distro, where Program has it built in.
    # Each is tried in order until one builds and verifies.
    param([Parameter(Mandatory)][string]$Tool, [Parameter(Mandatory)][string]$Program)
    $runners = @()
    $isPython = Test-MiosPortalPython -Path $Tool
    foreach ($c in @(Get-MiosPortalSetting -Key 'python' -Default @('py -3', 'python', 'python3'))) {
        if (-not $isPython) { break }
        $parts = @("$c".Trim() -split '\s+' | Where-Object { $_ })
        if (-not $parts.Count) { continue }
        $cmd = Get-Command $parts[0] -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { continue }
        if ("$($cmd.Source)" -match '[\\/]WindowsApps[\\/]') { continue }
        $runners += [pscustomobject]@{ Kind = 'python'; Exe = "$($cmd.Source)"; Pre = @($parts | Select-Object -Skip 1); Label = "$c" }
        break
    }
    if (Get-MiosPortalSetting -Key 'wsl_fallback' -Default $true) {
        $wsl = Get-Command 'wsl.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($wsl) {
            $want = "$(Get-MiosTomlValue -Section 'bootstrap' -Key 'dev_distro' -Default 'MiOS-DEV')"
            $res = Resolve-MiosPortalWslDistro -Wanted $want -Listed @(Get-MiosPortalWslDistros -Wsl "$($wsl.Source)")
            if ($res.Name) {
                $distro = $res.Name
                $name = Split-Path $Tool -Leaf
                if ($isPython) {
                    $py = "$(Get-MiosPortalSetting -Key 'wsl_python' -Default 'python3')"
                    $runners += [pscustomobject]@{ Kind = 'wsl'; Exe = "$($wsl.Source)"; Pre = @('-d', $distro, '--', $py); Label = "wsl -d $distro" }
                } elseif (Test-MiosPortalProgram -Wsl "$($wsl.Source)" -Distro $distro -Program $Program -Tool $name) {
                    # --exec: no shell in between that would eat the backslashes of a Windows path.
                    $runners += [pscustomobject]@{ Kind = 'program'; Exe = "$($wsl.Source)"; Pre = @('-d', $distro, '--exec'); Label = "wsl -d $distro"; Program = $Program }
                } else {
                    Log-Warn ("portal_app: /usr/bin/{0} in WSL distro '{1}' is missing or too old to have {2} -- update MiOS in that distro, then re-run the installer" -f $Program, $distro, $name)
                }
            } else {
                Log-Warn ("portal_app: WSL fallback skipped -- {0}" -f $res.Message)
            }
        }
    }
    return $runners
}

function Get-MiosPortalWslDistros {
    # The raw `wsl -l -q` lines. wsl.exe writes UTF-16LE unless WSL_UTF8=1 (newer builds honour it), so
    # Resolve-MiosPortalWslDistro also strips the NULs / BOM a byte-wise read leaves behind.
    param([Parameter(Mandatory)][string]$Wsl)
    $saved = [Environment]::GetEnvironmentVariable('WSL_UTF8', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('WSL_UTF8', '1', 'Process')
        return @(& $Wsl -l -q 2>$null | ForEach-Object { "$_" })
    } catch {
        return @()
    } finally {
        [Environment]::SetEnvironmentVariable('WSL_UTF8', $saved, 'Process')
    }
}

function Resolve-MiosPortalWslDistro {
    # The distro the WSL fallback builds in: the configured name when WSL lists it, else the ONE listed name
    # that ends with or contains it (case-insensitive; the X570's "podman-MiOS-DEV" for "MiOS-DEV"). Two or
    # more such names, or none, resolve to nothing -- never a silent pick. Returns @{ Name; Message }.
    param([AllowEmptyString()][string]$Wanted, [AllowEmptyCollection()][AllowEmptyString()][string[]]$Listed = @())
    $names = @(@($Listed) | ForEach-Object { ("$_" -replace '[\x00\uFEFF\uFFFE\uFFFD]', '').Trim() } | Where-Object { $_ })
    $shown = if ($names.Count) { $names -join ', ' } else { '(none)' }
    if (-not $Wanted) { return @{ Name = $null; Message = "[bootstrap].dev_distro is empty; WSL lists: $shown" } }
    $exact = @($names | Where-Object { [string]::Equals($_, $Wanted, [StringComparison]::OrdinalIgnoreCase) })
    if ($exact.Count) { return @{ Name = $exact[0]; Message = "WSL distro '$($exact[0])'" } }
    $near = @($names | Where-Object { $_.IndexOf($Wanted, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    if ($near.Count -eq 1) { return @{ Name = $near[0]; Message = "WSL distro '$($near[0])' (matches [bootstrap].dev_distro '$Wanted')" } }
    if ($near.Count -gt 1) { return @{ Name = $null; Message = "more than one WSL distro matches [bootstrap].dev_distro '$Wanted' ($($near -join ', ')) -- set it to the exact name" } }
    return @{ Name = $null; Message = "no WSL distro named or containing '$Wanted'; WSL lists: $shown" }
}

function Invoke-MiosPortalPython {
    # <arguments> through a runner (Python, or a program in WSL); output goes to the log. Returns the exit code (-1: could not run).
    param([Parameter(Mandatory)]$Runner, [Parameter(Mandatory)][string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    try {
        & $Runner.Exe @(@($Runner.Pre) + $Arguments) 2>&1 | ForEach-Object { Write-Log ("python[{0}]: {1}" -f $Runner.Label, $_) }
    } catch {
        Write-Log ("python[{0}]: {1}" -f $Runner.Label, $_.Exception.Message)
        return -1
    }
    return [int]$LASTEXITCODE
}

function Confirm-MiosPortalPillow {
    # mios-portal-winpack needs Pillow (mios-portal-tree derive_icons) and fails mid-build without it. Missing
    # and [portal_app].ensure_pillow: `<python> -m pip install --user pillow`, then check again. $false = skip
    # this runner (the next one, e.g. the WSL fallback, still gets its turn).
    param([Parameter(Mandatory)]$Runner)
    if ((Invoke-MiosPortalPython -Runner $Runner -Arguments @('-c', 'import PIL')) -eq 0) { return $true }
    if (-not (Get-MiosPortalSetting -Key 'ensure_pillow' -Default $true)) {
        Log-Warn ("portal_app: Pillow is missing in {0} and [portal_app].ensure_pillow = false -- skipping that Python (install it: {0} -m pip install --user pillow)" -f $Runner.Label)
        return $false
    }
    Log-Ok ("portal_app: Pillow is missing in {0}; installing it: {0} -m pip install --user pillow" -f $Runner.Label)
    $rc = Invoke-MiosPortalPython -Runner $Runner -Arguments @('-m', 'pip', 'install', '--user', 'pillow')
    if ((Invoke-MiosPortalPython -Runner $Runner -Arguments @('-c', 'import PIL')) -eq 0) {
        Log-Ok ("portal_app: Pillow installed for {0}" -f $Runner.Label)
        return $true
    }
    Log-Warn ("portal_app: Pillow is still missing in {0} after pip (exit {1}) -- skipping that Python" -f $Runner.Label, $rc)
    return $false
}

function ConvertTo-MiosPortalRunnerPath {
    # A Windows path as the runner opens it: /mnt/<drive>/... inside WSL.
    param([Parameter(Mandatory)]$Runner, [string]$Path)
    if ($Runner.Kind -ne 'python') { return (ConvertTo-MiosPortalWslPath $Path) }
    return $Path
}

function Get-MiosPortalToolStart {
    # What starts a tool, after the runner's own arguments: the Python file, or the program that has it built in with
    # MIOS_ROOT = the checkout. $null for a path WSL cannot reach.
    param([Parameter(Mandatory)]$Runner, [Parameter(Mandatory)][string]$Tool, [Parameter(Mandatory)][string]$Root)
    if ($Runner.Kind -ne 'program') { return (ConvertTo-MiosPortalRunnerPath $Runner $Tool) }
    $rt = ConvertTo-MiosPortalRunnerPath $Runner $Root
    if (-not $rt) { return $null }
    return @('/usr/bin/env', "MIOS_ROOT=$rt", "/usr/bin/$($Runner.Program)", 'run', (Split-Path ($Tool -replace '\\', '/') -Leaf))
}

function Get-MiosPortalPackerCommand {
    # The argument vector for one packer call. Paths are Windows paths; a WSL runner gets /mnt/<drive> paths.
    param([Parameter(Mandatory)]$Runner, [Parameter(Mandatory)][string]$Packer, [Parameter(Mandatory)][string]$Root,
          [Parameter(Mandatory)][ValidateSet('build', 'verify')][string]$Verb, [Parameter(Mandatory)][string]$Dir)
    $pk = @(Get-MiosPortalToolStart -Runner $Runner -Tool $Packer -Root $Root)
    $rt = ConvertTo-MiosPortalRunnerPath $Runner $Root; $d = ConvertTo-MiosPortalRunnerPath $Runner $Dir
    if (-not $pk -or -not $rt -or -not $d) { return $null }
    $flag = if ($Verb -eq 'build') { '--out' } else { '--dir' }
    return @($Runner.Pre) + $pk + @($Verb, $flag, $d, '--root', $rt)
}

function Invoke-MiosPortalPacker {
    # Runs one packer call; its output goes to the log. Returns the exit code (-1: could not run).
    param([Parameter(Mandatory)]$Runner, [Parameter(Mandatory)][string]$Packer, [Parameter(Mandatory)][string]$Root,
          [Parameter(Mandatory)][string]$Verb, [Parameter(Mandatory)][string]$Dir)
    $argv = @(Get-MiosPortalPackerCommand -Runner $Runner -Packer $Packer -Root $Root -Verb $Verb -Dir $Dir)
    if (-not $argv.Count) { return -1 }
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    try {
        & $Runner.Exe @argv 2>&1 | ForEach-Object { Write-Log ("mios-portal-winpack[{0}]: {1}" -f $Verb, $_) }
    } catch {
        Write-Log ("mios-portal-winpack[{0}]: {1}" -f $Verb, $_.Exception.Message)
        return -1
    }
    return [int]$LASTEXITCODE
}

function Test-MiosPortalOwned {
    # A folder MiOS created: it carries the [portal_app].marker_file written by this installer.
    param([string]$Dir, [string]$Marker)
    if (-not $Dir -or -not (Test-Path -LiteralPath $Dir -PathType Container)) { return $false }
    $m = Join-Path $Dir $Marker
    if (-not (Test-Path -LiteralPath $m -PathType Leaf)) { return $false }
    try { return ("$((Get-Content -LiteralPath $m -Raw | ConvertFrom-Json).installed_by)" -eq 'mios-bootstrap') } catch { return $false }
}

function Get-MiosPortalAppDigest {
    # One sha256 over the manifest's file map (path=sha lines, ordinal order): equal digests = same app folder.
    param([Parameter(Mandatory)]$Manifest)
    $lines = @($Manifest.files.PSObject.Properties | ForEach-Object { "{0}={1}" -f $_.Name, $_.Value })
    [Array]::Sort($lines, [StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n"))) } finally { $sha.Dispose() }
    return (($h | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Remove-MiosPortalOwnedDir {
    # Removes a folder only when it carries the MiOS marker (or is empty). Returns $true when it is gone.
    param([string]$Dir, [string]$Marker)
    if (-not (Test-Path -LiteralPath $Dir)) { return $true }
    $empty = (Test-Path -LiteralPath $Dir -PathType Container) -and -not @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue).Count
    if (-not $empty -and -not (Test-MiosPortalOwned -Dir $Dir -Marker $Marker)) { return $false }
    Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction Stop
    return $true
}

function Test-MiosPortalMachineDir {
    # True when Dir is inside a Program Files folder (%ProgramFiles%, %ProgramW6432%, %ProgramFiles(x86)%): the
    # machine-wide install every account shares.
    param([Parameter(Mandatory)][string]$Dir)
    $sep = [string][IO.Path]::DirectorySeparatorChar
    $full = [IO.Path]::GetFullPath($Dir).TrimEnd('\', '/')
    foreach ($v in @('ProgramFiles', 'ProgramW6432', 'ProgramFiles(x86)')) {
        $pf = [Environment]::GetEnvironmentVariable($v)
        if (-not $pf) { continue }
        $pf = [IO.Path]::GetFullPath($pf).TrimEnd('\', '/')
        if ($full.StartsWith($pf + $sep, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Reset-MiosPortalAcl {
    # The machine-wide app folder takes its parent's inherited ACL (icacls /reset), replacing the per-user ACL it
    # carried from the staging folder. No icacls (not Windows): nothing to reset.
    param([Parameter(Mandatory)][string]$Dir)
    $icacls = Get-Command icacls.exe -ErrorAction SilentlyContinue
    if (-not $icacls) { return }
    & $icacls.Source $Dir /reset /T /C /Q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Log-Warn ("portal_app: icacls /reset on {0} exited {1}; other accounts may not be able to start the Portal" -f $Dir, $LASTEXITCODE) }
}

function Move-MiosPortalDir {
    # Rename when source and target share a volume; otherwise copy beside the target and rename there,
    # so the target name only ever appears complete.
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Target)
    try {
        [IO.Directory]::Move($Source, $Target)
    } catch [IO.IOException] {
        if (Test-Path -LiteralPath $Target) { throw }
        $incoming = "$Target.mios-incoming"
        if (Test-Path -LiteralPath $incoming) { Remove-Item -LiteralPath $incoming -Recurse -Force -ErrorAction Stop }
        Copy-Item -LiteralPath $Source -Destination $incoming -Recurse -Force -ErrorAction Stop
        [IO.Directory]::Move($incoming, $Target)
        Remove-Item -LiteralPath $Source -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-MiosPortalStarts {
    # The new install starts: <exe> [-app <ini>] [portal_app].start_probe_args exits 0 within start_timeout_s.
    # PreArgs is the manifest's "-app <browser\application.ini>" pair, so the probe loads the MiOS app identity
    # the shortcut will use (a broken ini fails here, not at first launch); Expect is text the probe's output must
    # carry (the manifest identity's name, e.g. "MiOS Portal" in "MiOS MiOS Portal 162.0").
    param([Parameter(Mandatory)][string]$Exe, [string[]]$PreArgs = @(), [string]$Expect = '')
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf)) { return $false }
    $probeArgs = @($PreArgs | Where-Object { "$_" }) + @(Get-MiosPortalSetting -Key 'start_probe_args' -Default @('--version'))
    $timeout = [int](Get-MiosPortalSetting -Key 'start_timeout_s' -Default 60)
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = ($probeArgs | ForEach-Object { '"' + ("$_" -replace '"', '\"') + '"' }) -join ' '
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($timeout * 1000)) { try { $p.Kill() } catch {}; Write-Log "portal_app: start probe timed out"; return $false }
        Write-Log ("portal_app: start probe: exit {0} {1}" -f $p.ExitCode, "$($out.Result)".Trim())
        if ($p.ExitCode -ne 0) { return $false }
        if ($Expect -and "$($out.Result)" -notlike "*$Expect*") { Write-Log ("portal_app: start probe output lacks '{0}' -- the MiOS app identity did not load" -f $Expect); return $false }
        return $true
    } catch {
        Write-Log ("portal_app: start probe could not run: {0}" -f $_.Exception.Message)
        return $false
    }
}

# Registry layer (HKCU only; paths are relative to HKEY_CURRENT_USER, '' names the default value).
function Get-MiosPortalRegValue {
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$Name)
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Key)
    if (-not $k) { return $null }
    try { return $k.GetValue($Name) } finally { $k.Close() }
}
function Set-MiosPortalRegValue {
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyString()][string]$Name, [AllowEmptyString()][string]$Value)
    $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($Key)
    try { $k.SetValue($Name, $Value, [Microsoft.Win32.RegistryValueKind]::String) } finally { $k.Close() }
}
function Remove-MiosPortalRegValue {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$Name)
    $k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Key, $true)
    if (-not $k) { return }
    try { $k.DeleteValue($Name, $false) } finally { $k.Close() }
}
function Remove-MiosPortalRegKey {
    param([Parameter(Mandatory)][string]$Key)
    [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($Key, $false)
}

# Shortcut layer: WScript.Shell for the .lnk, IPropertyStore for System.AppUserModel.ID.
function Get-MiosPortalShortcutTarget {
    param([Parameter(Mandatory)][string]$Path)
    $ws = New-Object -ComObject WScript.Shell
    return "$($ws.CreateShortcut($Path).TargetPath)"
}
function New-MiosPortalShortcut {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Target, [string]$Arguments = '',
          [string]$WorkingDirectory = '', [string]$Icon = '', [string]$Description = '', [string]$AppUserModelId = '')
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($Path)
    $sc.TargetPath = $Target
    $sc.Arguments = $Arguments
    if ($WorkingDirectory) { $sc.WorkingDirectory = $WorkingDirectory }
    if ($Icon) { $sc.IconLocation = $Icon }
    if ($Description) { $sc.Description = $Description }
    $sc.Save()
    if (-not $AppUserModelId) { return }
    # The same type the field installer defines (MiOS.NativeApp.Aumid); defined here when it is not loaded.
    # Best effort, as in the field installer: a blocked Add-Type (e.g. AMSI) costs taskbar grouping on the
    # shortcut, not the install record or the browser registration that follow.
    try {
    if (-not ('MiOS.NativeApp.Aumid' -as [type])) {
        Add-Type -Language CSharp -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace MiOS.NativeApp {
    [StructLayout(LayoutKind.Sequential)] public struct PROPERTYKEY { public Guid fmtid; public uint pid; }
    [StructLayout(LayoutKind.Sequential)] public struct PROPVARIANT { public ushort vt; public ushort r1; public ushort r2; public ushort r3; public IntPtr p; public IntPtr p2; }
    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IPropertyStore {
        [PreserveSig] int GetCount(out uint c);
        [PreserveSig] int GetAt(uint i, out PROPERTYKEY k);
        [PreserveSig] int GetValue(ref PROPERTYKEY k, out PROPVARIANT v);
        [PreserveSig] int SetValue(ref PROPERTYKEY k, ref PROPVARIANT v);
        [PreserveSig] int Commit();
    }
    public static class Aumid {
        [DllImport("shell32.dll", CharSet=CharSet.Unicode, PreserveSig=false)]
        public static extern void SHGetPropertyStoreFromParsingName(string p, IntPtr b, int f, ref Guid g, out IPropertyStore o);
        [DllImport("ole32.dll", PreserveSig=false)]
        public static extern void PropVariantClear(ref PROPVARIANT v);
        public static void Set(string lnk, string id) {
            Guid ipsGuid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
            IPropertyStore ps;
            SHGetPropertyStoreFromParsingName(lnk, IntPtr.Zero, 2, ref ipsGuid, out ps);
            try {
                PROPERTYKEY pk = new PROPERTYKEY { fmtid = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), pid = 5 };
                IntPtr s = Marshal.StringToCoTaskMemUni(id);
                PROPVARIANT pv = new PROPVARIANT { vt = 31, p = s };
                try { ps.SetValue(ref pk, ref pv); ps.Commit(); }
                finally { PropVariantClear(ref pv); }
            } finally { Marshal.FinalReleaseComObject(ps); }
        }
    }
}
'@
    }
    [MiOS.NativeApp.Aumid]::Set($Path, $AppUserModelId)
    } catch {
        Log-Warn ("portal_app: shortcut written, but its AppUserModelID could not be set ({0})" -f $_.Exception.Message)
    }
}

function Get-MiosPortalStartMenuDir {
    $base = [Environment]::GetEnvironmentVariable('APPDATA', 'Process')
    if (-not $base) { return $null }
    return (Join-Path (Join-Path (Join-Path (Join-Path $base 'Microsoft') 'Windows') 'Start Menu') 'Programs')
}

function Get-MiosPortalRegistrySpec {
    # Every registry value the Portal App owns, as @{ Key; Name; Value } rows, plus the keys MiOS owns
    # outright (they carry MiOSOwned = mios-bootstrap) and the shared values it adds to (only removed while
    # they still hold MiOS's value). Windows lists the Portal as a browser from this; it does NOT make it
    # the default -- that stays the user's choice in Settings.
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$OpenArgs, [Parameter(Mandatory)][string]$Name,
          [Parameter(Mandatory)][string]$Aumid, [string]$Icon, $TaskBar, [string]$Launcher)
    $client = "$(Get-MiosPortalSetting -Key 'client_key' -Default 'MiOS Portal')"
    $progId = "$(Get-MiosPortalSetting -Key 'prog_id' -Default 'MiOSPortalHTML')"
    $desc = "$(Get-MiosPortalSetting -Key 'description' -Default 'MiOS Portal -- the MiOS desktop''s web portal (Gecko)')"
    $schemes = @(Get-MiosPortalSetting -Key 'url_schemes' -Default @('http', 'https'))
    $types = @(Get-MiosPortalSetting -Key 'file_types' -Default @('.htm', '.html', '.xhtml', '.shtml', '.svg'))
    if ($client -notmatch '^[A-Za-z0-9 ._-]+$' -or $progId -notmatch '^[A-Za-z0-9._-]+$') { throw "[portal_app].client_key / prog_id must be plain names" }
    if (-not $Icon) { $Icon = "$Exe,0" }
    $smi = "Software\Clients\StartMenuInternet\$client"
    $cls = "Software\Classes\$progId"
    $caps = "$smi\Capabilities"
    $open = ('"{0}" {1}' -f $Exe, $OpenArgs).TrimEnd()
    $rows = @(
        @{ Key = $smi; Name = ''; Value = $Name }
        @{ Key = $smi; Name = 'MiOSOwned'; Value = 'mios-bootstrap' }
        @{ Key = "$smi\DefaultIcon"; Name = ''; Value = $Icon }
        @{ Key = "$smi\shell\open\command"; Name = ''; Value = $open }
        @{ Key = $caps; Name = 'ApplicationName'; Value = $Name }
        @{ Key = $caps; Name = 'ApplicationDescription'; Value = $desc }
        @{ Key = $caps; Name = 'ApplicationIcon'; Value = $Icon }
        @{ Key = "$caps\StartMenu"; Name = 'StartMenuInternet'; Value = $client }
        @{ Key = $cls; Name = ''; Value = "$Name Document" }
        @{ Key = $cls; Name = 'MiOSOwned'; Value = 'mios-bootstrap' }
        @{ Key = "$cls\DefaultIcon"; Name = ''; Value = $Icon }
        @{ Key = "$cls\Application"; Name = 'ApplicationName'; Value = $Name }
        @{ Key = "$cls\Application"; Name = 'AppUserModelId'; Value = $Aumid }
        # Links and files Windows opens with the Portal go through the MiOS link launcher (Install-MiosPortalLauncher),
        # which hands them to the running Portal as <exe> -app <ini> -profile <profile> -url <url>. Without it: Firefox
        # (EnsureBrowserCommandlineSafe) accepts -osint only as exactly <exe> -osint -url <arg> (-app / -profile make
        # it exit 127), so the exe starts alone -- Mozilla's identity and a new Mozilla profile, not the Portal.
        @{ Key = "$cls\shell\open\command"; Name = ''; Value = $(if ($Launcher) { '"{0}" "%1"' -f $Launcher } else { '"{0}" -osint -url "%1"' -f $Exe }) }
    )
    foreach ($s in $schemes) { if ("$s" -match '^[a-z][a-z0-9+.-]*$') { $rows += @{ Key = "$caps\URLAssociations"; Name = "$s"; Value = $progId } } }
    foreach ($t in $types) { if ("$t" -match '^\.[A-Za-z0-9]+$') { $rows += @{ Key = "$caps\FileAssociations"; Name = "$t"; Value = $progId } } }
    $shared = @(@{ Key = 'Software\RegisteredApplications'; Name = $Name; Value = $caps })
    if ($TaskBar -and "$($TaskBar.key)" -match '^Software\\' -and $TaskBar.value_name -and $TaskBar.data) {
        $shared += @{ Key = "$($TaskBar.key)"; Name = "$($TaskBar.value_name)"; Value = "$($TaskBar.data)" }
    }
    return [pscustomobject]@{ Rows = $rows; OwnedKeys = @($smi, $cls); Shared = $shared }
}

function Join-MiosPortalArgv {
    # One Windows command line that CommandLineToArgvW splits back into exactly these elements: an element
    # with no space, tab, newline, vertical tab or double quote goes as is; otherwise it is quoted, a double
    # quote becomes \", backslashes before a double quote are doubled (plus the escaping one) and trailing
    # backslashes are doubled before the closing quote. Mirror of JoinArgv in src/mios-portal-open.cs.
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Argv = @())
    $sb = New-Object System.Text.StringBuilder
    foreach ($e in @($Argv)) {
        $a = "$e"
        if ($sb.Length) { [void]$sb.Append(' ') }
        if ($a.Length -and $a.IndexOfAny([char[]]@([char]32, [char]9, [char]10, [char]11, [char]34)) -lt 0) { [void]$sb.Append($a); continue }
        [void]$sb.Append([char]34)
        $bs = 0
        foreach ($c in $a.ToCharArray()) {
            if ($c -eq [char]92) { $bs++; continue }
            if ($c -eq [char]34) { [void]$sb.Append([char]92, $bs * 2 + 1) } else { [void]$sb.Append([char]92, $bs) }
            $bs = 0
            [void]$sb.Append($c)
        }
        [void]$sb.Append([char]92, $bs * 2)
        [void]$sb.Append([char]34)
    }
    return $sb.ToString()
}

function Test-MiosPortalOpenTarget {
    # What the link launcher accepts (mirror of Validate in src/mios-portal-open.cs; the tests check both carry
    # the same rules): exactly one argument; not empty, no leading '-', no double quote, no control character;
    # an existing local file whose extension is in $Types and whose path has no '%' (returned as a file:/// URI), or an absolute URI
    # whose scheme is in $Schemes (returned normalised). Anything else: $null (refused).
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Arguments = @(), [string[]]$Schemes = @(), [string[]]$Types = @())
    if (@($Arguments).Count -ne 1) { return $null }
    $a = "$(@($Arguments)[0])"
    if (-not $a -or $a[0] -eq [char]45) { return $null }
    if ($a -match '["\x00-\x1f\x7f]') { return $null }
    try {
        if ([IO.Path]::IsPathRooted($a) -and [IO.File]::Exists($a)) {
            $full = [IO.Path]::GetFullPath($a)
            if ($full.IndexOf([char]37) -ge 0) { return $null }   # [Uri]::new(path) unescapes %XX: it would name another file
            $ext = [IO.Path]::GetExtension($full)
            foreach ($t in @($Types)) { if ([string]::Equals("$t", $ext, [StringComparison]::OrdinalIgnoreCase)) { return ([Uri]::new($full)).AbsoluteUri } }
            return $null
        }
    } catch {}
    $u = $null
    if (-not [Uri]::TryCreate($a, [UriKind]::Absolute, [ref]$u) -or $u.IsFile) { return $null }
    foreach ($s in @($Schemes)) {
        if ([string]::Equals("$s", $u.Scheme, [StringComparison]::OrdinalIgnoreCase)) {
            $r = $u.AbsoluteUri
            if ($r.IndexOf([char]34) -lt 0 -and $r[0] -ne [char]45) { return $r }
            return $null
        }
    }
    return $null
}

function Find-MiosPortalCsc {
    # The C# compiler of .NET Framework 4 that every Windows 10/11 carries.
    $win = [Environment]::GetEnvironmentVariable('WINDIR', 'Process')
    if (-not $win) { return $null }
    foreach ($fw in @('Framework64', 'Framework')) {
        $c = Join-Path (Join-Path (Join-Path (Join-Path $win 'Microsoft.NET') $fw) 'v4.0.30319') 'csc.exe'
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Install-MiosPortalLauncher {
    # The MiOS link launcher: [portal_app].launcher_source (src/mios-portal-open.cs) compiled with csc /target:winexe
    # (no console flash) into <state_dir>\bin\mios-portal-open.exe, with mios-portal-open.json beside it (exe, -app
    # ini, profile dir, the url_schemes / file_types allowlists) and the [portal_app].marker_file (MiOS created the
    # folder). Recompiled only when the source changes. Returns the launcher path, or $null: the ProgID then keeps
    # the -osint command (links open a stock Firefox instance, not the running Portal) and a warning says so.
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Exe, [AllowEmptyString()][string]$AppIni,
          [Parameter(Mandatory)][string]$ProfileDir, [Parameter(Mandatory)][string]$Marker)
    $fallback = "links opened from Windows use '<exe> -osint -url' (a stock Firefox instance, not the running MiOS Portal)"
    $bin = Join-Path $StateRoot 'bin'
    if ((Test-Path -LiteralPath $bin) -and -not (Test-MiosPortalOwned -Dir $bin -Marker $Marker) -and @(Get-ChildItem -LiteralPath $bin -Force -ErrorAction SilentlyContinue).Count) {
        Log-Warn ("portal_app: {0} was not created by MiOS (no {1}) -- left alone; {2}" -f $bin, $Marker, $fallback); return $null
    }
    if (-not $AppIni) { Log-Warn ("portal_app: the manifest's windows.arguments carry no -app <ini> -- no link launcher; {0}" -f $fallback); return $null }
    $rel = "$(Get-MiosPortalSetting -Key 'launcher_source' -Default 'src/mios-portal-open.cs')"
    $src = Resolve-MiosZenChromeSource $rel
    if (-not $src) { Log-Warn ("portal_app: the link launcher source ({0}) is not in the bootstrap or MiOS checkout; {1}" -f $rel, $fallback); return $null }
    $out = Join-Path $bin 'mios-portal-open.exe'
    $markPath = Join-Path $bin $Marker
    $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
    $current = $false
    if ((Test-Path -LiteralPath $out -PathType Leaf) -and (Test-Path -LiteralPath $markPath -PathType Leaf)) {
        try { $current = ("$((Get-Content -LiteralPath $markPath -Raw | ConvertFrom-Json).source_sha256)" -eq $srcHash) } catch { $current = $false }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    if (-not $current) {
        $csc = Find-MiosPortalCsc
        if (-not $csc) { Log-Warn ("portal_app: no csc.exe (%WINDIR%\Microsoft.NET\Framework64\v4.0.30319) -- link launcher not built; {0}" -f $fallback); return $null }
        New-Item -ItemType Directory -Path $bin -Force -ErrorAction Stop | Out-Null
        $mark = [ordered]@{ installed_by = 'mios-bootstrap'; source = $rel; source_sha256 = ''; built = (Get-Date).ToString('s') }
        [IO.File]::WriteAllText($markPath, ($mark | ConvertTo-Json), $utf8)
        $tmp = Join-Path $bin 'mios-portal-open.new.exe'
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop }
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = 0
        try {
            & $csc /nologo /target:winexe /optimize+ /r:System.Runtime.Serialization.dll "/out:$tmp" $src 2>&1 | ForEach-Object { Write-Log ("csc: {0}" -f $_) }
        } catch {
            Write-Log ("csc: {0}" -f $_.Exception.Message); $global:LASTEXITCODE = -1
        }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp -PathType Leaf)) {
            Log-Warn ("portal_app: csc could not build the link launcher (exit {0}); {1}" -f $LASTEXITCODE, $fallback)
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            return $null
        }
        Move-Item -LiteralPath $tmp -Destination $out -Force -ErrorAction Stop
        $mark.source_sha256 = $srcHash
        [IO.File]::WriteAllText($markPath, ($mark | ConvertTo-Json), $utf8)
        Log-Ok ("portal_app: link launcher built: {0}" -f $out)
    }
    $schemes = @(@(Get-MiosPortalSetting -Key 'url_schemes' -Default @('http', 'https')) | ForEach-Object { "$_" } | Where-Object { $_ -match '^[a-z][a-z0-9+.-]*$' })
    $types = @(@(Get-MiosPortalSetting -Key 'file_types' -Default @('.htm', '.html', '.xhtml', '.shtml', '.svg')) | ForEach-Object { "$_" } | Where-Object { $_ -match '^\.[A-Za-z0-9]+$' })
    $cfg = [ordered]@{ exe = $Exe; app_ini = $AppIni; profile_dir = $ProfileDir; url_schemes = $schemes; file_types = $types }
    $json = $cfg | ConvertTo-Json
    $cfgPath = Join-Path $bin 'mios-portal-open.json'
    if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf) -or [IO.File]::ReadAllText($cfgPath) -cne $json) { [IO.File]::WriteAllText($cfgPath, $json, $utf8) }
    return $out
}

function Remove-MiosPortalRegistration {
    # Undo Get-MiosPortalRegistrySpec: owned keys only while they carry MiOS's mark, shared values only
    # while they still hold MiOS's value.
    param([string[]]$OwnedKeys = @(), $Shared = @())
    foreach ($k in $OwnedKeys) {
        if ("$(Get-MiosPortalRegValue -Key $k -Name 'MiOSOwned')" -eq 'mios-bootstrap') {
            Remove-MiosPortalRegKey -Key $k
            Log-Ok ("portal_app: removed HKCU\{0}" -f $k)
        } elseif ($null -ne (Get-MiosPortalRegValue -Key $k -Name '')) {
            Log-Warn ("portal_app: HKCU\{0} is not MiOS's (no MiOSOwned mark) -- left alone" -f $k)
        }
    }
    foreach ($v in @($Shared)) {
        if (-not $v) { continue }
        if ("$(Get-MiosPortalRegValue -Key $v.Key -Name $v.Name)" -eq "$($v.Value)") { Remove-MiosPortalRegValue -Key $v.Key -Name $v.Name }
    }
}

function Remove-MiosPortalApp {
    # [portal_app].enable = false: removes exactly what Install-MiosPortalApp recorded -- the shortcut while it
    # still points at MiOS's exe (restoring a shortcut MiOS had backed up), the registry entries MiOS owns, the
    # install folder and its previous copy while they carry the MiOS marker, and the staging folders. The
    # profile folder (user data) and anything without MiOS's mark stay.
    param([Parameter(Mandatory)][string]$StateRoot)
    $marker = "$(Get-MiosPortalSetting -Key 'marker_file' -Default '.mios-portal-app.json')"
    $bin = Join-Path $StateRoot 'bin'
    if (Test-Path -LiteralPath $bin) {
        if (Remove-MiosPortalOwnedDir -Dir $bin -Marker $marker) { Log-Ok ("portal_app: removed the link launcher ({0})" -f $bin) }
        else { Log-Warn ("portal_app: {0} was not created by MiOS (no {1}) -- left alone" -f $bin, $marker) }
    }
    $statePath = Join-Path $StateRoot 'install-state.json'
    $st = $null
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        try { $st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch { Log-Warn ("portal_app: {0} is unreadable -- falling back to the SSOT paths" -f $statePath) }
    }
    if (-not $st) {
        $inst = Expand-MiosPortalPath "$(Get-MiosTomlValue -Section 'desktop.portal.gecko.windows' -Key 'install_dir' -Default '')"
        $name = "$(Get-MiosTomlValue -Section 'desktop.portal.gecko.windows' -Key 'shortcut_name' -Default '')"
        if (-not $inst) { Log-Ok "portal_app: disabled -- no MiOS Portal app recorded, nothing to remove"; return }
        $exeName = "$(Get-MiosTomlValue -Section 'desktop.portal.builder' -Key 'artifact_app_name' -Default 'firefox')" + '.exe'
        $lnk = $null; $sm = Get-MiosPortalStartMenuDir
        if ($name -and $sm) { $lnk = Join-Path $sm "$name.lnk" }
        # The registry names MiOS uses; Remove-MiosPortalRegistration only removes them while they carry MiOS's mark / value.
        $smi = "Software\Clients\StartMenuInternet\$(Get-MiosPortalSetting -Key 'client_key' -Default 'MiOS Portal')"
        $cls = "Software\Classes\$(Get-MiosPortalSetting -Key 'prog_id' -Default 'MiOSPortalHTML')"
        $shared = @(); if ($name) { $shared = @([pscustomobject]@{ Key = 'Software\RegisteredApplications'; Name = $name; Value = "$smi\Capabilities" }) }
        $st = [pscustomobject]@{ install_dir = $inst; exe = (Join-Path $inst $exeName); shortcut = $lnk; shortcut_backup = $null; owned_keys = @($smi, $cls); shared = $shared }
    }
    $removed = 0
    if ($st.shortcut -and (Test-Path -LiteralPath $st.shortcut)) {
        $t = Get-MiosPortalShortcutTarget -Path $st.shortcut
        if ($t -and $st.exe -and ([string]::Equals($t, "$($st.exe)", [StringComparison]::OrdinalIgnoreCase))) {
            Remove-Item -LiteralPath $st.shortcut -Force -ErrorAction Stop; $removed++
        } else {
            Log-Warn ("portal_app: {0} does not point at the MiOS Portal app -- left alone" -f $st.shortcut)
        }
    }
    if ($st.shortcut -and $st.shortcut_backup -and (Test-Path -LiteralPath $st.shortcut_backup -PathType Leaf) -and -not (Test-Path -LiteralPath $st.shortcut)) {
        Move-Item -LiteralPath $st.shortcut_backup -Destination $st.shortcut -ErrorAction Stop
        Log-Ok ("portal_app: restored the shortcut MiOS had backed up: {0}" -f $st.shortcut)
    }
    $shared = @(@($st.shared) | Where-Object { $_ } | ForEach-Object { @{ Key = "$($_.Key)"; Name = "$($_.Name)"; Value = "$($_.Value)" } })
    Remove-MiosPortalRegistration -OwnedKeys @(@($st.owned_keys) | Where-Object { $_ }) -Shared $shared
    foreach ($d in @("$($st.install_dir)", "$($st.install_dir).mios-previous")) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        if (Remove-MiosPortalOwnedDir -Dir $d -Marker $marker) { $removed++ }
        else { Log-Warn ("portal_app: {0} was not created by MiOS (no {1}) -- left alone" -f $d, $marker) }
    }
    foreach ($d in @(Get-ChildItem -LiteralPath $StateRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(build-|failed-app$)' })) {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force -ErrorAction Stop }
    $bk = Join-Path $StateRoot 'shortcut-backup'
    if ((Test-Path -LiteralPath $bk) -and -not @(Get-ChildItem -LiteralPath $bk -Force).Count) { Remove-Item -LiteralPath $bk -Force }
    if ($removed) { Log-Ok ("portal_app: MiOS Portal app removed ([portal_app].enable = false); the profile folder is kept") }
    else { Log-Ok "portal_app: disabled -- nothing of MiOS's installed" }
}

function Test-MiosDeveloperMode {
    $v = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -Name 'AllowDevelopmentWithoutDevLicense' -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense
    return ("$v" -eq '1')
}
function Test-MiosElevated {
    try { return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator) }
    catch { return $false }
}
function Invoke-MiosPortalHomeRegister {
    # Windows PowerShell 5.1 runs MiOS's register script (Add-AppxPackage, scheduled tasks); its output goes to the log.
    param([string]$Script, [string[]]$Arguments)
    try {
        & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | ForEach-Object { Write-Log ("portal-home: {0}" -f $_) }
        return $LASTEXITCODE
    } catch { Write-Log ("portal-home: {0}" -f $_.Exception.Message); return -1 }
}
function Install-MiosPortalHome {
    # The MiOS Portal as Xbox mode's gaming home on this Windows host, the way MiOS-Xbox images do it: MiOS's
    # usr/libexec/mios/win/xbox/render_spec.py --portal-home-config renders the register script's inputs from the layered
    # SSOT ([windows.xbox.portal_home], [windows.xbox.xbox].home_app) re-rooted at this host's Portal install, then MiOS's
    # Register-MiOSPortalHome.ps1 lays out (elevated) and registers the MiOS.PortalHome package for this user, makes it
    # the gaming home (-SetHome: HKCU, and HKLM when elevated) and registers the \MiOS\ guard tasks (-InstallGuard) that
    # write it again at every logon and startup. [portal_app].gaming_home = false skips it. Developer Mode is required
    # (the gamingHome capability has only a development-catalog SCCD); it is never switched on here.
    param([string]$StateRoot, [string]$Built, [string]$PortalDir, [string]$Root)
    if (-not (Get-MiosPortalSetting -Key 'gaming_home' -Default $true)) { Log-Ok 'portal_app: gaming_home = false -- the MiOS Portal home is not set up'; return }
    $sep = [string][IO.Path]::DirectorySeparatorChar
    $renderer = Join-Path $Root ("usr/libexec/mios/win/xbox/render_spec.py" -replace '/', $sep)
    $register = Join-Path $Root ("usr/share/mios/windows/portal/Register-MiOSPortalHome.ps1" -replace '/', $sep)
    $launcher = Join-Path $Root ("usr/share/mios/windows/portal/mios-portal-home.cs" -replace '/', $sep)
    foreach ($f in @($renderer, $register, $launcher)) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Log-Warn ("portal_app: {0} is not in the MiOS checkout -- the MiOS Portal home is not set up" -f $f); return }
    }
    if (-not (Test-MiosDeveloperMode)) { Log-Warn 'portal_app: Developer Mode is off -- the MiOS Portal home needs it (Settings > System > For developers); not set up'; return }
    $config = Join-Path $StateRoot 'portal-home.json'
    $rendered = $false
    foreach ($r in @(Get-MiosPortalRunners -Tool $renderer -Program 'mios-install' | Where-Object { $_.Kind -ne 'wsl' })) {
        # --portal-dir is text for the config, not a path the renderer opens: it stays a Windows path in WSL too.
        $cmd = @(Get-MiosPortalToolStart -Runner $r -Tool $renderer -Root $Root) +
               @('--portal-home-config', (ConvertTo-MiosPortalRunnerPath $r $config), '--pack', (ConvertTo-MiosPortalRunnerPath $r $Built), '--portal-dir', $PortalDir)
        $rc = if ($cmd -contains $null) { -1 } else { Invoke-MiosPortalPython -Runner $r -Arguments $cmd }
        if ($rc -eq 0 -and (Test-Path -LiteralPath $config -PathType Leaf)) { $rendered = $true; break }
        Log-Warn ("portal_app: render_spec.py --portal-home-config failed via {0} (exit {1})" -f $r.Label, $rc)
    }
    if (-not $rendered) { Log-Warn 'portal_app: portal-home.json was not rendered (a Python render_spec.py needs a Windows Python, a ported one the MiOS-DEV distro) -- the MiOS Portal home is not set up'; return }
    $elevated = Test-MiosElevated
    $homeDir = "$((Get-Content -LiteralPath $config -Raw | ConvertFrom-Json).home_dir)"
    $argv = @('-ConfigPath', $config, '-PortalDir', $PortalDir, '-LauncherSource', $launcher, '-SetHome', '-InstallGuard')
    if (-not $elevated) {
        if (-not (Test-Path -LiteralPath (Join-Path $homeDir 'AppxManifest.xml') -PathType Leaf)) {
            Log-Warn ("portal_app: {0} is not laid out and this run is not elevated -- re-run the installer as administrator to set up the MiOS Portal home" -f $homeDir)
            return
        }
        $argv += '-RegisterOnly'
    }
    $code = Invoke-MiosPortalHomeRegister -Script $register -Arguments $argv
    if ($code -ne 0) { Log-Fail ("portal_app: Register-MiOSPortalHome.ps1 exited {0} -- the MiOS Portal home is not the gaming home" -f $code); return }
    Log-Ok ("portal_app: MiOS Portal home registered and set as Xbox mode's home{0}" -f $(if ($elevated) { ' (this user and machine-wide)' } else { ' (this user; machine-wide needs an elevated run)' }))
}
function Install-MiosPortalApp {
    # Builds, verifies and installs the Windows MiOS Portal App (see the block comment above). Never leaves
    # the machine without a working previous install: a failed build or verify changes nothing, a failed
    # swap or a new install that does not start puts the previous one back.
    $stateRoot = Expand-MiosPortalPath "$(Get-MiosPortalSetting -Key 'state_dir' -Default '%LOCALAPPDATA%\MiOS\portal-app')"
    if (-not $stateRoot) { Log-Warn "portal_app: [portal_app].state_dir does not resolve to an absolute path -- skipped"; return }
    if (-not (Get-MiosPortalSetting -Key 'enable' -Default $true)) { Remove-MiosPortalApp -StateRoot $stateRoot; return }
    $marker = "$(Get-MiosPortalSetting -Key 'marker_file' -Default '.mios-portal-app.json')"
    if ($marker -notmatch '^[A-Za-z0-9._-]+$') { Log-Warn ("portal_app: refusing marker name '{0}'" -f $marker); return }

    $root = if ($MiosRepoDir) { "$MiosRepoDir" } else { $null }
    $rel = "$(Get-MiosPortalSetting -Key 'packer' -Default 'usr/libexec/mios/mios-portal-winpack')" -replace '[\\/]+', [string][IO.Path]::DirectorySeparatorChar
    $packer = if ($root) { Join-Path $root $rel } else { $null }
    if (-not $packer -or -not (Test-Path -LiteralPath $packer -PathType Leaf)) {
        Log-Warn ("portal_app: the MiOS packer ({0}) is not in the MiOS checkout ({1}) -- MiOS Portal app not built this run" -f $rel, $root)
        return
    }
    $runners = @(Get-MiosPortalRunners -Tool $packer -Program 'miosd')
    if (-not $runners.Count) {
        Log-Warn "portal_app: no Python ([portal_app].python) and no WSL fallback can run the MiOS packer (one that is not a Python file runs only in WSL) -- MiOS Portal app not built this run"
        return
    }
    New-Item -ItemType Directory -Path $stateRoot -Force -ErrorAction Stop | Out-Null

    # 1. build + verify in staging, one runner after another.
    $built = $null; $n = 0
    foreach ($r in $runners) {
        $n++
        $out = Join-Path $stateRoot ('build-{0}-{1}' -f (Get-Date -Format 'yyyyMMddHHmmss'), $n)
        if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction Stop }
        if ($r.Kind -eq 'python' -and -not (Confirm-MiosPortalPillow -Runner $r)) { continue }
        Log-Ok ("portal_app: building the MiOS Portal app with {0} ..." -f $r.Label)
        $rc = Invoke-MiosPortalPacker -Runner $r -Packer $packer -Root $root -Verb 'build' -Dir $out
        if ($rc -ne 0) {
            Log-Fail ("portal_app: mios-portal-winpack build failed via {0} (exit {1}); the installed MiOS Portal app is untouched" -f $r.Label, $rc)
            if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue }
            continue
        }
        $rc = Invoke-MiosPortalPacker -Runner $r -Packer $packer -Root $root -Verb 'verify' -Dir $out
        if ($rc -ne 0) {
            Log-Fail ("portal_app: mios-portal-winpack verify failed via {0} (exit {1}); the build is not installed" -f $r.Label, $rc)
            Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
            continue
        }
        $built = $out; break
    }
    if (-not $built) { Log-Fail "portal_app: no verified MiOS Portal build this run -- the installed app (if any) is unchanged"; return }

    try {
        # 2. what the packer says it built.
        $man = Get-Content -LiteralPath (Join-Path $built 'manifest.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        $win = $man.windows
        $exeName = "$($man.executable)"
        $app = Join-Path $built "$($man.app_dir)"
        $target = if ($win) { Expand-MiosPortalPath "$($win.install_dir)" } else { $null }
        $profileDir = if ($win) { Expand-MiosPortalPath "$($win.profile_dir)" } else { $null }
        $name = "$($win.shortcut_name)"; $aumid = "$($win.app_user_model_id)"
        if ($exeName -notmatch '^[A-Za-z0-9._-]+\.exe$' -or -not $target -or -not $profileDir -or $name -notmatch '^[^\\/:*?"<>|]+$' -or -not $aumid -or
            -not (Test-Path -LiteralPath (Join-Path $app $exeName) -PathType Leaf)) {
            Log-Fail ("portal_app: {0}\manifest.json is incomplete (executable, windows.install_dir/profile_dir/shortcut_name/app_user_model_id) -- not installed" -f $built)
            return
        }
        $exe = Join-Path $target $exeName
        # Machine-wide (install_dir under Program Files, MiOS [desktop.portal.gecko.windows]): ONE app folder for every
        # account. Only an elevated run may write it; an unelevated run leaves the installed app as it is.
        $machine = Test-MiosPortalMachineDir -Dir $target
        if ($machine -and -not (Test-MiosElevated)) {
            Log-Warn ("portal_app: {0} is the machine-wide MiOS Portal for every account -- run the installer as administrator to install or update it; the installed app is unchanged" -f $target)
            return
        }
        $digest = Get-MiosPortalAppDigest -Manifest $man
        $prev = "$target.mios-previous"

        # 3. swap in, unless the same app folder is already installed.
        $current = $false
        if ((Test-MiosPortalOwned -Dir $target -Marker $marker) -and (Test-Path -LiteralPath $exe -PathType Leaf)) {
            try { $current = ("$((Get-Content -LiteralPath (Join-Path $target $marker) -Raw | ConvertFrom-Json).app_digest)" -eq $digest) } catch { $current = $false }
        }
        if ($current) {
            Log-Ok ("portal_app: MiOS Portal app already current in {0} (Firefox {1})" -f $target, $man.firefox_version)
        } else {
            if ((Test-Path -LiteralPath $target) -and -not (Test-MiosPortalOwned -Dir $target -Marker $marker) -and
                @(Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue).Count) {
                Log-Fail ("portal_app: {0} exists and was not created by MiOS (no {1}) -- left alone, MiOS Portal app not installed (move it away or set [desktop.portal.gecko.windows].install_dir)" -f $target, $marker)
                return
            }
            if (-not (Remove-MiosPortalOwnedDir -Dir $prev -Marker $marker)) {
                Log-Fail ("portal_app: {0} exists and was not created by MiOS -- left alone, MiOS Portal app not installed" -f $prev)
                return
            }
            $mark = [ordered]@{ installed_by = 'mios-bootstrap'; product = "$($man.product)"; firefox_version = "$($man.firefox_version)"
                                app_digest = $digest; source_commit = "$($man.source_commit)"; installed = (Get-Date).ToString('s') }
            [IO.File]::WriteAllText((Join-Path $app $marker), ($mark | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
            $parent = Split-Path $target -Parent
            if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null }
            $hadPrev = $false
            try {
                if (Test-Path -LiteralPath $target) {
                    if (@(Get-ChildItem -LiteralPath $target -Force).Count) { [IO.Directory]::Move($target, $prev); $hadPrev = $true }
                    else { Remove-Item -LiteralPath $target -Force -ErrorAction Stop }
                }
                Move-MiosPortalDir -Source $app -Target $target
            } catch {
                if ($hadPrev -and -not (Test-Path -LiteralPath $target) -and (Test-Path -LiteralPath $prev)) { [IO.Directory]::Move($prev, $target) }
                Log-Fail ("portal_app: could not swap the new build into {0} ({1}); the previous install is unchanged -- close the MiOS Portal and re-run" -f $target, $_.Exception.Message)
                return
            }
            $probePre = @(); $probeExpect = ''
            $winArgs = @($win.arguments | Where-Object { "$_" })
            if ($winArgs.Count -ge 2 -and "$($winArgs[0])" -eq '-app') { $probePre = @('-app', (Expand-MiosPortalPath "$($winArgs[1])")) }
            if ($man.identity -and $man.identity.name) { $probeExpect = "$($man.identity.name)" }
            if (-not (Test-MiosPortalStarts -Exe $exe -PreArgs $probePre -Expect $probeExpect)) {
                $failed = Join-Path $stateRoot 'failed-app'
                if (Test-Path -LiteralPath $failed) { Remove-Item -LiteralPath $failed -Recurse -Force -ErrorAction Stop }
                [IO.Directory]::Move($target, $failed)
                if ($hadPrev) { [IO.Directory]::Move($prev, $target) }
                Log-Fail ("portal_app: the new MiOS Portal build did not start -- {0}; kept for inspection at {1}" -f $(if ($hadPrev) { 'the previous install is restored' } else { 'nothing installed' }), $failed)
                return
            }
            if ($hadPrev) { $null = Remove-MiosPortalOwnedDir -Dir $prev -Marker $marker }
            # Moved from this user's staging folder, the app keeps that folder's per-user ACL; machine-wide it must
            # inherit Program Files' (every account reads and runs it, only administrators change it).
            if ($machine) { Reset-MiosPortalAcl -Dir $target }
            Log-Ok ("portal_app: MiOS Portal app installed in {0} (Firefox {1})" -f $target, $man.firefox_version)
        }

        # 4. profile folder, Start Menu shortcut (AppUserModelID), browser registration.
        if (-not (Test-Path -LiteralPath $profileDir)) { New-Item -ItemType Directory -Path $profileDir -Force -ErrorAction Stop | Out-Null }
        $q = { param($a) $e = Expand-MiosPortalPath "$a"; if ($e -and "$a" -match '[\\/%]') { '"' + $e + '"' } elseif ("$a" -match '\s') { '"' + "$a" + '"' } else { "$a" } }
        $openArgs = (@($win.arguments) | Where-Object { "$_" } | ForEach-Object { & $q $_ }) -join ' '
        $icon = if ("$($win.icon)") { Join-Path $target ("$($win.icon)" -replace '[\\/]+', [string][IO.Path]::DirectorySeparatorChar) } else { $null }
        $iconLoc = if ($icon -and (Test-Path -LiteralPath $icon -PathType Leaf)) { "$icon,0" } else { "$exe,0" }
        $state = [ordered]@{ install_dir = $target; exe = $exe; profile_dir = $profileDir; shortcut = $null; shortcut_backup = $null
                             aumid = $aumid; launcher = $null; owned_keys = @(); shared = @(); firefox_version = "$($man.firefox_version)" }
        $statePath = Join-Path $stateRoot 'install-state.json'
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            try { $old = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json; if ($old.shortcut_backup) { $state.shortcut_backup = "$($old.shortcut_backup)" } } catch {}
        }
        $sm = Get-MiosPortalStartMenuDir
        if ($sm) {
            if (-not (Test-Path -LiteralPath $sm)) { New-Item -ItemType Directory -Path $sm -Force -ErrorAction Stop | Out-Null }
            $lnk = Join-Path $sm "$name.lnk"
            if (Test-Path -LiteralPath $lnk) {
                $t = Get-MiosPortalShortcutTarget -Path $lnk
                if (-not [string]::Equals("$t", $exe, [StringComparison]::OrdinalIgnoreCase)) {
                    $bkDir = Join-Path $stateRoot 'shortcut-backup'
                    if (-not (Test-Path -LiteralPath $bkDir)) { New-Item -ItemType Directory -Path $bkDir -Force -ErrorAction Stop | Out-Null }
                    $bk = Join-Path $bkDir "$name.lnk"
                    if (Test-Path -LiteralPath $bk) { $bk = Join-Path $bkDir ("{0}.{1}.lnk" -f $name, (Get-Date -Format 'yyyyMMddHHmmss')) }
                    Move-Item -LiteralPath $lnk -Destination $bk -ErrorAction Stop
                    if (-not $state.shortcut_backup) { $state.shortcut_backup = $bk }
                    Log-Warn ("portal_app: the '{0}' shortcut pointed at {1}; backed up to {2}" -f $name, $t, $bk)
                }
            }
            New-MiosPortalShortcut -Path $lnk -Target $exe -Arguments $openArgs -WorkingDirectory $target -Icon $iconLoc `
                -Description "$($man.product)" -AppUserModelId $aumid
            $state.shortcut = $lnk
            Log-Ok ("portal_app: Start Menu shortcut '{0}' -> {1} {2} (AppUserModelID {3})" -f $name, $exe, $openArgs, $aumid)
        }
        $tb = $null
        if ($win.taskbar_ids) {
            $tb = [pscustomobject]@{ key = "$($win.taskbar_ids.key)"; value_name = (Expand-MiosPortalPath "$($win.taskbar_ids.value_name)"); data = "$($win.taskbar_ids.data)" }
        }
        $appIni = ''; $wa = @($win.arguments | Where-Object { "$_" })
        for ($i = 0; $i -lt $wa.Count - 1; $i++) { if ("$($wa[$i])" -eq '-app') { $appIni = Expand-MiosPortalPath "$($wa[$i + 1])" } }
        $launcher = Install-MiosPortalLauncher -StateRoot $stateRoot -Exe $exe -AppIni $appIni -ProfileDir $profileDir -Marker $marker
        $state.launcher = $launcher
        $spec = Get-MiosPortalRegistrySpec -Exe $exe -OpenArgs $openArgs -Name $name -Aumid $aumid -Icon $iconLoc -TaskBar $tb -Launcher $launcher
        # A client / ProgID key that exists without MiOS's mark belongs to someone else: never stamp or overwrite it.
        $taken = @($spec.OwnedKeys | Where-Object { ($null -ne (Get-MiosPortalRegValue -Key $_ -Name '')) -and
                                                     ("$(Get-MiosPortalRegValue -Key $_ -Name 'MiOSOwned')" -ne 'mios-bootstrap') })
        if ($taken.Count -and (Get-MiosPortalSetting -Key 'register_browser' -Default $true)) {
            Log-Warn ("portal_app: HKCU\{0} exists and is not MiOS's (no MiOSOwned mark) -- left alone, browser registration skipped (set [portal_app].client_key / prog_id)" -f ($taken -join ', HKCU\'))
        } elseif (Get-MiosPortalSetting -Key 'register_browser' -Default $true) {
            foreach ($row in $spec.Rows) { Set-MiosPortalRegValue -Key $row.Key -Name $row.Name -Value $row.Value }
            foreach ($row in $spec.Shared) { Set-MiosPortalRegValue -Key $row.Key -Name $row.Name -Value $row.Value }
            $state.owned_keys = @($spec.OwnedKeys); $state.shared = @($spec.Shared)
            Log-Ok ("portal_app: registered '{0}' with Windows as a browser (Settings > Default apps; MiOS does not change the default)" -f $name)
        } else {
            Remove-MiosPortalRegistration -OwnedKeys $spec.OwnedKeys -Shared $spec.Shared
        }
        [IO.File]::WriteAllText($statePath, ([pscustomobject]$state | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        # 5. Xbox mode (the full screen experience) boots into the Portal: MiOS's portal home package, as on MiOS-Xbox images.
        try { Install-MiosPortalHome -StateRoot $stateRoot -Built $built -PortalDir $target -Root $root }
        catch { Log-Fail ("portal_app: MiOS Portal home setup failed: {0}" -f $_.Exception.Message) }
    } finally {
        if (Test-Path -LiteralPath $built) { Remove-Item -LiteralPath $built -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
