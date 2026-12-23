# Pester tests for tools\Install-PSDKModule.ps1.
# Nothing here touches a real user module path or a real .lnk: installs go
# to $TestDrive via the -Destination seam and shortcuts to $TestDrive via
# the -ShortcutDirectory seam. The script is additionally parse- and
# ASCII-checked at file scope.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:ToolsDir = Join-Path $script:RepoRoot 'tools'
    $script:InstallScript = Join-Path $script:ToolsDir 'Install-PSDKModule.ps1'
    # Mirrors of tools\Install-PSDKModule.ps1: $runtimeItems and the
    # bundled task-script list. Both lists must track the installer.
    $script:RuntimeItems = @('src', 'checks', 'PSDiagKit.psd1', 'PSDiagKit.psm1')
    $script:BundledTaskDir = 'tools'
    $script:BundledTaskScripts = @('Install-PSDKTask.ps1', 'Uninstall-PSDKTask.ps1')

    function script:Read-PSDKLnk {
        # Reads a .lnk's stored target/arguments/description via
        # WScript.Shell. Reading an existing .lnk never requires the
        # target to exist; WScript.Shell resolves the bare 'powershell.exe'
        # target to the full App Paths location, so callers assert the exe
        # name, not the raw string.
        param([Parameter(Mandatory)][string]$Path)
        $shell = New-Object -ComObject WScript.Shell
        try {
            $sc = $shell.CreateShortcut($Path)
            return [pscustomobject]@{
                TargetPath  = [string]$sc.TargetPath
                Arguments   = [string]$sc.Arguments
                Description = [string]$sc.Description
            }
        }
        finally {
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
        }
    }
}

