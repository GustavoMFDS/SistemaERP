#requires -Version 5.1
# Synthetic evidence only: never execute the observer entry point or SMB cmdlets.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$f=Join-Path $PSScriptRoot 'inspect-esterium-smb-pilot-server.ps1'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($f,[ref]$t,[ref]$e)
if($e.Count){$e|ForEach-Object{$_.Message};throw 'Observer AST failed'}
$fn=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-PilotSmbOpenEvidence'},$true)
. ([scriptblock]::Create($fn.Extent.Text))
$baseOpen=@{Path='D:\Pilot\esterium-smb-pilot-0123456789abcdef0123456789abcdef.sentinel';ShareRelativePath='esterium-smb-pilot-0123456789abcdef0123456789abcdef.sentinel';SessionId=[uint64]77;ClientComputerName='CLIENT01';ClientUserName='SERVER01\backup';Encrypted=$true}
$baseSession=@{SessionId=[uint64]77;ClientComputerName='CLIENT01';ClientUserName='SERVER01\backup';Dialect='3.1.1'}
$cases=@(
    @{Allow=$true;O=@{};S=@{}},
    @{Allow=$false;O=@{Encrypted=$false};S=@{}},
    @{Allow=$false;O=@{ClientUserName='SERVER01\Guest'};S=@{}},
    @{Allow=$false;O=@{};S=@{ClientUserName='SERVER01\other'}},
    @{Allow=$false;O=@{ClientComputerName='OTHER'};S=@{}},
    @{Allow=$false;O=@{};S=@{SessionId=[uint64]78}},
    @{Allow=$false;O=@{Path='D:\Other\sentinel'};S=@{}},
    @{Allow=$false;O=@{ShareRelativePath='subdir\sentinel'};S=@{}},
    @{Allow=$false;O=@{};S=@{Dialect='2.1'}},
    @{Allow=$false;O=@{SessionId=[uint64]0};S=@{SessionId=[uint64]0}}
)
foreach($case in $cases){
    $o=$baseOpen.Clone();$ss=$baseSession.Clone()
    foreach($k in $case.O.Keys){$o[$k]=$case.O[$k]}
    foreach($k in $case.S.Keys){$ss[$k]=$case.S[$k]}
    $passed=$true
    try{Assert-PilotSmbOpenEvidence ([pscustomobject]$o) ([pscustomobject]$ss) $baseOpen.Path $baseOpen.ShareRelativePath 'CLIENT01' 'SERVER01\backup'}catch{$passed=$false}
    if($passed -ne $case.Allow){throw 'Synthetic SMB evidence policy mismatch'}
}
'PASS observer AST and ten synthetic correlation cases; no SMB command executed.'


