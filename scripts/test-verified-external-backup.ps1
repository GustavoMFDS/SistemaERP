#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Join-Path ([IO.Path]::GetTempPath()) ('esterium-backup-test-' + [Guid]::NewGuid().ToString('N'))
$srcDir = Join-Path $root 'source'
$destDir = Join-Path $root 'external-synthetic'
try {
    [IO.Directory]::CreateDirectory($srcDir) | Out-Null
    [IO.Directory]::CreateDirectory($destDir) | Out-Null
    $source = Join-Path $srcDir 'esterium-synthetic.dump'
    [IO.File]::WriteAllBytes($source, [byte[]](0..255))
    $originalHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant()
    $helper = Join-Path $PSScriptRoot 'copy-verified-external-backup.ps1'
    & $helper -SourceDump $source -DestinationDir $destDir | Out-Null
    $target = Join-Path $destDir 'esterium-synthetic.dump'
    $targetHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($targetHash -ne $originalHash) {
        throw 'Copied archive hash differs from source'
    }
    $checksumPath = "$target.sha256"
    if (-not (Test-Path -LiteralPath $checksumPath)) {
        throw 'External backup checksum sidecar missing'
    }
    $expectedSidecar = "$originalHash  esterium-synthetic.dump"
    if ((Get-Content -LiteralPath $checksumPath -Raw).Trim() -ne $expectedSidecar) {
        throw 'External backup checksum sidecar incorrect'
    }
    # Never permit a second backup to replace an existing verified archive.
    $rejected = $false
    try {
        & $helper -SourceDump $source -DestinationDir $destDir | Out-Null
    } catch {
        $rejected = $_.Exception.Message -match 'already exists'
    }
    if (-not $rejected) { throw 'External backup overwrite was not blocked' }
    if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -ne $originalHash) {
        throw 'Existing verified external archive changed after duplicate request'
    }
    $empty = Join-Path $srcDir 'empty.dump'
    [IO.File]::WriteAllBytes($empty, [byte[]]@())
    $rejected = $false
    try {
        & $helper -SourceDump $empty -DestinationDir $destDir | Out-Null
    } catch {
        $rejected = $_.Exception.Message -match 'nonempty'
    }
    if (-not $rejected) { throw 'Empty dump was not rejected' }
    # Existing files AND directories at either final path must remain intact.
    foreach ($kind in @('dump-directory','sidecar-directory','sidecar-file','dump-file')) {
        $collisionDest = Join-Path $root ('collision-' + $kind)
        [IO.Directory]::CreateDirectory($collisionDest) | Out-Null
        $collisionTarget = Join-Path $collisionDest 'esterium-synthetic.dump'
        $occupied = if ($kind.StartsWith('sidecar-')) { "$collisionTarget.sha256" } else { $collisionTarget }
        $marker = $occupied
        if ($kind.EndsWith('-directory')) {
            [IO.Directory]::CreateDirectory($occupied) | Out-Null
            $marker = Join-Path $occupied 'preserve.txt'
        }
        [IO.File]::WriteAllText($marker,'preserve-exactly')
        $before = @(Get-ChildItem -LiteralPath $collisionDest -Force -Recurse | ForEach-Object FullName | Sort-Object)
        $denied = $false
        try { & $helper -SourceDump $source -DestinationDir $collisionDest | Out-Null }
        catch { $denied = $_.Exception.Message -match 'already exists' }
        if (-not $denied -or [IO.File]::ReadAllText($marker) -cne 'preserve-exactly') {
            throw 'External occupied path was not preserved.'
        }
        $after = @(Get-ChildItem -LiteralPath $collisionDest -Force -Recurse | ForEach-Object FullName | Sort-Object)
        if (Compare-Object $before $after) { throw 'External collision left unexpected entries.' }
    }
    # Test exact native publication semantics in a disposable directory.
    # This does not simulate a full concurrent SMB operation.
    $raceSource = Join-Path $root 'native-move-staged'
    $raceTarget = Join-Path $root 'native-move-occupied'
    [IO.File]::WriteAllText($raceSource,'staged')
    [IO.Directory]::CreateDirectory($raceTarget) | Out-Null
    $denied = $false
    try { [IO.File]::Move($raceSource,$raceTarget) }
    catch [IO.IOException] { $denied = $true }
    if (-not $denied -or [IO.File]::ReadAllText($raceSource) -cne 'staged' -or
        @(Get-ChildItem -LiteralPath $raceTarget -Force).Count) {
        throw 'Exact native move did not preserve directory collision.'
    }
    Write-Output 'PASS: external exact-path publication refuses occupied dump/sidecar paths and verifies final sidecar'
    Write-Output 'PASS: external backup helper stages, verifies, refuses overwrite and rejects empty archives'
} finally {
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
