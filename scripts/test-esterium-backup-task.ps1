#requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:OS -ne 'Windows_NT') {
    throw 'Synthetic backup scheduler test requires a disposable hosted Windows runner.'
}
$root = Join-Path $env:RUNNER_TEMP ('esterium-task-' + [Guid]::NewGuid().ToString('N'))
$configPath = Join-Path $root 'backup-config.json'
$passPath = Join-Path $root 'pgpass.secret'
$cert = Join-Path $root 'ca.crt'
$bin = Join-Path $root 'pgtools'
$local = Join-Path $root 'archives'
$runner = Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1'
$registration = Join-Path $PSScriptRoot 'register-esterium-backup-task.ps1'
try {
    $planner = Join-Path $PSScriptRoot 'plan-esterium-backup-config.ps1'
    $proposalArgs = @{
        PasswordFile=$passPath; RootCertificate=$cert; PostgresBin=$bin
        BackupDir=$local; ExternalBackupDir='\\other-computer\protected-backups'
    }
    $proposal = & $planner @proposalArgs | ConvertFrom-Json
    if ($proposal.PGUSER -cne 'esterium_backup' -or $proposal.PGDATABASE -cne 'esterium' -or
        $proposal.PGHOST -cne 'localhost' -or $proposal.PGPORT -cne '5432' -or
        $proposal.PGPASSFILE -ne $passPath -or $proposal.PGSSLROOTCERT -ne $cert -or
        $proposal.BackupDir -ne $local -or $proposal.ExternalBackupDir -ne $proposalArgs.ExternalBackupDir -or
        $proposal.PostgresBin -ne $bin -or $proposal.RetentionDays -ne 14 -or
        @($proposal.PSObject.Properties).Count -ne 10 -or (Test-Path -LiteralPath $root)) {
        throw 'Backup proposal did not preserve exact settings or wrote to disk.'
    }
    foreach ($bad in @(
        @{PasswordFile='relative.secret'},
        @{PasswordFile='\\other-computer\protected-backups\pgpass.secret'},
        @{PasswordFile=(Join-Path $local 'pgpass.secret')},
        @{RootCertificate=$passPath},
        @{BackupDir=$env:ProgramFiles},
        @{ExternalBackupDir='\\localhost\protected-backups'},
        @{ExternalBackupDir='\\127.0.0.2\protected-backups'},
        @{ExternalBackupDir='\\other-computer\protected-backups\..'},
        @{ExternalBackupDir=$local}
    )) {
        $candidate = $proposalArgs.Clone()
        foreach ($key in $bad.Keys) { $candidate[$key] = $bad[$key] }
        $denied = $false
        try { & $planner @candidate | Out-Null } catch { $denied = $true }
        if (-not $denied -or (Test-Path -LiteralPath $root)) {
            throw 'Backup proposal accepted unsafe inputs or wrote files.'
        }
    }
    $provisioner = Join-Path $PSScriptRoot 'provision-esterium-backup-config.ps1'
    $originalProgramData = $env:ProgramData
    try {
        $env:ProgramData = Join-Path $root 'programdata'
        $protectedPlan = @(& $provisioner @proposalArgs) -join ' '
        if ($protectedPlan -notmatch 'PLAN: no files, credentials, database, SMB or scheduled task changed' -or
            (Test-Path -LiteralPath $root)) {
            throw 'Protected configuration PLAN wrote files or did not report its boundary.'
        }
        $dedicatedSid='S-1-5-21-123456789-123456789-123456789-12345'
        $dedicatedPlan=@(& $provisioner @proposalArgs -BackupAccountSid $dedicatedSid) -join ' '
        if ($dedicatedPlan -notmatch 'dedicated SID will be checked' -or
            $dedicatedPlan -notmatch 'no files, credentials, database, SMB or scheduled task changed' -or
            (Test-Path -LiteralPath $root)) {
            throw 'Dedicated provisioning plan was not read-only or omitted its boundary.'
        }
        $legacyPlan=@(& $provisioner @proposalArgs -BackupAccountSid 'S-1-5-20') -join ' '
        if ($legacyPlan -cne $protectedPlan) { throw 'Explicit legacy provisioning plan changed.' }
        foreach ($invalidSid in @('S-1-5-18','S-1-5-19','S-1-5-32-544','Everyone','')) {
            $rejected=$false
            try { & $provisioner @proposalArgs -BackupAccountSid $invalidSid | Out-Null }
            catch { $rejected=$_.Exception.Message -match 'explicit local user SID' }
            if (-not $rejected -or (Test-Path -LiteralPath $root)) {
                throw 'Provisioner accepted a disallowed SID or wrote files.'
            }
        }
        $dedicatedApprovalDenied=$false
        try { & $provisioner @proposalArgs -BackupAccountSid $dedicatedSid -Apply | Out-Null }
        catch { $dedicatedApprovalDenied=$_.Exception.Message -match 'independent release and publisher approval' }
        if (-not $dedicatedApprovalDenied -or (Test-Path -LiteralPath $root)) {
            throw 'Dedicated provisioning Apply bypassed independent approval or wrote files.'
        }
        $forgedDedicatedApprovalDenied=$false
        try {
            & $provisioner @proposalArgs -BackupAccountSid $dedicatedSid -Apply `
                -ApprovedManifestSHA256 ('A'*64) -TrustedPublisherThumbprint ('B'*40) | Out-Null
        } catch {
            $forgedDedicatedApprovalDenied=$_.Exception.Message -match 'Administrative elevation required|installed tools directory|approved publisher'
        }
        if (-not $forgedDedicatedApprovalDenied -or (Test-Path -LiteralPath $root)) {
            throw 'Dedicated provisioning accepted forged approval or wrote files.'
        }
        $approvalDenied = $false
        try { & $provisioner @proposalArgs -Apply | Out-Null }
        catch { $approvalDenied = $_.Exception.Message -match 'independent release and publisher approval' }
        if (-not $approvalDenied -or (Test-Path -LiteralPath $root)) {
            throw 'Protected configuration Apply did not reject missing approval without writing.'
        }
    } finally {
        $env:ProgramData = $originalProgramData
    }
    [IO.Directory]::CreateDirectory($bin) | Out-Null
    [IO.Directory]::CreateDirectory($local) | Out-Null
    foreach ($name in @('pg_dump.exe', 'pg_restore.exe', 'psql.exe')) {
        [IO.File]::WriteAllText((Join-Path $bin $name), 'synthetic-not-executable')
    }
    [IO.File]::WriteAllText($passPath, 'fake:credential:test:data:synthetic')
    [IO.File]::WriteAllText($cert, 'fake-test-CA')
    $config = @{
        PGHOST='127.0.0.1'; PGPORT='5432'; PGUSER='esterium_backup'
        PGDATABASE='esterium'; PGPASSFILE=$passPath; PGSSLROOTCERT=$cert
        BackupDir=$local; ExternalBackupDir='\\other-computer\protected-backups'
        PostgresBin=$bin; RetentionDays=14
    }
    function Write-Config {
        [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Compress))
    }
    Write-Config
    foreach ($file in @($configPath, $passPath, $cert)) {
        $result = & icacls.exe $file '/inheritance:r' '/grant:r' '*S-1-5-20:R' '*S-1-5-18:F' '*S-1-5-32-544:F' 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Synthetic ACL setup failed: $result" }
    }
    # Reject system/group SIDs and runtime under an unapproved token.
    foreach ($badSid in @('S-1-5-18','S-1-5-19','S-1-5-32-544','Everyone','')) {
        $denied=$false
        try { & $runner -ConfigFile $configPath -BackupAccountSid $badSid -CheckOnly | Out-Null }
        catch { $denied=$_.Exception.Message -match 'explicit local user SID' }
        if (-not $denied) { throw 'Dedicated preflight accepted a non-local-user SID.' }
    }
    $fakeSid='S-1-5-21-123456789-123456789-123456789-12345'
    $denied=$false
    try { & $runner -ConfigFile $configPath -BackupAccountSid $fakeSid | Out-Null }
    catch { $denied=$_.Exception.Message -match 'differs from the approved backup SID' }
    if (-not $denied) { throw 'Runtime did not refuse an unapproved effective SID before backup.' }
    $denied=$false
    try { & $runner -ConfigFile '\\not-contacted\backup\config.json' -BackupAccountSid $fakeSid -CheckOnly | Out-Null }
    catch { $denied=$_.Exception.Message -match 'canonical local drive paths' }
    if (-not $denied) { throw 'Dedicated preflight did not reject UNC before file probing.' }
    $denied=$false
    try { & $runner -ConfigFile $configPath -BackupAccountSid $fakeSid -CheckOnly | Out-Null }
    catch { $denied=$true }
    if (-not $denied) { throw 'Dedicated preflight accepted a nonexistent local account.' }
    # Runtime identity probe is observation-only and must fail before opening
    # even an absent config file. A hosted runner is not a dedicated batch user.
    $absentConfig=Join-Path $root 'never-created-runtime-probe.json'
    $probeCases=@(
        @{Args=@{BackupAccountSid=$fakeSid;CheckRuntimeIdentity=$true};Pattern='requires dedicated SID and CheckOnly'},
        @{Args=@{CheckOnly=$true;CheckRuntimeIdentity=$true};Pattern='requires dedicated SID and CheckOnly'},
        @{Args=@{BackupAccountSid='S-1-5-32-544';CheckOnly=$true;CheckRuntimeIdentity=$true};Pattern='non-built-in local user SID'},
        @{Args=@{BackupAccountSid='S-1-5-21-123456789-123456789-123456789-500';CheckOnly=$true;CheckRuntimeIdentity=$true};Pattern='non-built-in local user SID'},
        @{Args=@{BackupAccountSid=$fakeSid;CheckOnly=$true;CheckRuntimeIdentity=$true};Pattern='differs from the approved backup SID'}
    )
    foreach ($case in $probeCases) {
        $probeArgs=$case.Args
        $denied=$false
        try { & $runner -ConfigFile $absentConfig @probeArgs | Out-Null }
        catch { $denied=$_.Exception.Message -match $case.Pattern }
        if (-not $denied -or (Test-Path -LiteralPath $absentConfig)) {
            throw 'Runtime identity probe failed closed-boundary test.'
        }
    }
    # Exercise the actual policy functions extracted from the runner; no
    # fabricated CI marker or task registration is needed for these fixtures.
    $tokenAst=[System.Management.Automation.Language.Parser]::ParseFile($runner,[ref]$null,[ref]$null)
    foreach ($functionName in @('Get-BackupTokenDetails','Assert-BackupTokenDetails')) {
        $definition=$tokenAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
        },$true)
        if (-not $definition) { throw 'Native token policy helper missing.' }
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $currentIdentity=[Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $native=Get-BackupTokenDetails $currentIdentity
        if (@($native.Groups).Count -eq 0 -or
            @($currentIdentity.Groups | Where-Object { $_.Value -notin $native.Groups.Sid }).Count -ne 0) {
            throw 'Native token reader omitted a managed group.'
        }
    } finally { $currentIdentity.Dispose() }
    $fixtureApprovedSid='S-1-5-21-123456789-123456789-123456789-12345'
    $baselineGroups=@(
        [pscustomobject]@{Sid='S-1-16-8192';Attributes=96},
        [pscustomobject]@{Sid='S-1-5-3';Attributes=7},
        [pscustomobject]@{Sid='S-1-5-32-545';Attributes=7},
        [pscustomobject]@{Sid='S-1-5-113';Attributes=7},
        [pscustomobject]@{Sid='S-1-2-1';Attributes=7},
        [pscustomobject]@{Sid='S-1-5-21-123456789-123456789-123456789-513';Attributes=7},
        [pscustomobject]@{Sid='S-1-5-5-1-2';Attributes=3221225479L}
    )
    $baselinePrivs=@([pscustomobject]@{Name='SeChangeNotifyPrivilege';Attributes=3})
    $validDetails=[pscustomobject]@{Groups=$baselineGroups;Privileges=$baselinePrivs}
    Assert-BackupTokenDetails $validDetails $fixtureApprovedSid
    $tokenCases=@(
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-32-544';Attributes=16});Privileges=$baselinePrivs;Pattern='administrative group'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-114';Attributes=16});Privileges=$baselinePrivs;Pattern='administrative group'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-32-551';Attributes=16});Privileges=$baselinePrivs;Pattern='unexpected group'},
        @{Groups=@($baselineGroups | Where-Object Sid -ne 'S-1-5-3');Privileges=$baselinePrivs;Pattern='enabled Batch'},
        @{Groups=@($baselineGroups | Where-Object Sid -ne 'S-1-5-3')+@([pscustomobject]@{Sid='S-1-5-3';Attributes=16});Privileges=$baselinePrivs;Pattern='enabled Batch'},
        @{Groups=$baselineGroups+@($baselineGroups[1]);Privileges=$baselinePrivs;Pattern='enabled Batch|duplicate group'},
        @{Groups=@($baselineGroups | Where-Object Sid -ne 'S-1-16-8192')+@([pscustomobject]@{Sid='S-1-16-12288';Attributes=96});Privileges=$baselinePrivs;Pattern='medium integrity'},
        @{Groups=$baselineGroups;Privileges=$baselinePrivs+@([pscustomobject]@{Name='SeBackupPrivilege';Attributes=0});Pattern='unapproved assigned privilege'},
        @{Groups=$baselineGroups;Privileges=$baselinePrivs+@([pscustomobject]@{Name='SeDebugPrivilege';Attributes=2});Pattern='unapproved assigned privilege'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-21-1-2-3-513';Attributes=7});Privileges=$baselinePrivs;Pattern='unexpected group'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-21-123456789-123456789-123456789-512';Attributes=7});Privileges=$baselinePrivs;Pattern='unexpected group'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-4';Attributes=7});Privileges=$baselinePrivs;Pattern='unexpected group'},
        @{Groups=$baselineGroups+@([pscustomobject]@{Sid='S-1-5-14';Attributes=7});Privileges=$baselinePrivs;Pattern='unexpected group'},
        @{Groups=@($baselineGroups | Where-Object Sid -ne 'S-1-5-113');Privileges=$baselinePrivs;Pattern='enabled Local Account'},
        @{Groups=$baselineGroups;Privileges=$baselinePrivs+@([pscustomobject]@{Name='SeShutdownPrivilege';Attributes=0});Pattern='unapproved assigned privilege'}
    )
    foreach ($case in $tokenCases) {
        $denied=$false
        try { Assert-BackupTokenDetails ([pscustomobject]@{Groups=$case.Groups;Privileges=$case.Privileges}) $fixtureApprovedSid }
        catch { $denied=$_.Exception.Message -match $case.Pattern }
        if (-not $denied) { throw 'Native token policy accepted a forbidden attribute fixture.' }
    }
    Write-Output 'PASS: native token inventory and 16 synthetic token-policy fixtures.'
    $destDefinition=$tokenAst.Find({param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Assert-DedicatedBackupDestinations'
    },$true)
    if(-not $destDefinition){throw 'Dedicated destination policy helper missing.'}
    . ([scriptblock]::Create($destDefinition.Extent.Text))
    $destInputs=@('C:\ProgramData\Esterium\BackupConfig\backup-config.json','C:\ProgramData\Esterium\Secrets\pgpass','C:\ProgramData\Esterium\TLS\ca.crt','C:\Program Files\PostgreSQL\16\bin')
    $destArchive='C:\ProgramData\Esterium\Backup\archives'
    $destShare='\\other-computer\backup'
    $destCases=@(
        @{Archive=$destArchive;Share=$destShare;Allow=$true},
        @{Archive=$destArchive;Share='\\other-computer\backup\site';Allow=$true},
        @{Archive='C:\ProgramData\Esterium';Share=$destShare;Allow=$false},
        @{Archive='c:\programdata\esterium\secrets';Share=$destShare;Allow=$false},
        @{Archive=$destInputs[0];Share=$destShare;Allow=$false},
        @{Archive='C:\Program Files';Share=$destShare;Allow=$false},
        @{Archive='C:\Temp\archive';Share=$destShare;Allow=$false},
        @{Archive=$destArchive;Share='\\localhost.\backup';Allow=$false},
        @{Archive=$destArchive;Share='\\127.0.0.2\backup';Allow=$false},
        @{Archive=$destArchive;Share='\\LABPC\backup';Allow=$false},
        @{Archive=$destArchive;Share='\\other-computer\backup\..\other';Allow=$false},
        @{Archive=$destArchive;Share='\\other-computer\backup ';Allow=$false},
        @{Archive=$destArchive;Share='\\other-computer\backup:stream';Allow=$false},
        @{Archive=$destArchive;Share='\\?\UNC\other-computer\backup';Allow=$false}
    )
    foreach($case in $destCases){
        $allowed=$true
        try{Assert-DedicatedBackupDestinations $case.Archive $destInputs $case.Share 'LABPC' 'C:\Program Files' 'C:\Temp'}
        catch{$allowed=$false}
        if($allowed -ne $case.Allow){throw 'Dedicated destination policy fixture mismatch.'}
    }
    Write-Output 'PASS: 14 dedicated destination lexical-policy fixtures.'
    $explicitLegacy=@(& $runner -ConfigFile $configPath -BackupAccountSid 'S-1-5-20' -CheckOnly) -join ' '
    if ($explicitLegacy -notmatch 'PASS: protected backup task configuration validated') {
        throw 'Explicit legacy account no longer accepts protected configuration.'
    }
    $accepted = @(& $runner -ConfigFile $configPath -CheckOnly) -join ' '
    if ($accepted -notmatch 'PASS: protected backup task configuration validated') {
        throw 'Valid protected backup config was rejected.'
    }
    $plan = @(& $registration -ConfigFile $configPath -DailyAt '02:00') -join ' '
    if ($plan -notmatch 'no task, data folder, network connection' -or
        @(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue).Count -ne 0) {
        throw 'Backup plan mode unexpectedly installed or enabled a scheduled task.'
    }
    $explicitRegistrationPlan=@(& $registration -ConfigFile $configPath -DailyAt '02:00' -BackupAccountSid 'S-1-5-20') -join ' '
    if ($explicitRegistrationPlan -cne $plan) { throw 'Explicit legacy task registration plan changed.' }
    $registrationCases=@(
        @{Args=@{BackupAccountSid='S-1-5-18'};Pattern='explicit non-built-in local user SID'},
        @{Args=@{BackupAccountSid='S-1-5-32-544'};Pattern='explicit non-built-in local user SID'},
        @{Args=@{BackupAccountSid='S-1-5-21-123456789-123456789-123456789-500'};Pattern='explicit non-built-in local user SID'},
        @{Args=@{BackupAccountSid=$fakeSid;Apply=$true};Pattern='requires an explicit signed daily or commissioning mode'},
        @{Args=@{BackupAccountSid=$fakeSid;Apply=$true;ApprovedManifestSHA256=('A'*64);TrustedPublisherThumbprint=('B'*40)};Pattern='requires an explicit signed daily or commissioning mode'},
        @{Args=@{BackupAccountSid=$fakeSid;UnsignedDisposableCIFixture=$true};Pattern='requires an explicit signed daily or commissioning mode'},
        @{Args=@{BackupAccountSid=$fakeSid;Apply=$true;RegisterDedicatedCommissioning=$true};Pattern='requires Apply, a dedicated SID, an in-memory credential'},
        @{Args=@{BackupAccountSid=$fakeSid;Apply=$true;RegisterDisabledDedicated=$true};Pattern='requires Apply, a dedicated SID, an in-memory credential'},
        @{Args=@{BackupAccountSid=$fakeSid;InstallDir='\\not-contacted\share'};Pattern='canonical local paths'}
    )
    foreach ($case in $registrationCases) {
        $candidateArgs=$case.Args
        $denied=$false
        try { & $registration -ConfigFile $absentConfig @candidateArgs | Out-Null }
        catch { $denied=$_.Exception.Message -match $case.Pattern }
        if (-not $denied -or (Test-Path -LiteralPath $absentConfig)) {
            throw 'Dedicated registration did not fail before configuration I/O.'
        }
    }
    Write-Output 'PASS: dedicated registration mode and credential guards, and legacy plan parity.'
    # Neither a missing approval nor a forged digest/thumbprint may
    # register a scheduled privileged entry point, even if left disabled.
    $missingApprovalRejected = $false
    try { & $registration -ConfigFile $configPath -DailyAt '02:00' -Apply | Out-Null }
    catch { $missingApprovalRejected = $_.Exception.Message -match 'requires independent release SHA-256' }
    if (-not $missingApprovalRejected) {
        throw 'Backup task registration allowed Apply without independent release approval.'
    }
    $fakePublisherRejected = $false
    try {
        & $registration -ConfigFile $configPath -DailyAt '02:00' -Apply `
            -ApprovedManifestSHA256 ('A' * 64) -TrustedPublisherThumbprint ('B' * 40) | Out-Null
    } catch {
        $fakePublisherRejected = $_.Exception.Message -match 'requires signed scripts'
    }
    if (-not $fakePublisherRejected) {
        throw 'Backup task registration trusted an unsigned launcher with forged approval values.'
    }
    if (@(Get-ScheduledTask -TaskName 'EsteriumERP-Backup' -ErrorAction SilentlyContinue).Count -ne 0) {
        throw 'Denied backup registration unexpectedly created a task.'
    }
    # Spoofing the CI-only fixture flag without the dedicated disposable
    # SCM job marker must also refuse registration before checking any data.
    $previousFixtureMarker = $env:ESTERIUM_SCM_DISPOSABLE_CI
    try {
        $env:ESTERIUM_SCM_DISPOSABLE_CI = '0'
        $fixtureRejected = $false
        try {
            & $registration -ConfigFile $configPath -Apply -UnsignedDisposableCIFixture | Out-Null
        } catch {
            $fixtureRejected = $_.Exception.Message -match 'requires disposable hosted Windows SCM CI'
        }
        if (-not $fixtureRejected) {
            throw 'Backup task registration permitted CI-only bypass without disposable marker.'
        }
    } finally {
        if ($null -eq $previousFixtureMarker) {
            Remove-Item Env:ESTERIUM_SCM_DISPOSABLE_CI -ErrorAction SilentlyContinue
        } else {
            $env:ESTERIUM_SCM_DISPOSABLE_CI = $previousFixtureMarker
        }
    }
    function Assert-Reject([string]$reason) {
        $rejected = $false
        try { & $runner -ConfigFile $configPath -CheckOnly | Out-Null }
        catch { $rejected = $true }
        if (-not $rejected) { throw "Backup preflight accepted $reason" }
    }
    foreach ($unsafeIdentity in @('postgres', 'esterium_app', 'ESTERIUM_BACKUP')) {
        $config.PGUSER = $unsafeIdentity
        Write-Config
        Assert-Reject 'an identity other than the dedicated backup role'
    }
    $config.PGUSER = 'esterium_backup'
    $config.PGDATABASE = 'postgres'
    Write-Config
    Assert-Reject 'a database other than the installed ERP database'
    $config.PGDATABASE = 'esterium'
    $config['PGPASSWORD'] = 'this-is-not-a-real-secret'
    Write-Config
    Assert-Reject 'an inline password property'
    $config.Remove('PGPASSWORD')
    $config.ExternalBackupDir = $local
    Write-Config
    Assert-Reject 'a local-only destination'
    $config.ExternalBackupDir = '\\localhost\protected-backups'
    Write-Config
    Assert-Reject 'an SMB share on the same machine'
    $config.ExternalBackupDir = '\\other-computer\protected-backups'
    $config.PGHOST = '192.168.0.5'
    Write-Config
    Assert-Reject 'a remote database server'
    $config.PGHOST = '127.0.0.1'
    $config.BackupDir = Join-Path $env:ProgramFiles 'EsteriumERP-UnsafeTest'
    Write-Config
    Assert-Reject 'backups inside Program Files'
    $config.BackupDir = $local
    Write-Config
    $aclOutput = & icacls.exe $passPath '/grant' '*S-1-5-32-545:R' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic insecure ACL setup failed: $aclOutput" }
    Assert-Reject 'PostgreSQL password file readable by Users'
    $aclOutput = & icacls.exe $passPath '/remove:g' '*S-1-5-32-545' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "ACL cleanup failed: $aclOutput" }
    # A different OS identity is not a public group, but must still not be
    # allowed to read the backup service's protected files.
    $aclOutput = & icacls.exe $passPath '/grant' '*S-1-5-19:R' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic LocalService ACL setup failed: $aclOutput" }
    Assert-Reject 'PostgreSQL password file readable by an unapproved Windows service account'
    $aclOutput = & icacls.exe $passPath '/remove:g' '*S-1-5-19' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic LocalService ACL cleanup failed: $aclOutput" }
    # The task account needs only ReadData; Modify lets a compromised
    # backup process replace its own credentials/remote destination.
    foreach ($protectedPath in @($passPath, $configPath)) {
        $aclOutput = & icacls.exe $protectedPath '/grant:r' '*S-1-5-20:M' 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Synthetic NetworkService Modify ACL failed: $aclOutput" }
        Assert-Reject 'NetworkService modifying its own protected backup input'
        $aclOutput = & icacls.exe $protectedPath '/grant:r' '*S-1-5-20:R' 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Synthetic read-only ACL recovery failed: $aclOutput" }
        $restored = @(& $runner -ConfigFile $configPath -CheckOnly) -join ' '
        if ($restored -notmatch 'PASS: protected backup task configuration validated') {
            throw 'Restored read-only NetworkService permission is still rejected.'
        }
    }
    # The public TLS root may be readable, but never replaceable by ordinary
    # Windows users or unrelated service accounts.
    $aclOutput = & icacls.exe $cert '/grant' '*S-1-5-32-545:W' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic public CA write ACL failed: $aclOutput" }
    Assert-Reject 'a writable PostgreSQL root CA'
    $aclOutput = & icacls.exe $cert '/remove:g' '*S-1-5-32-545' 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Synthetic TLS root ACL cleanup failed: $aclOutput" }
    $certCheck = @(& $runner -ConfigFile $configPath -CheckOnly) -join ' '
    if ($certCheck -notmatch 'PASS: protected backup task configuration validated') {
        throw 'PostgreSQL root CA with secure ACL was unexpectedly rejected.'
    }
    $badTime = $false
    try { & $registration -ConfigFile $configPath -DailyAt '25:90' | Out-Null }
    catch { $badTime = $true }
    if (-not $badTime) { throw 'Invalid scheduling time was accepted.' }
    Write-Output 'PASS: backup scheduler plan is read-only and rejects insecure credentials, disk and configuration.'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
