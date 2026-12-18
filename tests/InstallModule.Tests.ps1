# Pester tests for tools\Install-PSDKModule.ps1.
# Nothing here touches a real user module path: installs go to $TestDrive
# via the -Destination seam, and the script is additionally parse- and
# ASCII-checked at file scope.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:ToolsDir = Join-Path $script:RepoRoot 'tools'
    $script:InstallScript = Join-Path $script:ToolsDir 'Install-PSDKModule.ps1'
    $script:RuntimeItems = @('src', 'checks', 'PSDiagKit.psd1', 'PSDiagKit.psm1')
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
        $out = & $script:InstallScript -Destination $dest -WhatIf
        ($out | Out-String) | Should -Match 'Next steps'
        Test-Path -LiteralPath $dest | Should -BeFalse `
            -Because '-WhatIf must not create or copy anything'
    }

    It 'installs all runtime items to the destination and reports success' {
        $dest = Join-Path $TestDrive 'RealModule'
        try {
            $out = & $script:InstallScript -Destination $dest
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

    It 're-running removes files that no longer exist in the source (clean replace)' {
        $dest = Join-Path $TestDrive 'RefreshModule'
        try {
            $null = & $script:InstallScript -Destination $dest
            # Simulate a file that existed in a previously installed copy but
            # was removed or renamed upstream: a plain Copy-Item -Force would
            # leave it behind and the loader would keep dot-sourcing it.
            $stale = Join-Path $dest 'src\PSDK-StaleFile.ps1'
            Set-Content -LiteralPath $stale -Value '# stale' -Encoding ASCII
            Test-Path -LiteralPath $stale | Should -BeTrue

            $null = & $script:InstallScript -Destination $dest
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
            $null = & $script:InstallScript -Destination $dest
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
            { & $script:InstallScript -Destination $probe } |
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
        { & $script:InstallScript -Destination (Join-Path $TestDrive 'Mod*ule') } |
            Should -Throw '*wildcard*'
    }

    It 'refuses a drive-root -Destination' {
        { & $script:InstallScript -Destination "$([System.IO.Path]::GetPathRoot($env:SystemDrive))" } |
            Should -Throw '*drive root*'
    }

    It 'the installed copy loads from the destination path' {
        $dest = Join-Path $TestDrive 'LoadModule'
        $null = & $script:InstallScript -Destination $dest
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