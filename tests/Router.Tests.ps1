# Mole Windows - command router tests
# mole.ps1 turns --flags into parameters of bin\<command>.ps1. A flag the
# command does not declare must be refused, never passed on: a script without
# [CmdletBinding()] ignores unknown parameters, and `mo remove --help` used to
# uninstall Mole.

BeforeAll {
    $script:WindowsDir = Split-Path -Parent $PSScriptRoot
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WindowsDir "mole.ps1"), [ref]$null, [ref]$null)
    foreach ($name in @("Resolve-CommandParameterName", "Invoke-MoleCommand")) {
        $definition = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
            }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        Set-Item -Path "function:script:$name" -Value (Get-Item "function:$name").ScriptBlock
    }
    $uninstallAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:WindowsDir "bin\uninstall.ps1"), [ref]$null, [ref]$null)
    $fpDef = $uninstallAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Get-UninstallInventoryFingerprint"
        }, $true)
    . ([scriptblock]::Create($fpDef.Extent.Text))
    Set-Item -Path "function:script:Get-UninstallInventoryFingerprint" -Value (Get-Item "function:Get-UninstallInventoryFingerprint").ScriptBlock
    function Write-MoleError { param($Message) }
    function Get-MoleDebugHeader { param($CommandLine) "header: $CommandLine" }
    function Start-MoleDebugSession { param($Header) $script:DebugSessionCalls += "start:$($Header -join '|')" }
    function Complete-MoleDebugSession { $script:DebugSessionCalls += "complete" }

    $script:MOLE_BIN = Join-Path $TestDrive "bin"
    New-Item -ItemType Directory -Path $script:MOLE_BIN -Force | Out-Null
    # Shaped like bin\remove.ps1 before it gained [CmdletBinding()].
    Set-Content -Path (Join-Path $script:MOLE_BIN "fake.ps1") -Value @'
param(
    [Alias('h')]
    [switch]$ShowHelp,
    [Alias('dry-run')]
    [switch]$DryRun,
    [Alias('d')]
    [switch]$DebugMode
)
if ($ShowHelp) { "HELP" } elseif ($DryRun) { "DRYRUN" } elseif ($DebugMode) { "DEBUG" } else { "ACTED" }
'@
}

