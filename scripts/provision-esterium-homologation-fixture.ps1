#requires -Version 5.1
<#
  Signed, local-only fixture tooling for the isolated Esterium homologation
  database. PLAN is read-only. Every mutation requires elevation, -Apply and
  an interactive confirmation. New account passwords travel only over stdin.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$DatabaseURLFile,
    [Parameter(Mandatory=$true)][string]$ProvisionerExe,
    [Parameter(Mandatory=$true)][string]$TrustedPublisherThumbprint,
    [Parameter(Mandatory=$true)][string]$ApprovedManifestSHA256,
    [ValidateSet('Plan','Provision','Suspend','Activate','Revoke')][string]$Mode='Plan',
    [switch]$Apply
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'A ferramenta oficial de homologacao exige Windows.' }
if ($TrustedPublisherThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$' -or
    $ApprovedManifestSHA256 -cnotmatch '^[A-Fa-f0-9]{64}$') { throw 'Aprovacao criptografica invalida.' }
$scriptSignature=Get-AuthenticodeSignature -LiteralPath $PSCommandPath
if ($scriptSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
    $null -eq $scriptSignature.SignerCertificate -or
    $scriptSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
    throw 'O script de homologacao nao possui assinatura do editor aprovado.'
}
$tools=[IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\')
$installTools=[IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'EsteriumERP\tools')).TrimEnd('\')
if (-not [string]::Equals($tools,$installTools,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Execute a ferramenta instalada no pacote verificado.'
}
$expectedExe=[IO.Path]::GetFullPath((Join-Path $tools 'esterium-provision-homologation.exe'))
if (-not [string]::Equals([IO.Path]::GetFullPath($ProvisionerExe),$expectedExe,[StringComparison]::OrdinalIgnoreCase) -or
    -not (Test-Path -LiteralPath $expectedExe -PathType Leaf)) {
    throw 'O CLI deve pertencer ao pacote instalado.'
}
$exeSignature=Get-AuthenticodeSignature -LiteralPath $expectedExe
if ($exeSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
    $null -eq $exeSignature.SignerCertificate -or
    $exeSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
    throw 'O CLI de homologacao nao possui assinatura do editor aprovado.'
}
$bundle=[IO.Path]::GetFullPath((Join-Path $tools '..'))
$manifest=Join-Path $bundle 'bundle-manifest.json'
if (-not (Test-Path -LiteralPath $manifest -PathType Leaf) -or
    (Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash.ToUpperInvariant() -cne $ApprovedManifestSHA256.ToUpperInvariant()) {
    throw 'O manifesto instalado nao corresponde ao hash aprovado.'
}
$releaseCheck=Join-Path $tools 'check-esterium-signed-release.ps1'
& $releaseCheck -BundleDir $bundle -ExpectedManifestSHA256 $ApprovedManifestSHA256 -ExpectedPublisherThumbprint $TrustedPublisherThumbprint
$dbFile=[IO.Path]::GetFullPath($DatabaseURLFile)
$expectedDb=[IO.Path]::GetFullPath((Join-Path $env:ProgramData 'Esterium\PostgresApplication\database-url.secret'))
if (-not [IO.Path]::IsPathRooted($DatabaseURLFile) -or $DatabaseURLFile.StartsWith('\\') -or
    -not [string]::Equals($dbFile,$expectedDb,[StringComparison]::OrdinalIgnoreCase) -or
    -not (Test-Path -LiteralPath $dbFile -PathType Leaf)) {
    throw 'Arquivo de conexao PostgreSQL protegido ausente ou fora do local aprovado.'
}
$cursor=$dbFile
while ($cursor) {
    $item=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw 'Arquivo ou diretorio PostgreSQL usa link/junction proibido.' }
    $parent=Split-Path -Parent $cursor
    if ($parent -eq $cursor) { break }
    $cursor=$parent
}
$localServiceRead=$false
foreach ($ace in (Get-Acl -LiteralPath $dbFile).Access) {
    if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow -or
        ($ace.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) -eq 0) { continue }
    try { $sid=$ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value }
    catch { throw 'ACL do arquivo PostgreSQL contem identidade nao reconhecida.' }
    if ($sid -notin @('S-1-5-18','S-1-5-32-544','S-1-5-19')) { throw 'ACL PostgreSQL permite leitor nao aprovado.' }
    if ($sid -eq 'S-1-5-19') { $localServiceRead=$true }
}
if (-not $localServiceRead) { throw 'A conta LocalService precisa de leitura PostgreSQL.' }
$activationReceiptPath=[IO.Path]::GetFullPath((Join-Path $env:ProgramData 'Esterium\Installation\installation-ready.json'))
if (-not (Test-Path -LiteralPath $activationReceiptPath -PathType Leaf)) {
    throw 'Recibo de instalacao local nao encontrado.'
}
$activationCursor=$activationReceiptPath
while($activationCursor){
    $receiptItem=Get-Item -LiteralPath $activationCursor -Force -ErrorAction Stop
    if(($receiptItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){throw 'Recibo de instalacao usa link/junction proibido.'}
    $activationParent=Split-Path -Parent $activationCursor
    if($activationParent -eq $activationCursor){break}
    $activationCursor=$activationParent
}
$receiptAcl=Get-Acl -LiteralPath $activationReceiptPath
$receiptOwner=$receiptAcl.Owner
try{$receiptOwnerSid=([Security.Principal.NTAccount]::new($receiptOwner)).Translate([Security.Principal.SecurityIdentifier]).Value}
catch{throw 'Proprietario do recibo de instalacao nao reconhecido.'}
if($receiptOwnerSid -notin @('S-1-5-18','S-1-5-32-544')){throw 'Proprietario do recibo de instalacao nao aprovado.'}
foreach($ace in $receiptAcl.Access){
    if($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow){continue}
    try{$receiptAceSid=$ace.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value}
    catch{throw 'ACL do recibo de instalacao contem identidade nao reconhecida.'}
    if($receiptAceSid -notin @('S-1-5-18','S-1-5-32-544')){throw 'ACL do recibo de instalacao permite leitor nao aprovado.'}
}
$activationReceipt=Get-Content -LiteralPath $activationReceiptPath -Raw | ConvertFrom-Json
$expectedReceiptKeys=@('allowedOrigin','automaticStartupApproved','backupRestoreApproved','checkedUtc',
    'erpService','firewallRule','fiscalEmissionApproved','garnetService','httpsPort','kind','listenAddress',
    'postgresService','releaseManifestSHA256','schemaVersion','shortcut','trustedRemoteAddress') | Sort-Object
$actualReceiptKeys=@($activationReceipt.PSObject.Properties.Name | Sort-Object)
$receiptKeyDiff=@(Compare-Object $expectedReceiptKeys $actualReceiptKeys)
if($receiptKeyDiff.Count -ne 0 -or $activationReceipt.kind -cne 'ESTERIUM_LOCAL_INSTALL_ACTIVATION' -or
   [int]$activationReceipt.schemaVersion -ne 1 -or
   [string]$activationReceipt.releaseManifestSHA256 -cne $ApprovedManifestSHA256.ToUpperInvariant() -or
   [string]$activationReceipt.erpService -cne 'EsteriumERP' -or
   $activationReceipt.automaticStartupApproved -ne $true -or
   $activationReceipt.backupRestoreApproved -ne $false -or
   $activationReceipt.fiscalEmissionApproved -ne $false -or
   [string]::IsNullOrWhiteSpace([string]$activationReceipt.postgresService) -or
   [string]::IsNullOrWhiteSpace([string]$activationReceipt.garnetService)) {
    throw 'Recibo protegido nao comprova instalacao assinada e modo sintetico nao fiscal.'
}
$liveDependencyCheck=Join-Path $tools 'check-esterium-installed-dependencies.ps1'
& $liveDependencyCheck -ApprovedManifestSHA256 $ApprovedManifestSHA256 -TrustedPublisherThumbprint $TrustedPublisherThumbprint | Out-Null
$principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Execute a ferramenta elevada para ler a configuracao protegida.'
}
if ($Mode -eq 'Plan' -and $Apply) { throw 'PLAN nao aceita -Apply.' }
$action=@{Plan='plan';Provision='provision';Suspend='suspend';Activate='activate';Revoke='revoke'}[$Mode]
$childEnv=@{APP_ENV='homologation';ESTERIUM_HOMOLOGATION_FIXTURES='1'}

function Invoke-FixtureCli([string]$SelectedAction,[bool]$Confirmed,[byte[]]$InputBytes=$null) {
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName=$expectedExe
    $info.Arguments='--database-url-file "'+$dbFile.Replace('"','')+'" --action '+$SelectedAction
    if ($Confirmed) { $info.Arguments+=' --apply --confirm "I CONFIRM HOMOLOGATION FIXTURE"' }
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
    foreach($key in $childEnv.Keys){$info.EnvironmentVariables[$key]=$childEnv[$key]}
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    $previousInputEncoding=[Console]::InputEncoding
    try { [Console]::InputEncoding=$utf8; $process=[Diagnostics.Process]::Start($info) }
    finally { [Console]::InputEncoding=$previousInputEncoding }
    if ($null -eq $process) { throw 'CLI de homologacao indisponivel.' }
    $stdout=$process.StandardOutput.ReadToEndAsync()
    $stderr=$process.StandardError.ReadToEndAsync()
    try {
        if ($null -ne $InputBytes -and $InputBytes.Length -gt 0) {
            $pipe=$process.StandardInput.BaseStream
            $pipe.Write($InputBytes,0,$InputBytes.Length)
            $pipe.Flush()
        }
        $process.StandardInput.Close()
        if (-not $process.WaitForExit(45000)) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            throw 'CLI excedeu o limite; preserve o banco e inspecione antes de repetir.'
        }
        return [pscustomobject]@{
            ExitCode=$process.ExitCode
            Output=$stdout.GetAwaiter().GetResult().Trim()
            Error=$stderr.GetAwaiter().GetResult().Trim()
        }
    } finally { $process.Dispose() }
}

