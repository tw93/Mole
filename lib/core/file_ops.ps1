# Mole - Safe File Operations Module
# Provides safe file deletion and manipulation functions with protection checks

#Requires -Version 5.1
Set-StrictMode -Version Latest

# Prevent multiple sourcing
if ((Get-Variable -Name 'MOLE_FILEOPS_LOADED' -Scope Script -ErrorAction SilentlyContinue) -and $script:MOLE_FILEOPS_LOADED) { return }
$script:MOLE_FILEOPS_LOADED = $true

# Import dependencies
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. "$scriptDir\base.ps1"
. "$scriptDir\log.ps1"

# ============================================================================
# Global State
# ============================================================================

$script:MoleDryRunMode = $env:MOLE_DRY_RUN -eq "1"
$script:TotalSizeCleaned = 0
$script:FilesCleaned = 0
$script:TotalItems = 0
$script:OwnerCleanups = 0
$script:MoleDryRunRecordedTargets = @{}
$script:MoleDryRunMeasuredAncestors = @{}

# ============================================================================
# Safety Validation Functions
# ============================================================================

# Bind each existing path component to its Windows volume/file identity. Path
# spelling alone cannot distinguish a directory replaced after preview/sizing.
function Get-MolePathSnapshot {
    param([string]$Path, [switch]$AllowLeafLink)

    try {
        if (-not ('Mole.SafePathIdentity' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace Mole {
    public sealed class SafePathIdentity {
        [StructLayout(LayoutKind.Sequential)]
        private struct Info {
            public uint Attributes, CreationLow, CreationHigh, AccessLow, AccessHigh;
            public uint WriteLow, WriteHigh, Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern SafeFileHandle CreateFile(string path, uint access, uint share,
            IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
        public string Identity;
        public bool Link;
        public static SafePathIdentity Read(string path) {
            using (SafeFileHandle handle = CreateFile(path, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
                Info info;
                if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return new SafePathIdentity { Identity = info.Volume + ":" + info.IndexHigh + ":" + info.IndexLow,
                    Link = (info.Attributes & 0x400) != 0 };
            }
        }
    }
}
'@ -ErrorAction Stop
        }
        $fullPath = [IO.Path]::GetFullPath($Path)
        # Device/provider paths and network roots are not automatic cleanup roots.
        if ($fullPath -notmatch '^[A-Za-z]:\\') { return $null }
        $entries = @{}
        $current = $fullPath.TrimEnd('\')
        if ($current -match '^[A-Za-z]:$') { $current += '\' }
        $leaf = $true
        while ($current) {
            $info = [Mole.SafePathIdentity]::Read($current)
            if ($info.Link -and (-not $leaf -or -not $AllowLeafLink)) { return $null }
            $entries[$current] = $info.Identity
            $parent = [IO.Path]::GetDirectoryName($current)
            if ($parent -eq $current) { break }
            $current = $parent
            $leaf = $false
        }
        return @{ Path = $fullPath; Entries = $entries; AllowLeafLink = [bool]$AllowLeafLink }
    }
    catch {
        Write-Debug "Could not bind cleanup path: $Path - $_"
        return $null
    }
}

function Test-MolePathSnapshot {
    param($Snapshot)

    if ($null -eq $Snapshot) { return $false }
    $now = Get-MolePathSnapshot -Path $Snapshot.Path -AllowLeafLink:$Snapshot.AllowLeafLink
    if ($null -eq $now -or $now.Entries.Count -ne $Snapshot.Entries.Count) { return $false }
    foreach ($path in $Snapshot.Entries.Keys) {
        if ($now.Entries[$path] -ne $Snapshot.Entries[$path]) { return $false }
    }
    return $true
}

function Test-SafePath {
    <#
    .SYNOPSIS
        Validate that a path is safe to operate on
    .DESCRIPTION
        Checks against protected paths and whitelist
    .OUTPUTS
        $true if safe, $false if protected
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        $WhitelistState = $null
    )
    
    # Must have a path
    if ([string]::IsNullOrWhiteSpace($Path)) {
        Write-Debug "Empty path rejected"
        return $false
    }
    
    # Judge the typed spelling and its resolved final path. They differ when a
    # junction, symbolic link, 8.3 name or trailing-dot alias is on the way: a
    # whitelisted root can itself be a junction, so only the typed spelling
    # matches it, and a linked `Microsoft\Credentials` or `.ssh` folder resolves
    # to a target without that segment. Identical spellings, the common case
    # for a cleanup walk, are checked once.
    $fullPath = Resolve-SafePath -Path $Path
    if (-not $fullPath) {
        Write-Debug "Could not resolve path: $Path"
        return $false
    }
    $spellings = @($fullPath)
    $lexicalPath = $null
    try { $lexicalPath = [System.IO.Path]::GetFullPath($Path) } catch { }
    if ($lexicalPath -and -not [string]::Equals($lexicalPath.TrimEnd('\'), $fullPath.TrimEnd('\'),
            [StringComparison]::OrdinalIgnoreCase)) {
        $spellings = @($lexicalPath, $fullPath)
    }
    if ($null -eq $WhitelistState) { $WhitelistState = Get-WhitelistState }
    foreach ($spelling in $spellings) {
        if (Test-ProtectedPath -Path $spelling -AlreadyResolved) {
            Write-Debug "Protected path rejected: $spelling"
            return $false
        }
        if (Test-Whitelisted -Path $spelling -State $WhitelistState) {
            Write-Debug "Whitelisted path rejected: $spelling"
            return $false
        }
    }

    return $true
}

# A junction or symbolic link points at someone else's files. Mole lists and
# removes the link itself but never walks into it: in Windows PowerShell 5.1,
# Remove-Item on a junction with children stops at an "Are you sure?" prompt,
# and answering Yes deletes the files the link points to.
function Test-IsReparsePoint {
    param([string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return ($null -ne $item) -and (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# A child's snapshot from its parent's, reading only the child. The walk has
# just verified the parent chain, so reopening every ancestor for every entry
# only repeats that check; the removal sink still rebuilds the whole chain and
# compares it, so a parent swapped after the walk is refused there. $null means
# "use Get-MolePathSnapshot instead".
function Get-MoleChildSnapshot {
    param($ParentSnapshot, [string]$Path)

    try {
        $fullPath = [IO.Path]::GetFullPath($Path)
        if (-not $fullPath.StartsWith($ParentSnapshot.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
        $info = [Mole.SafePathIdentity]::Read($fullPath)
        $entries = $ParentSnapshot.Entries.Clone()
        $entries[$fullPath] = $info.Identity
        return @{ Path = $fullPath; Entries = $entries; AllowLeafLink = $true; IsLink = $info.Link }
    }
    catch {
        Write-Debug "Could not bind child path: $Path - $_"
        return $null
    }
}

# Everything under $Path, depth first, without entering junctions or
# directory symbolic links (the link itself is listed).
function Get-TreeItemsNoFollow {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$SkipUnreadable,

        [int]$WalkSeconds = 15
    )

    $walkTimer = [Diagnostics.Stopwatch]::StartNew()
    $pending = New-Object System.Collections.Generic.Stack[string]
    $rootSnapshot = Get-MolePathSnapshot -Path $Path
    if (-not $rootSnapshot) { throw "Unverified directory: $Path" }
    $pending.Push($Path)
    $snapshots = @{ $Path = $rootSnapshot }
    while ($pending.Count -gt 0) {
        if ($walkTimer.Elapsed.TotalSeconds -ge $WalkSeconds) { throw 'Cleanup walk timed out' }
        $directory = $pending.Pop()
        if (-not (Test-MolePathSnapshot $snapshots[$directory])) { throw "Directory changed: $directory" }
        try {
            $children = @(([System.IO.DirectoryInfo]::new($directory)).EnumerateFileSystemInfos())
        }
        catch {
            if (-not $SkipUnreadable) { throw }
            continue
        }
        foreach ($item in $children) {
            if ($walkTimer.Elapsed.TotalSeconds -ge $WalkSeconds) { throw 'Cleanup walk timed out' }
            $snapshot = Get-MoleChildSnapshot -ParentSnapshot $snapshots[$directory] -Path $item.FullName
            if (-not $snapshot) { $snapshot = Get-MolePathSnapshot -Path $item.FullName -AllowLeafLink }
            if (-not $snapshot) { throw "Unverified child: $($item.FullName)" }
            $isDir = $item -is [System.IO.DirectoryInfo]
            $item.PSObject.Properties.Add([psnoteproperty]::new('PSIsContainer', $isDir))
            $item.PSObject.Properties.Add([psnoteproperty]::new('MolePathSnapshot', $snapshot))
            $item
            $isLink = ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or
                      ($snapshot.ContainsKey('IsLink') -and $snapshot.IsLink)
            if ($isDir -and -not $isLink) {
                $snapshots[$item.FullName] = $snapshot
                $pending.Push($item.FullName)
            }
        }
    }
}

# Deletes one entry; a link, file or directory, loses only its link. The entry
# is read and deleted through .NET, as the provider would: Get-Item and
# Remove-Item cost several times the deletion itself for every entry of a
# large tree. A missing entry throws, as Get-Item -ErrorAction Stop did.
function Remove-TreeEntry {
    param([string]$Path)

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $attributes = [System.IO.File]::GetAttributes($fullPath)
    $readOnly = [System.IO.FileAttributes]::ReadOnly
    if ($attributes -band [System.IO.FileAttributes]::Directory) {
        # Never recursive: a folder that gained entries after the walk fails
        # here, where Remove-Item without -Recurse would offer to delete them.
        if ($attributes -band $readOnly) {
            [System.IO.File]::SetAttributes($fullPath, $attributes -band (-bnot $readOnly))
        }
        [System.IO.Directory]::Delete($fullPath, $false)
    }
    else {
        # Remove-Item -Force's steps for a file: clear the read-only flag,
        # delete, and put the flag back on a file that stays.
        if ($attributes -band $readOnly) {
            [System.IO.File]::SetAttributes($fullPath, $attributes -band (-bnot $readOnly))
        }
        try { [System.IO.File]::Delete($fullPath) }
        catch {
            if ($attributes -band $readOnly) { try { [System.IO.File]::SetAttributes($fullPath, $attributes) } catch { } }
            throw
        }
    }
}

function Get-PathSize {
    <#
    .SYNOPSIS
        Get the size of a file or directory in bytes
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if ($null -eq $item) {
            return 0
        }

        if ($item -is [System.IO.DirectoryInfo]) {
            # A linked directory's files are not Mole's to count.
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                return 0
            }

            $walkTimer = [Diagnostics.Stopwatch]::StartNew()
            $pending = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
            $pending.Push($item)
            [long]$total = 0

            while ($pending.Count -gt 0) {
                if ($walkTimer.Elapsed.TotalSeconds -ge 15) { return 0 }
                $dir = $pending.Pop()
                try {
                    foreach ($entry in $dir.EnumerateFileSystemInfos()) {
                        if ($walkTimer.Elapsed.TotalSeconds -ge 15) { return 0 }
                        if ($entry -is [System.IO.DirectoryInfo]) {
                            if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                                $pending.Push($entry)
                            }
                        }
                        else {
                            $total += ([System.IO.FileInfo]$entry).Length
                        }
                    }
                }
                catch [System.UnauthorizedAccessException] { }
                catch [System.IO.DirectoryNotFoundException] { }
                catch [System.IO.PathTooLongException] { }
            }

            return $total
        }

        return [long]$item.Length
    }
    catch {
        return 0
    }
}

# Bytes in a tree Get-SafeDirectoryTreeItems already walked. Its Items are the
# complete, no-follow listing the removal reuses, so sizing from it avoids a
# second walk with its own time budget, where a timeout reads as 0 bytes.
function Get-ValidatedTreeSize {
    param([hashtable]$Tree)

    [long]$total = 0
    foreach ($item in @($Tree['Items'])) {
        if ($null -eq $item -or $item.PSIsContainer) { continue }
        $total += [long]$item.Length
    }
    return $total
}

function Get-PathSizeKB {
    <#
    .SYNOPSIS
        Get the size of a file or directory in kilobytes
    #>
    param([string]$Path)
    
    $bytes = Get-PathSize -Path $Path
    return [Math]::Ceiling($bytes / 1024)
}

# ============================================================================
# Safe Removal Functions
# ============================================================================

function Get-SafeDirectoryTreeItems {
    <#
    .SYNOPSIS
        Enumerate and validate every child before recursive directory removal.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        # A caller that already read the whitelist for this removal passes it.
        $WhitelistState = $null,

        [int]$WalkSeconds = 15
    )

    $rootSnapshot = Get-MolePathSnapshot -Path $Path -AllowLeafLink
    if (-not $rootSnapshot) { return @{ Success = $false; Items = @(); Reason = "path identity unavailable" } }
    # A linked directory is removed as a link; nothing under it is listed.
    if (Test-IsReparsePoint -Path $Path) {
        return @{
            Success = $true
            Items   = @()
            RootSnapshot = $rootSnapshot
        }
    }

    try {
        $items = @(Get-TreeItemsNoFollow -Path $Path -WalkSeconds $WalkSeconds)
    }
    catch {
        Write-Debug "Could not enumerate directory before removal: $Path - $_"
        return @{
            Success = $false
            Items   = @()
            Reason  = "could not list its contents: $($_.Exception.Message)"
        }
    }

    # One whitelist read for the whole tree, not one per child.
    $whitelistState = if ($null -ne $WhitelistState) { $WhitelistState } else { Get-WhitelistState }
    foreach ($item in $items) {
        if (-not (Test-SafePath -Path $item.FullName -WhitelistState $whitelistState)) {
            Write-Debug "Protected/whitelisted child rejected before recursive removal: $($item.FullName)"
            return @{
                Success = $false
                Items   = @()
                Reason  = "protected or whitelisted entry inside: $($item.FullName)"
            }
        }
    }

    return @{
        Success = $true
        Items   = $items
        RootSnapshot = $rootSnapshot
    }
}

# "incomplete: removed 12 of 40 entries; stopped at <path>: <why>", so a partly
# removed folder says how far the removal got and why it stopped.
function Format-MoleTreeRemovalDetail {
    param([hashtable]$Report)

    # Indexed: under StrictMode a missing key read as a property throws.
    $detail = "incomplete: removed $([int]$Report['Removed']) of $([int]$Report['Total']) entries"
    if ($Report['Reason']) { $detail += "; $($Report['Reason'])" }
    return $detail
}

function Test-MoleRemovalCondition {
    param([scriptblock]$CanRemove)
    if ($null -eq $CanRemove) { return $true }
    try { return [bool](& $CanRemove) }
    catch { return $false }
}

# Walks an exception chain for Win32 sharing or lock violations (error 32 / 33,
# HResult 0x80070020 / 0x80070021) without relying on localized message text.
function Test-MoleSharingViolation {
    param($Exception)

    $current = $Exception
    $depth = 0
    while ($null -ne $current -and $depth -lt 16) {
        $hr = $current.HResult
        if ($hr -eq -2147024864 -or $hr -eq -2147024863) {
            return $true
        }
        if ($current -is [System.ComponentModel.Win32Exception] -and ($current.NativeErrorCode -eq 32 -or $current.NativeErrorCode -eq 33)) {
            return $true
        }
        $current = $current.InnerException
        $depth++
    }
    return $false
}

function Remove-SafeDirectoryTree {
    <#
    .SYNOPSIS
        Remove a directory only after all descendants pass safety checks.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [hashtable]$ValidatedTree = $null,

        # Filled with how far a removal got, so an incomplete one can be recorded.
        [hashtable]$Report = $null,

        # The whitelist the caller read for this removal. Without one the tree
        # reads it once here; resolving every rule again for each child made a
        # large cache folder pay one filesystem lookup per rule per entry.
        $WhitelistState = $null,
        [scriptblock]$CanRemove = $null
    )

    if ($null -eq $Report) { $Report = @{} }
    if ($null -eq $WhitelistState) { $WhitelistState = Get-WhitelistState }
    $Report.Removed = 0
    $Report.Total = 0
    $Report.Reason = ""
    $Report.OwnerHeld = $false
    $Report.InUse = $false
    $tree = if ($null -ne $ValidatedTree) {
        $ValidatedTree
    }
    else {
        Get-SafeDirectoryTreeItems -Path $Path -WhitelistState $WhitelistState
    }

    if (-not $tree.Success -or -not (Test-SafePath $Path -WhitelistState $WhitelistState) -or
        -not (Test-MolePathSnapshot $tree.RootSnapshot)) {
        $Report.Reason = if ($tree['Reason']) { "refused: $($tree['Reason'])" } else { "refused: the folder changed or is protected" }
        return $false
    }

    $orderedItems = @()
    if ($null -ne $tree.Items) {
        $orderedItems = @($tree.Items | Sort-Object { $_.FullName.Length } -Descending)
    }
    $Report.Total = $orderedItems.Count

    if (-not (Test-MoleRemovalCondition $CanRemove)) {
        $Report.Reason = "refused: cache owner is active or unknown"
        $Report.OwnerHeld = $true
        return $false
    }

    foreach ($item in $orderedItems) {
        try {
            if (-not (Test-SafePath $item.FullName -WhitelistState $WhitelistState) -or
                -not (Test-MolePathSnapshot $item.MolePathSnapshot)) {
                $Report.Reason = "stopped at $($item.FullName): it changed or is protected"
                return $false
            }
            Remove-TreeEntry -Path $item.FullName
            $Report.Removed++
            Write-Debug "Removed child item: $($item.FullName)"
        }
        catch {
            Write-Debug "Failed to remove child item: $($item.FullName) - $_"
            if (Test-MoleSharingViolation -Exception $_.Exception) {
                $Report.InUse = ($Report.Removed -eq 0)
                $Report.Reason = if ($Report.InUse) { "in use by another process" } else { "stopped at $($item.FullName): in use by another process" }
            }
            else {
                $Report.Reason = "stopped at $($item.FullName): $($_.Exception.Message)"
            }
            return $false
        }
    }

    try {
        if (-not (Test-SafePath $Path -WhitelistState $WhitelistState) -or -not (Test-MolePathSnapshot $tree.RootSnapshot)) {
            $Report.Reason = "kept the folder itself: it changed or is protected"
            return $false
        }
        Remove-TreeEntry -Path $Path
        Write-Debug "Removed directory root: $Path"
        return $true
    }
    catch {
        Write-Debug "Failed to remove directory root: $Path - $_"
        if (Test-MoleSharingViolation -Exception $_.Exception) {
            $Report.InUse = ($Report.Removed -eq 0)
            $Report.Reason = if ($Report.InUse) { "in use by another process" } else { "kept the folder itself: in use by another process" }
        }
        else {
            $Report.Reason = "kept the folder itself: $($_.Exception.Message)"
        }
        return $false
    }
}

# The shell has a dedicated recycle operation, separate from permanent deletion.
function Move-MoleItemToRecycleBin {
    param([string]$Path, $Snapshot)

    if (-not ('Mole.RecycleOnly' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
namespace Mole {
    public static class RecycleOnly {
        // ITransferSource exposes recycling separately from permanent removal.
        // We never call RemoveItem or fall back to another deletion API.
        public static string Move(string path) {
            string destination = null;
            Exception failure = null;
            Thread thread = new Thread(new ThreadStart(delegate {
                try { destination = Recycle(path); } catch (Exception ex) { failure = ex; }
            }));
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            thread.Join();
            if (failure != null) throw new IOException("Could not recycle the leftover.", failure);
            return destination;
        }
        private static string Recycle(string path) {
            if (!Path.IsPathRooted(path) || new DriveInfo(Path.GetPathRoot(path)).DriveType != DriveType.Fixed)
                throw new IOException("A local fixed drive is required.");
            IShellItem item = null, parent = null, bin = null, recycled = null;
            object handler = null;
            try {
                Guid shellItem = typeof(IShellItem).GUID;
                Check(SHCreateItemFromParsingName(path, IntPtr.Zero, ref shellItem, out item));
                item.GetParent(out parent);
                Check(SHCreateItemFromParsingName("::{645FF040-5081-101B-9F08-00AA002F954E}", IntPtr.Zero, ref shellItem, out bin));
                Guid binding = new Guid("D5E346A1-F753-4932-B403-4574800E2498");
                Guid transfer = typeof(ITransferSource).GUID;
                parent.BindToHandler(IntPtr.Zero, ref binding, ref transfer, out handler);
                int result = ((ITransferSource)handler).RecycleItem(item, bin, 0, out recycled);
                Check(result);
                if (recycled == null || File.Exists(path) || Directory.Exists(path))
                    throw new IOException("Recycling was not completed.");
                // RecycleItem leaves the desktop bin icon as it was until the shell next refreshes it.
                SHUpdateRecycleBinIcon();
                IntPtr name;
                recycled.GetDisplayName(0x80058000, out name);
                try { return Marshal.PtrToStringUni(name); } finally { Marshal.FreeCoTaskMem(name); }
            } finally {
                Release(recycled); Release(handler); Release(bin); Release(parent); Release(item);
            }
        }
        private static void Check(int result) { if (result < 0) Marshal.ThrowExceptionForHR(result); }
        private static void Release(object value) { if (value != null) Marshal.ReleaseComObject(value); }
        [DllImport("shell32.dll")]
        private static extern void SHUpdateRecycleBinIcon();
        [DllImport("shell32.dll", CharSet=CharSet.Unicode, PreserveSig=true)]
        private static extern int SHCreateItemFromParsingName(string path, IntPtr context, ref Guid iid, out IShellItem item);
        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem {
            void BindToHandler(IntPtr context, ref Guid handler, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out object value);
            void GetParent(out IShellItem parent);
            void GetDisplayName(uint kind, out IntPtr name);
            void GetAttributes(uint mask, out uint attributes);
            void Compare(IShellItem other, uint hint, out int order);
        }
        [ComImport, Guid("00ADB003-BDE9-45C6-8E29-D09F9353E108"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ITransferSource {
            void Advise(IntPtr sink, out uint cookie);
            void Unadvise(uint cookie);
            void SetProperties(IntPtr changes);
            void OpenItem(IShellItem item, uint flags, ref Guid iid, out IntPtr value);
            void MoveItem(IShellItem item, IShellItem destination, [MarshalAs(UnmanagedType.LPWStr)] string name, uint flags, out IShellItem moved);
            [PreserveSig] int RecycleItem(IShellItem item, IShellItem destination, uint flags, out IShellItem recycled);
        }
    }
}

'@ -ErrorAction Stop
    }
    # Compilation and sizing may have taken time. Rebind the source and apply
    # the same protection/whitelist checks to its current children before moving.
    if (-not (Test-SafePath $Path) -or -not (Test-MolePathSnapshot $Snapshot)) {
        throw 'Leftover path changed or is protected.'
    }
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $tree = Get-SafeDirectoryTreeItems -Path $Path
        if (-not $tree.Success -or -not (Test-MolePathSnapshot $Snapshot)) {
            throw 'Could not verify the leftover directory.'
        }
    }
    $null = [Mole.RecycleOnly]::Move($Snapshot.Path)
}

function Remove-SafeItem {
    <#
    .SYNOPSIS
        Safely remove a file or directory with all protection checks
    .DESCRIPTION
        This is the main safe deletion function. It:
        - Validates the path is not protected
        - Checks against whitelist
        - Supports dry-run mode
        - Tracks cleanup statistics
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        
        [string]$Description = "",
        
        [switch]$Force,
        
        [switch]$Recurse,

        [switch]$Recycle,

        [scriptblock]$Guard = $null,

        # How long the identity walk may take before the folder is kept. A folder
        # the user picked by name can afford more than an automatic cleanup row.
        [int]$WalkSeconds = 15
    )
    
    # Validate path safety. One whitelist read serves this item's whole tree.
    $whitelistState = Get-WhitelistState
    if (-not (Test-SafePath -Path $Path -WhitelistState $whitelistState)) {
        Write-Debug "Skipping protected/whitelisted path: $Path"
        return $false
    }
    
    # Check if path exists
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Debug "Path does not exist: $Path"
        return $false
    }

    $pathSnapshot = Get-MolePathSnapshot -Path $Path -AllowLeafLink:(-not $Recycle)
    if (-not $pathSnapshot) { return $false }
    $isDirectory = Test-Path -LiteralPath $Path -PathType Container
    $validatedTree = $null
    if ($isDirectory) {
        $validatedTree = Get-SafeDirectoryTreeItems -Path $Path -WhitelistState $whitelistState -WalkSeconds $WalkSeconds
        if (-not $validatedTree.Success) {
            if (-not $script:MoleDryRunMode) {
                Write-MoleOperation -Action "SKIPPED" -Path $Path -Detail "refused: $($validatedTree['Reason'])"
            }
            return $false
        }
    }

    # Get size before removal
    $size = if ($null -ne $validatedTree) { Get-ValidatedTreeSize -Tree $validatedTree } else { Get-PathSize -Path $Path }
    $sizeKB = [Math]::Ceiling($size / 1024)
    $sizeHuman = Format-ByteSize -Bytes $size
    
    if (-not (Test-SafePath $Path -WhitelistState $whitelistState) -or -not (Test-MolePathSnapshot $pathSnapshot)) { return $false }

    if ($null -ne $Guard) {
        try { $allowed = & $Guard $Path } catch { return $false }
        if ($allowed -isnot [bool] -or -not $allowed) { return $false }
    }
    if (-not (Test-MolePathSnapshot $pathSnapshot)) { return $false }

    # Handle dry run
    if ($script:MoleDryRunMode) {
        if ($Recycle -and $isDirectory) {
            $previewTree = Get-SafeDirectoryTreeItems -Path $Path -WhitelistState $whitelistState
            if (-not $previewTree.Success -or -not (Test-MolePathSnapshot $pathSnapshot)) { return $false }
        }
        if (-not $Recycle) {
            $dryRunEntry = Register-MoleDryRunTarget -Path $Path -Snapshot $pathSnapshot -IsDirectory $isDirectory -ValidatedTree $validatedTree -RawSize $size
            if (-not $dryRunEntry['Counted']) {
                return $false
            }
            $countedBytes = [long]$dryRunEntry['Bytes']
            $sizeKB = [Math]::Ceiling($countedBytes / 1024)
            $sizeHuman = Format-ByteSize -Bytes $countedBytes
            $script:TotalSizeCleaned += $sizeKB
        }
        $script:FilesCleaned++
        $script:TotalItems++
        $name = if ($Description) { $Description } else { Split-Path -Leaf $Path }
        Write-DryRun "$name $($script:Colors.Yellow)($sizeHuman dry)$($script:Colors.NC)"
        Add-DryRunListEntries -Description $name -Paths @($Path)
        Set-SectionActivity
        return $true
    }
    
    # Perform removal
    try {
        if ($Recycle) {
            Move-MoleItemToRecycleBin -Path $Path -Snapshot $pathSnapshot
        }
        elseif ($isDirectory) {
            $treeReport = @{}
            if (-not (Remove-SafeDirectoryTree -Path $Path -ValidatedTree $validatedTree -Report $treeReport -WhitelistState $whitelistState)) {
                if ($treeReport['InUse']) {
                    Write-MoleOperation -Action "SKIPPED" -Path $Path -Detail $treeReport.Reason
                }
                else {
                    Write-MoleOperation -Action "FAILED" -Path $Path -Detail (Format-MoleTreeRemovalDetail $treeReport)
                }
                return $false
            }
        }
        else {
            Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        }
        Write-MoleOperation -Action $(if ($Recycle) { "RECYCLED" } else { "REMOVED" }) -Path $Path -Detail $sizeHuman
        
        # Update statistics
        if (-not $Recycle) { $script:TotalSizeCleaned += $sizeKB }
        $script:FilesCleaned++
        $script:TotalItems++
        
        # Log success
        $name = if ($Description) { $Description } else { Split-Path -Leaf $Path }
        Write-Success "$name $($script:Colors.Green)($sizeHuman)$($script:Colors.NC)"
        Set-SectionActivity
        
        return $true
    }
    catch {
        if (Test-MoleSharingViolation -Exception $_.Exception) {
            Write-Debug "Skipping in-use item $Path : $_"
            Write-MoleOperation -Action "SKIPPED" -Path $Path -Detail "in use by another process"
            if ($Recycle) { Write-Warning "Could not recycle $Path because it is in use by another process." }
            return $false
        }
        Write-Debug "Failed to remove $Path : $_"
        Write-MoleOperation -Action "FAILED" -Path $Path -Detail $_.Exception.Message
        if ($Recycle) { Write-Warning "Could not recycle $Path. Review the remaining files manually." }
        return $false
    }
}

function Remove-SafeItems {
    <#
    .SYNOPSIS
        Safely remove multiple items with a collective description
    #>
    param(
        [Parameter(Mandatory)]
        [string[]]$Paths,
        
        [string]$Description = "Items",
        [scriptblock]$CanRemove = $null
    )
    
    $totalSize = 0
    $removedCount = 0
    $failedCount = 0
    # A file whose size read as 0 may not have been measured at all.
    $sizeUnknown = $false
    $dryRunPaths = New-Object System.Collections.Generic.List[string]
    # A preview removes nothing, so one owner check after every entry is sized
    # answers for the batch; each check enumerates every process. A real run
    # still asks again right before each removal.
    $previewEntries = New-Object System.Collections.Generic.List[hashtable]
    # One whitelist read for the batch, not several per path.
    $whitelistState = Get-WhitelistState
    
    foreach ($path in $Paths) {
        if (-not (Test-SafePath -Path $path -WhitelistState $whitelistState)) {
            continue
        }
        
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }

        $pathSnapshot = Get-MolePathSnapshot -Path $path -AllowLeafLink
        if (-not $pathSnapshot) { continue }
        $isDirectory = Test-Path -LiteralPath $path -PathType Container
        $validatedTree = $null
        if ($isDirectory) {
            $validatedTree = Get-SafeDirectoryTreeItems -Path $path -WhitelistState $whitelistState
            if (-not $validatedTree.Success) {
                $failedCount++
                if (-not $script:MoleDryRunMode) {
                    Write-MoleOperation -Action "SKIPPED" -Path $path -Detail "refused: $($validatedTree['Reason'])"
                }
                continue
            }
        }
        
        $size = if ($null -ne $validatedTree) { Get-ValidatedTreeSize -Tree $validatedTree } else { Get-PathSize -Path $path }
        if (-not (Test-SafePath $path -WhitelistState $whitelistState) -or -not (Test-MolePathSnapshot $pathSnapshot)) { continue }

        if ($script:MoleDryRunMode -and $null -ne $CanRemove) {
            $previewEntries.Add(@{ Path = $path; Snapshot = $pathSnapshot; Size = $size; Tree = $validatedTree; IsDirectory = $isDirectory })
            continue
        }
        if (-not (Test-MoleRemovalCondition $CanRemove)) { continue }
        if (-not (Test-MolePathSnapshot $pathSnapshot)) { continue }

        if ($script:MoleDryRunMode) {
            $dryRunEntry = Register-MoleDryRunTarget -Path $path -Snapshot $pathSnapshot -IsDirectory $isDirectory -ValidatedTree $validatedTree -RawSize $size
            if (-not $dryRunEntry['Counted']) { continue }
            if ($null -eq $validatedTree -and $size -le 0) { $sizeUnknown = $true }
            $totalSize += [long]$dryRunEntry['Bytes']
            $removedCount++
            $dryRunPaths.Add($path)
            continue
        }
        if ($null -eq $validatedTree -and $size -le 0) { $sizeUnknown = $true }
        
        try {
            if ($isDirectory) {
                $treeReport = @{}
                if (-not (Remove-SafeDirectoryTree -Path $path -ValidatedTree $validatedTree -Report $treeReport -WhitelistState $whitelistState -CanRemove $CanRemove)) {
                    if ($treeReport['OwnerHeld'] -or $treeReport['InUse']) {
                        Write-MoleOperation -Action "SKIPPED" -Path $path -Detail $treeReport.Reason
                        continue
                    }
                    $failedCount++
                    Write-MoleOperation -Action "FAILED" -Path $path -Detail (Format-MoleTreeRemovalDetail $treeReport)
                    continue
                }
            }
            else {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            }
            Write-MoleOperation -Action "REMOVED" -Path $path -Detail (Format-ByteSize -Bytes $size)
            $totalSize += $size
            $removedCount++
        }
        catch {
            if (Test-MoleSharingViolation -Exception $_.Exception) {
                Write-Debug "Skipping in-use item: $path - $_"
                Write-MoleOperation -Action "SKIPPED" -Path $path -Detail "in use by another process"
                continue
            }
            $failedCount++
            Write-Debug "Failed to remove: $path - $_"
            Write-MoleOperation -Action "FAILED" -Path $path -Detail $_.Exception.Message
        }
    }

    if ($previewEntries.Count -gt 0 -and (Test-MoleRemovalCondition $CanRemove)) {
        foreach ($entry in $previewEntries) {
            if (-not (Test-MolePathSnapshot $entry['Snapshot'])) { continue }
            $dryRunEntry = Register-MoleDryRunTarget -Path $entry['Path'] -Snapshot $entry['Snapshot'] -IsDirectory ([bool]$entry['IsDirectory']) -ValidatedTree $entry['Tree'] -RawSize ([long]$entry['Size'])
            if (-not $dryRunEntry['Counted']) { continue }
            if ($null -eq $entry['Tree'] -and $entry['Size'] -le 0) { $sizeUnknown = $true }
            $totalSize += [long]$dryRunEntry['Bytes']
            $removedCount++
            $dryRunPaths.Add($entry['Path'])
        }
    }

    if ($removedCount -gt 0) {
        $sizeKB = [Math]::Ceiling($totalSize / 1024)
        $sizeHuman = Format-ByteSize -Bytes $totalSize
        
        # A dry run counts what it would remove, so its summary can report it.
        $script:TotalSizeCleaned += $sizeKB
        $script:FilesCleaned += $removedCount
        $script:TotalItems++
        $noun = if ($removedCount -eq 1) { 'item' } else { 'items' }
        # Empty folders still count, but a measured 0B row is noise.
        if ($totalSize -eq 0 -and -not $sizeUnknown) {
            if ($script:MoleDryRunMode) { Add-DryRunListEntries -Description $Description -Paths $dryRunPaths.ToArray() }
            Set-SectionActivity
            return
        }
        if ($script:MoleDryRunMode) {
            Write-DryRun "$Description $($script:Colors.Yellow)($removedCount $noun, $sizeHuman dry)$($script:Colors.NC)"
            Add-DryRunListEntries -Description $Description -Paths $dryRunPaths.ToArray()
        }
        else {
            Write-Success "$Description $($script:Colors.Green)($removedCount $noun, $sizeHuman)$($script:Colors.NC)"
        }
        Set-SectionActivity
    }
}

# Appends a dry run's paths to the preview list clean.ps1 announces. Commands
# that set no list (purge, uninstall) write nothing.
function Add-DryRunListEntries {
    param(
        [string]$Description,
        [string[]]$Paths
    )

    if (-not (Test-Path variable:script:ExportListFile) -or -not $script:ExportListFile) {
        return
    }
    if (-not $Paths -or $Paths.Count -eq 0) {
        return
    }
    $lines = @("# $Description") + $Paths + @("")
    Add-Content -Path $script:ExportListFile -Value $lines -ErrorAction SilentlyContinue
}

# ============================================================================
# Pattern-Based Cleanup Functions
# ============================================================================

# A file's age is the newer of its write and creation times: a freshly unpacked
# or copied file keeps its old write time and is not old.
function Test-MoleOlderThan {
    param($Item, [datetime]$Cutoff)
    return $Item.LastWriteTime -lt $Cutoff -and $Item.CreationTime -lt $Cutoff
}

function Remove-OldFiles {
    <#
    .SYNOPSIS
        Remove files older than specified days
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        
        [int]$DaysOld = 7,
        
        [string]$Filter = "*",
        
        [string]$Description = "Old files"
    )
    
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    
    $rootSnapshot = Get-MolePathSnapshot -Path $Path
    if (-not $rootSnapshot) { return }
    $cutoffDate = (Get-Date).AddDays(-$DaysOld)
    
    $oldFiles = Get-ChildItem -LiteralPath $Path -Filter $Filter -File -Force -ErrorAction SilentlyContinue |
                Where-Object { (Test-MoleOlderThan $_ $cutoffDate) }
    
    if ($oldFiles -and (Test-MolePathSnapshot $rootSnapshot)) {
        $paths = $oldFiles | ForEach-Object { $_.FullName }
        Remove-SafeItems -Paths $paths -Description "$Description (>${DaysOld}d old)"
    }
}

function Clear-DirectoryContents {
    <#
    .SYNOPSIS
        Clear all contents of a directory but keep the directory itself
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        
        [string]$Description = "",
        [scriptblock]$CanRemove = $null
    )
    
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    
    if (-not (Test-SafePath -Path $Path)) {
        return
    }
    
    if (-not (Test-MoleRemovalCondition $CanRemove)) { return }

    $rootSnapshot = Get-MolePathSnapshot -Path $Path
    if (-not $rootSnapshot) { return }
    try { $items = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop) }
    catch { return }
    if ($items -and (Test-MolePathSnapshot $rootSnapshot)) {
        $paths = $items | ForEach-Object { $_.FullName }
        $desc = if ($Description) { $Description } else { Split-Path -Leaf $Path }
        Remove-SafeItems -Paths $paths -Description $desc -CanRemove $CanRemove
    }
}

# ============================================================================
# Statistics Functions
# ============================================================================

function Get-CleanupStats {
    <#
    .SYNOPSIS
        Get current cleanup statistics
    #>
    return @{
        TotalSizeKB   = $script:TotalSizeCleaned
        TotalSizeHuman = Format-ByteSize -Bytes ($script:TotalSizeCleaned * 1024)
        FilesCleaned  = $script:FilesCleaned
        TotalItems    = $script:TotalItems
        OwnerCleanups = $script:OwnerCleanups
    }
}

function Reset-DryRunLedger {
    $script:MoleDryRunRecordedTargets = @{}
    $script:MoleDryRunMeasuredAncestors = @{}
}

function Get-MoleDryRunPathKey {
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $fullPath = $null
    try { $fullPath = [System.IO.Path]::GetFullPath($Path) } catch { return '' }
    if (-not $fullPath) { return '' }
    $trimmed = $fullPath.TrimEnd('\')
    if ($trimmed -match '^[A-Za-z]:$') { $trimmed += '\' }
    return "path:$($trimmed.ToLowerInvariant())"
}

function Get-MoleDryRunTargetKeys {
    param([string]$Path, $Snapshot = $null)

    $keys = New-Object System.Collections.Generic.List[string]
    $pathKey = Get-MoleDryRunPathKey -Path $Path
    if ($pathKey) { $keys.Add($pathKey) }
    if ($Snapshot -is [hashtable] -and $Snapshot.ContainsKey('Path') -and $Snapshot['Path']) {
        $snapPath = [string]$Snapshot['Path']
        $snapKey = Get-MoleDryRunPathKey -Path $snapPath
        if ($snapKey -and -not $keys.Contains($snapKey)) { $keys.Add($snapKey) }
        if ($Snapshot.ContainsKey('Entries') -and $Snapshot['Entries'] -is [hashtable]) {
            $entries = $Snapshot['Entries']
            $leafLookup = $snapPath.TrimEnd('\')
            if ($leafLookup -match '^[A-Za-z]:$') { $leafLookup += '\' }
            $leafId = $null
            if ($entries.ContainsKey($leafLookup)) { $leafId = [string]$entries[$leafLookup] }
            elseif ($entries.ContainsKey($snapPath)) { $leafId = [string]$entries[$snapPath] }
            else {
                foreach ($entryKey in $entries.Keys) {
                    $normKey = ([string]$entryKey).TrimEnd('\')
                    if ($normKey -match '^[A-Za-z]:$') { $normKey += '\' }
                    if ([string]::Equals($normKey, $leafLookup, [StringComparison]::OrdinalIgnoreCase)) {
                        $leafId = [string]$entries[$entryKey]
                        break
                    }
                }
            }
            if ($leafId) {
                $idKey = "id:$leafId"
                if (-not $keys.Contains($idKey)) { $keys.Add($idKey) }
            }
        }
    }
    return $keys.ToArray()
}

function Get-MoleDryRunAncestorKeys {
    param([string]$Path, $Snapshot = $null)

    $keys = New-Object System.Collections.Generic.List[string]
    $candidates = @($Path)
    if ($Snapshot -is [hashtable] -and $Snapshot.ContainsKey('Path') -and $Snapshot['Path']) {
        $candidates += [string]$Snapshot['Path']
    }
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $current = $null
        try { $current = [System.IO.Path]::GetFullPath($candidate).TrimEnd('\') } catch { continue }
        while ($current) {
            $parent = [System.IO.Path]::GetDirectoryName($current)
            if ([string]::IsNullOrEmpty($parent) -or $parent -eq $current) { break }
            $parentKey = Get-MoleDryRunPathKey -Path $parent
            if ($parentKey -and -not $keys.Contains($parentKey)) { $keys.Add($parentKey) }
            $current = $parent
        }
    }
    if ($Snapshot -is [hashtable] -and $Snapshot.ContainsKey('Path') -and $Snapshot.ContainsKey('Entries') -and $Snapshot['Entries'] -is [hashtable]) {
        $leafLookup = ([string]$Snapshot['Path']).TrimEnd('\')
        if ($leafLookup -match '^[A-Za-z]:$') { $leafLookup += '\' }
        $entries = $Snapshot['Entries']
        foreach ($entryKey in $entries.Keys) {
            $normKey = ([string]$entryKey).TrimEnd('\')
            if ($normKey -match '^[A-Za-z]:$') { $normKey += '\' }
            if (-not [string]::Equals($normKey, $leafLookup, [StringComparison]::OrdinalIgnoreCase)) {
                $ancId = [string]$entries[$entryKey]
                if ($ancId) {
                    $idKey = "id:$ancId"
                    if (-not $keys.Contains($idKey)) { $keys.Add($idKey) }
                }
            }
        }
    }
    return $keys.ToArray()
}

# A real cleanup deletes each target once, so a later rule sees the file or
# directory already gone. In dry-run mode nothing is removed from disk; record
# each accepted target and measured directory tree so overlapping rules count
# shared bytes and items once without suppressing real runs.
function Register-MoleDryRunTarget {
    param(
        [Parameter(Mandatory)]
        [string]$Path,
        $Snapshot = $null,
        [bool]$IsDirectory = $false,
        [hashtable]$ValidatedTree = $null,
        [long]$RawSize = 0
    )

    if ($null -eq $script:MoleDryRunRecordedTargets) { $script:MoleDryRunRecordedTargets = @{} }
    if ($null -eq $script:MoleDryRunMeasuredAncestors) { $script:MoleDryRunMeasuredAncestors = @{} }

    $targetKeys = @(Get-MoleDryRunTargetKeys -Path $Path -Snapshot $Snapshot)
    foreach ($key in $targetKeys) {
        if ($key -and $script:MoleDryRunRecordedTargets.ContainsKey($key)) {
            return @{ Counted = $false; Bytes = 0L }
        }
    }
    foreach ($key in @(Get-MoleDryRunAncestorKeys -Path $Path -Snapshot $Snapshot)) {
        if ($key -and $script:MoleDryRunMeasuredAncestors.ContainsKey($key)) {
            return @{ Counted = $false; Bytes = 0L }
        }
    }

    $isRealDirectory = $IsDirectory -and ($null -ne $ValidatedTree) -and (-not (Test-IsReparsePoint -Path $Path))
    [long]$netBytes = $RawSize
    $fullyCoveredByDescendants = $false

    if ($isRealDirectory -and $script:MoleDryRunRecordedTargets.Count -gt 0) {
        $treeItems = @($ValidatedTree['Items'])
        if ($treeItems.Count -gt 0) {
            $seenRecords = @{}
            [long]$alreadyCountedBytes = 0
            $hasUncoveredItem = $false
            foreach ($item in $treeItems) {
                if ($null -eq $item) { continue }
                $itemSnap = if ($item.PSObject.Properties['MolePathSnapshot']) { $item.MolePathSnapshot } else { $null }
                $itemCovered = $false
                foreach ($itemKey in @(Get-MoleDryRunTargetKeys -Path $item.FullName -Snapshot $itemSnap)) {
                    if ($itemKey -and $script:MoleDryRunRecordedTargets.ContainsKey($itemKey)) {
                        $itemCovered = $true
                        $rec = $script:MoleDryRunRecordedTargets[$itemKey]
                        $recId = [string]$rec['RecordId']
                        if ($recId -and -not $seenRecords.ContainsKey($recId)) {
                            $seenRecords[$recId] = $true
                            $alreadyCountedBytes += [long]$rec['Bytes']
                        }
                    }
                }
                if (-not $itemCovered) {
                    foreach ($ancKey in @(Get-MoleDryRunAncestorKeys -Path $item.FullName -Snapshot $itemSnap)) {
                        if ($ancKey -and $script:MoleDryRunMeasuredAncestors.ContainsKey($ancKey)) {
                            $itemCovered = $true
                            break
                        }
                    }
                }
                if (-not $itemCovered) {
                    $hasUncoveredItem = $true
                }
            }
            $netBytes = [Math]::Max(0L, [long]$RawSize - [long]$alreadyCountedBytes)
            if (-not $hasUncoveredItem -and $seenRecords.Count -gt 0) {
                $fullyCoveredByDescendants = $true
            }
        }
    }

    $recordId = [guid]::NewGuid().ToString('N')
    $record = @{ RecordId = $recordId; Bytes = $(if ($fullyCoveredByDescendants) { 0L } else { $netBytes }) }
    foreach ($key in $targetKeys) {
        if ($key) { $script:MoleDryRunRecordedTargets[$key] = $record }
    }
    if ($isRealDirectory) {
        foreach ($key in $targetKeys) {
            if ($key) { $script:MoleDryRunMeasuredAncestors[$key] = $true }
        }
    }

    if ($fullyCoveredByDescendants) {
        return @{ Counted = $false; Bytes = 0L }
    }
    return @{ Counted = $true; Bytes = $netBytes }
}

function Reset-CleanupStats {
    <#
    .SYNOPSIS
        Reset cleanup statistics
    #>
    $script:TotalSizeCleaned = 0
    $script:FilesCleaned = 0
    $script:TotalItems = 0
    $script:OwnerCleanups = 0
    Reset-DryRunLedger
}

function Set-DryRunMode {
    <#
    .SYNOPSIS
        Enable or disable dry-run mode
    #>
    param([bool]$Enabled)
    $script:MoleDryRunMode = $Enabled
    Reset-DryRunLedger
}

function Test-DryRunMode {
    <#
    .SYNOPSIS
        Check if dry-run mode is enabled
    #>
    return $script:MoleDryRunMode
}

# ============================================================================
# Exports (functions are available via dot-sourcing)
# ============================================================================
# Functions: Test-SafePath, Get-PathSize, Remove-SafeItem, etc.