Describe "mole.ps1 command router" {
    BeforeEach {
        $script:MoleExitCode = 0
        $script:DebugSessionCalls = @()
    }

    It "Maps <Flag> to the command's own parameter" -ForEach @(
        @{ Flag = "--help"; Expected = "HELP" },
        @{ Flag = "-h"; Expected = "HELP" },
        @{ Flag = "--dry-run"; Expected = "DRYRUN" },
        @{ Flag = "--debug"; Expected = "DEBUG" }
    ) {
        Invoke-MoleCommand -CommandName "fake" -Arguments @($Flag) | Should -Be $Expected
    }

    It "Opens one debug session around a --debug command and closes it" {
        Invoke-MoleCommand -CommandName "fake" -Arguments @("--debug") | Should -Be "DEBUG"
        $script:DebugSessionCalls | Should -Be @("start:header: fake --debug", "complete")
    }

    It "Leaves the debug session alone without --debug" {
        Invoke-MoleCommand -CommandName "fake" -Arguments @("--dry-run") | Should -Be "DRYRUN"
        Invoke-MoleCommand -CommandName "fake" -Arguments @() | Should -Be "ACTED"
        $script:DebugSessionCalls | Should -BeNullOrEmpty
    }

    It "Refuses an unknown option without running the command" {
        $output = @(Invoke-MoleCommand -CommandName "fake" -Arguments @("--bogus"))
        $output | Should -Not -Contain "ACTED"
        $script:MoleExitCode | Should -Be 2
    }

    It "Refuses a missing Analyze path value before -- without enabling debug" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "analyze.ps1") -Value 'param([string]$Path, [switch]$DebugMode) "SCANNED"'
        $output = @(Invoke-MoleCommand -CommandName "analyze" -Arguments @("--path", "--", "--debug"))
        $output | Should -Not -Contain "SCANNED"
        $script:MoleExitCode | Should -Be 2
        $script:DebugSessionCalls.Count | Should -Be 0
    }

    It "Stops option parsing at -- for non-analyze commands without enabling debug" {
        $output = @(Invoke-MoleCommand -CommandName "fake" -Arguments @("--dry-run", "--", "--debug"))
        $output | Should -Be @("DRYRUN")
        $script:MoleExitCode | Should -Be 0
        $script:DebugSessionCalls | Should -BeNullOrEmpty
    }

    It "Refuses a missing option value before -- for non-analyze commands" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "watch.ps1") -Value 'param([switch]$Json, [string]$Interval) "json=$Json interval=$Interval"'
        $output = @(Invoke-MoleCommand -CommandName "watch" -Arguments @("--interval", "--", "--json"))
        $output | Should -BeNullOrEmpty
        $script:MoleExitCode | Should -Be 2
    }

    It "Preserves a literal trailing apostrophe in positional and named paths" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "path.ps1") -Value 'param([string]$Path) $Path'
        $literal = "C:\fixture\reports'"
        Invoke-MoleCommand -CommandName "path" -Arguments @($literal) | Should -BeExactly $literal
        Invoke-MoleCommand -CommandName "path" -Arguments @("--path=$literal") | Should -BeExactly $literal
    }

    It "Gives a value flag the next word as <Case>" -ForEach @(
        @{ Case = "two words"; Arguments = @("--watch", "--interval", "1s"); Expected = "watch=True interval=1s json=False" },
        @{ Case = "one word"; Arguments = @("--watch", "--interval=1s"); Expected = "watch=True interval=1s json=False" },
        @{ Case = "a value before a switch"; Arguments = @("--interval", "2s", "--json"); Expected = "watch=False interval=2s json=True" },
        @{ Case = "switches alone"; Arguments = @("--watch", "--json"); Expected = "watch=True interval= json=True" }
    ) {
        # Shaped like bin\status.ps1: switches beside one [string] option.
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "watch.ps1") -Value @'
[CmdletBinding()]
param([switch]$Json, [switch]$Watch, [string]$Interval)
"watch=$Watch interval=$Interval json=$Json"
'@
        Invoke-MoleCommand -CommandName "watch" -Arguments $Arguments | Should -BeExactly $Expected
        $script:MoleExitCode | Should -Be 0
    }

    It "Refuses an unknown command with a failure exit code" {
        Invoke-MoleCommand -CommandName "missing" -Arguments @()
        $script:MoleExitCode | Should -Be 2
    }

    It "Preserves native TUI exit codes and resets stale results for help" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "status.ps1") -Value 'param([switch]$ShowHelp) if ($ShowHelp) { return }; & $env:ComSpec /d /c exit 7; exit $LASTEXITCODE'
        Invoke-MoleCommand -CommandName "status" -Arguments @()
        $script:MoleExitCode | Should -Be 7
        Invoke-MoleCommand -CommandName "status" -Arguments @("--help")
        $script:MoleExitCode | Should -Be 0
    }

    It "Returns the purge result as the exit code" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "purge.ps1") -Value 'exit 1'
        Invoke-MoleCommand -CommandName "purge" -Arguments @()
        $script:MoleExitCode | Should -Be 1
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "purge.ps1") -Value '& $env:ComSpec /d /c exit 9; exit 0'
        Invoke-MoleCommand -CommandName "purge" -Arguments @()
        $script:MoleExitCode | Should -Be 0
    }

    It "Returns the clean result as the exit code" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "clean.ps1") -Value 'exit 1'
        Invoke-MoleCommand -CommandName "clean" -Arguments @()
        $script:MoleExitCode | Should -Be 1
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "clean.ps1") -Value '& $env:ComSpec /d /c exit 9; exit 0'
        Invoke-MoleCommand -CommandName "clean" -Arguments @()
        $script:MoleExitCode | Should -Be 0
    }

    It "Returns the uninstall result as the exit code" {
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "uninstall.ps1") -Value 'exit 1'
        Invoke-MoleCommand -CommandName "uninstall" -Arguments @()
        $script:MoleExitCode | Should -Be 1
        Set-Content -LiteralPath (Join-Path $script:MOLE_BIN "uninstall.ps1") -Value '& $env:ComSpec /d /c exit 9; exit 0'
        Invoke-MoleCommand -CommandName "uninstall" -Arguments @()
        $script:MoleExitCode | Should -Be 0
    }

    It "Maps <Flag> to <Expected> on the real <Name> command" -ForEach @(
        @{ Name = "uninstall"; Flag = "list"; Expected = "List" },
        @{ Name = "analyze"; Flag = "json"; Expected = "Json" },
        @{ Name = "remove"; Flag = "dry-run"; Expected = "DryRun" }
    ) {
        $declared = (Get-Command -Name (Join-Path $script:WindowsDir "bin\$Name.ps1") -CommandType ExternalScript).Parameters
        Resolve-CommandParameterName -Parameters $declared -Flag $Flag | Should -Be $Expected
    }

    It "Shows help for every real command" -ForEach @(
        "clean", "uninstall", "optimize", "analyze", "status", "purge", "installer", "update", "remove"
    ) {
        $declared = (Get-Command -Name (Join-Path $script:WindowsDir "bin\$_.ps1") -CommandType ExternalScript).Parameters
        Resolve-CommandParameterName -Parameters $declared -Flag "help" | Should -Be "ShowHelp"
    }
}

