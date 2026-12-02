#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$ProvisionerExe,
    [Parameter(Mandatory=$true)][string]$DatabaseURLFile,
    [Parameter(Mandatory=$true)][string]$TrustedPublisherThumbprint
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
foreach($name in @([Environment]::GetEnvironmentVariables().Keys)){
    if(([string]$name).StartsWith('PG',[StringComparison]::OrdinalIgnoreCase)){
        Remove-Item -LiteralPath ('Env:'+ [string]$name) -ErrorAction SilentlyContinue
    }
}
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Este teste altera somente a instalacao PostgreSQL efemera do runner Windows hospedado.'
}
$exe=[IO.Path]::GetFullPath($ProvisionerExe)
$db=[IO.Path]::GetFullPath($DatabaseURLFile)
$expectedDb=[IO.Path]::GetFullPath((Join-Path $env:ProgramData 'Esterium\PostgresApplication\database-url.secret'))
if (-not [string]::Equals($db,$expectedDb,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'O teste de homologacao aceita somente o arquivo local protegido da instalacao efemera.'
}
$sig=Get-AuthenticodeSignature -LiteralPath $exe
if ($sig.Status -ne [Management.Automation.SignatureStatus]::Valid -or
    $null -eq $sig.SignerCertificate -or
    $sig.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
    throw 'O provisionador de homologacao do teste nao tem assinatura esperada.'
}
if (-not (Test-Path -LiteralPath $db -PathType Leaf)) { throw 'Arquivo local protegido PostgreSQL nao encontrado.' }
$cursor=$db
while ($cursor) {
    $item=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Arquivo ou diretorio PostgreSQL usa link/junction proibido.' }
    $parent=Split-Path -Parent $cursor
    if ($parent -eq $cursor) { break }
    $cursor=$parent
}
$localServiceRead=$false
foreach ($ace in (Get-Acl -LiteralPath $db).Access) {
    if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
        ($ace.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) -eq 0) { continue }
    try { $sid=$ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value }
    catch { throw 'ACL PostgreSQL contem identidade nao reconhecida.' }
    if ($sid -notin @('S-1-5-18','S-1-5-32-544','S-1-5-19')) { throw 'ACL PostgreSQL permite leitor nao aprovado.' }
    if ($sid -eq 'S-1-5-19') { $localServiceRead=$true }
}
if (-not $localServiceRead) { throw 'A conta LocalService precisa de leitura PostgreSQL.' }
$confirmation='I CONFIRM HOMOLOGATION FIXTURE'
$expectedPrefix='PASS: synthetic fixture membership B is '
$utf8=[Text.UTF8Encoding]::new($false,$true)

function Start-FixtureProcess([string]$Action,[bool]$Apply,[string]$AppEnv,[byte[]]$InputBytes=$null,[hashtable]$PostgresOverrides=@{}) {
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$exe
    $info.Arguments='--database-url-file "'+$db.Replace('"','')+'" --action '+$Action
    if ($Apply) { $info.Arguments+=' --apply --confirm "'+$confirmation+'"' }
    if ($null -ne $InputBytes) { $info.Arguments+=' --password-stdin' }
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    foreach($name in @($info.EnvironmentVariables.Keys)){
        if(([string]$name).StartsWith('PG',[StringComparison]::OrdinalIgnoreCase)){
            [void]$info.EnvironmentVariables.Remove([string]$name)
        }
    }
    $info.EnvironmentVariables['APP_ENV']=$AppEnv
    $info.EnvironmentVariables['ESTERIUM_HOMOLOGATION_FIXTURES']='1'
    $info.EnvironmentVariables['ESTERIUM_HOMOLOGATION_DISPOSABLE_CI']='1'
    foreach($name in $PostgresOverrides.Keys){$info.EnvironmentVariables[[string]$name]=[string]$PostgresOverrides[$name]}
    if ($Action -eq 'plan') { $info.Arguments+=' --ci-diagnostics' }
    $process=[Diagnostics.Process]::Start($info)
    if ($null -eq $process) { throw 'Nao foi possivel iniciar o provisionador assinado.' }
    $outputTask=$process.StandardOutput.ReadToEndAsync()
    $errorTask=$process.StandardError.ReadToEndAsync()
    if ($null -ne $InputBytes -and $InputBytes.Length -gt 0) {
        $pipe=$process.StandardInput.BaseStream
        $pipe.Write($InputBytes,0,$InputBytes.Length)
        $pipe.Flush()
    }
    $process.StandardInput.Close()
    return [pscustomobject]@{Process=$process;ProcessId=$process.Id;OutputTask=$outputTask;ErrorTask=$errorTask}
}

