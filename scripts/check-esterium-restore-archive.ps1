#requires -Version 5.1
<#
  READ-ONLY PostgreSQL recovery archive preflight for an independent Windows PC.
  Verifies archive digest + sidecar, independently approved pg_restore.exe bytes,
  PostgreSQL major version and a minimal Esterium SQL table inventory.
  NEVER connects to a server or invokes pg_restore with --dbname/--create.
  The full restore rehearsal must still use a disposable, isolated database.
#>
param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$ExpectedArchiveSHA256,
    [Parameter(Mandatory = $true)][string]$PgRestoreExe,
    [Parameter(Mandatory = $true)][string]$ExpectedPgRestoreSHA256,
    [switch]$SyntheticCIFixture,
    [switch]$PortableVendorZip
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Esterium archive inspection requires Windows.' }
if ($SyntheticCIFixture -and ($env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    $env:ESTERIUM_RESTORE_DISPOSABLE_CI -ne '1')) {
    throw 'Synthetic restore fixtures require a disposable GitHub-hosted Windows runner.'
}
if ($SyntheticCIFixture -and $PortableVendorZip) { throw 'Portable recovery and synthetic CI modes are mutually exclusive.' }
foreach ($value in @($ArchivePath, $PgRestoreExe)) {
    if (-not [IO.Path]::IsPathRooted($value)) {
        throw 'Archive and PostgreSQL tool paths must be absolute.'
    }
}
foreach ($hash in @($ExpectedArchiveSHA256, $ExpectedPgRestoreSHA256)) {
    if ($hash -cnotmatch '^[0-9a-fA-F]{64}$') {
        throw 'Archive and pg_restore hashes must be independently approved SHA-256 digests.'
    }
}

