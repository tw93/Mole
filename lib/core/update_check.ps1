# Optional, bounded update notices. Never install anything from this path.
#Requires -Version 5.1

function Test-MoleErrorRedirected { [Console]::IsErrorRedirected }

function Test-MoleUpdateNoticeAllowed {
    param([string]$CommandName, [string[]]$Arguments)
    if (-not (Test-MoleInteractiveOutput) -or (Test-MoleErrorRedirected)) { return $false }
    if ($env:MOLE_DRY_RUN -eq '1') { return $false }
    if ($CommandName -and $CommandName -notin @('clean', 'uninstall', 'optimize', 'purge', 'installer', 'analyze', 'status')) { return $false }
    foreach ($argument in $Arguments) {
        if ($argument -eq '--') { break }
        if ($argument -match '^--?(json|ndjson|watch|help|h|version|v|list|dry-run|whitelist)([=:]|$)') { return $false }
    }
    return $true
}

function Get-MoleAvailableVersion {
    param([string]$Method)
    # Check the install's own channel: a GitHub release need not be in winget yet.
    $headers = @{ 'User-Agent' = 'Mole-CLI-Windows'; Accept = 'application/vnd.github+json' }
    if ($Method -eq 'Scoop') {
        $data = Invoke-RestMethod -Uri 'https://raw.githubusercontent.com/ScoopInstaller/Main/master/bucket/mole.json' -TimeoutSec 10 -Headers $headers
        $versions = @($data.version)
    }
    elseif ($Method -eq 'Chocolatey') {
        # The community feed answers only in Atom XML; IsApproved skips a version still in moderation.
        $feed = Invoke-WebRequest -UseBasicParsing -Uri "https://community.chocolatey.org/api/v2/Packages()?`$filter=Id%20eq%20'mole'%20and%20IsLatestVersion%20and%20IsApproved&`$select=Version" -TimeoutSec 10 -Headers @{ 'User-Agent' = 'Mole-CLI-Windows' }
        $versions = @([regex]::Matches([string]$feed.Content, '<d:Version>([^<]*)</d:Version>') | ForEach-Object { $_.Groups[1].Value })
    }
    elseif ($Method -eq 'winget') {
        $data = Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/t/tw93/MoleCLI' -TimeoutSec 10 -Headers $headers
        $versions = @($data | Where-Object { $_.type -eq 'dir' } | ForEach-Object { $_.name })
    }
    else {
        $data = Invoke-RestMethod -Uri 'https://api.github.com/repos/tw93/Mole/releases?per_page=100' -TimeoutSec 10 -Headers $headers
        $versions = @(foreach ($release in $data) {
            if (-not $release.draft -and -not $release.prerelease -and $release.tag_name -cmatch '^V([0-9]+\.[0-9]+\.[0-9]+)-windows$') {
                $Matches[1]
            }
        })
    }
    return $versions | Where-Object { $_ -match '^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$' } |
        Sort-Object { [version]$_ } -Descending | Select-Object -First 1
}

function Read-MoleUpdateState {
    param([string]$Path, [string]$Key)
    try {
        $state = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        if ($state.Schema -ne 1 -or $state.Key -ne $Key) { return $null }
        $age = [DateTime]::UtcNow.Ticks - [long]$state.CheckedTicks
        if ($age -lt 0 -or $state.Interval -notin @(3600, 86400)) { return $null }
        return $state
    }
    catch { return $null }
}

function Write-MoleUpdateState {
    param([string]$Path, $State)
    # Do not follow a redirected cache location, including an elevated invocation.
    $parent = [IO.DirectoryInfo](Split-Path -Parent $Path)
    while ($null -ne $parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked update cache' }
        $parent = $parent.Parent
    }
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Linked update cache' }
    $temporary = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, ($State | ConvertTo-Json -Compress))
        Move-Item -LiteralPath $temporary -Destination $Path -Force -ErrorAction Stop
    }
    finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Invoke-MoleUpdateLookup {
    param([string]$Path, [string]$Key, [string]$Method)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $latest = Get-MoleAvailableVersion -Method $Method
        if (-not $latest) { return }
        $state = Read-MoleUpdateState -Path $Path -Key $Key
        if ($null -eq $state) { return }
        $state.Latest = $latest
        $state.CheckedTicks = [DateTime]::UtcNow.Ticks
        $state.Interval = 86400
        Write-MoleUpdateState -Path $Path -State $state
    }
    catch { } # Offline, rate-limited and unavailable channels remain quiet.
}