function Complete-FixtureProcess($Started) {
    $process=$Started.Process
    if (-not $process.WaitForExit(60000)) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        $process.Dispose()
        throw 'O provisionador excedeu o tempo no CI descartavel.'
    }
    $result=[pscustomobject]@{
        ExitCode=$process.ExitCode
        Output=$Started.OutputTask.GetAwaiter().GetResult().Trim()
        Error=$Started.ErrorTask.GetAwaiter().GetResult().Trim()
    }
    $process.Dispose()
    return $result
}

function Invoke-Fixture([string]$Action,[bool]$Apply=$false,[string]$AppEnv='homologation',[byte[]]$InputBytes=$null,[hashtable]$PostgresOverrides=@{}) {
    $started=Start-FixtureProcess -Action $Action -Apply $Apply -AppEnv $AppEnv -InputBytes $InputBytes -PostgresOverrides $PostgresOverrides
    return Complete-FixtureProcess $started
}

function Invoke-FixtureConcurrencyAndPreservationIntegrationTests {
    $backend=Join-Path $PSScriptRoot '..\backend'
    $oldURLFile=$env:ESTERIUM_HOMOLOGATION_DATABASE_URL_FILE
    $oldDisposable=$env:ESTERIUM_HOMOLOGATION_DISPOSABLE_CI
    try{
        $env:ESTERIUM_HOMOLOGATION_DATABASE_URL_FILE=$db
        $env:ESTERIUM_HOMOLOGATION_DISPOSABLE_CI='1'
        Push-Location $backend
        try{
            & go test -tags=integration ./internal/homologation -run '^TestFixture(WriteLockBlocksApplicationDML|RefusalPreservesCashAndSaleRows)$' -count=1
            if($LASTEXITCODE -ne 0){throw 'Application DML concurrency gate failed.'}
        } finally { Pop-Location }
    } finally {
        if($null -eq $oldURLFile){Remove-Item Env:ESTERIUM_HOMOLOGATION_DATABASE_URL_FILE -ErrorAction SilentlyContinue}
        else{$env:ESTERIUM_HOMOLOGATION_DATABASE_URL_FILE=$oldURLFile}
        if($null -eq $oldDisposable){Remove-Item Env:ESTERIUM_HOMOLOGATION_DISPOSABLE_CI -ErrorAction SilentlyContinue}
        else{$env:ESTERIUM_HOMOLOGATION_DISPOSABLE_CI=$oldDisposable}
    }
}

$plan=Invoke-Fixture -Action 'plan'
if ($plan.ExitCode -ne 0 -or $plan.Error -or
    $plan.Output -cne 'PLAN: two-company synthetic fixture is ready for homologation; no records changed.') {
	if ($plan.Output -match '^CI-DIAGNOSTIC: (database-role|schema-version|role-permissions|fixture-query|technical-identity|base-company|bootstrap-admin|bootstrap-memberships|operational-data(?:-[a-z_]+)?|fixture-conflict|refused)$') {
		Write-Output $plan.Output
	} else {
		Write-Output 'CI-DIAGNOSTIC: unexpected-output'
	}
    throw 'PLAN nao confirmou o estado limpo e somente leitura da base de teste.'
}
Write-Output 'PASS: PLAN foi somente leitura e recusou estado fora da fixture.'

$negative=Invoke-Fixture -Action 'provision' -Apply $true -AppEnv 'production'
if ($negative.ExitCode -eq 0 -or $negative.Output -or
    $negative.Error -cne 'FAIL: homologation fixture operation refused; no secret or database detail was emitted.') {
    throw 'A guarda de ambiente aceitou uma tentativa com APP_ENV production.'
}
Write-Output 'PASS: operacao foi recusada fora de APP_ENV homologation.'