foreach($name in @('Assert-PilotShareRules','Assert-PilotRootRules')){
    $fn=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    if(-not $fn){throw 'ACL policy helper missing'}
    . ([scriptblock]::Create($fn.Extent.Text))
}
$sid='S-1-5-21-1-2-3-1001'
$admin='S-1-5-32-544'
$system='S-1-5-18'
function ShareRule($s,$r,$t='Allow'){[pscustomobject]@{Sid=$s;Right=$r;Type=$t}}
$share=@((ShareRule $admin 'Full'),(ShareRule $sid 'Change'))
Assert-PilotShareRules $share $sid
foreach($rules in @(
    ,@($share+(ShareRule 'S-1-1-0' 'Read'))
    ,@((ShareRule $admin 'Full'),(ShareRule $sid 'Full'))
    ,@((ShareRule $admin 'Full'),(ShareRule $sid 'Read'))
    ,@($share+(ShareRule $sid 'Change'))
    ,@((ShareRule $admin 'Full'),(ShareRule $sid 'Change' 'Deny'))
    ,@((ShareRule $admin 'Full'))
)){
    $denied=$false
    try{Assert-PilotShareRules $rules $sid}catch{$denied=$true}
    if(-not $denied){throw 'Invalid share rule accepted'}
}
function NtfsRule($s,$rights,$inherit,$prop){
    [Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($s),$rights,$inherit,$prop,'Allow')
}
$rootRules=@(
    (NtfsRule $admin 'FullControl' 'ContainerInherit,ObjectInherit' 'None'),
    (NtfsRule $system 'FullControl' 'ContainerInherit,ObjectInherit' 'None'),
    (NtfsRule $sid 'ReadAndExecute,WriteData' 'None' 'None'),
    (NtfsRule $sid 'Modify' 'ObjectInherit' 'InheritOnly')
)
Assert-PilotRootRules $admin $true $rootRules $sid
foreach($case in @(
    @{Owner=$sid;Protected=$true;Rules=$rootRules},
    @{Owner=$admin;Protected=$false;Rules=$rootRules},
    @{Owner=$admin;Protected=$true;Rules=@($rootRules+(NtfsRule 'S-1-1-0' 'Read' 'None' 'None'))},
    @{Owner=$admin;Protected=$true;Rules=@($rootRules[0],$rootRules[1],(NtfsRule $sid 'Modify' 'None' 'None'),$rootRules[3])},
    @{Owner=$admin;Protected=$true;Rules=@($rootRules[0],$rootRules[1],$rootRules[2],(NtfsRule $sid 'Modify' 'ContainerInherit,ObjectInherit' 'InheritOnly'))},
    @{Owner=$admin;Protected=$true;Rules=@($rootRules[0],$rootRules[1],$rootRules[2])}
)){
    $denied=$false
    try{Assert-PilotRootRules $case.Owner $case.Protected $case.Rules $sid}catch{$denied=$true}
    if(-not $denied){throw 'Invalid NTFS rule accepted'}
}
'PASS: 14 synthetic share and NTFS ACL cases; no SMB or ACL change.'


$fn=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Assert-PilotAncestorRules'},$true)
if(-not $fn){throw 'Ancestor policy helper missing'}
. ([scriptblock]::Create($fn.Extent.Text))
$anc=@((NtfsRule $admin 'FullControl' 'ContainerInherit,ObjectInherit' 'None'),(NtfsRule $system 'FullControl' 'ContainerInherit,ObjectInherit' 'None'),(NtfsRule 'S-1-5-32-545' 'ReadAndExecute' 'None' 'None'))
Assert-PilotAncestorRules $admin $anc
Assert-PilotAncestorRules $system @($anc+(NtfsRule $sid 'WriteData' 'None' 'None'))
Assert-PilotAncestorRules $admin @($anc+(NtfsRule $sid 'Modify' 'ContainerInherit' 'InheritOnly'))
$denied=$false
try{Assert-PilotAncestorRules $sid $anc}catch{$denied=$true}
if(-not $denied){throw 'Untrusted ancestor owner accepted'}
foreach($right in @('Delete','DeleteSubdirectoriesAndFiles','ChangePermissions','TakeOwnership','WriteAttributes','WriteExtendedAttributes','FullControl')){
    $denied=$false
    try{Assert-PilotAncestorRules $admin @($anc+(NtfsRule $sid $right 'None' 'None'))}catch{$denied=$true}
    if(-not $denied){throw ('Unsafe ancestor right accepted: '+$right)}
}
foreach($right in @(0x10000000,0x40000000)){
    $generic=[pscustomobject]@{AccessControlType='Allow';PropagationFlags=[Security.AccessControl.PropagationFlags]::None;IdentityReference=[Security.Principal.SecurityIdentifier]::new($sid);FileSystemRights=$right}
    $denied=$false
    try{Assert-PilotAncestorRules $admin @($anc+$generic)}catch{$denied=$true}
    if(-not $denied){throw 'Unsafe generic ancestor right accepted'}
}
'PASS: 13 synthetic ancestor ACL cases; no SMB or ACL change.'
