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
$grantedBatchRight=$false
$createdRoot=$false
$createdTask=$false
$secret=$null
$secure=$null
$failure=$null
$eventLog='Microsoft-Windows-TaskScheduler/Operational'
$eventStart=Get-Date
$logWasEnabled=$null
function Write-TaskDiagnostics {
    try {
        $task=Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
        $info=Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop
        Write-Output ('Task state='+$task.State+'; Enabled='+$task.Settings.Enabled+'; AllowDemandStart='+$task.Settings.AllowDemandStart+'; LastTaskResult='+$info.LastTaskResult+'; LastRunTime='+$info.LastRunTime)
        $events=@(Get-WinEvent -FilterHashtable @{LogName=$eventLog;StartTime=$eventStart} -ErrorAction SilentlyContinue)
        foreach($event in $events){
            $xml=[xml]$event.ToXml()
            $values=@($xml.Event.EventData.Data)
            if (@($values | Where-Object { $_.InnerText -eq ('\'+$taskName) }).Count -eq 0) { continue }
            $codes=@($values | Where-Object {$_.GetAttribute('Name') -in @('ResultCode','ErrorCode','ErrorValue')} | ForEach-Object { $_.InnerText } | Where-Object {$_ -match '^(0x[0-9a-fA-F]+|[0-9]+)$'})
            Write-Output ('Scheduler event '+$event.Id+'; codes='+($codes -join ','))
        }
    } catch { Write-Output 'Scheduler diagnostic unavailable.' }
}
function Initialize-FixtureLsa {
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
public static class EsteriumFixtureBatchLsa {
    [StructLayout(LayoutKind.Sequential)] private struct OA { public uint Length; public IntPtr RootDirectory,ObjectName; public uint Attributes; public IntPtr SecurityDescriptor,SecurityQualityOfService; }
    [StructLayout(LayoutKind.Sequential)] private struct US { public ushort Length,MaximumLength; public IntPtr Buffer; }
    [DllImport("advapi32.dll")] private static extern uint LsaOpenPolicy(IntPtr systemName,ref OA attrs,uint access,out IntPtr policy);
    [DllImport("advapi32.dll")] private static extern uint LsaAddAccountRights(IntPtr policy,IntPtr sid,[In] US[] rights,uint count);
    [DllImport("advapi32.dll")] private static extern uint LsaRemoveAccountRights(IntPtr policy,IntPtr sid,[MarshalAs(UnmanagedType.U1)] bool allRights,[In] US[] rights,uint count);
    [DllImport("advapi32.dll")] private static extern uint LsaEnumerateAccountRights(IntPtr policy,IntPtr sid,out IntPtr rights,out uint count);
    [DllImport("advapi32.dll")] private static extern uint LsaFreeMemory(IntPtr buffer);
    [DllImport("advapi32.dll")] private static extern uint LsaClose(IntPtr policy);
    [DllImport("advapi32.dll")] private static extern uint LsaNtStatusToWinError(uint status);
    private static void Check(uint status) { if(status!=0) throw new Win32Exception((int)LsaNtStatusToWinError(status)); }
    private static IntPtr SidPtr(string value) {
        var sid=new SecurityIdentifier(value); var bytes=new byte[sid.BinaryLength];
        sid.GetBinaryForm(bytes,0); var ptr=Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes,0,ptr,bytes.Length); return ptr;
    }
    public static bool HasRight(string value,string right) {
        IntPtr policy=IntPtr.Zero,sid=IntPtr.Zero,rights=IntPtr.Zero;
        try {
            sid=SidPtr(value); var attrs=new OA(); attrs.Length=(uint)Marshal.SizeOf(typeof(OA));
            Check(LsaOpenPolicy(IntPtr.Zero,ref attrs,0x800,out policy));
            uint count; uint status=LsaEnumerateAccountRights(policy,sid,out rights,out count);
            if(status==0xC0000034) return false;
            Check(status); int stride=Marshal.SizeOf(typeof(US));
            for(uint i=0;i<count;i++) {
                var item=(US)Marshal.PtrToStructure(IntPtr.Add(rights,checked((int)i*stride)),typeof(US));
                if(String.Equals(Marshal.PtrToStringUni(item.Buffer,item.Length/2),right,StringComparison.OrdinalIgnoreCase)) return true;
            }
            return false;
        } finally { if(rights!=IntPtr.Zero)LsaFreeMemory(rights); if(policy!=IntPtr.Zero)LsaClose(policy); if(sid!=IntPtr.Zero)Marshal.FreeHGlobal(sid); }
    }
    public static void SetBatchRight(string value,bool grant) {
        IntPtr policy=IntPtr.Zero,sid=IntPtr.Zero,text=IntPtr.Zero;
        try {
            sid=SidPtr(value); var attrs=new OA(); attrs.Length=(uint)Marshal.SizeOf(typeof(OA));
            Check(LsaOpenPolicy(IntPtr.Zero,ref attrs,grant?0x810u:0x800u,out policy));
            string right="SeBatchLogonRight"; text=Marshal.StringToHGlobalUni(right);
            var entry=new US {Length=(ushort)(right.Length*2),MaximumLength=(ushort)((right.Length+1)*2),Buffer=text};
            if(grant) Check(LsaAddAccountRights(policy,sid,new US[]{entry},1));
            else Check(LsaRemoveAccountRights(policy,sid,false,new US[]{entry},1));
        } finally { if(text!=IntPtr.Zero)Marshal.FreeHGlobal(text); if(policy!=IntPtr.Zero)LsaClose(policy); if(sid!=IntPtr.Zero)Marshal.FreeHGlobal(sid); }
    }
}
"@
}
function Set-FixtureAcl([string]$path,[string]$grant) {
    & icacls.exe $path '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' $grant | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not protect batch fixture directory.' }
}
try {
    if ((Test-Path -LiteralPath $root) -or (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) -or
        (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) {
        throw 'Unique batch fixture collision.'
    }
    $channel=Get-WinEvent -ListLog $eventLog
    $logWasEnabled=$channel.IsEnabled
    if (-not $logWasEnabled) {
        $channel.IsEnabled=$true
        $channel.SaveChanges()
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
    Initialize-FixtureLsa
    if ([EsteriumFixtureBatchLsa]::HasRight($sid,'SeDenyBatchLogonRight')) {
        throw 'Fixture account has explicit batch deny; refusing to override.'
    }
    if ([EsteriumFixtureBatchLsa]::HasRight($sid,'SeBatchLogonRight')) {
        throw 'New fixture account unexpectedly has an explicit batch right.'
    }
    $grantedBatchRight=$true
    [EsteriumFixtureBatchLsa]::SetBatchRight($sid,$true)
    if (-not [EsteriumFixtureBatchLsa]::HasRight($sid,'SeBatchLogonRight')) {
        throw 'Fixture batch logon right could not be verified.'
    }
    Write-Output 'PASS: explicit Batch logon right granted only to disposable account SID.'
    New-Item -ItemType Directory -Path $root | Out-Null
    $createdRoot=$true
    Set-FixtureAcl $root ('*'+$sid+':(OI)(CI)RX')
    & icacls.exe $root '/setowner' '*S-1-5-32-544' | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Fixture root owner failed.'}
    New-Item -ItemType Directory -Path $outDir | Out-Null
    Set-FixtureAcl $outDir ('*'+$sid+':(OI)(CI)M')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1') -Destination $runner
    # Isolated protected input fixture. Do not impersonate or invoke PostgreSQL;
    # validate the actual filesystem ACL under the scheduled account instead.
    $protected=Join-Path $root 'protected'
    New-Item -ItemType Directory -Path $protected | Out-Null
    Set-FixtureAcl $protected ('*'+$sid+':(OI)(CI)RX')
    & icacls.exe $protected '/setowner' '*S-1-5-32-544' | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Fixture protected directory owner failed.'}
    $fixtureConfig=Join-Path $protected 'backup-config.json'
    $fixturePass=Join-Path $protected 'pgpass.secret'
    $fixtureCA=Join-Path $protected 'ca.crt'
    # The installed-tools layout is simulated only in the controller's
    # process environment. No installed files or binaries are executed.
    $fixtureProgramFiles=Join-Path $protected 'ProgramFiles'
    $fixtureBin=Join-Path $fixtureProgramFiles 'PostgreSQL\16\bin'
    [IO.Directory]::CreateDirectory($fixtureBin)|Out-Null
    foreach($dir in @($fixtureProgramFiles,(Join-Path $fixtureProgramFiles 'PostgreSQL'),(Join-Path $fixtureProgramFiles 'PostgreSQL\16'),$fixtureBin)){
        & icacls.exe $dir '/setowner' '*S-1-5-32-544'|Out-Null
        if($LASTEXITCODE -ne 0){throw 'Fixture tools directory owner failed.'}
    }
    foreach($exe in @('pg_dump.exe','pg_restore.exe','psql.exe')){
        $file=Join-Path $fixtureBin $exe
        [IO.File]::WriteAllText($file,'synthetic-not-executable')
        & icacls.exe $file '/setowner' '*S-1-5-32-544'|Out-Null
        if($LASTEXITCODE -ne 0){throw 'Fixture tool owner failed.'}
    }
    $fixtureArchive=Join-Path $root 'never-created-archives'
    $fixtureSettings=[ordered]@{
        PGHOST='localhost'; PGPORT='5432'; PGUSER='esterium_backup'; PGDATABASE='esterium'
        PGPASSFILE=$fixturePass; PGSSLROOTCERT=$fixtureCA; PostgresBin=$fixtureBin
        BackupDir=$fixtureArchive; ExternalBackupDir='\\not-contacted.invalid\backup'; RetentionDays=14
    }
    [IO.File]::WriteAllText($fixtureConfig,($fixtureSettings|ConvertTo-Json -Compress))
    [IO.File]::WriteAllText($fixturePass,'synthetic-not-a-password')
    [IO.File]::WriteAllText($fixtureCA,'synthetic-not-a-certificate')
    foreach($file in @($fixtureConfig,$fixturePass,$fixtureCA)) {
        & icacls.exe $file '/inheritance:r' '/grant:r' '*S-1-5-18:F' '*S-1-5-32-544:F' ('*'+$sid+':R') | Out-Null
        if($LASTEXITCODE -ne 0){throw 'Fixture protected input ACL failed.'}
        & icacls.exe $file '/setowner' '*S-1-5-32-544' | Out-Null
        if($LASTEXITCODE -ne 0){throw 'Fixture protected input owner failed.'}
    }
    $savedProgramFiles=$env:ProgramFiles
    try {
        $env:ProgramFiles=$fixtureProgramFiles
        $check=@(& $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly) -join ' '
        if($check -notmatch 'PASS: protected backup task configuration validated; no database, share or scheduler accessed'){
            throw 'Dedicated protected configuration CheckOnly did not pass.'
        }
        $registration=Join-Path $PSScriptRoot 'register-esterium-backup-task.ps1'
        $plan=@(& $registration -ConfigFile $fixtureConfig -BackupAccountSid $sid -InstallDir (Join-Path $fixtureProgramFiles 'EsteriumERP')) -join ' '
        if($plan -notmatch 'dedicated local SID; Password logon; Limited run level; initially disabled' -or
            $plan -notmatch 'actual registration and dedicated backup execution are not enabled'){
            throw 'Dedicated registration plan did not pass.'
        }
        if(Test-Path -LiteralPath $fixtureArchive){throw 'Plan created archive directory.'}
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Plan created a production-named task.'}
        Write-Output 'PASS: full dedicated CheckOnly and registration PLAN with synthetic protected inputs.'
        # Inject a forbidden reader, verify fail closed, restore exact ACL.
        $originalAcl=Get-Acl -LiteralPath $fixturePass
        try {
            & icacls.exe $fixturePass '/grant:r' '*S-1-5-32-545:R'|Out-Null
            if($LASTEXITCODE -ne 0){throw 'Fixture negative ACL setup failed.'}
            $denied=$false
            try { & $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly|Out-Null }
            catch { $denied=$_.Exception.Message -match 'unapproved Windows identity' }
            if(-not $denied){throw 'Dedicated CheckOnly accepted forbidden credential reader.'}
        } finally { Set-Acl -LiteralPath $fixturePass -AclObject $originalAcl }
        $check=@(& $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly) -join ' '
        if($check -notmatch 'PASS: protected backup task configuration validated'){throw 'Restored ACL was rejected.'}
        Write-Output 'PASS: forbidden credential reader rejected; restored ACL accepted.'
    } finally { $env:ProgramFiles=$savedProgramFiles }
    $fixtureHashes=@{}
    foreach($file in @($fixtureConfig,$fixturePass,$fixtureCA)) {
        $fixtureHashes[$file]=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    }
    # The wrapper is admin-owned and read-only to the probe identity.
    # Only a sanitized result is writable by the fixture account.
    $body=@'
param([string]$Sid,[string]$Runner,[string]$Result,[string]$Absent)
$ErrorActionPreference='Stop'
try {
    # Capture the actual scheduled-process token, not the administrator's
    # token and not a synthetic substitute. Export only bounded SID classes,
    # numeric flags and canonical privilege names.
    $ast=[System.Management.Automation.Language.Parser]::ParseFile($Runner,[ref]$null,[ref]$null)
    $fn=$ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-BackupTokenDetails'},$true)
    if (-not $fn) { throw 'Missing native token inventory helper.' }
    . ([scriptblock]::Create($fn.Extent.Text))
    $current=[Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $details=Get-BackupTokenDetails $current
        $lines=@(foreach ($group in $details.Groups) {
            $value=$group.Sid
            if ($value -match '^S-1-5-21-(?:[0-9]+-){3}([0-9]+)$') { $value='ACCOUNT-DOMAIN-RID-'+$Matches[1] }
            elseif ($value -match '^S-1-5-5-[0-9]+-[0-9]+$') { $value='LOGON-SESSION' }
            elseif ($value -notmatch '^S-1-(?:1|2|3|5|16|18)-(?:[0-9]+-)?[0-9]+$') { $value='OTHER-SID-AUTHORITY-'+($value.Split('-')[2]) }
            'GROUP '+$value+' FLAGS '+('{0:X8}' -f $group.Attributes)
        })
        $lines+=@(foreach ($priv in $details.Privileges) {
            if ($priv.Name -match '^Se[A-Za-z]+Privilege$') { 'PRIV '+$priv.Name+' FLAGS '+('{0:X8}' -f $priv.Attributes) }
        })
        [IO.File]::WriteAllLines(($Result+'.token'),[string[]]$lines)
    } finally { $current.Dispose() }
    $output=@(& $Runner -ConfigFile $Absent -BackupAccountSid $Sid -CheckOnly -CheckRuntimeIdentity)
    if (($output -join ' ') -notmatch '^PASS: dedicated runtime identity probe;') {
        throw 'Unexpected identity probe result.'
    }
    if (Test-Path -LiteralPath $Absent) { throw 'Probe created a configuration file.' }
    # Prove READ succeeds and opening each protected file for WRITE fails.
    # OpenOrCreate/Delete are intentionally not used on protected inputs.
    $protected=Join-Path (Split-Path -Parent $Runner) 'protected'
    foreach ($name in @('backup-config.json','pgpass.secret','ca.crt')) {
        $path=Join-Path $protected $name
        $read=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try { if($read.Length -lt 1){throw 'Empty synthetic input.'} }
        finally { $read.Dispose() }
        $denied=$false
        try {
            $write=[IO.File]::Open($path,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::Read)
            $write.Dispose()
        } catch [UnauthorizedAccessException] { $denied=$true }
        if(-not $denied){throw 'Protected fixture input write access was not denied.'}
    }
    $denied=$false
    $newPath=Join-Path $protected 'unexpected-write.tmp'
    try {
        $write=[IO.File]::Open($newPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
        $write.Dispose()
    } catch [UnauthorizedAccessException] { $denied=$true }
    if(-not $denied){throw 'Protected fixture directory write access was not denied.'}
    [IO.File]::WriteAllText(($Result+'.acl'),'PASS: 3 readable inputs; 3 denied writes; 1 denied directory create.')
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
    $settings=New-ScheduledTaskSettingsSet -Disable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 2)
    $identity=New-ScheduledTaskPrincipal -UserId ($env:COMPUTERNAME+'\'+$name) -LogonType Password -RunLevel Limited
    $definition=New-ScheduledTask -Action $action -Principal $identity -Settings $settings
    # Credential stays in process memory; no native CLI password argument,
    # file, task action, or log contains it.
    $createdTask=$true
    try {
        Register-ScheduledTask -TaskName $taskName -InputObject $definition -User ($env:COMPUTERNAME+'\'+$name) -Password $secret | Out-Null
    } catch { throw 'Disposable Password-logon task registration failed.' }
    # Check whether Windows itself accepts the account for batch logon.
    # Do not grant rights or alter security policy as part of this diagnostic.
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class EsteriumBatchLogonDiagnostic {
    [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    private static extern bool LogonUser(string user,string domain,string password,int logonType,int provider,out IntPtr token);
    [DllImport("kernel32.dll", SetLastError=true)]
    private static extern bool CloseHandle(IntPtr handle);
    public static int Probe(string user,string domain,string password) {
        IntPtr token;
        if(!LogonUser(user,domain,password,4,0,out token)) return Marshal.GetLastWin32Error();
        CloseHandle(token);
        return 0;
    }
}
"@
    $batchCode=[EsteriumBatchLogonDiagnostic]::Probe($name,$env:COMPUTERNAME,$secret)
    $secret=$null
    $secure.Dispose(); $secure=$null
    Write-Output ('Native batch logon result='+$batchCode)
    if ($batchCode -ne 0) { throw ('Native Windows batch logon failed with Win32 code '+$batchCode) }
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
    $enabled=Get-ScheduledTask -TaskName $taskName
    if ($enabled.State -eq 'Disabled' -or -not $enabled.Settings.Enabled -or -not $enabled.Settings.AllowDemandStart) {
        throw 'Disposable task is not ready for an on-demand run.'
    }
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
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
    $tokenPath=$result+'.token'
    if (Test-Path -LiteralPath $tokenPath -PathType Leaf) {
        $tokenFile=Get-Item -LiteralPath $tokenPath -Force
        if (($tokenFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $tokenFile.Length -gt 16384) {
            throw 'Unexpected diagnostic token file.'
        }
        $tokenLines=@([IO.File]::ReadAllLines($tokenPath))
        if ($tokenLines.Count -gt 128 -or @($tokenLines | Where-Object {
            $_ -notmatch '^(?:GROUP (?:S-1-(?:1|2|3|5|16|18)-(?:[0-9]+-)?[0-9]+|ACCOUNT-DOMAIN-RID-[0-9]+|LOGON-SESSION|OTHER-SID-AUTHORITY-[0-9]+)|PRIV Se[A-Za-z]+Privilege) FLAGS [0-9A-F]{8}$'
        }).Count -ne 0) { throw 'Invalid token diagnostic format.' }
        $tokenLines | ForEach-Object { Write-Output ('TOKEN '+$_) }
    } else { throw 'Scheduled token inventory missing.' }
    $message=[IO.File]::ReadAllText($result)
    if ($message -cne 'PASS' -or $info.LastTaskResult -ne 0 -or $state -ne 'Ready') {
        throw ('Real batch identity probe failed: '+$message+'; scheduler code '+$info.LastTaskResult)
    }
    if (Test-Path -LiteralPath $absent) { throw 'Probe wrote a configuration file.' }
    $aclPath=$result+'.acl'
    if(-not (Test-Path -LiteralPath $aclPath -PathType Leaf)){throw 'Missing protected ACL result.'}
    $aclFile=Get-Item -LiteralPath $aclPath -Force
    if(($aclFile.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $aclFile.Length -gt 256){throw 'Unsafe protected ACL result.'}
    if([IO.File]::ReadAllText($aclPath) -cne 'PASS: 3 readable inputs; 3 denied writes; 1 denied directory create.'){throw 'Unexpected protected ACL result.'}
    foreach($file in $fixtureHashes.Keys){
        if((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -cne $fixtureHashes[$file]){throw 'Protected input bytes changed.'}
    }
    if(Test-Path -LiteralPath (Join-Path $protected 'unexpected-write.tmp')){throw 'Unexpected protected directory write.'}
    Write-Output 'PASS: actual Batch token read three protected synthetic inputs; all four write attempts denied; SHA-256 unchanged.'
    Write-Output 'PASS: actual dedicated local account, batch token, no database or network access.'
} catch {
    $failure=$_.Exception.Message
    if ($createdTask) { Write-TaskDiagnostics }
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
    if ($grantedBatchRight) {
        try {
            if ([EsteriumFixtureBatchLsa]::HasRight($sid,'SeBatchLogonRight')) {
                [EsteriumFixtureBatchLsa]::SetBatchRight($sid,$false)
            }
            if ([EsteriumFixtureBatchLsa]::HasRight($sid,'SeBatchLogonRight')) {
                throw 'Fixture Batch logon right remains.'
            }
            Write-Output 'PASS: fixture Batch logon right revoked.'
        } catch { $failure='Fixture Batch logon right cleanup failed; discard runner.' }
    }
    if ($createdUser) {
        try {
            Remove-LocalUser -Name $name
            if (Get-LocalUser -Name $name -ErrorAction SilentlyContinue) { throw 'Fixture account remains.' }
        } catch { $failure='Fixture account cleanup failed; disposable runner must be discarded.' }
    }
    if ($logWasEnabled -eq $false) {
        try { $channel=Get-WinEvent -ListLog $eventLog; $channel.IsEnabled=$false; $channel.SaveChanges() }
        catch { $failure='Fixture event log setting cleanup failed.' }
    }
    if ($createdRoot -and (Test-Path -LiteralPath $root)) {
        try { Remove-Item -LiteralPath $root -Recurse -Force } catch { $failure='Fixture directory cleanup failed.' }
    }
}
if ($failure) { throw $failure }
Write-Output 'PASS: disposable batch account, task and files removed.'