foreach($override in @(
    @{PGHOST='192.0.2.10'},
    @{PGSSLMODE='disable'},
    @{PGSSLROOTCERT='C:\untrusted\postgres-ca.crt'}
)){
    $blocked=Invoke-Fixture -Action 'plan' -PostgresOverrides $override
    if($blocked.ExitCode -eq 0 -or $blocked.Output -cne 'CI-DIAGNOSTIC: refused' -or
       $blocked.Error -cne 'FAIL: homologation fixture operation refused; no secret or database detail was emitted.'){
        throw 'An inherited PostgreSQL host or TLS override reached the provisioner.'
    }
}
Write-Output 'PASS: inherited PGHOST, PGSSLMODE and PGSSLROOTCERT overrides were refused before connection.'

$sharedPassword='Lab-Shared-'+[Guid]::NewGuid().ToString('N')+'-A9!'
$firstPassword='Lab-First-'+[Guid]::NewGuid().ToString('N')+'-B8!'
$payload=$utf8.GetBytes($sharedPassword+[string][char]10+$firstPassword+[string][char]10)
$started=@()
$finishedIds=[Collections.Generic.HashSet[int]]::new()
$provisioned=$false
try {
    for($i=0;$i -lt 3;$i++){
        $started+=Start-FixtureProcess -Action 'provision' -Apply $true -AppEnv 'homologation' -InputBytes $payload
    }
    foreach($item in $started){
        $processId=$item.ProcessId
        $result=Complete-FixtureProcess $item
        [void]$finishedIds.Add($processId)
        if ($result.ExitCode -ne 0 -or -not $result.Output.StartsWith($expectedPrefix,[StringComparison]::Ordinal) -or
            $result.Output -notmatch 'active' -or $result.Output.Contains($sharedPassword) -or
            $result.Output.Contains($firstPassword) -or $result.Error.Contains($sharedPassword) -or
            $result.Error.Contains($firstPassword)) {
            throw 'Provisionamento concurrente falhou ou revelou credencial sintetica.'
        }
    }
    $provisioned=$true
} finally {
    foreach($item in $started){
        try {
            if (-not $finishedIds.Contains($item.ProcessId) -and -not $item.Process.HasExited) {
                Stop-Process -Id $item.ProcessId -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        try { $item.Process.Dispose() } catch { }
    }
    if($provisioned){
        $env:ESTERIUM_LAB_SHARED_EMAIL='homologation.shared@esterium.invalid'
        $env:ESTERIUM_LAB_SHARED_PASSWORD=$sharedPassword
        $env:ESTERIUM_LAB_FIRST_EMAIL='homologation.first@esterium.invalid'
        $env:ESTERIUM_LAB_FIRST_PASSWORD=$firstPassword
    }
    [Array]::Clear($payload,0,$payload.Length)
    $sharedPassword=$null
    $firstPassword=$null
}
Write-Output 'PASS: tres applies simultaneos produziram uma fixture idempotente sem expor senhas.'

$check=Invoke-Fixture -Action 'plan'
if ($check.ExitCode -ne 0 -or $check.Output -cne 'PLAN: synthetic fixture membership B is active; no records changed.') {
    throw 'Inspecao pos-provisionamento falhou em memberships, papeis, estoque ou isolamento.'
}
Invoke-FixtureConcurrencyAndPreservationIntegrationTests
Write-Output 'PASS: normal app-role DML waited for fixture table locks and resumed only after Apply validation released them.'
Write-Output 'PASS: open cash blocked suspend/revoke; closed cash and synthetic sale were preserved when lifecycle was refused.'

foreach($transition in @(
    @{Action='suspend';Expected='suspended'},
    @{Action='activate';Expected='active'}
)){
    $changed=Invoke-Fixture -Action $transition.Action -Apply $true
    if ($changed.ExitCode -ne 0 -or $changed.Output -cne ($expectedPrefix+$transition.Expected+'.')) {
        throw ('Transicao de membership falhou: '+$transition.Action)
    }
    $observed=Invoke-Fixture -Action 'plan'
    if ($observed.ExitCode -ne 0 -or $observed.Output -cne ('PLAN: synthetic fixture membership B is '+$transition.Expected+'; no records changed.')) {
        throw ('Estado apos transicao divergiu: '+$transition.Action)
    }
}
Write-Output 'PASS: suspend -> activate manteve a Empresa A e restaurou o vinculo suspenso.'