Describe "mo --help and --version" {
    BeforeAll {
        $script:Mole = Join-Path $script:WindowsDir "mole.ps1"
    }

    It "Shows the logo with the Windows website and the macOS command layout" {
        $output = (& powershell -NoProfile -ExecutionPolicy Bypass -Command "& '$($script:Mole)' '--help'" 2>&1 | Out-String)
        $output | Should -Match "https://mole\.fit/windows"
        $output | Should -Match "COMMANDS"
        $output | Should -Match "mo uninstall --dry-run"
    }

    It "Routes the analyse spelling to analyze from the installed File entrypoint" {
        $output = & { $ErrorActionPreference = "Continue"; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Mole analyse --help 2>&1 | Out-String }
        $LASTEXITCODE | Should -Be 0
        $output | Should -Match 'Interactive disk space analyzer'
    }

    It "Returns failure for an unknown command from the installed File entrypoint" {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $script:Mole not-a-command 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 2
    }

    It "Rejects bare -- before --help from the CLI entrypoint" {
        $output = (& powershell -NoProfile -ExecutionPolicy Bypass -Command "& '$($script:Mole)' '--' '--help'; exit `$LASTEXITCODE" 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 2 -Because $output
        $output | Should -Match "Unknown command: --"
    }

    It "Shows help when --help precedes -- from the CLI entrypoint" {
        $output = (& powershell -NoProfile -ExecutionPolicy Bypass -Command "& '$($script:Mole)' '--help' '--' '--version'; exit `$LASTEXITCODE" 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 0 -Because $output
        $output | Should -Match "COMMANDS"
    }

    It "Reports the version, platform and install method" {
        $output = (& powershell -NoProfile -ExecutionPolicy Bypass -Command "& '$($script:Mole)' '--version'" 2>&1 | Out-String)
        $output | Should -Match "Mole version \d+\.\d+\.\d+"
        $output | Should -Match "Architecture: "
        $output | Should -Match "Install: (Source|Portable|winget|Scoop|Chocolatey)"
    }
}

Describe "mo remove" {
    BeforeAll {
        $script:Fake = Join-Path $TestDrive "fake-install"
        New-Item -ItemType Directory -Path (Join-Path $script:Fake "bin") -Force | Out-Null
        Copy-Item (Join-Path $script:WindowsDir "bin\remove.ps1") (Join-Path $script:Fake "bin\remove.ps1")
        # Stands in for the real installer: records that removal was requested.
        Set-Content -Path (Join-Path $script:Fake "install.ps1") -Value 'param([string]$InstallDir, [switch]$Uninstall) Set-Content -Path (Join-Path $InstallDir "uninstall-called.txt") -Value $InstallDir'
    }

    It "Removes nothing when the answer is not y" {
        $output = ("n" | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Fake "bin\remove.ps1") 2>&1 | Out-String)
        $output | Should -Match "Cancelled"
        Test-Path (Join-Path $script:Fake "uninstall-called.txt") | Should -BeFalse
    }

    It "Sends a <Manager> install to its package manager instead of removing files" -ForEach @(
        @{ Manager = "Scoop"; Dir = "scoop\apps\mole\1.36.0"; Expected = "scoop uninstall mole" },
        @{ Manager = "Chocolatey"; Dir = "chocolatey\lib\mole\tools"; Expected = "choco uninstall mole" },
        @{ Manager = "winget"; Dir = "Microsoft\WinGet\Packages\tw93.MoleCLI_Microsoft.Winget.Source_8wekyb3d8bbwe"; Expected = "winget uninstall tw93.MoleCLI" }
    ) {
        $managed = Join-Path $TestDrive $Dir
        New-Item -ItemType Directory -Path (Join-Path $managed "bin") -Force | Out-Null
        Copy-Item (Join-Path $script:WindowsDir "bin\remove.ps1") (Join-Path $managed "bin\remove.ps1")
        Copy-Item (Join-Path $script:Fake "install.ps1") (Join-Path $managed "install.ps1")

        $output = ("y" | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $managed "bin\remove.ps1") 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match ([regex]::Escape($Expected))
        Test-Path (Join-Path $managed "uninstall-called.txt") | Should -BeFalse
    }

    It "Sends an install under a custom ChocolateyInstall root to choco instead of removing files" {
        $root = Join-Path $TestDrive "pkgs"
        $managed = Join-Path $root "lib\mole\tools"
        New-Item -ItemType Directory -Path (Join-Path $managed "bin") -Force | Out-Null
        Copy-Item (Join-Path $script:WindowsDir "bin\remove.ps1") (Join-Path $managed "bin\remove.ps1")
        Copy-Item (Join-Path $script:Fake "install.ps1") (Join-Path $managed "install.ps1")

        $saved = $env:ChocolateyInstall
        try {
            $env:ChocolateyInstall = $root
            $output = ("y" | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $managed "bin\remove.ps1") 2>&1 | Out-String)
            $LASTEXITCODE | Should -Be 1
        }
        finally {
            $env:ChocolateyInstall = $saved
        }
        $output | Should -Match ([regex]::Escape("choco uninstall mole"))
        Test-Path (Join-Path $managed "uninstall-called.txt") | Should -BeFalse
    }

    It "Refuses to preview with an installer that cannot preview <_>" -ForEach @("with --dry-run", "with MOLE_DRY_RUN=1") {
        # The stand-in installer has no -DryRun parameter, like one from before
        # the preview existed: it would ignore the switch and uninstall.
        $saved = $env:MOLE_DRY_RUN
        try {
            if ($_ -eq "with --dry-run") {
                $env:MOLE_DRY_RUN = $null
                $output = ('' | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Fake "bin\remove.ps1") -DryRun 2>&1 | Out-String)
            }
            else {
                $env:MOLE_DRY_RUN = "1"
                $output = ('' | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Fake "bin\remove.ps1") 2>&1 | Out-String)
            }
            $code = $LASTEXITCODE
        }
        finally { $env:MOLE_DRY_RUN = $saved }
        $code | Should -Be 1
        $output | Should -Match "cannot preview removal; nothing was changed"
        Test-Path (Join-Path $script:Fake "uninstall-called.txt") | Should -BeFalse
    }

    It "Refuses install.ps1 -DryRun without -Uninstall and installs nothing" {
        $target = Join-Path $TestDrive "dry-run-install-target"
        $output = ('' | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:WindowsDir "install.ps1") -InstallDir $target -DryRun 2>&1 | Out-String)
        $LASTEXITCODE | Should -Be 1
        $output | Should -Match "-DryRun works only with -Uninstall"
        Test-Path -LiteralPath $target | Should -BeFalse
    }

    It "Returns the refusal's exit code through the router" {
        $root = Join-Path $TestDrive "remove-exit-code"
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "mole.ps1") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "VERSION") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "lib") -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\remove.ps1") -Destination (Join-Path $root "bin")
        Copy-Item -LiteralPath (Join-Path $script:Fake "install.ps1") -Destination $root
        $profile = Join-Path $TestDrive "remove-exit-code-profile"
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        $savedProfile = $env:USERPROFILE
        $savedDryRun = $env:MOLE_DRY_RUN
        try {
            $env:USERPROFILE = $profile
            $env:MOLE_DRY_RUN = $null
            $output = ('' | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root "mole.ps1") remove --dry-run 2>&1 | Out-String)
            $code = $LASTEXITCODE
        }
        finally {
            $env:USERPROFILE = $savedProfile
            $env:MOLE_DRY_RUN = $savedDryRun
        }
        $code | Should -Be 1 -Because $output
        Test-Path (Join-Path $root "uninstall-called.txt") | Should -BeFalse
    }

    It "Asks with the install path and removes on y" {
        $output = ("y" | & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Fake "bin\remove.ps1") 2>&1 | Out-String)
        $output | Should -Not -Match "cannot be retrieved"
        Test-Path (Join-Path $script:Fake "uninstall-called.txt") | Should -BeTrue
    }
}