function Read-TestPasswords {
    $secrets=@()
    $bytes=$null
    try {
        foreach($label in @('usuario compartilhado','usuario exclusivo da Empresa A')){
            $value=Read-Host ('Senha do '+$label) -AsSecureString
            $confirm=Read-Host ('Confirme a senha do '+$label) -AsSecureString
            $a=[IntPtr]::Zero
            $b=[IntPtr]::Zero
            try {
                $a=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($value)
                $b=[Runtime.InteropServices.Marshal]::SecureStringToBSTR($confirm)
                $plain=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($a)
                $again=[Runtime.InteropServices.Marshal]::PtrToStringBSTR($b)
                if (-not [string]::Equals($plain,$again,[StringComparison]::Ordinal) -or
                    $plain.Length -lt 12 -or [Text.Encoding]::UTF8.GetByteCount($plain) -gt 72 -or
                    [string]::IsNullOrWhiteSpace($plain) -or $plain.Contains([string][char]10) -or
                    $plain.Contains([string][char]13) -or $plain.Contains([string][char]0)) {
                    throw 'Senha invalida ou confirmacao divergente.'
                }
                $secrets+=,$plain
            } finally {
                if($a -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($a)}
                if($b -ne [IntPtr]::Zero){[Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)}
                $value.Dispose();$confirm.Dispose()
            }
        }
        if ([string]::Equals($secrets[0],$secrets[1],[StringComparison]::Ordinal)) { throw 'Use senhas diferentes para as contas sintéticas.' }
        $encoding=[Text.UTF8Encoding]::new($false,$true)
        $bytes=$encoding.GetBytes($secrets[0]+[string][char]10+$secrets[1]+[string][char]10)
        $result=$bytes
        $bytes=$null
        return $result
    } finally {
        if($null -ne $bytes -and $bytes.Length -gt 0){[Array]::Clear($bytes,0,$bytes.Length)}
        $secrets=@()
    }
}

