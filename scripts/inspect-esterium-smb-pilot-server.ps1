#requires -Version 5.1
<#
  Read-only observer on the independently approved Windows SMB server.
  Does not contact a remote computer, create files, grant rights, close
  sessions, or authorize backup. Not included in the production bundle.
#>
param(
    [Parameter(Mandatory=$true)][string]$ExpectedServer,
    [Parameter(Mandatory=$true)][string]$ExpectedClient,
    [Parameter(Mandatory=$true)][string]$ShareName,
    [Parameter(Mandatory=$true)][string]$ExpectedShareRoot,
    [Parameter(Mandatory=$true)][string]$ExpectedServerAccountSid,
    [Parameter(Mandatory=$true)][string]$Nonce
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
function Assert-PilotSmbOpenEvidence {
    param($OpenFile,$Session,[string]$ExpectedPath,[string]$ExpectedLeaf,[string]$Client,[string]$Account)
    if($null -eq $OpenFile -or $null -eq $Session){throw 'Pilot handle or session absent.'}
    if(-not [string]::Equals([string]$OpenFile.Path,$ExpectedPath,[StringComparison]::OrdinalIgnoreCase) -or
        -not [string]::Equals([string]$OpenFile.ShareRelativePath,$ExpectedLeaf,[StringComparison]::OrdinalIgnoreCase)){
        throw 'Pilot handle path differs.'
    }
    if([uint64]$OpenFile.SessionId -eq 0 -or [uint64]$OpenFile.SessionId -ne [uint64]$Session.SessionId){
        throw 'Pilot session correlation failed.'
    }
    foreach($record in @($OpenFile,$Session)){
        if(-not [string]::Equals([string]$record.ClientComputerName,$Client,[StringComparison]::OrdinalIgnoreCase) -or
            -not [string]::Equals([string]$record.ClientUserName,$Account,[StringComparison]::OrdinalIgnoreCase)){
            throw 'Pilot client or authenticated account differs.'
        }
    }
    if($OpenFile.Encrypted -ne $true -or [string]$Session.Dialect -notmatch '^3\.(0|00|02|0\.2|1\.1)$'){
        throw 'Pilot requires encrypted SMB 3.x.'
    }
}
if($env:OS -ne 'Windows_NT'){throw 'Pilot observer requires Windows.'}
if($ExpectedServer -notmatch '^[A-Za-z0-9-]{1,15}$' -or
    -not [string]::Equals($ExpectedServer,$env:COMPUTERNAME,[StringComparison]::OrdinalIgnoreCase)){
    throw 'Run on the explicitly approved SMB server.'
}
if($ExpectedClient -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$' -or
    $ExpectedClient -in @($ExpectedServer,'localhost','0.0.0.0') -or $ExpectedClient -match '^127\.'){
    throw 'Pilot requires a separately approved client.'
}
if($ShareName -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$' -or $Nonce -cnotmatch '^[a-f0-9]{32}$' -or
    $ExpectedServerAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or
    [long]$ExpectedServerAccountSid.Split('-')[-1] -lt 1000){
    throw 'Invalid pilot share, nonce or server account SID.'
}
if($ExpectedShareRoot -notmatch '^[A-Za-z]:\\[^\\]+' -or $ExpectedShareRoot.Substring(2).Contains(':') -or
    $ExpectedShareRoot -match '[\x00-\x1F*?"<>|/]' -or $ExpectedShareRoot -match '(?:^|\\)[^\\]*[. ](?:\\|$)' -or
    $ExpectedShareRoot.EndsWith('\') -or
    -not [string]::Equals([IO.Path]::GetFullPath($ExpectedShareRoot),$ExpectedShareRoot,[StringComparison]::OrdinalIgnoreCase)){
    throw 'Pilot share requires a canonical dedicated local directory.'
}
$id=[Security.Principal.WindowsIdentity]::GetCurrent()
try{
    if(-not ([Security.Principal.WindowsPrincipal]::new($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)){
        throw 'Pilot observer requires local server administration.'
    }
}finally{$id.Dispose()}
$account=Get-LocalUser -SID ([Security.Principal.SecurityIdentifier]::new($ExpectedServerAccountSid)) -ErrorAction Stop
if(-not $account.Enabled -or $account.PrincipalSource -ne 'Local'){throw 'Pilot server account is not enabled and local.'}
foreach($group in Get-LocalGroup -ErrorAction Stop){
    if($group.SID.Value -eq 'S-1-5-32-545'){continue}
    if(@(Get-LocalGroupMember -SID $group.SID -ErrorAction Stop|Where-Object {$_.SID.Value -eq $ExpectedServerAccountSid}).Count){
        throw 'Pilot server account has disallowed group membership.'
    }
}
$qualified=$env:COMPUTERNAME+'\'+$account.Name
$shares=@(Get-SmbShare -Name $ShareName -ErrorAction Stop)
if($shares.Count -ne 1 -or $shares[0].Special -or -not $shares[0].EncryptData -or
    -not [string]::Equals([string]$shares[0].Path,$ExpectedShareRoot,[StringComparison]::OrdinalIgnoreCase)){
    throw 'Pilot share is not the approved encrypted directory.'
}
$cursor=$ExpectedShareRoot
while($cursor){
    $item=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
    if(-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){
        throw 'Pilot share path has a reparse point or non-directory.'
    }
    $parent=Split-Path -Parent $cursor
    if(-not $parent -or $parent -eq $cursor){break}
    $cursor=$parent
}
$leaf='esterium-smb-pilot-'+$Nonce+'.sentinel'
$path=Join-Path $ExpectedShareRoot $leaf
$entry=Get-Item -LiteralPath $path -Force -ErrorAction Stop
if($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or $entry.Length -lt 1 -or $entry.Length -gt 4096){
    throw 'Pilot sentinel is not a bounded regular file.'
}
$opens=@(Get-SmbOpenFile -ErrorAction Stop|Where-Object {
    [string]::Equals([string]$_.Path,$path,[StringComparison]::OrdinalIgnoreCase)
})
if($opens.Count -ne 1){throw 'Pilot requires exactly one correlated open file handle.'}
$sessions=@(Get-SmbSession -SessionId $opens[0].SessionId -ErrorAction Stop)
if($sessions.Count -ne 1){throw 'Pilot requires exactly one matching SMB session.'}
Assert-PilotSmbOpenEvidence $opens[0] $sessions[0] $path $leaf $ExpectedClient $qualified
# No raw session IDs, names, paths, other clients or credentials in output.
Write-Output ('PASS: pilot server observed approved encrypted SMB handle and account; nonce='+$Nonce)
Write-Output 'LIMIT: observation only; independent share/NTFS ACL, distinct hardware, logoff/reboot, client token, hash and cleanup evidence still required.'
