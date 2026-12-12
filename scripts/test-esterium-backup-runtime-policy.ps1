#requires -Version 5.1
# Pure policy fixtures. No SMB cmdlet, path, account, task or service is accessed.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$runner = Join-Path $PSScriptRoot 'run-esterium-scheduled-backup.ps1'
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$parseErrors)
if ($parseErrors.Count) { throw 'Dedicated backup runtime has PowerShell syntax errors.' }
foreach ($name in @('Get-DedicatedBackupSmbTarget', 'Initialize-DedicatedBackupSmbProbe', 'Assert-DedicatedBackupSmbConnection')) {
    $definition = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $false)
    if (-not $definition) { throw "Expected backup runtime policy function: $name" }
    . ([scriptblock]::Create($definition.Extent.Text))
}
Initialize-DedicatedBackupSmbProbe

function Assert-Refused([scriptblock]$Operation, [string]$Label) {
    try { & $Operation | Out-Null }
    catch { return }
    throw "Backup runtime policy accepted $Label."
}

$computer = 'ERP-LAB'
$target = Get-DedicatedBackupSmbTarget '\\BACKUP-PC\Esterium_Backup' $computer
if ($target.Path -cne '\\BACKUP-PC\Esterium_Backup' -or
    $target.Server -cne 'BACKUP-PC' -or $target.Share -cne 'Esterium_Backup') {
    throw 'Backup runtime changed the approved SMB destination.'
}
foreach ($path in @(
    '\\ERP-LAB\backup', '\\localhost\backup', '\\192.0.2.12\backup',
    '\\backup-pc.invalid\backup', '\\BACKUP-PC\C$', '\\BACKUP-PC\backup\subfolder',
    '\\BACKUP-PC\backup\', '\\BACKUP-PC\..', '\\12345\backup'
)) {
    Assert-Refused { Get-DedicatedBackupSmbTarget $path $computer } $path
}

$identity = 'ERP-LAB\esteriumbackup'
$approved = @{
    RemotePath = $target.Path
    LocalPath = ''
    Status = 0
    DeviceType = 0
    Credential = 'BACKUP-PC\esteriumbackup'
    StructureVersion = 2
    StructureSize = 116
    Protocol = 0x20000
    MajorVersion = 3
    Flags = 0x8
    ShareCapabilities = 0
    Attributes = 0x10
}
Assert-DedicatedBackupSmbConnection ([pscustomobject]$approved) $target $identity
$sameNameLocal = $approved.Clone()
$sameNameLocal.Credential = $identity
Assert-DedicatedBackupSmbConnection ([pscustomobject]$sameNameLocal) $target $identity

foreach ($change in @(
    @{RemotePath='\\OTHER-PC\Esterium_Backup'}, @{RemotePath='\\BACKUP-PC\OtherShare'},
    @{LocalPath='X:'}, @{Status=2}, @{DeviceType=1}, @{Credential='ERP-LAB\operator'},
    @{Credential='BACKUP-PC\Guest'}, @{Credential='OTHER-PC\esteriumbackup'},
    @{StructureVersion=1}, @{StructureSize=115}, @{StructureSize=117}, @{StructureSize=180}, @{Protocol=0x30000}, @{MajorVersion=2},
    @{Flags=0}, @{Flags=0x9}, @{Flags=0xa}, @{ShareCapabilities=0x8}, @{ShareCapabilities=0x18},
    @{Attributes=0x410}, @{Attributes=0x80}
)) {
    $candidate = $approved.Clone()
    foreach ($key in $change.Keys) { $candidate[$key] = $change[$key] }
    Assert-Refused { Assert-DedicatedBackupSmbConnection ([pscustomobject]$candidate) $target $identity } ($change.Keys -join ',')
}
Assert-Refused { Assert-DedicatedBackupSmbConnection $null $target $identity } 'missing session'
Assert-Refused { Assert-DedicatedBackupSmbConnection ([pscustomobject]$approved) $target 'esteriumbackup' } 'unqualified identity'
# Regression: exact layout and observed modern Windows 11 SMB 3.1.1 values.
$native=[Esterium.BackupSmbProbe].GetNestedType('RemoteProtocolInfo',[Reflection.BindingFlags]::NonPublic)
if ([Runtime.InteropServices.Marshal]::SizeOf([type]$native) -ne 116 -or
    [Runtime.InteropServices.Marshal]::OffsetOf($native,'Flags').ToInt32() -ne 16 -or
    [Runtime.InteropServices.Marshal]::OffsetOf($native,'ShareCapabilities').ToInt32() -ne 56) { throw 'Native SMB ABI mismatch.' }
$physical=$approved.Clone()
$physical.StructureVersion=4
$physical.Flags=24
$physical.ShareCapabilities=384
Assert-DedicatedBackupSmbConnection ([pscustomobject]$physical) $target $identity
foreach($change in @(@{Flags=16},@{Flags=25},@{Flags=26},@{ShareCapabilities=392})) {
    $bad=$physical.Clone()
    foreach($key in $change.Keys){$bad[$key]=$change[$key]}
    Assert-Refused { Assert-DedicatedBackupSmbConnection ([pscustomobject]$bad) $target $identity } 'physical regression negative'
}
Write-Output 'PASS: approved workgroup SMB target and identity, encryption and destination refusals (pure policy fixtures).'
