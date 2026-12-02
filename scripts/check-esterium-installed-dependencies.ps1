#requires -Version 5.1
<#
  Signed, read-only live dependency check for an already running installation.
  It never starts/stops services or prints configuration. The bundled Go
  preflight writes only uniquely named synthetic Redis keys with short TTLs.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$ApprovedManifestSHA256,
    [Parameter(Mandatory=$true)][string]$TrustedPublisherThumbprint
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'The installed dependency check requires Windows.' }
if ($ApprovedManifestSHA256 -cnotmatch '^[A-Fa-f0-9]{64}$' -or
    $TrustedPublisherThumbprint -cnotmatch '^[A-Fa-f0-9]{40}$') {
    throw 'Independent manifest or publisher approval is invalid.'
}
$scriptSignature=Get-AuthenticodeSignature -LiteralPath $PSCommandPath
if ($scriptSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
    $null -eq $scriptSignature.SignerCertificate -or
    $scriptSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
    throw 'The installed dependency-check entrypoint is not signed by the approved publisher.'
}
$installDir=[IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'EsteriumERP')).TrimEnd('\')
$toolsDir=[IO.Path]::GetFullPath((Join-Path $installDir 'tools')).TrimEnd('\')
$serverExe=[IO.Path]::GetFullPath((Join-Path $installDir 'esterium-server.exe'))
$manifest=Join-Path $installDir 'bundle-manifest.json'
if ((Get-FileHash -LiteralPath $manifest -Algorithm SHA256).Hash.ToUpperInvariant() -cne $ApprovedManifestSHA256.ToUpperInvariant()) {
    throw 'The installed manifest does not match independent approval.'
}
$releaseCheck=Join-Path $toolsDir 'check-esterium-signed-release.ps1'
& $releaseCheck -BundleDir $installDir -ExpectedManifestSHA256 $ApprovedManifestSHA256 `
    -ExpectedPublisherThumbprint $TrustedPublisherThumbprint | Out-Null
$binarySignature=Get-AuthenticodeSignature -LiteralPath $serverExe
if ($binarySignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
    $null -eq $binarySignature.SignerCertificate -or
    $binarySignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()) {
    throw 'The installed ERP service binary is not signed by the approved publisher.'
}

$service=@(Get-CimInstance -ClassName Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop)
if ($service.Count -ne 1 -or $service[0].State -ne 'Running' -or
    $service[0].StartName -cne 'NT AUTHORITY\LocalService' -or
    -not [string]::Equals([string]$service[0].PathName,('"'+$serverExe+'"'),[StringComparison]::OrdinalIgnoreCase)) {
    throw 'The installed ERP service must already be running from the approved bundle as LocalService.'
}
$servicePid=[int]$service[0].ProcessId
if ($servicePid -le 0) { throw 'The running ERP service process could not be identified.' }

$serviceKey='HKLM:\SYSTEM\CurrentControlSet\Services\EsteriumERP'
$serviceConfig=Get-ItemProperty -LiteralPath $serviceKey -Name Environment -ErrorAction Stop
$registryEnvironment=@($serviceConfig.Environment | ForEach-Object { [string]$_ })
$allowedNames=@(
    'APP_ENV','FISCAL_PROVIDER','NFCE_SEFAZ_PRODUCTION_ENABLED','NFCE_SEFAZ_HOMOLOGATION_ENABLED',
    'HTTP_ADDR','CORS_ALLOWED_ORIGINS','APP_PUBLIC_URL','ESTERIUM_WEB_DIR','ESTERIUM_MIGRATIONS_DIR',
    'DATABASE_URL_FILE','REDIS_URL_FILE','JWT_SECRET_FILE','METRICS_BEARER_TOKEN_FILE','REDIS_CA_CERT_FILE',
    'ESTERIUM_TLS_KEY_FILE','ESTERIUM_TLS_CERT_FILE'
)
$environment=@{}
foreach($entry in $registryEnvironment){
    $text=[string]$entry
    $separator=$text.IndexOf('=')
    if($separator -le 0){throw 'The protected service environment is malformed.'}
    $name=$text.Substring(0,$separator)
    if($environment.ContainsKey($name)){throw 'The protected service environment has duplicate entries.'}
    if($name -notin $allowedNames){continue}
    $value=$text.Substring($separator+1)
    if($value.Contains([string][char]0) -or $value.Contains([string][char]10) -or $value.Contains([string][char]13)){
        throw 'The protected service environment contains an invalid value.'
    }
    $environment[$name]=$value
}
foreach($name in @('APP_ENV','HTTP_ADDR','ESTERIUM_WEB_DIR','ESTERIUM_MIGRATIONS_DIR','DATABASE_URL_FILE','REDIS_URL_FILE','JWT_SECRET_FILE','METRICS_BEARER_TOKEN_FILE','REDIS_CA_CERT_FILE')){
    if(-not $environment.ContainsKey($name) -or [string]::IsNullOrWhiteSpace([string]$environment[$name])){
        throw ('The protected service environment is missing required dependency-check setting: '+$name+'.')
    }
}
if($environment['APP_ENV'] -cne 'prod' -or $environment['FISCAL_PROVIDER'] -cne 'disabled' -or
    $environment['NFCE_SEFAZ_PRODUCTION_ENABLED'] -cne 'false' -or $environment['NFCE_SEFAZ_HOMOLOGATION_ENABLED'] -cne 'false'){
    throw 'The installed service must retain its non-fiscal production configuration.'
}
$programDataRoot=[IO.Path]::GetFullPath((Join-Path $env:ProgramData 'Esterium')).TrimEnd('\')+'\'
foreach($name in @('DATABASE_URL_FILE','REDIS_URL_FILE','JWT_SECRET_FILE','METRICS_BEARER_TOKEN_FILE','REDIS_CA_CERT_FILE','ESTERIUM_TLS_KEY_FILE','ESTERIUM_TLS_CERT_FILE')){
    if(-not $environment.ContainsKey($name)){continue}
    $value=[string]$environment[$name]
    if(-not [IO.Path]::IsPathRooted($value) -or $value.StartsWith('\\')){throw 'A protected service file path is not a local absolute path.'}
    $path=[IO.Path]::GetFullPath($value)
    if(-not $path.StartsWith($programDataRoot,[StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $path -PathType Leaf)){
        throw 'A protected service file is missing or outside the approved ProgramData tree.'
    }
    $file=Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if(($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){throw 'A protected service file is a reparse point.'}
    $environment[$name]=$path
}
foreach($name in @('ESTERIUM_WEB_DIR','ESTERIUM_MIGRATIONS_DIR')){
    $path=[IO.Path]::GetFullPath([string]$environment[$name])
    if(-not $path.StartsWith($installDir+'\',[StringComparison]::OrdinalIgnoreCase) -or
        -not (Test-Path -LiteralPath $path -PathType Container)){
        throw 'An installed bundle directory is missing or outside Program Files.'
    }
    $environment[$name]=$path
}

$info=[Diagnostics.ProcessStartInfo]::new()
$info.FileName=$serverExe
$info.Arguments='--check-dependencies'
$info.WorkingDirectory=$installDir
$info.UseShellExecute=$false
$info.CreateNoWindow=$true
$info.RedirectStandardOutput=$true
$info.RedirectStandardError=$true
# Do not inherit arbitrary administrator-shell values or their secrets.
$info.EnvironmentVariables.Clear()
$systemDirectory=[Environment]::SystemDirectory
if([string]::IsNullOrWhiteSpace($systemDirectory) -or -not [IO.Path]::IsPathRooted($systemDirectory) -or
    -not (Test-Path -LiteralPath $systemDirectory -PathType Container)){
    throw 'Windows system directory is unavailable.'
}
$systemDirectory=[IO.Path]::GetFullPath($systemDirectory)
$systemRoot=[IO.Path]::GetDirectoryName($systemDirectory)
if([string]::IsNullOrWhiteSpace($systemRoot)){throw 'Windows system root is unavailable.'}
$info.EnvironmentVariables['SystemRoot']=$systemRoot
$info.EnvironmentVariables['WINDIR']=$systemRoot
$info.EnvironmentVariables['PATH']=$systemDirectory+';'+$systemRoot
$info.EnvironmentVariables['TEMP']=[IO.Path]::GetTempPath()
$info.EnvironmentVariables['TMP']=[IO.Path]::GetTempPath()
foreach($name in $environment.Keys){$info.EnvironmentVariables[$name]=[string]$environment[$name]}
$process=[Diagnostics.Process]::Start($info)
if($null -eq $process){throw 'The installed dependency check could not be started.'}
try{
    $stdout=$process.StandardOutput.ReadToEndAsync()
    $stderr=$process.StandardError.ReadToEndAsync()
    if(-not $process.WaitForExit(30000)){
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        throw 'The dependency check timed out; no service state was changed.'
    }
    $output=$stdout.GetAwaiter().GetResult()
    $errorOutput=$stderr.GetAwaiter().GetResult()
    if($process.ExitCode -ne 0 -or $errorOutput -or
        $output -notmatch 'PostgreSQL schema and Redis atomic security checks passed; server not started'){
        throw 'The live dependency check failed; details were suppressed to protect configuration and credentials.'
    }
}finally{$process.Dispose()}
$after=@(Get-CimInstance -ClassName Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop)
if($after.Count -ne 1 -or $after[0].State -ne 'Running' -or [int]$after[0].ProcessId -ne $servicePid){
    throw 'The application service state changed during the diagnostic.'
}
Write-Output 'PASS: signed live dependency diagnostic verified PostgreSQL TLS/schema and Garnet TLS/auth/session primitives; service state unchanged.'
Write-Output 'LIMIT: the probe used short-lived synthetic Garnet keys; PostgreSQL HBA/SCRAM rules and Garnet AOF recovery are covered by separate hosted gates.'
