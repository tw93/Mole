# Rows synced from Mole for Windows and Mole CLI (macOS) on 2026-11-27: Cargo's
# download copies, owner guards on direct-delete developer rows, Epic webcache
# generations, Office and Drive temp guards, CrashDumps age under --system, and
# the Windows Installer wait before an MSI uninstall.
BeforeAll {
    $root = Split-Path -Parent $PSScriptRoot
    . "$root\lib\clean\dev.ps1"
    . "$root\lib\clean\apps.ps1"
    . "$root\lib\clean\system.ps1"
    $source = Join-Path $root 'bin\uninstall.ps1'
    $script:UninstallAst = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$null, [ref]$null)
    foreach ($name in 'Test-MoleInstallerBusy', 'Wait-MoleInstallerIdle') {
        $definition = $script:UninstallAst.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
        }, $true)
        if ($definition) { . ([scriptblock]::Create($definition.Extent.Text)) }
    }
    $script:SavedLocalAppData = $env:LOCALAPPDATA
    $script:SavedAppData = $env:APPDATA
}

AfterAll {
    $env:LOCALAPPDATA = $script:SavedLocalAppData
    $env:APPDATA = $script:SavedAppData
}

Describe 'Cargo and rustup download copies' {
    It 'Leaves registry\cache and rustup downloads to their rows and whitelists the rest' {
        # Only the defaults: a whitelist file on the machine running the tests must not decide this.
        $savedWhitelist = $script:Config.WhitelistFile
        $script:Config.WhitelistFile = Join-Path $TestDrive 'no-whitelist.txt'
        try { $state = Get-WhitelistState }
        finally { $script:Config.WhitelistFile = $savedWhitelist }
        Test-Whitelisted -Path "$env:USERPROFILE\.cargo\registry\cache\index.crates.io-1\serde-1.0.crate" -State $state | Should -BeFalse
        Test-Whitelisted -Path "$env:USERPROFILE\.rustup\downloads\abc.partial" -State $state | Should -BeFalse
        foreach ($kept in "$env:USERPROFILE\.cargo\registry\src\index.crates.io-1\serde-1.0\lib.rs",
            "$env:USERPROFILE\.cargo\registry\index\cache\x", "$env:USERPROFILE\.cargo\git\checkouts\repo\HEAD",
            "$env:USERPROFILE\.cargo\bin\cargo.exe", "$env:USERPROFILE\.rustup\toolchains\stable\bin\rustc.exe") {
            Test-Whitelisted -Path $kept -State $state | Should -BeTrue -Because $kept
        }
    }
    It 'Cleans them only while no Rust tool runs and never touches git checkouts' {
        Mock Clear-MoleAppCache {}
        Mock Clear-DirectoryContents {}
        Clear-RustCaches
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter {
            $Path -like '*\.cargo\registry\cache' -and $Processes -contains 'cargo' -and $Processes -contains 'rustc'
        }
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -like '*\.rustup\downloads' -and $Processes -contains 'cargo' -and $Processes -contains 'rustup-init' }
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly -ParameterFilter { $Path -like '*\.cargo\git*' }
        Should -Invoke Clear-DirectoryContents -Times 0 -Exactly
    }
}

