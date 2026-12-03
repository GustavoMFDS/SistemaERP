#requires -Version 5.1
# Disposable hosted Windows only. Never contact PostgreSQL or SMB.
param(
    [switch]$SignedInstalledProvisioning,
    [string]$ApprovedManifestSHA256='',
    [string]$TrustedPublisherThumbprint=''
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:OS -ne 'Windows_NT') {
    throw 'Real batch identity fixture requires disposable GitHub-hosted Windows.'
}
if ($SignedInstalledProvisioning -and (
    $env:ESTERIUM_FULL_INSTALL_DISPOSABLE_CI -ne '1' -or
    $ApprovedManifestSHA256 -cnotmatch '^[A-Fa-f0-9]{64}$' -or
    $TrustedPublisherThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$')) {
    throw 'Signed backup provisioning fixture requires trusted disposable full-install lab approval.'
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
$dailyTaskName='Esterium-DailyRegistration-'+$nonce
$createdDailyTask=$false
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
$createdSignedDailyTask=$false
$createdSignedCommissioningTask=$false
$signedCommissioningTaskName='EsteriumERP-Backup-Commissioning'
$secret=$null
$secure=$null
$failure=$null
$publishedByFixture=$false
$publishedConfig=''
$publishedHash=''
$signedTarget=Join-Path $env:ProgramData 'Esterium\BackupConfig'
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
        BackupDir=$fixtureArchive; ExternalBackupDir='\\not-contacted\backup'; RetentionDays=14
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
            $plan -notmatch 'disabled commissioning task with no triggers'){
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
    if($SignedInstalledProvisioning){
        $install=Join-Path $env:ProgramFiles 'EsteriumERP'
        $tools=Join-Path $install 'tools'
        $signedRunner=Join-Path $tools 'run-esterium-scheduled-backup.ps1'
        $provision=Join-Path $tools 'provision-esterium-backup-config.ps1'
        $signedGate=Join-Path $tools 'check-esterium-signed-release.ps1'
        if(Test-Path -LiteralPath $signedTarget){throw 'Signed fixture refuses preexisting BackupConfig.'}
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Signed fixture refuses preexisting backup task.'}
        if((Get-Service -Name 'EsteriumERP' -ErrorAction Stop).Status -ne 'Running'){throw 'Signed fixture requires ready installed ERP.'}
        Write-Output 'STEP: installed signed release verification.'
        & $signedGate -BundleDir $install -ExpectedManifestSHA256 $ApprovedManifestSHA256 -ExpectedPublisherThumbprint $TrustedPublisherThumbprint|Out-Null
        $argsForProvision=@{
            PasswordFile=$fixturePass;RootCertificate=$fixtureCA
            ExternalBackupDir='\\not-contacted\backup'
            PostgresBin=(Join-Path $env:ProgramFiles 'PostgreSQL\16\bin')
            BackupDir=$fixtureArchive;InstallDir=$install
            BackupAccountSid=$sid;ApprovedManifestSHA256=$ApprovedManifestSHA256
            TrustedPublisherThumbprint=$TrustedPublisherThumbprint
        }
        $inputHashes=@{}
        foreach($inputPath in @($fixturePass,$fixtureCA)){$inputHashes[$inputPath]=(Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash}
        Write-Output 'STEP: signed provision PLAN and false approval refusal.'
        $plan=@(& $provision @argsForProvision)-join ' '
        if($plan -notmatch 'PLAN: no files, credentials, database, SMB or scheduled task changed'){throw 'Signed provision PLAN failed.'}
        foreach($field in @('ApprovedManifestSHA256','TrustedPublisherThumbprint')){
            $bad=$argsForProvision.Clone()
            $bad[$field]='0'*$bad[$field].Length
            $denied=$false
            try {& $provision @bad -Apply|Out-Null} catch {
                $denied=$_.Exception.Message -match 'approved publisher|approved SHA-256|independently approved|independent release'
            }
            if(-not $denied -or (Test-Path -LiteralPath $signedTarget)){throw 'Signed fixture accepted false approval.'}
        }
        Write-Output 'STEP: signed provisioning Apply.'
        $apply=@(& $provision @argsForProvision -Apply)-join ' '
        $publishedByFixture=Test-Path -LiteralPath $signedTarget -PathType Container
        if(-not $publishedByFixture -or $apply -notmatch 'PASS: protected backup configuration staged'){throw 'Signed provisioning did not publish.'}
        $publishedConfig=Join-Path $signedTarget 'backup-config.json'
        $publishedHash=(Get-FileHash -LiteralPath $publishedConfig -Algorithm SHA256).Hash
        $check=@(& $signedRunner -ConfigFile $publishedConfig -BackupAccountSid $sid -CheckOnly)-join ' '
        if($check -notmatch 'PASS: protected backup task configuration validated'){throw 'Installed signed CheckOnly failed.'}
        $repeatDenied=$false
        try{& $provision @argsForProvision -Apply|Out-Null}catch{$repeatDenied=$_.Exception.Message -match 'already exists; refusing replacement'}
        if(-not $repeatDenied -or (Get-FileHash -LiteralPath $publishedConfig -Algorithm SHA256).Hash -cne $publishedHash){throw 'Signed provisioning replaced existing config.'}
        foreach($inputPath in $inputHashes.Keys){
            if((Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash -cne $inputHashes[$inputPath]){throw 'Signed provision changed input bytes.'}
        }
        if(Test-Path -LiteralPath $fixtureArchive){throw 'Signed provision created archives.'}
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Signed provision registered a backup task.'}
        $staging=@(Get-ChildItem -LiteralPath (Split-Path -Parent $signedTarget) -Filter '.esterium-backup-config-*' -Force)
        if($staging.Count -ne 0){throw 'Signed provision left staging directories.'}
        Write-Output 'PASS: signed installed provision PLAN, false approval refusal, atomic publication, installed CheckOnly and repeat refusal.'
    }
    # Separate initial archive commissioning fixture; no backup data is written.
    # Root grants create-files but not delete-root or change-ACL; file children
    # inherit Modify. Verify the actual ACL and reject a shared reader.
    [IO.Directory]::CreateDirectory($fixtureArchive)|Out-Null
    $archiveAcl=[Security.AccessControl.DirectorySecurity]::new()
    $archiveAcl.SetAccessRuleProtection($true,$false)
    $adminSid=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $archiveAcl.SetOwner($adminSid)
    foreach($trustedSid in @('S-1-5-18','S-1-5-32-544')){
        $rule=[Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($trustedSid),'FullControl','ContainerInherit,ObjectInherit','None','Allow')
        $archiveAcl.AddAccessRule($rule)
    }
    $backupSid=[Security.Principal.SecurityIdentifier]::new($sid)
    $rootRule=[Security.AccessControl.FileSystemAccessRule]::new($backupSid,'ReadAndExecute,WriteData','None','None','Allow')
    $childRule=[Security.AccessControl.FileSystemAccessRule]::new($backupSid,'Modify','ObjectInherit','InheritOnly','Allow')
    $archiveAcl.AddAccessRule($rootRule)
    $archiveAcl.AddAccessRule($childRule)
    Set-Acl -LiteralPath $fixtureArchive -AclObject $archiveAcl
    $savedProgramFiles=$env:ProgramFiles
    try {
        $env:ProgramFiles=$fixtureProgramFiles
        $archiveCheck=@(& $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly -CheckArchiveDirectory)-join ' '
        if($archiveCheck -notmatch 'PASS: initial dedicated archive commissioning ACL'){throw 'Archive commissioning did not pass.'}
        $originalArchiveAcl=Get-Acl -LiteralPath $fixtureArchive
        try {
            & icacls.exe $fixtureArchive '/grant:r' '*S-1-5-32-545:R'|Out-Null
            if($LASTEXITCODE -ne 0){throw 'Archive negative ACL setup failed.'}
            $denied=$false
            try{& $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly -CheckArchiveDirectory|Out-Null}
            catch{$denied=$_.Exception.Message -match 'archive grants access to an unapproved identity'}
            if(-not $denied){throw 'Archive commissioning accepted shared reader.'}
        }finally{Set-Acl -LiteralPath $fixtureArchive -AclObject $originalArchiveAcl}
        $archiveCheck=@(& $runner -ConfigFile $fixtureConfig -BackupAccountSid $sid -CheckOnly -CheckArchiveDirectory)-join ' '
        if($archiveCheck -notmatch 'PASS: initial dedicated archive commissioning ACL'){throw 'Restored archive ACL rejected.'}
        Write-Output 'PASS: empty dedicated archive commissioning, forbidden reader rejection and restored ACL.'
    }finally{$env:ProgramFiles=$savedProgramFiles}
    $fixtureHashes=@{}
    foreach($file in @($fixtureConfig,$fixturePass,$fixtureCA)) {
        $fixtureHashes[$file]=(Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
    }
    $archiveInitialSddl=(Get-Acl -LiteralPath $fixtureArchive).Sddl
    # The archive is empty and unique to this disposable fixture.
    # The wrapper is admin-owned and read-only to the probe identity.
    # Only a sanitized result is writable by the fixture account.
    $body=@'
param([string]$Sid,[string]$Runner,[string]$Result,[string]$Absent,[string]$PublishedConfig,[string]$SignedRunner)
$ErrorActionPreference='Stop'
$stage='identity'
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
    $stage='runtime-missing-config'
    $denied=$false
    try { & $Runner -ConfigFile $Absent -BackupAccountSid $Sid | Out-Null }
    catch { $denied=$_.Exception.Message -match 'configuration.*(missing|exist|found)' }
    if(-not $denied -or (Test-Path -LiteralPath $Absent)){throw 'Dedicated runtime did not stop at missing configuration.'}
    # Prove READ succeeds and opening each protected file for WRITE fails.
    # OpenOrCreate/Delete are intentionally not used on protected inputs.
    $stage='protected-input'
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
    # Exercise the actual local filesystem operations of the backup writer.
    # These are inert sentinels, not database dumps or production backups.
    $stage='archive-path'
    $archive=Join-Path (Split-Path -Parent $Runner) 'never-created-archives'
    if(-not [IO.Directory]::Exists($archive)){throw 'Disposable archive missing.'}
    $temp=Join-Path $archive '.sentinel.tmp'
    $final=Join-Path $archive 'sentinel.dump'
    $status=Join-Path $archive 'backup-status.json'
    $statusTemp=Join-Path $archive '.status.tmp'
    $lockPath=Join-Path $archive '.esterium-backup.lock'
    $payload='disposable archive sentinel'
    $stage='archive-create'
    $stream=[IO.File]::Open($temp,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try{
        $bytes=[Text.Encoding]::UTF8.GetBytes($payload)
        $stream.Write($bytes,0,$bytes.Length)
        $stream.Flush($true)
    }finally{$stream.Dispose()}
    $stage='archive-hash'
    $before=(Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
    $stage='archive-rename'
    [IO.File]::Move($temp,$final)
    if([IO.File]::ReadAllText($final) -cne $payload -or (Get-FileHash -LiteralPath $final -Algorithm SHA256).Hash -cne $before){
        throw 'Archive rename or hash verification failed.'
    }
    $stage='archive-status-create'
    [IO.File]::WriteAllText($status,'old')
    [IO.File]::WriteAllText($statusTemp,'new')
    $stage='archive-status-replace'
    [IO.File]::Replace($statusTemp,$status,[NullString]::Value)
    if([IO.File]::ReadAllText($status) -cne 'new' -or [IO.File]::Exists($statusTemp)){throw 'Archive status replacement failed.'}
    $stage='archive-lock-open'
    $lock=[IO.File]::Open($lockPath,[IO.FileMode]::OpenOrCreate,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try{
    $stage='archive-lock-contention'
        $contended=$false
        try{
            $other=[IO.File]::Open($lockPath,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
            $other.Dispose()
        }catch [IO.IOException]{
            $cause=$_.Exception
            while($cause.InnerException){$cause=$cause.InnerException}
            $contended=$cause -is [IO.IOException] -and ($cause.HResult -band 0xFFFF) -eq 32
        }
        if(-not $contended){throw 'Exclusive archive lock did not reject a second open.'}
    }finally{$lock.Dispose()}
    $stage='archive-file-delete'
    foreach($file in @($final,$status,$lockPath)){[IO.File]::Delete($file)}
    if(@(Get-ChildItem -LiteralPath $archive -Force).Count){throw 'Archive sentinel cleanup incomplete.'}
    $denied=$false
    $stage='archive-subdir-denial'
    try{[IO.Directory]::CreateDirectory((Join-Path $archive 'unexpected-subdirectory'))|Out-Null}
    catch [UnauthorizedAccessException]{$denied=$true}
    if(-not $denied){throw 'Archive subdirectory creation was not denied.'}
    $stage='archive-root-denial'
    # .NET Framework Directory.Delete can report a generic IOException on
    # access denial. Demand the exact native Win32 result instead of treating
    # arbitrary I/O errors (nonempty directory, sharing violation) as PASS.
    # Only the empty, unique disposable fixture directory is targeted.
    if(@(Get-ChildItem -LiteralPath $archive -Force).Count){throw 'Archive root not empty before denial probe.'}
    Add-Type -Language CSharp -TypeDefinition @"
using System.Runtime.InteropServices;
public static class EsteriumFixtureArchiveDeleteProbe {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, EntryPoint="RemoveDirectoryW", ExactSpelling=true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveDirectory(string path);
    public static int Probe(string path) {
        if(RemoveDirectory(path)) return 0;
        return Marshal.GetLastWin32Error();
    }
}
"@
    $deleteCode=[EsteriumFixtureArchiveDeleteProbe]::Probe($archive)
    if($deleteCode -ne 5 -or -not [IO.Directory]::Exists($archive)){
        throw [ComponentModel.Win32Exception]::new($deleteCode)
    }
    $stage='archive-result'
    [IO.File]::WriteAllText(($Result+'.archive'),'PASS')
    $stage='published-input'
    $stage='batch-smb-module'
    $smbModule=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'WindowsPowerShell\v1.0\Modules\SmbShare\SmbShare.psd1'
    Import-Module -Name $smbModule -ErrorAction Stop
    if(-not (Get-Command 'SmbShare\New-SmbMapping' -ErrorAction Stop).Parameters.ContainsKey('RequirePrivacy')){
        throw 'Batch fixture has no encryption-enforcing SMB mapping API.'
    }
    # Enumerate local provider state only. This never opens a connection or mapping.
    $stage='batch-smb-mapping-list'
    SmbShare\Get-SmbMapping -ErrorAction Stop | Out-Null
    $stage='batch-smb-connection-list'
    SmbShare\Get-SmbConnection -ErrorAction Stop | Out-Null
    if($PublishedConfig){
        $stage='installed-signed-batch-token'
        $nativePowerShell=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $check=@(& $nativePowerShell -NoProfile -NonInteractive -ExecutionPolicy AllSigned -File $SignedRunner -ConfigFile $PublishedConfig -BackupAccountSid $Sid -CheckOnly -CheckRuntimeIdentity)
        if($LASTEXITCODE -ne 0 -or ($check -join ' ') -notmatch '^PASS: dedicated runtime identity probe;'){
            throw 'Installed AllSigned runner failed in the actual batch token.'
        }
        $stage='installed-signed-batch-config'
        $check=@(& $nativePowerShell -NoProfile -NonInteractive -ExecutionPolicy AllSigned -File $SignedRunner -ConfigFile $PublishedConfig -BackupAccountSid $Sid -CheckOnly)
        if($LASTEXITCODE -ne 0 -or ($check -join ' ') -notmatch '^PASS: protected backup task configuration validated;'){
            throw 'Installed AllSigned runner failed to validate protected inputs in the actual batch token.'
        }
        $stage='published-config-acl'
        $read=[IO.File]::Open($PublishedConfig,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
        try{if($read.Length -lt 1){throw 'Empty published configuration.'}}finally{$read.Dispose()}
        $denied=$false
        try{
            $write=[IO.File]::Open($PublishedConfig,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::Read)
            $write.Dispose()
        }catch [UnauthorizedAccessException]{$denied=$true}
        if(-not $denied){throw 'Published configuration write permitted.'}
        [IO.File]::WriteAllText(($Result+'.published'),'PASS')
    }
    $stage='result'
    [IO.File]::WriteAllText($Result,'PASS')
    exit 0
} catch {
    # Never export exception text, paths, command lines or credentials.
    $cause=$_.Exception
    while($cause.InnerException){$cause=$cause.InnerException}
    $kind='other'
    if($cause -is [UnauthorizedAccessException]){$kind='access-denied'}
    elseif($cause -is [IO.IOException]){$kind='io'}
    elseif($cause -is [System.Management.Automation.RuntimeException]){$kind='policy'}
    $code=$cause.HResult -band 0xFFFF
    if($cause -is [ComponentModel.Win32Exception]){
        $code=$cause.NativeErrorCode
        if($code -eq 5){$kind='access-denied'}else{$kind='io'}
    }
    [IO.File]::WriteAllText($Result,('FAIL: stage='+$stage+' kind='+$kind+' code='+$code))
    exit 1
}
'@
    [IO.File]::WriteAllText($wrapper,$body,[Text.UTF8Encoding]::new($false))
    $action=New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument (
        '-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "'+$wrapper+'" -Sid "'+$sid+
        '" -Runner "'+$runner+'" -Result "'+$result+'" -Absent "'+$absent+'"')
    if($SignedInstalledProvisioning){
        $action=New-ScheduledTaskAction -Execute $action.Execute -Argument ($action.Arguments+' -PublishedConfig "'+$publishedConfig+'" -SignedRunner "'+$signedRunner+'"')
    }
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
    # Independent registration-only fixture. Never enable or start this task.
    # Exercise the installed signed registrar when available.
    $dailyRunner=$runner
    $dailyConfig=$fixtureConfig
    if($SignedInstalledProvisioning){
        $dailyRunner=$signedRunner
        $dailyConfig=$publishedConfig
        $commission=@(& $dailyRunner -ConfigFile $dailyConfig -BackupAccountSid $sid -CheckOnly -CheckArchiveDirectory)-join ' '
        if($commission -notmatch 'PASS: initial dedicated archive commissioning ACL'){throw 'Installed signed archive commissioning failed.'}
        # Exercise the real installed registration entry point.
        $installedRegistration=Join-Path $tools 'register-esterium-backup-task.ps1'
        $registrationArgs=@{
            ConfigFile=$dailyConfig;InstallDir=$install;BackupAccountSid=$sid
            ApprovedManifestSHA256=$ApprovedManifestSHA256
            TrustedPublisherThumbprint=$TrustedPublisherThumbprint
        }
        $plan=@(& $installedRegistration @registrationArgs)-join ' '
        if($plan -notmatch 'dedicated local SID; Password logon; Limited run level; initially disabled' -or
            $plan -notmatch 'disabled commissioning task with no triggers'){
            throw 'Installed registration PLAN failed.'
        }
        $denied=$false
        try{& $installedRegistration @registrationArgs -Apply|Out-Null}
        catch{$denied=$_.Exception.Message -match 'requires an explicit signed daily or commissioning mode'}
        if(-not $denied){throw 'Installed dedicated Apply did not fail closed.'}
        foreach($case in @(
            @{Field='BackupAccountSid';Value='S-1-5-18';Reason='explicit non-built-in local user SID'},
            @{Field='ConfigFile';Value=(Join-Path $root 'missing-registration.json');Reason='existing absolute file'},
            @{Field='DailyAt';Value='25:00';Reason='24-hour HH:mm'}
        )){
            $bad=$registrationArgs.Clone()
            $bad[$case.Field]=$case.Value
            $denied=$false
            try{& $installedRegistration @bad|Out-Null}
            catch{$denied=$_.Exception.Message -match $case.Reason}
            if(-not $denied){throw ('Installed registration PLAN accepted invalid '+$case.Field)}
        }
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Installed registration probe created a production-named task.'}
        if((Get-FileHash -LiteralPath $dailyConfig -Algorithm SHA256).Hash -cne $publishedHash){throw 'Installed registration probe changed protected configuration.'}
        Write-Output 'PASS: installed signed registration PLAN, disabled Apply and invalid SID/path/time refusal; no task or config change.'
        # Exercise the signed candidate's actual registration entry point.
        # The fixed product name is used only in this isolated full-install lab.
        $registrationArgs.RegisterDisabledDedicated=$true
        $registrationArgs.Apply=$true
        $registrationArgs.BackupCredential=[PSCredential]::new(($env:COMPUTERNAME+'\'+$name),$secure)
        foreach($field in @('ApprovedManifestSHA256','TrustedPublisherThumbprint')){
            $bad=$registrationArgs.Clone()
            $bad[$field]='0'*$bad[$field].Length
            $denied=$false
            try{& $installedRegistration @bad|Out-Null}catch{
                $denied=$_.Exception.Message -match 'approved publisher|approved SHA-256|independently approved|independent release'
            }
            if(-not $denied -or (Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue)){
                throw 'Signed daily registration accepted false release approval.'
            }
        }
        $bad=$registrationArgs.Clone()
        $bad.BackupCredential=[PSCredential]::new(($env:COMPUTERNAME+'\not-the-approved-account'),$secure)
        $denied=$false
        try{& $installedRegistration @bad|Out-Null}catch{$denied=$_.Exception.Message -match 'credential must match the approved local SID'}
        if(-not $denied -or (Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue)){
            throw 'Signed daily registration accepted mismatched credential identity.'
        }
        $wrongSecret=ConvertTo-SecureString ('Unused-'+[Guid]::NewGuid().ToString('N')+'-Aa1!') -AsPlainText -Force
        try {
            $bad=$registrationArgs.Clone()
            $bad.BackupCredential=[PSCredential]::new(($env:COMPUTERNAME+'\'+$name),$wrongSecret)
            $denied=$false
            try{& $installedRegistration @bad|Out-Null}catch{$denied=$_.Exception.Message -match 'batch logon rejected'}
            if(-not $denied -or (Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue)){
                throw 'Signed daily registration accepted an invalid Batch credential.'
            }
        } finally { $wrongSecret.Dispose() }
        # No preexisting task is allowed; mark cleanup before invoking Apply
        # in case it creates the task but fails during the post-write readback.
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Signed daily fixture task already exists.'}
        $createdSignedDailyTask=$true
        $output=@(& $installedRegistration @registrationArgs)-join ' '
        if($output -notmatch 'PASS: dedicated backup task created DISABLED with create-only registration and protected task ACL'){
            throw 'Signed daily registration candidate did not pass.'
        }
        $registeredDaily=Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction Stop
        $registeredInfo=Get-ScheduledTaskInfo -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction Stop
        if($registeredDaily.State -ne 'Disabled' -or $registeredDaily.Settings.Enabled -or $registeredInfo.LastRunTime -ge $eventStart){
            throw 'Signed daily fixture was enabled or executed.'
        }
        $xmlBefore=Export-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction Stop
        if($xmlBefore.Contains($secret)){throw 'Signed daily task XML contains a credential.'}
        $denied=$false
        try{& $installedRegistration @registrationArgs|Out-Null}catch{$denied=$_.Exception.Message -match 'already exists; refusing to replace it'}
        $xmlAfter=Export-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction Stop
        if(-not $denied -or $xmlBefore -cne $xmlAfter){throw 'Signed daily registration replaced existing task.'}
        Unregister-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -Confirm:$false -ErrorAction Stop
        if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue){throw 'Signed daily fixture remains.'}
        $createdSignedDailyTask=$false
        Write-Output 'PASS: signed create-only daily registration, false approval and credential refusal, repeat refusal, disabled and removed without execution.'
        $denied=$false
        try{& $installedRegistration @registrationArgs -RegisterDedicatedCommissioning | Out-Null}
        catch{$denied=$_.Exception.Message -match 'exactly one registration mode'}
        if(-not $denied -or (Get-ScheduledTask -TaskName $signedCommissioningTaskName -ErrorAction SilentlyContinue)){
            throw 'Signed registration accepted ambiguous mode or created a task.'
        }
        $registrationArgs.Remove('RegisterDisabledDedicated')
        if(Get-ScheduledTask -TaskName $signedCommissioningTaskName -ErrorAction SilentlyContinue){
            throw 'Signed commissioning fixture task already exists.'
        }
        $createdSignedCommissioningTask=$true
        $registration=@(& $installedRegistration @registrationArgs -RegisterDedicatedCommissioning)-join ' '
        if($registration -notmatch 'commissioning task created DISABLED, with no triggers'){
            throw 'Signed commissioning registration did not pass.'
        }
        $commissioning=Get-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction Stop
        $commissioningXml=Export-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction Stop
        $expectedAction='-NoProfile -NonInteractive -ExecutionPolicy AllSigned -File "'+$dailyRunner+'" -ConfigFile "'+$dailyConfig+'" -BackupAccountSid "'+$sid+'"'
        if($commissioning.State -ne 'Disabled' -or $commissioning.Settings.Enabled -or
            -not $commissioning.Settings.AllowDemandStart -or @($commissioning.Triggers | Where-Object { $null -ne $_ }).Count -ne 0 -or
            $commissioning.Actions[0].Arguments -cne $expectedAction -or $commissioningXml.Contains($secret)){
            throw 'Signed commissioning definition is not isolated, disabled and free of credentials.'
        }
        Unregister-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
        if(Get-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction SilentlyContinue){throw 'Signed commissioning fixture remains.'}
        $createdSignedCommissioningTask=$false
        $registrationArgs.Remove('BackupCredential')
        Write-Output 'PASS: signed disabled commissioning registration, no trigger, only approved action, conflicting modes refused.'
    }
    if(Get-ScheduledTask -TaskName $dailyTaskName -ErrorAction SilentlyContinue){throw 'Daily fixture task already exists.'}
    $dailyArguments='-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File "'+$dailyRunner+'" -ConfigFile "'+$dailyConfig+'" -BackupAccountSid "'+$sid+'"'
    $dailyAction=New-ScheduledTaskAction -Execute $action.Execute -Argument $dailyArguments
    $dailyTrigger=New-ScheduledTaskTrigger -Daily -At ([DateTime]::Today.AddHours(2))
    $dailySettings=New-ScheduledTaskSettingsSet -Disable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 3) -StartWhenAvailable
    $dailyDefinition=New-ScheduledTask -Action $dailyAction -Trigger $dailyTrigger -Principal $identity -Settings $dailySettings
    $createdDailyTask=$true
    try{
        Register-ScheduledTask -TaskName $dailyTaskName -InputObject $dailyDefinition -User ($env:COMPUTERNAME+'\'+$name) -Password $secret -ErrorAction Stop|Out-Null
    }catch{throw 'Disabled daily fixture registration failed.'}
    $daily=Get-ScheduledTask -TaskName $dailyTaskName -ErrorAction Stop
    $dailySid=$daily.Principal.UserId
    if($dailySid -notmatch '^S-1-'){
        $dailySid=([Security.Principal.NTAccount]::new($dailySid)).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    $dailyInfo=Get-ScheduledTaskInfo -TaskName $dailyTaskName -ErrorAction Stop
    if($daily.State -ne 'Disabled' -or $daily.Settings.Enabled -or $dailySid -cne $sid -or
        $daily.Principal.LogonType -ne 'Password' -or $daily.Principal.RunLevel -ne 'Limited' -or
        @($daily.Actions).Count -ne 1 -or $daily.Actions[0].Execute -cne $dailyAction.Execute -or
        $daily.Actions[0].Arguments -cne $dailyArguments -or
        $dailyArguments.Contains($secret) -or @($daily.Triggers).Count -ne 1 -or
        $daily.Settings.MultipleInstances -ne 'IgnoreNew' -or -not $daily.Settings.StartWhenAvailable -or
        [Xml.XmlConvert]::ToTimeSpan($daily.Settings.ExecutionTimeLimit) -ne (New-TimeSpan -Hours 3) -or
        $dailyInfo.LastRunTime -ge $eventStart){
        throw 'Disabled daily fixture readback differs from expected definition.'
    }
    $trigger=$daily.Triggers[0]
    $boundary=[DateTimeOffset]::Parse($trigger.StartBoundary,[Globalization.CultureInfo]::InvariantCulture)
    if($trigger.CimClass.CimClassName -ne 'MSFT_TaskDailyTrigger' -or
        $trigger.DaysInterval -ne 1 -or -not $trigger.Enabled -or
        $boundary.Hour -ne 2 -or $boundary.Minute -ne 0 -or $boundary.Second -ne 0){
        throw 'Daily fixture trigger differs from expected schedule.'
    }
    Unregister-ScheduledTask -TaskName $dailyTaskName -Confirm:$false -ErrorAction Stop
    if(Get-ScheduledTask -TaskName $dailyTaskName -ErrorAction SilentlyContinue){throw 'Daily fixture task remains.'}
    $createdDailyTask=$false
    Write-Output 'PASS: separate daily Password/Limited task registered disabled, verified and removed without execution.'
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
    $resultEntry=Get-Item -LiteralPath $result -Force
    if($resultEntry.PSIsContainer -or ($resultEntry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $resultEntry.Length -gt 160){
        throw 'Unsafe batch result.'
    }
    $message=[IO.File]::ReadAllText($result)
    $knownStages = 'identity|runtime-missing-config|protected-input|archive-path|archive-create|archive-hash|' +
        'archive-rename|archive-status-create|archive-status-replace|archive-lock-open|archive-lock-contention|' +
        'archive-file-delete|archive-subdir-denial|archive-root-denial|archive-result|published-input|' +
        'batch-smb-module|batch-smb-mapping-list|batch-smb-connection-list|installed-signed-batch-token|' +
        'installed-signed-batch-config|published-config-acl|result'
    if($message -cne 'PASS' -and $message -cnotmatch ('^FAIL: stage=('+ $knownStages +') kind=(access-denied|io|policy|other) code=[0-9]{1,5}$')){
        throw 'Invalid batch result format.'
    }
    if ($message -cne 'PASS' -or $info.LastTaskResult -ne 0 -or $state -ne 'Ready') {
        throw ('Real batch identity probe failed: '+$message+'; scheduler code '+$info.LastTaskResult)
    }
    Write-Output 'PASS: local Batch token can enumerate Windows SMB provider state and sees the mandatory encryption option.'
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
    $archiveResult=$result+'.archive'
    if(-not (Test-Path -LiteralPath $archiveResult -PathType Leaf)){throw 'Missing archive operation result.'}
    $entry=Get-Item -LiteralPath $archiveResult -Force
    if(($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $entry.Length -gt 16 -or [IO.File]::ReadAllText($archiveResult) -cne 'PASS'){
        throw 'Invalid archive operation result.'
    }
    if(-not (Test-Path -LiteralPath $fixtureArchive -PathType Container) -or
        @(Get-ChildItem -LiteralPath $fixtureArchive -Force).Count -ne 0 -or
        (Get-Acl -LiteralPath $fixtureArchive).Sddl -cne $archiveInitialSddl){
        throw 'Archive root, ACL or contents changed unexpectedly.'
    }
    Write-Output 'PASS: actual Batch archive create/read/hash/rename/status replace/lock/delete; root deletion and subdirectory creation denied; empty directory and ACL preserved.'
    if($SignedInstalledProvisioning){
        $publishedResult=$result+'.published'
        if(-not (Test-Path -LiteralPath $publishedResult -PathType Leaf)){throw 'Missing published configuration ACL result.'}
        $entry=Get-Item -LiteralPath $publishedResult -Force
        if(($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $entry.Length -gt 16 -or [IO.File]::ReadAllText($publishedResult) -cne 'PASS'){
            throw 'Invalid published configuration ACL result.'
        }
        if((Get-FileHash -LiteralPath $publishedConfig -Algorithm SHA256).Hash -cne $publishedHash){throw 'Published configuration bytes changed.'}
        Write-Output 'PASS: actual Batch token read signed-provisioned configuration; write denied; SHA-256 preserved.'
    }
    Write-Output 'PASS: actual dedicated local account, batch token, no database or network access.'
} catch {
    $failure=$_.Exception.Message
    # Report only source basename and line numbers, not command text,
    # paths, arguments, usernames or raw stack frames.
    foreach($frame in @($_.ScriptStackTrace -split '\r?\n' | Select-Object -First 8)){
        if($frame -match '(?:\\|/)([a-zA-Z0-9_-]+\.ps1): line ([0-9]+)$'){
            Write-Output ('FIXTURE-TRACE: '+$Matches[1]+':'+$Matches[2])
        }
    }
    if ($createdTask) { Write-TaskDiagnostics }
} finally {
    $secret=$null
    if ($null -ne $secure) { $secure.Dispose() }
    if($createdSignedCommissioningTask){
        try{
            $commissioning=Get-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction SilentlyContinue
            if($commissioning){
                if($commissioning.State -in @('Running','Queued')){Stop-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction Stop}
                Unregister-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
            }
            if(Get-ScheduledTask -TaskName $signedCommissioningTaskName -TaskPath '\' -ErrorAction SilentlyContinue){throw 'Signed commissioning fixture remains.'}
        }catch{$failure='Signed commissioning fixture cleanup failed; discard runner.'}
    }
    if($createdSignedDailyTask){
        try{
            $daily=Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction SilentlyContinue
            if($daily){
                if($daily.State -in @('Running','Queued')){Stop-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction Stop}
                Unregister-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -Confirm:$false -ErrorAction Stop
            }
            if(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -TaskPath '\' -ErrorAction SilentlyContinue){throw 'Signed daily fixture remains.'}
        }catch{$failure='Signed daily fixture cleanup failed; discard runner.'}
    }
    if($createdDailyTask){
        try{
            $daily=Get-ScheduledTask -TaskName $dailyTaskName -ErrorAction SilentlyContinue
            if($daily){
                if($daily.State -in @('Running','Queued')){Stop-ScheduledTask -TaskName $dailyTaskName -ErrorAction Stop}
                Unregister-ScheduledTask -TaskName $dailyTaskName -Confirm:$false -ErrorAction Stop
            }
            if(Get-ScheduledTask -TaskName $dailyTaskName -ErrorAction SilentlyContinue){throw 'Daily fixture task remains.'}
        }catch{$failure='Daily fixture task cleanup failed; discard runner.'}
    }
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
    if($publishedByFixture){
        try{
            $dir=Get-Item -LiteralPath $signedTarget -Force
            $files=@(Get-ChildItem -LiteralPath $signedTarget -Force)
            if(($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $files.Count -ne 1 -or
                $files[0].Name -cne 'backup-config.json' -or $files[0].PSIsContainer -or
                ($files[0].Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){
                throw 'Unexpected published fixture contents.'
            }
            Remove-Item -LiteralPath $files[0].FullName -Force
            [IO.Directory]::Delete($signedTarget,$false)
            if(Test-Path -LiteralPath $signedTarget){throw 'Signed fixture directory remains.'}
            Write-Output 'PASS: signed fixture configuration removed.'
        }catch{$failure='Signed fixture configuration cleanup failed; discard runner.'}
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
