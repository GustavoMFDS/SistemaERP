#requires -Version 5.1
<#
  Register a disabled daily backup task or a disabled on-demand commissioning task.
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
    [string]$BackupAccountSid = 'S-1-5-20',
    [switch]$RegisterDisabledDedicated,
    [switch]$RegisterDedicatedCommissioning,
    [switch]$AllowExistingArchive,
    [PSCredential]$BackupCredential
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Scheduled backup registration requires Windows.' }
$dedicated = $BackupAccountSid -cne 'S-1-5-20'
$dedicatedRegistration = $RegisterDisabledDedicated -or $RegisterDedicatedCommissioning
if (($RegisterDisabledDedicated -and $RegisterDedicatedCommissioning) -or
    ($dedicatedRegistration -and (-not $dedicated -or -not $Apply -or $UnsignedDisposableCIFixture -or $null -eq $BackupCredential)) -or
    (($PSBoundParameters.ContainsKey('BackupCredential') -or $AllowExistingArchive) -and -not $dedicatedRegistration)) {
    throw 'Dedicated registration requires Apply, a dedicated SID, an in-memory credential and exactly one registration mode.'
}
if ($dedicated) {
    if ($BackupAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or
        [long]($BackupAccountSid.Split('-')[-1]) -lt 1000) {
        throw 'Dedicated registration requires an explicit non-built-in local user SID.'
    }
    if (($Apply -and -not $dedicatedRegistration) -or $UnsignedDisposableCIFixture) {
        throw 'Dedicated backup registration requires an explicit signed daily or commissioning mode.'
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
$taskName = if ($RegisterDedicatedCommissioning) { 'EsteriumERP-Backup-Commissioning' } else { 'EsteriumERP-Backup' }
$task = @(Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)
if ($task.Count -gt 0) { throw 'Esterium backup task already exists; refusing to replace it.' }
if (-not $Apply) {
    Write-Output 'PLAN: a daily disabled backup task can be registered after setup approval.'
    if ($dedicated) {
        # Identity and protected input validation has already passed above.
        # This is descriptive only; no task object or credential is created.
        Write-Output 'PLAN: dedicated local SID; Password logon; Limited run level; initially disabled.'
        Write-Output 'PLAN: Windows Task Scheduler will manage the credential; no S4U, stored plaintext, or password in task action.'
        Write-Output 'PLAN: signed Apply can register a disabled daily task or a disabled commissioning task with no triggers.'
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
$executionPolicy = if ($dedicated) { 'AllSigned' } else { 'RemoteSigned' }
$arguments = '-NoProfile -NonInteractive -ExecutionPolicy ' + $executionPolicy + ' -File "' +
    $installedRunner + '" -ConfigFile "' + $configPath + '"'
if ($dedicated) {
    # Require this exact installed entry point; never invoke a sibling runner
    # from a different signed tree. Signed bundle verification already passed.
    $expectedTools=Join-Path $installPath 'tools'
    if (-not [string]::Equals($PSScriptRoot,$expectedTools,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Dedicated registration requires the installed tools directory.'
    }
    & $installedRunner -ConfigFile $configPath -BackupAccountSid $BackupAccountSid -CheckOnly -CheckArchiveDirectory -AllowExistingArchive:$AllowExistingArchive | Out-Null
    $account=Get-LocalUser -SID ([Security.Principal.SecurityIdentifier]::new($BackupAccountSid)) -ErrorAction Stop
    $qualified=$env:COMPUTERNAME+'\'+$account.Name
    if (-not $account.Enabled -or -not [string]::Equals($BackupCredential.UserName,$qualified,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Dedicated registration credential must match the approved local SID.'
    }
    $arguments+=' -BackupAccountSid "'+$BackupAccountSid+'"'
    # Native batch logon preflight: do not grant a logon right or change policy.
    if (-not ('EsteriumRegistrationBatchProbe' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class EsteriumRegistrationBatchProbe {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool LogonUser(string user,string domain,string password,int logonType,int provider,out IntPtr token);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool CloseHandle(IntPtr token);
    public static int Probe(string user,string domain,string password) {
        IntPtr token;
        if(!LogonUser(user,domain,password,4,0,out token)) return Marshal.GetLastWin32Error();
        CloseHandle(token);
        return 0;
    }
}
"@
    }
    $password=$null
    try {
        $password=$BackupCredential.GetNetworkCredential().Password
        if ([string]::IsNullOrEmpty($password)) { throw 'Dedicated registration requires a nonempty credential.' }
        $code=[EsteriumRegistrationBatchProbe]::Probe($account.Name,$env:COMPUTERNAME,$password)
        if ($code -ne 0) { throw ('Dedicated registration batch logon rejected; Win32 code '+$code) }
        # TASK_CREATE | TASK_DONT_ADD_PRINCIPAL_ACE | TASK_IGNORE_REGISTRATION_TRIGGERS.
        # TASK_CREATE is atomic create-only: never UPDATE or CREATE_OR_UPDATE.
        $scheduler=New-Object -ComObject 'Schedule.Service'
        $scheduler.Connect()
        $folder=$scheduler.GetFolder('\')
        $definition=$scheduler.NewTask(0)
        $definition.Principal.UserId=$qualified
        $definition.Principal.LogonType=1
        $definition.Principal.RunLevel=0
        $definition.Settings.Enabled=$false
        $definition.Settings.MultipleInstances=2
        $definition.Settings.StartWhenAvailable=-not $RegisterDedicatedCommissioning
        $definition.Settings.AllowDemandStart=$true
        $definition.Settings.ExecutionTimeLimit='PT3H'
        if (-not $RegisterDedicatedCommissioning) {
            $trigger=$definition.Triggers.Create(2)
            $trigger.StartBoundary=$at.ToString('yyyy-MM-ddTHH:mm:ss',[Globalization.CultureInfo]::InvariantCulture)
            $trigger.DaysInterval=1
            $trigger.Enabled=$true
        }
        $action=$definition.Actions.Create(0)
        $action.Path=$executable
        $action.Arguments=$arguments
        # Protect the future entry point from the backup account itself.
        $taskSddl='O:BAG:BAD:P(A;;GA;;;SY)(A;;GA;;;BA)'
        try {
            $registered=$folder.RegisterTaskDefinition($taskName,$definition,0x32,$qualified,$password,1,$taskSddl)
        } catch { throw 'Dedicated create-only task registration failed.' }
    } finally { $password=$null }
    $verified=Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction Stop
    $verifiedSid=$verified.Principal.UserId
    if ($verifiedSid -notmatch '^S-1-') {
        $verifiedSid=([Security.Principal.NTAccount]::new($verifiedSid)).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    $triggers = @($verified.Triggers | Where-Object { $null -ne $_ })
    $triggerCount = if ($RegisterDedicatedCommissioning) { 0 } else { 1 }
    if ($verified.State -ne 'Disabled' -or $verified.Settings.Enabled -or $verifiedSid -cne $BackupAccountSid -or
        $verified.Principal.LogonType -ne 'Password' -or $verified.Principal.RunLevel -ne 'Limited' -or
        @($verified.Actions).Count -ne 1 -or $verified.Actions[0].Execute -cne $executable -or
        $verified.Actions[0].Arguments -cne $arguments -or $triggers.Count -ne $triggerCount -or
        $verified.Settings.MultipleInstances -ne 'IgnoreNew' -or -not $verified.Settings.AllowDemandStart -or
        $verified.Settings.StartWhenAvailable -ne (-not $RegisterDedicatedCommissioning) -or
        [Xml.XmlConvert]::ToTimeSpan($verified.Settings.ExecutionTimeLimit) -ne (New-TimeSpan -Hours 3)) {
        throw 'Dedicated registered task definition failed readback; do not enable.'
    }
    if (-not $RegisterDedicatedCommissioning) {
        $daily=$triggers[0]
        $boundary=[DateTimeOffset]::Parse($daily.StartBoundary,[Globalization.CultureInfo]::InvariantCulture)
        if ($daily.CimClass.CimClassName -ne 'MSFT_TaskDailyTrigger' -or $daily.DaysInterval -ne 1 -or
            -not $daily.Enabled -or $boundary.Hour*60+$boundary.Minute -ne $minutes -or $boundary.Second -ne 0) {
            throw 'Dedicated registered task trigger failed readback; do not enable.'
        }
    }
    $sd=[Security.AccessControl.RawSecurityDescriptor]::new($registered.GetSecurityDescriptor(7))
    if ($sd.Owner.Value -notin @('S-1-5-18','S-1-5-32-544') -or $null -eq $sd.DiscretionaryAcl -or
        ($sd.ControlFlags -band [Security.AccessControl.ControlFlags]::DiscretionaryAclProtected) -eq 0) {
        throw 'Dedicated registered task security descriptor failed readback; do not enable.'
    }
    $allowed=@()
    foreach ($ace in $sd.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.CommonAce] -or $ace.AceType -ne 'AccessAllowed' -or
            $ace.SecurityIdentifier.Value -notin @('S-1-5-18','S-1-5-32-544')) {
            throw 'Dedicated registered task grants an unapproved identity; do not enable.'
        }
        $allowed+=$ace.SecurityIdentifier.Value
    }
    if ('S-1-5-18' -notin $allowed -or 'S-1-5-32-544' -notin $allowed) {
        throw 'Dedicated registered task lacks trusted administrators; do not enable.'
    }
    if ($RegisterDedicatedCommissioning) {
        Write-Output 'PASS: dedicated commissioning task created DISABLED, with no triggers and a protected task ACL.'
    } else {
        Write-Output 'PASS: dedicated backup task created DISABLED with create-only registration and protected task ACL.'
    }
    return
}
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