Describe "mo --version install line" {
    BeforeAll {
        $windowsDir = Split-Path -Parent $PSScriptRoot
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $windowsDir "mole.ps1"), [ref]$null, [ref]$null)
        foreach ($name in @("Get-MoleSourceCommit", "Get-MoleInstallDescription", "Get-MoleInstallMethod")) {
            $definition = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
                }, $true)
            . ([scriptblock]::Create($definition.Extent.Text))
            Set-Item -Path "function:script:$name" -Value (Get-Item "function:$name").ScriptBlock
        }
        $script:Sha = "0123456789abcdef0123456789abcdef01234567"
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path (Join-Path $script:Root ".git\refs\heads") -Force | Out-Null
    }

    It "Names the commit of a checked-out release tag" {
        Set-Content -LiteralPath (Join-Path $script:Root ".git\HEAD") -Value $script:Sha
        Get-MoleInstallDescription -RootDir $script:Root | Should -BeExactly "Source (0123456)"
    }

    It "Follows a branch ref, loose or packed" {
        Set-Content -LiteralPath (Join-Path $script:Root ".git\HEAD") -Value "ref: refs/heads/windows"
        Set-Content -LiteralPath (Join-Path $script:Root ".git\packed-refs") -Value @("# pack-refs with: peeled", "$($script:Sha) refs/heads/windows")
        Get-MoleInstallDescription -RootDir $script:Root | Should -BeExactly "Source (0123456)"

        Set-Content -LiteralPath (Join-Path $script:Root ".git\refs\heads\windows") -Value ("f" * 40)
        Get-MoleInstallDescription -RootDir $script:Root | Should -BeExactly "Source (fffffff)"
    }

    It "Says Source without a commit when the metadata cannot be read" {
        Set-Content -LiteralPath (Join-Path $script:Root ".git\HEAD") -Value "ref: refs/heads/missing"
        Get-MoleInstallDescription -RootDir $script:Root | Should -BeExactly "Source"
    }

    It "Leaves a copy without Git metadata as Portable" {
        Remove-Item -LiteralPath (Join-Path $script:Root ".git") -Recurse -Force
        Get-MoleInstallDescription -RootDir $script:Root | Should -BeExactly "Portable"
    }
}

