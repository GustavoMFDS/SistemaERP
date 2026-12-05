#requires -Version 5.1
param(
    [Parameter(Mandatory=$true)][string]$VendorZip,
    [Parameter(Mandatory=$true)][string]$VerifiedSourceBin,
    [Parameter(Mandatory=$true)][string]$FullArchive,
    [Parameter(Mandatory=$true)][string]$SchemaOnlyArchive
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT' -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or $env:ESTERIUM_PORTABLE_RESTORE_DISPOSABLE_CI -ne '1') {
    throw 'Portable native fixture requires disposable hosted Windows CI.'
}
$zipPin='43BB45F173A6F08CF1D29A97A6D8DEB119E8E8093A24C00D2D1001A0CCAA8281'
$toolPin='09C7D1EE7C4321735C49580DE10D2DF41EBC5794ABAF5941F88EB167C5A94248'
if ((Get-FileHash -LiteralPath $VendorZip).Hash -cne $zipPin) {throw 'Vendor fixture hash mismatch.'}
$parent=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)) 'EsteriumRecovery'
$root=Join-Path $parent 'postgresql-16.15-5'
if (Test-Path -LiteralPath $parent) {throw 'Native fixture refuses existing recovery root.'}
$admin=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$system=[Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$acl=[Security.AccessControl.DirectorySecurity]::new()
$acl.SetOwner($admin)
$acl.SetAccessRuleProtection($true,$false)
foreach ($sid in @($admin,$system)) {
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid,'FullControl','ContainerInherit,ObjectInherit','None','Allow'))
}
$created=$false
$verifier=Join-Path $PSScriptRoot 'check-esterium-restore-archive.ps1'
function Assert-NativeRefusal([string]$name,[hashtable]$arguments,[string]$expected) {
    $actual=''
    try { & $verifier @arguments | Out-Null } catch { $actual=$_.Exception.Message }
    if ($actual -notlike ('*'+$expected+'*')) {throw ('Unexpected native refusal for '+$name+': '+$actual)}
    Write-Output ('PASS portable native refusal: '+$name)
}
try {
    $null=[IO.Directory]::CreateDirectory($parent,$acl)
    $created=$true
    $null=[IO.Directory]::CreateDirectory($root,$acl)
    $source=Split-Path -Parent $VerifiedSourceBin
    foreach ($dir in 'bin','lib','share') {
        Copy-Item -LiteralPath (Join-Path $source $dir) -Destination $root -Recurse -ErrorAction Stop
    }
    Copy-Item -LiteralPath $VendorZip -Destination (Join-Path $root 'vendor.zip')
    & icacls.exe $parent '/setowner' '*S-1-5-32-544' '/T' '/Q' | Out-Null
    if ($LASTEXITCODE -ne 0) {throw 'Cannot establish fixture owner.'}
    $tool=Join-Path $root 'bin\pg_restore.exe'
    $argsMap=@{
        ArchivePath=$FullArchive
        ExpectedArchiveSHA256=(Get-FileHash -LiteralPath $FullArchive).Hash
        PgRestoreExe=$tool
        ExpectedPgRestoreSHA256=$toolPin
        PortableVendorZip=$true
    }
    $result=@(& $verifier @argsMap) -join ' '
    if ($result -notmatch 'PASS: independently approved PostgreSQL 16 archive') {throw 'Native positive fixture missing PASS.'}
    Write-Output 'PASS portable native: full synthetic archive, protected real vendor runtime.'
    $schema=$argsMap.Clone()
    $schema.ArchivePath=$SchemaOnlyArchive
    $schema.ExpectedArchiveSHA256=(Get-FileHash -LiteralPath $SchemaOnlyArchive).Hash
    Assert-NativeRefusal 'schema-only archive' $schema 'schema-only archives are not complete backups'
    $both=$argsMap.Clone();$both.SyntheticCIFixture=$true
    Assert-NativeRefusal 'mixed CI and portable modes' $both 'mutually exclusive'
    $bad=$argsMap.Clone();$bad.ExpectedPgRestoreSHA256='0'*64
    Assert-NativeRefusal 'wrong tool pin' $bad 'not the approved vendor pin'
    $old=$argsMap.Clone();$old.Remove('PortableVendorZip')
    Assert-NativeRefusal 'installed mode still rejects portable path' $old 'Production recovery inspection requires installed PostgreSQL 16 in Program Files'
    $extra=Join-Path $root 'unexpected.fixture'
    [IO.File]::WriteAllText($extra,'synthetic fixture')
    & icacls.exe $extra '/setowner' '*S-1-5-32-544' '/Q' | Out-Null
    if ($LASTEXITCODE) {throw 'Cannot establish fixture owner.'}
    try {Assert-NativeRefusal 'extra file' $argsMap 'Unexpected portable runtime file'} finally {Remove-Item -LiteralPath $extra -Force}
    $target=Get-ChildItem -LiteralPath (Join-Path $root 'share') -File -Recurse | Where-Object Length -gt 0 | Select-Object -First 1
    if ($null -eq $target) {throw 'No synthetic tamper target.'}
    $original=[IO.File]::ReadAllBytes($target.FullName)
    $changed=[byte[]]$original.Clone();$changed[0]=$changed[0] -bxor 1
    try {
        [IO.File]::WriteAllBytes($target.FullName,$changed)
        Assert-NativeRefusal 'same-length runtime tamper' $argsMap 'Portable runtime file digest mismatch'
    } finally {[IO.File]::WriteAllBytes($target.FullName,$original)}
    $savedAcl=Get-Acl -LiteralPath $target.FullName
    $badAcl=Get-Acl -LiteralPath $target.FullName
    $users=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
    $badAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'ReadAndExecute','Allow'))
    try {
        Set-Acl -LiteralPath $target.FullName -AclObject $badAcl
        Assert-NativeRefusal 'unapproved runtime ACL' $argsMap 'unapproved ACL principal'
    } finally {Set-Acl -LiteralPath $target.FullName -AclObject $savedAcl}

    # Missing and redirected paths are tested only inside this disposable tree.
    $original=[IO.File]::ReadAllBytes($target.FullName)
    [IO.File]::Delete($target.FullName)
    try {Assert-NativeRefusal 'missing runtime file' $argsMap 'Portable runtime files missing'}
    finally {
        [IO.File]::WriteAllBytes($target.FullName,$original)
        & icacls.exe $target.FullName '/setowner' '*S-1-5-32-544' '/Q' | Out-Null
        if ($LASTEXITCODE) {throw 'Cannot restore fixture file owner.'}
        Set-Acl -LiteralPath $target.FullName -AclObject $savedAcl
    }
    $link=Join-Path (Join-Path $root 'bin') 'redirected-fixture'
    $linkTarget=Join-Path $root 'share'
    $null=New-Item -ItemType Junction -Path $link -Target $linkTarget -ErrorAction Stop
    try {Assert-NativeRefusal 'directory junction' $argsMap 'crosses a reparse point'}
    finally {
        # Directory.Delete without recursion removes the junction itself.
        [IO.Directory]::Delete($link,$false)
    }
    $package=Join-Path $root 'vendor.zip'
    $stream=[IO.File]::Open($package,[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    try {
        $first=$stream.ReadByte()
        if ($first -lt 0) {throw 'Empty fixture ZIP.'}
        $stream.Position=0
        $stream.WriteByte([byte]($first -bxor 1))
        $stream.Flush($true)
    } finally {$stream.Dispose()}
    try {Assert-NativeRefusal 'modified vendor ZIP' $argsMap 'Portable vendor ZIP digest mismatch'}
    finally {
        $stream=[IO.File]::Open($package,[IO.FileMode]::Open,[IO.FileAccess]::Write,[IO.FileShare]::None)
        try {$stream.WriteByte([byte]$first);$stream.Flush($true)} finally {$stream.Dispose()}
    }

    $result=@(& $verifier @argsMap) -join ' '
    if ($result -notmatch 'PASS: independently approved PostgreSQL 16 archive') {throw 'Native post-negative positive fixture missing PASS.'}
    Write-Output 'PASS portable native: final positive after negative fixtures.'
} finally {
    if ($created) {Remove-Item -LiteralPath $parent -Recurse -Force -ErrorAction Stop}
}