function Start-MoleUpdateCheck {
    param([string]$RootDir, [string]$Version, [string]$Method)
    try {
        if ($Version -notmatch '^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$') { return $null }
        $path = Join-Path (Get-CachePath) 'update-check.json'
        $key = "$RootDir|$Version|$Method"
        $context = @{ Path = $path; Key = $key; Version = $Version; Method = $Method }
        $state = Read-MoleUpdateState -Path $path -Key $key
        if ($null -ne $state -and ([DateTime]::UtcNow.Ticks - [long]$state.CheckedTicks) -lt ([long]$state.Interval * [TimeSpan]::TicksPerSecond)) { return $context }
        Write-MoleUpdateState -Path $path -State @{ Schema = 1; Key = $key; CheckedTicks = [DateTime]::UtcNow.Ticks; Interval = 3600; Latest = '' }
        # A short-lived hidden worker survives a quick menu exit; the foreground
        # never waits for networking. Every argument is a quoted literal.
        $module = Join-Path $RootDir 'lib\core\update_check.ps1'
        $quoted = @($module, $path, $key, $Method) | ForEach-Object { "'" + [regex]::Replace($_, "['\u2018\u2019\u201A\u201B]", '$&$&') + "'" }
        $command = "`$ErrorActionPreference='Stop'; `$ProgressPreference='SilentlyContinue'; . $($quoted[0]); Invoke-MoleUpdateLookup -Path $($quoted[1]) -Key $($quoted[2]) -Method $($quoted[3])"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $start = New-Object Diagnostics.ProcessStartInfo
        $hostName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
        $start.FileName = Join-Path $PSHOME $hostName
        $start.Arguments = "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $process = [Diagnostics.Process]::Start($start)
        $process.Dispose()
        return $context
    }
    catch { return $null }
}

function Get-MoleUpdateNotice {
    param($Context)
    if ($null -eq $Context) { return }
    $state = Read-MoleUpdateState -Path $Context.Path -Key $Context.Key
    if ($null -eq $state -or $state.Latest -notmatch '^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$') { return }
    if (([DateTime]::UtcNow.Ticks - [long]$state.CheckedTicks) -ge [TimeSpan]::TicksPerDay) { return }
    if ([version]$state.Latest -le [version]$Context.Version) { return }
    switch ($Context.Method) {
        'winget' { $action = 'run winget upgrade tw93.MoleCLI' }
        'Scoop' { $action = 'run scoop update mole' }
        'Chocolatey' { $action = 'run choco upgrade mole' }
        'Source' { $action = 'run mo update' }
        default { $action = "download https://github.com/tw93/Mole/releases/tag/V$($state.Latest)-windows" }
    }
    return "Update $($state.Latest) available, $action"
}

function Show-MoleUpdateNotice {
    param($Context)
    try {
        $notice = Get-MoleUpdateNotice -Context $Context
        if ($notice) { Write-Host $notice -ForegroundColor Yellow }
    }
    catch { }
}

# The first items of a release's "### Changelog" list, each cut to its title:
# the release notes write every item as "Title: detail".
function Get-MoleReleaseHighlightTitles {
    param([string]$Body, [int]$Limit = 4)
    $titles = New-Object 'System.Collections.Generic.List[string]'
    $inList = $false
    foreach ($line in ($Body -split "`r?`n")) {
        if ($line.StartsWith('### Changelog')) { $inList = $true; continue }
        if (-not $inList) { continue }
        if ($line.StartsWith('### ')) { break }
        if ($line -notmatch '^[0-9]+\.\s+(.+)$') { continue }
        $item = $Matches[1]
        $cut = $item.IndexOf(': ')
        if ($cut -gt 0) { $item = $item.Substring(0, $cut) }
        $titles.Add($item)
        if ($titles.Count -ge $Limit) { break }
    }
    return $titles.ToArray()
}

function Test-MoleReleaseHighlightOutput { -not [Console]::IsOutputRedirected }

# After `mo update` moved the source to a new version, a few lines on what that
# version changed, read from its published release (maintainer 2026-11-01).
# Best effort and terminal only: offline, a rate limit, an unpublished tag or a
# body without the list prints nothing and never changes the update's result.
function Show-MoleReleaseHighlights {
    param([string]$Version)
    try {
        if (-not (Test-MoleReleaseHighlightOutput)) { return }
        if ($Version -notmatch '^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$') { return }
        $headers = @{ 'User-Agent' = 'Mole-CLI-Windows'; Accept = 'application/vnd.github+json' }
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/tw93/Mole/releases/tags/V$Version-windows" -TimeoutSec 3 -Headers $headers -ErrorAction Stop
        $body = $release.PSObject.Properties['body']
        if (-not $body) { return }
        $titles = @(Get-MoleReleaseHighlightTitles -Body ([string]$body.Value) -Limit 4)
        if ($titles.Count -eq 0) { return }
        Write-Host ""
        Write-Host "What's new in $Version"
        foreach ($title in $titles) { Write-Host ("  " + [char]0x2022 + " " + $title) }
        Write-Host "  https://github.com/tw93/Mole/releases/tag/V$Version-windows" -ForegroundColor DarkGray
        Write-Host ""
    }
    catch { }
}
