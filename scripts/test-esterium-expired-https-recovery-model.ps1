#requires -Version 5.1
# Model-level tests of actual corrective transaction AST. No real SCM, firewall,
# trust store, service, private keys, or installed files are accessed.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$source=Join-Path $PSScriptRoot 'rotate-esterium-lan-https.ps1'
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw 'Rotation parse failed.' }
foreach ($name in @('Assert-SameEnvironment','Set-RecoveryIntent','Try-RecordRollbackIntent','Get-BytesSHA256')) {
    $node=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true))
    if ($node.Count -ne 1) { throw 'Expected exactly one function.' }
    . ([scriptblock]::Create($node[0].Extent.Text))
}
$nodes=@($ast.FindAll({param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match "^\{\s*Set-RecoveryIntent 'stop-erp'"},$true))
if ($nodes.Count -ne 1) { throw 'Corrective transaction not uniquely found.' }
$transaction=[scriptblock]::Create($nodes[0].Extent.Text)

function Test-Transaction([string]$Case) {
    $receiptDir=Join-Path ([IO.Path]::GetTempPath()) ('esterium-expired-model-'+[guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($receiptDir)|Out-Null
    try {
        $RecoverExpired=$true
        $utf8=[Text.UTF8Encoding]::new($false)
        $journal=Join-Path $receiptDir 'lan-rotation-pending.json'
        $receiptFile=Join-Path $receiptDir 'installation-ready.json'
        $shortcut=Join-Path $receiptDir 'Esterium ERP.url'
        $authority='https://esterium.home.arpa:8443'
        $oldOrigin=$authority; $oldScope='192.168.1.0/24'; $newScope=$oldScope
        $install='synthetic';$ApprovedManifestSHA256='synthetic';$NewLeafSHA256='synthetic'
        $managed=@('APP_PUBLIC_URL','CORS_ALLOWED_ORIGINS','ESTERIUM_TLS_CERT_FILE','ESTERIUM_TLS_KEY_FILE')
        $old=@{APP_PUBLIC_URL=$authority;CORS_ALLOWED_ORIGINS=$authority;ESTERIUM_TLS_CERT_FILE='old-cert';ESTERIUM_TLS_KEY_FILE='old-key'}
        $next=$old.Clone();$next.ESTERIUM_TLS_CERT_FILE='new-cert';$next.ESTERIUM_TLS_KEY_FILE='new-key'
        $envBefore=$old.Clone();$envBefore['FISCAL_PROVIDER']='disabled'
        $receipt=[pscustomobject]@{trustedRemoteAddress=$oldScope;allowedOrigin=$authority;checkedUtc='original'}
        $receiptBefore=$utf8.GetBytes(($receipt|ConvertTo-Json -Compress))
        $shortcutBefore=$utf8.GetBytes('unchanged shortcut')
        [IO.File]::WriteAllBytes($receiptFile,$receiptBefore)
        [IO.File]::WriteAllBytes($shortcut,$shortcutBefore)
        $record=[ordered]@{mode='expired-recovery';intent='prepared';originalServiceState='Stopped'}
        [IO.File]::WriteAllBytes($journal,$utf8.GetBytes(($record|ConvertTo-Json)))
        $fresh=[pscustomobject]@{receiptSHA256=(Get-BytesSHA256 $receiptBefore);shortcutSHA256=(Get-BytesSHA256 $shortcutBefore)}
        $state=[pscustomobject]@{status='Stopped';env=$envBefore.Clone();starts=0;stops=0;ready=0;terminal=0;writes=0;failedJournal=$false}
        function Stop-ERP {$state.stops++;$state.status='Stopped'}
        function Start-ERP {$state.starts++;$state.status='Running';if($Case -eq 'startup'){throw 'synthetic startup failure'}}
        function Wait-Ready([string]$Origin) {$state.ready++;if($Case -in @('readiness','rollback-failure')){throw 'synthetic readiness failure'}}
        function Read-ManagedEnvironment {return $state.env.Clone()}
        function Set-ManagedEnvironment([hashtable]$Values) {
            $state.writes++
            if($Case -eq 'rollback-failure' -and $state.writes -gt 1){throw 'synthetic rollback failure'}
            foreach($name in $managed){$state.env[$name]=$Values[$name]}
            if($Case -eq 'partial-scm' -and $state.writes -eq 1){throw 'synthetic partial SCM failure'}
        }
        function Set-OwnedScope([string]$Scope){throw 'Corrective mode must not mutate firewall'}
        function Replace-Bytes([string]$Path,[byte[]]$Bytes){
            if($Path -notin @($journal,$receiptFile)){throw 'Unexpected file mutation'}
            if($Path -eq $journal -and $Case -eq 'journal-failure' -and $record.intent -eq 'verify-pinned-terminal'){$state.failedJournal=$true}
            if($Path -eq $journal -and $state.failedJournal){throw 'synthetic persistent journal failure'}
            [IO.File]::WriteAllBytes($Path,$Bytes)
        }
        $terminal={param($ERPUrl,$ExpectedCertificateSHA256) $state.terminal++;if($Case -eq 'terminal'){throw 'synthetic terminal failure'}}
        $baselineScript={
            param($InstallDir,$ReceiptDir,$ApprovedManifestSHA256)
            $report=[ordered]@{
                serviceState=$state.status;allowedOrigin=$authority;trustedRemoteAddress=$oldScope
                receiptSHA256=(Get-BytesSHA256 ([IO.File]::ReadAllBytes($receiptFile)))
                shortcutSHA256=(Get-BytesSHA256 ([IO.File]::ReadAllBytes($shortcut)))
            }
            if($Case -eq 'final-baseline' -and $state.status -eq 'Running'){$report.serviceState='Stopped'}
            $report|ConvertTo-Json -Compress
        }
        $failure=$null
        try {$result=@(& $transaction)}catch{$failure=$_.Exception.Message}
        if($Case -eq 'success'){
            if($failure -or $state.status -ne 'Running' -or $state.starts -ne 1 -or $state.terminal -ne 1 -or (Test-Path $journal) -or @(Get-ChildItem $receiptDir -Filter 'lan-rotation-committed-*.json').Count -ne 1){throw 'Commit assertion failed'}
            if($state.env.ESTERIUM_TLS_CERT_FILE -ne 'new-cert'){throw 'New configuration missing'}
        } else {
            if(!$failure -or $failure -notmatch '^RECOVERY_REQUIRED:' -or !(Test-Path $journal) -or $state.status -ne 'Stopped' -or $state.starts -gt 1){throw "Recovery assertion failed: $Case"}
            if($Case -ne 'rollback-failure'){
                Assert-SameEnvironment $envBefore $state.env
                if((Get-BytesSHA256 ([IO.File]::ReadAllBytes($receiptFile))) -ne $fresh.receiptSHA256){throw 'Original receipt not restored'}
            }
        }
        if((Get-BytesSHA256 ([IO.File]::ReadAllBytes($shortcut))) -ne $fresh.shortcutSHA256 -or $state.env.FISCAL_PROVIDER -ne 'disabled'){throw 'Unmanaged configuration changed'}
        'PASS '+$Case
    } finally {
        # Only our unique synthetic directory, never an installed path.
        Remove-Item -LiteralPath $receiptDir -Recurse -Force
    }
}
foreach($case in @('success','startup','readiness','terminal','partial-scm','journal-failure','rollback-failure','final-baseline')){Test-Transaction $case}
'MODEL_TRANSACTION_PASS=8'
