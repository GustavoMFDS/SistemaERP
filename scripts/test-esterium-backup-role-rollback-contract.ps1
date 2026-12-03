#requires -Version 5.1
# Pure contract test: no database, process launch, or real credential input.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$path=Join-Path $PSScriptRoot 'enable-esterium-backup-role.ps1'
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$tokens,[ref]$errors)
if(@($errors).Count){throw 'Maintenance parse failure.'}
$nodes=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Undo-OwnActivation'},$true))
if($nodes.Count -ne 1){throw 'Rollback helper inventory mismatch.'}
. ([scriptblock]::Create($nodes[0].Extent.Text))
$lockedPrefix='SYNTHETIC_PREFIX'
$script:calls=0
$script:result='RESTORED_NOLOGIN'
$script:transportFailure=$false
function Invoke-ProtectedPsql([bool]$Admin,[byte[]]$AdminBytes,[string]$Before,[byte[]]$NewSecret,[string]$After,[string]$Passfile){
    $script:calls++
    if(-not $Admin -or $AdminBytes.Length -ne 3 -or $Before -notlike 'SYNTHETIC_PREFIX*' -or
       $Before -notmatch '123::oid' -or $NewSecret -or $After -ne '' -or $Passfile -cne 'NUL'){
        throw 'Rollback transport contract mismatch.'
    }
    if($script:transportFailure){throw 'Synthetic transport failure.'}
    [pscustomobject]@{Code=0;Lines=@($script:result)}
}
function Assert-OnlyResult($Result,[string]$Expected){
    if($Result.Code -ne 0 -or $Result.Lines.Count -ne 1 -or $Result.Lines[0] -cne $Expected){throw 'Unexpected synthetic result.'}
}
$fixture=[byte[]]@(1,2,3)
$marker='MARK|123|'+('a'*64)
if(Undo-OwnActivation 'invalid' $fixture){throw 'Invalid marker accepted.'}
if($script:calls -ne 0){throw 'Invalid marker invoked transport.'}
'PASS: invalid marker rejected without transport.'
if(-not (Undo-OwnActivation $marker $fixture) -or $script:calls -ne 1){throw 'Valid rollback contract rejected.'}
'PASS: valid marker uses explicit isolated transport arguments.'
$script:result='UNEXPECTED'
if(Undo-OwnActivation $marker $fixture){throw 'Unexpected result accepted.'}
'PASS: unexpected result rejected.'
$script:transportFailure=$true
if(Undo-OwnActivation $marker $fixture){throw 'Transport failure accepted.'}
'PASS: transport failure rejected.'
