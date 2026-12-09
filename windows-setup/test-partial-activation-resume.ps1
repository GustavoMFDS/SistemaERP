#requires -Version 5.1
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.ServiceProcess
$path=Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\resume-esterium-partial-activation.ps1'
$t=$null;$e=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($path,[ref]$t,[ref]$e)
if($e.Count){throw 'Activation AST invalid.'}
$originFunction=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-ApprovedLabOrigin'},$true))
if($originFunction.Count -ne 1){throw 'Origin gate missing or ambiguous.'}
. ([scriptblock]::Create($originFunction[0].Extent.Text))
function Test-Origin([string]$approved,[string]$public,[string]$cors,[bool]$accepted){
    $actual=$null;$failure=$null
    try{$actual=Get-ApprovedLabOrigin $approved @{APP_PUBLIC_URL=$public;CORS_ALLOWED_ORIGINS=$cors}}catch{$failure=$_.Exception.Message}
    if($accepted){
        if($failure -or $actual -cne $approved){throw 'Approved origin did not survive gate.'}
    }elseif($null -ne $actual -or $failure -cnotin @('Unapproved lab origin.','Original lab origin mismatch.')){
        throw 'Unapproved origin was not refused.'
    }
}
$ip='https://10.0.2.15:8443';$dns='https://erp-lab295.invalid:8443'
Test-Origin $ip $ip $ip $true
Test-Origin $dns $dns $dns $true
Test-Origin $dns $ip $ip $false
Test-Origin $dns $dns $ip $false
Test-Origin $ip $dns $dns $false
Test-Origin $dns '' $dns $false
Test-Origin $dns $dns '' $false
foreach($bad in @('https://other.invalid:8443','http://erp-lab295.invalid:8443','https://erp-lab295.invalid:8444','https://erp-lab295.invalid:8443/','https://user@erp-lab295.invalid:8443','https://ERP-LAB295.invalid:8443','https://erp-lab295.invalid:8443?x=1')){
    Test-Origin $bad $bad $bad $false
}
Write-Output 'PASS: 14 explicit origin acceptance/refusal cases; no service changes.'
$statements=@($ast.EndBlock.Statements)
$start=-1
for($i=0;$i -lt $statements.Count;$i++){
    if($statements[$i].Extent.Text -ceq '$inspection=@(& $inspector @inspectArgs -Inspect)'){$start=$i;break}
}
if($start -lt 0){throw 'Activation block missing.'}
$run=[scriptblock]::Create(($statements[$start..($statements.Count-1)]|ForEach-Object {$_.Extent.Text}) -join [Environment]::NewLine)
function Test-Case([string]$scenario,[string]$expected){
    $names=@('EsteriumERP','EsteriumGarnet','EsteriumPostgreSQL16')
    $state=@{}
    foreach($name in $names){$state[$name]=@{mode='Disabled';status='Stopped'}}
    $counts=@{probe=0;activation=0;mutation=0}
    $receipts=@{probe=$false;activation=$false}
    $inspector='Invoke-FixtureInspector';$inspectArgs=@{}
    $probe='Invoke-FixtureProbe';$activation='Invoke-FixtureActivation';$argsForOriginal=@{}
    $readiness='C:\synthetic-readiness';$installed='C:\synthetic-installation'
    function Invoke-FixtureInspector{
        if($scenario -eq 'inspection-error'){throw 'ADMIN_INDETERMINATE: synthetic inspection failed'}
        if($scenario -eq 'absent'){'ADMIN_ABSENT'}
        elseif($scenario -eq 'indeterminate'){'ADMIN_INDETERMINATE'}
        elseif($scenario -eq 'unexpected-status'){'ADMIN_UNKNOWN'}
        else{'ADMIN_COMMITTED'}
        if($scenario -ne 'missing-cleanup-proof'){
            'PASS: all three services stopped and disabled; no recovery approval granted.'
        }
        if($scenario -eq 'extra-output'){'unexpected extra output'}
    }
    function Assert-ServiceState($Name,$StateName,$Mode){
        if($state[$Name].status -ne $StateName -or $state[$Name].mode -ne $Mode){throw 'Synthetic unsafe state.'}
    }
    function Assert-FreePorts{
        foreach($name in $names){if($state[$name].status -ne 'Stopped'){throw 'Synthetic occupied port.'}}
    }
    function Set-Service($Name,$StartupType){
        $counts.mutation++
        if($scenario -eq 'cleanup-failure' -and $Name -eq 'EsteriumERP' -and $StartupType -eq 'Disabled'){throw 'Synthetic cleanup failure.'}
        $state[$Name].mode=$StartupType
    }
    function Get-Service($Name){
        $s=[pscustomobject]@{Status=$state[$Name].status}
        $s|Add-Member ScriptMethod WaitForStatus {param($a,$b)}
        return $s
    }
    function Stop-Service($Name){$state[$Name].status='Stopped'}
    function Test-Path($LiteralPath,$PathType){
        if($LiteralPath.EndsWith('probe-result.json')){return $receipts.probe}
        if($LiteralPath.EndsWith('installation-ready.json')){return $receipts.activation}
        throw 'Unexpected fixture path.'
    }
    function Invoke-FixtureProbe{
        $counts.probe++
        if($state['EsteriumERP'].mode -ne 'Manual'){throw 'Expected manual ERP.'}
        if($scenario -in @('probe-failure','cleanup-failure')){throw 'Synthetic delegate failure.'}
        if($scenario -ne 'missing-probe-receipt'){$receipts.probe=$true}
    }
    function Invoke-FixtureActivation{
        $counts.activation++
        if(-not $receipts.probe){throw 'Activation before receipt.'}
        foreach($name in $names){$state[$name].mode='Auto';$state[$name].status='Running'}
        if($scenario -eq 'https-failure'){throw 'Synthetic HTTPS failure.'}
        if($scenario -ne 'missing-activation-receipt'){$receipts.activation=$true}
    }
    $actual=''
    try{$actual=@(& $run) -join '|'}catch{$actual=$_.Exception.Message}
    if(-not $actual.StartsWith($expected)){throw ('Unexpected result for '+$scenario+': '+$actual)}
    if($scenario -in @('absent','indeterminate','unexpected-status','missing-cleanup-proof','extra-output','inspection-error') -and
        ($counts.mutation -ne 0 -or $counts.probe -ne 0 -or $counts.activation -ne 0)){
        throw 'Admin gate did not prevent mutation.'
    }
    if($scenario -in @('probe-failure','cleanup-failure','missing-probe-receipt') -and $counts.activation -ne 0){throw 'Activation ran without probe evidence.'}
    if($scenario -eq 'success'){
        foreach($name in $names){Assert-ServiceState $name 'Running' 'Auto'}
        if($counts.probe -ne 1 -or $counts.activation -ne 1){throw 'Delegate invoked multiple times.'}
    }elseif($scenario -ne 'cleanup-failure'){
        foreach($name in $names){Assert-ServiceState $name 'Stopped' 'Disabled'}
    }
}
Test-Case 'success' 'PASS: original signed probe'
Test-Case 'absent' 'ACTIVATION_REFUSED_ADMIN_NOT_COMMITTED'
Test-Case 'indeterminate' 'ACTIVATION_REFUSED_ADMIN_NOT_COMMITTED'
Test-Case 'unexpected-status' 'ACTIVATION_REFUSED_ADMIN_NOT_COMMITTED'
Test-Case 'missing-cleanup-proof' 'ACTIVATION_REFUSED_ADMIN_NOT_COMMITTED'
Test-Case 'extra-output' 'ACTIVATION_REFUSED_ADMIN_NOT_COMMITTED'
Test-Case 'inspection-error' 'ADMIN_INDETERMINATE:'
Test-Case 'probe-failure' 'ACTIVATION_PROBE_FAILED:'
Test-Case 'missing-probe-receipt' 'ACTIVATION_PROBE_FAILED:'
Test-Case 'https-failure' 'ACTIVATION_HTTPS_FAILED:'
Test-Case 'missing-activation-receipt' 'ACTIVATION_POSTCHECK_FAILED:'
Test-Case 'cleanup-failure' 'ACTIVATION_CLEANUP_FAILED:'
Write-Output 'PASS: 12 simulated activation gates and cleanup cases; no real services changed.'