Describe 'A moved Cargo or rustup home' {
    BeforeEach {
        $script:SavedCargoHome = $env:CARGO_HOME
        $script:SavedRustupHome = $env:RUSTUP_HOME
        $script:Moved = Join-Path $TestDrive 'tools\cargo-home'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:Moved 'registry\index'), (Join-Path $script:Moved 'toolchains') | Out-Null
    }
    AfterEach {
        $env:CARGO_HOME = $script:SavedCargoHome
        $env:RUSTUP_HOME = $script:SavedRustupHome
    }
    It 'Follows a drive-absolute CARGO_HOME and RUSTUP_HOME to their download copies only' {
        $env:CARGO_HOME = "  $script:Moved  "
        $env:RUSTUP_HOME = $script:Moved.Replace('\', '/')
        Mock Clear-MoleAppCache {}
        Clear-RustCaches
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq "$script:Moved\registry\cache" -and $Processes -contains 'cargo' }
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq "$script:Moved\downloads" }
        Should -Invoke Clear-MoleAppCache -Times 2 -Exactly
    }
    It 'Reads a value that is no plain drive-absolute path as unset' {
        foreach ($value in '', '   ', 'cargo-home', '..\cargo-home', "$script:Moved\..\other", '\\server\share\cargo', "$script:Moved`nC:\Windows") {
            $env:CARGO_HOME = $value
            Resolve-MoleRustHome -Variable 'CARGO_HOME' -Default "$env:USERPROFILE\.cargo" | Should -Be "$env:USERPROFILE\.cargo" -Because "value '$value'"
        }
    }
    It 'Offers nothing for a home that is a drive root, a system folder or a folder holding the profile' {
        $candidates = @('C:\', "$env:SystemRoot\cargo", "$env:ProgramFiles\cargo", "$env:ProgramData\cargo",
            $env:USERPROFILE, (Split-Path -Parent $env:USERPROFILE), (Join-Path $TestDrive 'missing-home'))
        foreach ($value in $candidates) {
            $env:CARGO_HOME = $value
            Resolve-MoleRustHome -Variable 'CARGO_HOME' -Default 'C:\nowhere\.cargo' | Should -BeNullOrEmpty -Because "value '$value'"
        }
        $env:CARGO_HOME = $env:ProgramData
        $env:RUSTUP_HOME = 'C:\'
        Mock Clear-MoleAppCache {}
        Clear-RustCaches
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly
    }
    It 'Offers nothing for a home that is a junction' {
        $target = Join-Path $TestDrive 'tools\real-home'
        $link = Join-Path $TestDrive 'tools\linked-home'
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        New-Item -ItemType Junction -Path $link -Target $target | Out-Null
        $env:CARGO_HOME = $link
        Resolve-MoleRustHome -Variable 'CARGO_HOME' -Default 'C:\nowhere\.cargo' | Should -BeNullOrEmpty
    }
    It 'Offers nothing for a moved home lacking structural Cargo or rustup markers' {
        $emptyDir = Join-Path $TestDrive 'tools\plain-folder'
        New-Item -ItemType Directory -Force -Path $emptyDir | Out-Null
        $env:CARGO_HOME = $emptyDir
        $env:RUSTUP_HOME = $emptyDir
        Resolve-MoleRustHome -Variable 'CARGO_HOME' -Default 'C:\nowhere\.cargo' | Should -BeNullOrEmpty
        Resolve-MoleRustHome -Variable 'RUSTUP_HOME' -Default 'C:\nowhere\.rustup' | Should -BeNullOrEmpty
        Mock Clear-MoleAppCache {}
        Clear-RustCaches
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly
    }
}

Describe 'Developer cache rows wait for their owner' {
    BeforeEach {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        $env:APPDATA = Join-Path $TestDrive 'Roaming'
        New-Item -ItemType Directory -Force -Path (Join-Path $env:LOCALAPPDATA 'Microsoft\VisualStudio\17.0_ab\ComponentModelCache') | Out-Null
        Mock Clear-MoleAppCache {}
        Mock Clear-DirectoryContents {}
        Mock Invoke-MoleOwnerCacheCleanup {}
        Mock Get-MoleOwnerCachePath { Join-Path $TestDrive 'gomod' }
    }
    It 'Routes <Row> through the owner guard for <Owner>' -ForEach @(
        @{ Fn = 'Clear-NodeBuildCaches'; Row = 'node-gyp cache'; Owner = 'node' }
        @{ Fn = 'Clear-NodeBuildCaches'; Row = 'Electron cache'; Owner = 'node' }
        @{ Fn = 'Clear-NodeBuildCaches'; Row = 'TypeScript cache'; Owner = 'Code' }
        @{ Fn = 'Clear-NodeBuildCaches'; Row = 'TypeScript cache'; Owner = 'Cursor' }
        @{ Fn = 'Clear-NodeBuildCaches'; Row = 'TypeScript cache'; Owner = 'Code - Insiders' }
        @{ Fn = 'Clear-GoCaches'; Row = 'Go module cache'; Owner = 'go' }
        @{ Fn = 'Clear-EditorCaches'; Row = 'Zed cache'; Owner = 'Zed' }
        @{ Fn = 'Clear-IdeCaches'; Row = 'Visual Studio cache'; Owner = 'devenv' }
    ) {
        $wantRow = $Row
        $wantOwner = $Owner
        & $Fn
        Should -Invoke Clear-MoleAppCache -Scope It -ParameterFilter { $Description -eq $wantRow -and $Processes -contains $wantOwner }
        Should -Invoke Clear-DirectoryContents -Scope It -Times 0 -Exactly -ParameterFilter { $Description -eq $wantRow }
    }
}

