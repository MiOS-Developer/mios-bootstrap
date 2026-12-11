# tests/test_cat_staging.ps1
# Two-sided unit and integration tests for MiOS-Field OCI data staging (Task task_239).
# Verifies positive controls (large disk stages OCI archive, extracts layout, small disk skips MiOS-Data)
# and negative controls (invalid media path, insufficient disk space, corrupted OCI archive).

[CmdletBinding()]
param()

$ErrorActionPreference = "Continue"

$testRoot = Join-Path $PSScriptRoot "..\field"
$libPath = Join-Path $testRoot "lib\MiOS-Field.psm1"

if (-not (Test-Path -LiteralPath $libPath)) {
    Write-Error "MiOS-Field.psm1 not found at $libPath"
    exit 1
}

Import-Module (Resolve-Path $libPath) -Force

function New-TestOCIArchive {
    param([string]$ArchivePath)
    $tar = if (Get-Command tar.exe -ErrorAction SilentlyContinue) { 'tar.exe' } else { 'tar' }
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('mios-oci-fixture-' + [guid]::NewGuid().ToString('N'))
    $blobDir = Join-Path $root 'blobs/sha256'
    $null = New-Item -ItemType Directory -Path $blobDir -Force
    $payload = Join-Path $root 'payload.txt'
    [IO.File]::WriteAllText($payload, 'MiOS test filesystem layer', [Text.UTF8Encoding]::new($false))
    & $tar -cf (Join-Path $root 'layer.tar') -C $root payload.txt
    $layer = Join-Path $root 'layer.tar'
    $layerHash = (Get-FileHash -LiteralPath $layer -Algorithm SHA256).Hash.ToLower()
    Move-Item -LiteralPath $layer -Destination (Join-Path $blobDir $layerHash)
    $config = @{ architecture='amd64'; os='linux'; rootfs=@{ type='layers'; diff_ids=@("sha256:$layerHash") } } | ConvertTo-Json -Depth 5 -Compress
    $configBytes = [Text.Encoding]::UTF8.GetBytes($config)
    $configHash = -join ([Security.Cryptography.SHA256]::HashData($configBytes) | ForEach-Object { $_.ToString('x2') })
    [IO.File]::WriteAllBytes((Join-Path $blobDir $configHash), $configBytes)
    $manifest = @{ schemaVersion=2; mediaType='application/vnd.oci.image.manifest.v1+json'; config=@{ mediaType='application/vnd.oci.image.config.v1+json'; digest="sha256:$configHash"; size=$configBytes.Length }; layers=@(@{ mediaType='application/vnd.oci.image.layer.v1.tar'; digest="sha256:$layerHash"; size=(Get-Item -LiteralPath (Join-Path $blobDir $layerHash)).Length }) } | ConvertTo-Json -Depth 6 -Compress
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes($manifest)
    $manifestHash = -join ([Security.Cryptography.SHA256]::HashData($manifestBytes) | ForEach-Object { $_.ToString('x2') })
    [IO.File]::WriteAllBytes((Join-Path $blobDir $manifestHash), $manifestBytes)
    [IO.File]::WriteAllText((Join-Path $root 'oci-layout'), '{"imageLayoutVersion":"1.0.0"}', [Text.UTF8Encoding]::new($false))
    $index = @{ schemaVersion=2; manifests=@(@{ mediaType='application/vnd.oci.image.manifest.v1+json'; digest="sha256:$manifestHash"; size=$manifestBytes.Length }) } | ConvertTo-Json -Depth 5 -Compress
    [IO.File]::WriteAllText((Join-Path $root 'index.json'), $index, [Text.UTF8Encoding]::new($false))
    & $tar -cf $ArchivePath -C $root oci-layout index.json blobs
    Remove-Item -LiteralPath $root -Recurse -Force
}

function Initialize-TestRepoDirs {
    param([string]$Root)
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $Root 'MiOS-Repo/repos/MiOS')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $Root 'MiOS-Repo/repos/mios-bootstrap')
}

$fixtureArchive = Join-Path ([System.IO.Path]::GetTempPath()) ('mios-oci-fixture-' + [guid]::NewGuid().ToString('N') + '.tar')
New-TestOCIArchive -ArchivePath $fixtureArchive

