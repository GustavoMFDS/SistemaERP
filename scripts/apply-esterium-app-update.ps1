#requires -Version 5.1
<#
  Fail-closed APP-FILES-ONLY Windows update, NEVER a SQL migration.
  Default is a read-only plan; -Apply requires admin and a signed candidate.
  A synthetic unsigned fixture is permitted ONLY in GitHub-hosted Windows CI.
  Never touches PostgreSQL/Redis, backup files, customer data or SEFAZ.
#>
param(
    [Parameter(Mandatory = $true)][string]$InstalledDir,
    [Parameter(Mandatory = $true)][string]$CandidateBundleDir,
    [Parameter(Mandatory = $true)][string]$BackupDir,
    [Parameter(Mandatory = $true)][string]$ExternalBackupDir,
    [switch]$Apply,
    [string]$ApprovedManifestSHA256 = '',
    [string]$TrustedPublisherThumbprint = '',
    [string]$ApprovedInstalledManifestSHA256='',
    [string]$TrustedInstalledPublisherThumbprint='',
    [string]$SyntheticReceiptDir='',
    [switch]$UnsignedDisposableCIFixture
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Windows is required for an Esterium app update.' }
# Serialize the supported maintenance entrypoints, including their preflight
# and rollback. The existing LANRotation mutex name is retained for compatibility.
$maintenanceMutex=$null
$maintenanceHeld=$false
try {
    if ($Apply) {
        $maintenancePrincipal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $maintenancePrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator elevation required for maintenance.' }
        $maintenanceMutex=[Threading.Mutex]::new($false,'Global\EsteriumERP-LANRotation')
        try { $maintenanceHeld=$maintenanceMutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] {
            $maintenanceHeld=$true
            throw 'Abandoned maintenance mutex; inspect installation and journals before retry.'
        }
        if (-not $maintenanceHeld) { throw 'Another Esterium maintenance operation is active.' }
        $maintenanceReceipt=Join-Path $env:ProgramData 'Esterium\Installation'
        foreach ($pending in @('lan-rotation-pending.json','app-update-pending.json')) {
            if (Test-Path -LiteralPath (Join-Path $maintenanceReceipt $pending)) { throw 'Pending maintenance requires reconciliation before applying.' }
        }
    }


if ($UnsignedDisposableCIFixture -and (
    $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:ESTERIUM_SCM_DISPOSABLE_CI -ne '1')) {
    throw 'Unsigned update fixture is restricted to disposable GitHub-hosted Windows SCM CI.'
}
if ($Apply -and -not $UnsignedDisposableCIFixture) {
    if ([string]::IsNullOrWhiteSpace($ApprovedManifestSHA256) -or
        [string]::IsNullOrWhiteSpace($TrustedPublisherThumbprint)) {
        throw 'Real update requires a separately approved manifest SHA-256 and trusted publisher thumbprint.'
    }
    if ($TrustedPublisherThumbprint -cnotmatch '^[a-fA-F0-9]{40}$') {
        throw 'Real deployment requires a valid independently approved publisher identity.'
    }
    # The OS/operator must authenticate this launcher BEFORE starting it:
    # an arbitrary unsigned PowerShell script cannot bootstrap its own trust.
    $gateScript = Join-Path $PSScriptRoot 'check-esterium-signed-release.ps1'
    # The upgrade plan, backup gate and bundle validator execute in this
    # privileged process: reject any replaced/unsigned helper as well.
    $privilegedHelpers = @(
        'plan-esterium-windows-upgrade.ps1',
        'check-esterium-backup-integrity.ps1',
        'verify-esterium-bundle.ps1'
    )
    $signedEntryPoints = @($PSCommandPath, $gateScript)
    $signedEntryPoints += @($privilegedHelpers | ForEach-Object { Join-Path $PSScriptRoot $_ })
    foreach ($scriptPath in $signedEntryPoints) {
        $signature = Get-AuthenticodeSignature -LiteralPath $scriptPath
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
            $null -eq $signature.SignerCertificate -or
            $signature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
            throw 'Privileged PowerShell entrypoint is not signed by the independently approved publisher.'
        }
    }
    $approvalArgs = @{
        BundleDir = $CandidateBundleDir
        ExpectedManifestSHA256 = $ApprovedManifestSHA256
        ExpectedPublisherThumbprint = $TrustedPublisherThumbprint
    }
    & $gateScript @approvalArgs | Out-Null
}
# Validate the EXACT release being installed, not just the earlier candidate.
# An accidental or hostile writer could change the candidate during staging.
# Production mode requires independently approved digest and Authenticode
# signer on every staged executable and privileged script.
function Assert-CopiedReleaseTrust([string]$path) {
    if ($UnsignedDisposableCIFixture) {
        if ([string]::IsNullOrWhiteSpace($ApprovedManifestSHA256)) { return }
        if ($ApprovedManifestSHA256 -cnotmatch '^[a-fA-F0-9]{64}$') {
            throw 'Synthetic staged release requires a valid expected SHA-256.'
        }
        $copiedHash=(Get-FileHash -LiteralPath (Join-Path $path 'bundle-manifest.json') -Algorithm SHA256).Hash
        if ($copiedHash -cne $ApprovedManifestSHA256.ToUpperInvariant()) {
            throw 'Staged application release differs from the independently approved manifest SHA-256.'
        }
        return
    }
    $approval=@{
        BundleDir=$path
        ExpectedManifestSHA256=$ApprovedManifestSHA256
        ExpectedPublisherThumbprint=$TrustedPublisherThumbprint
    }
    & (Join-Path $PSScriptRoot 'check-esterium-signed-release.ps1') @approval | Out-Null
}
$oldPath = (Resolve-Path -LiteralPath $InstalledDir -ErrorAction Stop).Path.TrimEnd('\', '/')
$newPath = (Resolve-Path -LiteralPath $CandidateBundleDir -ErrorAction Stop).Path.TrimEnd('\', '/')
$plan = Join-Path $PSScriptRoot 'plan-esterium-windows-upgrade.ps1'
$planArgs = @{
    InstalledDir=$oldPath
    CandidateBundleDir=$newPath
    BackupDir=$BackupDir
    ExternalBackupDir=$ExternalBackupDir
}
if (-not $UnsignedDisposableCIFixture -and ($ApprovedInstalledManifestSHA256 -or $TrustedInstalledPublisherThumbprint)) {
    $planArgs.ApprovedInstalledManifestSHA256=$ApprovedInstalledManifestSHA256
    $planArgs.TrustedInstalledPublisherThumbprint=$TrustedInstalledPublisherThumbprint
}
if ($UnsignedDisposableCIFixture) {
    $planArgs.TechnicalUnsignedPlan = $true
    $planArgs.SyntheticCIFixture = $true
}
& $plan @planArgs | Out-Null

# This updater has no privilege to apply SQL. Even *adding* a migration must
# cause a refusal; those upgrades need a separate reviewed DB recovery plan.
$oldSQL = @(Get-ChildItem -LiteralPath (Join-Path $oldPath 'migrations') -File -Filter '*.sql')
$newSQL = @(Get-ChildItem -LiteralPath (Join-Path $newPath 'migrations') -File -Filter '*.sql')
if ($oldSQL.Count -ne $newSQL.Count) {
    throw 'Application-only updater refuses added or removed database migrations.'
}
$oldByName = @{}
foreach ($file in $oldSQL) {
    $oldByName[$file.Name] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
}
foreach ($file in $newSQL) {
    $hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    if (-not $oldByName.ContainsKey($file.Name) -or $oldByName[$file.Name] -ne $hash) {
        throw 'Application-only updater refuses rewritten SQL migrations.'
    }
}
# Activated installations bind their receipt to the installed manifest.
# Do not silently leave a stale receipt after the bundle swap.
$receiptRoot=Join-Path $env:ProgramData 'Esterium\Installation'
if ($SyntheticReceiptDir) {
    if (-not $UnsignedDisposableCIFixture) { throw 'Synthetic receipt location is restricted to hosted upgrade fixtures.' }
    $receiptRoot=[IO.Path]::GetFullPath($SyntheticReceiptDir).TrimEnd('\')
    $fixtureRoot=[IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\')
    if (-not $receiptRoot.StartsWith($fixtureRoot+'\',[StringComparison]::OrdinalIgnoreCase) -or
        $receiptRoot.Substring($fixtureRoot.Length+1) -notmatch '^esterium-upgrade-fixture-[a-f0-9]{32}\\receipt$') { throw 'Unexpected synthetic receipt location.' }
}
$receiptPath=Join-Path $receiptRoot 'installation-ready.json'
$pendingPath=Join-Path $receiptRoot 'app-update-pending.json'
$receiptBytes=$null
$receiptDigest=''
$receiptNext=$null
function Assert-ProtectedReceipt([string]$Path) {
    $item=Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Activation receipt path must be physical.' }
    $acl=Get-Acl -LiteralPath $Path
    $owner=([Security.Principal.NTAccount]::new($acl.Owner)).Translate([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin @('S-1-5-18','S-1-5-32-544')) { throw 'Activation receipt owner not approved.' }
    foreach ($ace in $acl.Access) {
        if ($ace.AccessControlType -eq 'Allow' -and $ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -notin @('S-1-5-18','S-1-5-32-544')) {
            throw 'Activation receipt ACL not approved.'
        }
    }
}
function Write-NewUpdateRecord([string]$Path,[byte[]]$Bytes) {
    $stream=[IO.File]::Open($Path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try { $stream.Write($Bytes,0,$Bytes.Length);$stream.Flush($true) } finally { $stream.Dispose() }
    & icacls.exe $Path '/setowner' '*S-1-5-32-544' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not set protected record owner.' }
}
function Replace-UpdateReceipt([byte[]]$Bytes) {
    $temp=Join-Path $receiptRoot ('.app-update-receipt-'+[Guid]::NewGuid().ToString('N')+'.tmp')
    try {
        Write-NewUpdateRecord $temp $Bytes
        Assert-ProtectedReceipt $temp
        [IO.File]::Replace($temp,$receiptPath,[NullString]::Value)
        Assert-ProtectedReceipt $receiptPath
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
}
if ((-not $UnsignedDisposableCIFixture -or $SyntheticReceiptDir) -and (Test-Path -LiteralPath $receiptRoot)) {
    $receiptParent=Split-Path -Parent $receiptRoot
    foreach ($path in @($receiptParent,$receiptRoot,$receiptPath)) {
        if (((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Activation receipt ancestor is a reparse point.' }
    }
    Assert-ProtectedReceipt $receiptRoot
    Assert-ProtectedReceipt $receiptPath
    if ((Test-Path -LiteralPath $pendingPath) -or (Test-Path -LiteralPath (Join-Path $receiptRoot 'lan-rotation-pending.json'))) { throw 'Pending maintenance requires reconciliation before updating.' }
    if ($ApprovedInstalledManifestSHA256 -cnotmatch '^[a-fA-F0-9]{64}$' -or
        (-not $UnsignedDisposableCIFixture -and $TrustedInstalledPublisherThumbprint -cnotmatch '^[a-fA-F0-9]{40}$') -or
        $ApprovedManifestSHA256 -cnotmatch '^[a-fA-F0-9]{64}$') { throw 'Activated update requires independent old and new release approvals.' }
    if ((Get-FileHash -LiteralPath (Join-Path $oldPath 'bundle-manifest.json') -Algorithm SHA256).Hash -ne $ApprovedInstalledManifestSHA256) { throw 'Installed manifest differs from receipt approval.' }
    $receiptBytes=[IO.File]::ReadAllBytes($receiptPath)
    $receiptDigest=(Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash
    $receipt=Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
    if ($receipt.kind -cne 'ESTERIUM_LOCAL_INSTALL_ACTIVATION' -or $receipt.schemaVersion -ne 1 -or
        $receipt.erpService -cne 'EsteriumERP' -or $receipt.releaseManifestSHA256 -ne $ApprovedInstalledManifestSHA256 -or
        $receipt.automaticStartupApproved -ne $true -or $receipt.fiscalEmissionApproved -ne $false -or
        $receipt.backupRestoreApproved -ne $false) { throw 'Activation receipt cannot be rebound to candidate.' }
    # Change only the release binding; checkedUtc and approval flags are not
    # renewed by a file swap. Independent startup acceptance remains required.
    $receipt.releaseManifestSHA256=$ApprovedManifestSHA256.ToUpperInvariant()
    $receiptNext=[Text.UTF8Encoding]::new($false).GetBytes(($receipt | ConvertTo-Json -Depth 5)+[Environment]::NewLine)
}
if (-not $Apply) {
    Write-Output 'PLAN: same SQL schema; signed package, stopped service and recent off-machine backup checked.'
    Write-Output 'PLAN: application folder could be replaced with rollback folder preserved; no changes made.'
    Write-Output 'PLAN: this tool does not migrate PostgreSQL, start any Windows service or transmit SEFAZ.'
    return
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrator elevation required for an application-only package update.'
}
$parent = Split-Path -Parent $oldPath
$guid = [Guid]::NewGuid().ToString('N')
$staging = Join-Path $parent ('.esterium-update-stage-' + $guid)
$rollback = Join-Path $parent ('.esterium-update-rollback-' + $guid)
$oldMoved = $false
$newMoved = $false
$journalCreated=$false
$receiptTouched=$false
try {
    if (Test-Path -LiteralPath $staging) { throw 'Update staging path already exists.' }
    if (Test-Path -LiteralPath $rollback) { throw 'Rollback path already exists.' }
    Copy-Item -LiteralPath $newPath -Destination $staging -Recurse -ErrorAction Stop
    & (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $staging | Out-Null
    Assert-CopiedReleaseTrust $staging
    # Re-check all critical preconditions after copying and immediately before
    # the directory swap; never trust an earlier backup/service inspection.
    & $plan @planArgs | Out-Null
    $currentService = @(Get-CimInstance -ClassName Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop)
    if ($currentService.Count -ne 1 -or $currentService[0].State -ne 'Stopped') {
        throw 'The shop application service must remain stopped during replacement.'
    }
    if ($null -ne $receiptBytes) {
        Assert-ProtectedReceipt $receiptPath
        if ((Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ne $receiptDigest) { throw 'Activation receipt changed during staging.' }
        $record=[ordered]@{kind='ESTERIUM_APP_UPDATE_PENDING';schemaVersion=1;oldManifestSHA256=$ApprovedInstalledManifestSHA256;newManifestSHA256=$ApprovedManifestSHA256;installedDir=$oldPath;rollbackDir=$rollback;stagingDir=$staging;receiptBase64=[Convert]::ToBase64String($receiptBytes)}
        Write-NewUpdateRecord $pendingPath ([Text.UTF8Encoding]::new($false).GetBytes(($record | ConvertTo-Json -Depth 4)))
        $journalCreated=$true
        Assert-ProtectedReceipt $pendingPath
    }
    Move-Item -LiteralPath $oldPath -Destination $rollback -ErrorAction Stop
    $oldMoved = $true
    Move-Item -LiteralPath $staging -Destination $oldPath -ErrorAction Stop
    $newMoved = $true
    & (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $oldPath | Out-Null
    Assert-CopiedReleaseTrust $oldPath
    if ($journalCreated) {
        $receiptTouched=$true
        Replace-UpdateReceipt $receiptNext
        $verified=Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
        if ($verified.releaseManifestSHA256 -ne $ApprovedManifestSHA256) { throw 'Receipt binding verification failed.' }
        [IO.File]::Move($pendingPath,(Join-Path $receiptRoot ('app-update-committed-'+$guid+'.json')))
        $journalCreated=$false
    }
    Write-Output 'PASS: application-only files updated with the prior full bundle kept intact in a rollback folder.'
    Write-Output "ROLLBACK FOLDER: $rollback"
    Write-Output 'Service remains STOPPED, backups untouched; do not start until the independent technical acceptance check.'
} catch {
    if ($oldMoved) {
        if ($newMoved -and (Test-Path -LiteralPath $oldPath)) {
            $failedNew = Join-Path $parent ('.esterium-update-failed-' + $guid)
            try { Move-Item -LiteralPath $oldPath -Destination $failedNew -ErrorAction Stop }
            catch { Write-Warning 'Could not isolate failed new application; manual recovery required.' }
        }
        if (-not (Test-Path -LiteralPath $oldPath) -and
            (Test-Path -LiteralPath $rollback)) {
            try { Move-Item -LiteralPath $rollback -Destination $oldPath -ErrorAction Stop }
            catch { Write-Warning 'Automatic application rollback failed; preserve old bundle and inspect manually.' }
        }
    }
    if ($journalCreated) {
        try {
            if ((Get-FileHash -LiteralPath (Join-Path $oldPath 'bundle-manifest.json') -Algorithm SHA256).Hash -ne $ApprovedInstalledManifestSHA256) { throw 'Old package not restored.' }
            if ($receiptTouched) { Replace-UpdateReceipt $receiptBytes }
            if ((Get-FileHash -LiteralPath $receiptPath -Algorithm SHA256).Hash -ne $receiptDigest) { throw 'Old receipt not restored.' }
            [IO.File]::Move($pendingPath,(Join-Path $receiptRoot ('app-update-restored-'+$guid+'.json')))
        } catch { throw 'RECOVERY_REQUIRED: preserve app-update-pending journal, rollback bundle and stopped service.' }
    }
    throw
} finally {
    if (-not $oldMoved -and (Test-Path -LiteralPath $staging)) {
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }
}

} finally {
    if ($null -ne $maintenanceMutex) {
        try { if ($maintenanceHeld) { $maintenanceMutex.ReleaseMutex() } }
        finally { $maintenanceMutex.Dispose() }
    }
}