Describe 'Go build cache owner command' {
    It 'Pins GOFLAGS for go clean and restores the user value afterwards' {
        $saved = $env:GOFLAGS
        try {
            $env:GOFLAGS = '-modcache'
            $script:SeenGoFlags = $null
            Mock Invoke-MoleOwnerCacheCleanup { $script:SeenGoFlags = $env:GOFLAGS }
            Mock Get-MoleOwnerCachePath { $null }
            Mock Clear-MoleAppCache {}
            Clear-GoCaches
            $script:SeenGoFlags | Should -Be '-modcacherw'
            $env:GOFLAGS | Should -Be '-modcache'
        }
        finally {
            $env:GOFLAGS = $saved
        }
    }
}

Describe 'JetBrains caches and index' {
    It 'Cleans caches and index while no IDE runs and keeps Local History whitelisted' {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'JbLocal'
        $env:APPDATA = Join-Path $TestDrive 'JbRoaming'
        $ide = Join-Path $env:LOCALAPPDATA 'JetBrains\IntelliJIdea2026.2'
        New-Item -ItemType Directory -Force -Path (Join-Path $ide 'caches'), (Join-Path $ide 'index'), (Join-Path $ide 'LocalHistory'), (Join-Path $ide 'log') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $env:APPDATA 'JetBrains\IntelliJIdea2026.2\caches') | Out-Null
        Mock Clear-MoleAppCache {}
        Mock Clear-DirectoryContents {}
        Clear-IdeCaches
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq (Join-Path $ide 'caches') -and $Processes -contains 'idea64' }
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq (Join-Path $ide 'index') -and $Processes -contains 'rider64' }
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly -ParameterFilter { $Path -like '*\LocalHistory' -or $Path -like '*\log' -or $Path -like "$env:APPDATA*" }
        Should -Invoke Clear-DirectoryContents -Times 0 -Exactly -ParameterFilter { $Path -like '*JetBrains*' }
    }
    It 'Whitelists Local History and Toolbox, not caches or index, under the JetBrains system folder' {
        $savedWhitelist = $script:Config.WhitelistFile
        $script:Config.WhitelistFile = Join-Path $TestDrive 'no-whitelist.txt'
        try { $state = Get-WhitelistState }
        finally { $script:Config.WhitelistFile = $savedWhitelist }
        $ide = Join-Path $script:SavedLocalAppData 'JetBrains\IntelliJIdea2026.2'
        Test-Whitelisted -Path (Join-Path $ide 'LocalHistory\changes.storageData') -State $state | Should -BeTrue
        Test-Whitelisted -Path (Join-Path $ide 'caches\content.dat') -State $state | Should -BeFalse
        Test-Whitelisted -Path (Join-Path $ide 'index\x') -State $state | Should -BeFalse
        # Toolbox's folder holds the IDEs it installed, so uninstalling Toolbox never recycles it.
        Test-Whitelisted -Path (Join-Path $script:SavedLocalAppData 'JetBrains\Toolbox\apps\IDEA-U') -State $state | Should -BeTrue
    }
}

Describe 'Epic Games webcache generations' {
    It 'Offers every webcache folder once and skips a linked one' {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'EpicLocal'
        $saved = Join-Path $env:LOCALAPPDATA 'EpicGamesLauncher\Saved'
        New-Item -ItemType Directory -Force -Path (Join-Path $saved 'webcache'), (Join-Path $saved 'webcache_4147'), (Join-Path $saved 'Config') | Out-Null
        $outside = Join-Path $TestDrive 'EpicOutside'
        New-Item -ItemType Directory -Force -Path $outside | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $saved 'webcache_linked') -Target $outside | Out-Null
        Mock Clear-MoleAppCache {}
        Mock Clear-MoleOwnerLogs {}
        Clear-GamingPlatformCaches
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq (Join-Path $saved 'webcache') }
        Should -Invoke Clear-MoleAppCache -Times 1 -Exactly -ParameterFilter { $Path -eq (Join-Path $saved 'webcache_4147') -and $Processes -contains 'EpicGamesLauncher' }
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly -ParameterFilter { $Path -like '*\Config' }
        Should -Invoke Clear-MoleAppCache -Times 0 -Exactly -ParameterFilter { $Path -like '*\webcache_linked' }
    }
}

