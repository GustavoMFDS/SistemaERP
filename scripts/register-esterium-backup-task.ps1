#requires -Version 5.1
<#
  Register a daily Windows backup task, DISABLED until physical pilot signoff.
  -Apply requires elevation; default is an observation-only plan.
  No passwords or database URLs are written to the task action/registry.
#>
param(
    [Parameter(Mandatory = $true)][string]$ConfigFile,
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'EsteriumERP'),
    [string]$DailyAt = '02:00',
    [switch]$Apply,
    [string]$ApprovedManifestSHA256 = '',
    [string]$TrustedPublisherThumbprint = '',
    [switch]$UnsignedDisposableCIFixture,
    [string]$BackupAccountSid = 'S-1-5-20'
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Scheduled backup registration requires Windows.' }
$dedicated = $BackupAccountSid -cne 'S-1-5-20'
if ($dedicated) {
    if ($BackupAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or
        [long]($BackupAccountSid.Split('-')[-1]) -lt 1000) {
        throw 'Dedicated registration requires an explicit non-built-in local user SID.'
    }
    if ($Apply -or $UnsignedDisposableCIFixture) {
        throw 'Dedicated backup registration is plan-only until the protected configuration and SMB acceptance gates pass.'
    }
    foreach ($path in @($ConfigFile,$InstallDir)) {
        if ($path -notmatch '^[A-Za-z]:\\' -or $path.Substring(2).Contains(':') -or
            $path -match '[\x00-\x1F*?"]' -or $path -match '(?:^|\\)\.\.?(?:\\|$)') {
            throw 'Dedicated registration requires canonical local paths.'
        }
    }
}
if ($DailyAt -notmatch '^([01][0-9]|2[0-3]):[0-5][0-9]$') {
    throw 'DailyAt must use a 24-hour HH:mm value.'
}
if (-not [IO.Path]::IsPathRooted($ConfigFile) -or
    -not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    throw 'Backup configuration must be an existing absolute file.'
}
if ($UnsignedDisposableCIFixture -and (
    $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:ESTERIUM_SCM_DISPOSABLE_CI -ne '1')) {
    throw 'Unsigned task-registration fixture requires disposable hosted Windows SCM CI.'
}
$configPath = [IO.Path]::GetFullPath($ConfigFile)
$installPath = [IO.Path]::GetFullPath($InstallDir).TrimEnd('\', '/')
# Registering even a DISABLED task creates a privileged future entry point.
# Demand an independently approved, fully signed installed bundle before
# invoking any helper in this elevated registration flow.
if ($Apply -and -not $UnsignedDisposableCIFixture) {
    if ($ApprovedManifestSHA256 -cnotmatch '^[a-fA-F0-9]{64}$' -or
        $TrustedPublisherThumbprint -cnotmatch '^[a-fA-F0-9]{40}$') {
        throw 'Backup registration requires independent release SHA-256 and approved publisher thumbprint.'
    }
    $gateScript = Join-Path $PSScriptRoot 'check-esterium-signed-release.ps1'
    $approvalScripts = @(
        $PSCommandPath,
        $gateScript,
        (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1'),
        (Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1')
    )
    foreach ($scriptPath in $approvalScripts) {
        $signature = Get-AuthenticodeSignature -LiteralPath $scriptPath
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
            $null -eq $signature.SignerCertificate -or
            $signature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne
                $TrustedPublisherThumbprint.ToUpperInvariant()) {
            throw 'Backup registration requires signed scripts from the independently approved publisher.'
        }
    }
    & $gateScript -BundleDir $installPath -ExpectedManifestSHA256 $ApprovedManifestSHA256 `
        -ExpectedPublisherThumbprint $TrustedPublisherThumbprint | Out-Null
}
$runnerForCheck = Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1'
& $runnerForCheck -ConfigFile $configPath -BackupAccountSid $BackupAccountSid -CheckOnly | Out-Null
$programFilesRoot = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\', '/')
if (-not $installPath.StartsWith($programFilesRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'InstallDir must be a dedicated subdirectory of Program Files.'
}
if ($configPath.StartsWith($installPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Backup configuration must be outside the application installation.'
}
$taskName = 'EsteriumERP-Backup'
$task = @(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)
if ($task.Count -gt 0) { throw 'Esterium backup task already exists; refusing to replace it.' }
if (-not $Apply) {
    Write-Output 'PLAN: a daily disabled backup task can be registered after setup approval.'
    if ($dedicated) {
        # Identity and protected input validation has already passed above.
        # This is descriptive only; no task object or credential is created.
        Write-Output 'PLAN: dedicated local SID; Password logon; Limited run level; initially disabled.'
        Write-Output 'PLAN: Windows Task Scheduler will manage the credential; no S4U, stored plaintext, or password in task action.'
        Write-Output 'PLAN: actual registration and dedicated backup execution are not enabled in this candidate.'
    } else {
        Write-Output 'PLAN: task principal NetworkService; external SMB share must authorize the PC machine account.'
    }
    if ($dedicated) {
        Write-Output 'PLAN: only protected config path and approved SID are passed; no passwords or database URLs in scheduler.'
    } else {
        Write-Output 'PLAN: only protected config file path is passed; no passwords or database URLs in scheduler.'
    }
    Write-Output 'PLAN: no task, data folder, network connection, database update or backup was created.'
    return
}
$current = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($current)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Administrative elevation is required to register the backup task.'
}
if (-not (Test-Path -LiteralPath $installPath -PathType Container)) {
    throw 'Esterium installation is missing.'
}
# Production uses the independently approved publisher above. The only
# unsigned path is a synthetic GitHub-hosted disposable SCM/Task Scheduler
# fixture with no PostgreSQL backup, SMB connection or production data.
# Always verify the staged test bundle SHA-256 before creating a task.
& (Join-Path $PSScriptRoot 'verify-esterium-bundle.ps1') -BundleDir $installPath | Out-Null
$installedRunner = Join-Path $installPath 'tools\run-esterium-scheduled-backup.ps1'
if (-not (Test-Path -LiteralPath $installedRunner -PathType Leaf)) {
    throw 'Installed backup runner is missing.'
}
$minutes = [int]$DailyAt.Substring(0,2) * 60 + [int]$DailyAt.Substring(3,2)
$at = [DateTime]::Today.AddMinutes($minutes)
$executable = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Windows filenames cannot contain double quotes; both paths are absolute.
$arguments = '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "' +
    $installedRunner + '" -ConfigFile "' + $configPath + '"'
$action = New-ScheduledTaskAction -Execute $executable -Argument $arguments
$trigger = New-ScheduledTaskTrigger -Daily -At $at
$servicePrincipal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\NETWORK SERVICE' -LogonType ServiceAccount -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -Disable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -StartWhenAvailable
$definition = New-ScheduledTask -Action $action -Trigger $trigger -Principal $servicePrincipal -Settings $settings
Register-ScheduledTask -TaskName $taskName -InputObject $definition -ErrorAction Stop | Out-Null
$verified = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
if ($verified.State -ne 'Disabled') {
    Disable-ScheduledTask -TaskName $taskName -ErrorAction Stop | Out-Null
    throw 'Backup task unexpectedly started enabled; disabled immediately.'
}
Write-Output 'PASS: backup task registered DISABLED as NetworkService with config path only.'
Write-Output 'A technician must test the remote share and a restore on another PC before manually enabling it.'