Describe "Debug through installed launcher call shapes" {
    It "Creates a debug session through <_>" -ForEach @("File", "Command") {
        $profile = Join-Path $TestDrive ("debug-" + $_)
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        $savedProfile = $env:USERPROFILE
        $savedDebug = $env:MOLE_DEBUG
        $mole = Join-Path (Split-Path -Parent $PSScriptRoot) "mole.ps1"
        try {
            $env:USERPROFILE = $profile
            $env:MOLE_DEBUG = $null
            # Debug lines go to stderr when stdout is redirected, and Windows
            # PowerShell turns each into an error record that a Stop
            # preference would throw on; they are what this test reads.
            if ($_ -eq "File") {
                $output = & { $ErrorActionPreference = "Continue"; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mole clean --help --debug 2>&1 | Out-String }
            }
            else {
                $command = "& '" + $mole.Replace("'", "''") + "' 'clean' '--help' '--debug'; exit `$LASTEXITCODE"
                $output = & { $ErrorActionPreference = "Continue"; & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $command 2>&1 | Out-String }
            }
            $LASTEXITCODE | Should -Be 0
            $output | Should -Match 'Debug logging enabled'
            $output | Should -Match 'Debug session log saved'
            $log = Join-Path $profile ".config\mole\mole_debug_session.log"
            Test-Path -LiteralPath $log | Should -BeTrue
            [System.IO.File]::ReadAllText($log) | Should -Match 'Command: mo clean .*--debug'
        }
        finally {
            $env:USERPROFILE = $savedProfile
            $env:MOLE_DEBUG = $savedDebug
        }
    }
}

Describe "Analyze debug routing" {
    It "Accepts the shared debug option and starts a session before Analyze help" {
        $profile = Join-Path $TestDrive "analyze-debug"
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        $previous = $env:USERPROFILE
        try {
            $env:USERPROFILE = $profile
            $mole = Join-Path $script:WindowsDir 'mole.ps1'
            $output = & { $ErrorActionPreference = "Continue"; & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mole analyze --help --debug 2>&1 | Out-String }
            $LASTEXITCODE | Should -Be 0
            $output | Should -Match 'Interactive disk space analyzer'
            $log = Join-Path $profile '.config\mole\mole_debug_session.log'
            [System.IO.File]::ReadAllText($log) | Should -Match 'Command: mo analyze .*--debug'
        }
        finally { $env:USERPROFILE = $previous }
    }
}

