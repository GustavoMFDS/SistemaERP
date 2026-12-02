#requires -Version 5.1
# No actual SMB access; exercise extracted pure helpers and refusal guard.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$f=Join-Path $PSScriptRoot 'invoke-esterium-smb-pilot-client.ps1'
$t=$null;$e=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($f,[ref]$t,[ref]$e)
if($e.Count){throw 'Pilot client AST failed'}
foreach($name in @('Get-PilotSentinelPath','Get-PilotStreamHash')){
    $fn=$ast.Find({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    if(-not $fn){throw 'Pilot helper absent'}
    . ([scriptblock]::Create($fn.Extent.Text))
}
$n='0123456789abcdef0123456789abcdef'
$cases=@(
    @{Server='SERVER01';Share='Pilot';Nonce=$n;Allow=$true},
    @{Server='CLIENT01';Share='Pilot';Nonce=$n;Allow=$false},
    @{Server='localhost';Share='Pilot';Nonce=$n;Allow=$false},
    @{Server='127.0.0.1';Share='Pilot';Nonce=$n;Allow=$false},
    @{Server='SERVER01';Share='C$';Nonce=$n;Allow=$false},
    @{Server='SERVER01';Share='..\Pilot';Nonce=$n;Allow=$false},
    @{Server='SERVER01';Share='Pilot\sub';Nonce=$n;Allow=$false},
    @{Server='SERVER01';Share='Pilot';Nonce=$n.ToUpperInvariant();Allow=$false},
    @{Server='SERVER01';Share='Pilot';Nonce='..\other';Allow=$false}
)
foreach($c in $cases){
    $allow=$true
    try{$actual=Get-PilotSentinelPath 'CLIENT01' $c.Server $c.Share $c.Nonce}catch{$allow=$false}
    if($allow -ne $c.Allow){throw 'Pilot path policy fixture mismatch'}
    if($allow -and $actual -cne ('\\SERVER01\Pilot\esterium-smb-pilot-'+$n+'.sentinel')){throw 'Unexpected pilot path'}
}
$bytes=[Text.Encoding]::UTF8.GetBytes('abc')
$mem=[IO.MemoryStream]::new($bytes,$false)
try{
    if((Get-PilotStreamHash $mem) -cne 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'){throw 'Hash mismatch'}
}finally{$mem.Dispose()}
foreach($len in @(0,4097)){
    $mem=[IO.MemoryStream]::new([byte[]]::new($len),$false)
    try{
        $denied=$false
        try{Get-PilotStreamHash $mem|Out-Null}catch{$denied=$true}
        if(-not $denied){throw 'Unbounded stream accepted'}
    }finally{$mem.Dispose()}
}
$denied=$false
try{& $f -ExpectedClient 'CLIENT01' -ExpectedServer 'SERVER01' -ShareName 'Pilot' -ExpectedClientAccountSid 'S-1-5-21-1-2-3-1001' -ApprovedRunnerSHA256 ('a'*64) -TrustedPublisherThumbprint ('b'*40) -Nonce $n}
catch{$denied=$_.Exception.Message -match 'requires explicit ExecutePilot'}
if(-not $denied){throw 'Explicit pilot guard failed'}
'PASS: 13 synthetic client path/hash/guard cases; no SMB access.'
