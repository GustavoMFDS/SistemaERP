#requires -Version 5.1
# Disposable hosted Windows only. Never contact PostgreSQL, SMB or install ERP.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:OS -ne 'Windows_NT') {
    throw 'Real batch identity fixture requires disposable GitHub-hosted Windows.'
}
$id=[Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $principal=[Security.Principal.WindowsPrincipal]::new($id)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Real batch identity fixture requires elevation.'
    }
} finally { $id.Dispose() }
$nonce=[Guid]::NewGuid().ToString('N')
$name='EsteriumB'+$nonce.Substring(0,10)
$taskName='Esterium-BatchIdentity-'+$nonce
$root=Join-Path $env:ProgramData ('Esterium-BatchIdentity-'+$nonce)
$runner=Join-Path $root 'runner.ps1'
$wrapper=Join-Path $root 'probe.ps1'
$outDir=Join-Path $root 'result'
$result=Join-Path $outDir 'result.txt'
$absent=Join-Path $root 'never-created.json'
$createdUser=$false
$createdRoot=$false
$createdTask=$false
$secret=$null
$secure=$null
$failure=$null
function Set-FixtureAcl([string]$path,[string]$grant) {
    & icacls.exe $path '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' $grant | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not protect batch fixture directory.' }
}
try {
    if ((Test-Path -LiteralPath $root) -or (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) -or
        (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
        throw 'Unique batch fixture collision.'
    }
    $bytes=New-Object byte[] 32
    $rng=[Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $secret='Aa9!'+[BitConverter]::ToString($bytes).Replace('-','')
    $secure=ConvertTo-SecureString $secret -AsPlainText -Force
    $account=New-LocalUser -Name $name -Password $secure -Description 'Disposable Esterium batch identity test' -AccountNeverExpires
    $createdUser=$true
    $sid=$account.SID.Value
    $users=Get-LocalGroup -SID ([Security.Principal.SecurityIdentifier]::new('S-1-5-32-545'))
    if (@(Get-LocalGroupMember -Group $users | Where-Object {$_.SID.Value -eq $sid}).Count -eq 0) {
        Add-LocalGroupMember -Group $users -Member $account
    }
    foreach ($group in Get-LocalGroup) {
        if ($group.SID.Value -ne 'S-1-5-32-545' -and
            @(Get-LocalGroupMember -Group $group | Where-Object {$_.SID.Value -eq $sid}).Count -gt 0) {
            throw 'Fixture account has unexpected local group membership.'
        }
    }
    New-Item -ItemType Directory -Path $root | Out-Null
    $createdRoot=$true
    Set-FixtureAcl $root ('*'+$sid+':(OI)(CI)RX')
    New-Item -ItemType Directory -Path $outDir | Out-Null
    Set-FixtureAcl $outDir ('*'+$sid+':(OI)(CI)M')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1') -Destination $runner
    # The wrapper is admin-owned and read-only to the probe identity.
    # Only a sanitized result is writable by the fixture account.
    $body=@'
param([string]$Sid,[string]$Runner,[string]$Result,[string]$Absent)
$ErrorActionPreference='Stop'
try {
    $output=@(& $Runner -ConfigFile $Absent -BackupAccountSid $Sid -CheckOnly -CheckRuntimeIdentity)
    if (($output -join ' ') -notmatch '^PASS: dedicated runtime identity probe;') {
        throw 'Unexpected identity probe result.'
    }
    if (Test-Path -LiteralPath $Absent) { throw 'Probe created a configuration file.' }
    [IO.File]::WriteAllText($Result,'PASS')
    exit 0
} catch {
    $reason=$_.Exception.Message
    # Only the fixed policy rejection text or a generic marker is exported.
    if ($reason -notmatch '^(Runtime identity|Runtime token|Dedicated backup|Runtime identity probe)') {
        $reason='Unexpected probe failure.'
    }
    [IO.File]::WriteAllText($Result,('FAIL: '+$reason))
    exit 1
}
'@
    [IO.File]::WriteAllText($wrapper,$body,[Text.UTF8Encoding]::new($false))
    $action=New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument (
        '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "'+$wrapper+'" -Sid "'+$sid+
        '" -Runner "'+$runner+'" -Result "'+$result+'" -Absent "'+$absent+'"')
    $settings=New-ScheduledTaskSettingsSet -Disable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    $identity=New-ScheduledTaskPrincipal -UserId ($env:COMPUTERNAME+'\'+$name) -LogonType Password -RunLevel Limited
    $definition=New-ScheduledTask -Action $action -Principal $identity -Settings $settings
    # Credential stays in process memory; no native CLI password argument,
    # file, task action, or log contains it.
    $createdTask=$true
    try {
        Register-ScheduledTask -TaskName $taskName -InputObject $definition -User ($env:COMPUTERNAME+'\'+$name) -Password $secret | Out-Null
    } catch { throw 'Disposable Password-logon task registration failed.' }
    $secret=$null
    $secure.Dispose(); $secure=$null
    $registered=Get-ScheduledTask -TaskName $taskName
        $registeredSid=$registered.Principal.UserId
    if ($registeredSid -notmatch '^S-1-') {
        $registeredSid=([Security.Principal.NTAccount]::new($registeredSid)).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    if ($registered.State -ne 'Disabled' -or $registeredSid -ne $sid -or
        $registered.Principal.LogonType -ne 'Password' -or $registered.Principal.RunLevel -ne 'Limited' -or
        @($registered.Actions).Count -ne 1 -or $registered.Actions[0].Arguments -cne $action.Arguments -or
        @($registered.Triggers | Where-Object {$_}).Count -ne 0) {
        throw 'Registered fixture task differs from its disabled, manual-only definition.'
    }
    Write-Output 'PASS: disposable task registered disabled with Password logon and Limited run level.'
    Enable-ScheduledTask -TaskName $taskName | Out-Null
    Start-ScheduledTask -TaskName $taskName
    $deadline=[DateTime]::UtcNow.AddSeconds(90)
    do {
        Start-Sleep -Seconds 1
        $state=(Get-ScheduledTask -TaskName $taskName).State
        $info=Get-ScheduledTaskInfo -TaskName $taskName
        if ((Test-Path -LiteralPath $result) -and $state -ne 'Running' -and $state -ne 'Queued') { break }
    } while ([DateTime]::UtcNow -lt $deadline)
    if (-not (Test-Path -LiteralPath $result)) {
        throw ('Real batch identity probe did not return a result; scheduler code '+$info.LastTaskResult)
    }
    $message=[IO.File]::ReadAllText($result)
    if ($message -cne 'PASS' -or $info.LastTaskResult -ne 0 -or $state -ne 'Ready') {
        throw ('Real batch identity probe failed: '+$message+'; scheduler code '+$info.LastTaskResult)
    }
    if (Test-Path -LiteralPath $absent) { throw 'Probe wrote a configuration file.' }
    Write-Output 'PASS: actual dedicated local account, batch token, no database or network access.'
} catch {
    $failure=$_.Exception.Message
} finally {
    $secret=$null
    if ($null -ne $secure) { $secure.Dispose() }
    if ($createdTask) {
        try {
            $existing=Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if ($existing) {
                if ($existing.State -in @('Running','Queued')) { Stop-ScheduledTask -TaskName $taskName }
                Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
            }
            if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { throw 'Fixture task remains.' }
        } catch { $failure='Fixture task cleanup failed; disposable runner must be discarded.' }
    }
    if ($createdUser) {
        try {
            Remove-LocalUser -Name $name
            if (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) { throw 'Fixture account remains.' }
        } catch { $failure='Fixture account cleanup failed; disposable runner must be discarded.' }
    }
    if ($createdRoot -and (Test-Path -LiteralPath $root)) {
        try { Remove-Item -LiteralPath $root -Recurse -Force } catch { $failure='Fixture directory cleanup failed.' }
    }
}
if ($failure) { throw $failure }
Write-Output 'PASS: disposable batch account, task and files removed.'
