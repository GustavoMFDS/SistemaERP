#requires -Version 5.1
<#
  Technical ONLY: read-only pre-upgrade gate. Does not install or migrate SQL.
  Both packages must pass their own SHA-256 inventory checks; bundle SHA
  checks are not publisher signatures. Never opens PostgreSQL/Redis.
#>
param(
    [Parameter(Mandatory = $true)][string]$InstalledDir,
    [Parameter(Mandatory = $true)][string]$CandidateBundleDir,
    [Parameter(Mandatory = $true)][string]$BackupDir,
    [Parameter(Mandatory = $true)][string]$ExternalBackupDir,
    [string]$ApprovedInstalledManifestSHA256='',
    [string]$TrustedInstalledPublisherThumbprint='',
    [switch]$TechnicalUnsignedPlan,
    [switch]$SyntheticCIFixture
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Windows x64 is required.' }
if ($SyntheticCIFixture -and
    ($env:GITHUB_ACTIONS -ne 'true' -or
     $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
     $env:OS -ne 'Windows_NT')) {
    throw 'Synthetic fixture mode is restricted to disposable GitHub-hosted Windows CI.'
}
foreach ($path in @($InstalledDir, $CandidateBundleDir, $BackupDir)) {
    if (-not [IO.Path]::IsPathRooted($path)) { throw 'Every local upgrade path must be absolute.' }
}
$installed = (Resolve-Path -LiteralPath $InstalledDir -ErrorAction Stop).Path.TrimEnd('\', '/')
$candidate = (Resolve-Path -LiteralPath $CandidateBundleDir -ErrorAction Stop).Path.TrimEnd('\', '/')
$programFiles = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\', '/')
if (-not $installed.StartsWith($programFiles + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'The existing installation must be under a dedicated Program Files directory.'
}
if ($installed -eq $candidate -or
    $installed.StartsWith($candidate + '\', [StringComparison]::OrdinalIgnoreCase) -or
    $candidate.StartsWith($installed + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Candidate bundle must be separate from the current installation.'
}
$hasOldApproval= -not [string]::IsNullOrWhiteSpace($ApprovedInstalledManifestSHA256) -or -not [string]::IsNullOrWhiteSpace($TrustedInstalledPublisherThumbprint)
if ($hasOldApproval -and ($ApprovedInstalledManifestSHA256 -cnotmatch '^[a-fA-F0-9]{64}$' -or
    $TrustedInstalledPublisherThumbprint -cnotmatch '^[a-fA-F0-9]{40}$' -or $SyntheticCIFixture -or $TechnicalUnsignedPlan)) {
    throw 'Independent installed manifest and publisher approvals are both required for signed version-aware validation.'
}
function Assert-ApprovedInstalledInventory {
    # The separately pinned installed manifest authorizes its own versioned
    # verifier. Authenticate both historical helpers before executing either.
    foreach ($path in @($installed,(Join-Path $installed 'tools'),(Join-Path $installed 'bundle-manifest.json'))) {
        if (((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw 'Installed validation paths must not be reparse points.'
        }
    }
    $manifest=Join-Path $installed 'bundle-manifest.json'
    if ((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ne $ApprovedInstalledManifestSHA256) {
        throw 'Installed bundle differs from independently approved manifest.'
    }
    $inventory=Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    if ($inventory.schema -ne 1) { throw 'Unsupported installed manifest schema.' }
    foreach ($name in @('verify-esterium-bundle.ps1','check-esterium-signed-release.ps1')) {
        $path=Join-Path (Join-Path $installed 'tools') $name
        $record=@($inventory.files | Where-Object { $_.path -ceq ('tools/'+$name) })
        if ($record.Count -ne 1 -or $record[0].sha256 -cnotmatch '^[a-fA-F0-9]{64}$' -or
            ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
            (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $record[0].sha256) {
            throw 'Installed verification helper differs from approved inventory.'
        }
        $sig=Get-AuthenticodeSignature -LiteralPath $path
        if ($sig.Status -ne 'Valid' -or $null -eq $sig.SignerCertificate -or
            $sig.SignerCertificate.Thumbprint -ne $TrustedInstalledPublisherThumbprint) {
            throw 'Installed verification helper lacks approved publisher signature.'
        }
    }
    & (Join-Path $installed 'tools\check-esterium-signed-release.ps1') -BundleDir $installed -ExpectedManifestSHA256 $ApprovedInstalledManifestSHA256 -ExpectedPublisherThumbprint $TrustedInstalledPublisherThumbprint | Out-Null
}
foreach ($path in @($installed, $candidate)) {
    $item = Get-Item -LiteralPath $path -Force
    if (-not $item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Upgrade package paths must be physical directories.'
    }
    if ($path -eq $installed -and $hasOldApproval) {
        Assert-ApprovedInstalledInventory
    } else {
        $verifier = Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1'
        & $verifier -BundleDir $path | Out-Null
    }
}
if (-not $TechnicalUnsignedPlan) {
    $signature = Get-AuthenticodeSignature -LiteralPath (Join-Path $candidate 'esterium-server.exe')
    if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid) {
        throw 'Unsigned candidate: a production update requires a valid executable signature.'
    }
} else {
    Write-Warning 'UNSIGNED TECHNICAL PLAN ONLY. SHA-256 is not a publisher authenticity proof.'
}
# Do not make a backup or connect to the DB here; require an already verified
# recent archive on another machine, with a matching SHA-256 sidecar.
$checker = Join-Path $PSScriptRoot 'check-esterium-backup-integrity.ps1'
$backupArgs = @{
    BackupDir=$BackupDir; ExternalBackupDir=$ExternalBackupDir
}
if ($SyntheticCIFixture) { $backupArgs.SyntheticCIFixture = $true }
& $checker @backupArgs | Out-Null

$svc = @(Get-CimInstance -ClassName Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop)
if ($svc.Count -ne 1) { throw 'EsteriumERP service must exist before upgrade.' }
$expected = Join-Path $installed 'esterium-server.exe'
$serviceExe = ([string]$svc[0].PathName).Trim().Trim('"')
if (-not [string]::Equals($serviceExe, $expected, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Windows service is not associated with this exact installed bundle.'
}
if ([string]$svc[0].State -ne 'Stopped') {
    throw 'Stop and reconcile all POS terminals before proposing an update.'
}
$backupTask = Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue
if ($null -ne $backupTask -and $backupTask.State -ne 'Disabled') {
    throw 'Disable and review the automatic backup task before a package update.'
}
function Get-MigrationHashMap([string]$root) {
    $records = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $root 'migrations') -File -Filter '*.sql')) {
        $records[$file.Name] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return ,$records
}
$oldMigrations = Get-MigrationHashMap $installed
$newMigrations = Get-MigrationHashMap $candidate
if ($oldMigrations.Count -eq 0 -or $newMigrations.Count -lt $oldMigrations.Count) {
    throw 'A candidate cannot remove or downgrade installed SQL migrations.'
}
foreach ($name in $oldMigrations.Keys) {
    if (-not $newMigrations.ContainsKey($name) -or $newMigrations[$name] -ne $oldMigrations[$name]) {
        throw 'Candidate altered an existing versioned SQL migration.'
    }
}
# An append-only candidate may legitimately carry NEW SQL files, but it
# must never be mistaken for an app-files-only upgrade. Derive the count
# from the two independently verified package inventories; DB state is NOT
# inferred or modified here.
$addedSQL = @($newMigrations.Keys | Where-Object { -not $oldMigrations.ContainsKey($_) })
$addedUp = @($addedSQL | Where-Object { $_.EndsWith('.up.sql') })
if ($addedSQL.Count -ne (2 * $addedUp.Count)) {
    throw 'New SQL migrations lack complete up/down rollback file pairs.'
}
foreach ($upFile in $addedUp) {
    if (-not $newMigrations.ContainsKey($upFile.Replace('.up.sql', '.down.sql'))) {
        throw 'New SQL migration lacks a matching down file.'
    }
}
# UI-only or maintenance-tool upgrades are valid even when the Go binary
# and SQL count are unchanged. Compare complete verified package inventories.
$installedManifestHash = (Get-FileHash -LiteralPath (Join-Path $installed 'bundle-manifest.json') -Algorithm SHA256).Hash
$candidateManifestHash = (Get-FileHash -LiteralPath (Join-Path $candidate 'bundle-manifest.json') -Algorithm SHA256).Hash
if ($installedManifestHash -eq $candidateManifestHash) {
    throw 'Candidate package file inventory is identical; no software update identified.'
}
if ($addedUp.Count -gt 0) {
    Write-Output ("PLAN: DATABASE MIGRATION REQUIRED: {0} new version(s) found in the candidate bundle." -f $addedUp.Count)
    Write-Output 'PLAN: application-only updater MUST refuse this candidate; use a separately reviewed database upgrade and recovery procedure.'
} else {
    Write-Output 'PLAN: no new SQL migration files; actual PostgreSQL schema version still requires an independent check.'
}
Write-Output 'PASS: read-only technical upgrade gate: verified archives, stopped service, disabled task and append-only SQL migration lineage.'
Write-Output 'NOT EXECUTED: database schema checks, SQL migrations, file replacement, service restart, backup restore, sales or SEFAZ.'
Write-Output 'A release update needs a signed package, a reversible deployment procedure and a fresh physical restore rehearsal.'
