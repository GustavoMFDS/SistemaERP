#requires -Version 5.1
# Pilot-only, not in production bundle. No credentials, mappings or database.
# Independent technician approval of machines, ACL, installed runner and script required.
param(
    [Parameter(Mandatory=$true)][string]$ExpectedClient,
    [Parameter(Mandatory=$true)][string]$ExpectedServer,
    [Parameter(Mandatory=$true)][string]$ShareName,
    [Parameter(Mandatory=$true)][string]$ExpectedClientAccountSid,
    [Parameter(Mandatory=$true)][string]$ApprovedRunnerSHA256,
    [Parameter(Mandatory=$true)][string]$TrustedPublisherThumbprint,
    [Parameter(Mandatory=$true)][string]$Nonce,
    [ValidateRange(15,120)][int]$ObservationSeconds=60,
    [switch]$ExecutePilot
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
function Get-PilotSentinelPath {
    param([string]$Client,[string]$Server,[string]$Share,[string]$Attempt)
    if($Client -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' -or
        $Server -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,14}$' -or
        $Server -in @($Client,'localhost') -or $Server -match '^[0-9]+$'){
        throw 'Pilot requires distinct explicit computer names.'
    }
    if($Share -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$' -or
        $Attempt -cnotmatch '^[a-f0-9]{32}$'){throw 'Invalid pilot share or nonce.'}
    return ('\\'+$Server+'\'+$Share+'\esterium-smb-pilot-'+$Attempt+'.sentinel')
}
function Get-PilotStreamHash {
    param([IO.Stream]$Stream)
    if(-not $Stream.CanRead -or -not $Stream.CanSeek -or $Stream.Length -lt 1 -or $Stream.Length -gt 4096){
        throw 'Pilot stream not bounded and readable.'
    }
    $Stream.Position=0
    $sha=[Security.Cryptography.SHA256]::Create()
    try{return ([BitConverter]::ToString($sha.ComputeHash($Stream))).Replace('-','').ToLowerInvariant()}
    finally{$sha.Dispose()}
}
if(-not $ExecutePilot){throw 'Pilot requires explicit ExecutePilot; no network was accessed.'}
if($env:OS -ne 'Windows_NT' -or
    -not [string]::Equals($ExpectedClient,$env:COMPUTERNAME,[StringComparison]::OrdinalIgnoreCase)){
    throw 'Run only on the approved Windows pilot client.'
}
$path=Get-PilotSentinelPath $ExpectedClient $ExpectedServer $ShareName $Nonce
if($ExpectedClientAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or
    [long]$ExpectedClientAccountSid.Split('-')[-1] -lt 1000 -or
    $ApprovedRunnerSHA256 -cnotmatch '^[a-fA-F0-9]{64}$' -or
    $TrustedPublisherThumbprint -cnotmatch '^[a-fA-F0-9]{40}$'){
    throw 'Pilot requires explicit dedicated SID and independent runner approval.'
}
# Administrator independently checks full installed bundle and pilot script
# before creating manual task. No caller-selected helper.
$runner=Join-Path $env:ProgramFiles 'EsteriumERP\tools\run-esterium-scheduled-backup.ps1'
$cursor=$runner
while($cursor){
    $entry=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
    if(($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){throw 'Pilot runner path contains a reparse point.'}
    $parent=Split-Path -Parent $cursor
    if(-not $parent -or $parent -eq $cursor){break}
    $cursor=$parent
}
if((Get-FileHash -LiteralPath $runner -Algorithm SHA256).Hash -cne $ApprovedRunnerSHA256.ToUpperInvariant()){
    throw 'Pilot runner hash differs from independent approval.'
}
$sig=Get-AuthenticodeSignature -LiteralPath $runner
if($sig.Status -ne [Management.Automation.SignatureStatus]::Valid -or $null -eq $sig.SignerCertificate -or
    $sig.SignerCertificate.Thumbprint.ToUpperInvariant() -cne $TrustedPublisherThumbprint.ToUpperInvariant()){
    throw 'Pilot runner publisher differs from independent approval.'
}
$identityArgs=@{ConfigFile=(Join-Path $env:ProgramFiles 'EsteriumERP\never-created-pilot-config.json');BackupAccountSid=$ExpectedClientAccountSid;CheckOnly=$true;CheckRuntimeIdentity=$true}
$identity=@(& $runner @identityArgs)-join ' '
if($identity -cnotmatch '^PASS: dedicated runtime identity probe;'){throw 'Pilot requires the approved real Batch token.'}
# No explicit credential injection; actual server identity and route must be
# independently observed. UNC alone does not prove physical independence.
$payload=[Text.Encoding]::UTF8.GetBytes(('Esterium inert SMB pilot '+$Nonce))
$source=[IO.MemoryStream]::new($payload,$false)
try{$expectedHash=Get-PilotStreamHash $source}finally{$source.Dispose()}
$stage='create'
$stream=$null
try{
    # CreateNew + handle-bound DeleteOnClose avoids deleting a preexisting
    # or substituted path. Real SMB compatibility still requires pilot.
    $stream=[IO.FileStream]::new($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,
        [IO.FileShare]::Read,4096,[IO.FileOptions]::DeleteOnClose)
    $stage='write'
    $stream.Write($payload,0,$payload.Length)
    $stream.Flush($true)
    $stage='readback'
    if((Get-PilotStreamHash $stream) -cne $expectedHash){throw 'Pilot sentinel hash mismatch.'}
    Write-Output ('OBSERVE: nonce='+$Nonce+' sha256='+$expectedHash+' utc='+[DateTime]::UtcNow.ToString('o'))
    $stage='observe'
    Start-Sleep -Seconds $ObservationSeconds
    if((Get-PilotStreamHash $stream) -cne $expectedHash){throw 'Pilot sentinel changed during observation.'}
    $stage='close'
    $stream.Dispose()
    $stream=$null
    $stage='absence'
    $absent=$false
    try{[IO.File]::GetAttributes($path)|Out-Null}catch [IO.FileNotFoundException]{$absent=$true}
    if(-not $absent){throw 'Pilot sentinel cleanup not confirmed.'}
    Write-Output ('PASS: client sentinel create/flush/readback/handle cleanup; nonce='+$Nonce+' sha256='+$expectedHash)
    Write-Output 'LIMIT: client-only result; server session, approved ACL, independent machines and persistence evidence required.'
}catch{
    $cause=$_.Exception
    while($cause.InnerException){$cause=$cause.InnerException}
    throw ('Pilot client failed; stage='+$stage+' code='+($cause.HResult -band 0xffff))
}finally{
    if($null -ne $stream){$stream.Dispose()}
}
