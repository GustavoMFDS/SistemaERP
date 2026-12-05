#requires -Version 5.1
param([string]$PinnedVendorZip)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$script=Join-Path $PSScriptRoot 'check-esterium-restore-archive.ps1'
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($script,[ref]$null,[ref]$errors)
if (@($errors).Count -ne 0) { throw 'Verifier parse failed.' }
foreach($name in 'Get-PortableRuntimePath','Get-PortableInventory','Assert-PortableAclPolicy') {
    $defs=@($ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq $name},$true))
    if ($defs.Count -ne 1) { throw 'Expected unique function definition.' }
    . ([scriptblock]::Create($defs[0].Extent.Text))
}
$passed=0
function Assert-Reject([string]$name,[scriptblock]$work) {
    $rejected=$false
    try { & $work | Out-Null } catch { $rejected=$true }
    if (-not $rejected) { throw ('Unexpected acceptance: '+$name) }
    Write-Output ('PASS reject: '+$name)
}
foreach($path in 'pgsql/bin/../x.dll','pgsql/bin/x:ads','pgsql/bin//x.dll','pgsql/bin/NUL.txt','pgsql/bin/x.dll.','pgsql/bin/x.dll ','pgsql/bin/./x.dll','pgsql/bin/x\y.dll') {
    Assert-Reject $path {Get-PortableRuntimePath $path}
    $passed++
}
if ((Get-PortableRuntimePath 'pgsql/bin/pg_restore.exe') -cne 'bin\pg_restore.exe' -or $null -ne (Get-PortableRuntimePath 'pgsql/pgAdmin 4/runtime/pg_restore.exe')) {throw 'Runtime path selection mismatch'}
$passed++
$entries=@()
foreach($pair in @(@('bin',74),@('lib',145),@('share',1416))) {
    for($i=0;$i -lt $pair[1];$i++){
        $name='f'+$i+'.fixture'
        $entries += [pscustomobject]@{Name=$name;FullName=('pgsql/'+$pair[0]+'/'+$name);ExternalAttributes=0}
    }
}
$fixture=[pscustomobject]@{Entries=$entries}
$inventory=Get-PortableInventory $fixture
if ($inventory.Count -ne 1635) {throw 'Exact inventory mismatch'}
$passed++
Assert-Reject 'missing file' {Get-PortableInventory ([pscustomobject]@{Entries=$entries[1..1634]})};$passed++
Assert-Reject 'case-insensitive collision' {Get-PortableInventory ([pscustomobject]@{Entries=($entries+@([pscustomobject]@{Name='F0.fixture';FullName='pgsql/bin/F0.fixture';ExternalAttributes=0}))})};$passed++
Assert-Reject 'symlink entry' {$copy=@($entries.Clone());$copy[0]=[pscustomobject]@{Name='f0.fixture';FullName='pgsql/bin/f0.fixture';ExternalAttributes=(0xa000 -shl 16)};Get-PortableInventory ([pscustomobject]@{Entries=$copy})};$passed++
$admin=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
$users=[Security.Principal.SecurityIdentifier]::new('S-1-5-32-545')
$acl=[Security.AccessControl.DirectorySecurity]::new()
$acl.SetOwner($admin)
$acl.SetAccessRuleProtection($true,$false)
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($admin,'FullControl','Allow'))
Assert-PortableAclPolicy $acl $false;$passed++
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'ReadAndExecute','Allow'))
Assert-PortableAclPolicy $acl $true;$passed++
Assert-Reject 'unapproved runtime reader' {Assert-PortableAclPolicy $acl $false};$passed++
$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($users,'DeleteSubdirectoriesAndFiles','Allow'))
Assert-Reject 'replaceable ancestor' {Assert-PortableAclPolicy $acl $true};$passed++
$acl.SetOwner($users)
Assert-Reject 'unapproved owner' {Assert-PortableAclPolicy $acl $true};$passed++
Write-Output ('PASS: '+$passed+' portable policy assertions; no backup data, runtime execution or database touched.')

# Compare the inventory parser with the actual independently pinned public ZIP.
# Optional local fixture: no extraction, executable launch or database access.
if ($PinnedVendorZip) {
    if ((Get-FileHash -LiteralPath $PinnedVendorZip -Algorithm SHA256).Hash -cne '43BB45F173A6F08CF1D29A97A6D8DEB119E8E8093A24C00D2D1001A0CCAA8281') {throw 'Unexpected vendor fixture digest'}
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $file=[IO.File]::Open($PinnedVendorZip,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $zip=$null
    try { $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true) } catch { $file.Dispose(); throw }
    try {
        $real=Get-PortableInventory $zip
        if ($real.Count -ne 1635 -or -not $real.ContainsKey('bin\pg_restore.exe')) {throw 'Unexpected real vendor inventory'}
        Write-Output 'PASS: actual pinned vendor inventory, 1635 entries.'
    } finally {$zip.Dispose();$file.Dispose()}
}


# Exercise the real entry point only on non-executable dummy files. All cases
# must refuse before a native process could start. Never use a real backup.
$fixtureRoot=Join-Path ([IO.Path]::GetTempPath()) ('esterium-portable-refusal-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($fixtureRoot)
function Assert-EntryRefusal([string]$name,[hashtable]$argsMap,[string]$message) {
    $actual=''
    try { & $script @argsMap | Out-Null } catch { $actual=$_.Exception.Message }
    if ($actual -notlike ('*'+$message+'*')) { throw ('Unexpected refusal for '+$name+': '+$actual) }
    Write-Output ('PASS entry refusal: '+$name)
}
try {
    $archive=Join-Path $fixtureRoot 'esterium-20261205T000000Z-12345678.dump'
    $fake=Join-Path $fixtureRoot 'pg_restore.exe'
    [IO.File]::WriteAllText($archive,'synthetic non-archive fixture')
    [IO.File]::WriteAllText($fake,'synthetic non-executable fixture')
    $h=(Get-FileHash -LiteralPath $archive).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText(($archive+'.sha256'),$h+'  '+[IO.Path]::GetFileName($archive))
    $baseArgs=@{ArchivePath=$archive;ExpectedArchiveSHA256=$h;PgRestoreExe=$fake;ExpectedPgRestoreSHA256=(Get-FileHash -LiteralPath $fake).Hash}
    Assert-EntryRefusal 'unchanged installed-path guard' $baseArgs 'Production recovery inspection requires installed PostgreSQL 16 in Program Files'
    $portableArgs=$baseArgs.Clone();$portableArgs.PortableVendorZip=$true
    Assert-EntryRefusal 'portable arbitrary-path refusal' $portableArgs 'Portable recovery requires the dedicated Program Files runtime path'
    $badArchive=$portableArgs.Clone();$badArchive.ExpectedArchiveSHA256='0'*64
    Assert-EntryRefusal 'archive hash guard precedes tool admission' $badArchive 'checksum sidecar differs'
    Write-Output 'PASS: 3 entry-point refusal assertions; no executable launched.'
} finally {
    # Remove only the exact newly-created synthetic fixture directory.
    Remove-Item -LiteralPath $fixtureRoot -Recurse -Force
}