$confirmMutation=$false
if ($Mode -ne 'Plan') {
    if (-not $Apply) { throw 'Toda alteracao exige -Apply e confirmacao interativa.' }
    $phrase=Read-Host "Digite 'I CONFIRM HOMOLOGATION FIXTURE' para confirmar"
    if ($phrase -cne 'I CONFIRM HOMOLOGATION FIXTURE') { throw 'Confirmacao nao corresponde; nenhuma alteracao executada.' }
    $confirmMutation=$true
}

$plan=Invoke-FixtureCli -SelectedAction 'plan' -Confirmed $false
if ($plan.ExitCode -ne 0 -or $plan.Error) { throw 'Preflight somente leitura da base de homologacao falhou.' }
$inputBytes=$null
try {
    if ($Mode -eq 'Provision' -and $plan.Output -match 'two-company synthetic fixture is ready') {
        if (-not $confirmMutation) { throw 'Provisionamento exige -Apply.' }
        $inputBytes=Read-TestPasswords
    }
    $result=Invoke-FixtureCli -SelectedAction $action -Confirmed $confirmMutation -InputBytes $inputBytes
    if ($result.ExitCode -ne 0) {
        if ($result.Error -match '^FAIL: [A-Za-z0-9 ;.,-]+$') { throw $result.Error }
        throw 'A ferramenta recusou a operacao; preserve a base e consulte o recibo sanitizado.'
    }
    Write-Output $result.Output
} finally {
    if($null -ne $inputBytes -and $inputBytes.Length -gt 0){[Array]::Clear($inputBytes,0,$inputBytes.Length)}
}
