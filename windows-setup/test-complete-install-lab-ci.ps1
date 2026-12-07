#requires -Version 7.2
[CmdletBinding()]
param([switch]$PostgresBinaryZip)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:ESTERIUM_FULL_INSTALL_DISPOSABLE_CI -ne '1' -or [string]::IsNullOrWhiteSpace($env:GITHUB_WORKSPACE) -or [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
    throw 'Complete installation is allowed only on the explicitly enabled disposable GitHub Windows runner.'
}
$guiLauncherSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'EsteriumSetup.cs') -Raw
if ($guiLauncherSource -match '"-NoProfile"\s*,\s*"-NonInteractive"' -or
    $guiLauncherSource -notmatch 'if\s*\(!apply\)\s*list\.Insert\(2,\s*"-NonInteractive"\);') {
    throw 'GUI Apply must stay interactive for the first-admin prompts; only read-only plans may use -NonInteractive.'
}
Write-Output 'PASS: read-only GUI plans stay noninteractive and Apply permits first-admin prompts.'
if ($guiLauncherSource -notmatch 'if\s*\(!apply\s*&&\s*!Program\.PreviewBuild\)\s*list\.Add\("-VerifyApprovedRelease"\);' -or
    $guiLauncherSource -notmatch 'if\s*\(invoke\s*&&\s*!Program\.PreviewBuild\)\s*\{\s*phase\s*=\s*"autenticação do instalador";') {
    throw 'Signed GUI PLAN must authenticate the launcher and invoke the strict release gate; unsigned preview stays structural.'
}
Write-Output 'PASS: GUI signed PLAN is bound to launcher authentication and strict release verification.'
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'The disposable Windows installation lab requires its hosted-runner administrator.' }
$repo = [IO.Path]::GetFullPath($env:GITHUB_WORKSPACE)
$sourceCommit = git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $sourceCommit -cnotmatch '^[a-f0-9]{40}$' -or
    $sourceCommit -cne $env:ESTERIUM_VM_LAB_SOURCE_SHA) {
    throw 'VM-LAB checkout does not match the requested source SHA.'
}
$tempRoot = [IO.Path]::GetFullPath((Join-Path $env:RUNNER_TEMP ('esterium-complete-install-' + [Guid]::NewGuid().ToString('N'))))
$bundle = Join-Path $tempRoot 'bundle'
$vendor = Join-Path $tempRoot 'vendor'
$evidence = Join-Path $env:RUNNER_TEMP 'esterium-full-install-evidence'
$labHost = 'esterium-ci.home.arpa'
$httpsPort = 0
$postgresPort = 0
$garnetPort = 0
$privateAddress = ''
$hostFile = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$hostOriginalLength = -1L
$hostAppendBytes = $null
$signer = $null
$pkiProcess=$null
$pkiTrustThumb=''
$httpsCertificate = $null
$signerThumbprint = ''
$httpsThumbprint = ''
$global:LabAdminEmail = 'ci-admin@esterium.invalid'
$global:LabAdminPassword = 'CIonly-' + [Guid]::NewGuid().ToString('N')
# The signed fixture accepts this exact synthetic base identity. Its valid CNPJ
# lets the normal first-admin bootstrap run without weakening its validation.
$global:LabPromptValues = @{
    'Razao social da empresa' = 'Esterium Homologation Synthetic Company [SYNTHETIC-2CO-BASE-01]'
    'Nome fantasia (opcional)' = 'Esterium Homologation Synthetic Company [SYNTHETIC-2CO-BASE-01]'
    'CNPJ (14 digitos)' = '00000000000272'
    'Nome do administrador' = 'Pessoa Administradora CI'
    'E-mail do administrador' = $global:LabAdminEmail
    'Crie uma senha forte (12 a 72 bytes UTF-8)' = $global:LabAdminPassword
    'Confirme a senha' = $global:LabAdminPassword
}
function global:Read-Host {
    param([string]$Prompt, [switch]$AsSecureString)
    if (-not $global:LabPromptValues.ContainsKey($Prompt)) { throw 'The installer requested an unexpected first-administrator prompt.' }
    $value = [string]$global:LabPromptValues[$Prompt]
    if ($AsSecureString) { return (ConvertTo-SecureString -String $value -AsPlainText -Force) }
    return $value
}
function Get-FreeTcpPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Any, 0)
    try { $listener.Start(); return ([Net.IPEndPoint]$listener.LocalEndpoint).Port }
    finally { $listener.Stop() }
}
function Get-PrivateIPv4Address {
    $addresses = @(Get-NetIPAddress -AddressFamily IPv4 -Type Unicast -ErrorAction Stop | Where-Object {
        $_.AddressState -eq 'Preferred' -and -not $_.SkipAsSource -and
        ($_.IPAddress.StartsWith('10.') -or $_.IPAddress -match '^172\.(1[6-9]|2[0-9]|3[01])\.' -or $_.IPAddress -match '^192\.168\.')
    } | Sort-Object InterfaceIndex)
    if ($addresses.Count -eq 0) { throw 'The hosted Windows runner has no RFC1918 IPv4 address for a scoped LAN fixture.' }
    return [string]$addresses[0].IPAddress
}
function Invoke-PinnedDownload([string]$Uri, [string]$Path, [string]$ExpectedSHA256) {
    & curl.exe '-fLsS' '--retry' '2' '--connect-timeout' '25' '--max-time' '420' '-o' $Path $Uri
    if ($LASTEXITCODE -ne 0) { throw 'Pinned vendor download failed on the disposable runner.' }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -cne $ExpectedSHA256.ToUpperInvariant()) { throw 'A downloaded vendor file differs from its independently pinned SHA-256.' }
}
function ConvertTo-Pem([string]$Label, [byte[]]$Bytes) {
    $encoded = [Convert]::ToBase64String($Bytes)
    $lines = [Collections.Generic.List[string]]::new()
    for ($offset = 0; $offset -lt $encoded.Length; $offset += 64) {
        $length = [Math]::Min(64, $encoded.Length - $offset)
        $lines.Add($encoded.Substring($offset, $length))
    }
    $newline = [Environment]::NewLine
    return ('-----BEGIN {0}-----{1}{2}{1}-----END {0}-----{1}' -f $Label, $newline, ($lines -join $newline))
}
function Get-SafeStartupEvent([string[]]$Values) {
    # Only the exact vocabulary emitted by startup_diagnostic_sink.go.
    $pattern='^Esterium startup failure: code=31 stage=redis-security substage=(backend|refresh-persistence|refresh-user-isolation|refresh-atomic-consume|rate-limit-atomic|session-family-create|session-family-scope|session-family-transition|session-family-revoke|unclassified) reason=(missing|invariant|backend-error|deadline|canceled|certificate-validation|redis-response|tls-protocol|transport-transient|unclassified)$'
    foreach ($value in $Values) {
        if ($value -cmatch $pattern -or $value -cmatch '^Esterium Redis startup pool observation: elapsed_ms=[0-9]{1,13} allowed=[0-4] failures=[0-4] completed_waits=[0-9]{1,10} wait_ms=[0-9]{1,13} pool_timeouts=[0-9]{1,10} misses=[0-9]{1,10} unusable=[0-9]{1,10} stale=[0-9]{1,10}$') { $value }
    }
}
function Write-InstallStartupFailureEvidence([DateTime]$Since,[string]$EvidenceDir) {
    $lines=[Collections.Generic.List[string]]::new()
    $lines.Add('First-install failure diagnostic (sanitized; no retries).')
    try {
        foreach($serviceName in @('EsteriumERP','EsteriumPostgreSQL16','EsteriumGarnet')) {
            $svc=Get-CimInstance Win32_Service -Filter ("Name='"+$serviceName+"'") -ErrorAction Stop
            if ($null -eq $svc) { $lines.Add($serviceName+' not registered'); continue }
            $state=if($svc.State -in @('Stopped','Start Pending','Stop Pending','Running','Continue Pending','Pause Pending','Paused')){$svc.State}else{'Unknown'}
            $lines.Add(('{0}: state={1} win32={2} specific={3}' -f $serviceName,$state,[uint32]$svc.ExitCode,[uint32]$svc.ServiceSpecificExitCode))
        }
    } catch { $lines.Add('Service status diagnostic unavailable.') }
    try {
        $events=@(Get-WinEvent -FilterHashtable @{LogName='Application';ProviderName='EsteriumERPStartup';Id=1;StartTime=$Since} -MaxEvents 32 -ErrorAction SilentlyContinue)
        $accepted=0
        foreach($event in $events) {
            $xml=[xml]$event.ToXml()
            $values=@($xml.Event.EventData.Data | ForEach-Object { if($_ -is [string]){$_}else{$_.InnerText} })
            foreach($safe in @(Get-SafeStartupEvent $values)) {
                $lines.Add($safe); $accepted++
            }
        }
        $lines.Add('Accepted application startup events='+$accepted)
    } catch { $lines.Add('Application event diagnostic unavailable.') }
    try {
        $events=@(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Service Control Manager';Id=7000,7001,7009,7011,7023,7024,7031,7034;StartTime=$Since} -MaxEvents 128 -ErrorAction SilentlyContinue)
        foreach($event in $events) {
            $xml=[xml]$event.ToXml()
            $values=@($xml.Event.EventData.Data | ForEach-Object { if($_ -is [string]){$_}else{$_.InnerText} })
            if (@($values | Where-Object {$_ -in @('Esterium ERP','EsteriumERP','EsteriumGarnet','EsteriumPostgreSQL16')}).Count -eq 0) { continue }
            $codes=@($values | Where-Object {$_ -match '^(?:%%)?[0-9]{1,10}$'})
            $lines.Add(('SCM event {0}; codes={1}' -f [int]$event.Id,($codes -join ',')))
        }
    } catch { $lines.Add('SCM event diagnostic unavailable.') }
    [IO.Directory]::CreateDirectory($EvidenceDir)|Out-Null
    [IO.File]::WriteAllLines((Join-Path $EvidenceDir 'first-install-startup-diagnostic.txt'),$lines.ToArray())
    foreach($line in $lines){Write-Output ('CI startup diagnostic: '+$line)}
}
function Wait-ERPReady([int]$Port, [int]$TimeoutSeconds) {
    $uri = 'https://{0}:{1}/health/ready' -f $labHost, $Port
    for ($attempt = 0; $attempt -lt $TimeoutSeconds; $attempt++) {
        $service = Get-Service -Name 'EsteriumERP' -ErrorAction SilentlyContinue
        if ($null -ne $service -and $service.Status -eq 'Running') {
            try { $response = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 5; if ($response.status -eq 'ready') { return } }
            catch {}
        }
        Start-Sleep -Seconds 1
    }
    $service = Get-CimInstance Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction SilentlyContinue
    throw ('ERP HTTPS readiness failed; SCM state={0}.' -f $service.State)
}
function Write-RateLimitDiagnostic([string]$Origin) {
    # Collect only bounded rate-limit metrics from this hosted fixture,
    # over normal trusted HTTPS. Never print the token, headers, raw
    # response, exception details or any other metric.
    try {
        $metricsPath=Join-Path $env:ProgramData 'Esterium\Secrets\metrics.secret'
        $metricsToken=[IO.File]::ReadAllText($metricsPath).Trim()
        $handler=[Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect=$false
        $client=[Net.Http.HttpClient]::new($handler)
        try {
            $client.Timeout=[TimeSpan]::FromSeconds(8)
            $client.DefaultRequestHeaders.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$metricsToken)
            $response=$client.GetAsync($origin.TrimEnd('/')+'/metrics').GetAwaiter().GetResult()
            try {
                if([int]$response.StatusCode -ne 200){throw 'Metrics request not successful.'}
                $body=$response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
                $safePattern='^sistemaemgo_security_rate_limit_backend_failures_total\{policy="(?:auth_login|auth_login_identifier|auth_login_ip_identifier|auth_refresh|auth_logout|sales_create|product_import|fiscal|startup_contract|other)",reason="(?:deadline|canceled|unavailable|backend-error)"\} [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$'
                $durationPattern='^sistemaemgo_security_rate_limit_backend_duration_seconds_(?:bucket\{le="(?:0\.005|0\.025|0\.05|0\.1|0\.15|0\.2|0\.5|1|\+Inf)",|(?:count|sum)\{)outcome="(?:ok|deadline|canceled|unavailable|backend-error)",policy="(?:auth_login|auth_login_identifier|auth_login_ip_identifier|auth_refresh|auth_logout|sales_create|product_import|fiscal|startup_contract|other)",pool="(?:available|busy)"\} [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$'
                $poolPattern='^sistemaemgo_security_rate_limit_failure_pool_observations_total\{policy="(?:auth_login|auth_login_identifier|auth_login_ip_identifier|auth_refresh|auth_logout|sales_create|product_import|fiscal|startup_contract|other)",reason="(?:deadline|canceled|unavailable|backend-error)",signal="(?:completed_wait|pool_timeout|miss|unusable|stale|none)"\} [0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$'
                $lines=@($body -split '\r?\n' | Where-Object {$_ -cmatch $safePattern -or $_ -cmatch $durationPattern -or $_ -cmatch $poolPattern})
                if($lines.Count){
                    $lines | ForEach-Object { Write-Output ('RATE-LIMIT-DIAGNOSTIC: '+$_) }
                }else{Write-Output 'RATE-LIMIT-DIAGNOSTIC: no matching counter samples.'}
            }finally{$response.Dispose()}
        }finally{$client.Dispose();$metricsToken=$null}
    }catch{Write-Warning 'Rate-limit metrics diagnostic unavailable; acceptance result unchanged.'}
}
function Wait-ExpiredFixtureQuiescent([DateTime]$Since) {
    # SCM's installed recovery policy includes restart after 5s and 30s.
    # Allow the real actions to drain; do not disable recovery or fake exit codes.
    # Observe SCM event records as well as status so short restarts between
    # status samples reset the quiet interval. Hosted synthetic lab only.
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $quietSince=-1L
    $lastRecord=-1L
    $changes=0
    while($clock.Elapsed.TotalSeconds -lt 150){
        $lastRelevant=0L
        try {
            $events=@(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Service Control Manager';Id=7024,7031,7034,7036;StartTime=$Since} -ErrorAction Stop)
        } catch {
            if($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*'){throw 'SCM event query failed during disposable expiry fixture.'}
            $events=@()
        }
        foreach($event in $events){
            $xml=[xml]$event.ToXml()
            $values=@($xml.Event.EventData.Data | ForEach-Object {if($_ -is [string]){$_}else{$_.InnerText}})
            if(@($values | Where-Object {$_ -in @('Esterium ERP','EsteriumERP')}).Count){
                $lastRelevant=[Math]::Max($lastRelevant,[long]$event.RecordId)
            }
        }
        $svc=Get-CimInstance Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop
        $stopped=($svc.State -ceq 'Stopped' -and $svc.ProcessId -eq 0 -and $svc.ExitCode -eq 1066 -and $svc.ServiceSpecificExitCode -eq 11)
        if($lastRelevant -ne $lastRecord){
            $lastRecord=$lastRelevant
            $changes++
            $quietSince=-1L
        }
        if(!$stopped){$quietSince=-1L}
        elseif($quietSince -lt 0){$quietSince=$clock.ElapsedMilliseconds}
        elseif($clock.ElapsedMilliseconds-$quietSince -ge 35000){
            Write-Output ('PASS: real expired SCM baseline quiet for 35s; observed event changes={0}; win32=1066; specific=11; pid=0.' -f $changes)
            return
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'Disposable expired service did not reach a quiescent stopped TLS-failure baseline within 150 seconds.'
}
function Assert-AdminLogin([string]$Origin) {
    $body = @{ email = $global:LabAdminEmail; password = $global:LabAdminPassword } | ConvertTo-Json -Compress
    # Only the hosted lab repeats logins after successive maintenance phases.
    # Preserve all actual security limits. On an explicit 429 rate_limit,
    # honor Retry-After or the documented 60s identifier/IP window once.
    # No retry on bad credentials, TLS, dependency outage or other errors.
    for ($attempt=0; $attempt -lt 2; $attempt++) {
        $headers=$null
        $status=0
        try {
            $response = Invoke-RestMethod -Uri ($Origin + '/api/v1/auth/login') -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 15 -SkipHttpErrorCheck -StatusCodeVariable status -ResponseHeadersVariable headers
        } catch {
            Write-RateLimitDiagnostic $Origin
            throw
        }
        if($status -eq 200){
            if ([string]::IsNullOrWhiteSpace([string]$response.token.access_token)) { throw 'Synthetic first administrator could not sign in to the installed HTTPS ERP.' }
            return
        }
        Write-RateLimitDiagnostic $Origin
        $code=''
        if($null -ne $response -and $null -ne $response.PSObject.Properties['code']){$code=[string]$response.code}
        if($status -ne 429 -or $code -cne 'rate_limit' -or $attempt -ne 0){
            throw ('Synthetic administrator login refused: HTTP {0}.' -f $status)
        }
        $waitSeconds=61
        if($null -ne $headers -and $headers.ContainsKey('Retry-After')){
            $raw=@($headers['Retry-After'])
            $seconds=0
            if($raw.Count -ne 1 -or ![int]::TryParse([string]$raw[0],[ref]$seconds) -or $seconds -lt 0 -or $seconds -gt 120){
                throw 'Unexpected login Retry-After; refusing unbounded retry.'
            }
            $waitSeconds=[Math]::Max(61,$seconds+1)
        }
        Write-Output ('CI: explicit login rate limit observed; respecting cooldown of {0}s before one retry.' -f $waitSeconds)
        Start-Sleep -Seconds $waitSeconds
    }
}
function Assert-FirewallRule([int]$Port, [string]$ExpectedRemoteAddress) {
    $rules = @(Get-NetFirewallRule -Name 'EsteriumERP-HTTPS' -ErrorAction Stop)
    if ($rules.Count -ne 1 -or $rules[0].Enabled -ne 'True' -or $rules[0].Action -ne 'Allow' -or $rules[0].Direction -ne 'Inbound' -or [string]$rules[0].Profile -notmatch 'Domain' -or [string]$rules[0].Profile -notmatch 'Private' -or [string]$rules[0].Profile -match 'Public') {
        throw 'The installer did not create exactly one enabled Domain/Private inbound HTTPS firewall rule.'
    }
    $portFilter = $rules[0] | Get-NetFirewallPortFilter
    $addressFilter = $rules[0] | Get-NetFirewallAddressFilter
    $applicationFilter = $rules[0] | Get-NetFirewallApplicationFilter
    $remote = @($addressFilter.RemoteAddress | ForEach-Object { [string]$_ })
    if ([string]$portFilter.Protocol -ne 'TCP' -or [string]$portFilter.LocalPort -ne [string]$Port -or $remote.Count -ne 1 -or
        -not ([string]::Equals($remote[0], $ExpectedRemoteAddress, [StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($remote[0], $privateAddress, [StringComparison]::OrdinalIgnoreCase)) -or
        -not [string]::Equals([string]$applicationFilter.Program, (Join-Path $env:ProgramFiles 'EsteriumERP\esterium-server.exe'), [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The HTTPS firewall rule does not match the app, port, or single-host synthetic CI scope.'
    }
}
function Assert-InstalledServices {
    $expected = @(
        @{ Name = 'EsteriumPostgreSQL16'; AccountPattern = '(?i)esterium_pgsvc$' },
        @{ Name = 'EsteriumGarnet'; AccountPattern = '(?i)NetworkService$' },
        @{ Name = 'EsteriumERP'; AccountPattern = '(?i)LocalService$' }
    )
    foreach ($entry in $expected) {
        $service = Get-CimInstance Win32_Service -Filter ("Name='{0}'" -f $entry.Name) -ErrorAction Stop
        if ($null -eq $service -or $service.State -ne 'Running' -or $service.StartMode -ne 'Auto' -or $service.StartName -notmatch $entry.AccountPattern) {
            throw ('Installed service identity, automatic startup, or state is wrong: {0}.' -f $entry.Name)
        }
    }
}
function Register-LabCertificateTrust([string]$Thumbprint, [switch]$CodePublisher) {
    $source = 'Cert:\LocalMachine\My\' + $Thumbprint
    $certificate = Get-Item -LiteralPath $source -ErrorAction Stop
    $trustFile = Join-Path $tempRoot ('trusted-' + $Thumbprint + '.cer')
    Export-Certificate -Cert $certificate -FilePath $trustFile -Force | Out-Null
    $stores = @('Cert:\LocalMachine\Root')
    if ($CodePublisher) { $stores += 'Cert:\LocalMachine\TrustedPublisher' }
    foreach ($store in $stores) {
        $destination = $store + '\' + $Thumbprint
        if (-not (Test-Path -LiteralPath $destination)) {
            Import-Certificate -FilePath $trustFile -CertStoreLocation $store -ErrorAction Stop | Out-Null
        }
        if (-not (Test-Path -LiteralPath $destination)) {
            throw 'The disposable certificate could not be added to the requested Windows trust store.'
        }
    }
}

[IO.Directory]::CreateDirectory($tempRoot) | Out-Null
[IO.Directory]::CreateDirectory($vendor) | Out-Null
[IO.Directory]::CreateDirectory($evidence) | Out-Null
try {
    $forbiddenServices = @(Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object { $_.Name -in @('EsteriumPostgreSQL16', 'EsteriumGarnet', 'EsteriumERP') })
    if ($forbiddenServices.Count -ne 0) { throw 'The disposable runner already has an Esterium service; refusing to overwrite it.' }
    if ((Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'EsteriumERP')) -or (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'PostgreSQL\16')) -or (Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'EsteriumGarnet')) -or (Test-Path -LiteralPath (Join-Path $env:ProgramData 'Esterium'))) {
        throw 'The disposable runner has pre-existing Esterium files; refusing to overwrite them.'
    }
    $privateAddress = Get-PrivateIPv4Address
    $ports = [Collections.Generic.List[int]]::new()
    while ($ports.Count -lt 3) {
        $candidate = Get-FreeTcpPort
        if ($candidate -ne 8080 -and -not $ports.Contains($candidate)) { $ports.Add($candidate) }
    }
    $postgresPort = $ports[0]
    $garnetPort = $ports[1]
    $httpsPort = $ports[2]
    $origin = 'https://{0}:{1}' -f $labHost, $httpsPort
    $remoteScope = $privateAddress + '/32'

    $hostOriginalLength = (Get-Item -LiteralPath $hostFile -ErrorAction Stop).Length
    $hostAppendBytes = [Text.UTF8Encoding]::new($false).GetBytes([Environment]::NewLine + $privateAddress + ' ' + $labHost + [Environment]::NewLine)
    $hostStream = [IO.File]::Open($hostFile, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try { $hostStream.Seek(0, [IO.SeekOrigin]::End) | Out-Null; $hostStream.Write($hostAppendBytes, 0, $hostAppendBytes.Length); $hostStream.Flush($true) }
    finally { $hostStream.Dispose() }

    $signer = New-SelfSignedCertificate -Type CodeSigningCert -Subject ('CN=Esterium Disposable CI Signer ' + [Guid]::NewGuid().ToString('N')) -CertStoreLocation 'Cert:\LocalMachine\My' -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy Exportable -NotAfter (Get-Date).AddDays(14)
    $signerThumbprint = $signer.Thumbprint.ToUpperInvariant()
    Register-LabCertificateTrust $signerThumbprint -CodePublisher
    $httpsCertificate = New-SelfSignedCertificate -Type SSLServerAuthentication -DnsName $labHost -FriendlyName 'Esterium disposable CI HTTPS only' -CertStoreLocation 'Cert:\LocalMachine\My' -KeyAlgorithm RSA -KeyLength 2048 -KeyExportPolicy Exportable -NotAfter (Get-Date).AddDays(14)
    $httpsThumbprint = $httpsCertificate.Thumbprint.ToUpperInvariant()
    Register-LabCertificateTrust $httpsThumbprint
    $httpsCertPath = Join-Path $tempRoot 'ci-https-cert.cer'
    Export-Certificate -Cert $httpsCertificate -FilePath $httpsCertPath -Force | Out-Null
    $httpsCertPem = Join-Path $tempRoot 'ci-https-chain.pem'
    $httpsKeyPem = Join-Path $tempRoot 'ci-https-key.pem'
    $certBytes = $httpsCertificate.Export([Security.Cryptography.X509Certificates.X509ContentType]::Cert)
    [IO.File]::WriteAllText($httpsCertPem, (ConvertTo-Pem 'CERTIFICATE' $certBytes), [Text.UTF8Encoding]::new($false))
    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($httpsCertificate)
    try {
        $keyBytes = $rsa.ExportPkcs8PrivateKey()
        [IO.File]::WriteAllText($httpsKeyPem, (ConvertTo-Pem 'PRIVATE KEY' $keyBytes), [Text.UTF8Encoding]::new($false))
        [Array]::Clear($keyBytes, 0, $keyBytes.Length)
    }
    finally { $rsa.Dispose() }
    [Array]::Clear($certBytes, 0, $certBytes.Length)

    $runtimeDotnet = Join-Path $bundle 'tools\dotnet\dotnet.exe'
    $runtimeDll = Join-Path $bundle 'tools\dotnet\shared\Microsoft.NETCore.App\10.0.14\System.Private.CoreLib.dll'
    $buildScript = Join-Path $repo 'scripts\build-esterium-local-windows.ps1'
    Write-Output 'Building the exact Windows ERP bundle in the disposable runner.'
    & npm.cmd install --global npm@11.6.1
    if ($LASTEXITCODE -ne 0) { throw 'Pinned npm toolchain setup failed.' }
    & $buildScript -OutputDir $bundle
    if (-not (Test-Path -LiteralPath (Join-Path $bundle 'bundle-manifest.json')) -or -not (Test-Path -LiteralPath $runtimeDotnet) -or -not (Test-Path -LiteralPath $runtimeDll)) {
        throw 'The Windows bundle or its pinned .NET runtime was not built completely.'
    }
    $runtimeHashBefore = (Get-FileHash -LiteralPath $runtimeDotnet -Algorithm SHA256).Hash
    if ((Get-AuthenticodeSignature -LiteralPath $runtimeDotnet).Status -ne [Management.Automation.SignatureStatus]::Valid) { throw 'The unchanged Microsoft .NET runtime must retain its vendor signature.' }

    Write-Output 'Creating a runner-local, non-release Authenticode identity for the signed path.'
    $signedTargets = @(Get-ChildItem -LiteralPath (Join-Path $bundle 'tools') -Filter '*.ps1' -File | ForEach-Object { $_.FullName })
    $signedTargets += @((Join-Path $bundle 'esterium-server.exe'), (Join-Path $bundle 'tools\esterium-migrate.exe'), (Join-Path $bundle 'tools\esterium-pg-tls-certgen.exe'), (Join-Path $bundle 'tools\esterium-lan-tls-preflight.exe'), (Join-Path $bundle 'tools\esterium-bootstrap-admin.exe'), (Join-Path $bundle 'tools\esterium-provision-homologation.exe'))
    foreach ($path in $signedTargets) {
        $signature = Set-AuthenticodeSignature -LiteralPath $path -Certificate $signer -HashAlgorithm SHA256
        if ($signature.Status -ne [Management.Automation.SignatureStatus]::Valid -or $null -eq $signature.SignerCertificate -or $signature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $signerThumbprint) {
            throw 'A generated Esterium executable or installer script could not be signed by the disposable test identity.'
        }
    }
    if ((Get-FileHash -LiteralPath $runtimeDotnet -Algorithm SHA256).Hash -cne $runtimeHashBefore -or (Get-AuthenticodeSignature -LiteralPath $runtimeDotnet).Status -ne [Management.Automation.SignatureStatus]::Valid) {
        throw 'The Microsoft .NET runtime changed during synthetic package signing.'
    }
    $manifestPath = Join-Path $bundle 'bundle-manifest.json'
    Remove-Item -LiteralPath $manifestPath -Force -ErrorAction Stop
    & (Join-Path $repo 'scripts\write-esterium-bundle-manifest.ps1') -BundleDir $bundle
    $manifestSHA256 = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
    $releaseCheck = Join-Path $bundle 'tools\check-esterium-signed-release.ps1'
    & $releaseCheck -BundleDir $bundle -ExpectedManifestSHA256 $manifestSHA256 -ExpectedPublisherThumbprint $signerThumbprint
    Write-Output 'PASS: bundle integrity verified; all Esterium code is signed; Microsoft runtime remains vendor-signed.'

    $postgresHash = if($PostgresBinaryZip){'43BB45F173A6F08CF1D29A97A6D8DEB119E8E8093A24C00D2D1001A0CCAA8281'}else{'DE926FEFAD00E313E212CD438C0F04BF033E200099AD56C012724EFCEBED79F2'}
    $postgresSigner = if($PostgresBinaryZip){''}else{'7BEDD1269FCCF7A5D95F18274750B79893C06C70'}
    $garnetHash = '5CD130686AB415B13C59D36D048A6FADED81E707FFE6DA5953F98BEEB79F9F16'
    $winswHash = '923111C7142B3DC783A3C722B19B8A21BCB78222D7A136AC33F0CA8A29F4CB66'
    $postgresPackage = if($PostgresBinaryZip){Join-Path $vendor 'postgresql-16.15-5-windows-x64-binaries.zip'}else{Join-Path $vendor 'postgresql-16.15-1-windows-x64.exe'}
    $garnetZip = Join-Path $vendor 'garnet-2.2.3-win-x64.zip'
    $winswExe = Join-Path $vendor 'winsw.exe'
    Write-Output ('Downloading and verifying PostgreSQL '+$(if($PostgresBinaryZip){'official ZIP'}else{'EDB installer'})+', Garnet, and WinSW inputs.')
    $postgresUrl=if($PostgresBinaryZip){'https://get.enterprisedb.com/postgresql/postgresql-16.15-5-windows-x64-binaries.zip'}else{'https://get.enterprisedb.com/postgresql/postgresql-16.15-1-windows-x64.exe'}
    Invoke-PinnedDownload $postgresUrl $postgresPackage $postgresHash
    Invoke-PinnedDownload 'https://github.com/microsoft/garnet/releases/download/v2.2.3/win-x64-based-readytorun.zip' $garnetZip $garnetHash
    Invoke-PinnedDownload 'https://github.com/winsw/winsw/releases/download/v2.12.0/WinSW.NET4.exe' $winswExe $winswHash
    if(-not $PostgresBinaryZip){
        $edbSignature = Get-AuthenticodeSignature -LiteralPath $postgresPackage
        if ($edbSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or $null -eq $edbSignature.SignerCertificate -or $edbSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $postgresSigner) {
            throw 'The pinned EDB installer does not have its approved vendor Authenticode identity.'
        }
    }

    $setupExeDir = Join-Path $tempRoot 'signed-setup-exe'
    $setupBuilder = Join-Path $repo 'windows-setup\build-esterium-setup-exe.ps1'
    & $setupBuilder -OutputDir $setupExeDir -BundleDir $bundle `
        -ApprovedManifestSHA256 $manifestSHA256 -TrustedPublisherThumbprint $signerThumbprint `
        -PostgresInstaller $postgresPackage -ExpectedPostgresSHA256 $postgresHash `
        -ExpectedPostgresPublisherThumbprint $postgresSigner -PostgresBinaryZip:$PostgresBinaryZip -GarnetPackage $garnetZip `
        -ExpectedGarnetSHA256 $garnetHash -ServiceWrapperExe $winswExe `
        -ExpectedServiceWrapperSHA256 $winswHash
    $setupExe = Join-Path $setupExeDir 'EsteriumERP-Setup.exe'
    if (-not (Test-Path -LiteralPath $setupExe -PathType Leaf)) { throw 'Full signed-mode Setup.exe was not built.' }
    $licenseRoot=Join-Path $setupExeDir 'third-party-notices'
    foreach ($notice in @('static\PostgreSQL-LICENSE.txt','static\Garnet-2.2.3-LICENSE.txt',
        'static\Garnet-2.2.3-NOTICE.md','static\WinSW-2.12.0-LICENSE.txt',
        'static\log4net-2.0.12-LICENSE.txt','static\log4net-2.0.12-NOTICE.txt',
        'static\YamlDotNet-8.1.2-LICENSE.txt',
        'dotnet\LICENSE.txt','dotnet\ThirdPartyNotices.txt','archives\garnet\archive-notice-inventory.txt')) {
        if (-not (Test-Path -LiteralPath (Join-Path $licenseRoot $notice) -PathType Leaf)) {
            throw ('Full Setup package is missing a third-party license/notice: '+$notice)
        }
    }
    if ($PostgresBinaryZip -and -not (Test-Path -LiteralPath (Join-Path $licenseRoot 'archives\postgresql\archive-notice-inventory.txt') -PathType Leaf)) {
        throw 'ZIP Setup package is missing the PostgreSQL vendor notice inventory.'
    }
    if ($PostgresBinaryZip) {
        $postgresNoticeRoot=Join-Path $licenseRoot 'archives\postgresql'
        $postgresNoticeFilesRoot=Join-Path $postgresNoticeRoot 'pgsql'
        $postgresInventory=Join-Path $postgresNoticeRoot 'archive-notice-inventory.txt'
        $postgresNoticePaths=@(Get-Content -LiteralPath $postgresInventory | Select-Object -Skip 1 |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if (@($postgresNoticePaths | Where-Object { $_ -match '(?i)\.doctree$' }).Count -gt 0) {
            throw 'PostgreSQL notice inventory contains a generated documentation cache file.'
        }
        $postgresNoticeFiles=@(Get-ChildItem -LiteralPath $postgresNoticeFilesRoot -Force -Recurse -File)
        if ($postgresNoticePaths.Count -ne $postgresNoticeFiles.Count) {
            throw 'PostgreSQL notice inventory does not match the packaged notice files.'
        }
    }
    $licenseEvidence=Join-Path $env:RUNNER_TEMP 'esterium-third-party-license-evidence'
    [IO.Directory]::CreateDirectory($licenseEvidence) | Out-Null
    Copy-Item -Path (Join-Path $licenseRoot '*') -Destination $licenseEvidence -Recurse -Force
    Write-Output 'PASS: third-party license texts, runtime notices, and archive inventories are beside the distributable Setup EXE.'
    $setupSignature = Set-AuthenticodeSignature -LiteralPath $setupExe -Certificate $signer -HashAlgorithm SHA256
    if ($setupSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or $setupSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $signerThumbprint) {
        throw 'The disposable CI Setup.exe did not retain the expected test publisher signature.'
    }
    $payloadProbe = Start-Process -FilePath $setupExe -ArgumentList '--has-payload' -Wait -PassThru
    $retailProbe = Start-Process -FilePath $setupExe -ArgumentList '--is-retail-build' -Wait -PassThru
    $previewProbe = Start-Process -FilePath $setupExe -ArgumentList '--has-preview-approvals' -Wait -PassThru
    $releaseProbe = Start-Process -FilePath $setupExe -ArgumentList '--has-release-approvals' -Wait -PassThru
    $editorCheck = Get-AuthenticodeSignature -LiteralPath $setupExe
    $editorMatches = $null -ne $editorCheck.SignerCertificate -and
        $editorCheck.SignerCertificate.Thumbprint.ToUpperInvariant() -ceq $signerThumbprint
    Write-Output ('Setup probes: payload={0}; retail={1}; preview={2}; release={3}; signature={4}; editor-match={5}' -f
        $payloadProbe.ExitCode,$retailProbe.ExitCode,$previewProbe.ExitCode,$releaseProbe.ExitCode,$editorCheck.Status,$editorMatches)
    if ($payloadProbe.ExitCode -ne 0 -or $retailProbe.ExitCode -ne 0 -or $previewProbe.ExitCode -ne 2 -or $releaseProbe.ExitCode -ne 0) {
        throw 'Signed-mode Setup.exe payload, Authenticode retail flag, preview-metadata, or embedded release-approval gate failed.'
    }
    Write-Output 'PASS: signed non-preview Setup.exe embeds actual ERP, vendor payload and release approvals and reports retail mode under disposable CI signer.'

    if (-not $PostgresBinaryZip) {
        $vmLabExeDir = Join-Path $tempRoot 'vm-lab-setup-exe'
        & $setupBuilder -OutputDir $vmLabExeDir -BundleDir $bundle `
            -ApprovedManifestSHA256 $manifestSHA256 -TrustedPublisherThumbprint $signerThumbprint `
            -PostgresInstaller $postgresPackage -ExpectedPostgresSHA256 $postgresHash `
            -ExpectedPostgresPublisherThumbprint $postgresSigner -GarnetPackage $garnetZip `
            -ExpectedGarnetSHA256 $garnetHash -ServiceWrapperExe $winswExe `
            -ExpectedServiceWrapperSHA256 $winswHash -VMHomologationBuild
        $vmLabSetup = Join-Path $vmLabExeDir 'EsteriumERP-Setup-VM-LAB.exe'
        if (-not (Test-Path -LiteralPath $vmLabSetup -PathType Leaf)) { throw 'VM-LAB Setup.exe was not built.' }
        $vmLabSignature = Set-AuthenticodeSignature -LiteralPath $vmLabSetup -Certificate $signer -HashAlgorithm SHA256
        if ($vmLabSignature.Status -ne [Management.Automation.SignatureStatus]::Valid -or
            $null -eq $vmLabSignature.SignerCertificate -or
            $vmLabSignature.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $signerThumbprint) {
            throw 'VM-LAB Setup.exe did not retain the temporary test publisher signature.'
        }
        $vmLabPayloadProbe = Start-Process -FilePath $vmLabSetup -ArgumentList '--has-payload' -Wait -PassThru
        $vmLabRetailProbe = Start-Process -FilePath $vmLabSetup -ArgumentList '--is-retail-build' -Wait -PassThru
        $vmLabBuildProbe = Start-Process -FilePath $vmLabSetup -ArgumentList '--is-vm-lab-build' -Wait -PassThru
        $vmLabGuestProbe = Start-Process -FilePath $vmLabSetup -ArgumentList '--check-vm-lab-guest' -Wait -PassThru
        $vmLabApprovalProbe = Start-Process -FilePath $vmLabSetup -ArgumentList '--has-release-approvals' -Wait -PassThru
        if ($vmLabPayloadProbe.ExitCode -ne 0 -or $vmLabRetailProbe.ExitCode -ne 3 -or
            $vmLabBuildProbe.ExitCode -ne 0 -or $vmLabGuestProbe.ExitCode -ne 8 -or
            $vmLabApprovalProbe.ExitCode -ne 0) {
            throw 'VM-LAB Setup must contain payload and approvals, remain non-retail, and reject non-VirtualBox hosts.'
        }

        $vmLabPackage = Join-Path $env:RUNNER_TEMP 'esterium-vm-lab-package'
        if (Test-Path -LiteralPath $vmLabPackage) { throw 'VM-LAB package output already exists; refusing to overwrite it.' }
        [IO.Directory]::CreateDirectory($vmLabPackage) | Out-Null
        $vmLabHash = (Get-FileHash -LiteralPath $vmLabSetup -Algorithm SHA256).Hash
        $certPath = Join-Path $vmLabPackage 'Esterium-VM-LAB-Test-Publisher.cer'
        Export-Certificate -Cert $signer -FilePath $certPath -Force | Out-Null
        $certHash = (Get-FileHash -LiteralPath $certPath -Algorithm SHA256).Hash
        Copy-Item -LiteralPath $vmLabSetup -Destination $vmLabPackage -ErrorAction Stop
        "SHA256 $vmLabHash  EsteriumERP-Setup-VM-LAB.exe" | Set-Content -LiteralPath (Join-Path $vmLabPackage 'EsteriumERP-Setup-VM-LAB.sha256.txt') -Encoding Ascii
        Copy-Item -LiteralPath (Join-Path $vmLabExeDir 'LICENSE.txt') -Destination $vmLabPackage -ErrorAction Stop
        Copy-Item -LiteralPath (Join-Path $vmLabExeDir 'THIRD_PARTY_NOTICES.md') -Destination $vmLabPackage -ErrorAction Stop
        Copy-Item -LiteralPath (Join-Path $vmLabExeDir 'third-party-notices') -Destination $vmLabPackage -Recurse -ErrorAction Stop
        $vmLabManifest = [ordered]@{
            packageMode = 'VM-LAB only; not retail; not a release'
            sourceCommit = $sourceCommit
            setupFile = 'EsteriumERP-Setup-VM-LAB.exe'
            setupSha256 = $vmLabHash
            bundleManifestSHA256 = $manifestSHA256
            signerSubject = $signer.Subject
            signerThumbprint = $signerThumbprint
            signerExpiresUtc = $signer.NotAfter.ToUniversalTime().ToString('o')
            publicCertificateFile = 'Esterium-VM-LAB-Test-Publisher.cer'
            publicCertificateSha256 = $certHash
            privateKeyIncluded = $false
        }
        $vmLabManifestPath = Join-Path $vmLabPackage 'VM-LAB-MANIFEST.json'
        $vmLabManifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $vmLabManifestPath -Encoding UTF8
        $vmLabManifestHash = (Get-FileHash -LiteralPath $vmLabManifestPath -Algorithm SHA256).Hash
        Write-Output ('VM-LAB receipt: sourceCommit={0} setupSha256={1} bundleManifestSHA256={2} packageManifestSHA256={3} signerThumbprint={4} signerExpiresUtc={5} publicCertificateSha256={6}' -f
            $sourceCommit,$vmLabHash,$manifestSHA256,$vmLabManifestHash,$signerThumbprint,$vmLabManifest.signerExpiresUtc,$certHash)
        @"
ESTERIUM ERP - PACOTE TEMPORARIO DE HOMOLOGACAO VM-LAB

Este pacote e exclusivamente para testes na VM isolada Esterium-Windows-Lab-Fresh-20261104, em Oracle VirtualBox.
Nao e release comercial, nao e assinatura SignPath e nao deve ser instalado no Windows principal nem distribuido a clientes.

O certificado publico Esterium-VM-LAB-Test-Publisher.cer precisa ser confiado SOMENTE dentro da VM, nos stores Current User de Trusted Root Certification Authorities e Trusted Publishers. O Windows mostra um aviso ao confiar nesta raiz de teste. Confira o thumbprint no VM-LAB-MANIFEST.json antes de aceitar.

Para executar backup pela conta dedicada, a identidade Batch tambem precisa confiar no publicador aprovado dentro da VM. Siga o procedimento de backup da revisao sourceCommit. Confira os hashes e o thumbprint contra o recibo independente da execucao GitHub Actions.

O certificado expira em $($signer.NotAfter.ToUniversalTime().ToString('u')). A chave privada nao esta no pacote e e removida do runner descartavel ao fim do job. Depois da homologacao, remova o certificado da VM.

Antes de executar, confira EsteriumERP-Setup-VM-LAB.sha256.txt e valide a assinatura Authenticode. A build termina sem instalar se nao detectar uma VM Oracle VirtualBox.
"@ | Set-Content -LiteralPath (Join-Path $vmLabPackage 'LEIA-ME-VM-LAB.txt') -Encoding UTF8
        Write-Output ('PASS: VirtualBox-only test installer packaged for the disposable local VM; SHA256=' + $vmLabHash)
        # Application-only candidate: export the immutable signed build
        # BEFORE any installation, SQL bootstrap or guest secret generation.
        # This artifact is not a retail installer and cannot waive backup gates.
        $updatePackage=Join-Path $env:RUNNER_TEMP 'esterium-vm-lab-app-update'
        if(Test-Path -LiteralPath $updatePackage){throw 'App-update package output exists.'}
        [IO.Directory]::CreateDirectory($updatePackage)|Out-Null
        $updateBundle=Join-Path $updatePackage 'bundle'
        Copy-Item -LiteralPath $bundle -Destination $updateBundle -Recurse -ErrorAction Stop
        & $releaseCheck -BundleDir $updateBundle -ExpectedManifestSHA256 $manifestSHA256 -ExpectedPublisherThumbprint $signerThumbprint
        Copy-Item -LiteralPath $certPath -Destination $updatePackage -ErrorAction Stop
        [ordered]@{
            packageMode='VM-LAB application-only candidate; not commercial; backup and update approval required'
            sourceCommit=$sourceCommit
            bundleManifestSHA256=$manifestSHA256
            signerThumbprint=$signerThumbprint
            signerExpiresUtc=$signer.NotAfter.ToUniversalTime().ToString('o')
            publicCertificateSha256=$certHash
            privateKeyIncluded=$false
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $updatePackage 'APP-UPDATE-MANIFEST.json') -Encoding UTF8
        Write-Output 'PASS: immutable signed app-update candidate copied and verified before installation; no data or credentials included.'
        # A separate signed tool for inspecting earlier partial installs.
        # Never replace a file in an existing installed bundle.
        $recoveryDir=Join-Path $vmLabPackage 'recovery-diagnostics'
        [IO.Directory]::CreateDirectory($recoveryDir) | Out-Null
        $recoveryScript=Join-Path $recoveryDir 'inspect-esterium-partial-install.ps1'
        $recoveryExe=Join-Path $recoveryDir 'esterium-bootstrap-admin.exe'
        Copy-Item -LiteralPath (Join-Path $repo 'scripts\inspect-esterium-partial-install.ps1') -Destination $recoveryScript
        Copy-Item -LiteralPath (Join-Path $bundle 'tools\esterium-bootstrap-admin.exe') -Destination $recoveryExe
        $recoverySignature=Set-AuthenticodeSignature -LiteralPath $recoveryScript -Certificate $signer -HashAlgorithm SHA256
        $recoveryBootstrap=Join-Path $recoveryDir 'bootstrap-esterium-first-admin.ps1'
        Copy-Item -LiteralPath (Join-Path $bundle 'tools\bootstrap-esterium-first-admin.ps1') -Destination $recoveryBootstrap
        $recoveryActivation=Join-Path $recoveryDir 'resume-esterium-partial-activation.ps1'
        Copy-Item -LiteralPath (Join-Path $repo 'scripts\resume-esterium-partial-activation.ps1') -Destination $recoveryActivation
        $activationSignature=Set-AuthenticodeSignature -LiteralPath $recoveryActivation -Certificate $signer -HashAlgorithm SHA256
        foreach($file in @($recoveryScript,$recoveryExe,$recoveryBootstrap,$recoveryActivation)){
            $sig=Get-AuthenticodeSignature -LiteralPath $file
            if($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Thumbprint -ine $signerThumbprint){
                throw 'Recovery diagnostic signature is invalid.'
            }
        }
        [ordered]@{
            packageMode='VirtualBox inspection only; not commercial; not recovery approval'
            sourceCommit=$sourceCommit
            signerThumbprint=$signerThumbprint
            signerExpiresUtc=$signer.NotAfter.ToUniversalTime().ToString('o')
            scriptSHA256=(Get-FileHash -LiteralPath $recoveryScript -Algorithm SHA256).Hash
            diagnosticSHA256=(Get-FileHash -LiteralPath $recoveryExe -Algorithm SHA256).Hash
            bootstrapScriptSHA256=(Get-FileHash -LiteralPath $recoveryBootstrap -Algorithm SHA256).Hash
            activationScriptSHA256=(Get-FileHash -LiteralPath $recoveryActivation -Algorithm SHA256).Hash
            privateKeyIncluded=$false
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $recoveryDir 'RECOVERY-DIAGNOSTICS-MANIFEST.json') -Encoding UTF8
        Write-Output 'PASS: separately signed VM-LAB recovery inspection tools packaged without replacing original binaries.'
    }

    Write-Output 'Applying the real complete first-install coordinator on this disposable runner.'
    $completeInstaller = Join-Path $bundle 'tools\install-esterium-local-complete.ps1'
    $installArgs = @{
        SourceBundleDir = $bundle
        AllowedOrigin = $origin
        PostgresInstaller = $postgresPackage
        ExpectedPostgresSHA256 = $postgresHash
        ExpectedPostgresPublisherThumbprint = $postgresSigner
        GarnetPackage = $garnetZip
        ExpectedGarnetSHA256 = $garnetHash
        ServiceWrapperExe = $winswExe
        ExpectedServiceWrapperSHA256 = $winswHash
        ListenAddress = '0.0.0.0:' + $httpsPort
        TLSCertFile = $httpsCertPem
        TLSKeyFile = $httpsKeyPem
        TrustedRemoteAddress = $remoteScope
        ApprovedManifestSHA256 = $manifestSHA256
        TrustedPublisherThumbprint = $signerThumbprint
        PostgresPort = $postgresPort
        GarnetPort = $garnetPort
        Apply = $true
    }
    if($PostgresBinaryZip){$installArgs.PostgresBinaryZip=$true}
    # Exercise strict signed read-only PLAN with the real trusted lab bundle
    # and pinned vendor payload, not the inert synthetic PLAN fixture.
    $strictPlanArgs = $installArgs.Clone()
    [void]$strictPlanArgs.Remove('Apply')
    $strictPlanArgs.VerifyApprovedRelease = $true
    $watchedPaths = @(
        (Join-Path $env:ProgramFiles 'EsteriumERP'),
        (Join-Path $env:ProgramData 'Esterium\DependencyBootstrap'),
        (Join-Path $env:ProgramData 'Esterium\Installation')
    )
    $beforePaths = @($watchedPaths | ForEach-Object { [bool](Test-Path -LiteralPath $_) })
    $beforeServices = @(Get-Service | Where-Object Name -Like 'Esterium*' | Sort-Object Name | ForEach-Object { $_.Name + ':' + $_.Status })
    $badPlan = $strictPlanArgs.Clone()
    $badPlan.TrustedPublisherThumbprint = '0' * 40
    $refusal = ''
    try { & $completeInstaller @badPlan | Out-Null } catch { $refusal = $_.Exception.Message }
    if ($refusal -notmatch 'sem assinatura do editor aprovado') { throw 'Strict signed PLAN failed to refuse a wrong publisher.' }
    $planOutput = @(& $completeInstaller @strictPlanArgs) -join ' '
    if ($planOutput -notmatch 'PASS: release completa com manifesto e assinatura aprovados independentemente' -or
        $planOutput -notmatch 'nenhuma pasta, senha, banco ou servico foi alterado') {
        throw 'Strict signed PLAN failed to prove both read-only delegates.'
    }
    $afterPaths = @($watchedPaths | ForEach-Object { [bool](Test-Path -LiteralPath $_) })
    $afterServices = @(Get-Service | Where-Object Name -Like 'Esterium*' | Sort-Object Name | ForEach-Object { $_.Name + ':' + $_.Status })
    if (($beforePaths -join ',') -cne ($afterPaths -join ',') -or
        ($beforeServices -join ',') -cne ($afterServices -join ',')) {
        throw 'Strict signed PLAN changed the observed installation state.'
    }
    Write-Output 'PASS: real trusted lab signed PLAN refused wrong publisher, verified release and left installation state unchanged.'
    $installStarted=Get-Date
    try {
        & $completeInstaller @installArgs
    } catch {
        $originalFailure=$_
        try { Write-InstallStartupFailureEvidence $installStarted $evidence }
        catch { Write-Warning 'Sanitized startup diagnostic could not be saved.' }
        throw $originalFailure
    }
    Assert-InstalledServices
    Wait-ERPReady $httpsPort 120
    & (Join-Path $env:ProgramFiles 'EsteriumERP\tools\check-esterium-installed-dependencies.ps1') `
        -ApprovedManifestSHA256 $manifestSHA256 -TrustedPublisherThumbprint $signerThumbprint
    # Reuse the already validated disposable Batch fixture against the actual
    # signed installation. Run Windows PowerShell to match the scheduler.
    $batchFixture=Join-Path $repo 'scripts\test-esterium-backup-real-batch-ci.ps1'
    & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -NonInteractive -File $batchFixture -SignedInstalledProvisioning -ApprovedManifestSHA256 $manifestSHA256 -TrustedPublisherThumbprint $signerThumbprint
    if($LASTEXITCODE -ne 0){throw 'Signed dedicated backup provisioning fixture failed.'}
    # Inspect through the installed CLI and protected URL; no password or
    # database connection string is passed as a command-line value.
    $inspectExe=Join-Path $env:ProgramFiles 'EsteriumERP\tools\esterium-bootstrap-admin.exe'
    $inspectURL=Join-Path $env:ProgramData 'Esterium\PostgresApplication\database-url.secret'
    $inspection=@(& $inspectExe --inspect-status --database-url-file $inspectURL 2>&1)
    if ($LASTEXITCODE -ne 0 -or $inspection.Count -ne 1 -or [string]$inspection[0] -cne 'ADMIN_COMMITTED') {
        throw 'Read-only first-admin inspection failed to confirm the committed fixture.'
    }
    Write-Output 'PASS: installed first-admin status inspection returned only ADMIN_COMMITTED.'
    & (Join-Path $repo 'windows-setup\test-homologation-synthetic-fixture-ci.ps1') `
        -ProvisionerExe (Join-Path $env:ProgramFiles 'EsteriumERP\tools\esterium-provision-homologation.exe') `
        -DatabaseURLFile $inspectURL -TrustedPublisherThumbprint $signerThumbprint
    $env:ESTERIUM_LAB_MULTI_COMPANY_REQUIRED = '1'
    Assert-AdminLogin $origin
    Assert-FirewallRule $httpsPort $remoteScope
    $activationReceiptPath = Join-Path $env:ProgramData 'Esterium\Installation\installation-ready.json'
    $activationReceipt = Get-Content -LiteralPath $activationReceiptPath -Raw | ConvertFrom-Json
    if ($activationReceipt.fiscalEmissionApproved -ne $false -or [string]$activationReceipt.allowedOrigin -cne $origin -or [string]$activationReceipt.trustedRemoteAddress -cne $remoteScope) {
        throw 'Activation receipt must document synthetic non-fiscal mode and the exact HTTPS scope.'
    }
    $shortcut = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::CommonPrograms)) 'Esterium ERP.url'
    if (-not (Test-Path -LiteralPath $shortcut) -or [IO.File]::ReadAllText($shortcut) -notmatch ('(?m)^URL=' + [Regex]::Escape($origin) + '\r?$')) {
        throw 'The first install did not create its expected all-users HTTPS shortcut.'
    }
    Write-Output ('PASS: signed coordinator installed '+$(if($PostgresBinaryZip){'official ZIP PostgreSQL'}else{'EDB PostgreSQL'})+', protected DB secrets, Garnet TLS/ACL/AOF, schema, first admin, ERP, HTTPS, scoped firewall, and shortcut.')
    & (Join-Path $repo 'scripts\test-esterium-lan-certificate-native-ci.ps1') -ToolPath (Join-Path $bundle 'tools\check-esterium-lan-terminal.ps1') -ServerName $labHost -PrivateAddress $privateAddress -Port $httpsPort -ExpectedSHA256 (Get-FileHash -LiteralPath $httpsCertPath -Algorithm SHA256).Hash

    Write-Output 'Installing Playwright browsers and exercising real installed services over trusted HTTPS.'
    Push-Location (Join-Path $repo 'web')
    try {
        & npx.cmd playwright install chromium firefox
        if ($LASTEXITCODE -ne 0) { throw 'Playwright Chromium/Firefox installation failed.' }
        $env:E2E_BASE_URL = $origin
        $env:ESTERIUM_LAB_ADMIN_EMAIL = $global:LabAdminEmail
        $env:ESTERIUM_LAB_ADMIN_PASSWORD = $global:LabAdminPassword
        $env:ESTERIUM_INSTALLED_LAB = '1'
        $env:E2E_IGNORE_HTTPS_ERRORS = '0'
        $env:ESTERIUM_LAB_EVIDENCE_DIR = $evidence
        & npx.cmd playwright test --config playwright.installed-lab.config.ts
        $browserExit=$LASTEXITCODE
        Write-RateLimitDiagnostic $origin
        if ($browserExit -ne 0) { throw 'Installed-service Playwright acceptance failed.' }
    }
    finally {
        Remove-Item Env:E2E_BASE_URL -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_ADMIN_EMAIL -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_ADMIN_PASSWORD -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_INSTALLED_LAB -ErrorAction SilentlyContinue
        Remove-Item Env:E2E_IGNORE_HTTPS_ERRORS -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_EVIDENCE_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_SHARED_EMAIL -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_SHARED_PASSWORD -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_FIRST_EMAIL -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_FIRST_PASSWORD -ErrorAction SilentlyContinue
        Remove-Item Env:ESTERIUM_LAB_MULTI_COMPANY_REQUIRED -ErrorAction SilentlyContinue
        Pop-Location
    }

    Write-Output 'Restarting real dependencies and ERP to verify persisted first-install readiness.'
    Stop-Service -Name 'EsteriumERP' -Force -ErrorAction Stop
    (Get-Service -Name 'EsteriumERP').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(45))
    # Signed standalone maintenance is idempotent on the registered source.
    # Do not delete a valid source to simulate a legacy installation.
    $sourceTool=Join-Path $bundle 'tools\provision-esterium-startup-event-source.ps1'
    $sourceArgs=@{ApprovedManifestSHA256=$manifestSHA256;TrustedPublisherThumbprint=$signerThumbprint}
    $sourceKey='HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\EsteriumERPStartup'
    $sourceBefore=Get-ItemProperty -LiteralPath $sourceKey -ErrorAction Stop
    $sourcePlan=@(& $sourceTool @sourceArgs) -join ' '
    if($sourcePlan -notmatch 'PLAN: startup event source pass; no changes made'){throw 'Signed event-source maintenance plan failed.'}
    $noConfirm=$false
    try{& $sourceTool @sourceArgs -Apply | Out-Null}catch{$noConfirm=$_.Exception.Message -match 'Explicit event-source maintenance confirmation required'}
    if(-not $noConfirm){throw 'Event-source maintenance did not require explicit confirmation.'}
    $sourceApply=@(& $sourceTool @sourceArgs -Apply -ConfirmEventSource) -join ' '
    $sourceAfter=Get-ItemProperty -LiteralPath $sourceKey -ErrorAction Stop
    if($sourceApply -notmatch 'existing approved startup event source preserved' -or $sourceBefore.EventMessageFile -cne $sourceAfter.EventMessageFile -or $sourceBefore.TypesSupported -ne $sourceAfter.TypesSupported -or (Get-Service EsteriumERP).Status -ne 'Stopped'){throw 'Signed maintenance did not preserve existing event source and stopped service.'}
    Write-Output 'PASS: signed event-source maintenance plan, explicit approval guard, and native idempotence.'
    Restart-Service -Name 'EsteriumPostgreSQL16' -Force -ErrorAction Stop
    (Get-Service -Name 'EsteriumPostgreSQL16').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(90))
    Restart-Service -Name 'EsteriumGarnet' -Force -ErrorAction Stop
    (Get-Service -Name 'EsteriumGarnet').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(90))
    Start-Service -Name 'EsteriumERP' -ErrorAction Stop
    (Get-Service -Name 'EsteriumERP').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(90))
    Wait-ERPReady $httpsPort 120
    Assert-AdminLogin $origin

    Write-Output 'Stopping ERP before assisted repair; only the missing owned settings will be restored.'
    Stop-Service -Name 'EsteriumERP' -Force -ErrorAction Stop
    (Get-Service -Name 'EsteriumERP').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(45))
    Write-Output 'Removing only the owned shortcut and firewall rule to exercise assisted repair.'
    Remove-NetFirewallRule -Name 'EsteriumERP-HTTPS' -ErrorAction Stop
    Remove-Item -LiteralPath $shortcut -Force -ErrorAction Stop
    $repair = Join-Path $env:ProgramFiles 'EsteriumERP\tools\repair-esterium-local-install.ps1'
    $repairArgs = @{ InstallDir = (Join-Path $env:ProgramFiles 'EsteriumERP'); ApprovedManifestSHA256 = $manifestSHA256; TrustedPublisherThumbprint = $signerThumbprint; Apply = $true; ConfirmRepair = $true }
    & $repair @repairArgs
    Assert-FirewallRule $httpsPort $remoteScope
    if (-not (Test-Path -LiteralPath $shortcut)) { throw 'Assisted repair did not restore the installer-owned HTTPS shortcut.' }
    Wait-ERPReady $httpsPort 60
    Assert-AdminLogin $origin
    Write-Output 'PASS: signed assisted repair restored only the missing owned HTTPS rule and shortcut.'

    # Signed real Windows rollback exercise, on the existing disposable lab.
    # Use a fresh ephemeral key for a second DNS identity, not an installed key.
    # The new certificate is deliberately NOT added to the Windows trust store.
    $rotationHost='esterium-rotation.home.arpa'
    $rotationOrigin='https://'+$rotationHost+':'+$httpsPort
    $extra=[Text.UTF8Encoding]::new($false).GetBytes([Environment]::NewLine+$privateAddress+' '+$rotationHost+[Environment]::NewLine)
    $hostStream=[IO.File]::Open($hostFile,[IO.FileMode]::Append,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    try { $hostStream.Write($extra,0,$extra.Length);$hostStream.Flush($true) } finally { $hostStream.Dispose() }
    $rotationDir=Join-Path $env:ProgramData 'Esterium\Secrets\RotationCI'
    [IO.Directory]::CreateDirectory($rotationDir) | Out-Null
    & icacls.exe $rotationDir '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not protect synthetic rotation directory.' }
    $rotationCertFile=Join-Path $rotationDir 'new-cert.pem'
    $rotationKeyFile=Join-Path $rotationDir 'new-key.pem'
    $rotationRootFile=Join-Path $rotationDir 'approved-root.pem'
    $rotationKey=[Security.Cryptography.RSA]::Create(2048)
    $rotationCert=$null
    try {
        $request=[Security.Cryptography.X509Certificates.CertificateRequest]::new(
            ('CN='+$rotationHost),$rotationKey,[Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $san=[Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
        $san.AddDnsName($rotationHost)
        $request.CertificateExtensions.Add($san.Build())
        $rotationCert=$request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddMinutes(-5),[DateTimeOffset]::UtcNow.AddDays(1))
        $pem=ConvertTo-Pem 'CERTIFICATE' $rotationCert.RawData
        [IO.File]::WriteAllText($rotationCertFile,$pem,[Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($rotationRootFile,$pem,[Text.UTF8Encoding]::new($false))
        $ephemeralKey=$rotationKey.ExportPkcs8PrivateKey()
        try { [IO.File]::WriteAllText($rotationKeyFile,(ConvertTo-Pem 'PRIVATE KEY' $ephemeralKey),[Text.UTF8Encoding]::new($false)) }
        finally { [Array]::Clear($ephemeralKey,0,$ephemeralKey.Length) }
        $leafPin=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($rotationCert.RawData))
    } finally {
        if ($null -ne $rotationCert) { $rotationCert.Dispose() }
        $rotationKey.Dispose()
    }
    $installedTools=Join-Path $env:ProgramFiles 'EsteriumERP\tools'
    $rotate=Join-Path $installedTools 'rotate-esterium-lan-https.ps1'
    $rotationArgs=@{
        NewOrigin=$rotationOrigin;NewCertificateFile=$rotationCertFile;NewKeyFile=$rotationKeyFile
        ApprovedRootFile=$rotationRootFile;NewLeafSHA256=$leafPin
        ApprovedRootFileSHA256=(Get-FileHash -LiteralPath $rotationRootFile -Algorithm SHA256).Hash
        ApprovedManifestSHA256=$manifestSHA256;TrustedPublisherThumbprint=$signerThumbprint
        PostgresPort=$postgresPort;GarnetPort=$garnetPort;ReadinessTimeoutSeconds=10
    }
    $beforeReceipt=(Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash
    $beforeShortcut=(Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash
    $rotationPlan=@(& $rotate @rotationArgs) -join ' '
    if ($rotationPlan -notmatch 'PLAN: same-port rotation preflight passed') { throw 'Signed rotation PLAN did not pass.' }
    if ((Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash -ne $beforeReceipt -or
        (Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash -ne $beforeShortcut) { throw 'Rotation PLAN changed installation metadata.' }
    $recovered=$false
    try { & $rotate @rotationArgs -Apply -ConfirmMaintenance | Out-Null }
    catch {
        $recovered=$_.Exception.Message -ceq 'Rotation refused; original HTTPS configuration restored and ready.'
        if (-not $recovered) { throw ('Rotation fixture failed at line '+$_.InvocationInfo.ScriptLineNumber+'; '+$_.Exception.GetType().Name+'; '+$_.Exception.Message) }
    }
    if (-not $recovered) { throw 'Expected real failed TLS rotation to restore the original configuration.' }
    if ((Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash -ne $beforeReceipt -or
        (Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash -ne $beforeShortcut -or
        (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $activationReceiptPath) 'lan-rotation-pending.json'))) {
        throw 'Rollback failed exact metadata or journal reconciliation.'
    }
    Assert-FirewallRule $httpsPort $remoteScope
    Wait-ERPReady $httpsPort 60
    Assert-AdminLogin $origin
    Write-Output 'PASS: signed rotation refused untrusted new TLS identity, restored exact receipt/shortcut, original login and firewall.'

    # Corrective fixture: hosted disposable services only. Never change time,
    # never disable trust/revocation checking, never export an installed key.
    $expiredDir=Join-Path $env:ProgramData 'Esterium\Secrets\ExpiredRecoveryCI'
    if(Test-Path -LiteralPath $expiredDir){throw 'Unexpected expired fixture directory.'}
    [IO.Directory]::CreateDirectory($expiredDir)|Out-Null
    & icacls.exe $expiredDir '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX' | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Could not protect corrective fixture directory.'}
    $expiredCert=Join-Path $expiredDir 'expired.pem'
    $expiredKey=Join-Path $expiredDir 'expired.key'
    $replacementCert=Join-Path $expiredDir 'replacement.pem'
    $replacementKey=Join-Path $expiredDir 'replacement.key'
    $replacementRoot=Join-Path $expiredDir 'root.pem'
    $rootRSA=[Security.Cryptography.RSA]::Create(2048)
    $oldRSA=[Security.Cryptography.RSA]::Create(2048)
    $newRSA=[Security.Cryptography.RSA]::Create(2048)
    $rootFixture=$null;$oldFixture=$null;$newFixture=$null
    try {
        $hashAlgorithm=[Security.Cryptography.HashAlgorithmName]::SHA256
        $padding=[Security.Cryptography.RSASignaturePadding]::Pkcs1
        $now=[DateTimeOffset]::UtcNow
        $req=[Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Esterium disposable corrective fixture root',$rootRSA,$hashAlgorithm,$padding)
        $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true,$false,0,$true))
        $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new([Security.Cryptography.X509Certificates.X509KeyUsageFlags]::KeyCertSign,$true))
        $rootFixture=$req.CreateSelfSigned($now.AddDays(-7),$now.AddDays(7))
        function New-CorrectiveLeaf($RSA,[DateTimeOffset]$Begin,[DateTimeOffset]$End,[byte]$Serial) {
            $r=[Security.Cryptography.X509Certificates.CertificateRequest]::new(('CN='+$labHost),$RSA,$hashAlgorithm,$padding)
            $san=[Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
            $san.AddDnsName($labHost)
            $r.CertificateExtensions.Add($san.Build())
            $r.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false,$false,0,$true))
            $eku=[Security.Cryptography.OidCollection]::new()
            $null=$eku.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
            $r.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku,$true))
            return $r.Create($rootFixture,$Begin,$End,[byte[]]@($Serial))
        }
        $oldFixture=New-CorrectiveLeaf $oldRSA $now.AddDays(-3) $now.AddDays(-1) 11
        $newFixture=New-CorrectiveLeaf $newRSA $now.AddMinutes(-5) $now.AddDays(1) 12
        [IO.File]::WriteAllText($expiredCert,(ConvertTo-Pem 'CERTIFICATE' $oldFixture.RawData),[Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($replacementCert,(ConvertTo-Pem 'CERTIFICATE' $newFixture.RawData),[Text.UTF8Encoding]::new($false))
        [IO.File]::WriteAllText($replacementRoot,(ConvertTo-Pem 'CERTIFICATE' $rootFixture.RawData),[Text.UTF8Encoding]::new($false))
        foreach($pair in @(@{RSA=$oldRSA;Path=$expiredKey},@{RSA=$newRSA;Path=$replacementKey})){
            $bytes=$pair.RSA.ExportPkcs8PrivateKey()
            try{[IO.File]::WriteAllText($pair.Path,(ConvertTo-Pem 'PRIVATE KEY' $bytes),[Text.UTF8Encoding]::new($false))}
            finally{[Array]::Clear($bytes,0,$bytes.Length)}
        }
        $expiredPin=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($oldFixture.RawData))
        $replacementPin=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($newFixture.RawData))
        if(Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$rootFixture.Thumbprint)){throw 'Corrective negative fixture root unexpectedly trusted.'}
    }finally{
        foreach($c in @($oldFixture,$newFixture,$rootFixture)){if($null -ne $c){$c.Dispose()}}
        $rootRSA.Dispose();$oldRSA.Dispose();$newRSA.Dispose()
    }

    $ciRegistry='HKLM:\SYSTEM\CurrentControlSet\Services\EsteriumERP'
    $ciOriginal=@((Get-ItemProperty -LiteralPath $ciRegistry -Name Environment).Environment)
    $ciExpired=@(foreach($entry in $ciOriginal){
        if($entry.StartsWith('ESTERIUM_TLS_CERT_FILE=',[StringComparison]::Ordinal)){'ESTERIUM_TLS_CERT_FILE='+$expiredCert}
        elseif($entry.StartsWith('ESTERIUM_TLS_KEY_FILE=',[StringComparison]::Ordinal)){'ESTERIUM_TLS_KEY_FILE='+$expiredKey}
        else{$entry}
    })
    if($ciOriginal.Count -ne $ciExpired.Count -or @($ciExpired | Where-Object {$_ -ceq ('ESTERIUM_TLS_CERT_FILE='+$expiredCert)}).Count -ne 1 -or @($ciExpired | Where-Object {$_ -ceq ('ESTERIUM_TLS_KEY_FILE='+$expiredKey)}).Count -ne 1){throw 'Corrective fixture environment guard failed.'}
    $ciPending=Join-Path (Split-Path -Parent $activationReceiptPath) 'lan-rotation-pending.json'
    if(Test-Path -LiteralPath $ciPending){throw 'Unexpected pending journal before corrective fixture.'}
    $ciReceipt=(Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash
    $ciShortcut=(Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash
    $correctiveArgs=$rotationArgs.Clone()
    $correctiveArgs.NewOrigin=$origin
    $correctiveArgs.NewCertificateFile=$replacementCert
    $correctiveArgs.NewKeyFile=$replacementKey
    $correctiveArgs.ApprovedRootFile=$replacementRoot
    $correctiveArgs.NewLeafSHA256=$replacementPin
    $correctiveArgs.ApprovedRootFileSHA256=(Get-FileHash -LiteralPath $replacementRoot -Algorithm SHA256).Hash
    $correctiveArgs.OriginalLeafSHA256=$expiredPin
    $correctiveArgs.OriginalRootFile=$replacementRoot
    $correctiveArgs.OriginalRootFileSHA256=$correctiveArgs.ApprovedRootFileSHA256
    $ciPg=(Get-CimInstance Win32_Service -Filter "Name='EsteriumPostgreSQL16'").ProcessId
    $ciGarnet=(Get-CimInstance Win32_Service -Filter "Name='EsteriumGarnet'").ProcessId
    $runningRefused=$false
    try{& $rotate @correctiveArgs -RecoverExpired | Out-Null}catch{$runningRefused=$_.Exception.Message -match 'stopped baseline service'}
    if(-not $runningRefused){throw 'Corrective mode accepted a running baseline.'}
    Stop-Service -Name EsteriumERP -ErrorAction Stop
    (Get-Service EsteriumERP).WaitForStatus('Stopped',[TimeSpan]::FromSeconds(45))
    Set-ItemProperty -LiteralPath $ciRegistry -Name Environment -Value ([string[]]$ciExpired) -ErrorAction Stop
    # Invoke the real signed service so SCM reports the genuine TLS error,
    # not a fabricated service status or simulated exit code.
    $expiryStart=Get-Date
    try{Start-Service EsteriumERP -ErrorAction Stop}catch{}
    Wait-ExpiredFixtureQuiescent $expiryStart
    $unapprovedOriginal=$correctiveArgs.Clone()
    $unapprovedOriginal.OriginalLeafSHA256=('0'*64)
    $historicalPinRefused=$false
    try{& $rotate @unapprovedOriginal -RecoverExpired | Out-Null}catch{$historicalPinRefused=$_.Exception.Message -match 'Expired TLS recovery preflight refused'}
    if(!$historicalPinRefused){throw 'Corrective recovery accepted unapproved historical leaf.'}
    $correctivePlan=@(& $rotate @correctiveArgs -RecoverExpired) -join ' '
    if($correctivePlan -notmatch 'PLAN: expired HTTPS recovery preflight passed'){throw 'Corrective PLAN did not pass.'}
    if((Test-Path -LiteralPath $ciPending) -or (Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash -ne $ciReceipt -or (Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash -ne $ciShortcut -or (Get-Service EsteriumERP).Status -ne 'Stopped'){throw 'Corrective PLAN changed baseline.'}
    $noConfirm=$false
    try{& $rotate @correctiveArgs -RecoverExpired -Apply | Out-Null}catch{$noConfirm=$_.Exception.Message -match 'explicit maintenance confirmation'}
    if(-not $noConfirm){throw 'Corrective Apply failed to require explicit maintenance confirmation.'}
    $correctiveRollback=$false
    try{& $rotate @correctiveArgs -RecoverExpired -Apply -ConfirmMaintenance | Out-Null}
    catch{
        $msg=$_.Exception.Message
        $correctiveRollback=$msg -ceq 'RECOVERY_REQUIRED: original stopped configuration restored; expired HTTPS unavailable; pending journal retained.'
        $classification=switch -Regex ($msg){
            '^RECOVERY_REQUIRED: original stopped configuration restored;' {'restored';break}
            '^RECOVERY_REQUIRED:' {'reconcile-required';break}
            '^Expired recovery requires stopped TLS failure' {'scm-exit-state-changed';break}
            '^Expired recovery requires stopped service' {'scm-not-stopped';break}
            '^Expired recovery requires a stopped baseline' {'baseline-not-stopped';break}
            '^Baseline changed during preflight' {'baseline-changed';break}
            '^Service state changed before journal' {'scm-changed-before-journal';break}
            '^Expired TLS recovery preflight refused' {'tls-preflight-refused';break}
            '^TLS inputs changed' {'tls-input-changed';break}
            default {'other-refusal'}
        }
        Write-Output ('CI corrective negative Apply classification: '+$classification)
    }
    $rollbackSvc=Get-CimInstance Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop
    $hasJournal=Test-Path -LiteralPath $ciPending
    if(-not $correctiveRollback -or !$hasJournal -or $rollbackSvc.State -ne 'Stopped' -or $rollbackSvc.ProcessId -ne 0){
        throw ('Corrective negative Apply did not produce safe stopped recovery; expectedResult={0}; journal={1}; state={2}; win32={3}; specific={4}; runningProcess={5}.' -f $correctiveRollback,$hasJournal,$rollbackSvc.State,$rollbackSvc.ExitCode,$rollbackSvc.ServiceSpecificExitCode,($rollbackSvc.ProcessId -ne 0))
    }
    $ciRecord=Get-Content -LiteralPath $ciPending -Raw|ConvertFrom-Json
    if($ciRecord.mode -cne 'expired-recovery' -or $ciRecord.intent -cne 'original-stopped-configuration-restored'){throw 'Corrective recovery journal not finalized to stopped state.'}
    if($ciRecord.failedIntent -notin @('verify-readiness','verify-pinned-terminal')){throw 'Corrective negative Apply did not reach trusted HTTPS verification.'}
    $ciActual=@((Get-ItemProperty -LiteralPath $ciRegistry -Name Environment).Environment)
    if($ciActual.Count -ne $ciExpired.Count -or @(Compare-Object $ciActual $ciExpired -CaseSensitive -SyncWindow 0).Count -ne 0 -or (Get-FileHash -LiteralPath $activationReceiptPath -Algorithm SHA256).Hash -ne $ciReceipt -or (Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash -ne $ciShortcut){throw 'Corrective rollback did not preserve original metadata.'}
    Assert-FirewallRule $httpsPort $remoteScope
    if((Get-CimInstance Win32_Service -Filter "Name='EsteriumPostgreSQL16'").ProcessId -ne $ciPg -or (Get-CimInstance Win32_Service -Filter "Name='EsteriumGarnet'").ProcessId -ne $ciGarnet){throw 'Corrective fixture changed dependency processes.'}
    $retryRefused=$false
    try{& $rotate @correctiveArgs -RecoverExpired | Out-Null}catch{$retryRefused=$_.Exception.Message -match 'Pending maintenance journal'}
    if(-not $retryRefused){throw 'Corrective retry was not blocked by pending journal.'}
    Write-Output 'PASS: native expired TLS admission, read-only PLAN, explicit Apply, untrusted replacement rollback, stopped state, pending journal, retry refusal and preserved dependencies.'
    # Fixture-only reconciliation after all negative assertions. The original
    # trusted lab identity is not the expired baseline; it was retained by CI
    # before injecting the expired pair. Never use this as a product recovery path.
    Set-ItemProperty -LiteralPath $ciRegistry -Name Environment -Value ([string[]]$ciOriginal) -ErrorAction Stop
    [IO.File]::Move($ciPending,(Join-Path (Split-Path -Parent $activationReceiptPath) ('lan-rotation-ci-reconciled-'+[Guid]::NewGuid().ToString('N')+'.json')))
    Start-Service EsteriumERP -ErrorAction Stop
    Wait-ERPReady $httpsPort 60
    Assert-AdminLogin $origin
    # Positive corrective acceptance, on the same guarded disposable CI VM.
    # Only an ephemeral fixture CA is trusted; never change revocation policy.
    $pkiDir=Join-Path $env:ProgramData 'Esterium\Secrets\CorrectiveTrustedCI'
    if(Test-Path -LiteralPath $pkiDir){throw 'Unexpected trusted fixture directory.'}
    [IO.Directory]::CreateDirectory($pkiDir)|Out-Null
    & icacls.exe $pkiDir '/inheritance:r' '/grant:r' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX' | Out-Null
    if($LASTEXITCODE -ne 0){throw 'Could not protect trusted fixture directory.'}
    $pkiExe=Join-Path $tempRoot 'corrective-pki-fixture.exe'
    $pkiSource=Join-Path $repo 'windows-setup\fixtures\expired-recovery-pki'
    $savedModule=$env:GO111MODULE
    Push-Location $pkiSource
    try{
        $env:GO111MODULE='off'
        & go test -count=1 .
        if($LASTEXITCODE -ne 0){throw 'CRL fixture unit tests failed.'}
        & go build -o $pkiExe .
        if($LASTEXITCODE -ne 0){throw 'CRL fixture build failed.'}
    }finally{
        if($null -eq $savedModule){Remove-Item Env:GO111MODULE -ErrorAction SilentlyContinue}else{$env:GO111MODULE=$savedModule}
        Pop-Location
    }
    $pkiProcess=Start-Process -FilePath $pkiExe -ArgumentList @('-dir',('"'+$pkiDir+'"'),'-host',$labHost) -PassThru -WindowStyle Hidden
    $pkiReady=Join-Path $pkiDir 'ready.json'
    $pkiUntil=[DateTime]::UtcNow.AddSeconds(20)
    $pkiReport=$null
    do {
        $pkiProcess.Refresh()
        if($pkiProcess.HasExited){throw 'CRL fixture exited before readiness.'}
        if(Test-Path -LiteralPath $pkiReady){
            # The producer may still be writing its create-new receipt.
            try{$pkiReport=Get-Content -LiteralPath $pkiReady -Raw -ErrorAction Stop|ConvertFrom-Json -ErrorAction Stop}catch{$pkiReport=$null}
            if($null -ne $pkiReport){break}
        }
        Start-Sleep -Milliseconds 100
    }while([DateTime]::UtcNow -lt $pkiUntil)
    if($null -eq $pkiReport){throw 'CRL fixture readiness timed out.'}
    if($pkiReport.host -cne $labHost -or $pkiReport.crlURL -cnotmatch '^http://127\.0\.0\.1:[0-9]{1,5}/issuer\.crl$'){throw 'Unexpected fixture receipt.'}
    $pkiRoot=Join-Path $pkiDir 'root.cer'
    $pkiRootPem=Join-Path $pkiDir 'root.pem'
    if((Get-FileHash -LiteralPath $pkiRoot -Algorithm SHA256).Hash -ine $pkiReport.rootDERSHA256 -or (Get-FileHash -LiteralPath $pkiRootPem -Algorithm SHA256).Hash -ine $pkiReport.rootFileSHA256){throw 'Fixture root pin mismatch.'}
    $crlCopy=Join-Path $tempRoot 'fixture-crl.der'
    $pkiUntil=[DateTime]::UtcNow.AddSeconds(20)
    $downloaded=$false
    do {
        try{Invoke-WebRequest -Uri $pkiReport.crlURL -MaximumRedirection 0 -TimeoutSec 3 -OutFile $crlCopy -ErrorAction Stop;$downloaded=$true}catch{Start-Sleep -Milliseconds 150}
    }while(!$downloaded -and [DateTime]::UtcNow -lt $pkiUntil)
    if(!$downloaded -or (Get-FileHash -LiteralPath $crlCopy -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath (Join-Path $pkiDir 'issuer.crl') -Algorithm SHA256).Hash){throw 'CRL retrieval or byte verification failed.'}
    $rootObject=[Security.Cryptography.X509Certificates.X509Certificate2]::new($pkiRoot)
    try{
        $candidateThumb=$rootObject.Thumbprint.ToUpperInvariant()
        if(Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$candidateThumb)){throw 'Fixture CA unexpectedly pre-trusted.'}
        $pkiTrustThumb=$candidateThumb
        Import-Certificate -FilePath $pkiRoot -CertStoreLocation 'Cert:\LocalMachine\Root' -ErrorAction Stop|Out-Null
        if(!(Test-Path -LiteralPath ('Cert:\LocalMachine\Root\'+$pkiTrustThumb))){throw 'Fixture CA trust installation failed.'}
    }finally{$rootObject.Dispose()}
    foreach($case in @(@{Name='good';Pin=$pkiReport.goodLeafSHA256;Revoked=$false},@{Name='revoked';Pin=$pkiReport.revokedLeafSHA256;Revoked=$true})){
        $leafPem=[IO.File]::ReadAllText((Join-Path $pkiDir ($case.Name+'.pem')))
        $leafDer=[Convert]::FromBase64String(($leafPem -replace '-----BEGIN CERTIFICATE-----|-----END CERTIFICATE-----|\s',''))
        $leaf=[Security.Cryptography.X509Certificates.X509Certificate2]::new($leafDer)
        $chain=[Security.Cryptography.X509Certificates.X509Chain]::new()
        try{
            if([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($leaf.RawData)) -ine $case.Pin){throw 'Fixture leaf pin mismatch.'}
            $chain.ChainPolicy.RevocationMode=[Security.Cryptography.X509Certificates.X509RevocationMode]::Online
            $chain.ChainPolicy.RevocationFlag=[Security.Cryptography.X509Certificates.X509RevocationFlag]::ExcludeRoot
            $chain.ChainPolicy.VerificationFlags=[Security.Cryptography.X509Certificates.X509VerificationFlags]::NoFlag
            $chain.ChainPolicy.UrlRetrievalTimeout=[TimeSpan]::FromSeconds(12)
            $valid=$chain.Build($leaf)
            $flags=[Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NoError
            foreach($status in $chain.ChainStatus){$flags=$flags -bor $status.Status}
            if($case.Revoked){
                if($valid -or $flags -ne [Security.Cryptography.X509Certificates.X509ChainStatusFlags]::Revoked){throw ('Native revocation classification differs: '+$flags)}
            }elseif(!$valid -or $flags -ne [Security.Cryptography.X509Certificates.X509ChainStatusFlags]::NoError){throw ('Native trusted chain failed: '+$flags)}
        }finally{$chain.Dispose();$leaf.Dispose()}
    }
    Write-Output 'PASS: Windows native online chain validation accepted valid leaf and rejected revoked leaf using signed CRL.'
    $positiveArgs=$correctiveArgs.Clone()
    $positiveArgs.NewCertificateFile=Join-Path $pkiDir 'good.pem'
    $positiveArgs.NewKeyFile=Join-Path $pkiDir 'good.key'
    $positiveArgs.ApprovedRootFile=$pkiRootPem
    $positiveArgs.NewLeafSHA256=[string]$pkiReport.goodLeafSHA256
    $positiveArgs.ApprovedRootFileSHA256=[string]$pkiReport.rootFileSHA256
    Stop-Service EsteriumERP -ErrorAction Stop
    (Get-Service EsteriumERP).WaitForStatus('Stopped',[TimeSpan]::FromSeconds(45))
    Set-ItemProperty -LiteralPath $ciRegistry -Name Environment -Value ([string[]]$ciExpired) -ErrorAction Stop
    $expiryStart=Get-Date
    try{Start-Service EsteriumERP -ErrorAction Stop}catch{}
    Wait-ExpiredFixtureQuiescent $expiryStart
    $positivePlan=@(& $rotate @positiveArgs -RecoverExpired) -join ' '
    if($positivePlan -notmatch 'PLAN: expired HTTPS recovery preflight passed'){throw 'Positive corrective PLAN failed.'}
    $receiptRoot=Split-Path -Parent $activationReceiptPath
    $priorCommits=@(Get-ChildItem -LiteralPath $receiptRoot -Filter 'lan-rotation-committed-*.json' -File|ForEach-Object Name)
    $positiveApply=@(& $rotate @positiveArgs -RecoverExpired -Apply -ConfirmMaintenance) -join ' '
    if($positiveApply -notmatch 'PASS: expired HTTPS recovery committed' -or (Test-Path -LiteralPath $ciPending) -or (Get-Service EsteriumERP).Status -ne 'Running'){throw 'Positive corrective Apply failed.'}
    $newCommits=@(Get-ChildItem -LiteralPath $receiptRoot -Filter 'lan-rotation-committed-*.json' -File|Where-Object {$_.Name -notin $priorCommits})
    if($newCommits.Count -ne 1){throw 'Expected one new committed corrective journal.'}
    $committedRecord=Get-Content -LiteralPath $newCommits[0].FullName -Raw|ConvertFrom-Json
    if($committedRecord.mode -cne 'expired-recovery' -or $committedRecord.intent -cne 'commit'){throw 'Corrective commit journal differs.'}
    $expectedPositive=@(foreach($entry in $ciExpired){
        if($entry.StartsWith('ESTERIUM_TLS_CERT_FILE=',[StringComparison]::Ordinal)){'ESTERIUM_TLS_CERT_FILE='+$positiveArgs.NewCertificateFile}
        elseif($entry.StartsWith('ESTERIUM_TLS_KEY_FILE=',[StringComparison]::Ordinal)){'ESTERIUM_TLS_KEY_FILE='+$positiveArgs.NewKeyFile}
        else{$entry}
    })
    $actualPositive=@((Get-ItemProperty -LiteralPath $ciRegistry -Name Environment).Environment)
    if($expectedPositive.Count -ne $actualPositive.Count -or @(Compare-Object $expectedPositive $actualPositive -CaseSensitive -SyncWindow 0).Count -ne 0 -or (Get-FileHash -LiteralPath $shortcut -Algorithm SHA256).Hash -ne $ciShortcut){throw 'Positive recovery changed unrelated configuration.'}
    Assert-FirewallRule $httpsPort $remoteScope
    if((Get-CimInstance Win32_Service -Filter "Name='EsteriumPostgreSQL16'").ProcessId -ne $ciPg -or (Get-CimInstance Win32_Service -Filter "Name='EsteriumGarnet'").ProcessId -ne $ciGarnet){throw 'Positive recovery changed dependency processes.'}
    Wait-ERPReady $httpsPort 60
    Assert-AdminLogin $origin
    $terminalTool=Join-Path $installedTools 'check-esterium-lan-terminal.ps1'
    & $terminalTool -ERPUrl $origin -ExpectedCertificateSHA256 $positiveArgs.NewLeafSHA256
    $wrongPinRefused=$false
    try{& $terminalTool -ERPUrl $origin -ExpectedCertificateSHA256 ('0'*64)|Out-Null}catch{$wrongPinRefused=$_.Exception.Message -match 'pin-mismatch'}
    if(!$wrongPinRefused){throw 'Recovered HTTPS terminal accepted wrong certificate pin.'}
    Write-Output 'PASS: signed native positive expired HTTPS recovery, committed journal, strict terminal pin, login, firewall and unchanged dependencies.'

    Write-Output 'Testing conservative app uninstall while retaining synthetic dependency data.'
    # The deliberately failed starts above can schedule SCM recovery actions
    # (restart after 5s/30s). In this disposable uninstall fixture only,
    # prevent a delayed automatic restart before performing a real stop.
    # Never bypass either signed uninstall helper's stopped-service checks.
    Set-Service -Name 'EsteriumERP' -StartupType Disabled -ErrorAction Stop
    Stop-Service -Name 'EsteriumERP' -Force -ErrorAction Stop
    (Get-Service -Name 'EsteriumERP').WaitForStatus([ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(45))
    $uninstallBaseline=Get-CimInstance Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction Stop
    if($uninstallBaseline.StartMode -ne 'Disabled' -or $uninstallBaseline.State -ne 'Stopped' -or $uninstallBaseline.ProcessId -ne 0){
        throw ('Disposable uninstall baseline refused: start={0}; state={1}; pid={2}' -f $uninstallBaseline.StartMode,$uninstallBaseline.State,$uninstallBaseline.ProcessId)
    }
    Write-Output 'PASS: disposable ERP uninstall baseline disabled, stopped, no process; signed removal checks remain active.'
    $uninstall = Join-Path $env:ProgramFiles 'EsteriumERP\tools\uninstall-esterium-local-app.ps1'
    $uninstallArgs = @{ InstallDir = (Join-Path $env:ProgramFiles 'EsteriumERP'); ApprovedManifestSHA256 = $manifestSHA256; TrustedPublisherThumbprint = $signerThumbprint; Apply = $true; ConfirmUninstall = $true }
    & $uninstall @uninstallArgs
    if ((Test-Path -LiteralPath (Join-Path $env:ProgramFiles 'EsteriumERP')) -or
        @(Get-CimInstance Win32_Service -Filter "Name='EsteriumERP'" -ErrorAction SilentlyContinue).Count -ne 0 -or
        @(Get-NetFirewallRule -Name 'EsteriumERP-HTTPS' -ErrorAction SilentlyContinue).Count -ne 0 -or
        (Test-Path -LiteralPath $shortcut)) { throw 'Conservative uninstall left its owned ERP service, rule, shortcut, or bundle behind.' }
    foreach ($preservedPath in @(
        (Join-Path $env:ProgramFiles 'PostgreSQL\16'),
        (Join-Path $env:ProgramFiles 'EsteriumGarnet'),
        (Join-Path $env:ProgramData 'Esterium\PostgresData\PG_VERSION'),
        (Join-Path $env:ProgramData 'Esterium\PostgresApplication\database-url.secret'),
        (Join-Path $env:ProgramData 'Esterium\GarnetConfig'),
        (Join-Path $env:ProgramData 'Esterium\Secrets')
    )) {
        if (-not (Test-Path -LiteralPath $preservedPath)) { throw ('Conservative uninstall removed preserved dependency/data material: {0}.' -f $preservedPath) }
    }
    foreach ($dependency in @('EsteriumPostgreSQL16', 'EsteriumGarnet')) {
        if ($null -eq (Get-Service -Name $dependency -ErrorAction SilentlyContinue)) { throw ('Conservative uninstall removed dependency service {0}.' -f $dependency) }
    }
    Write-Output 'PASS: uninstall removed the application and archived receipts while preserving PostgreSQL, Garnet, credentials, and SQL data.'
    Write-Output 'LIMIT: this disposable runner did not perform a Windows OS reboot, physical LAN pilot, external backup restore, vendor/peripheral acceptance, real SEFAZ transmission, or commercial signing.'
}
finally {
    Remove-Item Function:\global:Read-Host -Force -ErrorAction SilentlyContinue
    Remove-Variable LabPromptValues,LabAdminEmail,LabAdminPassword -Scope Global -Force -ErrorAction SilentlyContinue
    foreach ($serviceName in @('EsteriumERP', 'EsteriumGarnet', 'EsteriumPostgreSQL16')) {
        try {
            $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
            if ($service) {
                if ($service.Status -ne 'Stopped') { Stop-Service -Name $serviceName -Force -ErrorAction Stop }
                Set-Service -Name $serviceName -StartupType Disabled -ErrorAction SilentlyContinue
            }
        }
        catch { Write-Warning ('Could not stop disposable lab service ' + $serviceName + '; the hosted VM will be discarded.') }
    }
    if($null -ne $pkiProcess){
        try{$pkiProcess.Refresh();if(!$pkiProcess.HasExited){$pkiProcess.Kill();$null=$pkiProcess.WaitForExit(5000)}}finally{$pkiProcess.Dispose()}
    }
    if($pkiTrustThumb){
        $ownedRoot='Cert:\LocalMachine\Root\'+$pkiTrustThumb
        if(Test-Path -LiteralPath $ownedRoot){Remove-Item -LiteralPath $ownedRoot -Force -ErrorAction SilentlyContinue}
    }

    if ($httpsCertificate) {
        $httpsThumbprint = $httpsCertificate.Thumbprint.ToUpperInvariant()
        foreach ($store in @('Cert:\LocalMachine\My', 'Cert:\LocalMachine\Root', 'Cert:\LocalMachine\TrustedPublisher')) {
            $entry = Join-Path $store $httpsThumbprint
            if (Test-Path -LiteralPath $entry) { Remove-Item -LiteralPath $entry -Force -ErrorAction SilentlyContinue }
        }
    }
    if ($signer) {
        $signerThumbprint = $signer.Thumbprint.ToUpperInvariant()
        foreach ($store in @('Cert:\LocalMachine\My', 'Cert:\LocalMachine\Root', 'Cert:\LocalMachine\TrustedPublisher')) {
            $entry = Join-Path $store $signerThumbprint
            if (Test-Path -LiteralPath $entry) { Remove-Item -LiteralPath $entry -Force -ErrorAction SilentlyContinue }
        }
    }
    if ($hostOriginalLength -ge 0 -and $hostAppendBytes) {
        try {
            $stream = [IO.File]::Open($hostFile, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
            try { if ($stream.Length -eq ($hostOriginalLength + $hostAppendBytes.Length)) { $stream.SetLength($hostOriginalLength); $stream.Flush($true) } }
            finally { $stream.Dispose() }
        }
        catch { Write-Warning 'Hosted runner cleanup left its disposable hosts entry; the VM will be discarded after this job.' }
    }
    if ($tempRoot -and $tempRoot.StartsWith(([IO.Path]::GetFullPath($env:RUNNER_TEMP).TrimEnd('\') + '\'), [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $tempRoot)) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
