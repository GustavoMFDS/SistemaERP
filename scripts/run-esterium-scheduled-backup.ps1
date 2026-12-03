#requires -Version 5.1
<#
  Daily backup task entrypoint for NetworkService or a dedicated local Batch user.
  Config contains only non-secret settings and file paths, never passwords.
  -CheckOnly validates configuration without opening PostgreSQL/SMB/writing.
#>
param(
    [Parameter(Mandatory = $true)][string]$ConfigFile,
    [switch]$CheckOnly,
    [string]$BackupAccountSid = 'S-1-5-20',
    [switch]$CheckRuntimeIdentity,
    [switch]$CheckArchiveDirectory,
    [switch]$AllowExistingArchive
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if ($env:OS -ne 'Windows_NT') { throw 'Windows backup task requires Windows.' }
$dedicated = $BackupAccountSid -cne 'S-1-5-20'
if ($CheckArchiveDirectory -and (-not $dedicated -or -not $CheckOnly -or $CheckRuntimeIdentity)) {
    throw 'Archive commissioning probe requires dedicated SID and CheckOnly without runtime identity mode.'
}
if ($AllowExistingArchive -and -not $CheckArchiveDirectory) {
    throw 'AllowExistingArchive requires archive commissioning CheckOnly.'
}
function Assert-DedicatedLocalPath([string]$path) {
    if ($dedicated -and ($path -notmatch '^[A-Za-z]:\\' -or $path.Substring(2).Contains(':') -or
        $path -match '[\x00-\x1F*?]' -or $path -match '(?:^|\\)\.\.?(?:\\|$)')) {
        throw 'Dedicated backup protected inputs must use canonical local drive paths.'
    }
}
function Assert-DedicatedBackupDestinations([string]$Archive,[string[]]$ProtectedInputs,[string]$External,[string]$ComputerName,[string]$ProgramFilesRoot,[string]$TempRoot) {
    # Lexical validation only; physical path and destination ACL validation
    # are separate gates before dedicated execution may be enabled.
    $archivePath=[IO.Path]::GetFullPath($Archive).TrimEnd('\')
    foreach($inputPath in @($ProtectedInputs)+@($ProgramFilesRoot,$TempRoot)){
        $protectedPath=[IO.Path]::GetFullPath($inputPath).TrimEnd('\')
        if([string]::Equals($archivePath,$protectedPath,[StringComparison]::OrdinalIgnoreCase) -or
            $archivePath.StartsWith($protectedPath+'\',[StringComparison]::OrdinalIgnoreCase) -or
            $protectedPath.StartsWith($archivePath+'\',[StringComparison]::OrdinalIgnoreCase)){
            throw 'Dedicated archive destination overlaps a protected input or system directory.'
        }
    }
    if($External -notmatch '^\\\\([A-Za-z0-9][A-Za-z0-9.-]*)\\([^\\/:*?"<>|\x00-\x1F]+)(\\[^\\/:*?"<>|\x00-\x1F]+)*\\?$'){
        throw 'Dedicated external destination requires a canonical SMB UNC path.'
    }
    $server=$Matches[1].TrimEnd('.')
    if($server -in @('localhost','0.0.0.0',$ComputerName) -or $server.StartsWith('127.') -or
        $External -match '(?:^|\\)\.\.?(?:\\|$)' -or
        $External -match '[. ](?:\\|$)'){
        throw 'Dedicated external destination must not be local or contain ambiguous components.'
    }
}
function Get-DedicatedBackupSmbTarget([string]$External,[string]$ComputerName) {
    # Commission the share itself, not a redirected namespace, IP, admin share or subdirectory.
    if ($External -notmatch '^\\\\(?<server>[A-Za-z0-9][A-Za-z0-9-]{0,14})\\(?<share>[A-Za-z0-9][A-Za-z0-9_-]{0,63})$') {
        throw 'Dedicated backup requires the root of a named Windows SMB share.'
    }
    $server=$Matches.server
    $share=$Matches.share
    if ($server -in @($ComputerName,'localhost') -or $server -match '^[0-9]+$') {
        throw 'Dedicated backup requires a different named Windows SMB server.'
    }
    return [pscustomobject]@{Server=$server; Share=$share; Path=$External}
}
function Initialize-DedicatedBackupSmbProbe {
    if ('Esterium.BackupSmbProbe' -as [type]) { return }
    # NetUse reads this logon's redirector state without CIM privileges.
    # FileRemoteProtocolInfo reads the transport actually used by a file handle.
    Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Esterium {
    public sealed class BackupSmbConnection {
        public string RemotePath;
        public string LocalPath;
        public uint Status;
        public uint DeviceType;
        public string Credential;
        public ushort StructureVersion;
        public ushort StructureSize;
        public uint Protocol;
        public ushort MajorVersion;
        public uint Flags;
        public uint ShareFlags;
        public uint Attributes;
    }
    public static class BackupSmbProbe {
        [StructLayout(LayoutKind.Sequential)]
        private struct UseInfo {
            public IntPtr LocalPath, RemotePath, Password;
            public uint Status, DeviceType, RefCount, UseCount;
            public IntPtr UserName, DomainName;
        }
        [StructLayout(LayoutKind.Explicit, Size=180)]
        private struct RemoteProtocolInfo {
            [FieldOffset(0)] public ushort Version;
            [FieldOffset(2)] public ushort Size;
            [FieldOffset(4)] public uint Protocol;
            [FieldOffset(8)] public ushort MajorVersion;
            [FieldOffset(16)] public uint Flags;
            [FieldOffset(124)] public uint ShareFlags;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct FileAttributeTagInfo { public uint Attributes, ReparseTag; }
        [DllImport("Netapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
        private static extern uint NetUseEnum(string server, uint level, out IntPtr buffer,
            uint preferredMaximum, out uint entriesRead, out uint totalEntries, ref uint resume);
        [DllImport("Netapi32.dll", CharSet=CharSet.Unicode, ExactSpelling=true)]
        private static extern uint NetUseGetInfo(string server, string name, uint level, out IntPtr buffer);
        [DllImport("Netapi32.dll", ExactSpelling=true)]
        private static extern uint NetApiBufferFree(IntPtr buffer);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        private static extern SafeFileHandle CreateFileW(string name, uint access, uint sharing,
            IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int infoClass,
            out RemoteProtocolInfo info, uint bufferSize);
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int infoClass,
            out FileAttributeTagInfo info, uint bufferSize);
        public static string[] ListConnectedShares() {
            var names = new List<string>();
            uint resume = 0, entries, total;
            IntPtr buffer;
            // USE_INFO_0 contains only the remote and local name. No secret is examined.
            uint rc = NetUseEnum(null, 0, out buffer, UInt32.MaxValue, out entries, out total, ref resume);
            try {
                if (rc != 0) throw new Win32Exception((int)rc);
                if (entries > 16384 || (entries != 0 && buffer == IntPtr.Zero))
                    throw new InvalidOperationException("Invalid local SMB use inventory.");
                for (int i = 0; i < entries; i++) {
                    var name = Marshal.PtrToStringUni(Marshal.ReadIntPtr(buffer, (2*i+1)*IntPtr.Size));
                    if (String.IsNullOrEmpty(name)) throw new InvalidOperationException("Invalid local SMB use name.");
                    names.Add(name);
                }
                return names.ToArray();
            } finally { if (buffer != IntPtr.Zero) NetApiBufferFree(buffer); }
        }
        public static BackupSmbConnection Inspect(string path) {
            IntPtr buffer;
            uint rc = NetUseGetInfo(null, path, 2, out buffer);
            var result = new BackupSmbConnection();
            try {
                // NetUseGetInfo does not support DFS. Use only the exact direct SMB share.
                if (rc != 0) throw new Win32Exception((int)rc);
                if (buffer == IntPtr.Zero) throw new InvalidOperationException("SMB use information is missing.");
                var use = (UseInfo)Marshal.PtrToStructure(buffer, typeof(UseInfo));
                result.LocalPath = Marshal.PtrToStringUni(use.LocalPath);
                result.RemotePath = Marshal.PtrToStringUni(use.RemotePath);
                result.Status = use.Status;
                result.DeviceType = use.DeviceType;
                result.Credential = Marshal.PtrToStringUni(use.DomainName) + "\\" + Marshal.PtrToStringUni(use.UserName);
            } finally { if (buffer != IntPtr.Zero) NetApiBufferFree(buffer); }
            // FILE_READ_ATTRIBUTES, open existing, open directory without dereferencing a reparse point.
            using (var file = CreateFileW(path + "\\", 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                if (file.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                RemoteProtocolInfo remote;
                if (!GetFileInformationByHandleEx(file, 13, out remote, 180))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                FileAttributeTagInfo attributes;
                if (!GetFileInformationByHandleEx(file, 9, out attributes, 8))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                result.StructureVersion = remote.Version;
                result.StructureSize = remote.Size;
                result.Protocol = remote.Protocol;
                result.MajorVersion = remote.MajorVersion;
                result.Flags = remote.Flags;
                result.ShareFlags = remote.ShareFlags;
                result.Attributes = attributes.Attributes;
            }
            return result;
        }
    }
}
"@
}
function Assert-DedicatedBackupSmbConnection($Connection,$Target,[string]$LocalIdentity) {
    $parts=$LocalIdentity.Split('\')
    if ($parts.Count -ne 2 -or -not $parts[0] -or -not $parts[1]) {
        throw 'Dedicated SMB copy requires the qualified local Batch identity.'
    }
    $expectedPeer=$Target.Server+'\'+$parts[1]
    # FILE_REMOTE_PROTOCOL_INFO flags: privacy=8, offline=2, loopback=1.
    # The SMB2 share flags at offset 124 exclude DFS and DFS_ROOT (bits 0/1).
    if ($null -eq $Connection -or $Connection.RemotePath -ne $Target.Path -or
        -not [string]::IsNullOrEmpty($Connection.LocalPath) -or $Connection.Status -ne 0 -or
        $Connection.DeviceType -ne 0 -or $Connection.Credential -notin @($LocalIdentity,$expectedPeer) -or
        $Connection.StructureVersion -lt 2 -or $Connection.StructureSize -lt 128 -or
        $Connection.StructureSize -gt 180 -or $Connection.Protocol -ne 0x00020000 -or
        $Connection.MajorVersion -ne 3 -or ($Connection.Flags -band 0xB) -ne 0x8 -or
        ($Connection.ShareFlags -band 0x3) -ne 0 -or ($Connection.Attributes -band 0x410) -ne 0x10) {
        throw 'Dedicated SMB connection failed identity, SMB 3.x encryption or redirection validation.'
    }
}
function Copy-DedicatedBackupToSmb([string]$SourceDump,[string]$DestinationDir,[string]$LocalIdentity) {
    $target=Get-DedicatedBackupSmbTarget $DestinationDir ([Environment]::MachineName)
    $smbModule=Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::System)) 'WindowsPowerShell\v1.0\Modules\SmbShare\SmbShare.psd1'
    $mapped=$false
    $stage='module'
    try {
        Import-Module -Name $smbModule -ErrorAction Stop
        $mappingCommand=Get-Command 'SmbShare\New-SmbMapping' -ErrorAction Stop
        if (-not $mappingCommand.Parameters.ContainsKey('RequirePrivacy')) {
            throw 'SMB mapping cannot require encryption on this system.'
        }
        Initialize-DedicatedBackupSmbProbe
        $stage='ambient-connection'
        $serverRoot='\\'+$target.Server+'\'
        $existingMappings=@(SmbShare\Get-SmbMapping -ErrorAction Stop | Where-Object {
            $_.RemotePath.StartsWith($serverRoot,[StringComparison]::OrdinalIgnoreCase)
        })
        $existingConnections=@([Esterium.BackupSmbProbe]::ListConnectedShares() | Where-Object {
            $_ -match '^\\\\([^\\]+)\\' -and $Matches[1].TrimEnd('.') -eq $target.Server
        })
        if ($existingMappings.Count -ne 0 -or $existingConnections.Count -ne 0) {
            throw 'Backup refuses pre-existing mappings or connections to the approved server.'
        }
        $stage='connect'
        # The Password/Batch token supplies the paired workgroup credentials.
        # Never pass username/password or create a persistent/global mapping.
        SmbShare\New-SmbMapping -RemotePath $target.Path -Persistent $false -RequirePrivacy $true -ErrorAction Stop | Out-Null
        $mapped=$true
        $mapping=@(SmbShare\Get-SmbMapping -ErrorAction Stop | Where-Object RemotePath -eq $target.Path)
        if ($mapping.Count -ne 1 -or $mapping[0].RemotePath -ne $target.Path -or
            $mapping[0].Status -ne 'OK' -or -not [string]::IsNullOrEmpty($mapping[0].LocalPath)) {
            throw 'SMB mapping readback differs from the requested deviceless share.'
        }
        $stage='session-before-copy'
        Assert-DedicatedBackupSmbConnection ([Esterium.BackupSmbProbe]::Inspect($target.Path)) $target $LocalIdentity
        $stage='copy-verify'
        & (Join-Path $PSScriptRoot 'copy-verified-external-backup.ps1') -SourceDump $SourceDump -DestinationDir $target.Path | Out-Null
        $stage='session-after-copy'
        Assert-DedicatedBackupSmbConnection ([Esterium.BackupSmbProbe]::Inspect($target.Path)) $target $LocalIdentity
    }
    catch { throw ('Dedicated encrypted SMB backup refused; stage='+$stage+'.') }
    finally {
        if ($mapped) {
            try { SmbShare\Remove-SmbMapping -RemotePath $target.Path -Confirm:$false -ErrorAction Stop | Out-Null }
            catch { throw 'Dedicated encrypted SMB backup failed to release its own mapping.' }
        }
    }
}
function Get-BackupTokenDetails([Security.Principal.WindowsIdentity]$identity) {
    # Inspect all groups (including deny-only) and all assigned privileges
    # through the Windows token API, not localized whoami output.
    if (-not ('Esterium.BackupTokenReader' -as [type])) {
        Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
namespace Esterium {
    public sealed class BackupTokenGroup {
        public string Sid;
        public uint Attributes;
    }
    public sealed class BackupTokenPrivilege {
        public string Name;
        public uint Attributes;
    }
    public sealed class BackupTokenDetails {
        public BackupTokenGroup[] Groups;
        public BackupTokenPrivilege[] Privileges;
    }
    public static class BackupTokenReader {
        [StructLayout(LayoutKind.Sequential)]
        private struct SidAndAttributes { public IntPtr Sid; public uint Attributes; }
        [StructLayout(LayoutKind.Sequential)]
        private struct GroupsHeader { public uint Count; public SidAndAttributes First; }
        [StructLayout(LayoutKind.Sequential)]
        private struct Luid { public uint LowPart; public int HighPart; }
        [StructLayout(LayoutKind.Sequential)]
        private struct LuidAndAttributes { public Luid Luid; public uint Attributes; }
        [StructLayout(LayoutKind.Sequential)]
        private struct PrivilegesHeader { public uint Count; public LuidAndAttributes First; }
        [DllImport("advapi32.dll", SetLastError=true)]
        private static extern bool GetTokenInformation(IntPtr token, int kind, IntPtr buffer, int size, out int needed);
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool LookupPrivilegeName(string system, ref Luid luid, StringBuilder name, ref int length);
        private static IntPtr ReadBuffer(IntPtr token, int kind, out int size) {
            size=0;
            GetTokenInformation(token,kind,IntPtr.Zero,0,out size);
            if (size<=0 || size>1048576 || Marshal.GetLastWin32Error()!=122)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            IntPtr buffer=Marshal.AllocHGlobal(size);
            try {
                int actual;
                if (!GetTokenInformation(token,kind,buffer,size,out actual))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                if (actual<4 || actual>size) throw new InvalidOperationException("Invalid token information size.");
                size=actual;
                return buffer;
            } catch { Marshal.FreeHGlobal(buffer); throw; }
        }
        private static int Count(IntPtr buffer,int size,int offset,int stride) {
            int count=Marshal.ReadInt32(buffer);
            if(count<0 || offset>size || count>(size-offset)/stride)
                throw new InvalidOperationException("Invalid token information count.");
            return count;
        }
        public static BackupTokenDetails Read(IntPtr token) {
            var groups=new List<BackupTokenGroup>();
            var privileges=new List<BackupTokenPrivilege>();
            int size;
            IntPtr buffer=ReadBuffer(token,2,out size);
            try {
                int offset=Marshal.OffsetOf(typeof(GroupsHeader),"First").ToInt32();
                int stride=Marshal.SizeOf(typeof(SidAndAttributes));
                int count=Count(buffer,size,offset,stride);
                for(int i=0;i<count;i++) {
                    var item=(SidAndAttributes)Marshal.PtrToStructure(IntPtr.Add(buffer,offset+i*stride),typeof(SidAndAttributes));
                    groups.Add(new BackupTokenGroup {Sid=new SecurityIdentifier(item.Sid).Value, Attributes=item.Attributes});
                }
            } finally { Marshal.FreeHGlobal(buffer); }
            buffer=ReadBuffer(token,3,out size);
            try {
                int offset=Marshal.OffsetOf(typeof(PrivilegesHeader),"First").ToInt32();
                int stride=Marshal.SizeOf(typeof(LuidAndAttributes));
                int count=Count(buffer,size,offset,stride);
                for(int i=0;i<count;i++) {
                    var item=(LuidAndAttributes)Marshal.PtrToStructure(IntPtr.Add(buffer,offset+i*stride),typeof(LuidAndAttributes));
                    int length=256;
                    var name=new StringBuilder(length);
                    if(!LookupPrivilegeName(null,ref item.Luid,name,ref length))
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    privileges.Add(new BackupTokenPrivilege {Name=name.ToString(), Attributes=item.Attributes});
                }
            } finally { Marshal.FreeHGlobal(buffer); }
            return new BackupTokenDetails {Groups=groups.ToArray(),Privileges=privileges.ToArray()};
        }
    }
}
"@
    }
    return [Esterium.BackupTokenReader]::Read($identity.Token)
}
function Assert-BackupTokenDetails($details,[string]$approvedSid) {
    if ($approvedSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$') {
        throw 'Runtime token requires explicit approved account SID.'
    }
    # RID 513 is accepted only under the approved account SID authority.
    # No arbitrary domain, machine or RID suffix match is sufficient.
    $accountDomain = ([Security.Principal.SecurityIdentifier]::new($approvedSid)).AccountDomainSid.Value
    $primaryGroup = $accountDomain+'-513'
    $groups = @($details.Groups | ForEach-Object { $_.Sid })
    if ('S-1-5-32-544' -in $groups -or 'S-1-5-114' -in $groups) {
        throw 'Runtime token contains an administrative group, including deny-only membership.'
    }
    $batch = @($details.Groups | Where-Object {
        $_.Sid -eq 'S-1-5-3' -and ($_.Attributes -band 4) -ne 0 -and ($_.Attributes -band 16) -eq 0
    })
    if ($batch.Count -ne 1) { throw 'Runtime token requires enabled Batch membership.' }
    $local = @($details.Groups | Where-Object {
        $_.Sid -eq 'S-1-5-113' -and ($_.Attributes -band 4) -ne 0 -and ($_.Attributes -band 16) -eq 0
    })
    if ($local.Count -ne 1) { throw 'Runtime token requires enabled Local Account membership.' }
    if (@($groups | Select-Object -Unique).Count -ne $groups.Count) {
        throw 'Runtime token contains duplicate group entries.'
    }
    $integrity = @($details.Groups | Where-Object {
        $_.Sid -match '^S-1-16-' -and ($_.Attributes -band 32) -ne 0
    })
    if ($integrity.Count -ne 1 -or $integrity[0].Sid -ne 'S-1-16-8192') {
        throw 'Runtime token requires medium integrity.'
    }
    # Actual hosted Password/Batch token contains Console Logon (S-1-2-1).
    # This is not the Interactive SID; Batch must still be enabled and
    # interactive, remote-interactive, network and service SIDs are forbidden.
    $allowedGroups = @('S-1-16-8192','S-1-1-0','S-1-2-0','S-1-2-1','S-1-5-3','S-1-5-11','S-1-5-15',
        'S-1-5-32-545','S-1-5-113','S-1-5-64-10',$primaryGroup)
    foreach ($group in $details.Groups) {
        if ($group.Sid -notin $allowedGroups -and $group.Sid -cnotmatch '^S-1-5-5-[0-9]+-[0-9]+$') {
            throw 'Runtime token contains an unexpected group, including deny-only membership.'
        }
    }
    # A disabled privilege can be enabled by the token holder. Reject any
    # unexpected assigned privilege regardless of its enabled state.
    $allowedPrivileges = @('SeChangeNotifyPrivilege','SeIncreaseWorkingSetPrivilege')
    foreach ($priv in $details.Privileges) {
        if ($priv.Name -notin $allowedPrivileges) {
            throw 'Runtime token contains an unapproved assigned privilege.'
        }
    }
}
function Confirm-DedicatedBackupRuntimeIdentity([string]$ApprovedSid) {
    if ($ApprovedSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$' -or
        [long]($ApprovedSid.Split('-')[-1]) -lt 1000) {
        throw 'Runtime identity probe requires a non-built-in local user SID.'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        if ($identity.User.Value -cne $ApprovedSid) {
            throw 'Runtime identity differs from the approved backup SID.'
        }
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $groups = @($identity.Groups | ForEach-Object { $_.Value })
        if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
            'S-1-5-32-544' -in $groups -or 'S-1-5-114' -in $groups) {
            throw 'Runtime identity must not be an administrator.'
        }
        if ('S-1-5-3' -notin $groups -or 'S-1-5-4' -in $groups -or
            'S-1-5-14' -in $groups -or 'S-1-5-2' -in $groups -or 'S-1-5-6' -in $groups) {
            throw 'Runtime identity requires a non-interactive batch logon.'
        }
        $nativeDetails = Get-BackupTokenDetails $identity
        Assert-BackupTokenDetails $nativeDetails $ApprovedSid
        return $identity.Name
    } finally { $identity.Dispose() }
}
if ($CheckRuntimeIdentity) {
    if (-not $CheckOnly -or -not $dedicated) {
        throw 'Runtime identity probe requires dedicated SID and CheckOnly.'
    }
    Confirm-DedicatedBackupRuntimeIdentity $BackupAccountSid | Out-Null
    Write-Output 'PASS: dedicated runtime identity probe; no configuration, database, share or scheduler accessed.'
    return
}
$dedicatedIdentity=$null
if ($dedicated -and -not $CheckOnly) {
    $dedicatedIdentity=Confirm-DedicatedBackupRuntimeIdentity $BackupAccountSid
}
Assert-DedicatedLocalPath $ConfigFile
if (-not [IO.Path]::IsPathRooted($ConfigFile) -or
    -not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
    throw 'Backup configuration must be an existing absolute file path.'
}
$absoluteConfig = [IO.Path]::GetFullPath($ConfigFile)
if ($dedicated -and $CheckOnly) {
    if ($BackupAccountSid -cnotmatch '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-[0-9]+$') {
        throw 'Dedicated backup identity must be an explicit local user SID.'
    }
    $sidObject = [Security.Principal.SecurityIdentifier]::new($BackupAccountSid)
    $user = Get-LocalUser -SID $sidObject -ErrorAction Stop
    if (-not $user.Enabled -or $user.PrincipalSource -ne 'Local' -or
        [long]($BackupAccountSid.Split('-')[-1]) -lt 1000) {
        throw 'Dedicated backup identity must be an enabled non-built-in local user.'
    }
    foreach ($group in Get-LocalGroup -ErrorAction Stop) {
        if ($group.SID.Value -eq 'S-1-5-32-545') { continue }
        if (@(Get-LocalGroupMember -SID $group.SID -ErrorAction Stop |
                Where-Object { $_.SID.Value -eq $BackupAccountSid }).Count -gt 0) {
            throw 'Dedicated backup account belongs to a disallowed local group.'
        }
    }
}
function Assert-DedicatedProtectedPath([string]$path) {
    if (-not $dedicated) { return }
    if ($path -notmatch '^[A-Za-z]:\\' -or $path.Substring(2).Contains(':')) {
        throw 'Dedicated backup protected inputs must use local drive paths.'
    }
    $trusted = @('S-1-5-18','S-1-5-32-544','S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    $cursor = $path
    $first = $true
    while ($cursor) {
        $entry = Get-Item -LiteralPath $cursor -Force -ErrorAction Stop
        if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw 'Dedicated backup protected path crosses a reparse point.'
        }
        $acl = Get-Acl -LiteralPath $cursor
        $owner = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $trusted) { throw 'Dedicated backup protected path has an unapproved owner.' }
        $mask = [Security.AccessControl.FileSystemRights]::Delete -bor
            [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
            [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
            [Security.AccessControl.FileSystemRights]::TakeOwnership
        if ($first -and -not $entry.PSIsContainer) {
            $mask = $mask -bor [Security.AccessControl.FileSystemRights]::Write
        }
        foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
            if ($ace.AccessControlType -ne 'Allow' -or
                ($ace.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
            $sid = $ace.IdentityReference.Value
            if ($sid -notin $trusted -and ($ace.FileSystemRights -band $mask) -ne 0) {
                throw 'Dedicated backup protected path can be modified or replaced by an unapproved identity.'
            }
        }
        $first = $false
        $next = Split-Path -Parent $cursor
        if (-not $next -or $next -eq $cursor) { break }
        $cursor = $next
    }
}
function Assert-DedicatedArchiveDirectory([string]$path,[string]$approvedSid,[switch]$RequireEmpty) {
    Assert-DedicatedProtectedPath (Split-Path -Parent $path)
    $entry=Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if(-not $entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        throw 'Dedicated archive must be an existing physical directory.'
    }
    $acl=Get-Acl -LiteralPath $path
    $trusted=@('S-1-5-18','S-1-5-32-544')
    $owner=$acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if($owner -notin $trusted -or -not $acl.AreAccessRulesProtected){
        throw 'Dedicated archive requires trusted ownership and explicit protected ACL.'
    }
    $rootRequired=[Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [Security.AccessControl.FileSystemRights]::WriteData
    $rootAllowed=$rootRequired -bor [Security.AccessControl.FileSystemRights]::Synchronize
    $childRequired=[Security.AccessControl.FileSystemRights]::Modify
    $childAllowed=$childRequired -bor [Security.AccessControl.FileSystemRights]::Synchronize
    $rootRights=0
    $childRights=0
    foreach($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])){
        if($ace.AccessControlType -ne 'Allow'){throw 'Dedicated archive commissioning refuses deny ACEs.'}
        $sid=$ace.IdentityReference.Value
        if($sid -in $trusted){continue}
        if($sid -ne $approvedSid){throw 'Dedicated archive grants access to an unapproved identity.'}
        $rights=$ace.FileSystemRights
        if($ace.InheritanceFlags -eq 'None' -and $ace.PropagationFlags -eq 'None'){
            if(($rights -band (-bnot $rootAllowed)) -ne 0){throw 'Dedicated archive root grants excessive rights.'}
            $rootRights=$rootRights -bor $rights
        } elseif($ace.InheritanceFlags -eq 'ObjectInherit' -and $ace.PropagationFlags -eq 'InheritOnly'){
            if(($rights -band (-bnot $childAllowed)) -ne 0){throw 'Dedicated archive child grants excessive rights.'}
            $childRights=$childRights -bor $rights
        } else {throw 'Dedicated archive grants ambiguous inheritance rights.'}
    }
    if(($rootRights -band $rootRequired) -ne $rootRequired -or ($childRights -band $childRequired) -ne $childRequired){
        throw 'Dedicated archive lacks explicit root creation or file modification rights.'
    }
    $entries=@(Get-ChildItem -LiteralPath $path -Force -ErrorAction Stop)
    if($RequireEmpty -and $entries.Count -ne 0){
        throw 'Initial archive commissioning requires an empty directory.'
    }
    foreach ($record in $entries) {
        if ($record.PSIsContainer -or ($record.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            ($record.Name -cnotin @('.esterium-backup.lock','backup-status.json') -and
            $record.Name -cnotmatch '^esterium-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.dump(?:\.sha256)?$')) {
            throw 'Dedicated archive contains an unexpected entry; preserve it and review before resuming.'
        }
    }
}
function Assert-NoSharedReaders([string]$path, [string]$label) {
    $item = Get-Item -LiteralPath $path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Backup $label must not be a symbolic link."
    }
    $acl = Get-Acl -LiteralPath $path
    $approvedAccountCanRead = $false
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        $canRead = ($ace.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) -ne 0
        # Even write-only rights could alter backups or secrets before the
        # scheduled job reads them, so inspect every Allow ACE, not just reads.
        try { $sid = $ace.IdentityReference.Value }
        catch { throw "Cannot inspect all ACL readers for $label." }
        # A blocklist of Everyone/Users/Authenticated Users is insufficient:
        # a domain group or another local account may also read or replace
        # protected backup credentials. Fail closed for ANY unrelated SID.
        if ($sid -notin @('S-1-5-18', $BackupAccountSid, 'S-1-5-32-544')) {
            throw "Backup $label grants rights to an unapproved Windows identity."
        }
        if ($sid -eq $BackupAccountSid) {
            # This service must be able to read the configuration/password
            # but not rewrite its own connection authority or trust material.
            $unsafeWrites = [Security.AccessControl.FileSystemRights]::WriteData -bor
                [Security.AccessControl.FileSystemRights]::AppendData -bor
                [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
                [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
                [Security.AccessControl.FileSystemRights]::Delete -bor
                [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
                [Security.AccessControl.FileSystemRights]::TakeOwnership
            if (($ace.FileSystemRights -band $unsafeWrites) -ne 0) {
                throw "Backup account must have read-only ACL access to backup $label."
            }
            if ($canRead) { $approvedAccountCanRead = $true }
        }
    }
    if (-not $approvedAccountCanRead) {
        throw "Backup account needs an explicit file read ACL for backup $label."
    }
}
function Assert-ProtectedTLSRoot([string]$path) {
    # The PostgreSQL root CA is public information, so shared READ access
    # is acceptable; unauthorized WRITE/DELETE/ACL changes are not. Otherwise
    # verify-full could accept a replaced trust anchor.
    $file = Get-Item -LiteralPath $path -Force
    if (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw 'PostgreSQL root CA must not be a symbolic link.'
    }
    $acl = Get-Acl -LiteralPath $path
    $writes = [Security.AccessControl.FileSystemRights]::WriteData -bor
        [Security.AccessControl.FileSystemRights]::AppendData -bor
        [Security.AccessControl.FileSystemRights]::WriteAttributes -bor
        [Security.AccessControl.FileSystemRights]::WriteExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    foreach ($ace in $acl.GetAccessRules($true,$true,[Security.Principal.SecurityIdentifier])) {
        if ($ace.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { continue }
        try { $sid = $ace.IdentityReference.Value }
        catch { throw 'Cannot inspect PostgreSQL root CA ACL identity.' }
        if ($sid -notin @('S-1-5-18', 'S-1-5-32-544') -and
            ($ace.FileSystemRights -band $writes) -ne 0) {
            throw 'PostgreSQL root CA may not be modified by unapproved Windows identities.'
        }
    }
}
Assert-DedicatedProtectedPath $absoluteConfig
Assert-NoSharedReaders $absoluteConfig 'configuration'
$config = Get-Content -LiteralPath $absoluteConfig -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
if ($null -eq $config -or $config -isnot [PSCustomObject]) {
    throw 'Backup configuration must be a JSON object.'
}
$allowed = @('PGHOST', 'PGPORT', 'PGUSER', 'PGDATABASE', 'PGPASSFILE',
             'PGSSLROOTCERT', 'PostgresBin', 'BackupDir', 'ExternalBackupDir',
             'RetentionDays')
$fields = @($config.PSObject.Properties.Name)
foreach ($field in $fields) {
    if ($field -cnotin $allowed) {
        throw 'Backup configuration has an unsupported property (passwords are not allowed).'
    }
}
foreach ($field in $allowed) {
    if ($field -cnotin $fields -or $null -eq $config.$field -or
        [string]::IsNullOrWhiteSpace([string]$config.$field)) {
        throw "Backup configuration is missing a required field: $field"
    }
}
if ($config.PGHOST -cnotin @('localhost', '127.0.0.1', '::1') -or
    [string]$config.PGPORT -notmatch '^[0-9]{1,5}$' -or
    [int]$config.PGPORT -lt 1 -or [int]$config.PGPORT -gt 65535) {
    throw 'Backup PostgreSQL must be on loopback with a valid port.'
}
foreach ($field in @('PGUSER', 'PGDATABASE')) {
    if ([string]$config.$field -notmatch '^[a-zA-Z0-9_-]{1,64}$') {
        throw "Backup PostgreSQL field is invalid: $field"
    }
}
# The installed local ERP has a fixed database and dedicated backup identity.
# Never allow a valid-looking config to select the application or admin role.
if ([string]$config.PGUSER -cne 'esterium_backup' -or
    [string]$config.PGDATABASE -cne 'esterium') {
    throw 'Backup requires the dedicated esterium_backup identity and esterium database.'
}
if ([string]$config.RetentionDays -notmatch '^[0-9]{1,4}$' -or
    [int]$config.RetentionDays -lt 7 -or [int]$config.RetentionDays -gt 3650) {
    throw 'Backup retention must be 7 to 3650 days.'
}
foreach ($field in @('PGPASSFILE', 'PGSSLROOTCERT', 'PostgresBin', 'BackupDir')) {
    Assert-DedicatedLocalPath ([string]$config.$field)
    if (-not [IO.Path]::IsPathRooted([string]$config.$field)) {
        throw "Backup path must be absolute: $field"
    }
}
if ([string]$config.ExternalBackupDir -notmatch '^\\\\[^\\]+\\[^\\]+(\\[^\\]+)*\\?$') {
    throw 'External backup destination must be a different machine on an SMB UNC share.'
}
# A syntactically valid UNC path can still refer to the same PC.
$shareHost = [regex]::Match([string]$config.ExternalBackupDir, '^\\\\([^\\]+)\\').Groups[1].Value
if ($shareHost -in @('.', 'localhost', '127.0.0.1', '::1', $env:COMPUTERNAME)) {
    throw 'External backup share cannot point to the local computer.'
}
if (-not (Test-Path -LiteralPath $config.PGPASSFILE -PathType Leaf) -or
    -not (Test-Path -LiteralPath $config.PGSSLROOTCERT -PathType Leaf)) {
    throw 'Backup requires existing password file and PostgreSQL TLS CA certificate.'
}
Assert-DedicatedProtectedPath ([IO.Path]::GetFullPath([string]$config.PGPASSFILE))
Assert-DedicatedProtectedPath ([IO.Path]::GetFullPath([string]$config.PGSSLROOTCERT))
Assert-NoSharedReaders ([IO.Path]::GetFullPath([string]$config.PGPASSFILE)) 'PostgreSQL password file'
Assert-ProtectedTLSRoot ([IO.Path]::GetFullPath([string]$config.PGSSLROOTCERT))
if ((Get-Item -LiteralPath $config.PGSSLROOTCERT).Length -eq 0 -or
    (Get-Item -LiteralPath $config.PGPASSFILE).Length -eq 0) {
    throw 'Backup password file or TLS CA certificate is empty.'
}
if (-not (Test-Path -LiteralPath $config.PostgresBin -PathType Container)) {
    throw 'PostgreSQL tools folder is unavailable.'
}
foreach ($exe in @('pg_dump.exe', 'pg_restore.exe', 'psql.exe')) {
    if ($dedicated) {
        $expectedBin = Join-Path $env:ProgramFiles 'PostgreSQL\16\bin'
        if (-not [string]::Equals([IO.Path]::GetFullPath([string]$config.PostgresBin).TrimEnd('\'),$expectedBin,[StringComparison]::OrdinalIgnoreCase)) {
            throw 'Dedicated backup requires installed PostgreSQL 16 tools.'
        }
        Assert-DedicatedProtectedPath (Join-Path $expectedBin $exe)
    }
    if (-not (Test-Path -LiteralPath (Join-Path $config.PostgresBin $exe) -PathType Leaf)) {
        throw "PostgreSQL backup utility is missing: $exe"
    }
}
$local = [IO.Path]::GetFullPath([string]$config.BackupDir).TrimEnd('\', '/')
$root = [IO.Path]::GetPathRoot($local).TrimEnd('\', '/')
if ($local -eq $root -or $local -eq [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\', '/')) {
    throw 'Backup destination is an unsafe root or temporary directory.'
}
$programDir = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\', '/')
if ($local.StartsWith($programDir + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Backups cannot be stored inside Program Files or the application directory.'
}
if ($dedicated) {
    Assert-DedicatedBackupDestinations $local @($absoluteConfig,[string]$config.PGPASSFILE,[string]$config.PGSSLROOTCERT,[string]$config.PostgresBin) ([string]$config.ExternalBackupDir) ([Environment]::MachineName) $env:ProgramFiles $env:TEMP
}
if ($CheckArchiveDirectory) {
    Get-DedicatedBackupSmbTarget ([string]$config.ExternalBackupDir) ([Environment]::MachineName) | Out-Null
    Assert-DedicatedArchiveDirectory $local $BackupAccountSid -RequireEmpty:(-not $AllowExistingArchive)
    if ($AllowExistingArchive) {
        Write-Output 'PASS: dedicated archive ACL and existing physical files validated.'
    } else {
        Write-Output 'PASS: initial dedicated archive commissioning ACL and empty physical directory validated.'
    }
}
if ($CheckOnly) {
    Write-Output 'PASS: protected backup task configuration validated; no database, share or scheduler accessed.'
    return
}
if ($dedicated) {
    Get-DedicatedBackupSmbTarget ([string]$config.ExternalBackupDir) ([Environment]::MachineName) | Out-Null
    Assert-DedicatedArchiveDirectory $local $BackupAccountSid
    foreach ($helper in @($PSCommandPath,(Join-Path $PSScriptRoot 'postgres-daily-backup.ps1'),(Join-Path $PSScriptRoot 'copy-verified-external-backup.ps1'))) {
        Assert-DedicatedProtectedPath $helper
    }
}
$env:PGHOST = [string]$config.PGHOST
$env:PGPORT = [string]$config.PGPORT
$env:PGUSER = [string]$config.PGUSER
$env:PGDATABASE = [string]$config.PGDATABASE
$env:PGPASSFILE = [string]$config.PGPASSFILE
$env:PGSSLROOTCERT = [string]$config.PGSSLROOTCERT
$env:PGSSLMODE = 'verify-full'
# Libpq environment settings inherited from a user/service must not override
# the approved password file, hostname, or session role.
foreach ($override in @('PGPASSWORD','PGSERVICE','PGSERVICEFILE','PGHOSTADDR','PGOPTIONS','PGSSLCERT','PGSSLKEY','PGSSLCERTMODE','PGGSSENCMODE','PGREQUIREAUTH','PGSSLSNI','PGSSLNEGOTIATION','PGCHANNELBINDING','PGTARGETSESSIONATTRS')) {
    Remove-Item -LiteralPath ('Env:'+$override) -ErrorAction SilentlyContinue
}
$env:PGCONNECT_TIMEOUT = '10'
$psql = Join-Path ([string]$config.PostgresBin) 'psql.exe'
$identityCheck = & $psql -X -w -v ON_ERROR_STOP=1 -At -c @'
SELECT CASE WHEN
    current_database() = 'esterium'
    AND current_user = 'esterium_backup'
    AND session_user = current_user
    AND current_setting('default_transaction_read_only') = 'on'
    AND EXISTS (
        SELECT 1 FROM pg_roles WHERE rolname = current_user
          AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls OR rolinherit)
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_auth_members m JOIN pg_roles r ON r.oid=m.member
        WHERE r.rolname=current_user
    )
    AND EXISTS (SELECT 1 FROM pg_stat_ssl WHERE pid=pg_backend_pid() AND ssl)
    AND NOT has_database_privilege(current_user,current_database(),'CREATE')
    AND NOT has_schema_privilege(current_user,'public','CREATE')
    AND NOT EXISTS (
        SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relkind IN ('r','p','v','m','f')
          AND (c.relrowsecurity OR NOT has_table_privilege(current_user,c.oid,'SELECT')
               OR has_table_privilege(current_user,c.oid,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
               OR has_any_column_privilege(current_user,c.oid,'INSERT,UPDATE,REFERENCES'))
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relkind='S'
          AND (NOT has_sequence_privilege(current_user,c.oid,'SELECT')
               OR has_sequence_privilege(current_user,c.oid,'USAGE,UPDATE'))
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
        WHERE n.nspname='public' AND p.prosecdef
          AND has_function_privilege(current_user,p.oid,'EXECUTE')
    )
THEN 'PASS' ELSE 'REFUSED' END;
'@
if ($LASTEXITCODE -ne 0 -or [string]$identityCheck -cne 'PASS') {
    throw 'Backup identity, TLS or effective privileges refused; no dump attempted.'
}
$backupScript = Join-Path $PSScriptRoot 'postgres-daily-backup.ps1'
$checker = Join-Path $PSScriptRoot 'check-esterium-backup-integrity.ps1'
$backupArgs=@{BackupDir=$local;ExternalBackupDir=[string]$config.ExternalBackupDir;RequireExternalCopy=$true;PostgresBin=[string]$config.PostgresBin;RetentionDays=[int]$config.RetentionDays}
if ($dedicated) {
    $backupArgs.ExternalCopyAction={
        param([string]$SourceDump,[string]$DestinationDir)
        Copy-DedicatedBackupToSmb $SourceDump $DestinationDir $dedicatedIdentity
    }
}
& $backupScript @backupArgs
if (-not $dedicated) { & $checker -BackupDir $local -ExternalBackupDir ([string]$config.ExternalBackupDir) }
Write-Output 'PASS: scheduled local and off-machine backup integrity verified.'