# A MiOS overlay fixture the stager copies from (-SourceRoot / --source-root): weights at the
# wave 8 path var/lib/mios/vllm/model, a stale pre-wave-8 copy at usr/share/mios/vllm/model,
# the configurator and the Portal assets at their [paths] defaults.
function New-TestSourceRoot {
    param([string]$Root)
    $utf8 = [Text.UTF8Encoding]::new($false)
    $varModel = Join-Path $Root 'var/lib/mios/vllm/model'
    $usrModel = Join-Path $Root 'usr/share/mios/vllm/model'
    foreach ($d in @($varModel, $usrModel, (Join-Path $Root 'usr/share/mios/configurator'), (Join-Path $Root 'usr/share/mios/portal'))) {
        $null = New-Item -ItemType Directory -Force -Path $d
    }
    [IO.File]::WriteAllText((Join-Path $varModel 'config.json'), '{"source":"var-lib"}', $utf8)
    [IO.File]::WriteAllText((Join-Path $varModel 'model.safetensors'), 'var-lib-weights', $utf8)
    [IO.File]::WriteAllText((Join-Path $usrModel 'config.json'), '{"source":"usr-share-stale"}', $utf8)
    [IO.File]::WriteAllText((Join-Path $usrModel 'stale-only.safetensors'), 'usr-share-weights', $utf8)
    [IO.File]::WriteAllText((Join-Path $Root 'usr/share/mios/configurator/mios.html'), '<!doctype html><title>fixture configurator</title>', $utf8)
    [IO.File]::WriteAllText((Join-Path $Root 'usr/share/mios/portal/home.js'), '// fixture portal', $utf8)
}
function Test-RepoPartitionCopies {
    param([string]$RepoDir, [string]$SourceRoot, [string]$Launcher)
    $html = Join-Path $RepoDir 'mios.html'
    $portal = Join-Path $RepoDir 'portal/home.js'
    return [ordered]@{
        'mios.toml' = (Test-Path -LiteralPath (Join-Path $RepoDir 'mios.toml') -PathType Leaf)
        'mios.html' = ((Test-Path -LiteralPath $html -PathType Leaf) -and (Get-FileHash -LiteralPath $html).Hash -eq (Get-FileHash -LiteralPath (Join-Path $SourceRoot 'usr/share/mios/configurator/mios.html')).Hash)
        'portal' = ((Test-Path -LiteralPath $portal -PathType Leaf) -and (Get-FileHash -LiteralPath $portal).Hash -eq (Get-FileHash -LiteralPath (Join-Path $SourceRoot 'usr/share/mios/portal/home.js')).Hash)
        'launcher' = (Test-Path -LiteralPath (Join-Path $RepoDir "field/$Launcher") -PathType Leaf)
    }
}
$fixtureSourceRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('mios-source-fixture-' + [guid]::NewGuid().ToString('N'))
New-TestSourceRoot -Root $fixtureSourceRoot

$passedCount = 0
$failedCount = 0

