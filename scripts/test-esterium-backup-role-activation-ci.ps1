#requires -Version 5.1
#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$MaintenanceScript,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ApprovedManifestSHA256,
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-fA-F0-9]{40}$')][string]$TrustedPublisherThumbprint,
    [Parameter(Mandatory=$true)][ValidateRange(1024,65535)][int]$PostgresPort
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
# Never execute this fixture on an operator machine or VM.
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:ESTERIUM_FULL_INSTALL_DISPOSABLE_CI -ne '1' -or
    -not $env:RUNNER_TEMP -or -not $env:GITHUB_WORKSPACE) {
    throw 'Requires expressly enabled disposable GitHub-hosted Windows.'
}
if ($PSVersionTable.PSEdition -ne 'Desktop' -or -not [Environment]::Is64BitProcess) {
    throw 'Windows PowerShell 5.1 x64 required.'
}
$path=(Resolve-Path -LiteralPath $MaintenanceScript).Path
if (-not $path.StartsWith(([IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\')+'\'),[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Signed maintenance copy must be in runner temporary root.'
}
$sig=Get-AuthenticodeSignature -LiteralPath $path
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Thumbprint -ine $TrustedPublisherThumbprint) {
    throw 'Maintenance fixture signature not approved.'
}
$base=Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'Esterium'
$bundle=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'EsteriumERP'
$tools=Join-Path $bundle 'tools'
$psql=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PostgreSQL\16\bin\psql.exe'
$rootCA=Join-Path $base 'PostgresTlsPolicy\certificates\root.crt'
$bootstrapDir=Join-Path $base 'DependencyBootstrap'
$adminFile=Join-Path $bootstrapDir 'pg-super.secret'
$dataDir=Join-Path $base 'PostgresData'
$secretsDir=Join-Path $base 'BackupSecrets'
$pgpass=Join-Path $secretsDir 'preupdate-pgpass.secret'
$admins=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$system=[Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$trustedOwners=@($admins.Value,$system.Value,'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$reader=$null
$approvedHistoricalOwner=$null
$options=@{
    ApprovedManifestSHA256=$ApprovedManifestSHA256
    TrustedPublisherThumbprint=$TrustedPublisherThumbprint
    PostgresPort=$PostgresPort
}
# The hosted runner's own historical local-admin owner may be explicitly
# approved only if it matches the actual current administrator.
$owner=(Get-Acl -LiteralPath $adminFile).GetOwner([Security.Principal.SecurityIdentifier]).Value
if ($owner -notin @($admins.Value,$system.Value)) {
    $me=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if ($owner -ne $me) { throw 'Unexpected synthetic bootstrap owner.' }
    $options.ApprovedBootstrapOwnerSid=$me
    $approvedHistoricalOwner=$me
}
$tokens=$null;$parseErrors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$parseErrors)
if (@($parseErrors).Count) { throw 'Maintenance parse failed.' }
# Extract only helpers from the already verified, signed source.
# The full entrypoint is invoked separately for all PLAN/Apply checks.
foreach($name in 'Assert-ProtectedChain','New-SecretAcl','Assert-SecretAcl','Assert-PostgresRootDescriptor','Assert-PostgresDataRoot','Confirm-InstalledBundle','Send-PrivateBytes','Invoke-ProtectedPsql','Assert-OnlyResult'){
    $nodes=@($ast.FindAll({param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -ceq $name},$true))
    if ($nodes.Count -ne 1) { throw 'Unexpected maintenance helper inventory.' }
    . ([scriptblock]::Create($nodes[0].Extent.Text))
}
Confirm-InstalledBundle
Assert-PostgresDataRoot
Assert-ProtectedChain $adminFile
$acl=Get-Acl -LiteralPath $adminFile
if (@($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]) | Where-Object {
    $_.AccessControlType -eq 'Allow' -and $_.IdentityReference.Value -notin @($system.Value,$admins.Value)
}).Count) { throw 'Synthetic bootstrap ACL refused.' }
if (Test-Path -LiteralPath $secretsDir) { throw 'Fixture secret root must be absent.' }
$stage=Join-Path $tools 'stage-esterium-postgres-backup-role.sql'
$inventory=Get-Content -LiteralPath (Join-Path $bundle 'bundle-manifest.json') -Raw|ConvertFrom-Json
$entry=@($inventory.files|Where-Object path -ceq 'tools/stage-esterium-postgres-backup-role.sql')
if ($entry.Count -ne 1 -or (Get-FileHash -LiteralPath $stage).Hash -ine $entry[0].sha256) {
    throw 'Installed stage SQL not pinned.'
}
Assert-ProtectedChain $stage
# The original credentials are generated on this disposable runner only.
$disk=$null;$adminBytes=$null
try {
    $disk=[IO.File]::ReadAllBytes($adminFile)
    $n=$disk.Length
    while ($n -gt 0 -and $disk[$n-1] -in 10,13) { $n-- }
    if ($n -lt 48 -or $n -gt 128) { throw 'Unexpected synthetic credential format.' }
    $adminBytes=[byte[]]::new($n)
    [Array]::Copy($disk,$adminBytes,$n)
    [Array]::Clear($disk,0,$disk.Length)
    # Read-only identity gate precedes the official staging SQL.
    $expected=$dataDir.Replace('\','/').Replace("'","''")
    $identity="SELECT CASE WHEN current_user='postgres' AND current_database()='esterium' AND inet_server_port()=$PostgresPort AND host(inet_server_addr()) IN ('127.0.0.1','::1') AND lower(replace(current_setting('data_directory'),chr(92),'/'))=lower('$expected') AND EXISTS (SELECT 1 FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl) AND NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='esterium_backup') THEN 'PASS' ELSE 'REFUSED' END;"
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $identity $null '' 'NUL') 'PASS'
    $staged=Invoke-ProtectedPsql $true $adminBytes ([IO.File]::ReadAllText($stage)) $null '' 'NUL'
    if ($staged.Code -ne 0) { throw 'Official synthetic staging failed.' }
    $state="SELECT CASE WHEN NOT rolcanlogin AND rolpassword IS NULL THEN 'NOLOGIN' WHEN rolcanlogin AND rolpassword LIKE 'SCRAM-SHA-256$%' THEN 'ACTIVE' ELSE 'REFUSED' END FROM pg_authid WHERE rolname='esterium_backup';"
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $state $null '' 'NUL') 'NOLOGIN'
    $dirAcl=New-SecretAcl $true $true
    $fileAcl=New-SecretAcl $false
    [IO.Directory]::CreateDirectory($secretsDir,$dirAcl)|Out-Null
    Assert-SecretAcl $secretsDir $dirAcl
    # Nonsecret negative file. The maintenance source must refuse it.
    [IO.File]::WriteAllText($pgpass,'SYNTHETIC-REFUSAL-FIXTURE',[Text.UTF8Encoding]::new($false))
    Assert-SecretAcl $pgpass $fileAcl $true
    $before=(Get-FileHash -LiteralPath $pgpass).Hash
    $refused=$false
    try { & $path @options | Out-Null } catch { $refused=$true }
    if (-not $refused -or (Get-FileHash -LiteralPath $pgpass).Hash -ne $before) { throw 'Nonempty fixture not preserved.' }
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $state $null '' 'NUL') 'NOLOGIN'
    Write-Output 'PASS: populated synthetic file refused and role unchanged.'
    # Reset only the file this guarded disposable fixture created, while role
    # remains NOLOGIN. This is not a recovery procedure for operator files.
    $stream=[IO.FileStream]::new($pgpass,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
    try { $stream.SetLength(0);$stream.Flush($true) } finally { $stream.Dispose() }
    Assert-SecretAcl $pgpass $fileAcl $true
    $plan=@(& $path @options)
    if ($plan.Count -ne 1 -or $plan[0] -notlike 'PLAN:*') { throw 'PLAN result unexpected.' }
    if ((Get-Item -LiteralPath $pgpass).Length -ne 0) { throw 'PLAN changed fixture.' }
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $state $null '' 'NUL') 'NOLOGIN'
    Write-Output 'PASS: prepared-file PLAN left file and role unchanged.'
    $applied=@(& $path @options -Apply)
    if ($applied.Count -ne 2 -or $applied[0] -notlike 'PASS: esterium_backup ativo.*' -or $applied[1] -ne ('PGPASSFILE: '+$pgpass)) {
        throw 'Signed synthetic activation not accepted.'
    }
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $state $null '' 'NUL') 'ACTIVE'
    Assert-SecretAcl $pgpass $fileAcl $true
    Write-Output 'PASS: signed synthetic activation and actual login/negative-login gate.'
    # A second attempt must fail without rotating the synthetic credential.
    $before=(Get-FileHash -LiteralPath $pgpass).Hash
    $refused=$false
    try { & $path @options -Apply | Out-Null } catch { $refused=$true }
    if (-not $refused -or (Get-FileHash -LiteralPath $pgpass).Hash -ne $before) { throw 'Repeat activation modified file.' }
    Assert-OnlyResult (Invoke-ProtectedPsql $true $adminBytes $state $null '' 'NUL') 'ACTIVE'
    Write-Output 'PASS: repeat activation refused and original synthetic state preserved.'
    Write-Output 'LIMIT: fault injection and recovery after an uncertain commit not tested.'
} finally {
    foreach($buffer in @($disk,$adminBytes)){if($null -ne $buffer){[Array]::Clear($buffer,0,$buffer.Length)}}
}
