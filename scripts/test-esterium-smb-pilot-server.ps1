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
