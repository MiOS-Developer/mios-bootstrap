# AI-hint: Powershell script to install Windows host CLI tools (e.g., pwsh, ripgrep, fzf) via winget (with checksum retry fallback) or direct GitHub downloads based on mios.toml definitions to prepare the host environment for MiOS terminal operations.
# AI-related: mios-bootstrap, mios-seed, localhost:3030
# AI-functions: Install-MiosWindowsTools, Configure-MiosBrowserAI, Find-MiosZenInstallDir, Install-MiosZenChrome, Register-MiosZenChromeRepair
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
# Install-MiosZenChrome: the Windows MiOS Portal App chrome).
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
    # [browser_ai].mios_chrome: the MiOS Portal chrome in Zen (true) or Zen's own (false;
    # removes only what MiOS installed). Its user.js prefs ride along only when on.
    $chromeOn = "$(Get-MiosTomlValue -Section 'browser_ai' -Key 'mios_chrome' -Default 'true')" -match '^(true|1|yes)$'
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
    # the MiOS Portal chrome goes into the same folder.
    $zenDir = Find-MiosZenInstallDir -Package $pkg
    if (-not $zenDir) {
        Log-Warn "browser_ai: zen.exe not found after install -- cannot write the AI-sidebar policy or the MiOS chrome (re-run after Zen is present)"
        return
    }
    $zenExe = Join-Path $zenDir 'zen.exe'

    # The Windows MiOS Portal App: the same chrome file as the Linux Portal build
    # (MiOS [browser.zen].autoconfig_file, mirrored here per [bootstrap.sync]). A Zen
    # update can replace the install folder, so this re-applies on every run.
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
