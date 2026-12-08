#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:OS -ne 'Windows_NT') {
    throw 'Upgrade simulation requires a disposable GitHub-hosted Windows CI runner.'
}
$guid = [Guid]::NewGuid().ToString('N')
$root = Join-Path $env:RUNNER_TEMP "esterium-upgrade-fixture-$guid"
$installed = Join-Path $env:ProgramFiles "EsteriumUpgradeFixture-$guid"
$candidate = Join-Path $root 'candidate'
$backupDir = Join-Path $root 'backup-local'
$external = Join-Path $root 'backup-other-host-synthetic'
$plan = Join-Path $PSScriptRoot 'plan-esterium-windows-upgrade.ps1'
$manifestWriter = Join-Path $PSScriptRoot 'write-esterium-bundle-manifest.ps1'
$global:ESTERIUM_UPGRADE_CI_SERVICE_STATE = 'Stopped'
$global:ESTERIUM_UPGRADE_CI_TASK_STATE = 'Disabled'
$global:ESTERIUM_UPGRADE_CI_EXE = Join-Path $installed 'esterium-server.exe'
$rollbackFixture = ''
$rollbackAfterRestore = ''
function Get-CimInstance {
    [CmdletBinding()]
    param([string]$ClassName, [string]$Filter)
    if ($ClassName -ne 'Win32_Service' -or $Filter -ne "Name='EsteriumERP'") {
        throw 'Unexpected service inspection.'
    }
    return [PSCustomObject]@{
        PathName=('"'+$global:ESTERIUM_UPGRADE_CI_EXE+'"')
        State=$global:ESTERIUM_UPGRADE_CI_SERVICE_STATE
    }
}
function Get-ScheduledTask {
    [CmdletBinding()]
    param([string]$TaskName)
    if ($TaskName -ne 'EsteriumERP-Backup') { throw 'Unexpected scheduled task inspection.' }
    return [PSCustomObject]@{State=$global:ESTERIUM_UPGRADE_CI_TASK_STATE}
}
function Write-FixtureBundle([string]$path, [int]$migrationCount, [string]$serverText) {
    [IO.Directory]::CreateDirectory((Join-Path $path 'web')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $path 'migrations')) | Out-Null
    [IO.Directory]::CreateDirectory((Join-Path $path 'tools')) | Out-Null
    [IO.File]::WriteAllText((Join-Path $path 'esterium-server.exe'), $serverText)
    [IO.File]::WriteAllText((Join-Path $path 'web\index.html'), 'synthetic UI, not executable')
    [IO.File]::WriteAllText((Join-Path $path 'README_LOCAL.md'), 'Synthetic CI-only bundle.')
    foreach ($tool in @(
        'register-esterium-windows-service.ps1',
        'provision-esterium-app-secrets.ps1',
        'verify-esterium-bundle.ps1',
        'postgres-daily-backup.ps1',
        'copy-verified-external-backup.ps1',
        'check-esterium-backup-integrity.ps1',
        'run-esterium-scheduled-backup.ps1',
        'register-esterium-backup-task.ps1',
        'check-esterium-lan-rotation-baseline.ps1',
        'rotate-esterium-lan-https.ps1',
        'plan-esterium-backup-config.ps1',
        'provision-esterium-backup-config.ps1',
        'check-esterium-windows-host.ps1',
        'unregister-esterium-windows-service.ps1',
        'check-esterium-local-dependencies.ps1',
        'check-esterium-installed-dependencies.ps1',
        'check-esterium-lan-terminal.ps1',
        'plan-esterium-windows-upgrade.ps1',
        'plan-esterium-local-setup.ps1',
        'install-esterium-local.ps1',
        'apply-esterium-app-update.ps1',
        'restore-esterium-app-version.ps1',
        'check-esterium-signed-release.ps1',
        'check-esterium-offline-dependency-packages.ps1',
        'provision-esterium-garnet-config.ps1',
        'provision-esterium-postgres-optionfile.ps1',
        'prepare-esterium-local-dependency-configs.ps1',
        'install-esterium-local-dependencies.ps1',
        'provision-esterium-dependency-bootstrap.ps1',
    'setup-esterium-local-dependencies.ps1',
        'check-esterium-postgres-tls-policy.ps1',
        'provision-esterium-postgres-tls-policy.ps1',
        'stage-esterium-postgres-tls.ps1',
        'initialize-esterium-postgres-app-db.ps1',
        'bootstrap-esterium-local-schema.ps1',
        'stage-esterium-approved-windows-release.ps1',
        'probe-esterium-local-first-run.ps1',
        'activate-esterium-local-first-install.ps1',
        'repair-esterium-local-install.ps1',
        'uninstall-esterium-local-app.ps1',
        'finish-esterium-local-first-install.ps1',
        'install-esterium-local-complete.ps1',
        'apply-esterium-initial-schema.ps1',
        'bootstrap-esterium-first-admin.ps1',
        'provision-esterium-homologation-fixture.ps1'
    )) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $tool) -Destination (Join-Path $path 'tools') -ErrorAction Stop
    }
    [IO.File]::WriteAllText((Join-Path $path 'tools\esterium-migrate.exe'), 'synthetic migrate stub never executed')
    [IO.File]::WriteAllText((Join-Path $path 'tools\esterium-pg-tls-certgen.exe'), 'synthetic migrate stub never executed')
    [IO.File]::WriteAllText((Join-Path $path 'tools\esterium-lan-tls-preflight.exe'), 'synthetic migrate stub never executed')
    [IO.File]::WriteAllText((Join-Path $path 'tools\esterium-bootstrap-admin.exe'), 'synthetic admin bootstrap stub never executed')
    [IO.File]::WriteAllText((Join-Path $path 'tools\esterium-provision-homologation.exe'), 'synthetic homologation stub never executed')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'stage-esterium-postgres-backup-role.sql') -Destination (Join-Path $path 'tools\stage-esterium-postgres-backup-role.sql')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../backend/seed/seed.prod.sql') -Destination (Join-Path $path 'tools\seed.prod.sql')
    for ($i = 1; $i -le $migrationCount; $i++) {
        $prefix = '{0:d4}_ci_fixture' -f $i
        foreach ($direction in @('up', 'down')) {
            [IO.File]::WriteAllText((Join-Path $path "migrations\$prefix.$direction.sql"), "-- synthetic migration $i $direction")
        }
    }
    & $manifestWriter -BundleDir $path | Out-Null
}
try {
    Write-FixtureBundle $installed 1 'old-synthetic-server'
    Write-FixtureBundle $candidate 2 'new-synthetic-server'
    # Directory junctions are not ordinary files and may escape a manifest
    # writer that checks only Get-ChildItem -File. Reject them before hashing
    # or reading any file outside the physical staging directory.
    $junctionTarget = Join-Path $root 'unlisted-other-folder'
    [IO.Directory]::CreateDirectory($junctionTarget) | Out-Null
    $junction = Join-Path $candidate 'web\\linked-external-assets'
    New-Item -ItemType Junction -Path $junction -Target $junctionTarget -ErrorAction Stop | Out-Null
    $manifestBeforeJunction = Join-Path $candidate 'bundle-manifest.json'
    $unchangedManifest = [IO.File]::ReadAllText($manifestBeforeJunction)
    try {
        $junctionVerifyDenied = $false
        try {
            & (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $candidate | Out-Null
        } catch {
            $junctionVerifyDenied = $_.Exception.Message -match 'symbolic link/junction'
        }
        if (-not $junctionVerifyDenied) { throw 'Verifier traversed an unlisted directory junction.' }
        Remove-Item -LiteralPath $manifestBeforeJunction -Force
        $junctionWriterDenied = $false
        try { & $manifestWriter -BundleDir $candidate | Out-Null }
        catch { $junctionWriterDenied = $_.Exception.Message -match 'symbolic links or junctions' }
        if (-not $junctionWriterDenied) { throw 'Manifest writer accepted a directory junction.' }
    } finally {
        # Never recursively delete the junction's target; remove just the link.
        if (Test-Path -LiteralPath $junction) { Remove-Item -LiteralPath $junction -Force }
        [IO.File]::WriteAllText($manifestBeforeJunction, $unchangedManifest)
    }
    # A Vite web/ asset subtree is permitted in bundles, but private
    # certificate containers there would be served to unauthenticated clients.
    # Test the writer AND the verifier, even with a forged matching SHA-256.
    $blockedArtifact=Join-Path $candidate 'web\\synthetic-private-key.pfx'
    $candidateManifest=Join-Path $candidate 'bundle-manifest.json'
    $goodManifest=[IO.File]::ReadAllText($candidateManifest)
    [IO.File]::WriteAllText($blockedArtifact,'Synthetic CI fixture: NOT a real certificate')
    Remove-Item -LiteralPath $candidateManifest -Force
    $writerBlocked=$false
    try { & $manifestWriter -BundleDir $candidate | Out-Null }
    catch { $writerBlocked=$_.Exception.Message -match 'secret, certificate or database material' }
    if (-not $writerBlocked) {
        throw 'Bundle manifest writer accepted a private-key container under web/.'
    }
    [IO.File]::WriteAllText($candidateManifest,$goodManifest)
    $forged= $goodManifest | ConvertFrom-Json
    $forged.files = @($forged.files) + [PSCustomObject]@{
        path='web/synthetic-private-key.pfx'
        sha256=(Get-FileHash -LiteralPath $blockedArtifact -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    [IO.File]::WriteAllText($candidateManifest,($forged | ConvertTo-Json -Depth 5))
    $verifierBlocked=$false
    try { & (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $candidate | Out-Null }
    catch { $verifierBlocked=$_.Exception.Message -match 'manifest includes secret, certificate or database material' }
    if (-not $verifierBlocked) {
        throw 'Bundle verifier accepted a rehashed manifest containing a private-key container.'
    }
    Remove-Item -LiteralPath $blockedArtifact -Force
    [IO.File]::WriteAllText($candidateManifest,$goodManifest)
    # Password-bearing EDB unattended options are not safe web assets either.
    $passwordOptions=Join-Path $candidate 'web\\postgresql-unattended.options'
    [IO.File]::WriteAllText($passwordOptions,'superpassword=SYNTHETIC_NOT_REAL')
    Remove-Item -LiteralPath $candidateManifest -Force
    $optionBlocked=$false
    try { & $manifestWriter -BundleDir $candidate | Out-Null }
    catch { $optionBlocked=$_.Exception.Message -match 'secret, certificate or database material' }
    if (-not $optionBlocked) {
        throw 'Bundle writer accepted an unattended installer password file.'
    }
    Remove-Item -LiteralPath $passwordOptions -Force
    [IO.File]::WriteAllText($candidateManifest,$goodManifest)
    # A disguised credential file with a bland .json extension must not
    # become a publicly served static asset, even when its hash is reissued.
    $unexpectedWeb=Join-Path $candidate 'web\\credentials.json'
    [IO.File]::WriteAllText($unexpectedWeb,'{"synthetic":"not a real credential"}')
    Remove-Item -LiteralPath $candidateManifest -Force
    $writerDeniedUnknown=$false
    try { & $manifestWriter -BundleDir $candidate | Out-Null }
    catch { $writerDeniedUnknown=$_.Exception.Message -match 'unsupported static asset extension' }
    if (-not $writerDeniedUnknown) { throw 'Web asset allowlist accepted a synthetic credentials JSON.' }
    $reissued=$goodManifest | ConvertFrom-Json
    $reissued.files=@($reissued.files) + [PSCustomObject]@{
        path='web/credentials.json'
        sha256=(Get-FileHash -LiteralPath $unexpectedWeb -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    [IO.File]::WriteAllText($candidateManifest,($reissued | ConvertTo-Json -Depth 5))
    $verifierDeniedUnknown=$false
    try { & (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $candidate | Out-Null }
    catch { $verifierDeniedUnknown=$_.Exception.Message -match 'unsupported static asset extension' }
    if (-not $verifierDeniedUnknown) { throw 'Web asset allowlist verifier accepted a forged credentials JSON.' }
    Remove-Item -LiteralPath $unexpectedWeb -Force
    [IO.File]::WriteAllText($candidateManifest,$goodManifest)
    [IO.Directory]::CreateDirectory($backupDir) | Out-Null
    [IO.Directory]::CreateDirectory($external) | Out-Null
    $name = 'esterium-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ') + '-1234abcd.dump'
    $archive = Join-Path $backupDir $name
    [IO.File]::WriteAllBytes($archive, [byte[]](0..127))
    $hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    foreach ($folder in @($backupDir, $external)) {
        [IO.File]::WriteAllBytes((Join-Path $folder $name), [byte[]](0..127))
        [IO.File]::WriteAllText((Join-Path $folder "$name.sha256"), "$hash  $name" + [Environment]::NewLine)
    }
    $statusPath = Join-Path $backupDir 'backup-status.json'
    $status = @{
        state='ok'; archive_verified=$true; external_copy_verified=$true
        last_run_utc=[DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        archive_name=$name; archive_sha256=$hash
    }
    function Write-Status { [IO.File]::WriteAllText($statusPath, ($status | ConvertTo-Json -Compress)) }
    Write-Status
    $planParameters = @{
        InstalledDir=$installed; CandidateBundleDir=$candidate; BackupDir=$backupDir
        ExternalBackupDir=$external; TechnicalUnsignedPlan=$true; SyntheticCIFixture=$true
    }
    $result = @(& $plan @planParameters 3>$null) -join ' '
    if ($result -notmatch 'PASS: read-only technical upgrade gate' -or
        $result -notmatch 'DATABASE MIGRATION REQUIRED: 1 new version') {
        throw 'Valid upgrade plan did not distinguish a new database migration from an app-only update.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $installed 'esterium-server.exe'))) {
        throw 'Upgrade plan modified the installed binary.'
    }
    function Must-Reject([string]$label, [string]$reason) {
        $rejected = $false
        try { & $plan @planParameters 3>$null | Out-Null }
        catch { $rejected = $_.Exception.Message -match $reason }
        if (-not $rejected) { throw "Upgrade plan accepted $label." }
    }
    $global:ESTERIUM_UPGRADE_CI_SERVICE_STATE = 'Running'
    Must-Reject 'a running POS service' 'Stop and reconcile'
    $global:ESTERIUM_UPGRADE_CI_SERVICE_STATE = 'Stopped'
    $global:ESTERIUM_UPGRADE_CI_TASK_STATE = 'Ready'
    Must-Reject 'an enabled backup task' 'Disable and review'
    $global:ESTERIUM_UPGRADE_CI_TASK_STATE = 'Disabled'
    $status.last_run_utc = [DateTime]::UtcNow.AddDays(-3).ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Status
    Must-Reject 'a stale off-machine backup' 'too old'
    $status.last_run_utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-Status
    $planParameters.Remove('TechnicalUnsignedPlan')
    Must-Reject 'an unsigned candidate in production mode' 'Unsigned candidate'
    $planParameters.TechnicalUnsignedPlan = $true
    $sqlPath = Join-Path $candidate 'migrations\0001_ci_fixture.up.sql'
    [IO.File]::WriteAllText($sqlPath, '-- modified old migration: forbidden')
    Remove-Item -LiteralPath (Join-Path $candidate 'bundle-manifest.json') -Force
    & $manifestWriter -BundleDir $candidate | Out-Null
    Must-Reject 'changed historical SQL migrations despite valid new manifest' 'altered an existing'
    # A frontend-only update must be allowed; the app binary and all migration
    # versions may be identical while compiled web assets change.
    Remove-Item -LiteralPath $candidate -Recurse -Force
    Write-FixtureBundle $candidate 1 'old-synthetic-server'
    [IO.File]::AppendAllText((Join-Path $candidate 'web\index.html'), '-new-ui')
    Remove-Item -LiteralPath (Join-Path $candidate 'bundle-manifest.json') -Force
    & $manifestWriter -BundleDir $candidate | Out-Null
    $uiOnly = @(& $plan @planParameters 3>$null) -join ' '
    if ($uiOnly -notmatch 'PASS: read-only technical upgrade gate' -or
        $uiOnly -notmatch 'no new SQL migration files') {
        throw 'Upgrade plan misidentified a valid UI-only release as a schema migration.'
    }
    # Identical verified packages are a no-op and must not be presented as an upgrade.
    [IO.File]::WriteAllText((Join-Path $candidate 'web\index.html'), 'synthetic UI, not executable')
    Remove-Item -LiteralPath (Join-Path $candidate 'bundle-manifest.json') -Force
    & $manifestWriter -BundleDir $candidate | Out-Null
    Must-Reject 'two identical packages' 'no software update identified'
    # Application-only update uses disposable Program Files fixture and no DB.
    $appUpdater = Join-Path $PSScriptRoot 'apply-esterium-app-update.ps1'
    $env:ESTERIUM_SCM_DISPOSABLE_CI = '1'
    $appArgs = @{
        InstalledDir=$installed; CandidateBundleDir=$candidate
        BackupDir=$backupDir; ExternalBackupDir=$external
        UnsignedDisposableCIFixture=$true
    }
    try {
        Remove-Item -LiteralPath $candidate -Recurse -Force
        Write-FixtureBundle $candidate 2 'synthetic-new-server'
        $sqlUpdateBlocked = $false
        try { & $appUpdater @appArgs 3>$null | Out-Null }
        catch { $sqlUpdateBlocked = $_.Exception.Message -match 'refuses added or removed database migrations' }
        if (-not $sqlUpdateBlocked) {
            throw 'Application-only update accepted migration additions without a database recovery plan.'
        }
        Remove-Item -LiteralPath $candidate -Recurse -Force
        Write-FixtureBundle $candidate 1 'synthetic-new-server'
        $dryAppPlan = @(& $appUpdater @appArgs 3>$null) -join ' '
        if ($dryAppPlan -notmatch 'no changes made') {
            throw 'Application-only upgrade default mode is not a read-only plan.'
        }
        $unsignedRealUpdate = $appArgs.Clone()
        $unsignedRealUpdate.Remove('UnsignedDisposableCIFixture')
        $unsignedRealUpdate.Apply = $true
        $unsignedRealUpdate.ApprovedManifestSHA256 = 'A' * 64
        $unsignedRealUpdate.TrustedPublisherThumbprint = 'A' * 40
        $rejectedUnsignedLauncher = $false
        try { & $appUpdater @unsignedRealUpdate | Out-Null }
        catch { $rejectedUnsignedLauncher = $_.Exception.Message -match 'Privileged PowerShell entrypoint is not signed' }
        if (-not $rejectedUnsignedLauncher) {
            throw 'Real application update delegated scripts before verifying the signer of its entrypoint.'
        }
        # The source can be replaced between early approval and directory swap.
        # A wrong independently expected digest MUST stop the installer even in
        # synthetic unsigned mode, before the installed folder is moved.
        $appArgs.ApprovedManifestSHA256 = '0' * 64
        $stagedDigestRejected = $false
        try { & $appUpdater @appArgs -Apply 3>$null | Out-Null }
        catch { $stagedDigestRejected = $_.Exception.Message -match 'Staged application release differs' }
        if (-not $stagedDigestRejected -or
            (Get-Content -LiteralPath (Join-Path $installed 'esterium-server.exe') -Raw) -ne 'old-synthetic-server') {
            throw 'Updater swapped files despite invalid independent staged release approval.'
        }
        $appArgs.ApprovedManifestSHA256 = (Get-FileHash -LiteralPath (Join-Path $candidate 'bundle-manifest.json') -Algorithm SHA256).Hash
        $oldManifest=(Get-FileHash -LiteralPath (Join-Path $installed 'bundle-manifest.json') -Algorithm SHA256).Hash
        $fixtureReceiptDir=Join-Path $root 'receipt'
        [IO.Directory]::CreateDirectory($fixtureReceiptDir) | Out-Null
        & icacls.exe $fixtureReceiptDir '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot protect receipt fixture.' }
        & icacls.exe $fixtureReceiptDir '/setowner' '*S-1-5-32-544' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot set fixture receipt owner.' }
        $fixtureReceipt=Join-Path $fixtureReceiptDir 'installation-ready.json'
        $receiptData=[ordered]@{kind='ESTERIUM_LOCAL_INSTALL_ACTIVATION';schemaVersion=1;erpService='EsteriumERP';releaseManifestSHA256=$oldManifest;automaticStartupApproved=$true;backupRestoreApproved=$false;fiscalEmissionApproved=$false;allowedOrigin='https://fixture.invalid:8443';checkedUtc='2026-01-01T00:00:00Z'}
        [IO.File]::WriteAllText($fixtureReceipt,($receiptData|ConvertTo-Json),[Text.UTF8Encoding]::new($false))
        & icacls.exe $fixtureReceipt '/setowner' '*S-1-5-32-544' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Cannot set fixture receipt file owner.' }
        $appArgs.SyntheticReceiptDir=$fixtureReceiptDir
        $appArgs.ApprovedInstalledManifestSHA256=$oldManifest
        $receiptBefore=(Get-FileHash -LiteralPath $fixtureReceipt -Algorithm SHA256).Hash
        & $appUpdater @appArgs 3>$null | Out-Null
        if ((Get-FileHash -LiteralPath $fixtureReceipt -Algorithm SHA256).Hash -ne $receiptBefore) { throw 'Receipt PLAN modified bytes.' }
        $changed = @(& $appUpdater @appArgs -Apply 3>$null) -join [Environment]::NewLine
        if ($changed -notmatch 'PASS: application-only files updated') {
            throw 'Synthetic application-only replacement did not complete.'
        }
        if ((Get-Content -LiteralPath (Join-Path $installed 'esterium-server.exe') -Raw) -ne 'synthetic-new-server') {
            throw 'Application-only updater did not stage the new checked package.'
        }
        $rollbackFixture = (($changed -split [Environment]::NewLine) |
            Where-Object { $_ -like 'ROLLBACK FOLDER: *' } |
            Select-Object -First 1).Substring('ROLLBACK FOLDER: '.Length)
        if (-not $rollbackFixture.StartsWith((Split-Path -Parent $installed) + '\.esterium-update-rollback-',
                [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath (Join-Path $rollbackFixture 'esterium-server.exe') -PathType Leaf)) {
            throw 'Application update failed to retain the prior package for rollback.'
        }
        if ((Get-Content -LiteralPath (Join-Path $rollbackFixture 'esterium-server.exe') -Raw) -ne 'old-synthetic-server') {
            throw 'Application rollback copy no longer matches the old program.'
        }
        $receiptUpdated=Get-Content -LiteralPath $fixtureReceipt -Raw | ConvertFrom-Json
        if ($receiptUpdated.releaseManifestSHA256 -ne $appArgs.ApprovedManifestSHA256 -or
            $receiptUpdated.allowedOrigin -cne $receiptData.allowedOrigin -or
            $receiptUpdated.checkedUtc -cne $receiptData.checkedUtc -or
            $receiptUpdated.fiscalEmissionApproved -ne $false -or
            $receiptUpdated.backupRestoreApproved -ne $false -or
            (Test-Path -LiteralPath (Join-Path $fixtureReceiptDir 'app-update-pending.json'))) { throw 'Updated activation receipt did not preserve original scope and approvals.' }
        Write-Output 'PASS: synthetic application-only update preserved the old bundle and rebound protected activation receipt without changing SQL or database.'
        # Rollback is a DIFFERENT, explicit operator action after a completed update.
        # This is NOT a database migration down: all SQL files must match.
        $rollbackTool = Join-Path $PSScriptRoot 'restore-esterium-app-version.ps1'
        $restoreArgs = @{
            InstalledDir=$installed; PreviousVersionDir=$rollbackFixture
            BackupDir=$backupDir; ExternalBackupDir=$external
            UnsignedDisposableCIFixture=$true
            ApprovedManifestSHA256=(Get-FileHash -LiteralPath (Join-Path $rollbackFixture 'bundle-manifest.json') -Algorithm SHA256).Hash
        }
        $restoreArgs.SyntheticReceiptDir=$fixtureReceiptDir
        $restoreArgs.ApprovedInstalledManifestSHA256=$appArgs.ApprovedManifestSHA256
        $dryRestore = @(& $rollbackTool @restoreArgs 3>$null) -join ' '
        if ($dryRestore -notmatch 'no files or services changed' -or
            (Get-Content -LiteralPath (Join-Path $installed 'esterium-server.exe') -Raw) -ne 'synthetic-new-server') {
            throw 'Rollback planning must be read-only and retain the installed version.'
        }
        $missingConfirmation = $false
        try { & $rollbackTool @restoreArgs -Apply 3>$null | Out-Null }
        catch { $missingConfirmation = $_.Exception.Message -match 'ConfirmRollback' }
        if (-not $missingConfirmation) { throw 'Rollback -Apply accepted without explicit confirmation.' }
        $unrelated = $restoreArgs.Clone()
        $unrelated.PreviousVersionDir = $candidate
        $unrelatedRejected = $false
        try { & $rollbackTool @unrelated 3>$null | Out-Null }
        catch { $unrelatedRejected = $_.Exception.Message -match 'preserved rollback sibling' }
        if (-not $unrelatedRejected) { throw 'Rollback accepted an unrelated candidate directory.' }
        $wrongDigest = $restoreArgs.Clone()
        $wrongDigest.ApprovedManifestSHA256 = '0' * 64
        $wrongDigestRejected = $false
        try { & $rollbackTool @wrongDigest -Apply -ConfirmRollback 3>$null | Out-Null }
        catch { $wrongDigestRejected = $_.Exception.Message -match 'Staged application release differs' }
        if (-not $wrongDigestRejected -or
            (Get-Content -LiteralPath (Join-Path $installed 'esterium-server.exe') -Raw) -ne 'synthetic-new-server') {
            throw 'Rollback accepted a wrong independently approved release digest.'
        }
        $unsignedRealRestore = $restoreArgs.Clone()
        $unsignedRealRestore.Remove('UnsignedDisposableCIFixture')
        $unsignedRealRestore.Remove('SyntheticReceiptDir')
        $unsignedRealRestore.Remove('ApprovedInstalledManifestSHA256')
        $unsignedRealRestore.TrustedPublisherThumbprint = 'A' * 40
        $unsignedRealRejected = $false
        try { & $rollbackTool @unsignedRealRestore -Apply -ConfirmRollback 3>$null | Out-Null }
        catch { $unsignedRealRejected = $_.Exception.Message -match 'Rollback launcher is not signed' }
        if (-not $unsignedRealRejected) { throw 'Real rollback accepted an unsigned launcher.' }
        $restored = @(& $rollbackTool @restoreArgs -Apply -ConfirmRollback 3>$null) -join [Environment]::NewLine
        if ($restored -notmatch 'PASS: application-only rollback completed' -or
            (Get-Content -LiteralPath (Join-Path $installed 'esterium-server.exe') -Raw) -ne 'old-synthetic-server') {
            throw 'Approved synthetic rollback did not restore the previous application bytes.'
        }
        $rollbackAfterRestore = (($restored -split [Environment]::NewLine) |
            Where-Object { $_ -like 'ROLLBACK FOLDER: *' } |
            Select-Object -First 1).Substring('ROLLBACK FOLDER: '.Length)
        if (-not (Test-Path -LiteralPath (Join-Path $rollbackAfterRestore 'esterium-server.exe')) -or
            (Get-Content -LiteralPath (Join-Path $rollbackAfterRestore 'esterium-server.exe') -Raw) -ne 'synthetic-new-server' -or
            -not (Test-Path -LiteralPath $rollbackFixture)) {
            throw 'Rollback failed to preserve BOTH original rollback copy and displaced updated version.'
        }
        $receiptRestored=Get-Content -LiteralPath $fixtureReceipt -Raw | ConvertFrom-Json
        if ($receiptRestored.releaseManifestSHA256 -ne $oldManifest -or $receiptRestored.allowedOrigin -cne $receiptData.allowedOrigin -or
            $receiptRestored.checkedUtc -cne $receiptData.checkedUtc -or $receiptRestored.fiscalEmissionApproved -ne $false -or
            $receiptRestored.backupRestoreApproved -ne $false) { throw 'Synthetic rollback did not reconcile activation receipt.' }
        Write-Output 'PASS: synthetic protected receipt follows both application version swaps, preserving approval flags.'
        & (Join-Path $PSScriptRoot 'check-esterium-backup-integrity.ps1') -BackupDir $backupDir -ExternalBackupDir $external -SyntheticCIFixture | Out-Null
        Write-Output 'PASS: synthetic app-only rollback restores bytes, rejects unsafe requests and preserves SQL, both versions and off-machine backup.'

    } finally {
        Remove-Item Env:ESTERIUM_SCM_DISPOSABLE_CI -ErrorAction SilentlyContinue
    }
    Write-Output 'PASS: synthetic upgrade plan rejects active service, enabled backup, stale copy, unsigned release, rewritten SQL and no-op; UI-only upgrades allowed.'
} finally {
    if (Test-Path -LiteralPath $installed) { Remove-Item -LiteralPath $installed -Recurse -Force }
    if ($rollbackFixture -and (Test-Path -LiteralPath $rollbackFixture)) {
        Remove-Item -LiteralPath $rollbackFixture -Recurse -Force
    }
    if ($rollbackAfterRestore -and (Test-Path -LiteralPath $rollbackAfterRestore)) {
        Remove-Item -LiteralPath $rollbackAfterRestore -Recurse -Force
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
    foreach ($name in @('ESTERIUM_UPGRADE_CI_SERVICE_STATE','ESTERIUM_UPGRADE_CI_TASK_STATE','ESTERIUM_UPGRADE_CI_EXE')) {
        Remove-Variable -Name $name -Scope Global -ErrorAction SilentlyContinue
    }
}
