# Mole Windows - protected path segments and user data clean must not touch

BeforeAll {
    $script:WindowsDir = Split-Path -Parent $PSScriptRoot
    $script:LibDir = Join-Path $script:WindowsDir "lib"

    . "$script:LibDir\core\base.ps1"
    . "$script:LibDir\core\log.ps1"
    . "$script:LibDir\core\ui.ps1"
    . "$script:LibDir\core\file_ops.ps1"

    . "$script:LibDir\clean\user.ps1"
    . "$script:LibDir\clean\caches.ps1"
    . "$script:LibDir\clean\dev.ps1"
    . "$script:LibDir\clean\apps.ps1"
    . "$script:LibDir\clean\system.ps1"

    $env:MOLE_DRY_RUN = "1"
    Set-DryRunMode -Enabled $true
}

AfterAll {
    $env:MOLE_DRY_RUN = $null
    Set-DryRunMode -Enabled $false
    $script:MoleCleanPathGuard = $false
}

Describe "Protected path segments" {
    BeforeAll {
        $script:P = Join-Path $TestDrive "Users\tester"
        $script:Roaming = Join-Path $script:P "AppData\Roaming"
        $script:Local = Join-Path $script:P "AppData\Local"
        $script:Chrome = Join-Path $script:Local "Google\Chrome\User Data\Default"
    }

    AfterEach {
        $script:MoleCleanPathGuard = $false
    }

    It "Refuses Windows secret stores and the Start Menu for every command" {
        $script:MoleCleanPathGuard = $false
        $refused = @(
            "$script:Roaming\Microsoft\Credentials\ABCDEF"
            "$script:Local\Microsoft\Credentials"
            "$script:Roaming\Microsoft\Protect\S-1-5-21-1\key"
            "$script:Roaming\Microsoft\Crypto\RSA\S-1-5-21-1\k"
            "$script:Local\Microsoft\Vault\4BF4C442"
            "$script:Roaming\Microsoft\SystemCertificates\My\Certificates\c"
            "$script:Roaming\Microsoft\Windows\Start Menu\Programs\App.lnk"
            "$script:Roaming\microsoft\credentials\lower-case"
        )
        foreach ($path in $refused) {
            Test-SafePath -Path $path | Should -BeFalse -Because $path
        }
    }

    It "Refuses key, browser profile and transcript stores during clean" {
        $script:MoleCleanPathGuard = $true
        $refused = @(
            "$script:P\.ssh\id_ed25519"
            "$script:P\.SSH"
            "$script:P\.gnupg\private-keys-v1.d\k.key"
            "$script:P\.aws\cli\cache\token.json"
            "$script:P\.azure\logs\az.log"
            "$script:P\.kube\cache\discovery\x.json"
            "$script:P\.docker\config.json"
            "$script:Chrome\Login Data"
            "$script:Chrome\Network\Cookies"
            "$script:Chrome\Web Data"
            "$script:Chrome\Local Storage\leveldb\000003.log"
            "$script:Chrome\local storage"
            "$script:Chrome\Session Storage\x"
            "$script:Chrome\IndexedDB\https_example.com_0.indexeddb.leveldb\1.log"
            "$script:Chrome\Sessions\Session_1"
            "$script:Chrome\Local Extension Settings\abc\000001.log"
            "$script:Chrome\Service Worker\ScriptCache\index"
            "$script:Chrome\Service Worker\Database\CURRENT"
            "$script:Chrome\Sync Extension Settings\abc\LOG"
            "$script:Chrome\Managed Extension Settings\abc\LOG"
            "$script:Chrome\Extension State\LOG"
            "$script:Chrome\Sync Data\LevelDB\x"
            "$script:Roaming\Code\User\History\-1a2b\entries.json"
            "$script:P\.claude\projects\proj\session.jsonl"
            "$script:P\.claude\file-history\x"
            "$script:P\.claude\history.jsonl"
            "$script:P\.codex\sessions\2026\10\rollout.jsonl"
            "$script:P\.codex\archived_sessions\rollout.jsonl"
            "$script:P\.codex\history.jsonl"
        )
        foreach ($path in $refused) {
            Test-SafePath -Path $path | Should -BeFalse -Because $path
        }
    }

    It "Matches whole segments, not names that only start the same" {
        $script:MoleCleanPathGuard = $true
        $allowed = @(
            "$script:P\.awsome\cache\x"
            "$script:P\.sshd-cache\x"
            "$script:P\.claude\statsig\x"
            "$script:P\.codex\cache\x"
            "$script:Chrome\Cache\Cache_Data\f_000001"
            "$script:Chrome\CookiesBackup\x"
            "$script:Roaming\Microsoft\Cryptography\x"
            "$script:Roaming\Microsoft\VaultCache\x"
            "$script:Roaming\Code\CachedData\User\x"
        )
        foreach ($path in $allowed) {
            Test-SafePath -Path $path | Should -BeTrue -Because $path
        }
    }

    It "Leaves the clean-only segments to clean, so purge can remove node_modules\cookies" {
        $script:MoleCleanPathGuard = $false
        Test-SafePath -Path (Join-Path $TestDrive "project\node_modules\cookies\index.js") | Should -BeTrue
    }

    It "Turns the clean-only guard on in mo clean" {
        $source = Get-Content -Path (Join-Path $script:WindowsDir "bin\clean.ps1")
        $code = @($source | Where-Object { $_ -notmatch '^\s*#' })
        @($code | Where-Object { $_ -match '^\s*\$script:MoleCleanPathGuard\s*=\s*\$true\s*$' }).Count | Should -Be 1
    }
}