function Assert-Condition {
    param(
        [string]$TestName,
        [bool]$Condition,
        [string]$Details = ""
    )
    if ($Condition) {
        Write-Host "  [+] PASS: $TestName" -ForegroundColor Green
        $script:passedCount++
    } else {
        Write-Host "  [!] FAIL: $TestName" -ForegroundColor Red
        if ($Details) {
            Write-Host "      Details: $Details" -ForegroundColor Yellow
        }
        $script:failedCount++
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  MiOS-Field OCI Staging & Field Verification Tests (task_239) " -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

# -------------------------------------------------------------------------
# Test Suite 1: Positive Control -- Large Removable Media (>= 512 GB)
# -------------------------------------------------------------------------
Write-Host "`n[Suite 1] Positive Control: Large disk (>= 512GB) stages Repo + Data + OCI Layout" -ForegroundColor Yellow
$tempDrive1 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_large_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $tempDrive1
Initialize-TestRepoDirs -Root $tempDrive1

try {
    $res1 = Invoke-MiOSFieldStage -DriveLetter $tempDrive1 -SimulatedDiskSizeGB 512 -SimulatedFreeSpaceGB 100 -ArchivePath $fixtureArchive -Extract -SourceRoot $fixtureSourceRoot
    Assert-Condition "Stage returns success ($res1)" ($res1 -eq $true)
    Assert-Condition "Global LASTEXITCODE is 0" ($global:LASTEXITCODE -eq 0)

    # Verify MiOS-Repo shadow config
    $repoDir = Join-Path $tempDrive1 "MiOS-Repo"
    Assert-Condition "MiOS-Repo directory exists" (Test-Path -LiteralPath $repoDir)
    Assert-Condition "MiOS-Repo/mios.toml exists" (Test-Path -LiteralPath (Join-Path $repoDir "mios.toml"))
    Assert-Condition "MiOS-Repo/repos exists" (Test-Path -LiteralPath (Join-Path $repoDir "repos"))

    # Verify MiOS-Data bulk store
    $dataDir = Join-Path $tempDrive1 "MiOS-Data"
    $imagesDir = Join-Path $dataDir "images"
    $modelsDir = Join-Path $dataDir "models"
    $stagedTar = Join-Path $imagesDir "mios-latest.tar"
    $manifestPath = Join-Path $dataDir "manifest.json"

    Assert-Condition "MiOS-Data directory exists on 512GB+ disk" (Test-Path -LiteralPath $dataDir)
    Assert-Condition "MiOS-Data/images exists" (Test-Path -LiteralPath $imagesDir)
    Assert-Condition "MiOS-Data/models exists" (Test-Path -LiteralPath $modelsDir)
    Assert-Condition "Staged OCI archive (mios-latest.tar) exists" (Test-Path -LiteralPath $stagedTar)
    Assert-Condition "Staged OCI archive size > 0" ((Get-Item -LiteralPath $stagedTar).Length -gt 0)

    # Verify extracted OCI Image Layout
    $extractDir = Join-Path $imagesDir "extracted"
    Assert-Condition "OCI extracted directory exists" (Test-Path -LiteralPath $extractDir)
    Assert-Condition "Extracted oci-layout exists" (Test-Path -LiteralPath (Join-Path $extractDir "oci-layout"))
    Assert-Condition "Extracted index.json exists" (Test-Path -LiteralPath (Join-Path $extractDir "index.json"))
    Assert-Condition "Extracted blobs directory exists" (Test-Path -LiteralPath (Join-Path $extractDir "blobs"))

    # Models come from var/lib/mios/vllm/model; the stale usr/share copy is not staged.
    # The .ps1 stager validates the archive with tar.exe, so this only runs where it exists.
    if (Get-Command tar.exe -ErrorAction SilentlyContinue) {
        $stagedCfg = Join-Path $modelsDir 'config.json'
        Assert-Condition "ps1 stage takes config.json from var/lib/mios/vllm/model" ((Test-Path -LiteralPath $stagedCfg) -and (Get-Content -LiteralPath $stagedCfg -Raw) -match 'var-lib')
        Assert-Condition "ps1 stage takes model.safetensors from var/lib/mios/vllm/model" (Test-Path -LiteralPath (Join-Path $modelsDir 'model.safetensors'))
        Assert-Condition "ps1 stage skips the usr/share fallback when var/lib exists" (-not (Test-Path -LiteralPath (Join-Path $modelsDir 'stale-only.safetensors')))
    } else {
        Write-Host "  [-] UNRUN: ps1 model-source checks need tar.exe (the .ps1 archive validator)" -ForegroundColor DarkYellow
    }

    # Verify manifest.json
    Assert-Condition "MiOS-Data/manifest.json exists" (Test-Path -LiteralPath $manifestPath)
    if (Test-Path -LiteralPath $manifestPath) {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        Assert-Condition "manifest.json has gate_passed=true" ($manifest.gate_passed -eq $true)
        Assert-Condition "manifest.json specifies disk_size_gb=512" ($manifest.disk_size_gb -eq 512)
        Assert-Condition "manifest.json has oci_archive with sha256" (-not [string]::IsNullOrEmpty($manifest.oci_archive.sha256))
        Assert-Condition "manifest.json has oci_archive.extracted=true" ($manifest.oci_archive.extracted -eq $true)
    }

    # Verify media layout check
    $verifyPass = Invoke-MiOSFieldVerify -DriveLetter $tempDrive1 -MinDiskGB 512
    Assert-Condition "Invoke-MiOSFieldVerify passes on valid 512GB media" ($verifyPass -eq $true)
} finally {
    if (Test-Path -LiteralPath $tempDrive1) {
        Remove-Item -LiteralPath $tempDrive1 -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------------
# Test Suite 2: Positive Control -- Small Removable Media (< 512 GB)
# -------------------------------------------------------------------------
Write-Host "`n[Suite 2] Positive Control: Small disk (< 512GB) stages Repo and SKIPS MiOS-Data per task_239" -ForegroundColor Yellow
$tempDrive2 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_small_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $tempDrive2
Initialize-TestRepoDirs -Root $tempDrive2

try {
    $res2 = Invoke-MiOSFieldStage -DriveLetter $tempDrive2 -SimulatedDiskSizeGB 64 -SimulatedFreeSpaceGB 30 -SourceRoot $fixtureSourceRoot
    Assert-Condition "Stage returns success on small disk ($res2)" ($res2 -eq $true)
    Assert-Condition "Global LASTEXITCODE is 0" ($global:LASTEXITCODE -eq 0)

    # Verify MiOS-Repo shadow config
    $repoDir2 = Join-Path $tempDrive2 "MiOS-Repo"
    Assert-Condition "MiOS-Repo directory exists on small stick" (Test-Path -LiteralPath $repoDir2)
    Assert-Condition "MiOS-Repo/mios.toml exists on small stick" (Test-Path -LiteralPath (Join-Path $repoDir2 "mios.toml"))
    # ADR-0008 D4: the config brain also carries the configurator, the Portal and the launcher.
    $copies2 = Test-RepoPartitionCopies -RepoDir $repoDir2 -SourceRoot $fixtureSourceRoot -Launcher 'MiOS-Field.ps1'
    foreach ($k in $copies2.Keys) { Assert-Condition "ps1 stage: MiOS-Repo carries $k" $copies2[$k] }

    # task_239 Core Invariant: MiOS-Data MUST be skipped on small disks
    $dataDir2 = Join-Path $tempDrive2 "MiOS-Data"
    $dataAbsent = -not (Test-Path -LiteralPath $dataDir2)
    Assert-Condition "task_239 Invariant: MiOS-Data is SKIPPED on <512GB disk" $dataAbsent

    # Verify media layout check
    $verifySmall = Invoke-MiOSFieldVerify -DriveLetter $tempDrive2 -MinDiskGB 512 -SimulatedDiskSizeGB 64
    Assert-Condition "Invoke-MiOSFieldVerify passes on valid small media layout" ($verifySmall -eq $true)
} finally {
    if (Test-Path -LiteralPath $tempDrive2) {
        Remove-Item -LiteralPath $tempDrive2 -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------------
# Test Suite 3: Negative Control -- Invalid / Non-Existent Target Media
# -------------------------------------------------------------------------
Write-Host "`n[Suite 3] Negative Control: Invalid / Non-Existent Media aborts with explicit error" -ForegroundColor Yellow
$nonExistentPath = "Z:\NonExistentDrive_T261_" + [System.Guid]::NewGuid().ToString("N")
$errOutput1 = $null

$res3 = Invoke-MiOSFieldStage -DriveLetter $nonExistentPath -ErrorVariable errOutput1 2>$null
Assert-Condition "Stage returns failure ($res3 = false)" ($res3 -eq $false)
Assert-Condition "Global LASTEXITCODE is non-zero (1)" ($global:LASTEXITCODE -eq 1)

$layoutCheckBad = Test-MiOSMediaLayout -TargetPath $nonExistentPath 2>$null
Assert-Condition "Test-MiOSMediaLayout returns false for non-existent path" ($layoutCheckBad -eq $false)

# -------------------------------------------------------------------------
# Test Suite 4: Negative Control -- Insufficient Disk Space
# -------------------------------------------------------------------------
Write-Host "`n[Suite 4] Negative Control: Insufficient disk space aborts cleanly with explicit error" -ForegroundColor Yellow
$tempDrive4 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_nospace_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $tempDrive4

try {
    # Simulate 512GB total drive but only 0.2GB free (less than 10GB required)
    $res4 = Invoke-MiOSFieldStage -DriveLetter $tempDrive4 -SimulatedDiskSizeGB 512 -SimulatedFreeSpaceGB 0.2 2>$null
    Assert-Condition "Stage returns failure when space is insufficient ($res4 = false)" ($res4 -eq $false)
    Assert-Condition "Global LASTEXITCODE is non-zero (1) on insufficient space" ($global:LASTEXITCODE -eq 1)

    # MiOS-Data should not have been created
    $dataDir4 = Join-Path $tempDrive4 "MiOS-Data"
    Assert-Condition "MiOS-Data was NOT created due to space abort" (-not (Test-Path -LiteralPath $dataDir4))
} finally {
    if (Test-Path -LiteralPath $tempDrive4) {
        Remove-Item -LiteralPath $tempDrive4 -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------------
# Test Suite 5: Negative Control -- Corrupted OCI Archive Extraction
# -------------------------------------------------------------------------
Write-Host "`n[Suite 5] Negative Control: Corrupted / invalid OCI archive fails layout verification" -ForegroundColor Yellow
$corruptedTar = Join-Path ([System.IO.Path]::GetTempPath()) ("corrupted_oci_" + [System.Guid]::NewGuid().ToString("N") + ".tar")
$corruptedExtract = Join-Path ([System.IO.Path]::GetTempPath()) ("corrupted_extract_" + [System.Guid]::NewGuid().ToString("N"))

try {
    # Create invalid tar (arbitrary text payload missing oci-layout and index.json)
    $tempBogusDir = Join-Path ([System.IO.Path]::GetTempPath()) ("bogus_src_" + [System.Guid]::NewGuid().ToString("N"))
    $null = New-Item -ItemType Directory -Force -Path $tempBogusDir
    "this is not an oci archive" | Out-File -FilePath (Join-Path $tempBogusDir "not-oci.txt") -Encoding ascii
    if (Get-Command tar.exe -ErrorAction SilentlyContinue) {
        & tar.exe -cf $corruptedTar -C $tempBogusDir not-oci.txt 2>&1 | Out-Null
    } else {
        [System.IO.File]::WriteAllText($corruptedTar, "corrupted tar bytes")
    }
    Remove-Item -LiteralPath $tempBogusDir -Recurse -Force -ErrorAction SilentlyContinue

    $extractRes = Expand-MiOSOCIImage -ArchiveFilePath $corruptedTar -DestinationPath $corruptedExtract 2>$null
    Assert-Condition "Expand-MiOSOCIImage fails on corrupted archive ($extractRes = false)" ($extractRes -eq $false)
    Assert-Condition "Global LASTEXITCODE is non-zero (1) on corrupted archive" ($global:LASTEXITCODE -eq 1)
} finally {
    if (Test-Path -LiteralPath $corruptedTar) { Remove-Item -LiteralPath $corruptedTar -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $corruptedExtract) { Remove-Item -LiteralPath $corruptedExtract -Recurse -Force -ErrorAction SilentlyContinue }
}

# -------------------------------------------------------------------------
# Test Suite 6: Canonical Field CLI Invocation
# -------------------------------------------------------------------------
Write-Host "`n[Suite 6] Canonical Field CLI Invocation" -ForegroundColor Yellow
$tempDrive6 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_cli_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $tempDrive6
Initialize-TestRepoDirs -Root $tempDrive6

try {
    $cliScript = Join-Path $PSScriptRoot "..\field\MiOS-Field.ps1"
    Assert-Condition "field/MiOS-Field.ps1 exists" (Test-Path -LiteralPath $cliScript)

    # Test field/MiOS-Field.ps1 stage with -NoElevate
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $cliScript stage -DriveLetter $tempDrive6 -SimulatedDiskSizeGB 512 -SimulatedFreeSpaceGB 50 -ArchivePath $fixtureArchive -NoElevate 2>&1 | Out-Null
    Assert-Condition "field/MiOS-Field.ps1 stage executed with exit code 0" ($LASTEXITCODE -eq 0)

    # Test field/MiOS-Field.ps1 verify
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $cliScript verify -DriveLetter $tempDrive6 -MinDiskGB 512 2>&1 | Out-Null
    Assert-Condition "field/MiOS-Field.ps1 verify executed with exit code 0" ($LASTEXITCODE -eq 0)
} finally {
    if (Test-Path -LiteralPath $tempDrive6) {
        Remove-Item -LiteralPath $tempDrive6 -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------------
# Test Suite 7: Canonical installation/mios-install.ps1 Invocation (task_3411)
# -------------------------------------------------------------------------
Write-Host "`n[Suite 7] Canonical installation/mios-install.ps1 Invocation (task_3411)" -ForegroundColor Yellow
$tempDrive7 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_install_" + [System.Guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Force -Path $tempDrive7
Initialize-TestRepoDirs -Root $tempDrive7

try {
    $installScript = Join-Path $PSScriptRoot "..\installation\mios-install.ps1"
    Assert-Condition "installation/mios-install.ps1 exists" (Test-Path -LiteralPath $installScript)

    # Test mios-install.ps1 stage with -Unattended
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $installScript -Target stage -DriveLetter $tempDrive7 -SimulatedDiskSizeGB 512 -SimulatedFreeSpaceGB 50 -ArchivePath $fixtureArchive -Unattended 2>&1 | Out-Null
    Assert-Condition "installation/mios-install.ps1 stage executed with exit code 0" ($LASTEXITCODE -eq 0)

    # Test mios-install.ps1 verify
    & pwsh -NoProfile -ExecutionPolicy Bypass -File $installScript -Target verify -DriveLetter $tempDrive7 -MinDiskGB 512 -Unattended 2>&1 | Out-Null
    Assert-Condition "installation/mios-install.ps1 verify executed with exit code 0" ($LASTEXITCODE -eq 0)

    # Verify media layout
    $layoutOk = Test-MiosMediaLayout -TargetPath $tempDrive7
    Assert-Condition "Test-MiosMediaLayout passes for installation/mios-install.ps1 staged media" ($layoutOk -eq $true)
} finally {
    if (Test-Path -LiteralPath $tempDrive7) {
        Remove-Item -LiteralPath $tempDrive7 -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# -------------------------------------------------------------------------
# Test Suite 8: Offline model provision + Linux launcher verb parity (field-gap rows 2, 9)
# -------------------------------------------------------------------------
Write-Host "`n[Suite 8] Provision lands verified weights under var/lib/mios/vllm/model; MiOS-Field.sh rejects unknown verbs" -ForegroundColor Yellow
function New-TestModelDrive {
    param([string]$Root, [switch]$BadHash)
    $models = Join-Path $Root 'MiOS-Data/models'
    $null = New-Item -ItemType Directory -Force -Path $models
    $catalog = @()
    foreach ($entry in @(@{ n = 'config.json'; t = '{"architectures":["FixtureForCausalLM"]}' }, @{ n = 'model.safetensors'; t = ('fixture-weights-' + [guid]::NewGuid().ToString('N')) })) {
        $path = Join-Path $models $entry.n
        [IO.File]::WriteAllText($path, $entry.t, [Text.UTF8Encoding]::new($false))
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLower()
        if ($BadHash) { $hash = ('0' * 64) }
        $catalog += [ordered]@{ name = $entry.n; size_bytes = (Get-Item -LiteralPath $path).Length; sha256 = $hash }
    }
    $inventory = [ordered]@{ staged_count = $catalog.Count; catalog = $catalog } | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText((Join-Path $models 'models.json'), $inventory, [Text.UTF8Encoding]::new($false))
    return $models
}
function Test-ProvisionedModels {
    param([string]$SourceDir, [string]$TargetDir)
    foreach ($name in @('config.json', 'model.safetensors')) {
        $dst = Join-Path $TargetDir $name
        if (-not (Test-Path -LiteralPath $dst -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath (Join-Path $SourceDir $name) -Algorithm SHA256).Hash) { return $false }
    }
    return $true
}
$suite8 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_provision_" + [System.Guid]::NewGuid().ToString("N"))
$savedDestDir = $env:DESTDIR
try {
    $bashCmd = Get-Command bash -ErrorAction SilentlyContinue
    $fieldSh = Join-Path $PSScriptRoot "..\field\MiOS-Field.sh"
    $driveOk = Join-Path $suite8 'drive-ok'
    $driveBad = Join-Path $suite8 'drive-bad'
    $srcOk = New-TestModelDrive -Root $driveOk
    $null = New-TestModelDrive -Root $driveBad -BadHash

    # psm1: default target under the -Root override.
    $psRoot = Join-Path $suite8 'ps-root'
    $psRes = Invoke-MiOSFieldProvision -DriveLetter $driveOk -Root $psRoot 6>$null
    $psTarget = Join-Path $psRoot 'var/lib/mios/vllm/model'
    Assert-Condition "psm1 provision returns success" ($psRes -eq $true)
    Assert-Condition "psm1 provision lands hash-identical weights under var/lib/mios/vllm/model" (Test-ProvisionedModels -SourceDir $srcOk -TargetDir $psTarget)
    Assert-Condition "psm1 provision writes nothing under read-only usr/share" (-not (Test-Path -LiteralPath (Join-Path $psRoot 'usr')))
    $psBadRoot = Join-Path $suite8 'ps-bad-root'
    $psBad = Invoke-MiOSFieldProvision -DriveLetter $driveBad -Root $psBadRoot 6>$null
    Assert-Condition "psm1 provision refuses a sha256 mismatch and copies nothing" ($psBad -eq $false -and -not (Test-Path -LiteralPath $psBadRoot))

    if (-not $bashCmd) {
        Assert-Condition "bash available for MiOS-Field.sh checks" $false "bash not on PATH"
    } else {
        # field.sh: default target under DESTDIR.
        $shRoot = Join-Path $suite8 'sh-root'
        $env:DESTDIR = $shRoot
        & bash $fieldSh provision $driveOk *>$null
        $shRc = $LASTEXITCODE
        Assert-Condition "MiOS-Field.sh provision exits 0 ($shRc)" ($shRc -eq 0)
        Assert-Condition "MiOS-Field.sh provision lands hash-identical weights under var/lib/mios/vllm/model" (Test-ProvisionedModels -SourceDir $srcOk -TargetDir (Join-Path $shRoot 'var/lib/mios/vllm/model'))
        Assert-Condition "MiOS-Field.sh provision writes nothing under read-only usr/share" (-not (Test-Path -LiteralPath (Join-Path $shRoot 'usr')))
        $shBadRoot = Join-Path $suite8 'sh-bad-root'
        $env:DESTDIR = $shBadRoot
        & bash $fieldSh provision $driveBad *>$null
        $shBadRc = $LASTEXITCODE
        Assert-Condition "MiOS-Field.sh provision refuses a sha256 mismatch and copies nothing ($shBadRc)" ($shBadRc -ne 0 -and -not (Test-Path -LiteralPath $shBadRoot))
        $env:DESTDIR = $savedDestDir

        # Launcher verbs against a copied tree whose installer is a recording stub.
        $tree = Join-Path $suite8 'tree'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $tree 'field/lib'), (Join-Path $tree 'installation')
        Copy-Item -LiteralPath $fieldSh -Destination (Join-Path $tree 'field/MiOS-Field.sh')
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\field\lib\field.sh') -Destination (Join-Path $tree 'field/lib/field.sh')
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\installation\mios-common.sh') -Destination (Join-Path $tree 'installation/mios-common.sh')
        $marker = Join-Path $suite8 'installer-ran.txt'
        [IO.File]::WriteAllText((Join-Path $tree 'installation/mios-install.sh'), ("#!/usr/bin/env bash`nprintf '%s\n' `"`$*`" >> '" + $marker + "'`n"), [Text.UTF8Encoding]::new($false))
        $treeSh = Join-Path $tree 'field/MiOS-Field.sh'

        $bogusErr = & bash $treeSh bogus-verb 2>&1 | Out-String
        $bogusRc = $LASTEXITCODE
        Assert-Condition "MiOS-Field.sh bogus-verb exits non-zero ($bogusRc)" ($bogusRc -ne 0)
        Assert-Condition "MiOS-Field.sh bogus-verb prints usage with the verb list" ($bogusErr -match 'Unknown verb: bogus-verb' -and $bogusErr -match 'Valid verbs: flash, live, stage')
        Assert-Condition "MiOS-Field.sh bogus-verb never runs installation/mios-install.sh" (-not (Test-Path -LiteralPath $marker))

        & bash $treeSh wsl 2>&1 | Out-Null
        $wslRc = $LASTEXITCODE
        Assert-Condition "MiOS-Field.sh wsl is a Windows-only error, non-zero, no installer ($wslRc)" ($wslRc -ne 0 -and -not (Test-Path -LiteralPath $marker))

        & bash $treeSh flash --dry-run 2>&1 | Out-Null
        $flashRc = $LASTEXITCODE
        $ran = if (Test-Path -LiteralPath $marker) { (Get-Content -LiteralPath $marker -Raw).Trim() } else { '' }
        Assert-Condition "MiOS-Field.sh flash hands 'flash' to the installer like MiOS-Field.ps1 ($flashRc, '$ran')" ($flashRc -eq 0 -and $ran -ceq 'flash --dry-run')
    }
} finally {
    $env:DESTDIR = $savedDestDir
    if (Test-Path -LiteralPath $suite8) { Remove-Item -LiteralPath $suite8 -Recurse -Force -ErrorAction SilentlyContinue }
}

# -------------------------------------------------------------------------
# Test Suite 9: mios-common.sh stage sources (field-gap rows 7, 9) + MiOS-Field.bat helper path
# -------------------------------------------------------------------------
Write-Host "`n[Suite 9] mios-common.sh stages models from var/lib/mios/vllm/model and fills MiOS-Repo; .bat helper path is tracked" -ForegroundColor Yellow
$suite9 = Join-Path ([System.IO.Path]::GetTempPath()) ("mios_test_shstage_" + [System.Guid]::NewGuid().ToString("N"))
try {
    if (-not (Get-Command bash -ErrorAction SilentlyContinue)) {
        Assert-Condition "bash available for mios-common.sh stage checks" $false "bash not on PATH"
    } else {
        $commonSh = (Resolve-Path (Join-Path $PSScriptRoot '..\installation\mios-common.sh')).Path
        $drive9 = Join-Path $suite9 'drive'
        $null = New-Item -ItemType Directory -Force -Path $drive9
        Initialize-TestRepoDirs -Root $drive9
        $stageOut = & bash -c 'source "$1" && invoke_mios_stage "$2" --simulated-disk-gb 512 --simulated-free-gb 100 --archive "$3" --source-root "$4"' _ $commonSh $drive9 $fixtureArchive $fixtureSourceRoot 2>&1 | Out-String
        $stageRc = $LASTEXITCODE
        Assert-Condition "mios-common.sh invoke_mios_stage exits 0 ($stageRc)" ($stageRc -eq 0) $stageOut
        $models9 = Join-Path $drive9 'MiOS-Data/models'
        $cfg9 = Join-Path $models9 'config.json'
        Assert-Condition "sh stage takes config.json from var/lib/mios/vllm/model, not the stale usr/share copy" ((Test-Path -LiteralPath $cfg9) -and (Get-FileHash -LiteralPath $cfg9).Hash -eq (Get-FileHash -LiteralPath (Join-Path $fixtureSourceRoot 'var/lib/mios/vllm/model/config.json')).Hash)
        Assert-Condition "sh stage takes model.safetensors from var/lib/mios/vllm/model" (Test-Path -LiteralPath (Join-Path $models9 'model.safetensors'))
        Assert-Condition "sh stage skips the usr/share fallback when var/lib exists" (-not (Test-Path -LiteralPath (Join-Path $models9 'stale-only.safetensors')))
        $inv9 = if (Test-Path -LiteralPath (Join-Path $models9 'models.json')) { Get-Content -LiteralPath (Join-Path $models9 'models.json') -Raw | ConvertFrom-Json } else { $null }
        Assert-Condition "sh stage models.json lists exactly the var/lib weights" ($inv9 -and (@($inv9.catalog.name) -join ',') -ceq 'config.json,model.safetensors')
        $copies9 = Test-RepoPartitionCopies -RepoDir (Join-Path $drive9 'MiOS-Repo') -SourceRoot $fixtureSourceRoot -Launcher 'MiOS-Field.sh'
        foreach ($k in $copies9.Keys) { Assert-Condition "sh stage: MiOS-Repo carries $k" $copies9[$k] }

        # An old host (no var/lib model yet) still stages from usr/share/mios/vllm/model.
        $oldRoot = Join-Path $suite9 'old-host'
        New-TestSourceRoot -Root $oldRoot
        Remove-Item -LiteralPath (Join-Path $oldRoot 'var') -Recurse -Force
        $driveOld = Join-Path $suite9 'drive-old'
        $null = New-Item -ItemType Directory -Force -Path $driveOld
        Initialize-TestRepoDirs -Root $driveOld
        & bash -c 'source "$1" && invoke_mios_stage "$2" --simulated-disk-gb 512 --simulated-free-gb 100 --archive "$3" --source-root "$4"' _ $commonSh $driveOld $fixtureArchive $oldRoot *>$null
        $oldRc = $LASTEXITCODE
        Assert-Condition "sh stage on an old host falls back to usr/share/mios/vllm/model ($oldRc)" ($oldRc -eq 0 -and (Test-Path -LiteralPath (Join-Path $driveOld 'MiOS-Data/models/stale-only.safetensors')))
    }

    # installation/MiOS-Field.bat runs the SystemRescue version probe from a tracked file.
    $batPath = Join-Path $PSScriptRoot '..\installation\MiOS-Field.bat'
    $probeLine = Get-Content -LiteralPath $batPath | Where-Object { $_ -match 'get_sysrescue_ver\.ps1' } | Select-Object -First 1
    $probeRel = if ($probeLine -match '"%~dp0([^"]*get_sysrescue_ver\.ps1)"') { $Matches[1] } else { '' }
    $repoTop = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $probeAbs = if ($probeRel) { [IO.Path]::GetFullPath((Join-Path (Join-Path $repoTop 'installation') ($probeRel -replace '\\', '/'))) } else { '' }
    $tracked = @(& git -C $repoTop ls-files) | ForEach-Object { [IO.Path]::GetFullPath((Join-Path $repoTop $_)) }
    Assert-Condition "MiOS-Field.bat get_sysrescue_ver.ps1 path resolves to a tracked file ('$probeRel')" ($probeAbs -and ($tracked -contains $probeAbs))
} finally {
    if (Test-Path -LiteralPath $suite9) { Remove-Item -LiteralPath $suite9 -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`n==========================================================" -ForegroundColor Cyan
Write-Host "  Test Summary: Passed = $passedCount, Failed = $failedCount" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
if (Test-Path -LiteralPath $fixtureArchive) { Remove-Item -LiteralPath $fixtureArchive -Force }
if (Test-Path -LiteralPath $fixtureSourceRoot) { Remove-Item -LiteralPath $fixtureSourceRoot -Recurse -Force }

if ($failedCount -gt 0) {
    exit 1
} else {
    exit 0
}
