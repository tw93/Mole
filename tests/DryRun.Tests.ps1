# Mole Windows - dry-run and accounting tests for uninstall and purge
# The functions are lifted out of the command scripts so no menu or prompt runs.

BeforeAll {
    $script:WindowsDir = Split-Path -Parent $PSScriptRoot
    $script:LibDir = Join-Path $script:WindowsDir "lib"
    . "$script:LibDir\core\base.ps1"
    . "$script:LibDir\core\log.ps1"
    . "$script:LibDir\core\ui.ps1"
    . "$script:LibDir\core\file_ops.ps1"

    function Import-ScriptFunction {
        param([string]$Script, [string[]]$Names)
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
        foreach ($name in $Names) {
            $definition = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                }, $true)
            if (-not $definition) { throw "$name not found in $Script" }
            . ([scriptblock]::Create($definition.Extent.Text))
            Set-Item -Path "function:script:$name" -Value (Get-Item "function:$name").ScriptBlock
        }
    }

    Import-ScriptFunction -Script (Join-Path $script:WindowsDir "bin\uninstall.ps1") -Names @(
        "Get-UninstallMethodDescription", "Show-UninstallChargeLimitNote", "Uninstall-SelectedApps", "Test-MoleStoreRemovalAllowed", "Invoke-MoleUninstallProcess", "Get-MoleProperty", "Get-NormalizedFolderPath",
        "Test-MoleInstallContentFree", "Test-MoleInstallFolder", "Get-MoleInstallOwners", "Test-MoleLeftoverOwnership", "Test-UninstallEntryGone", "Get-MsiProductCode", "Split-UninstallCommand", "Test-InnoUninstaller",
        "Test-NsisUninstaller", "Test-SteamClientUninstaller", "Get-UninstallLaunch", "Test-MoleSteamHandOff"
    )
    Import-ScriptFunction -Script (Join-Path $script:WindowsDir "bin\purge.ps1") -Names @(
        "Remove-ProjectArtifacts", "Get-PurgeDisplayPath", "Test-PurgeArtifactKind", "Test-PurgeNestedGit", "Test-PurgeArtifactContent", "Invoke-PurgeGit", "Get-PurgeProcessSnapshot", "Test-PurgeProcessNames", "Get-PurgeFirstHeldEntry", "Get-PurgeArtifactHold"
    )
    $script:AppCacheFile = Join-Path $TestDrive "no-cache.json"
}

AfterAll {
    Set-DryRunMode -Enabled $false
}

Describe "mo uninstall --dry-run" {
    BeforeEach {
        Set-DryRunMode -Enabled $true
        Reset-CleanupStats
        Mock Get-MoleInstallOwners { @{ Complete = $true; Owners = @() } }
        Mock Invoke-MoleUninstallProcess { throw "Uninstaller must not run in a dry run" }
        Mock Remove-AppxPackage { throw "Remove-AppxPackage must not run in a dry run" }
        Mock Test-MoleStoreRemovalAllowed { $true }
    }

    It "Runs no uninstaller for MSI, EXE or Store apps" {
        $leftover = Join-Path $TestDrive "App Folder"
        New-Item -ItemType Directory -Path $leftover -Force | Out-Null
        Set-Content -Path (Join-Path $leftover "app.dll") -Value "x"
        $apps = @(
            [pscustomobject]@{ Name = "Msi App"; Source = "Registry"; UninstallString = "MsiExec.exe /X{11111111-2222-3333-4444-555555555555}"; InstallLocation = $leftover; PackageFullName = $null },
            [pscustomobject]@{ Name = "Exe App"; Source = "Registry"; UninstallString = "C:\Program Files\Exe App\uninstall.exe"; InstallLocation = $null; PackageFullName = $null },
            [pscustomobject]@{ Name = "Store App"; Source = "WindowsStore"; UninstallString = $null; InstallLocation = $null; PackageFullName = "Store.App_1.0_x64__abc" }
        )

        { Uninstall-SelectedApps -Apps $apps 6>$null } | Should -Not -Throw

        Should -Invoke Invoke-MoleUninstallProcess -Times 0
        Should -Invoke Remove-AppxPackage -Times 0
        Test-Path (Join-Path $leftover "app.dll") | Should -BeTrue
    }

    It "Describes the MSI product code it would remove" {
        $app = [pscustomobject]@{ Source = "Registry"; UninstallString = "MsiExec.exe /X{11111111-2222-3333-4444-555555555555}" }
        Get-UninstallMethodDescription -App $app | Should -Be "msiexec /x {11111111-2222-3333-4444-555555555555}"
    }
}

Describe "mo purge accounting" {
    It "Counts each removed artifact's size once" {
        Set-DryRunMode -Enabled $false
        Reset-CleanupStats
        $script:ItemsCleaned = 0
        $artifact = Join-Path $TestDrive "project\node_modules"
        New-Item -ItemType Directory -Path $artifact -Force | Out-Null
        Set-Content -Path (Join-Path $artifact "index.js") -Value ("x" * 8192)
        $sizeKB = [Math]::Ceiling((Get-PathSize -Path $artifact) / 1024)
        $project = [pscustomobject]@{
            Name      = "project"
            Path      = Split-Path -Parent $artifact
            Artifacts = @([pscustomobject]@{ Snapshot = (Get-MolePathSnapshot $artifact); Path = $artifact; Name = "node_modules"; SizeKB = $sizeKB; SizeHuman = "8KB" })
        }

        Remove-ProjectArtifacts -Projects @($project) 6>$null

        Test-Path $artifact | Should -BeFalse
        (Get-CleanupStats).TotalSizeKB | Should -Be $sizeKB
        $script:ItemsCleaned | Should -Be 1
    }
}

