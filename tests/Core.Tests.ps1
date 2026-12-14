# Mole Windows - Core Module Tests
# Pester tests for lib/core functionality

BeforeAll {
    # Get the windows directory path (tests are in windows/tests/)
    $script:WindowsDir = Split-Path -Parent $PSScriptRoot
    $script:LibDir = Join-Path $script:WindowsDir "lib"
    $script:VersionFile = Join-Path $script:WindowsDir "VERSION"

    # Import core modules
    . "$script:LibDir\core\base.ps1"
    . "$script:LibDir\core\log.ps1"
    . "$script:LibDir\core\ui.ps1"
    . "$script:LibDir\core\file_ops.ps1"
    . "$script:LibDir\core\version.ps1"
    . "$script:LibDir\core\tui_binaries.ps1"
}

Describe "PowerShell host compatibility" {
    # wmic.exe is not installed by default on current Windows 11, so a call to it fails on a healthy system.
    It "Does not use Get-WmiObject, gwmi or wmic, which PowerShell 7 or current Windows lack" {
        $files = @(
            Get-ChildItem -Path (Join-Path $script:WindowsDir "lib"), (Join-Path $script:WindowsDir "bin") -Filter *.ps1 -File -Recurse
            Get-Item -LiteralPath (Join-Path $script:WindowsDir "mole.ps1")
        )
        $offenders = @($files | Where-Object {
                (Get-Content -LiteralPath $_.FullName -Raw) -match '(?i)\b(Get-WmiObject|gwmi|wmic(\.exe)?)\b'
            } | ForEach-Object { $_.FullName })
        $offenders | Should -BeNullOrEmpty
    }
}

Describe "Base Module" {
    Context "Color Definitions" {
        It "Should define color codes" {
            $script:Colors | Should -Not -BeNullOrEmpty
            $script:Colors.Cyan | Should -Not -BeNullOrEmpty
            $script:Colors.Green | Should -Not -BeNullOrEmpty
            $script:Colors.Red | Should -Not -BeNullOrEmpty
            $script:Colors.NC | Should -Not -BeNullOrEmpty
        }

        It "Should define icon set" {
            $script:Icons | Should -Not -BeNullOrEmpty
            $script:Icons.Success | Should -Not -BeNullOrEmpty
            $script:Icons.Error | Should -Not -BeNullOrEmpty
            $script:Icons.Warning | Should -Not -BeNullOrEmpty
            $script:Icons.Solid | Should -Not -BeNullOrEmpty
            $script:Icons.Admin | Should -Not -BeNullOrEmpty
            $script:Icons.Trash | Should -Not -BeNullOrEmpty
        }

        It "Should expose the full icon table in Windows PowerShell" {
            $basePath = (Join-Path $script:LibDir "core\base.ps1").Replace("'", "''")
            $psCommand = "& { . '$basePath'; `$icons = Get-MoleDefaultIcons; [pscustomobject]@{ Count = `$icons.Count; HasSolid = `$icons.ContainsKey('Solid'); HasAdmin = `$icons.ContainsKey('Admin'); HasSuccess = `$icons.ContainsKey('Success') } | ConvertTo-Json -Compress }"
            $result = & powershell -NoProfile -ExecutionPolicy Bypass -Command $psCommand
            $iconInfo = $result | ConvertFrom-Json

            $iconInfo.Count | Should -Be 15
            $iconInfo.HasSolid | Should -Be $true
            $iconInfo.HasAdmin | Should -Be $true
            $iconInfo.HasSuccess | Should -Be $true
        }
    }

    Context "Visual Defaults Initialization" {
        BeforeEach {
            $script:OriginalColors = $script:Colors.Clone()
            $script:OriginalIcons = $script:Icons.Clone()
        }

        AfterEach {
            $script:Colors = $script:OriginalColors.Clone()
            $script:Icons = $script:OriginalIcons.Clone()
        }

        It "Should initialize missing visual tables under strict mode" {
            Remove-Variable -Name Colors -Scope Script -ErrorAction SilentlyContinue
            Remove-Variable -Name Icons -Scope Script -ErrorAction SilentlyContinue

            { Initialize-MoleVisualDefaults } | Should -Not -Throw
            $script:Colors.Cyan | Should -Not -BeNullOrEmpty
            $script:Colors.Green | Should -Not -BeNullOrEmpty
            $script:Icons.Solid | Should -Not -BeNullOrEmpty
            $script:Icons.Trash | Should -Not -BeNullOrEmpty
        }

        It "Should preserve existing values while filling missing defaults" {
            $script:Colors = @{ Cyan = "custom-cyan" }
            $script:Icons = @{ Solid = "*" }

            Initialize-MoleVisualDefaults

            $script:Colors.Cyan | Should -Be "custom-cyan"
            $script:Colors.Green | Should -Not -BeNullOrEmpty
            $script:Icons.Solid | Should -Be "*"
            $script:Icons.Admin | Should -Not -BeNullOrEmpty
        }

        It "Should restore missing icon entries on demand" {
            $script:Icons = @{ Solid = "*" }

            (Get-MoleIcon -Name "Error") | Should -Not -BeNullOrEmpty
            $script:Icons.Error | Should -Not -BeNullOrEmpty
            $script:Icons.Solid | Should -Be "*"
        }

        It "Marks dry-run rows with the empty circle the macOS CLI uses" {
            (Get-MoleDefaultIcons).DryRun | Should -Be ([char]0x25CB)
        }
    }

    Context "Test-IsAdmin" {
        It "Should return a boolean" {
            $result = Test-IsAdmin
            $result | Should -BeOfType [bool]
        }
    }

    Context "Get-WindowsVersion" {
        It "Should return version info" {
            $result = Get-WindowsVersion
            $result | Should -Not -BeNullOrEmpty
            $result.Name | Should -Not -BeNullOrEmpty
            $result.Version | Should -Not -BeNullOrEmpty
            $result.Build | Should -Not -BeNullOrEmpty
        }
    }

    Context "Get-FreeSpace" {
        It "Should return free space string" {
            $result = Get-FreeSpace
            $result | Should -Not -BeNullOrEmpty
            # Format is like "100.00GB" or "50.5MB" (no space between number and unit)
            $result | Should -Match "\d+(\.\d+)?(B|KB|MB|GB|TB)"
        }

        It "Should accept drive parameter" {
            $result = Get-FreeSpace -Drive "C:"
            $result | Should -Not -BeNullOrEmpty
        }

        It "Should return Unknown for invalid or missing drive" {
            Get-FreeSpace -Drive "" | Should -Be "Unknown"
            Get-FreeSpace -Drive "Z:" | Should -Be "Unknown"
        }
    }
}