Describe 'Office and Google Drive temp files' {
    BeforeEach {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'TmpLocal'
        $env:APPDATA = Join-Path $TestDrive 'TmpRoaming'
        # The callback runs while the row's scope is alive, as the real sink calls it.
        $script:OwnerNames = @()
        $script:Idle = $null
        Mock Test-MoleCacheOwnerIdle { $script:OwnerNames += $Names; $true }
        Mock Remove-SafeItems { $script:Idle = & $CanRemove }
        Mock Clear-DirectoryContents {}
        Mock Remove-OldFiles {}
    }
    It 'Takes Drive temp files only, held while Drive runs' {
        $drive = Join-Path $env:LOCALAPPDATA 'Google\DriveFS'
        New-Item -ItemType Directory -Force -Path (Join-Path $drive 'cache.tmp') | Out-Null
        Set-Content -LiteralPath (Join-Path $drive 'upload.tmp') -Value 'x'
        Clear-GoogleDriveCache
        Should -Invoke Remove-SafeItems -Times 1 -Exactly -ParameterFilter {
            @($Paths).Count -eq 1 -and $Paths[0] -like '*\upload.tmp' -and $null -ne $CanRemove
        }
        $script:Idle | Should -BeTrue
        $script:OwnerNames | Should -Contain 'GoogleDriveFS'
    }
    It 'Holds Office temp files while an Office app runs' {
        $word = Join-Path $env:APPDATA 'Microsoft\Word'
        New-Item -ItemType Directory -Force -Path $word | Out-Null
        Set-Content -LiteralPath (Join-Path $word '~WRL0001.tmp') -Value 'x'
        Clear-OfficeCache
        Should -Invoke Remove-SafeItems -Times 1 -Exactly -ParameterFilter { $null -ne $CanRemove }
        $script:Idle | Should -BeTrue
        foreach ($app in 'WINWORD', 'EXCEL', 'POWERPNT', 'OUTLOOK') { $script:OwnerNames | Should -Contain $app }
    }
}

Describe 'System cleanup and crash dumps' {
    It 'Leaves CrashDumps to the aged user rule' {
        $env:LOCALAPPDATA = Join-Path $TestDrive 'DumpLocal'
        $dumps = Join-Path $env:LOCALAPPDATA 'CrashDumps'
        New-Item -ItemType Directory -Force -Path $dumps | Out-Null
        Set-Content -LiteralPath (Join-Path $dumps 'app.exe.1.dmp') -Value 'fresh'
        Mock Test-IsAdmin { $true }
        Mock Clear-WindowsLogs {}
        Mock Clear-InstallerCache {}
        Mock Clear-NvidiaDriverInstallers {}
        Mock Clear-DeliveryOptimizationFiles {}
        Mock Clear-DirectoryContents {}
        Mock Remove-SafeItems {}
        Invoke-SystemCleanup
        Should -Invoke Clear-DirectoryContents -Times 0 -Exactly -ParameterFilter { $Path -like '*\CrashDumps' }
    }
}

Describe 'Windows Installer wait before an MSI uninstall' {
    It 'Reads a held installer mutex as busy and a missing one as idle' {
        $name = 'Local\mole-msi-test-' + [guid]::NewGuid().ToString('N')
        Test-MoleInstallerBusy -Name $name | Should -BeFalse
        $held = [Threading.Mutex]::new($false, $name)
        try { Test-MoleInstallerBusy -Name $name | Should -BeTrue }
        finally { $held.Dispose() }
        Test-MoleInstallerBusy -Name $name | Should -BeFalse
    }
    It 'Polls until the installer is idle' {
        $script:BusyCalls = 0
        Mock Test-MoleInstallerBusy { $script:BusyCalls++; $script:BusyCalls -le 2 }
        Mock Start-Sleep {}
        Wait-MoleInstallerIdle -PollMilliseconds 1
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }
    It 'Waits only before an MSI launch, right before the uninstaller runs' {
        $calls = $script:UninstallAst.FindAll({ param($node)
            $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Wait-MoleInstallerIdle'
        }, $true)
        @($calls).Count | Should -Be 1
        $guard = $calls[0].Parent
        while ($guard -and $guard -isnot [Management.Automation.Language.IfStatementAst]) { $guard = $guard.Parent }
        $guard | Should -Not -BeNullOrEmpty
        $guard.Clauses[0].Item1.Extent.Text | Should -Match "Get-MoleProperty \`$launch 'Kind'\) -eq 'msi'"
    }
}

