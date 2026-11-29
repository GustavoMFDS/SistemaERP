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
    [Parameter(Mandatory=$true)][string]$Nonce,
    [switch]$PreflightOnly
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
function Assert-PilotShareRules {
    param([object[]]$Rules,[string]$ApprovedSid)
    $seen=@{}
    foreach($rule in $Rules){
        $sid=[string]$rule.Sid
        if($seen.ContainsKey($sid) -or $rule.Type -cne 'Allow'){throw 'Pilot share ACL is ambiguous or denied.'}
        $seen[$sid]=$true
        if($sid -eq $ApprovedSid){
            if($rule.Right -cne 'Change'){throw 'Pilot account requires Change only at share level.'}
        }elseif($sid -in @('S-1-5-18','S-1-5-32-544')){
            if($rule.Right -cne 'Full'){throw 'Pilot share administrative ACE differs.'}
        }else{throw 'Pilot share grants an unapproved SID.'}
    }
    if(-not $seen.ContainsKey($ApprovedSid) -or -not $seen.ContainsKey('S-1-5-32-544')){
        throw 'Pilot share missing approved account or Administrators.'
    }
}
function Assert-PilotAncestorRules {
    param([string]$Owner,[object[]]$Rules)
    $trusted=@('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    if($Owner -notin $trusted){throw 'Pilot ancestor owner is unapproved.'}
    # Protect the existing directory and its child from replacement;
    # unrelated sibling creation alone does not imply replacement rights.
    $danger=[int]([Security.AccessControl.FileSystemRights]'Delete,DeleteSubdirectoriesAndFiles,ChangePermissions,TakeOwnership,WriteAttributes,WriteExtendedAttributes')
    # Generic All or Write must not bypass the specific-rights check.
    $danger=$danger -bor 0x50000000
    foreach($rule in $Rules){
        if($rule.AccessControlType -ne 'Allow'){continue}
        if(($rule.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0){continue}
        if($rule.IdentityReference.Value -notin $trusted -and ([int]$rule.FileSystemRights -band $danger) -ne 0){
            throw 'Pilot ancestor permits replacement or metadata changes by an unapproved identity.'
        }
    }
}
function Assert-PilotRootRules {
    param([string]$Owner,[bool]$Protected,[object[]]$Rules,[string]$ApprovedSid)
    if($Owner -notin @('S-1-5-18','S-1-5-32-544') -or -not $Protected){
        throw 'Pilot NTFS root owner or protection differs.'
    }
    $trusted=@{}
    $root=$false
    $child=$false
    $sync=[int][Security.AccessControl.FileSystemRights]::Synchronize
    $rootMask=[int]([Security.AccessControl.FileSystemRights]'ReadAndExecute,WriteData')
    $fileMask=[int][Security.AccessControl.FileSystemRights]::Modify
    foreach($rule in $Rules){
        if($rule.IsInherited -or $rule.AccessControlType -ne 'Allow'){throw 'Pilot NTFS root has ambiguous inheritance or deny.'}
        $sid=$rule.IdentityReference.Value
        $mask=[int]$rule.FileSystemRights
        if($sid -in @('S-1-5-18','S-1-5-32-544')){
            if($trusted.ContainsKey($sid) -or $mask -ne [int][Security.AccessControl.FileSystemRights]::FullControl -or
                $rule.InheritanceFlags -ne 'ContainerInherit,ObjectInherit' -or $rule.PropagationFlags -ne 'None'){
                throw 'Pilot NTFS administrative ACE differs.'
            }
            $trusted[$sid]=$true
        }elseif($sid -eq $ApprovedSid){
            if($rule.InheritanceFlags -eq 'None' -and $rule.PropagationFlags -eq 'None' -and
                ($mask -band (-bnot $sync)) -eq ($rootMask -band (-bnot $sync)) -and -not $root){
                $root=$true
            }elseif($rule.InheritanceFlags -eq 'ObjectInherit' -and $rule.PropagationFlags -eq 'InheritOnly' -and
                ($mask -band (-bnot $sync)) -eq ($fileMask -band (-bnot $sync)) -and -not $child){
                $child=$true
            }else{throw 'Pilot NTFS dedicated ACE exceeds or differs from approved rights.'}
        }else{throw 'Pilot NTFS root grants an unapproved SID.'}
    }
    if(-not $root -or -not $child -or -not $trusted.ContainsKey('S-1-5-18') -or -not $trusted.ContainsKey('S-1-5-32-544')){
        throw 'Pilot NTFS root lacks required ACEs.'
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
$shareRules=@(Get-SmbShareAccess -Name $ShareName -ScopeName $shares[0].ScopeName -ErrorAction Stop|ForEach-Object {
    $sid=[string]$_.AccountName
    if($sid -notmatch '^S-1-'){
        $sid=([Security.Principal.NTAccount]::new($sid)).Translate([Security.Principal.SecurityIdentifier]).Value
    }
    [pscustomobject]@{Sid=$sid;Type=[string]$_.AccessControlType;Right=[string]$_.AccessRight}
})
Assert-PilotShareRules $shareRules $ExpectedServerAccountSid
$cursor=$ExpectedShareRoot
while($cursor){
    $item=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
    if(-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0){
        throw 'Pilot share path has a reparse point or non-directory.'
    }
    if(-not [string]::Equals($cursor,$ExpectedShareRoot,[StringComparison]::OrdinalIgnoreCase)){
        $ancestorAcl=Get-Acl -LiteralPath $cursor -ErrorAction Stop
        Assert-PilotAncestorRules ($ancestorAcl.GetOwner([Security.Principal.SecurityIdentifier]).Value) @($ancestorAcl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier]))
    }
    $parent=Split-Path -Parent $cursor
    if(-not $parent -or $parent -eq $cursor){break}
    $cursor=$parent
}
$acl=Get-Acl -LiteralPath $ExpectedShareRoot -ErrorAction Stop
Assert-PilotRootRules ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value) $acl.AreAccessRulesProtected @($acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) $ExpectedServerAccountSid
if($PreflightOnly){
    if(@(Get-ChildItem -LiteralPath $ExpectedShareRoot -Force -ErrorAction Stop|Select-Object -First 1).Count){
        throw 'Pilot preflight requires an empty dedicated share directory.'
    }
    Write-Output ('PASS: pilot share, NTFS root and ancestor ACL preflight; nonce='+$Nonce)
    Write-Output 'LIMIT: effective access, distinct hardware, live session and persistence still require independent evidence.'
    return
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
Write-Output 'LIMIT: observation only; effective access, distinct hardware, logoff/reboot, client token, hash and cleanup evidence still required.'