Describe "File Operations Module" {
    BeforeAll {
        # Create temp test directory
        $script:TestDir = Join-Path $env:TEMP "mole_test_$(Get-Random)"
        New-Item -ItemType Directory -Path $script:TestDir -Force | Out-Null
    }

    AfterAll {
        # Cleanup test directory
        if (Test-Path $script:TestDir) {
            Remove-Item -Path $script:TestDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context "Format-ByteSize" {
        It "Should format bytes correctly" {
            # Actual format: no space, uses N0/N1/N2 formatting
            Format-ByteSize -Bytes 0 | Should -Be "0B"
            Format-ByteSize -Bytes 1024 | Should -Be "1KB"
            Format-ByteSize -Bytes 1048576 | Should -Be "1.0MB"
            Format-ByteSize -Bytes 1073741824 | Should -Be "1.00GB"
        }

        It "Should handle large numbers" {
            Format-ByteSize -Bytes 1099511627776 | Should -Be "1.00TB"
        }

        It "Should keep the last value below a unit step in the lower unit" {
            # Expected strings go through the same format so the digit grouping follows the culture
            Format-ByteSize -Bytes 1023 | Should -Be "1023B"
            Format-ByteSize -Bytes 1048063 | Should -Be ("{0:N0}KB" -f 1023)
            Format-ByteSize -Bytes 1073689395 | Should -Be ("{0:N1}MB" -f 1023.9)
            Format-ByteSize -Bytes 1099506259066 | Should -Be ("{0:N2}GB" -f 1023.99)
        }

        It "Should step up instead of printing 1024 in the lower unit" {
            Format-ByteSize -Bytes 1048064 | Should -Be "1.0MB"
            Format-ByteSize -Bytes 1073689396 | Should -Be "1.00GB"
            Format-ByteSize -Bytes 1073741823 | Should -Be "1.00GB"
            Format-ByteSize -Bytes 1099506259067 | Should -Be "1.00TB"
            Format-ByteSize -Bytes 1099511627775 | Should -Be "1.00TB"
        }

        It "Should format an ordinary value in each unit" {
            Format-ByteSize -Bytes 2048 | Should -Be "2KB"
            Format-ByteSize -Bytes 5452595 | Should -Be "5.2MB"
            Format-ByteSize -Bytes 5368709120 | Should -Be "5.00GB"
        }
    }

    Context "Get-PathSize" {
        BeforeEach {
            # Create test file
            $testFile = Join-Path $script:TestDir "testfile.txt"
            "Hello World" | Set-Content -Path $testFile
        }

        It "Should return size for file" {
            $testFile = Join-Path $script:TestDir "testfile.txt"
            $result = Get-PathSize -Path $testFile
            $result | Should -BeGreaterThan 0
        }

        It "Should return size for directory" {
            $result = Get-PathSize -Path $script:TestDir
            $result | Should -BeGreaterThan 0
        }

        It "Should return 0 for non-existent path" {
            $result = Get-PathSize -Path "C:\NonExistent\Path\12345"
            $result | Should -Be 0
        }

        It "Should sum nested files including hidden files and not follow directory junctions" {
            $root = Join-Path $script:TestDir "nested"
            $sub = Join-Path $root "sub"
            $target = Join-Path $script:TestDir "junction-target"
            $link = Join-Path $root "linked-dir"
            New-Item -ItemType Directory -Path $sub, $target -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $sub "a.bin"), (New-Object byte[] 1200))
            $hiddenPath = Join-Path $sub ".hidden.bin"
            [System.IO.File]::WriteAllBytes($hiddenPath, (New-Object byte[] 300))
            [System.IO.File]::SetAttributes($hiddenPath, [System.IO.FileAttributes]::Hidden)
            [System.IO.File]::WriteAllBytes((Join-Path $target "outside.bin"), (New-Object byte[] 5000))
            New-Item -ItemType Junction -Path $link -Target $target | Out-Null

            (Get-PathSize -Path $root) | Should -Be 1500
            (Get-PathSize -Path $link) | Should -Be 0
        }
    }

    Context "Test-ProtectedPath" {
        It "Should protect Windows directory" {
            Test-ProtectedPath -Path "C:\Windows" | Should -Be $true
            Test-ProtectedPath -Path "C:\Windows\System32" | Should -Be $true
        }

        It "Should protect the user profile root exactly" {
            $userProfile = [System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\')
            $userProfileChild = Join-Path $userProfile "AppData\Local\Temp"

            Test-ProtectedPath -Path $userProfile | Should -Be $true
            Test-ProtectedPath -Path $userProfileChild | Should -Be $false
        }

        It "Should protect Windows Defender paths" {
            Test-ProtectedPath -Path "C:\Program Files\Windows Defender" | Should -Be $true
            Test-ProtectedPath -Path "C:\ProgramData\Microsoft\Windows Defender" | Should -Be $true
        }

        It "Should protect the 8.3 short-name spelling of a protected tree" {
            if (-not (Test-Path -LiteralPath "C:\PROGRA~1")) {
                Set-ItResult -Skipped -Because "8.3 short names are not created on this volume"
                return
            }
            Test-ProtectedPath -Path "C:\PROGRA~1" | Should -Be $true
        }

        It "Should protect a final path when the list stores a short-name spelling" {
            if (-not (Test-Path -LiteralPath "C:\PROGRA~1")) {
                Set-ItResult -Skipped -Because "8.3 short names are not created on this volume"
                return
            }
            $savedProtectedPaths = $script:ProtectedPaths
            try {
                $script:ProtectedPaths = @("C:\PROGRA~1")
                Test-ProtectedPath -Path ([System.IO.Path]::GetFullPath($env:ProgramFiles)) | Should -Be $true
            }
            finally {
                $script:ProtectedPaths = $savedProtectedPaths
            }
        }

        It "Should protect a trailing-dot alias of a protected tree" {
            $alias = $env:SystemRoot + ".\System32"
            if (-not (Test-Path -LiteralPath $alias)) {
                Set-ItResult -Skipped -Because "the trailing-dot alias does not resolve on this volume"
                return
            }
            Test-ProtectedPath -Path $alias | Should -Be $true
        }

        It "Should keep a planned path under an unprotected parent safe" {
            $planned = Join-Path $env:TEMP ("mole-planned-" + [guid]::NewGuid().ToString("N"))
            Test-ProtectedPath -Path $planned | Should -Be $false
        }

        It "Should resolve an existing short-name alias to its final path" {
            if (-not (Test-Path -LiteralPath "C:\PROGRA~1")) {
                Set-ItResult -Skipped -Because "8.3 short names are not created on this volume"
                return
            }
            Resolve-SafePath -Path "C:\PROGRA~1" |
                Should -Be ([System.IO.Path]::GetFullPath($env:ProgramFiles))
        }

        It "Should protect a path reached through a junction into a protected tree" {
            $link = Join-Path $TestDrive ("win-link-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Junction -Path $link -Target $env:SystemRoot | Out-Null
            try {
                Test-ProtectedPath -Path (Join-Path $link "System32") | Should -Be $true
            }
            finally {
                if (Test-Path -LiteralPath $link) {
                    [System.IO.Directory]::Delete($link, $false)
                }
            }
        }
        It "Should not protect temp directories" {
            Test-ProtectedPath -Path $env:TEMP | Should -Be $false
        }

        It "Should check a candidate against cached protected forms without rebuilding them" {
            # A tree walk runs this once per entry; a function call per protected
            # entry made the check several times slower than its comparisons.
            $candidate = Join-Path $TestDrive "cached-forms\entry.txt"
            Test-ProtectedPath -Path $candidate | Should -Be $false
            Mock Get-MoleProtectedPathForms { @() }
            Test-ProtectedPath -Path $candidate | Should -Be $false
            Should -Invoke Get-MoleProtectedPathForms -Times 0 -Exactly
        }

        It "Should protect UWP package data under the current LOCALAPPDATA after it changes" {
            $savedLocalAppData = $env:LOCALAPPDATA
            $first = Join-Path $TestDrive ("local-a-" + [guid]::NewGuid().ToString("N"))
            $second = Join-Path $TestDrive ("local-b-" + [guid]::NewGuid().ToString("N"))
            try {
                $env:LOCALAPPDATA = $first
                Test-ProtectedPath -Path (Join-Path $first "Packages\App\LocalState") | Should -Be $true
                $env:LOCALAPPDATA = $second
                Test-ProtectedPath -Path (Join-Path $second "Packages\App\LocalState") | Should -Be $true
                Test-ProtectedPath -Path (Join-Path $first "Packages\App\LocalState") | Should -Be $false
            }
            finally {
                $env:LOCALAPPDATA = $savedLocalAppData
            }
        }

        It "Should honor a protected entry added after earlier checks" {
            $savedProtectedPaths = $script:ProtectedPaths
            $target = Join-Path $TestDrive ("late-protected-" + [guid]::NewGuid().ToString("N"))
            try {
                Test-ProtectedPath -Path (Join-Path $target "child") | Should -Be $false
                $script:ProtectedPaths = @($script:ProtectedPaths + $target)
                Test-ProtectedPath -Path (Join-Path $target "child") | Should -Be $true
            }
            finally {
                $script:ProtectedPaths = $savedProtectedPaths
            }
        }
    }

    Context "Test-SafePath" {
        It "Should return false for protected paths" {
            Test-SafePath -Path "C:\Windows" | Should -Be $false
            Test-SafePath -Path "C:\Windows\System32" | Should -Be $false
        }

        It "Should return false for the user profile root" {
            Test-SafePath -Path $env:USERPROFILE | Should -Be $false
        }

        It "Should return true for safe paths" {
            Test-SafePath -Path $env:TEMP | Should -Be $true
        }

        It "Should return false for empty paths" {
            # Test-SafePath has mandatory path parameter, so empty/null throws
            # But internally it should handle empty strings gracefully
            { Test-SafePath -Path "" } | Should -Throw
        }
    }

    Context "Operation log" {
        BeforeEach {
            $script:OriginalOperationsLog = $script:MoleOperationsLogFile
            $script:OriginalOperationsMax = $script:MoleOperationsLogMaxBytes
            $script:OriginalNoOplog = $env:MO_NO_OPLOG
            $script:OriginalRunCommand = $env:_MOLE_OPLOG_RUN_COMMAND
            $script:OriginalRunId = $env:_MOLE_OPLOG_RUN_ID
            $env:MO_NO_OPLOG = $null
            $env:_MOLE_OPLOG_RUN_COMMAND = "clean"
            $env:_MOLE_OPLOG_RUN_ID = "run-canary"
            $script:MoleOperationsLogFile = Join-Path (Join-Path $TestDrive ("oplog-" + [guid]::NewGuid().ToString("N"))) "operations.log"
            $script:MoleOperationsLogStarted = $false
            $script:OplogFile = Join-Path $script:TestDir "oplog_target.txt"
            "Test content" | Set-Content -Path $script:OplogFile
        }

        AfterEach {
            $script:MoleOperationsLogFile = $script:OriginalOperationsLog
            $script:MoleOperationsLogMaxBytes = $script:OriginalOperationsMax
            $script:MoleOperationsLogStarted = $false
            $env:MO_NO_OPLOG = $script:OriginalNoOplog
            $env:_MOLE_OPLOG_RUN_COMMAND = $script:OriginalRunCommand
            $env:_MOLE_OPLOG_RUN_ID = $script:OriginalRunId
            Set-DryRunMode -Enabled $false
        }

        It "Records each removed item under one session marker" {
            $second = Join-Path $script:TestDir "oplog_second.txt"
            "Test content" | Set-Content -Path $second
            Remove-SafeItem -Path $script:OplogFile | Should -Be $true
            Remove-SafeItems -Paths @($second) -Description "Second"

            $lines = @(Get-Content -LiteralPath $script:MoleOperationsLogFile | Where-Object { $_ })
            @($lines | Where-Object { $_.StartsWith("# ========== clean run=run-canary session started at ") }).Count | Should -Be 1
            @($lines | Where-Object { $_.Contains("[clean run=run-canary] REMOVED $($script:OplogFile) (") }).Count | Should -Be 1
            @($lines | Where-Object { $_.Contains("[clean run=run-canary] REMOVED $second (") }).Count | Should -Be 1
        }

        It "Writes nothing for a dry run or with MO_NO_OPLOG=1" {
            Set-DryRunMode -Enabled $true
            Remove-SafeItem -Path $script:OplogFile | Should -Be $true
            Set-DryRunMode -Enabled $false
            $env:MO_NO_OPLOG = "1"
            Remove-SafeItem -Path $script:OplogFile | Should -Be $true
            Test-Path -LiteralPath $script:MoleOperationsLogFile | Should -BeFalse
        }

        It "Records a removal that failed" {
            Mock Remove-Item { throw "access-denied-canary" }
            Remove-SafeItem -Path $script:OplogFile | Should -Be $false
            Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw | Should -Match ("FAILED " + [regex]::Escape($script:OplogFile) + " \(access-denied-canary\)")
        }

        It "Records a sharing violation as skipped in use by another process" {
            $locked = Join-Path $script:TestDir ("locked-" + [guid]::NewGuid().ToString("N") + ".tmp")
            Set-Content -LiteralPath $locked -Value "held"
            $stream = [IO.File]::Open($locked, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            try {
                Remove-SafeItem -Path $locked | Should -Be $false
                Remove-SafeItems -Paths @($locked) -Description "Locked item"
            }
            finally {
                $stream.Dispose()
                Remove-Item -LiteralPath $locked -Force -ErrorAction SilentlyContinue
            }

            $lines = @(Get-Content -LiteralPath $script:MoleOperationsLogFile | Where-Object { $_.Contains("SKIPPED $locked (in use by another process)") })
            $lines.Count | Should -Be 2
            Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw | Should -Not -Match ("FAILED " + [regex]::Escape($locked))
        }

        It "Records a folder with an in-use entry as skipped when nothing was removed" {
            $dir = Join-Path $script:TestDir ("locked-dir-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $locked = Join-Path $dir "held.tmp"
            Set-Content -LiteralPath $locked -Value "held"
            $stream = [IO.File]::Open($locked, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            try {
                Remove-SafeItem -Path $dir -Recurse | Should -Be $false
                Remove-SafeItems -Paths @($dir) -Description "Locked folder"
            }
            finally {
                $stream.Dispose()
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            }

            $lines = @(Get-Content -LiteralPath $script:MoleOperationsLogFile | Where-Object { $_.Contains("SKIPPED $dir (in use by another process)") })
            $lines.Count | Should -Be 2
            Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw | Should -Not -Match ("FAILED " + [regex]::Escape($dir))
        }

        It "Keeps one record per line whatever the name holds" {
            $name = "C:\dir\x" + [char]9 + "name" + [char]10 + "forged" + [char]27
            ConvertTo-MoleLogValue $name | Should -BeExactly 'C:\dir\x\tname\nforged\x1b'
        }

        It "Retries a line while another run holds the log" {
            $dir = Split-Path -Parent $script:MoleOperationsLogFile
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $script:HeldLog = [System.IO.File]::Open($script:MoleOperationsLogFile, 'OpenOrCreate', 'ReadWrite', 'None')
            try {
                Mock Start-Sleep { $script:HeldLog.Dispose() }
                Write-MoleOperation -Action "REMOVED" -Path "C:\held\file.txt" -Detail "1 KB"
                Should -Invoke Start-Sleep -Times 1 -Exactly
            }
            finally { $script:HeldLog.Dispose() }
            Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw | Should -Match "REMOVED C:\\held\\file\.txt \(1 KB\)"
        }

        It "Says on the debug stream when a line could not be written" {
            $dir = Split-Path -Parent $script:MoleOperationsLogFile
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $held = [System.IO.File]::Open($script:MoleOperationsLogFile, 'OpenOrCreate', 'ReadWrite', 'None')
            try {
                Mock Start-Sleep { }
                Mock Write-Debug { }
                Write-MoleOperation -Action "REMOVED" -Path "C:\held\file.txt"
                Should -Invoke Start-Sleep -Times 4 -Exactly
            }
            finally { $held.Dispose() }
            Should -Invoke Write-Debug -Times 1 -Exactly -ParameterFilter { $Message -like "operations.log not written: *" }
        }

        It "Records why a folder was refused before anything was removed" {
            $dir = Join-Path $script:TestDir ("refused-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Mock Get-SafeDirectoryTreeItems { @{ Success = $false; Items = @(); Reason = "protected or whitelisted entry inside: C:\x\keep" } }

            Remove-SafeItem -Path $dir -Recurse | Should -Be $false
            Remove-SafeItems -Paths @($dir) -Description "Refused"

            $lines = @(Get-Content -LiteralPath $script:MoleOperationsLogFile | Where-Object { $_.Contains("SKIPPED $dir (refused: protected or whitelisted entry inside: C:\x\keep)") })
            $lines.Count | Should -Be 2
        }

        It "Never deletes a folder recursively when it gained entries after the walk" {
            $dir = Join-Path $script:TestDir ("grown-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dir "late.txt") -Value "x"
            # Remove-Item without -Recurse prompts to delete these children; the
            # canary stands in for a user answering Yes.
            Mock Remove-Item {} -ParameterFilter { Test-Path -LiteralPath $LiteralPath -PathType Container }

            { Remove-TreeEntry -Path $dir } | Should -Throw
            Should -Invoke Remove-Item -Times 0 -Exactly -ParameterFilter { Test-Path -LiteralPath $LiteralPath -PathType Container }
            Test-Path -LiteralPath (Join-Path $dir "late.txt") | Should -BeTrue
        }

        It "Removes an empty read-only folder" {
            $dir = Join-Path $script:TestDir ("readonly-" + [guid]::NewGuid().ToString("N"))
            $folder = New-Item -ItemType Directory -Path $dir -Force
            $folder.Attributes = $folder.Attributes -bor [System.IO.FileAttributes]::ReadOnly

            Remove-TreeEntry -Path $dir
            Test-Path -LiteralPath $dir | Should -BeFalse
        }

        It "Removes read-only, hidden and system entries without a provider call each" {
            $dir = Join-Path $script:TestDir ("entries-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            $entries = foreach ($flag in @("Normal", "ReadOnly", "Hidden", "System")) {
                $file = Join-Path $dir "$flag.txt"
                Set-Content -LiteralPath $file -Value "x"
                [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]$flag)
                $file
                $folder = New-Item -ItemType Directory -Path (Join-Path $dir "$flag-folder")
                if ($flag -ne "Normal") { $folder.Attributes = $folder.Attributes -bor [System.IO.FileAttributes]$flag }
                $folder.FullName
            }
            Mock Get-Item { throw "provider-call-canary" }
            Mock Remove-Item { throw "provider-call-canary" }

            foreach ($entry in $entries) { Remove-TreeEntry -Path $entry }
            foreach ($entry in $entries) { Test-Path -LiteralPath $entry | Should -BeFalse }
            Should -Invoke Get-Item -Times 0 -Exactly
            Should -Invoke Remove-Item -Times 0 -Exactly
        }

        It "Fails on an entry that is already gone" {
            { Remove-TreeEntry -Path (Join-Path $script:TestDir ("gone-" + [guid]::NewGuid().ToString("N"))) } | Should -Throw
        }

        It "Keeps the read-only flag of a file it could not delete" {
            $file = Join-Path $script:TestDir ("held-" + [guid]::NewGuid().ToString("N") + ".txt")
            Set-Content -LiteralPath $file -Value "x"
            [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::ReadOnly)
            $held = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            try { { Remove-TreeEntry -Path $file } | Should -Throw }
            finally { $held.Dispose() }

            Test-Path -LiteralPath $file | Should -BeTrue
            ([System.IO.File]::GetAttributes($file) -band [System.IO.FileAttributes]::ReadOnly) | Should -Be ([System.IO.FileAttributes]::ReadOnly)
            [System.IO.File]::SetAttributes($file, [System.IO.FileAttributes]::Normal)
        }

        It "Records how far a partial folder removal got" {
            $dir = Join-Path $script:TestDir ("partial-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            foreach ($name in @("a.txt", "b.txt", "locked.txt")) { Set-Content -LiteralPath (Join-Path $dir $name) -Value "x" }
            # Match by leaf: %TEMP% can be an 8.3 short path while the tree walk returns long names.
            Mock Remove-TreeEntry { if ((Split-Path -Leaf $Path) -eq "locked.txt") { throw "in-use-canary" } else { Remove-Item -LiteralPath $Path -Force } }

            Remove-SafeItem -Path $dir -Recurse | Should -Be $false

            $text = Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw
            $text | Should -Match ("FAILED " + [regex]::Escape($dir) + " \(incomplete: removed \d of 3 entries; stopped at [^()]*\\locked\.txt: in-use-canary\)")
        }

        It "Moves a log over its size limit aside before the next session" {
            $dir = Split-Path -Parent $script:MoleOperationsLogFile
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -LiteralPath $script:MoleOperationsLogFile -Value ("x" * 64)
            $script:MoleOperationsLogMaxBytes = 16
            Remove-SafeItem -Path $script:OplogFile | Should -Be $true
            Get-Content -LiteralPath "$($script:MoleOperationsLogFile).old" -Raw | Should -Match "x{64}"
            Get-Content -LiteralPath $script:MoleOperationsLogFile -Raw | Should -Not -Match "x{64}"
        }
    }

    Context "Remove-SafeItem" {
        BeforeEach {
            $script:TestFile = Join-Path $script:TestDir "safe_remove_test.txt"
            "Test content" | Set-Content -Path $script:TestFile
        }

        It "Should remove file successfully" {
            $result = Remove-SafeItem -Path $script:TestFile
            $result | Should -Be $true
            Test-Path $script:TestFile | Should -Be $false
        }

        It "Should respect DryRun mode" {
            $env:MOLE_DRY_RUN = "1"
            try {
                # Reset the module's DryRun state
                Set-DryRunMode -Enabled $true
                $result = Remove-SafeItem -Path $script:TestFile
                $result | Should -Be $true
                Test-Path $script:TestFile | Should -Be $true  # File should still exist
            }
            finally {
                $env:MOLE_DRY_RUN = $null
                Set-DryRunMode -Enabled $false
            }
        }

        It "Should not remove protected paths" {
            $result = Remove-SafeItem -Path "C:\Windows\System32"
            $result | Should -Be $false
        }

        It "Should remove empty directories successfully" {
            $emptyDir = Join-Path $script:TestDir "empty_remove_test"
            New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null

            $result = Remove-SafeItem -Path $emptyDir -Description "Empty directory" -Recurse

            $result | Should -Be $true
            Test-Path $emptyDir | Should -Be $false
        }

        It "Sizes a directory from its validated walk instead of walking it again (dry run: <DryRun>)" -TestCases @(@{ DryRun = $false }, @{ DryRun = $true }) {
            param($DryRun)
            $treeRoot = Join-Path $script:TestDir ("sized_tree_" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path (Join-Path $treeRoot "nested") -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $treeRoot "a.bin"), (New-Object byte[] 3000))
            [System.IO.File]::WriteAllBytes((Join-Path $treeRoot "nested\b.bin"), (New-Object byte[] 5000))
            Mock Get-PathSize { throw "second walk of an already validated tree" }
            Reset-CleanupStats
            try {
                Set-DryRunMode -Enabled $DryRun
                Remove-SafeItem -Path $treeRoot -Description "Sized tree" -Recurse | Should -Be $true
                (Get-CleanupStats).TotalSizeKB | Should -Be ([Math]::Ceiling(8000 / 1024))
                Test-Path -LiteralPath $treeRoot | Should -Be $DryRun
            }
            finally {
                Set-DryRunMode -Enabled $false
                Reset-CleanupStats
                if (Test-Path $treeRoot) {
                    Remove-Item -Path $treeRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }

        It "Sizes each directory of a batch from its validated walk (dry run: <DryRun>)" -TestCases @(@{ DryRun = $false }, @{ DryRun = $true }) {
            param($DryRun)
            $first = Join-Path $script:TestDir ("batch_tree_" + [guid]::NewGuid().ToString("N"))
            $second = Join-Path $script:TestDir ("batch_tree_" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $first, $second -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $first "a.bin"), (New-Object byte[] 4096))
            [System.IO.File]::WriteAllBytes((Join-Path $second "b.bin"), (New-Object byte[] 6144))
            Mock Get-PathSize { throw "second walk of an already validated tree" }
            Reset-CleanupStats
            try {
                Set-DryRunMode -Enabled $DryRun
                Remove-SafeItems -Paths @($first, $second) -Description "Batch trees"
                (Get-CleanupStats).TotalSizeKB | Should -Be 10
                (Get-CleanupStats).FilesCleaned | Should -Be 2
                Test-Path -LiteralPath $first | Should -Be $DryRun
            }
            finally {
                Set-DryRunMode -Enabled $false
                Reset-CleanupStats
                foreach ($path in @($first, $second)) {
                    if (Test-Path $path) { Remove-Item -Path $path -Recurse -Force -ErrorAction SilentlyContinue }
                }
            }
        }

        It "Counts a measured 0B batch without printing its row (dry run: <DryRun>)" -TestCases @(@{ DryRun = $false }, @{ DryRun = $true }) {
            param($DryRun)
            $first = Join-Path $script:TestDir ("empty_tree_" + [guid]::NewGuid().ToString("N"))
            $second = Join-Path $script:TestDir ("empty_tree_" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $first, $second -Force | Out-Null
            $script:Rows = @()
            Mock Write-Success { $script:Rows += $Message }
            Mock Write-DryRun { $script:Rows += $Message }
            Reset-CleanupStats
            try {
                Set-DryRunMode -Enabled $DryRun
                Remove-SafeItems -Paths @($first, $second) -Description "Empty trees"
                (Get-CleanupStats).FilesCleaned | Should -Be 2
                @($script:Rows).Count | Should -Be 0
            }
            finally {
                Set-DryRunMode -Enabled $false
                Reset-CleanupStats
                foreach ($path in @($first, $second)) {
                    if (Test-Path $path) { Remove-Item -Path $path -Recurse -Force -ErrorAction SilentlyContinue }
                }
            }
        }

        It "Keeps the row when a file size could not be read (dry run: <DryRun>)" -TestCases @(@{ DryRun = $false }, @{ DryRun = $true }) {
            param($DryRun)
            $file = Join-Path $script:TestDir ("unsized_" + [guid]::NewGuid().ToString("N") + ".log")
            [System.IO.File]::WriteAllBytes($file, (New-Object byte[] 2048))
            $script:Rows = @()
            Mock Get-PathSize { 0 }
            Mock Write-Success { $script:Rows += $Message }
            Mock Write-DryRun { $script:Rows += $Message }
            Reset-CleanupStats
            try {
                Set-DryRunMode -Enabled $DryRun
                Remove-SafeItems -Paths @($file) -Description "Unsized file"
                @($script:Rows).Count | Should -Be 1
                $script:Rows[0] | Should -Match '^Unsized file'
            }
            finally {
                Set-DryRunMode -Enabled $false
                Reset-CleanupStats
                if (Test-Path $file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
            }
        }

        It "Reads the whitelist once for a whole tree removal through <_>" -ForEach @("Remove-SafeDirectoryTree", "Remove-SafeItem", "Remove-SafeItems") {
            # Every rule resolves through the filesystem; once per child made a
            # large cache folder pay that lookup for each of its entries.
            $treeRoot = Join-Path $script:TestDir ("whitelist_once_" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path (Join-Path $treeRoot "nested") -Force | Out-Null
            foreach ($i in 1..6) { Set-Content -LiteralPath (Join-Path $treeRoot "nested\file$i.txt") -Value "x" }
            $script:FixtureWhitelistState = Get-WhitelistState
            Mock Get-WhitelistState { $script:FixtureWhitelistState }
            try {
                switch ($_) {
                    "Remove-SafeDirectoryTree" { Remove-SafeDirectoryTree -Path $treeRoot | Should -BeTrue }
                    "Remove-SafeItem" { Remove-SafeItem -Path $treeRoot -Description "Tree" | Should -BeTrue }
                    "Remove-SafeItems" { Remove-SafeItems -Paths @($treeRoot) -Description "Tree" }
                }
                Test-Path -LiteralPath $treeRoot | Should -BeFalse
                Should -Invoke Get-WhitelistState -Times 1 -Exactly
            }
            finally {
                if (Test-Path $treeRoot) { Remove-Item -Path $treeRoot -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }

        It "Still refuses a whitelisted child with the single whitelist read" {
            $treeRoot = Join-Path $script:TestDir ("whitelist_child_" + [guid]::NewGuid().ToString("N"))
            $kept = Join-Path $treeRoot "keep\kept.txt"
            New-Item -ItemType Directory -Path (Split-Path -Parent $kept) -Force | Out-Null
            Set-Content -LiteralPath $kept -Value "keep"
            Set-Content -LiteralPath (Join-Path $treeRoot "other.txt") -Value "x"
            $savedWhitelist = $script:Config.WhitelistFile
            try {
                $script:Config.WhitelistFile = Join-Path $script:TestDir ("whitelist_" + [guid]::NewGuid().ToString("N") + ".txt")
                Set-Content -LiteralPath $script:Config.WhitelistFile -Value (Split-Path -Parent $kept)
                $script:FixtureWhitelistState = Get-WhitelistState
                Mock Get-WhitelistState { $script:FixtureWhitelistState }

                Remove-SafeDirectoryTree -Path $treeRoot | Should -BeFalse
                Test-Path -LiteralPath $kept | Should -BeTrue
                Should -Invoke Get-WhitelistState -Times 1 -Exactly
            }
            finally {
                $script:Config.WhitelistFile = $savedWhitelist
                if (Test-Path $treeRoot) { Remove-Item -Path $treeRoot -Recurse -Force -ErrorAction SilentlyContinue }
            }
        }

        It "Should not partially remove a directory tree when a protected child is present" {
            $treeRoot = Join-Path $script:TestDir "protected_child_tree"
            $safeFile = Join-Path $treeRoot "safe.txt"
            $protectedDir = Join-Path $treeRoot "protected"
            $protectedFile = Join-Path $protectedDir "secret.txt"
            $originalProtectedPaths = $script:ProtectedPaths

            New-Item -ItemType Directory -Path $protectedDir -Force | Out-Null
            "safe" | Set-Content -Path $safeFile
            "secret" | Set-Content -Path $protectedFile

            try {
                $script:ProtectedPaths = @($script:ProtectedPaths + $protectedDir)

                $result = Remove-SafeItem -Path $treeRoot -Description "Protected child tree" -Recurse

                $result | Should -Be $false
                Test-Path $safeFile | Should -Be $true
                Test-Path $protectedFile | Should -Be $true
            }
            finally {
                $script:ProtectedPaths = $originalProtectedPaths
                if (Test-Path $treeRoot) {
                    Remove-Item -Path $treeRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }

        It "Should reject dry-run previews when a directory tree contains a protected child" {
            $treeRoot = Join-Path $script:TestDir "protected_child_dry_run_tree"
            $safeFile = Join-Path $treeRoot "safe.txt"
            $protectedDir = Join-Path $treeRoot "protected"
            $protectedFile = Join-Path $protectedDir "secret.txt"
            $originalProtectedPaths = $script:ProtectedPaths

            New-Item -ItemType Directory -Path $protectedDir -Force | Out-Null
            "safe" | Set-Content -Path $safeFile
            "secret" | Set-Content -Path $protectedFile

            try {
                $script:ProtectedPaths = @($script:ProtectedPaths + $protectedDir)
                Set-DryRunMode -Enabled $true

                $result = Remove-SafeItem -Path $treeRoot -Description "Protected child dry-run tree" -Recurse

                $result | Should -Be $false
                Test-Path $safeFile | Should -Be $true
                Test-Path $protectedFile | Should -Be $true
            }
            finally {
                Set-DryRunMode -Enabled $false
                $script:ProtectedPaths = $originalProtectedPaths
                if (Test-Path $treeRoot) {
                    Remove-Item -Path $treeRoot -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}

Describe "Logging Module" {
    Context "Write-Log Functions" {
        It "Should have Write-Info function" {
            { Write-Info "Test message" } | Should -Not -Throw
        }

        It "Should have Write-Success function" {
            { Write-Success "Test message" } | Should -Not -Throw
        }

        It "Should have Write-MoleWarning function" {
            # Note: The actual function is Write-MoleWarning
            { Write-MoleWarning "Test message" } | Should -Not -Throw
        }

        It "Should have Write-MoleError function" {
            # Note: The actual function is Write-MoleError
            { Write-MoleError "Test message" } | Should -Not -Throw
        }

        It "Should log errors even when the icon table is partial" {
            $originalIcons = $script:Icons.Clone()

            try {
                $script:Icons = @{ Solid = "*" }
                { Write-MoleError "Test message" } | Should -Not -Throw
                $script:Icons.Error | Should -Not -BeNullOrEmpty
            }
            finally {
                $script:Icons = $originalIcons
            }
        }
    }

    Context "Debug session log" {
        BeforeEach {
            $script:OriginalDebugLogFile = $script:MoleDebugLogFile
            $script:OriginalLogConfig = $script:LogConfig.Clone()
            $script:OriginalMoleDebug = $env:MOLE_DEBUG
            $script:MoleDebugLogFile = Join-Path $TestDrive "config\mole\mole_debug_session.log"
        }

        AfterEach {
            $script:MoleDebugLogFile = $script:OriginalDebugLogFile
            $script:LogConfig = $script:OriginalLogConfig
            $env:MOLE_DEBUG = $script:OriginalMoleDebug
        }

        It "Starts a fresh log with its header and records debug and message lines" {
            New-Item -ItemType Directory -Path (Split-Path -Parent $script:MoleDebugLogFile) -Force | Out-Null
            Set-Content -LiteralPath $script:MoleDebugLogFile -Value "previous session"

            Start-MoleDebugSession -Header @("Mole Debug Session", "Command: mo clean --debug")
            Write-Debug "probe-debug-line"
            Write-MoleWarning "probe-warning-line"
            Complete-MoleDebugSession

            $log = Get-Content -LiteralPath $script:MoleDebugLogFile -Raw
            $log | Should -Not -Match "previous session"
            $log | Should -Match "Command: mo clean --debug"
            $log | Should -Match "\[DEBUG\] probe-debug-line"
            $log | Should -Match "\[WARN\] probe-warning-line"
            $env:MOLE_DEBUG | Should -Be "1"
        }

        It "Keeps working when the log cannot be written" {
            $blocker = Join-Path $TestDrive "blocked"
            Set-Content -LiteralPath $blocker -Value "a file, not a folder"
            $script:MoleDebugLogFile = Join-Path $blocker "mole_debug_session.log"

            { Start-MoleDebugSession -Header @("header") } | Should -Not -Throw
            { Write-Debug "still printed" } | Should -Not -Throw
            $script:LogConfig.LogFile | Should -BeNullOrEmpty
        }

        It "Loads when USERPROFILE is empty" {
            # Every command loads this module; a throwing path there stops them all.
            $logPath = (Join-Path $script:LibDir "core\log.ps1").Replace("'", "''")
            $psCommand = "& { `$env:USERPROFILE = `$null; . '$logPath'; 'loaded' }"
            $result = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command $psCommand 2>&1 | Out-String
            $result | Should -Match "loaded"
        }

        It "Writes a command script's own lines when the router already set MOLE_DEBUG" {
            # Command scripts load the log module afresh in their own scope after
            # the router set MOLE_DEBUG; reading it only in Main was too late.
            $profileDir = Join-Path $TestDrive "profile"
            New-Item -ItemType Directory -Path (Join-Path $profileDir ".config\mole") -Force | Out-Null
            $logPath = (Join-Path $script:LibDir "core\log.ps1").Replace("'", "''")
            $psCommand = "& { . '$logPath'; Write-Debug 'child-debug-line'; Write-MoleWarning 'child-warning-line' }"
            $originalProfile = $env:USERPROFILE
            try {
                $env:USERPROFILE = $profileDir
                $env:MOLE_DEBUG = "1"
                & powershell -NoProfile -ExecutionPolicy Bypass -Command $psCommand | Out-Null
            }
            finally {
                $env:USERPROFILE = $originalProfile
            }

            $log = Get-Content -LiteralPath (Join-Path $profileDir ".config\mole\mole_debug_session.log") -Raw
            $log | Should -Match "\[DEBUG\] child-debug-line"
            $log | Should -Match "\[WARN\] child-warning-line"
        }
    }

    Context "Section Functions" {
        It "Should start and stop sections without error" {
            { Start-Section -Title "Test Section" } | Should -Not -Throw
            { Stop-Section } | Should -Not -Throw
        }
    }
}

Describe "UI Module" {
    Context "Show-Banner" {
        It "Should display banner without error" {
            { Show-Banner } | Should -Not -Throw
        }
    }

}

Describe "Version Helpers" {
    Context "Shared VERSION Source" {
        It "Should read the version from VERSION" {
            $expected = (Get-Content $script:VersionFile -Raw).Trim()
            Get-MoleVersionString -RootDir $script:WindowsDir | Should -Be $expected
        }

        It "Should keep TUI release lookup aligned with VERSION" {
            $expected = (Get-Content $script:VersionFile -Raw).Trim()
            Get-MoleVersionFromScriptFile -WindowsDir $script:WindowsDir | Should -Be $expected
        }

        It "Should keep the compiled-in fallback in sync with VERSION" {
            # A root with no VERSION file is what a released artifact looked
            # like before this version: the fallback is then the only version
            # the user ever sees, so it must never drift from VERSION.
            $expected = (Get-Content $script:VersionFile -Raw).Trim()
            $rootWithoutVersionFile = Join-Path $script:WindowsDir "no-version-file-here"
            Get-MoleVersionString -RootDir $rootWithoutVersionFile | Should -Be $expected
        }
    }
}

Describe "Module path repair (#1744)" {
    BeforeEach {
        $script:SavedModulePath = $env:PSModulePath
        $script:SavedSystemRoot = $env:SystemRoot
        $env:SystemRoot = 'C:\Windows'
    }
    AfterEach {
        $env:PSModulePath = $script:SavedModulePath
        $env:SystemRoot = $script:SavedSystemRoot
    }

    It "Drops PowerShell 7 module folders inherited by Windows PowerShell and keeps the rest" {
        $env:PSModulePath = @(
            'C:\Users\me\Documents\PowerShell\Modules',
            'C:\Program Files\PowerShell\Modules',
            'c:\program files\powershell\7\Modules',
            'C:\Program Files\WindowsApps\Microsoft.PowerShell_7.6.0.0_x64__8wekyb3d8bbwe\Modules',
            'C:\Users\me\Documents\WindowsPowerShell\Modules',
            'D:\Tools\Modules',
            'C:\Program Files\WindowsPowerShell\Modules',
            'C:\Windows\system32\WindowsPowerShell\v1.0\Modules\'
        ) -join ';'
        Repair-MoleModulePath -Edition 'Desktop'
        $env:PSModulePath | Should -Be (@(
            'C:\Users\me\Documents\WindowsPowerShell\Modules',
            'D:\Tools\Modules',
            'C:\Program Files\WindowsPowerShell\Modules',
            'C:\Windows\system32\WindowsPowerShell\v1.0\Modules\'
        ) -join ';')
    }

    It "Puts the Windows PowerShell system modules back when the inherited path lost them" {
        $env:PSModulePath = 'C:\Program Files\PowerShell\7\Modules;D:\Tools\Modules'
        Repair-MoleModulePath -Edition 'Desktop'
        $env:PSModulePath | Should -Be ('D:\Tools\Modules;' + 'C:\Windows\System32\WindowsPowerShell\v1.0\Modules')
    }

    It "Leaves PowerShell 7 itself alone" {
        $env:PSModulePath = 'C:\Program Files\PowerShell\7\Modules;D:\Tools\Modules'
        Repair-MoleModulePath -Edition 'Core'
        $env:PSModulePath | Should -Be 'C:\Program Files\PowerShell\7\Modules;D:\Tools\Modules'
    }

    It "Runs in mole.ps1 before the runtime is loaded" {
        $lines = Get-Content (Join-Path $script:WindowsDir 'mole.ps1')
        $repair = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l -match '^\s*Repair-MoleModulePath\s*$' })
        $common = [array]::FindIndex([string[]]$lines, [Predicate[string]] { param($l) $l -match '^\s*\.\s+".*\\core\\common\.ps1"' })
        $repair | Should -BeGreaterThan -1
        $common | Should -BeGreaterThan $repair
    }
}

Describe "Prebuilt TUI download verification" {
    BeforeEach {
        $script:Dest = Join-Path $TestDrive ("bin-" + [guid]::NewGuid().ToString("N") + "\status.exe")
        $script:Payload = "prebuilt status binary"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($script:Payload)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $script:GoodHash = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
        $script:SumsText = "$($script:GoodHash)  status-windows-x64.exe"

        $script:MissingTags = @()
        # The GitHub API is rate limited per IP; the restore path must never need it.
        Mock Invoke-RestMethod { throw "the GitHub API must not be called" }
        Mock Invoke-WebRequest {
            foreach ($tag in $script:MissingTags) {
                if ($Uri -clike "*/$tag/*") { throw "404 Not Found" }
            }
            if ($OutFile) {
                [System.IO.File]::WriteAllText($OutFile, $script:Payload)
                return
            }
            [pscustomobject]@{ Content = $script:SumsText }
        }
    }

    It "Downloads the checksum and binary from the release URLs, not the API" {
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "ok"
        Should -Invoke Invoke-RestMethod -Times 0
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq "https://github.com/tw93/Mole/releases/download/V9.9.9-windows/SHA256SUMS.txt" -and -not $OutFile
        }
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq "https://github.com/tw93/Mole/releases/download/V9.9.9-windows/status-windows-x64.exe" -and $OutFile
        }
    }

    It "Falls back to a lowercase tag when the capital one has no release" {
        $script:MissingTags = @("V9.9.9-windows")
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "ok"
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq "https://github.com/tw93/Mole/releases/download/v9.9.9-windows/status-windows-x64.exe" -and $OutFile
        }
    }

    It "Reports unavailable and downloads nothing when no release exists" {
        $script:MissingTags = @("V9.9.9-windows", "v9.9.9-windows")
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "unavailable"
        Test-Path $script:Dest | Should -BeFalse
    }

    It "Keeps a download whose SHA-256 matches the published checksum" {
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "ok"
        Test-Path $script:Dest | Should -BeTrue
    }

    It "Deletes a download that does not match and reports a mismatch" {
        $script:SumsText = ("0" * 64) + "  status-windows-x64.exe"
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "mismatch"
        Test-Path $script:Dest | Should -BeFalse
        Test-Path "$($script:Dest).download" | Should -BeFalse
    }

    It "Verifies the checksum without Get-FileHash (#1744)" {
        Mock Get-FileHash { throw [System.Management.Automation.CommandNotFoundException]::new("Get-FileHash") }
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "ok"
        Test-Path $script:Dest | Should -BeTrue
    }

    It "Names the cause when the verified release cannot be fetched (#1744)" {
        Mock Write-TuiBinaryStatus { }
        Mock Invoke-WebRequest -ParameterFilter { $OutFile } { throw "connection reset" }
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "unavailable"
        Should -Invoke Write-TuiBinaryStatus -Times 1 -Exactly -ParameterFilter { "$Message" -like "*prebuilt status tool: connection reset*" }
        Test-Path "$($script:Dest).download" | Should -BeFalse
    }

    It "Keeps <_> progress out of a redirected stdout" -ForEach @("download", "build") {
        # Both launchers start a child PowerShell whose host lines land in its
        # stdout, so `$out = mo analyze --json` used to begin with this line.
        $tui = (Join-Path $script:LibDir "core\tui_binaries.ps1").Replace("'", "''")
        $dest = (Join-Path $TestDrive ("redirect-" + [guid]::NewGuid().ToString("N") + "\analyze.exe")).Replace("'", "''")
        $probe = Join-Path $TestDrive ("payload-" + [guid]::NewGuid().ToString("N"))
        [System.IO.File]::WriteAllText($probe, "x")
        $hash = Get-MoleFileSha256 -Path $probe
        $call = if ($_ -eq "download") {
            "'RESULT=' + (Restore-PrebuiltTuiBinary -Name analyze -WindowsDir '$($TestDrive.Replace("'", "''"))' -DestinationPath '$dest' -Version 9.9.9)"
        }
        else {
            "'RESULT=' + (Build-TuiBinary -Name analyze -WindowsDir '$($TestDrive.Replace("'", "''"))' -DestinationPath '$dest' -SourcePath './cmd/analyze/')"
        }
        $command = @"
. '$tui'
function Invoke-WebRequest { param(`$Uri, `$Headers, `$OutFile, [switch]`$UseBasicParsing) if (`$OutFile) { [IO.File]::WriteAllText(`$OutFile, 'x') } else { [pscustomobject]@{ Content = '$hash  analyze-windows-x64.exe' } } }
function Start-Process { param(`$FilePath, `$ArgumentList, [switch]`$NoNewWindow, [switch]`$Wait, [switch]`$PassThru, `$RedirectStandardOutput, `$RedirectStandardError) [IO.File]::WriteAllText(`$ArgumentList[2].Trim('"'), 'x'); [pscustomobject]@{ ExitCode = 0 } }
$call
"@
        # Encoded, because Windows PowerShell passes a native argument's double
        # quotes unescaped and the build mock's Trim('"') arrived broken. It also
        # turns a native stderr line into an error record; the line is expected
        # there, so it must not stop the test.
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $stdout = & {
            $ErrorActionPreference = "Continue"
            @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded 2>$null)
        }
        $expected = if ($_ -eq "download") { "RESULT=ok" } else { "RESULT=True" }
        $stdout | Should -Be @($expected)
    }

    It "Never downloads an executable the checksum file does not list" {
        $script:SumsText = "$($script:GoodHash)  analyze-windows-x64.exe"
        Restore-PrebuiltTuiBinary -Name "status" -WindowsDir $TestDrive -DestinationPath $script:Dest -Version "9.9.9" | Should -Be "unavailable"
        Should -Invoke Invoke-WebRequest -Times 0 -ParameterFilter { $OutFile }
        Test-Path $script:Dest | Should -BeFalse
    }
}