Describe "Clean leaves user data alone" {
    BeforeAll {
        $script:Saved = @{
            USERPROFILE  = $env:USERPROFILE
            APPDATA      = $env:APPDATA
            LOCALAPPDATA = $env:LOCALAPPDATA
            TEMP         = $env:TEMP
            TMP          = $env:TMP
        }

        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString("N"))
        $env:USERPROFILE = Join-Path $root "Users\tester"
        $env:APPDATA = Join-Path $env:USERPROFILE "AppData\Roaming"
        $env:LOCALAPPDATA = Join-Path $env:USERPROFILE "AppData\Local"
        $env:TEMP = Join-Path $env:LOCALAPPDATA "Temp"
        $env:TMP = $env:TEMP
        $old = (Get-Date).AddDays(-200)

        function New-OldFile {
            param([string]$Path)
            New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
            Set-Content -Path $Path -Value ("x" * 2048)
            (Get-Item -LiteralPath $Path).LastWriteTime = $old
            (Get-Item -LiteralPath $Path).CreationTime = $old
            (Get-Item -LiteralPath $Path).CreationTime = $old
        }

        $dropbox = Join-Path $root "Dropbox"
        # Folders clean used to empty or prune that hold user data.
        $script:UserData = @(
            "$env:APPDATA\Zoom\data"
            "$env:APPDATA\Microsoft\Teams\IndexedDB"
            "$env:APPDATA\Microsoft\Teams\Local Storage"
            "$env:APPDATA\Microsoft\Teams\databases"
            "$env:APPDATA\Microsoft\Windows\Recent"
            "$env:LOCALAPPDATA\Microsoft\Office\16.0\OfficeFileCache"
            "$env:LOCALAPPDATA\Microsoft\Office\15.0\OfficeFileCache"
            "$env:LOCALAPPDATA\Microsoft\Outlook\RoamCache"
            "$env:LOCALAPPDATA\Microsoft\OneDrive\logs"
            "$dropbox\.dropbox.cache"
            "$env:USERPROFILE\.aws"
            "$env:USERPROFILE\.azure"
            "$env:USERPROFILE\.kube"
            "$env:APPDATA\jupyter\runtime"
            "$env:USERPROFILE\.hex\packages"
            "$env:USERPROFILE\.cabal\packages"
            "$env:USERPROFILE\.cabal\store"
            "$env:USERPROFILE\.stack\programs"
        )
        $files = @(
            "$env:APPDATA\Zoom\data\zoomus.enc.db"
            "$env:APPDATA\Microsoft\Teams\IndexedDB\https_teams.microsoft.com_0.indexeddb.leveldb\000003.log"
            "$env:APPDATA\Microsoft\Teams\Local Storage\leveldb\000003.log"
            "$env:APPDATA\Microsoft\Teams\databases\Databases.db"
            "$env:APPDATA\Microsoft\Windows\Recent\report.docx.lnk"
            "$env:APPDATA\Microsoft\Windows\Recent\AutomaticDestinations\5f7b5f1e01b83767.automaticDestinations-ms"
            "$env:LOCALAPPDATA\Microsoft\Office\16.0\OfficeFileCache\FSD-1.FSD"
            "$env:LOCALAPPDATA\Microsoft\Office\15.0\OfficeFileCache\FSD-1.FSD"
            "$env:LOCALAPPDATA\Microsoft\Outlook\RoamCache\Stream_Autocomplete_0.dat"
            "$env:LOCALAPPDATA\Microsoft\OneDrive\logs\Personal\general.keystore"
            "$env:LOCALAPPDATA\Microsoft\OneDrive\logs\SyncDiagnostics.log"
            "$dropbox\.dropbox.cache\unsynced.bin"
            "$env:USERPROFILE\.aws\cli\cache\assumed-role.json"
            "$env:USERPROFILE\.azure\logs\az.log"
            "$env:USERPROFILE\.kube\cache\discovery\x.json"
            "$env:APPDATA\jupyter\runtime\kernel-1.json"
            "$env:USERPROFILE\.hex\packages\hexpm\phoenix\mix.exs"
            "$env:USERPROFILE\.cabal\packages\hackage.haskell.org\aeson\aeson.tar.gz"
            "$env:USERPROFILE\.cabal\store\ghc-9.4.7\aeson-2.1.2.1\cabal-hash.txt"
            "$env:USERPROFILE\.stack\programs\x86_64-windows\ghc-9.4.7\bin\ghc.exe"
            "$env:USERPROFILE\memory.dmp"
            "$env:USERPROFILE\install.log"
            # Kept rows, the positive control that the run below lists what it would clean.
            "$env:APPDATA\Microsoft\Teams\Cache\data_0"
            "$env:APPDATA\Microsoft\Teams\GPUCache\data_1"
            "$env:LOCALAPPDATA\CrashDumps\app.exe.1234.dmp"
            "$env:APPDATA\gcloud\logs\gcloud.log"
        )
        foreach ($file in $files) {
            New-OldFile -Path $file
        }
        # The Hex and Stack rows pruned top-level folders by their own age.
        Get-ChildItem -Path "$env:USERPROFILE\.hex\packages" -Directory | ForEach-Object { $_.LastWriteTime = $old }
        Get-ChildItem -Path "$env:USERPROFILE\.stack\programs" -Directory | ForEach-Object { $_.LastWriteTime = $old }
        Get-ChildItem -Path "$env:USERPROFILE\.cabal\store" -Directory | ForEach-Object { $_.LastWriteTime = $old }
        New-Item -ItemType Directory -Path "$env:LOCALAPPDATA\Dropbox" -Force | Out-Null
        @{ personal = @{ path = $dropbox } } | ConvertTo-Json | Set-Content -Path "$env:LOCALAPPDATA\Dropbox\info.json"

        # The segment guard is off here, so these assertions are about the rows themselves.
        $script:MoleCleanPathGuard = $false
        $script:ExportListFile = Join-Path $root "clean-list.txt"
        Reset-CleanupStats

        & {
            Invoke-UserCleanup -TempDaysOld 7 -LogDaysOld 7
            Clear-AppCaches
            Invoke-AppCleanup
            Clear-PythonCaches
            Clear-CloudCliCaches
            Clear-ElixirCaches
            Clear-HaskellCaches
        } 6>$null

        $script:Listed = @()
        if (Test-Path $script:ExportListFile) {
            $script:Listed = @(Get-Content -Path $script:ExportListFile | Where-Object { $_ -and -not $_.StartsWith("#") })
        }
        $script:Stats = Get-CleanupStats
    }

    AfterAll {
        foreach ($name in $script:Saved.Keys) {
            Set-Item -Path "env:$name" -Value $script:Saved[$name]
        }
        Remove-Variable -Name ExportListFile -Scope Script -ErrorAction SilentlyContinue
    }

    It "Lists the cache rows it keeps" {
        $script:Listed | Should -Contain "$env:APPDATA\Microsoft\Teams\Cache\data_0"
        $script:Listed | Should -Contain "$env:APPDATA\Microsoft\Teams\GPUCache\data_1"
        $script:Listed | Should -Contain "$env:LOCALAPPDATA\CrashDumps\app.exe.1234.dmp"
        $script:Listed | Should -Contain "$env:APPDATA\gcloud\logs\gcloud.log"
    }

    It "Never offers <_>" -ForEach @(
        "Zoom\data", "Teams\IndexedDB", "Teams\Local Storage", "Teams\databases", "Windows\Recent",
        "Office\16.0\OfficeFileCache", "Office\15.0\OfficeFileCache", "Outlook\RoamCache", "OneDrive\logs",
        ".dropbox.cache", ".aws", ".azure", ".kube", "jupyter\runtime", ".hex\packages", ".cabal\packages",
        ".cabal\store", ".stack\programs"
    ) {
        $leaf = $_
        $dir = @($script:UserData | Where-Object { $_.EndsWith("\$leaf") })[0]
        $dir | Should -Not -BeNullOrEmpty
        @($script:Listed | Where-Object { $_ -eq $dir -or $_.StartsWith("$dir\") }) | Should -BeNullOrEmpty
    }

    It "Never offers dumps or logs at the profile root" {
        $script:Listed | Should -Not -Contain "$env:USERPROFILE\memory.dmp"
        $script:Listed | Should -Not -Contain "$env:USERPROFILE\install.log"
    }

    It "Counts exactly the paths it lists" {
        $script:Stats.FilesCleaned | Should -Be $script:Listed.Count
    }
}

Describe "Adversarial path protection property matrix" {
    BeforeAll {
        $script:TestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("mole-prop-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $script:TestRoot -Force | Out-Null
        $script:OrigCleanGuard = $script:MoleCleanPathGuard
    }

    AfterAll {
        $script:MoleCleanPathGuard = $script:OrigCleanGuard
        Remove-Item -LiteralPath $script:TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    It "Refuses extended prefixes, Alternate Data Streams, and trailing-dot/space aliases" {
        $script:MoleCleanPathGuard = $true
        $homeRoot = $env:USERPROFILE
        $badPaths = @(
            '\\?\C:\Windows\System32',
            '\\?\C:\Windows\nonexistent.tmp',
            '\\.\C:\Windows\System32',
            '\\?\GLOBALROOT\Device\HarddiskVolume1\Windows',
            'C:\Windows.\System32',
            'C:\Windows \System32',
            'C:\Program Files.\App',
            'C:\Users\Alice\...\foo',
            "$homeRoot\.ssh.\id_ed25519",
            "$homeRoot\.ssh\id_ed25519:stream",
            "$homeRoot\.claude\plans\p.md",
            "$homeRoot\.claude\tasks\t1",
            "$homeRoot\.claude\plugins\p1",
            "$homeRoot\.claude\skills\s1",
            "$homeRoot\.codex\auth.json",
            "$homeRoot\.CLAUDE\SKILLS\s1",
            "$homeRoot\.CODEX\AUTH.JSON",
            "$homeRoot\AppData\Local\Google\Chrome\User Data\Default\Cookies:ads",
            "$homeRoot\AppData\Local\Google\Chrome\User Data\Default\Cookies.",
            '\\?\',
            '\\.\',
            "\\?\$homeRoot"
        )
        foreach ($p in $badPaths) {
            (Test-ProtectedPath -Path $p) | Should -BeTrue -Because "path '$p' must be protected"
            (Test-ProtectedPath -Path $p -AlreadyResolved) | Should -BeTrue -Because "resolved path '$p' must be protected"
        }
    }

    It "Allows ordinary non-protected paths under a temp root" {
        $script:MoleCleanPathGuard = $true
        $safe = Join-Path $script:TestRoot 'cache\entry.tmp'
        (Test-ProtectedPath -Path $safe) | Should -BeFalse
    }

    It "Doubles all five PowerShell single-quote characters in owner command quoting" {
        $sample = "C:\Users\John O$([char]0x2019)Brien\a'b$([char]0x2018)c$([char]0x201A)d$([char]0x201B)e"
        $quoted = "'" + [regex]::Replace($sample, "['\u2018\u2019\u201A\u201B]", '$&$&') + "'"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($quoted, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $strAst = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)
        $strAst.Value | Should -Be $sample
    }

    It 'Protects a non-ASCII path however the whitelist was saved' {
        $cjk = 'D:\' + [char]0x7F13 + [char]0x5B58 + '\' + [char]0x6A21 + [char]0x578B
        if ($PSVersionTable.PSEdition -eq 'Core') { [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance) }
        $ansi = [Text.Encoding]::GetEncoding(0)
        $cases = @(
            @{ Path = $cjk; Encoding = (New-Object Text.UTF8Encoding $false) },
            @{ Path = $cjk; Encoding = (New-Object Text.UTF8Encoding $true) },
            @{ Path = $cjk; Encoding = [Text.Encoding]::Unicode },
            @{ Path = $cjk; Encoding = [Text.Encoding]::BigEndianUnicode }
        )
        # An older ANSI file, wherever this machine's code page can write the name.
        # The last two are ANSI names whose bytes are also valid UTF-8 (GBK, 1252).
        $chance = ('D:\' + [char]0x56FE + [char]0x7247), ('D:\' + [char]0xC3 + [char]0xA9)
        foreach ($name in @(('D:\caf' + [char]0xE9), $cjk) + $chance) {
            if ($ansi.CodePage -ne 65001 -and $ansi.GetString($ansi.GetBytes($name)) -ceq $name) { $cases += @{ Path = $name; Encoding = $ansi } }
        }
        $savedWhitelist = $script:Config.WhitelistFile
        try {
            $script:Config.WhitelistFile = Join-Path $TestDrive 'encoded-whitelist.txt'
            foreach ($case in $cases) {
                [IO.File]::WriteAllText($script:Config.WhitelistFile, "# kept`r`n$($case.Path)`r`n", $case.Encoding)
                $state = Get-WhitelistState
                $state.RetainAll | Should -BeFalse
                Test-Whitelisted -Path "$($case.Path)\weights.bin" -State $state | Should -BeTrue -Because $case.Encoding.WebName
                Test-Whitelisted -Path 'D:\other' -State $state | Should -BeFalse
            }
        }
        finally { $script:Config.WhitelistFile = $savedWhitelist }
    }

    It 'Reads a UTF-8 whitelist with brackets without breaking the match' {
        $name = 'D:\[' + [char]0x56FE + ']'
        $savedWhitelist = $script:Config.WhitelistFile
        try {
            $script:Config.WhitelistFile = Join-Path $TestDrive 'bracket-whitelist.txt'
            [IO.File]::WriteAllText($script:Config.WhitelistFile, "$name`r`n", (New-Object Text.UTF8Encoding $false))
            $state = Get-WhitelistState
            Test-Whitelisted -Path "$name\a.bin" -State $state | Should -BeTrue
            Test-Whitelisted -Path 'D:\other' -State $state | Should -BeFalse
        }
        finally { $script:Config.WhitelistFile = $savedWhitelist }
    }

    It "Expands environment variables in user whitelist.txt entries" {
        $savedWhitelist = $script:Config.WhitelistFile
        $wlFile = Join-Path $script:TestRoot 'whitelist-env.txt'
        try {
            Set-Content -LiteralPath $wlFile -Value '%LOCALAPPDATA%\KeepMe'
            $script:Config.WhitelistFile = $wlFile
            $wlState = Get-WhitelistState
            $target = Join-Path $env:LOCALAPPDATA 'KeepMe\sub'
            (Test-Whitelisted -Path $target -State $wlState) | Should -BeTrue
        }
        finally {
            $script:Config.WhitelistFile = $savedWhitelist
        }
    }

    It "Protects non-C: Program Files and Defender paths when configured via environment" {
        $repo = Split-Path -Parent $PSScriptRoot
        $out = & pwsh -NoProfile -Command "
            `$env:ProgramFiles = 'D:\Program Files'
            `${env:ProgramFiles(x86)} = 'D:\Program Files (x86)'
            `$env:ProgramData = 'D:\ProgramData'
            . '$repo\lib\core\base.ps1'
            @((Test-ProtectedPath -Path 'D:\Program Files\SomeApp'), (Test-ProtectedPath -Path 'D:\ProgramData\Microsoft\Windows Defender\Scan')) -join ','
        " 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) {
            # Fallback to powershell when pwsh is absent on host
            $out = & powershell -NoProfile -Command "
                `$env:ProgramFiles = 'D:\Program Files'
                `${env:ProgramFiles(x86)} = 'D:\Program Files (x86)'
                `$env:ProgramData = 'D:\ProgramData'
                . '$repo\lib\core\base.ps1'
                @((Test-ProtectedPath -Path 'D:\Program Files\SomeApp'), (Test-ProtectedPath -Path 'D:\ProgramData\Microsoft\Windows Defender\Scan')) -join ','
            "
        }
        ($out.Trim()) | Should -Be 'True,True'
    }
}