Describe "Machine-readable output through installed launcher call shapes" {
    BeforeAll {
        function Invoke-MoleShape {
            # -EmptyInput gives the child an empty stdin: with a console as stdin, a
            # child that reaches a key prompt would wait instead of failing.
            param([string]$Shape, [string]$Mole, [string[]]$Arguments, [switch]$EmptyInput, [string]$HostPath = 'powershell.exe')
            # Assigning native output captures stdout only, the redirected
            # stream an agent reads; stderr stays out of the JSON.
            if ($Shape -eq "File") {
                if ($EmptyInput) { $lines = '' | & $HostPath -NoProfile -ExecutionPolicy Bypass -File $Mole @Arguments }
                else { $lines = & $HostPath -NoProfile -ExecutionPolicy Bypass -File $Mole @Arguments }
            }
            else {
                $quoted = @($Arguments | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join " "
                $command = "& '" + $Mole.Replace("'", "''") + "' $quoted; exit `$LASTEXITCODE"
                if ($EmptyInput) { $lines = '' | & $HostPath -NoProfile -ExecutionPolicy Bypass -Command $command }
                else { $lines = & $HostPath -NoProfile -ExecutionPolicy Bypass -Command $command }
            }
            [pscustomobject]@{ Text = (@($lines) -join "`n"); ExitCode = $LASTEXITCODE }
        }
    }

    It "Prints the cached uninstall inventory as JSON through <Shape><Label>" -ForEach @(
        @{ Shape = "File"; Debug = $false; Label = "" },
        @{ Shape = "Command"; Debug = $false; Label = "" },
        @{ Shape = "File"; Debug = $true; Label = " with --debug" },
        @{ Shape = "Command"; Debug = $true; Label = " with --debug" }
    ) {
        $profile = Join-Path $TestDrive ("list-" + $Shape + $(if ($Debug) { "-debug" } else { "" }))
        $cacheDir = Join-Path $profile ".cache\mole"
        New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        # A fresh cache stands in for the registry, so the child never scans this machine.
        $cache = @(
            [ordered]@{ Name = "Cached Tool"; Publisher = "Contoso"; Version = "3.0"; SizeKB = 1024; SizeHuman = "1.0MB"; SizeChecked = $true
                InstallLocation = "C:\Tools\Cached"; RegistryKey = "HKLM-test\cached"; PackageFullName = $null; Source = "Registry" }
        )
        $cachePayload = [ordered]@{
            Fingerprint = Get-UninstallInventoryFingerprint
            Apps        = $cache
        }
        [System.IO.File]::WriteAllText((Join-Path $cacheDir "app_scan_cache_v8.json"), (ConvertTo-Json -InputObject $cachePayload -Depth 4))
        $saved = $env:USERPROFILE
        try {
            $env:USERPROFILE = $profile
            $arguments = @("uninstall", "--list")
            # Debug lines and the session notes go to stderr, not into the JSON.
            if ($Debug) { $arguments += "--debug" }
            $result = Invoke-MoleShape -Shape $Shape -Mole (Join-Path $script:WindowsDir "mole.ps1") -Arguments $arguments
        }
        finally { $env:USERPROFILE = $saved }

        $result.ExitCode | Should -Be 0
        $result.Text.TrimStart().StartsWith("[") | Should -BeTrue
        $result.Text.TrimEnd().EndsWith("]") | Should -BeTrue
        if ($Debug) {
            [System.IO.File]::ReadAllText((Join-Path $profile ".config\mole\mole_debug_session.log")) | Should -Match 'Loading from cache'
        }
        $parsed = ConvertFrom-Json -InputObject $result.Text
        @($parsed).Count | Should -Be 1
        @($parsed)[0].id | Should -BeExactly "registry:HKLM-test\cached"
        @($parsed)[0].size_bytes | Should -Be 1048576
        Test-Path -LiteralPath (Join-Path $profile ".config\mole\operations.log") | Should -BeFalse
    }

    It "Previews the uninstall inventory without a console through <_>" -ForEach @("File", "Command") {
        $profile = Join-Path $TestDrive ("dry-run-" + $_)
        $cacheDir = Join-Path $profile ".cache\mole"
        New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        $cache = @(
            [ordered]@{ Name = "Cached Tool"; Publisher = "Contoso"; Version = "3.0"; SizeKB = 1024; SizeHuman = "1.0MB"; SizeChecked = $true
                InstallLocation = "C:\Tools\Cached"; RegistryKey = "HKLM-test\cached"; PackageFullName = $null; Source = "Registry" }
        )
        $cacheFile = Join-Path $cacheDir "app_scan_cache_v8.json"
        $cachePayload = [ordered]@{
            Fingerprint = Get-UninstallInventoryFingerprint
            Apps        = $cache
        }
        [System.IO.File]::WriteAllText($cacheFile, (ConvertTo-Json -InputObject $cachePayload -Depth 4))
        $written = (Get-Item -LiteralPath $cacheFile).LastWriteTimeUtc
        $saved = $env:USERPROFILE
        try {
            $env:USERPROFILE = $profile
            $result = Invoke-MoleShape -Shape $_ -Mole (Join-Path $script:WindowsDir "mole.ps1") -Arguments @("uninstall", "--dry-run") -EmptyInput
        }
        finally { $env:USERPROFILE = $saved }

        $result.ExitCode | Should -Be 0
        $parsed = ConvertFrom-Json -InputObject $result.Text
        @($parsed).Count | Should -Be 1
        @($parsed)[0].id | Should -BeExactly "registry:HKLM-test\cached"
        (Get-Item -LiteralPath $cacheFile).LastWriteTimeUtc | Should -Be $written
        Test-Path -LiteralPath (Join-Path $profile ".config\mole\operations.log") | Should -BeFalse
    }

    It "Previews Mole removal through <Shape><Label>" -ForEach @(
        @{ Shape = "File"; FromEnvironment = $false; Label = "" },
        @{ Shape = "Command"; FromEnvironment = $false; Label = "" },
        @{ Shape = "File"; FromEnvironment = $true; Label = " with MOLE_DRY_RUN=1" },
        @{ Shape = "Command"; FromEnvironment = $true; Label = " with MOLE_DRY_RUN=1" }
    ) {
        $name = "remove-" + $Shape + $(if ($FromEnvironment) { "-env" } else { "" })
        $root = Join-Path $TestDrive $name
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        foreach ($file in @("mole.ps1", "VERSION", "install.ps1")) {
            Copy-Item -LiteralPath (Join-Path $script:WindowsDir $file) -Destination $root
        }
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "lib") -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\remove.ps1") -Destination (Join-Path $root "bin")
        $profile = Join-Path $TestDrive ($name + "-profile")
        New-Item -ItemType Directory -Path (Join-Path $profile ".cache\mole"), (Join-Path $profile ".config\mole") -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $profile ".cache\mole\keep.txt") -Value "cache"
        Set-Content -LiteralPath (Join-Path $profile ".config\mole\whitelist.txt") -Value "config"
        # Files only, by size and write time; the host may write under AppData.
        $snapshot = {
            @(foreach ($folder in @($root, $profile)) {
                    Get-ChildItem -LiteralPath $folder -Recurse -Force -File |
                        # Relative to the folder: TestDrive itself sits under AppData\Local\Temp.
                        Where-Object { $_.FullName.Substring($folder.Length) -notmatch '^\\AppData(\\|$)' } |
                        ForEach-Object { "$($_.FullName)|$($_.Length)|$($_.LastWriteTimeUtc.Ticks)" }
                }) | Sort-Object
        }
        $before = & $snapshot
        $pathBefore = [Environment]::GetEnvironmentVariable("PATH", "User")
        $savedProfile = $env:USERPROFILE
        $savedDryRun = $env:MOLE_DRY_RUN
        try {
            $env:USERPROFILE = $profile
            if ($FromEnvironment) {
                $env:MOLE_DRY_RUN = "1"
                $arguments = @("remove")
            }
            else {
                $env:MOLE_DRY_RUN = $null
                $arguments = @("remove", "--dry-run")
            }
            $result = Invoke-MoleShape -Shape $Shape -Mole (Join-Path $root "mole.ps1") -Arguments $arguments -EmptyInput
        }
        finally {
            $env:USERPROFILE = $savedProfile
            $env:MOLE_DRY_RUN = $savedDryRun
            # A broken gate must not cost the test machine its PATH value.
            $pathAfter = [Environment]::GetEnvironmentVariable("PATH", "User")
            if ($pathAfter -cne $pathBefore) { [Environment]::SetEnvironmentVariable("PATH", $pathBefore, "User") }
        }
        $pathAfter | Should -BeExactly $pathBefore -Because "a preview must not write the user PATH"

        $result.ExitCode | Should -Be 0
        $result.Text | Should -Match "Dry run complete - no changes made"
        $result.Text | Should -Match ("(?m)Would remove directory: .*" + [regex]::Escape($name) + "\s*$")
        $result.Text | Should -Match "Would ask: Remove config files\?"
        $result.Text | Should -Not -Match "Remove Mole from"
        ((& $snapshot) -join "`n") | Should -BeExactly ($before -join "`n")
        Test-Path -LiteralPath (Join-Path $profile ".config\mole\operations.log") | Should -BeFalse
    }

    It "Passes --interval with its value to the status tool through <_>" -ForEach @("File", "Command") {
        $root = Join-Path $TestDrive ("status-" + $_)
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "mole.ps1") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "VERSION") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "lib") -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\status.ps1") -Destination (Join-Path $root "bin")
        $stub = Join-Path $root "bin\status-stub.cmd"
        Set-Content -LiteralPath $stub -Value "@echo off`r`necho ARGS=%*" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $root "lib\core\tui_binaries.ps1") -Value "function Ensure-TuiBinary { param(`$Name, `$WindowsDir, `$DestinationPath, `$SourcePath) '$stub' }" -Encoding ASCII

        $result = Invoke-MoleShape -Shape $_ -Mole (Join-Path $root "mole.ps1") -Arguments @("status", "--watch", "--interval", "1s")

        $result.ExitCode | Should -Be 0
        $result.Text | Should -Match '(?m)^ARGS=--watch --interval=1s\s*$'
    }

    It "Passes --json and the path to the analyzer through <_>" -ForEach @("File", "Command") {
        $root = Join-Path $TestDrive ("analyze-" + $_)
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "mole.ps1") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "VERSION") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "lib") -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\analyze.ps1") -Destination (Join-Path $root "bin")
        # A stand-in analyzer that reports what it was given.
        $stub = Join-Path $root "bin\analyze-stub.cmd"
        Set-Content -LiteralPath $stub -Value "@echo off`r`necho ARGS=%*`r`necho TARGET=%MO_ANALYZE_PATH%" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $root "lib\core\tui_binaries.ps1") -Value "function Ensure-TuiBinary { param(`$Name, `$WindowsDir, `$DestinationPath, `$SourcePath) '$stub' }" -Encoding ASCII
        $target = Join-Path $TestDrive "scan target"
        New-Item -ItemType Directory -Path $target -Force | Out-Null

        $result = Invoke-MoleShape -Shape $_ -Mole (Join-Path $root "mole.ps1") -Arguments @("analyze", "--json", $target)

        $result.ExitCode | Should -Be 0
        $result.Text | Should -Match '(?m)^ARGS=--json\s*$'
        $result.Text | Should -Match ('(?m)^TARGET=' + [regex]::Escape($target) + '\s*$')
    }

    It "Passes a literal Analyze path after -- through <_>" -ForEach @("File", "Command") {
        $root = Join-Path $TestDrive ("literal-" + $_)
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        foreach ($file in @("mole.ps1", "VERSION", "lib")) {
            Copy-Item -LiteralPath (Join-Path $script:WindowsDir $file) -Destination $root -Recurse
        }
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\analyze.ps1") -Destination (Join-Path $root "bin")
        Set-Content -LiteralPath (Join-Path $root "lib\core\tui_binaries.ps1") -Value 'function Ensure-TuiBinary { Join-Path $PSScriptRoot "stub.ps1" }'
        Set-Content -LiteralPath (Join-Path $root "lib\core\stub.ps1") -Value '"$args|$env:MO_ANALYZE_PATH"; exit 0'

        $saved = $env:USERPROFILE
        try {
            $env:USERPROFILE = $root
            $result = Invoke-MoleShape -Shape $_ -HostPath (Get-Process -Id $PID).Path -Mole (Join-Path $root "mole.ps1") -Arguments @("analyze", "--json", "--", "--debug")
        }
        finally { $env:USERPROFILE = $saved }

        $result.ExitCode | Should -Be 0 -Because $result.Text
        $result.Text.Trim() | Should -BeExactly "--json|--debug"
        [IO.File]::Exists("$root\.config\mole\mole_debug_session.log") | Should -BeFalse
    }

    It "Keeps analyze --json --debug stdout to the analyzer's output through <_>" -ForEach @("File", "Command") {
        $root = Join-Path $TestDrive ("analyze-debug-" + $_)
        New-Item -ItemType Directory -Path (Join-Path $root "bin") -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "mole.ps1") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "VERSION") -Destination $root
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "lib") -Destination $root -Recurse
        Copy-Item -LiteralPath (Join-Path $script:WindowsDir "bin\analyze.ps1") -Destination (Join-Path $root "bin")
        $stub = Join-Path $root "bin\analyze-stub.cmd"
        Set-Content -LiteralPath $stub -Value "@echo off`r`necho {}" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $root "lib\core\tui_binaries.ps1") -Value "function Ensure-TuiBinary { param(`$Name, `$WindowsDir, `$DestinationPath, `$SourcePath) '$stub' }" -Encoding ASCII
        $profile = Join-Path $TestDrive ("analyze-debug-profile-" + $_)
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        $saved = $env:USERPROFILE
        try {
            $env:USERPROFILE = $profile
            $result = Invoke-MoleShape -Shape $_ -Mole (Join-Path $root "mole.ps1") -Arguments @("analyze", "--json", "--debug")
        }
        finally { $env:USERPROFILE = $saved }

        $result.ExitCode | Should -Be 0
        $result.Text.Trim() | Should -BeExactly "{}"
        Test-Path -LiteralPath (Join-Path $profile ".config\mole\mole_debug_session.log") | Should -BeTrue
    }
}
