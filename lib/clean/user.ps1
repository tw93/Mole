# Mole - User Cleanup Module
# Cleans user-level temporary files and caches

#Requires -Version 5.1
Set-StrictMode -Version Latest

# Prevent multiple sourcing
if ((Get-Variable -Name 'MOLE_CLEAN_USER_LOADED' -Scope Script -ErrorAction SilentlyContinue) -and $script:MOLE_CLEAN_USER_LOADED) { return }
$script:MOLE_CLEAN_USER_LOADED = $true

# Import dependencies
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. "$scriptDir\..\core\base.ps1"
. "$scriptDir\..\core\log.ps1"
. "$scriptDir\..\core\file_ops.ps1"
. "$PSScriptRoot\cache_guard.ps1"

# ============================================================================
# Windows Temp Files Cleanup
# ============================================================================

function Clear-UserTempFiles {
    <#
    .SYNOPSIS
        Clean user temporary files
    #>
    param([int]$DaysOld = 7)
    
    # User temp directory
    $userTemp = $env:TEMP
    if ($userTemp -and (Test-Path -LiteralPath $userTemp -PathType Container)) {
        Remove-OldFiles -Path $userTemp -DaysOld $DaysOld -Description "User temp files"
    }
    
}

# ============================================================================
# Windows Error Reports Cleanup
# ============================================================================

# A report is retained as a whole when any descendant is recent or unreadable.
# The same bounded check runs after sizing and at the removal boundary.
function Test-MoleOldErrorReport {
    param([string]$Path, [datetime]$Cutoff, [int]$MaxEntries = 4096, [double]$Seconds = 2)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $pending = New-Object 'System.Collections.Generic.Stack[System.IO.FileSystemInfo]'
    $seen = 0
    try {
        $rootItem = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        $pending.Push($rootItem)
        while ($pending.Count -gt 0) {
            if (++$seen -gt $MaxEntries -or $timer.Elapsed.TotalSeconds -gt $Seconds) { return $false }
            $item = $pending.Pop()
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
                $item.LastWriteTime -ge $Cutoff -or $item.CreationTime -ge $Cutoff) { return $false }
            if ($item -is [IO.DirectoryInfo]) {
                foreach ($child in $item.EnumerateFileSystemInfos()) {
                    if ($pending.Count + $seen -ge $MaxEntries -or $timer.Elapsed.TotalSeconds -gt $Seconds) { return $false }
                    $pending.Push($child)
                }
            }
        }
        return $true
    }
    catch { return $false }
}

function Clear-ErrorReports {
    param([int]$DaysOld = 7)
    $cutoff = (Get-Date).AddDays(-$DaysOld)
    # Keep the WER collection roots; each report has its own age and guard.
    foreach ($root in @(
        "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportArchive",
        "$env:LOCALAPPDATA\Microsoft\Windows\WER\ReportQueue",
        "$env:LOCALAPPDATA\CrashDumps"
    )) {
        $snapshot = Get-MolePathSnapshot -Path $root
        if (-not $snapshot) { continue }
        $reports = New-Object 'System.Collections.Generic.List[System.IO.FileSystemInfo]'
        $scan = [Diagnostics.Stopwatch]::StartNew()
        $complete = $true
        try {
            foreach ($entry in ([IO.DirectoryInfo]::new($root)).EnumerateFileSystemInfos()) {
                if ($reports.Count -ge 4096 -or $scan.Elapsed.TotalSeconds -gt 2) { $complete = $false; break }
                $reports.Add($entry)
            }
        }
        catch { $complete = $false }
        if (-not $complete -or $scan.Elapsed.TotalSeconds -gt 2) { continue }
        if (-not (Test-MolePathSnapshot $snapshot)) { continue }
        foreach ($report in $reports) {
            if ($root -eq "$env:LOCALAPPDATA\CrashDumps" -and
                (($report -is [IO.DirectoryInfo]) -or $report.Extension -ine '.dmp')) { continue }
            $reportPath = $report.FullName
            if (-not (Test-MoleOldErrorReport -Path $reportPath -Cutoff $cutoff)) { continue }
            $guard = { (Test-MolePathSnapshot $snapshot) -and (Test-MoleOldErrorReport -Path $reportPath -Cutoff $cutoff) }
            Remove-SafeItems -Paths @($reportPath) -Description 'Error reports' -CanRemove $guard
        }
    }
}

# ============================================================================
# Squirrel Installer Staging Cleanup
# ============================================================================

function Test-MoleSquirrelIdle {
    if (-not (Test-MoleCacheOwnerIdle -Names @('Update', 'Squirrel'))) { return $false }
    if (-not $env:TEMP -or -not [IO.Directory]::Exists($env:TEMP)) { return $true }
    try {
        foreach ($lock in [IO.Directory]::EnumerateFileSystemEntries($env:TEMP, '.squirrel-lock-*')) {
            try { $attr = [IO.File]::GetAttributes($lock) }
            catch [IO.FileNotFoundException] { continue }
            if ($attr -band ([IO.FileAttributes]::ReparsePoint -bor [IO.FileAttributes]::Directory)) { return $false }
            ([IO.File]::Open($lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)).Dispose()
        }
        return $true
    }
    catch { return $false }
}

