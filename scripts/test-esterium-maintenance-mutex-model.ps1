#requires -Version 5.1
# Cross-process mutex contract using extracted source and a unique test name.
# Never invokes a maintenance entrypoint or touches installed ERP resources.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$files=@('rotate-esterium-lan-https.ps1','apply-esterium-app-update.ps1','repair-esterium-local-install.ps1','uninstall-esterium-local-app.ps1')
$admission=$null;$release=$null
foreach($file in $files){
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $file),[ref]$tokens,[ref]$errors)
    if($errors.Count){throw 'Invalid maintenance script.'}
    $nodes=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally -and $n.Body.Statements.Count -gt 0 -and $n.Body.Statements[0].Extent.Text -match '^if\s*\(\$Apply\)' -and $n.Finally.Extent.Text -match '\$maintenanceMutex\.Dispose\(\)'},$true))
    if($nodes.Count -ne 1){throw 'Expected one outer maintenance lock.'}
    $first=$nodes[0].Body.Statements[0]
    if($first -isnot [Management.Automation.Language.IfStatementAst] -or $first.Clauses[0].Item1.Extent.Text -cne '$Apply'){throw 'Expected Apply-only admission.'}
    $body=$first.Clauses[0].Item2.Statements
    if($body.Count -ne 7 -or $body[0].Extent.Text -notmatch 'maintenancePrincipal=' -or $body[1].Extent.Text -notmatch 'Administrator elevation required'){throw 'Unexpected maintenance admission shape.'}
    $source=($body | ForEach-Object {$_.Extent.Text}) -join [Environment]::NewLine
    $final=$nodes[0].Finally.Extent.Text
    if($null -eq $admission){$admission=$source;$release=$final;$modelBody=($body|Select-Object -Skip 2|ForEach-Object {$_.Extent.Text})-join [Environment]::NewLine}
    elseif($admission -cne $source -or $release -cne $final){throw 'Maintenance lock implementations differ.'}
}
'PASS identical Apply-only admission and release in four entrypoints'
$root=Join-Path ([IO.Path]::GetTempPath()) ('esterium-maintenance-model-'+[guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root)|Out-Null
$syntheticReceipt=Join-Path $root 'receipt'
[IO.Directory]::CreateDirectory($syntheticReceipt)|Out-Null
$mutexName='Local\EsteriumERP-test-'+[guid]::NewGuid().ToString('N')
$body=$modelBody.Replace('Global\EsteriumERP-LANRotation',$mutexName).Replace('Join-Path $env:ProgramData ''Esterium\Installation''','$syntheticReceipt')
if($body -match 'Global\\EsteriumERP-LANRotation|ProgramData'){throw 'Unsafe fixture source.'}
$invoke=[scriptblock]::Create('$maintenanceMutex=$null;$maintenanceHeld=$false;try { if($Apply){'+$body+'}; if($failBody){throw "synthetic body failure"}; "BODY" } finally '+$release)
function Assert-Refusal([string]$Pattern){
    $Apply=$true;$failBody=$false;$message=$null
    try{& $invoke|Out-Null}catch{$message=$_.Exception.Message}
    if(!$message -or $message -notmatch $Pattern){throw "Expected maintenance refusal; got $message"}
}
function Assert-Admission([bool]$Apply,[bool]$failBody){
    $message=$null;$result=$null
    try{$result=& $invoke}catch{$message=$_.Exception.Message}
    if($failBody){if($message -cne 'synthetic body failure'){throw 'Expected synthetic failure.'}}
    elseif($message -or $result -cne 'BODY'){throw "Expected admission; got $message"}
}
$keeper=[Threading.Mutex]::new($false,$mutexName)
$job=$null
try{
    $ready=Join-Path $root 'ready';$done=Join-Path $root 'done'
    $job=Start-Job -ScriptBlock {param($name,$ready,$done)
        $m=[Threading.Mutex]::new($false,$name)
        try{if(!$m.WaitOne(0)){throw 'child lock failed'};[IO.File]::WriteAllText($ready,'ready')
            $until=[DateTime]::UtcNow.AddSeconds(20)
            while(!(Test-Path -LiteralPath $done) -and [DateTime]::UtcNow -lt $until){Start-Sleep -Milliseconds 50}
            $m.ReleaseMutex()
        }finally{$m.Dispose()}
    } -ArgumentList $mutexName,$ready,$done
    $until=[DateTime]::UtcNow.AddSeconds(15)
    while(!(Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $until){Start-Sleep -Milliseconds 50}
    if(!(Test-Path -LiteralPath $ready)){throw 'Child did not acquire mutex.'}
    Assert-Refusal 'Another Esterium maintenance operation is active'
    Assert-Admission $false $false
    'PASS independent process excluded; read-only plan unaffected'
    [IO.File]::WriteAllText($done,'done')
    $null=Wait-Job $job -Timeout 10
    if($job.State -ne 'Completed'){throw 'Child did not release mutex.'}
    Receive-Job $job -ErrorAction Stop|Out-Null
    Assert-Admission $true $false
    'PASS admission after independent process release'
    foreach($name in @('lan-rotation-pending.json','app-update-pending.json')){
        $p=Join-Path $syntheticReceipt $name
        [IO.File]::WriteAllText($p,'synthetic')
        Assert-Refusal 'Pending maintenance requires reconciliation'
        Remove-Item -LiteralPath $p -Force
        Assert-Admission $true $false
        'PASS pending journal refusal and release: '+$name
    }
    Assert-Admission $true $true
    Assert-Admission $true $false
    $probe=Start-Job -ScriptBlock {param($name) $m=[Threading.Mutex]::new($false,$name);try{if(!$m.WaitOne(0)){throw 'mutex leaked'};$m.ReleaseMutex();'AVAILABLE'}finally{$m.Dispose()}} -ArgumentList $mutexName
    try{$null=Wait-Job $probe -Timeout 15;if($probe.State -ne 'Completed' -or (Receive-Job $probe -ErrorAction Stop) -cne 'AVAILABLE'){throw 'Independent process could not acquire mutex after failure.'}}finally{Remove-Job $probe -Force}
    'PASS release on transaction exception verified by independent process'
    # A child exits without releasing its mutex. The parent retains a handle
    # so Windows must report abandonment, not just create a new mutex.
    $abandoned=Start-Job -ScriptBlock {param($name)
        $m=[Threading.Mutex]::new($false,$name)
        if(!$m.WaitOne(0)){throw 'abandon fixture lock failed'}
        [Environment]::Exit(23)
    } -ArgumentList $mutexName
    try{
        $null=Wait-Job $abandoned -Timeout 15
        if($abandoned.State -notin @('Failed','Completed','Stopped')){throw 'Abandon fixture did not exit.'}
        Assert-Refusal 'Abandoned maintenance mutex'
        Assert-Admission $true $false
        'PASS abandoned mutex detected; acquisition released on refusal'
    }finally{Remove-Job $abandoned -Force}
    # With no other handle, a dead owner's mutex may cease to exist. The
    # persistent journal, not a kernel object, must block later admissions.
    foreach($name in @('lan-rotation-pending.json','app-update-pending.json')){
        $crashMutex='Local\EsteriumERP-crash-'+[guid]::NewGuid().ToString('N')
        $p=Join-Path $syntheticReceipt $name
        $crash=Start-Job -ScriptBlock {param($name,$path)
            $m=[Threading.Mutex]::new($false,$name)
            if(!$m.WaitOne(0)){throw 'crash fixture lock failed'}
            $bytes=[Text.Encoding]::UTF8.GetBytes('synthetic durable journal')
            $f=[IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None)
            try{$f.Write($bytes,0,$bytes.Length);$f.Flush($true)}finally{$f.Dispose()}
            [Environment]::Exit(24)
        } -ArgumentList $crashMutex,$p
        try{
            $null=Wait-Job $crash -Timeout 15
            if($crash.State -notin @('Failed','Completed','Stopped') -or !(Test-Path -LiteralPath $p)){throw 'Crash fixture did not persist journal.'}
            $crashBody=$body.Replace($mutexName,$crashMutex)
            $invoke=[scriptblock]::Create('$maintenanceMutex=$null;$maintenanceHeld=$false;try { if($Apply){'+$crashBody+'}; if($failBody){throw "synthetic body failure"}; "BODY" } finally '+$release)
            Assert-Refusal 'Pending maintenance requires reconciliation'
            Assert-Refusal 'Pending maintenance requires reconciliation'
            if([IO.File]::ReadAllText($p) -cne 'synthetic durable journal'){throw 'Pending evidence modified.'}
            'PASS persisted journal blocks repeated admission after abrupt exit: '+$name
        }finally{Remove-Job $crash -Force; if(Test-Path -LiteralPath $p){Remove-Item -LiteralPath $p -Force}}
    }
}finally{
    if($null -ne $job){if($job.State -eq 'Running'){Stop-Job $job};Remove-Job $job -Force}
    $keeper.Dispose()
    Remove-Item -LiteralPath $root -Recurse -Force
}
'MAINTENANCE_MUTEX_MODEL_PASS=9'