Describe 'uv cache owner command' {
    BeforeEach {
        $script:SavedUvPath = $env:PATH
        $script:SavedUvLocal = $env:LOCALAPPDATA
        $script:SavedUvLock = $env:UV_LOCK_TIMEOUT
        $script:SavedUvCacheEnv = $env:FAKE_UV_CACHE
        $script:SavedUvTraceEnv = $env:FAKE_UV_TRACE
        $script:SavedUvDryRun = Test-DryRunMode

        $env:LOCALAPPDATA = Join-Path $TestDrive 'Local'
        New-Item -ItemType Directory -Force -Path $env:LOCALAPPDATA | Out-Null
        $script:UvBin = Join-Path $TestDrive 'bin'
        New-Item -ItemType Directory -Force -Path $script:UvBin | Out-Null
        $script:UvCache = Join-Path $TestDrive 'uv-cache'
        New-Item -ItemType Directory -Force -Path $script:UvCache | Out-Null
        Set-Content -LiteralPath (Join-Path $script:UvCache '.tmpDangle') -Value 'cache'
        $script:UvTrace = Join-Path $TestDrive 'uv.trace'
        Remove-Item -LiteralPath $script:UvTrace -Force -ErrorAction SilentlyContinue
        $script:UvCommand = Join-Path $script:UvBin 'uv.cmd'
        Set-Content -LiteralPath $script:UvCommand -Encoding ASCII -Value @(
            '@echo off',
            'if exist uv.toml set /p FAKE_UV_CACHE=<uv.toml',
            'if "%1"=="--cache-dir" set "FAKE_UV_CACHE=%~2"& set "FAKE_UV_ARG=%~2"& shift& shift',
            'if "%1"=="cache" if "%2"=="dir" (echo %FAKE_UV_CACHE%& exit /b 0)',
            'if "%1"=="cache" if "%2"=="prune" (',
            '  >"%FAKE_UV_TRACE%" echo %UV_LOCK_TIMEOUT%',
            '  >>"%FAKE_UV_TRACE%" echo %FAKE_UV_ARG%',
            '  del /q "%FAKE_UV_CACHE%\*" >nul 2>&1',
            '  exit /b 0',
            ')',
            'exit /b 1'
        )

        $env:PATH = "$script:UvBin;$script:SavedUvPath"
        $env:FAKE_UV_CACHE = $script:UvCache
        $env:FAKE_UV_TRACE = $script:UvTrace
        Set-DryRunMode -Enabled $false
    }

    AfterEach {
        $env:PATH = $script:SavedUvPath
        $env:LOCALAPPDATA = $script:SavedUvLocal
        foreach ($name in @('UV_LOCK_TIMEOUT', 'FAKE_UV_CACHE', 'FAKE_UV_TRACE')) {
            $value = switch ($name) {
                'UV_LOCK_TIMEOUT' { $script:SavedUvLock }
                'FAKE_UV_CACHE' { $script:SavedUvCacheEnv }
                'FAKE_UV_TRACE' { $script:SavedUvTraceEnv }
            }
            if ($null -eq $value) { [Environment]::SetEnvironmentVariable($name, $null, 'Process') }
            else { [Environment]::SetEnvironmentVariable($name, $value, 'Process') }
        }
        Set-DryRunMode -Enabled $script:SavedUvDryRun
    }

    It 'Runs uv cache prune with a bounded lock wait and restores the caller value' {
        $env:UV_LOCK_TIMEOUT = '99'
        Clear-UvCache
        Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeFalse
        $trace = @(Get-Content -LiteralPath $script:UvTrace)
        $trace[0].Trim() | Should -Be '5'
        # The folder that was checked is the one uv is told to prune.
        $trace[1].Trim() | Should -Be $script:UvCache
        $env:UV_LOCK_TIMEOUT | Should -Be '99'
    }

    It 'Never prunes the folder a uv.toml in the starting folder names' {
        $project = Join-Path $TestDrive 'uv-project'
        $data = Join-Path $TestDrive 'uv-project-data'
        New-Item -ItemType Directory -Force -Path $project, $data | Out-Null
        Set-Content -LiteralPath (Join-Path $data '.tmpphotos') -Value 'keep'
        Set-Content -LiteralPath (Join-Path $project 'uv.toml') -Encoding ASCII -Value $data
        $savedDirectory = [Environment]::CurrentDirectory
        try {
            [Environment]::CurrentDirectory = $project
            Clear-UvCache
        }
        finally { [Environment]::CurrentDirectory = $savedDirectory }
        Test-Path -LiteralPath (Join-Path $data '.tmpphotos') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeFalse
    }

    It 'Leaves a configured cache folder that holds other files' {
        foreach ($name in 'notes.txt', '.hidden', 'wheels-v5.bak', '.tmp-notes') {
            $other = Join-Path $script:UvCache $name
            Set-Content -LiteralPath $other -Value 'keep'
            Clear-UvCache
            Test-Path -LiteralPath $other | Should -BeTrue
            Test-Path -LiteralPath $script:UvTrace | Should -BeFalse
            Remove-Item -LiteralPath $other -Force
        }
        foreach ($name in 'CACHEDIR.TAG', '.gitignore', '.git', '.lock', 'archive-v0', 'wheels-v5') { Test-MoleUvCacheEntry $name | Should -BeTrue }
    }

    It 'Leaves the cache untouched in dry-run' {
        Set-DryRunMode -Enabled $true
        Clear-UvCache
        Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeTrue
        Test-Path -LiteralPath $script:UvTrace | Should -BeFalse
    }

    It 'Keeps the cache while uv runs' {
        Mock Test-MoleCacheOwnerIdle { $false }
        Clear-UvCache
        Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeTrue
        Test-Path -LiteralPath $script:UvTrace | Should -BeFalse
    }

    It 'Keeps the cache when a direct child is a link' {
        $target = Join-Path $env:TEMP ('uv-link-target-' + [guid]::NewGuid().ToString('N'))
        $link = Join-Path $script:UvCache 'wheels-v9'
        New-Item -ItemType Directory -Path $target | Out-Null
        New-Item -ItemType Junction -Path $link -Target $target | Out-Null
        try {
            Clear-UvCache
            Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeTrue
            Test-Path -LiteralPath $script:UvTrace | Should -BeFalse
        }
        finally {
            [IO.Directory]::Delete($link, $false)
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'Keeps the default cache untouched when uv is unavailable' {
        Remove-Item -LiteralPath $script:UvCommand -Force
        $env:PATH = $script:UvBin
        Mock Test-MoleCacheOwnerIdle { $true }
        $default = Join-Path $env:LOCALAPPDATA 'uv\cache'
        New-Item -ItemType Directory -Force -Path $default | Out-Null
        Set-Content -LiteralPath (Join-Path $default 'old.bin') -Value 'cache'
        Clear-UvCache
        Test-Path -LiteralPath (Join-Path $default 'old.bin') | Should -BeTrue
    }

    It 'Keeps the uv cache when a deep descendant is whitelisted' {
        $deep = Join-Path $script:UvCache 'archive-v0\pinned-pkg'
        New-Item -ItemType Directory -Force -Path $deep | Out-Null
        $savedWhitelist = $script:Config.WhitelistFile
        $wl = Join-Path $TestDrive 'uv-deep-whitelist.txt'
        Set-Content -LiteralPath $wl -Encoding UTF8 -Value $deep
        $script:Config.WhitelistFile = $wl
        try {
            Clear-UvCache
            Test-Path -LiteralPath (Join-Path $script:UvCache '.tmpDangle') | Should -BeTrue
            Test-Path -LiteralPath $script:UvTrace | Should -BeFalse
        }
        finally {
            $script:Config.WhitelistFile = $savedWhitelist
        }
    }

    It 'Pins GOTOOLCHAIN=local when Clear-GoCaches invokes go' {
        $savedToolchain = $env:GOTOOLCHAIN
        $script:SeenToolchains = @()
        Mock Invoke-MoleOwnerCacheCleanup { $script:SeenToolchains += $env:GOTOOLCHAIN }
        Mock Get-MoleOwnerCachePath { $script:SeenToolchains += $env:GOTOOLCHAIN; return $null }
        try {
            $env:GOTOOLCHAIN = 'auto'
            Clear-GoCaches
            $script:SeenToolchains | Should -Be @('local', 'local')
            $env:GOTOOLCHAIN | Should -Be 'auto'
        }
        finally {
            if ($null -eq $savedToolchain) { [Environment]::SetEnvironmentVariable('GOTOOLCHAIN', $null, 'Process') }
            else { $env:GOTOOLCHAIN = $savedToolchain }
        }
    }
}