Describe "mo clean --dry-run nested target accounting" {
    BeforeEach {
        Reset-CleanupStats
        Set-DryRunMode -Enabled $true
        $script:DryRunFixture = Join-Path $TestDrive ("clean-dedup-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $script:DryRunFixture -Force | Out-Null
    }

    AfterEach {
        Set-DryRunMode -Enabled $false
        Reset-CleanupStats
        Remove-Variable -Name ExportListFile -Scope Script -ErrorAction SilentlyContinue
    }

    It "Counts an aged temp file matched by overlapping rules once" {
        $msiLog = Join-Path $script:DryRunFixture "MSI1234.LOG"
        [IO.File]::WriteAllBytes($msiLog, (New-Object byte[] 8192))
        $oldDate = (Get-Date).AddDays(-45)
        (Get-Item -LiteralPath $msiLog).LastWriteTime = $oldDate
        (Get-Item -LiteralPath $msiLog).CreationTime = $oldDate
        $script:ExportListFile = Join-Path $script:DryRunFixture "preview.txt"

        Remove-OldFiles -Path $script:DryRunFixture -DaysOld 7 -Description "User temp files" 6>$null
        Remove-OldFiles -Path $script:DryRunFixture -DaysOld 30 -Filter "MSI*.LOG" -Description "Old MSI logs" 6>$null

        $stats = Get-CleanupStats
        $stats.FilesCleaned | Should -Be 1
        $stats.TotalSizeKB | Should -Be 8
        @((Get-Content -LiteralPath $script:ExportListFile) | Where-Object { $_ -eq $msiLog }).Count | Should -Be 1
        Test-Path -LiteralPath $msiLog | Should -BeTrue
    }

    It "Counts a directory tree and nested cache contents once when parent runs first" {
        $adobeDir = Join-Path $script:DryRunFixture "Temp\Adobe"
        $nestedDir = Join-Path $adobeDir "MediaCache"
        New-Item -ItemType Directory -Path $nestedDir -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $adobeDir "top.bin"), (New-Object byte[] 4096))
        [IO.File]::WriteAllBytes((Join-Path $nestedDir "clip.bin"), (New-Object byte[] 8192))

        Remove-SafeItem -Path $adobeDir -Description "Temp Adobe tree" -Recurse 6>$null | Should -BeTrue
        Clear-DirectoryContents -Path $adobeDir -Description "Adobe cache" 6>$null
        Remove-SafeItem -Path $nestedDir -Description "Nested Adobe cache" -Recurse 6>$null | Should -BeFalse

        $stats = Get-CleanupStats
        $stats.FilesCleaned | Should -Be 1
        $stats.TotalSizeKB | Should -Be 12
    }

    It "Subtracts already-counted nested cache bytes when child runs before parent" {
        $nvidiaParent = Join-Path $script:DryRunFixture "Temp\NVIDIA Corporation"
        $nvCache = Join-Path $nvidiaParent "NV_Cache"
        New-Item -ItemType Directory -Path $nvCache -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $nvCache "shader.bin"), (New-Object byte[] 8192))
        [IO.File]::WriteAllBytes((Join-Path $nvidiaParent "installer.log"), (New-Object byte[] 4096))

        Clear-DirectoryContents -Path $nvCache -Description "NVIDIA shader cache" 6>$null
        Remove-SafeItem -Path $nvidiaParent -Description "NVIDIA temp folder" -Recurse 6>$null | Should -BeTrue

        $stats = Get-CleanupStats
        $stats.TotalSizeKB | Should -Be 12
        $stats.FilesCleaned | Should -Be 2
    }

    It "Does not suppress a nested row when an outer owner-guarded row is retained" {
        $outer = Join-Path $script:DryRunFixture "AppCache"
        $inner = Join-Path $outer "SubCache"
        New-Item -ItemType Directory -Path $inner -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $inner "entry.bin"), (New-Object byte[] 4096))

        Remove-SafeItems -Paths @($outer) -Description "Held outer cache" -CanRemove { $false } 6>$null
        Clear-DirectoryContents -Path $inner -Description "Eligible inner cache" 6>$null

        $stats = Get-CleanupStats
        $stats.FilesCleaned | Should -Be 1
        $stats.TotalSizeKB | Should -Be 4
    }

    It "Does not suppress a subsequent real deletion or a fresh dry run" {
        $target = Join-Path $script:DryRunFixture "ephemeral.tmp"
        [IO.File]::WriteAllBytes($target, (New-Object byte[] 4096))

        Remove-SafeItem -Path $target -Description "First dry run" 6>$null | Should -BeTrue
        (Get-CleanupStats).TotalSizeKB | Should -Be 4

        Reset-CleanupStats
        Remove-SafeItem -Path $target -Description "Fresh dry run" 6>$null | Should -BeTrue
        (Get-CleanupStats).TotalSizeKB | Should -Be 4

        Set-DryRunMode -Enabled $false
        Reset-CleanupStats
        Remove-SafeItem -Path $target -Description "Real removal" 6>$null | Should -BeTrue
        Test-Path -LiteralPath $target | Should -BeFalse
        (Get-CleanupStats).TotalSizeKB | Should -Be 4
    }
}