Describe 'PSDiagKit module installer' {
    It 'the installer parses without errors' {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile(
            $script:InstallScript, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0 -Because "$script:InstallScript must parse cleanly"
    }

    It 'the installer is pure ASCII' {
        $bytes = [System.IO.File]::ReadAllBytes($script:InstallScript)
        @($bytes | Where-Object { $_ -ge 0x80 }).Count | Should -Be 0 `
            -Because "$script:InstallScript must stay pure ASCII"
    }

    It '-WhatIf copies nothing to the destination' {
        $dest = Join-Path $TestDrive 'WhatIfModule'
        $sc = Join-Path $TestDrive 'WhatIfShortcuts'
        $out = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc -WhatIf
        ($out | Out-String) | Should -Match 'Next steps'
        Test-Path -LiteralPath $dest | Should -BeFalse `
            -Because '-WhatIf must not create or copy anything'
        Test-Path -LiteralPath $sc | Should -BeFalse `
            -Because '-WhatIf must not create the shortcut directory either'
    }

    It 'installs all runtime items to the destination and reports success' {
        $dest = Join-Path $TestDrive 'RealModule'
        $sc = Join-Path $TestDrive 'RealShortcuts'
        try {
            $out = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            $text = ($out | Out-String)

            foreach ($item in $script:RuntimeItems) {
                Test-Path -LiteralPath (Join-Path $dest $item) | Should -BeTrue `
                    -Because "the installer must copy $item"
            }
            $text | Should -Match 'Installed PSDiagKit'
            $text | Should -Match 'Next steps'
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'bundles the scheduled-task scripts under tools byte-identically' {
        $dest = Join-Path $TestDrive 'BundledModule'
        $sc = Join-Path $TestDrive 'BundledShortcuts'
        try {
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            foreach ($ts in $script:BundledTaskScripts) {
                $rel = Join-Path $script:BundledTaskDir $ts
                $installed = Join-Path $dest $rel
                Test-Path -LiteralPath $installed | Should -BeTrue `
                    -Because "the installer must bundle $rel"
                $srcHash = (Get-FileHash -LiteralPath (Join-Path $script:ToolsDir $ts) `
                    -Algorithm SHA256).Hash
                $dstHash = (Get-FileHash -LiteralPath $installed -Algorithm SHA256).Hash
                $dstHash | Should -Be $srcHash `
                    -Because "the bundled $ts must be byte-identical to the source"
            }
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'creates the Start Menu shortcut in the override directory' {
        $dest = Join-Path $TestDrive 'LnkModule'
        $sc = Join-Path $TestDrive 'LnkShortcuts'
        try {
            $out = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            ($out | Out-String) | Should -Match 'Start Menu shortcut created'
            $lnk = Join-Path $sc 'PSDiagKit GUI.lnk'
            Test-Path -LiteralPath $lnk | Should -BeTrue `
                -Because 'the installer must create the per-user Start Menu shortcut'
            $scObj = Read-PSDKLnk -Path $lnk
            $scObj.TargetPath | Should -Match 'powershell\.exe$'
            $scObj.Arguments | Should -Be '-NoProfile -Command "Import-Module PSDiagKit; Show-PSDKGui"'
            $scObj.Description | Should -Not -BeNullOrEmpty
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'shortcut creation is idempotent across re-runs' {
        $dest = Join-Path $TestDrive 'IdemModule'
        $sc = Join-Path $TestDrive 'IdemShortcuts'
        try {
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            $lnk = Join-Path $sc 'PSDiagKit GUI.lnk'
            Test-Path -LiteralPath $lnk | Should -BeTrue
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            Test-Path -LiteralPath $lnk | Should -BeTrue `
                -Because 'a re-run must not fail or lose the shortcut'
            $scObj = Read-PSDKLnk -Path $lnk
            $scObj.Arguments | Should -Be '-NoProfile -Command "Import-Module PSDiagKit; Show-PSDKGui"'
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'clean replace removes a stale bundled task script' {
        $dest = Join-Path $TestDrive 'StaleTaskModule'
        $sc = Join-Path $TestDrive 'StaleTaskShortcuts'
        try {
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            $stale = Join-Path $dest (Join-Path $script:BundledTaskDir 'PSDK-StaleTask.ps1')
            Set-Content -LiteralPath $stale -Value '# stale' -Encoding ASCII
            Test-Path -LiteralPath $stale | Should -BeTrue
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            Test-Path -LiteralPath $stale | Should -BeFalse `
                -Because 'a clean replace must not leave stale bundled scripts behind'
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 're-running removes files that no longer exist in the source (clean replace)' {
        $dest = Join-Path $TestDrive 'RefreshModule'
        $sc = Join-Path $TestDrive 'RefreshShortcuts'
        try {
            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            # Simulate a file that existed in a previously installed copy but
            # was removed or renamed upstream: a plain Copy-Item -Force would
            # leave it behind and the loader would keep dot-sourcing it.
            $stale = Join-Path $dest 'src\PSDK-StaleFile.ps1'
            Set-Content -LiteralPath $stale -Value '# stale' -Encoding ASCII
            Test-Path -LiteralPath $stale | Should -BeTrue

            $null = & $script:InstallScript -Destination $dest -ShortcutDirectory $sc
            Test-Path -LiteralPath $stale | Should -BeFalse `
                -Because 'a clean replace must not leave stale runtime files behind'
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'replaces a junction at a runtime item path without touching the link target' {
        # Windows PowerShell 5.1 Remove-Item -Recurse -Force can follow a
        # junction and delete the target's contents. Plant a junction named
        # src in the destination and prove the target survives.
        $dest = Join-Path $TestDrive 'JunctionModule'
        $linkTarget = Join-Path $TestDrive 'JunctionTarget'
        New-Item -ItemType Directory -Path $linkTarget -Force | Out-Null
        $marker = Join-Path $linkTarget 'PSDK-JunctionMarker.txt'
        Set-Content -LiteralPath $marker -Value 'keep me' -Encoding ASCII
        $link = Join-Path $dest 'src'
        New-Item -ItemType Junction -Path $link -Value $linkTarget | Out-Null
        try {
            $null = & $script:InstallScript -Destination $dest `
                -ShortcutDirectory (Join-Path $TestDrive 'JunctionShortcuts')
            Test-Path -LiteralPath $marker | Should -BeTrue `
                -Because 'the junction target contents must survive the clean replace'
            # The junction must now be a real copied folder, not the link.
            (Get-Item -LiteralPath $link -Force).Attributes `
                -band [System.IO.FileAttributes]::ReparsePoint | Should -Be 0
            Test-Path -LiteralPath (Join-Path $link 'Engine.ps1') | Should -BeTrue
        }
        finally {
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a -Destination inside the repository' {
        $probe = Join-Path $script:RepoRoot 'installed-copy'
        try {
            # Every invocation carries both seams: if the destination guard
            # ever regresses, the shortcut still lands in $TestDrive instead
            # of writing a real .lnk.
            { & $script:InstallScript -Destination $probe `
                -ShortcutDirectory (Join-Path $TestDrive 'RepoShortcuts') } |
                Should -Throw '*must not be the repository*'
            Test-Path -LiteralPath $probe | Should -BeFalse
        }
        finally {
            # If the guard ever regresses and creates the folder, keep the
            # failure self-cleaning instead of polluting the repo.
            Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a -Destination with wildcard characters' {
        { & $script:InstallScript -Destination (Join-Path $TestDrive 'Mod*ule') `
            -ShortcutDirectory (Join-Path $TestDrive 'WildShortcuts') } |
            Should -Throw '*wildcard*'
    }

    It 'refuses a drive-root -Destination' {
        { & $script:InstallScript -Destination "$([System.IO.Path]::GetPathRoot($env:SystemDrive))" `
            -ShortcutDirectory (Join-Path $TestDrive 'RootShortcuts') } |
            Should -Throw '*drive root*'
    }

    It 'the installed copy loads from the destination path' {
        $dest = Join-Path $TestDrive 'LoadModule'
        $null = & $script:InstallScript -Destination $dest `
            -ShortcutDirectory (Join-Path $TestDrive 'LoadShortcuts')
        try {
            $manifest = Join-Path $dest 'PSDiagKit.psd1'
            Import-Module -Name $manifest -Force -ErrorAction Stop
            # ModuleBase, not Path: Path points at the .psm1 file.
            $loaded = Get-Module -Name 'PSDiagKit' | Where-Object { $_.ModuleBase -eq $dest }
            $loaded | Should -Not -BeNullOrEmpty -Because 'the installed copy must load'
            (Get-Command -Name 'Invoke-PSDKCheck' -Module 'PSDiagKit' -ErrorAction SilentlyContinue) |
                Should -Not -BeNullOrEmpty
        }
        finally {
            # Do not leak the module into later test files.
            Remove-Module -Name 'PSDiagKit' -Force -ErrorAction SilentlyContinue
        }
    }
}