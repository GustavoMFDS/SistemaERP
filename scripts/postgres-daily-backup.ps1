#requires -Version 5.1
<#
  Esterium ERP: backup PostgreSQL for Windows Task Scheduler.
  Set PGHOST, PGPORT, PGUSER, PGDATABASE, PGPASSFILE in the task's
  protected environment (or via approved credential manager).
  Never store a password in the task command line or this script.
#>
param(
    [Parameter(Mandatory = $true)][string]$BackupDir,
    [string]$PostgresBin = 'C:\Program Files\PostgreSQL\16\bin',
    [ValidateRange(7, 3650)][int]$RetentionDays = 14,
    [string]$ExternalBackupDir = '',
    [switch]$RequireExternalCopy,
    [scriptblock]$ExternalCopyAction
)
$ErrorActionPreference = 'Stop'
foreach ($key in @('PGHOST', 'PGUSER', 'PGDATABASE')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($key))) {
        throw "Missing PostgreSQL variable: $key"
    }
}
if (-not [IO.Path]::IsPathRooted($BackupDir)) { throw 'BackupDir must be absolute.' }
if ($RequireExternalCopy -and [string]::IsNullOrWhiteSpace($ExternalBackupDir)) {
    throw 'An off-machine external backup destination is required.'
}
if ($ExternalCopyAction -and -not $RequireExternalCopy) {
    throw 'The guarded copy action requires an off-machine backup destination.'
}
if (-not [string]::IsNullOrWhiteSpace($ExternalBackupDir)) {
    # A network SMB share has a separate failure domain from the shop PC.
    # USB drives require a separately approved and tested procedure.
    if ($ExternalBackupDir -notmatch '^\\\\[^\\]+\\[^\\]+') {
        throw 'ExternalBackupDir must be an SMB UNC share (\\server\share).'
    }
    $hostName = [regex]::Match($ExternalBackupDir, '^\\\\([^\\]+)\\').Groups[1].Value
    if ($hostName -in @('.', 'localhost', '127.0.0.1', '::1', $env:COMPUTERNAME)) {
        throw 'External backup share cannot be on the same computer.'
    }
}
$full = [IO.Path]::GetFullPath($BackupDir).TrimEnd('\', '/')
$root = [IO.Path]::GetPathRoot($full).TrimEnd('\', '/')
if ($full -eq $root -or $full -eq [IO.Path]::GetTempPath().TrimEnd('\', '/')) {
    throw 'Unsafe backup directory.'
}
foreach ($exe in @('pg_dump.exe', 'pg_restore.exe', 'psql.exe')) {
    if (-not (Test-Path (Join-Path $PostgresBin $exe))) { throw "Missing PostgreSQL utility: $exe" }
}
[IO.Directory]::CreateDirectory($full) | Out-Null
$lock = $null
$tmp = $null
$ok = $false
$externalVerified = $false
$name = ''
$hash = ''
$status = Join-Path $full 'backup-status.json'
try {
    $lock = [IO.File]::Open((Join-Path $full '.esterium-backup.lock'),
        [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $psql = Join-Path $PostgresBin 'psql.exe'
    $pgDump = Join-Path $PostgresBin 'pg_dump.exe'
    $pgRestore = Join-Path $PostgresBin 'pg_restore.exe'

    $tables = & $psql -X -w -v ON_ERROR_STOP=1 -At -c @'
SELECT count(*) FROM information_schema.tables
WHERE table_schema='public' AND table_name IN
('companies','users','products','sales','sale_items','payments','audit_logs',
 'nfce_configs','fiscal_document_sequences','sale_fiscal_intents','schema_migrations')
'@
    if ($LASTEXITCODE -ne 0 -or [string]$tables -ne '11') {
        throw 'Critical ERP tables are missing.'
    }
    $migrationState = & $psql -X -w -v ON_ERROR_STOP=1 -At -c 'SELECT count(*) FROM schema_migrations WHERE version > 0 AND dirty = false;'
    if ($LASTEXITCODE -ne 0 -or [string]$migrationState -ne '1') {
        throw 'Database migration state is missing or dirty; refusing backup.'
    }

    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')
    $unique = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $name = "esterium-$stamp-$unique.dump"
    $tmp = Join-Path $full ('.esterium-dump-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    $final = Join-Path $full $name

    & $pgDump --no-password --format=custom --compress=6 --no-owner --no-privileges "--file=$tmp"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tmp -PathType Leaf) -or (Get-Item -LiteralPath $tmp).Length -eq 0) {
        throw 'pg_dump failed or produced an empty file.'
    }
    & $pgRestore --list $tmp | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Archive directory validation failed.' }
    [IO.File]::Move($tmp,$final)
    $tmp = $null

    $hash = (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash.ToLowerInvariant()
    $sidecarText="$hash  $name" + [Environment]::NewLine
    $sidecar=[IO.File]::Open("$final.sha256",[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try {
        $sidecarBytes=[Text.UTF8Encoding]::new($false).GetBytes($sidecarText)
        $sidecar.Write($sidecarBytes,0,$sidecarBytes.Length)
        $sidecar.Flush($true)
    } finally { $sidecar.Dispose() }
    $verify = (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($hash -cne $verify -or [IO.File]::ReadAllText("$final.sha256") -cne $sidecarText) {
        throw 'SHA256 verification failed.'
    }

    if (-not [string]::IsNullOrWhiteSpace($ExternalBackupDir)) {
        if ($ExternalCopyAction) {
            & $ExternalCopyAction $final $ExternalBackupDir | Out-Null
        } else {
            & (Join-Path $PSScriptRoot 'copy-verified-external-backup.ps1') -SourceDump $final -DestinationDir $ExternalBackupDir | Out-Null
        }
        $externalVerified = $true
    }
    $cutoff = [DateTime]::UtcNow.AddDays(-$RetentionDays)
    $generations=@(Get-ChildItem -LiteralPath $full -Filter 'esterium-*.dump' -File | Where-Object {
        $_.Name -cmatch '^esterium-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.dump$' -and
        -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        (Test-Path -LiteralPath ($_.FullName+'.sha256') -PathType Leaf)
    } | Sort-Object Name -Descending)
    # Reverify a second local generation before retention. Two named files
    # with an invalid checksum do not establish a recoverable generation.
    $keepPrevious=$null
    foreach ($record in $generations) {
        if ($record.Name -ceq $name -or $record.Length -le 0) { continue }
        $priorSidecar=Get-Item -LiteralPath ($record.FullName+'.sha256') -Force -ErrorAction Stop
        if (($priorSidecar.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            $priorSidecar.Length -lt 1 -or $priorSidecar.Length -gt 128) { continue }
        $priorText=[IO.File]::ReadAllText($priorSidecar.FullName).Trim()
        $priorSuffix='  '+$record.Name
        if ($priorText.Length -ne (64+$priorSuffix.Length) -or
            -not $priorText.EndsWith($priorSuffix,[StringComparison]::Ordinal) -or
            $priorText.Substring(0,64) -cnotmatch '^[a-f0-9]{64}$') { continue }
        $priorHash=(Get-FileHash -LiteralPath $record.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($priorText -ceq ($priorHash+$priorSuffix)) {
            $keepPrevious=$record.Name
            break
        }
    }
    if ($keepPrevious) {
        foreach ($old in $generations) {
            if ($old.Name -cin @($name,$keepPrevious) -or $old.LastWriteTimeUtc -ge $cutoff) { continue }
            $oldSidecar=Get-Item -LiteralPath ($old.FullName+'.sha256') -Force -ErrorAction Stop
            if ($oldSidecar.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            Remove-Item -LiteralPath $old.FullName -Force
            Remove-Item -LiteralPath $oldSidecar.FullName -Force
        }
    }
    $ok = $true
}
catch {
    Write-Error ('Esterium backup failed: ' + $_.Exception.Message) -ErrorAction Continue
    throw
}
finally {
    if ($lock) {
        $tempStatus=$null
        try {
            if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            $state = if ($ok) { 'ok' } else { 'failed' }
            $report = @{
                last_run_utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
                state = $state
                archive_verified = $ok
                external_copy_verified = $externalVerified
                archive_name = if ($ok) { $name } else { '' }
                archive_sha256 = if ($ok) { $hash } else { '' }
            } | ConvertTo-Json -Compress
            $tempStatus = Join-Path $full ('.esterium-status-' + [Guid]::NewGuid().ToString('N') + '.tmp')
            [IO.File]::WriteAllText($tempStatus, $report, [Text.UTF8Encoding]::new($false))
            if ([IO.File]::Exists($status)) {
                [IO.File]::Replace($tempStatus,$status,[NullString]::Value)
            } else {
                [IO.File]::Move($tempStatus,$status)
            }
        }
        catch { throw 'Could not persist sanitized backup status.' }
        finally {
            try { if ($tempStatus) { Remove-Item -LiteralPath $tempStatus -Force -ErrorAction SilentlyContinue } }
            finally { $lock.Dispose() }
        }
    }
}
Write-Output "PASS: backup verified: $name"