function Assert-PhysicalFile([string]$path, [string]$label) {
    $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 -or
        $item.Length -le 0) {
        throw "Recovery $label must be a nonempty physical file."
    }
    # Reject a symlink/junction in ANY intermediate directory, not just
    # in the final file, to prevent redirecting approved bytes elsewhere.
    $folder = [IO.Path]::GetDirectoryName($item.FullName)
    $root = [IO.Path]::GetPathRoot($folder).TrimEnd('\', '/')
    while ($folder -and $folder.TrimEnd('\', '/') -ne $root) {
        $entry = Get-Item -LiteralPath $folder -Force -ErrorAction Stop
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Recovery $label path must not cross a junction or symbolic link."
        }
        $next = [IO.Path]::GetDirectoryName($folder.TrimEnd('\', '/'))
        if ($next -eq $folder) { break }
        $folder = $next
    }
    return $item.FullName
}


# The portable policy is a separately reviewed release mode, not a relaxation
# of installed-tool validation or the synthetic CI flag.
function Assert-PortableAclPolicy($acl, [bool]$ancestor) {
    $descriptor=[Security.AccessControl.RawSecurityDescriptor]::new($acl.GetSecurityDescriptorBinaryForm(),0)
    if ($null -eq $descriptor.DiscretionaryAcl -or -not ($descriptor.ControlFlags -band [Security.AccessControl.ControlFlags]::DiscretionaryAclPresent)) {
        throw 'Portable recovery path requires an explicit DACL.'
    }
    foreach($rawAce in $descriptor.DiscretionaryAcl) {
        if ($rawAce -isnot [Security.AccessControl.CommonAce] -or $rawAce.IsCallback -or
            $rawAce.AceQualifier -notin @([Security.AccessControl.AceQualifier]::AccessAllowed,[Security.AccessControl.AceQualifier]::AccessDenied)) {
            throw 'Portable recovery path has an unsupported ACL entry.'
        }
    }
    $trusted = @('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted) {
        throw 'Portable recovery path has an unapproved owner.'
    }
    $replaceMask = [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($ace.IdentityReference.Value -in $trusted) { continue }
        if (-not $ancestor) { throw 'Portable recovery path has an unapproved ACL principal.' }
        if ($ace.AccessControlType -eq 'Allow' -and
            -not ($ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) -and
            ($ace.FileSystemRights -band $replaceMask)) {
            throw 'Portable recovery ancestor can be replaced by an unapproved identity.'
        }
    }
}
function Assert-PortableNode($item, [bool]$ancestor) {
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'Portable recovery path crosses a reparse point.'
    }
    Assert-PortableAclPolicy (Get-Acl -LiteralPath $item.FullName -ErrorAction Stop) $ancestor
}
function Assert-PortableAncestors([string]$root) {
    $cursor=[IO.Path]::GetDirectoryName($root)
    while ($cursor) {
        $item=Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
        if (-not $item.PSIsContainer) { throw 'Portable ancestor must be a directory.' }
        Assert-PortableNode $item $true
        $next=[IO.Path]::GetDirectoryName($cursor)
        if ($next -eq $cursor) { break }
        $cursor=$next
    }
}
function Get-PortableRuntimePath([string]$entryName) {
    if ($entryName -cnotmatch '^pgsql/(bin|lib|share)/.+') { return $null }
    $rel=$entryName.Substring(6)
    $parts=$rel.Split('/')
    foreach($part in $parts) {
        if ($part -in @('','.','..') -or $part -match '[:\\<>|?*\x00-\x1f]' -or
            $part.EndsWith('.') -or $part.EndsWith(' ') -or
            $part -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
            throw 'Unsafe portable runtime entry.'
        }
    }
    return $rel.Replace('/','\')
}
function Get-PortableInventory($zip) {
    $expected=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $counts=@{bin=0;lib=0;share=0}
    foreach($entry in $zip.Entries) {
        if ($entry.Name -eq '') { continue }
        $rel=Get-PortableRuntimePath $entry.FullName
        if ($null -eq $rel) { continue }
        if ((($entry.ExternalAttributes -shr 16) -band 0xf000) -eq 0xa000 -or $expected.ContainsKey($rel)) {
            throw 'Duplicate or linked portable runtime entry.'
        }
        $expected.Add($rel,$entry)
        $counts[$rel.Split('\')[0]]++
    }
    if ($counts.bin -ne 74 -or $counts.lib -ne 145 -or $counts.share -ne 1416) {
        throw 'Portable runtime inventory differs from the approved 16.15-5 package.'
    }
    return ,$expected
}
function Assert-PortableRuntime([string]$root,[string]$zipPath) {
    Assert-PortableAncestors $root
    $rootItem=Get-Item -LiteralPath $root -Force -ErrorAction Stop
    if (-not $rootItem.PSIsContainer) { throw 'Portable runtime root must be a directory.' }
    Assert-PortableNode $rootItem $false
    if (-not (Get-Acl -LiteralPath $root).AreAccessRulesProtected) { throw 'Portable runtime root ACL must be protected.' }
    $package=Get-Item -LiteralPath $zipPath -Force -ErrorAction Stop
    if ($package.PSIsContainer) { throw 'Portable vendor package must be a file.' }
    Assert-PortableNode $package $false
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $file=[IO.File]::Open($package.FullName,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    try {
        $sha=[Security.Cryptography.SHA256]::Create()
        try {
            $digest=[BitConverter]::ToString($sha.ComputeHash($file)).Replace('-','')
            if ($digest -cne '43BB45F173A6F08CF1D29A97A6D8DEB119E8E8093A24C00D2D1001A0CCAA8281') { throw 'Portable vendor ZIP digest mismatch.' }
            $file.Position=0
            $zip=[IO.Compression.ZipArchive]::new($file,[IO.Compression.ZipArchiveMode]::Read,$true)
            try {
                $expected=Get-PortableInventory $zip
                $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                $dirs=[Collections.Generic.Queue[string]]::new()
                $dirs.Enqueue($root)
                while($dirs.Count -gt 0) {
                    $dir=$dirs.Dequeue()
                    foreach($node in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction Stop)) {
                        Assert-PortableNode $node $false
                        if ($node.FullName -ceq $package.FullName) { continue }
                        $rel=$node.FullName.Substring($root.Length+1)
                        if ($node.PSIsContainer) {
                            if ($rel -cnotmatch '^(bin|lib|share)(\\|$)') { throw 'Unexpected portable runtime directory.' }
                            $dirs.Enqueue($node.FullName)
                            continue
                        }
                        if (-not $seen.Add($rel) -or -not $expected.ContainsKey($rel)) { throw 'Unexpected portable runtime file.' }
                        $entry=$expected[$rel]
                        if ($entry.Length -ne $node.Length) { throw 'Portable runtime file length mismatch.' }
                        $stream=$entry.Open()
                        try { $expectedHash=[BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') } finally { $stream.Dispose() }
                        if ((Get-FileHash -LiteralPath $node.FullName -Algorithm SHA256).Hash -cne $expectedHash) {
                            throw 'Portable runtime file digest mismatch.'
                        }
                    }
                }
                if ($seen.Count -ne $expected.Count) { throw 'Portable runtime files missing.' }
            } finally { $zip.Dispose() }
        } finally { $sha.Dispose() }
    } finally { $file.Dispose() }
}

$archive = Assert-PhysicalFile $ArchivePath 'archive'
$name = [IO.Path]::GetFileName($archive)
if ($name -cnotmatch '^esterium-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.dump$') {
    throw 'Recovery archive name does not match a versioned Esterium backup.'
}
$checksumFile = Assert-PhysicalFile ($archive + '.sha256') 'checksum'
$expectedArchive = $ExpectedArchiveSHA256.ToLowerInvariant()
$recorded = (Get-Content -LiteralPath $checksumFile -Raw -ErrorAction Stop).Trim()
if ($recorded -cne ($expectedArchive + '  ' + $name)) {
    throw 'The backup checksum sidecar differs from independent approval.'
}
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expectedArchive) {
    throw 'Backup archive bytes disagree with independent approval.'
}

$pgRestore = Assert-PhysicalFile $PgRestoreExe 'pg_restore'
if ([IO.Path]::GetFileName($pgRestore) -cne 'pg_restore.exe') {
    throw 'Recovery inspection accepts only the approved pg_restore.exe executable.'
}
if ($PortableVendorZip) {
    $portableRoot = [IO.Path]::GetFullPath((Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)) 'EsteriumRecovery\postgresql-16.15-5'))
    if (-not [string]::Equals($pgRestore,(Join-Path $portableRoot 'bin\pg_restore.exe'),[StringComparison]::OrdinalIgnoreCase)) { throw 'Portable recovery requires the dedicated Program Files runtime path.' }
    if ($ExpectedPgRestoreSHA256.ToUpperInvariant() -cne '09C7D1EE7C4321735C49580DE10D2DF41EBC5794ABAF5941F88EB167C5A94248') { throw 'Portable pg_restore digest is not the approved vendor pin.' }
    Assert-PortableRuntime $portableRoot (Join-Path $portableRoot 'vendor.zip')
} elseif (-not $SyntheticCIFixture) {
    $approvedDir = [IO.Path]::GetFullPath((Join-Path $env:ProgramFiles 'PostgreSQL\16\bin')).TrimEnd('\', '/')
    if (-not [string]::Equals([IO.Path]::GetDirectoryName($pgRestore), $approvedDir,
        [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Production recovery inspection requires installed PostgreSQL 16 in Program Files.'
    }
}
$approvedTool = $ExpectedPgRestoreSHA256.ToLowerInvariant()
function Assert-ApprovedPgRestore() {
    $actual = (Get-FileHash -LiteralPath $pgRestore -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -cne $approvedTool) {
        throw 'pg_restore executable differs from independently approved SHA-256.'
    }
}
Assert-ApprovedPgRestore

$previousPath=$env:PATH
$previousNativeLocation=[Environment]::CurrentDirectory
$portableLocation=$false
try {
    if ($PortableVendorZip) {
        Push-Location (Join-Path $portableRoot 'bin')
        $portableLocation=$true
        [Environment]::CurrentDirectory=(Join-Path $portableRoot 'bin')
        $env:PATH=(Join-Path $portableRoot 'bin')+';'+$env:SystemRoot+'\System32;'+$env:SystemRoot
    }
    $version = @(& $pgRestore '--version' 2>&1)
    if ($LASTEXITCODE -ne 0 -or (@($version) -join ' ') -notmatch '^pg_restore \(PostgreSQL\) 16\.') {
        throw 'Recovery requires a working PostgreSQL 16 pg_restore executable.'
    }
    # Recheck approved bytes before the actual archive parser is executed.
    Assert-ApprovedPgRestore
    $entries = @(& $pgRestore '--list' $archive 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw 'PostgreSQL rejected the backup archive directory; abort recovery planning.'
    }
    $listing = @($entries) -join [Environment]::NewLine
    # A custom-format archive can have a valid header but be partial. Require
    # critical business and migration table definitions, not just a success code.
    foreach ($table in @('companies', 'users', 'products', 'product_images', 'sales', 'schema_migrations')) {
        $pattern = '(?m)^\s*\d+;\s+\d+\s+\d+\s+TABLE\s+public\s+' + [regex]::Escape($table) + '\s+'
        if ($listing -notmatch $pattern) {
            throw 'The inspected backup lacks required Esterium business/migration tables.'
        }
        # A schema-only dump has every TABLE definition but NO recoverable
        # table contents. Never approve it as a full recovery archive.
        $dataPattern = '(?m)^\s*\d+;\s+\d+\s+\d+\s+TABLE DATA\s+public\s+' + [regex]::Escape($table) + '\s+'
        if ($listing -notmatch $dataPattern) {
            throw 'The inspected backup lacks required table data entries; schema-only archives are not complete backups.'
        }
    }
    if ($PortableVendorZip) {
        Assert-ApprovedPgRestore
        if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expectedArchive) { throw 'Backup archive changed during inspection.' }
    }
} finally {
    if ($portableLocation) { [Environment]::CurrentDirectory=$previousNativeLocation; $env:PATH=$previousPath; Pop-Location }
}
Write-Output 'PASS: independently approved PostgreSQL 16 archive and pg_restore validated; critical table inventory present.'
Write-Output 'READ ONLY: no database connection, restore, migration, service or customer data change was attempted.'
Write-Output 'NEXT: restore this verified archive into a NEW isolated PostgreSQL instance and compare the business/fiscal records.'