function Clear-SquirrelTemp {
    param([int]$DaysOld = 7)
    if (-not $env:LOCALAPPDATA) { return }
    $root = Join-Path $env:LOCALAPPDATA 'SquirrelTemp'
    $snapshot = Get-MolePathSnapshot -Path $root
    if (-not $snapshot) { return }
    $cutoff = (Get-Date).AddDays(-$DaysOld)
    try { $entries = @([IO.Directory]::EnumerateFileSystemEntries($root) | Select-Object -First 256) }
    catch { return }
    if (-not (Test-MolePathSnapshot $snapshot) -or -not (Test-MoleSquirrelIdle)) { return }
    foreach ($entry in $entries) {
        $entryPath = $entry
        if (-not (Test-MoleOldErrorReport -Path $entryPath -Cutoff $cutoff -MaxEntries 50000 -Seconds 10)) { continue }
        $guard = { (Test-MolePathSnapshot $snapshot) -and (Test-MoleSquirrelIdle) -and (Test-MoleOldErrorReport -Path $entryPath -Cutoff $cutoff -MaxEntries 50000 -Seconds 10) }
        Remove-SafeItems -Paths @($entryPath) -Description 'Squirrel installer temp' -CanRemove $guard
    }
}

# ============================================================================
# Electron Updater Cache Cleanup
# ============================================================================

# %LOCALAPPDATA%\<app>-updater, as on macOS: removed whole unless a
# pending\temp-* download is open. Needs installer.exe or pending.
function Test-MoleElectronUpdaterDownloading {
    param([string]$Root)
    $pending = Join-Path $Root 'pending'
    try {
        if (-not [IO.Directory]::Exists($pending) -or ([IO.File]::GetAttributes($pending) -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        $partial = @([IO.Directory]::EnumerateFiles($pending) | Where-Object {
            $name = [IO.Path]::GetFileName($_)
            ($name -like 'temp-*' -or $name -match '^\d+-temp-') -and -not ([IO.File]::GetAttributes($_) -band [IO.FileAttributes]::ReparsePoint)
        })
    }
    catch { return $true }
    if ($partial.Count -eq 0) { return $false }
    return (Test-MoleFilesInUse -Paths $partial) -ne $false
}

function Clear-ElectronUpdaterCaches {
    if (-not $env:LOCALAPPDATA) { return }
    try { $roots = @([IO.Directory]::EnumerateDirectories($env:LOCALAPPDATA, '*-updater')) }
    catch { return }
    foreach ($root in $roots) {
        $updater = $root
        try { $isLink = [bool]([IO.File]::GetAttributes($updater) -band [IO.FileAttributes]::ReparsePoint) }
        catch { continue }
        if ($isLink -or [IO.Path]::GetFileName($updater) -eq '-updater') { continue }
        if (-not [IO.File]::Exists((Join-Path $updater 'installer.exe')) -and -not [IO.Directory]::Exists((Join-Path $updater 'pending'))) { continue }
        if (Test-MoleElectronUpdaterDownloading -Root $updater) { continue }
        Remove-SafeItems -Paths @($updater) -Description 'Electron updater cache' -CanRemove { -not (Test-MoleElectronUpdaterDownloading -Root $updater) }
    }
}

# ============================================================================
# Log Files Cleanup
# ============================================================================

function Clear-UserLogs {
    <#
    .SYNOPSIS
        Clean old log files from common locations
    #>
    param([int]$DaysOld = 7)
    
    $logLocations = @(
        "$env:LOCALAPPDATA\Temp\*.log"
        "$env:APPDATA\*.log"
    )
    
    $normalizedTemp = if ($env:TEMP) { [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') } else { '' }
    foreach ($location in $logLocations) {
        $parent = Split-Path -Parent $location
        $filter = Split-Path -Leaf $location
        if ($normalizedTemp -and (Test-Path -LiteralPath $parent -PathType Container)) {
            $normalizedParent = [IO.Path]::GetFullPath($parent).TrimEnd('\')
            if ($normalizedParent -ieq $normalizedTemp) {
                continue
            }
        }
        Remove-OldFiles -Path $parent -DaysOld $DaysOld -Filter $filter -Description "Old log files"
    }
}

# ============================================================================
# Main User Cleanup Function
# ============================================================================

function Invoke-UserCleanup {
    <#
    .SYNOPSIS
        Run all user-level cleanup tasks
    #>
    param(
        [int]$TempDaysOld = 7,
        [int]$LogDaysOld = 7
    )
    
    Start-Section "User essentials"
    
    # Always clean these
    Clear-UserTempFiles -DaysOld $TempDaysOld
    $script:MoleUserTempCleanedDays = $TempDaysOld
    Clear-SquirrelTemp -DaysOld $TempDaysOld
    Clear-ElectronUpdaterCaches
    Clear-ErrorReports -DaysOld 7
    Clear-UserLogs -DaysOld $LogDaysOld
    
    Stop-Section
}

# ============================================================================
# Exports
# ============================================================================
# Functions: Clear-UserTempFiles, etc.
