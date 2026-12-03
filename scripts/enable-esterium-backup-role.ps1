#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ApprovedManifestSHA256,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-fA-F0-9]{40}$')][string]$TrustedPublisherThumbprint,
    [ValidateRange(1024,65535)][int]$PostgresPort=5432,
    [string]$BackupAccountName,
    [ValidatePattern('^S-1-5-21-(?:[0-9]+-){3}[0-9]+$')][string]$ApprovedBootstrapOwnerSid,
    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess) {
    throw 'Use Windows PowerShell 5.1 x64 elevado na VM aprovada.'
}
$admins = [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$system = [Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$trustedOwners = @($admins.Value,$system.Value,'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$base = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Esterium'
$programFiles = [Environment]::GetFolderPath('ProgramFiles')
$bundle = Join-Path $programFiles 'EsteriumERP'
$tools = Join-Path $bundle 'tools'
$rootCA = Join-Path $base 'PostgresTlsPolicy\certificates\root.crt'
$bootstrapDir = Join-Path $base 'DependencyBootstrap'
$adminFile = Join-Path $bootstrapDir 'pg-super.secret'
$dataDir = Join-Path $base 'PostgresData'
$secretsDir = Join-Path $base 'BackupSecrets'
$pgpass = Join-Path $secretsDir 'preupdate-pgpass.secret'
$psql = Join-Path $programFiles 'PostgreSQL\16\bin\psql.exe'
$reader = $null
$approvedHistoricalOwner = $null

function Assert-ProtectedChain([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    $cursor = $item.FullName
    if (-not $item.PSIsContainer -and ($item.Attributes -band [IO.FileAttributes]::Directory)) {
        throw 'Tipo de arquivo inesperado.'
    }
    while ($cursor) {
        $entry = Get-Item -LiteralPath $cursor -Force
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Caminho redirecionado recusado.' }
        $acl = Get-Acl -LiteralPath $cursor
        $descriptor = [Security.AccessControl.RawSecurityDescriptor]::new($acl.Sddl)
        if ($null -eq $descriptor.DiscretionaryAcl) { throw 'Caminho protegido sem DACL.' }
        $owners = $trustedOwners
        if ($approvedHistoricalOwner -and $cursor -in @($bootstrapDir,$adminFile)) { $owners += $approvedHistoricalOwner }
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $owners) {
            throw 'Proprietário de caminho protegido não aprovado.'
        }
        $change = [Security.AccessControl.FileSystemRights]'Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership'
        if (-not $entry.PSIsContainer) { $change = $change -bor [Security.AccessControl.FileSystemRights]::Write }
        foreach ($rule in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($rule.AccessControlType -eq 'Allow' -and
                -not ($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
                $rule.IdentityReference.Value -notin $trustedOwners -and
                ($rule.FileSystemRights -band $change) -ne 0) {
                throw 'Caminho protegido pode ser alterado por outra identidade.'
            }
        }
        $parent = [IO.Path]::GetDirectoryName($cursor.TrimEnd('\'))
        if (-not $parent -or $cursor -eq $parent) { break }
        $cursor = $parent
    }
}

function New-SecretAcl([bool]$Directory,[bool]$InheritChildren=$false) {
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() }
           else { [Security.AccessControl.FileSecurity]::new() }
    $acl.SetAccessRuleProtection($true,$false)
    $acl.SetOwner($admins)
    # Explicit rules by default; only the previously prepared directory uses OI/CI.
    foreach ($who in @($system,$admins)) {
        if ($Directory -and $InheritChildren) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($who,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
        } else {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($who,'FullControl','Allow'))
        }
    }
    if ($reader) {
        $rights = if ($Directory) { 'ReadAndExecute' } else { 'Read' }
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($reader,$rights,'Allow'))
    }
    return $acl
}

function Assert-SecretAcl([string]$Path,[Security.AccessControl.FileSystemSecurity]$Expected,[bool]$InheritedPreparedFile=$false) {
    Assert-ProtectedChain $Path
    $actual = Get-Acl -LiteralPath $Path
    $sidType = [Security.Principal.SecurityIdentifier]
    $actualRules = @($actual.GetAccessRules($true,$true,$sidType) | ForEach-Object {
        '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.IdentityReference.Value,$_.AccessControlType,[int]$_.FileSystemRights,
            $_.InheritanceFlags,$_.PropagationFlags,$_.IsInherited
    } | Sort-Object)
    $expectedRules = @($Expected.GetAccessRules($true,$true,$sidType) | ForEach-Object {
        $inherited = if ($InheritedPreparedFile) { $true } else { $_.IsInherited }
        '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.IdentityReference.Value,$_.AccessControlType,[int]$_.FileSystemRights,
            $_.InheritanceFlags,$_.PropagationFlags,$inherited
    } | Sort-Object)
    if (($actual.AreAccessRulesProtected -eq $InheritedPreparedFile) -or $actual.GetOwner($sidType).Value -ne $admins.Value -or
        ($actualRules -join ',') -cne ($expectedRules -join ',')) {
        throw 'ACL de BackupSecrets ou PGPASSFILE diferente da esperada. Revisar sem alterar ACL existente.'
    }
}

# The database root follows the dedicated-service ACL contract from the
# approved installer, not the stricter ACL contract for maintenance secrets.
function Assert-PostgresRootDescriptor([Security.AccessControl.RawSecurityDescriptor]$Descriptor,[string]$ServiceSid) {
    if ($ServiceSid -cnotmatch '^S-1-5-21-(?:[0-9]+-){3}[0-9]+$') { throw 'SID de servico recusado.' }
    $allowed = @($admins.Value,$system.Value,$ServiceSid)
    if ($null -eq $Descriptor.Owner -or $Descriptor.Owner.Value -notin $allowed -or
        $null -eq $Descriptor.DiscretionaryAcl -or
        -not ($Descriptor.ControlFlags -band [Security.AccessControl.ControlFlags]::DiscretionaryAclProtected)) {
        throw 'Raiz PostgreSQL fora da politica aprovada.'
    }
    $effective = @{}; $propagating = @{}
    foreach ($ace in $Descriptor.DiscretionaryAcl) {
        if ($ace -isnot [Security.AccessControl.CommonAce] -or
            $ace.AceQualifier -ne [Security.AccessControl.AceQualifier]::AccessAllowed -or $ace.IsCallback) {
            throw 'ACE PostgreSQL inesperada.'
        }
        $sid = $ace.SecurityIdentifier.Value
        if ($sid -notin $allowed) { throw 'Identidade PostgreSQL inesperada.' }
        $maximum = if ($sid -eq $ServiceSid) { 0x1301BF } else { 0x1F01FF }
        if (($ace.AccessMask -band (-bnot $maximum)) -ne 0) { throw 'Privilegio PostgreSQL excessivo.' }
        $flags = [int]$ace.AceFlags
        if (($flags -band 8) -eq 0) { $effective[$sid] = [int]$effective[$sid] -bor $ace.AccessMask }
        if (($flags -band 3) -eq 3 -and ($flags -band 4) -eq 0) {
            $propagating[$sid] = [int]$propagating[$sid] -bor $ace.AccessMask
        }
    }
    foreach ($sid in $allowed) {
        $minimum = if ($sid -eq $ServiceSid) { 0x1301BF } else { 0x1F01FF }
        if (-not $effective.ContainsKey($sid) -or -not $propagating.ContainsKey($sid) -or
            ($effective[$sid] -band $minimum) -ne $minimum -or ($propagating[$sid] -band $minimum) -ne $minimum) {
            throw 'Permissoes PostgreSQL incompletas.'
        }
    }
}
function Assert-PostgresDataRoot {
    Assert-ProtectedChain (Split-Path -Parent $dataDir)
    $entry = Get-Item -LiteralPath $dataDir -Force
    if (-not $entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Raiz PostgreSQL nao fisica.'
    }
    $svc = Get-CimInstance Win32_Service -Filter "Name='EsteriumPostgreSQL16'"
    $account = Get-LocalUser -Name 'esterium_pgsvc'
    if ($null -eq $svc -or $svc.State -ne 'Running' -or -not $account.Enabled -or
        $account.PrincipalSource -ne 'Local' -or
        $svc.StartName -notin @('.\esterium_pgsvc',($env:COMPUTERNAME+'\esterium_pgsvc'))) {
        throw 'Identidade efetiva do servico PostgreSQL divergente.'
    }
    $expected = '"' + (Join-Path (Split-Path -Parent $psql) 'pg_ctl.exe') + '" runservice -N "EsteriumPostgreSQL16" -D "' + $dataDir + '"'
    if ($svc.PathName -cnotin @($expected,($expected+' -w'))) { throw 'Comando do servico PostgreSQL divergente.' }
    $raw = [Security.AccessControl.RawSecurityDescriptor]::new((Get-Acl -LiteralPath $dataDir).GetSecurityDescriptorBinaryForm(),0)
    Assert-PostgresRootDescriptor $raw $account.SID.Value
}

function Confirm-InstalledBundle {
    Assert-ProtectedChain $bundle
    $manifest = Join-Path $bundle 'bundle-manifest.json'
    Assert-ProtectedChain $manifest
    if ((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash -ine $ApprovedManifestSHA256) {
        throw 'Manifesto da instalação diverge da aprovação independente.'
    }
    $inventory = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json
    foreach ($name in 'check-esterium-signed-release.ps1','verify-esterium-bundle.ps1','run-esterium-scheduled-backup.ps1') {
        $relative = "tools/$name"
        $path = Join-Path $bundle $relative
        Assert-ProtectedChain $path
        $records = @($inventory.files | Where-Object { $_.path -ceq $relative })
        $sig = Get-AuthenticodeSignature -LiteralPath $path
        if ($records.Count -ne 1 -or $records[0].sha256 -ine (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -or
            $sig.Status -ne 'Valid' -or $null -eq $sig.SignerCertificate -or
            $sig.SignerCertificate.Thumbprint -ine $TrustedPublisherThumbprint) {
            throw 'Ferramenta instalada sem assinatura ou hash aprovados.'
        }
    }
    # Do not surface output of child tools on a refusal.
    & (Join-Path $tools 'check-esterium-signed-release.ps1') -BundleDir $bundle `
        -ExpectedManifestSHA256 $ApprovedManifestSHA256 -ExpectedPublisherThumbprint $TrustedPublisherThumbprint | Out-Null
}

function Get-InstalledRoleProbe {
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        (Join-Path $tools 'run-esterium-scheduled-backup.ps1'),[ref]$null,[ref]$parseErrors)
    $queries = @($ast.FindAll({
        param($n)
        $n -is [Management.Automation.Language.StringConstantExpressionAst] -and
        $n.Value.StartsWith('SELECT CASE WHEN',[StringComparison]::Ordinal) -and
        $n.Value.EndsWith("THEN 'PASS' ELSE 'REFUSED' END;",[StringComparison]::Ordinal)
    },$true))
    if (@($parseErrors).Count -ne 0 -or $queries.Count -ne 1) { throw 'Consulta oficial de identidade inesperada.' }
    return $queries[0].Value
}

function Send-PrivateBytes([IO.Stream]$Stream,[byte[]]$Bytes) {
    $write = $Stream.WriteAsync($Bytes,0,$Bytes.Length)
    if (-not $write.Wait(12000)) { throw 'Entrada privada do psql excedeu o tempo da operação.' }
}

function Invoke-ProtectedPsql([bool]$Admin,[byte[]]$AdminBytes,[string]$Before,[byte[]]$NewSecret,[string]$After,[string]$Passfile) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $psql
    $info.WorkingDirectory = Split-Path -Parent $psql
    $user = if ($Admin) { 'postgres' } else { 'esterium_backup' }
    $prompt = if ($Admin) { '-W' } else { '-w' }
    $info.Arguments = "-X -qAt -v ON_ERROR_STOP=1 -v VERBOSITY=terse $prompt -h localhost -p $PostgresPort -U $user -d esterium -f -"
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($key in @($info.EnvironmentVariables.Keys)) {
        if ($key -match '^(PG|PSQL|SSLKEYLOGFILE$)') { $info.EnvironmentVariables.Remove($key) }
    }
    $info.EnvironmentVariables['PGPASSFILE'] = $Passfile
    $info.EnvironmentVariables['PGSSLROOTCERT'] = $rootCA
    $info.EnvironmentVariables['PGSSLMODE'] = 'verify-full'
    $info.EnvironmentVariables['PGGSSENCMODE'] = 'disable'
    $info.EnvironmentVariables['PGREQUIREAUTH'] = 'scram-sha-256'
    $info.EnvironmentVariables['PGCLIENTENCODING'] = 'UTF8'
    $info.EnvironmentVariables['PGCONNECT_TIMEOUT'] = '10'
    $info.EnvironmentVariables['PGAPPNAME'] = 'esterium-backup-role-maintenance'
    $process = [Diagnostics.Process]::Start($info)
    if ($null -eq $process) { throw 'psql não iniciou.' }
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        # Drain stderr but never relay it or retain its contents in a string.
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $stream = $process.StandardInput.BaseStream
        try {
            $newline = [byte[]]@(10)
            if ($Admin) { Send-PrivateBytes $stream $AdminBytes; Send-PrivateBytes $stream $newline }
            $block = [Text.Encoding]::UTF8.GetBytes($Before + [char]10)
            Send-PrivateBytes $stream $block
            if ($NewSecret) {
                for ($i=0; $i -lt 2; $i++) { Send-PrivateBytes $stream $NewSecret; Send-PrivateBytes $stream $newline }
            }
            if ($After) {
                $block = [Text.Encoding]::UTF8.GetBytes($After + [char]10)
                Send-PrivateBytes $stream $block
            }
        } finally { $process.StandardInput.Close() }
        if (-not $process.WaitForExit(30000)) { throw 'psql excedeu o tempo da operação.' }
        $stderr.GetAwaiter().GetResult()
        return [pscustomobject]@{Code=$process.ExitCode; Lines=@($stdout.GetAwaiter().GetResult() -split '\r?\n' | Where-Object { $_ })}
    } finally {
        try { if (-not $process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) } }
        finally { $process.Dispose() }
    }
}

function Assert-OnlyResult($Result,[string]$Expected) {
    if ($Result.Code -ne 0 -or $Result.Lines.Count -ne 1 -or $Result.Lines[0] -cne $Expected) {
        throw 'psql recusou o gate ou retornou um resultado inesperado.'
    }
}

# The guard runs once read-only and again under a lock before any ALTER ROLE.
$identitySql = @'
DO $target$
BEGIN
 IF current_database() <> 'esterium' OR session_user <> 'postgres' OR current_user <> session_user
    OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname=current_user AND rolsuper)
    OR inet_server_port() <> __EXPECTED_PORT__ OR host(inet_server_addr()) NOT IN ('127.0.0.1','::1')
    OR current_setting('server_version_num')::int / 10000 <> 16
    OR current_setting('password_encryption') <> 'scram-sha-256'
    OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl)
    OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_database WHERE datname=current_database() AND pg_get_userbyid(datdba)='esterium_app')
    OR lower(replace(current_setting('data_directory'),chr(92),'/')) <> lower('__EXPECTED_DATA__')
 THEN RAISE EXCEPTION 'ESTERIUM_BACKUP_WRONG_TARGET'; END IF;
END $target$;
'@

$roleGuard = @'
DO $staged$
DECLARE backup_oid oid;
BEGIN
 SELECT oid INTO backup_oid FROM pg_catalog.pg_authid WHERE rolname='esterium_backup' AND
   NOT (rolcanlogin OR rolinherit OR rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)
   AND rolpassword IS NULL AND rolvaliduntil IS NULL;
 IF backup_oid IS NULL
   OR EXISTS (SELECT 1 FROM pg_catalog.pg_auth_members WHERE member=backup_oid OR roleid=backup_oid)
   OR EXISTS (SELECT 1 FROM pg_catalog.pg_shdepend WHERE refclassid='pg_catalog.pg_authid'::regclass AND refobjid=backup_oid AND deptype='o')
   OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_db_role_setting s JOIN pg_catalog.pg_database d ON s.setdatabase=d.oid
        WHERE s.setrole=backup_oid AND d.datname=current_database() AND s.setconfig=ARRAY['default_transaction_read_only=on'])
   OR (SELECT count(*) FROM pg_catalog.pg_db_role_setting WHERE setrole=backup_oid) <> 1
   OR (SELECT count(*) FROM public.schema_migrations) <> 1
   OR NOT EXISTS (SELECT 1 FROM public.schema_migrations WHERE version>0 AND NOT dirty)
   OR NOT has_database_privilege(backup_oid,current_database(),'CONNECT')
   OR has_database_privilege(backup_oid,current_database(),'CREATE')
   OR NOT has_schema_privilege(backup_oid,'public','USAGE')
   OR has_schema_privilege(backup_oid,'public','CREATE')
   OR EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relkind IN ('r','p','v','m','f') AND
        (c.relrowsecurity OR NOT has_table_privilege(backup_oid,c.oid,'SELECT') OR
         has_table_privilege(backup_oid,c.oid,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') OR
         has_any_column_privilege(backup_oid,c.oid,'INSERT,UPDATE,REFERENCES')))
   OR EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relkind='S' AND
        (NOT has_sequence_privilege(backup_oid,c.oid,'SELECT') OR has_sequence_privilege(backup_oid,c.oid,'USAGE,UPDATE')))
   OR EXISTS (SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname='public' AND p.prosecdef AND has_function_privilege(backup_oid,p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'ESTERIUM_BACKUP_STAGED_ROLE_REFUSED'; END IF;
END $staged$;
'@

$finishActivation = @'
ALTER ROLE esterium_backup LOGIN;
DO $scram$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_authid WHERE rolname='esterium_backup' AND rolcanlogin
                AND rolpassword LIKE 'SCRAM-SHA-256$%') THEN
    RAISE EXCEPTION 'ESTERIUM_BACKUP_SCRAM_REFUSED';
 END IF;
END $scram$;
SELECT 'MARK|' || oid || '|' || encode(sha256(convert_to(rolpassword,'UTF8')),'hex')
FROM pg_catalog.pg_authid WHERE rolname='esterium_backup';
COMMIT;
SELECT 'COMMITTED';
'@

function Undo-OwnActivation([string]$Marker,[byte[]]$AdminBytes) {
    if ($Marker -cnotmatch '^MARK\|([0-9]{1,10})\|([0-9a-f]{64})$') { return $false }
    $oid = $Matches[1]
    $digest = $Matches[2]
    $undo = @'
DO $undo$
BEGIN
 IF EXISTS (SELECT 1 FROM pg_catalog.pg_authid WHERE rolname='esterium_backup' AND oid=__OID__::oid AND rolcanlogin
      AND encode(sha256(convert_to(rolpassword,'UTF8')),'hex')='__DIGEST__') THEN
    ALTER ROLE esterium_backup NOLOGIN PASSWORD NULL;
 ELSIF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_authid WHERE rolname='esterium_backup' AND oid=__OID__::oid AND NOT rolcanlogin
      AND rolpassword IS NULL) THEN
    RAISE EXCEPTION 'ESTERIUM_BACKUP_RECOVERY_REFUSED';
 END IF;
END $undo$;
COMMIT;
SELECT 'RESTORED_NOLOGIN';
'@
    try {
        $result = Invoke-ProtectedPsql -Admin $true -AdminBytes $AdminBytes -Before ($lockedPrefix + $undo.Replace('__OID__',$oid).Replace('__DIGEST__',$digest)) -NewSecret $null -After '' -Passfile 'NUL'
        Assert-OnlyResult $result 'RESTORED_NOLOGIN'
        return $true
    } catch { return $false }
}

$adminBytes = $null
$diskAdmin = $null
$rawRandom = $null
$newSecret = $null
$fileCreated = $false
$preparedFile = $false
$preparedFileTouched = $false
$attemptedActivation = $false
$marker = ''
$phase = 'preflight'
try {
    Confirm-InstalledBundle
    if ($ApprovedBootstrapOwnerSid) {
        $historical = Get-LocalUser -SID ([Security.Principal.SecurityIdentifier]::new($ApprovedBootstrapOwnerSid))
        if (-not $historical.Enabled -or $historical.PrincipalSource -ne 'Local' -or
            -not @(Get-LocalGroupMember -SID $admins | Where-Object { $_.SID.Value -eq $ApprovedBootstrapOwnerSid }).Count) {
            throw 'Owner histórico aprovado precisa corresponder a administrador local habilitado.'
        }
        $approvedHistoricalOwner = $ApprovedBootstrapOwnerSid
    }
    foreach ($path in @($base,$adminFile,$rootCA,$psql)) { Assert-ProtectedChain $path }
    Assert-PostgresDataRoot
    foreach ($path in @($adminFile,$rootCA,$psql)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Entrada de arquivo obrigatório ausente.' }
    }
    if ((Get-Service -Name 'EsteriumPostgreSQL16').Status -ne 'Running') { throw 'Serviço PostgreSQL não está ativo.' }
    $adminAcl = Get-Acl -LiteralPath $adminFile
    $approvedAdminOwners = @($system.Value,$admins.Value)
    if ($approvedHistoricalOwner) { $approvedAdminOwners += $approvedHistoricalOwner }
    if ($adminAcl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $approvedAdminOwners -or
        @($adminAcl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {
            $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin @($system.Value,$admins.Value)
        }).Count -ne 0) { throw 'ACL da credencial administrativa não aprovada.' }
    if ($BackupAccountName) {
        $account = Get-LocalUser -Name $BackupAccountName
        if (-not $account.Enabled -or $account.PrincipalSource -ne 'Local' -or
            $account.SID.Value -cnotmatch '^S-1-5-21-(?:[0-9]+-){3}[0-9]+$' -or [long]($account.SID.Value.Split('-')[-1]) -lt 1000) {
            throw 'Leitor adicional não é uma conta local dedicada habilitada.'
        }
        $reader = $account.SID
        foreach ($group in Get-LocalGroup) {
            if ($group.SID.Value -ne 'S-1-5-32-545' -and
                @(Get-LocalGroupMember -SID $group.SID | Where-Object { $_.SID.Value -eq $reader.Value }).Count) {
                throw 'Leitor adicional pertence a grupo fora de Users.'
            }
        }
    }
    $dirAcl = New-SecretAcl $true
    $fileAcl = New-SecretAcl $false
    $preparedDirectory = $false
    if (Test-Path -LiteralPath $secretsDir) {
        if (-not (Test-Path -LiteralPath $secretsDir -PathType Container)) { throw 'Diretorio de segredos invalido.' }
        try { Assert-SecretAcl $secretsDir $dirAcl }
        catch {
            if ($reader) { throw }
            $dirAcl = New-SecretAcl $true $true
            Assert-SecretAcl $secretsDir $dirAcl
            $preparedDirectory = $true
        }
    }
    if (Test-Path -LiteralPath $pgpass) {
        if (-not $preparedDirectory -or $reader -or -not (Test-Path -LiteralPath $pgpass -PathType Leaf)) {
            throw 'Arquivo existente fora do estado inicial aprovado.'
        }
        Assert-SecretAcl $pgpass $fileAcl $true
        if ((Get-Item -LiteralPath $pgpass -Force).Length -ne 0) { throw 'Arquivo existente nao vazio; preservar.' }
        $preparedFile = $true
    }
    $probe = Get-InstalledRoleProbe
    $normalizedData = $dataDir.Replace('\','/').Replace("'","''")
    $identitySql = $identitySql.Replace('__EXPECTED_DATA__',$normalizedData).Replace('__EXPECTED_PORT__',[string]$PostgresPort)
    $timeLimits = "SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='12s'; SET LOCAL search_path=pg_catalog;"
    $lockedPrefix = "BEGIN; $timeLimits" + [char]10 + $identitySql + [char]10 +
        "SELECT pg_advisory_xact_lock(239,1); LOCK TABLE pg_catalog.pg_authid IN SHARE ROW EXCLUSIVE MODE;" + [char]10
    # The admin child uses -W and supplies the original file content via the private input pipe.
    # NUL suppresses ambient passfile resolution. No password uses an environment variable.
    $phase = 'credencial e estado NOLOGIN'
    $size = (Get-Item -LiteralPath $adminFile -Force).Length
    if ($size -lt 48 -or $size -gt 130) { throw 'Formato do arquivo administrativo inesperado.' }
    $diskAdmin = [IO.File]::ReadAllBytes($adminFile)
    $n = $diskAdmin.Length
    while ($n -gt 0 -and $diskAdmin[$n-1] -in 10,13) { $n-- }
    if ($n -lt 48 -or $n -gt 128) { throw 'Formato da credencial administrativa inesperado.' }
    $adminBytes = [byte[]]::new($n)
    for ($i=0; $i -lt $n; $i++) {
        $c = $diskAdmin[$i]
        if (-not (($c -ge 48 -and $c -le 57) -or ($c -ge 65 -and $c -le 90) -or
                  ($c -ge 97 -and $c -le 122) -or $c -in 45,95)) { throw 'Formato da credencial administrativa inesperado.' }
        $adminBytes[$i] = $c
    }
    [Array]::Clear($diskAdmin,0,$diskAdmin.Length)
    $sqlPlan = "BEGIN READ ONLY; $timeLimits" + [char]10 + $identitySql + [char]10 + $roleGuard + [char]10 +
        "COMMIT; SELECT 'READY_NOLOGIN';"
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $sqlPlan $null '' 'NUL') 'READY_NOLOGIN'
    if (-not $Apply) {
        Write-Output 'PLAN: identidade TLS/SCRAM e papel NOLOGIN sem senha confirmados. Nenhum arquivo ou papel alterado.'
        return
    }
    $phase = 'criar PGPASSFILE protegido'
    if (-not (Test-Path -LiteralPath $secretsDir)) { [void][IO.Directory]::CreateDirectory($secretsDir,$dirAcl) }
    Assert-SecretAcl $secretsDir $dirAcl
    $rawRandom = [byte[]]::new(32)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($rawRandom) } finally { $rng.Dispose() }
    $alphabet = [Text.Encoding]::ASCII.GetBytes('0123456789abcdef')
    $newSecret = [byte[]]::new(64)
    for ($i=0; $i -lt $rawRandom.Length; $i++) {
        $newSecret[2*$i] = $alphabet[$rawRandom[$i] -shr 4]
        $newSecret[(2*$i)+1] = $alphabet[$rawRandom[$i] -band 15]
    }
    if ($preparedFile) {
        Assert-SecretAcl $pgpass $fileAcl $true
        $stream = [IO.FileStream]::new($pgpass,[IO.FileMode]::Open,[IO.FileAccess]::Write,
            [IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough)
    } else {
        $stream = [IO.FileStream]::new($pgpass,[IO.FileMode]::CreateNew,[Security.AccessControl.FileSystemRights]::Write,
            [IO.FileShare]::None,4096,[IO.FileOptions]::WriteThrough,$fileAcl)
        $fileCreated = $true
    }
    try {
        if ($stream.Length -ne 0) { throw 'Arquivo deixou de estar vazio; preservar.' }
        if ($preparedFile) { $preparedFileTouched = $true }
        $prefix = [Text.Encoding]::ASCII.GetBytes(('localhost:{0}:esterium:esterium_backup:' -f $PostgresPort))
        $stream.Write($prefix,0,$prefix.Length)
        $stream.Write($newSecret,0,$newSecret.Length)
        $stream.WriteByte(10)
        $stream.Flush($true)
    } finally { $stream.Dispose() }
    Assert-SecretAcl $pgpass $fileAcl $preparedFile
    $phase = 'ativar em transação'
    $before = $lockedPrefix + $roleGuard + [char]10 + '\password esterium_backup'
    $attemptedActivation = $true
    $activation = Invoke-ProtectedPsql $true $adminBytes $before $newSecret $finishActivation 'NUL'
    $marks = @($activation.Lines | Where-Object { $_ -cmatch '^MARK\|[0-9]{1,10}\|[0-9a-f]{64}$' })
    if ($marks.Count -eq 1) { $marker = $marks[0] }
    if ($activation.Code -ne 0 -or -not $marker -or $activation.Lines -cnotcontains 'COMMITTED') {
        throw 'Commit não confirmado.'
    }
    $phase = 'validar login efetivo com PGPASSFILE'
    Assert-OnlyResult (Invoke-ProtectedPsql $false $null $probe $null '' $pgpass) 'PASS'
    $negative = Invoke-ProtectedPsql $false $null "SELECT 'UNEXPECTED_LOGIN';" $null '' 'NUL'
    if ($negative.Code -ne 2 -or $negative.Lines.Count -ne 0) { throw 'Conexão sem senha não foi recusada como esperado.' }
    Assert-SecretAcl $pgpass $fileAcl $preparedFile
    Write-Output 'PASS: esterium_backup ativo. TLS verify-full, SCRAM, leitura e recusa sem senha confirmados.'
    Write-Output ('PGPASSFILE: ' + $pgpass)
} catch {
    $restored = $false
    if ($attemptedActivation -and $marker) { $restored = Undo-OwnActivation $marker $adminBytes }
    if ($fileCreated -and (-not $attemptedActivation -or $restored)) {
        try { [IO.File]::Delete($pgpass) }
        catch { throw 'Ativação recusada. Estado inicial do papel preservado ou restaurado. Revisar arquivo protegido remanescente.' }
    }
    if ($preparedFileTouched) {
        if ($restored) { throw ('NOLOGIN restaurado; arquivo preexistente preservado para reconciliacao. Etapa: ' + $phase + '.') }
        if (-not $attemptedActivation) { throw ('Ativacao nao iniciada; arquivo preexistente preservado para reconciliacao. Etapa: ' + $phase + '.') }
    }
    if ($restored) { throw ('Ativação não aceita. NOLOGIN/sem senha restaurado. Etapa: ' + $phase + '.') }
    if ($attemptedActivation) {
        throw ('Estado do commit não confirmado. PGPASSFILE protegido preservado. Revisão administrativa necessária. Etapa: ' + $phase + '.')
    }
    throw ('Operação recusada antes da ativação. Etapa: ' + $phase + '.')
} finally {
    foreach ($buffer in @($diskAdmin,$adminBytes,$rawRandom,$newSecret)) {
        if ($null -ne $buffer) { [Array]::Clear($buffer,0,$buffer.Length) }
    }
}
