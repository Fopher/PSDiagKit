# Pester tests for the custom check loader (M5).
# All tests are hermetic: custom scripts live under $TestDrive, never in the
# real %LOCALAPPDATA% defaults.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit custom checks: Find-PSDKCustomCheck' {
    It 'returns nothing when the directory does not exist' {
        $found = @(Find-PSDKCustomCheck -ChecksPath (Join-Path $TestDrive 'missing'))
        $found.Count | Should -Be 0
    }

    It 'finds only ps1 files, sorted by name' {
        $dir = Join-Path $TestDrive 'find1'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'zeta.ps1') -Value '# z' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $dir 'alpha.ps1') -Value '# a' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $dir 'notes.txt') -Value 'ignore me' -Encoding ASCII
        $found = @(Find-PSDKCustomCheck -ChecksPath $dir)
        $found.Count | Should -Be 2
        [System.IO.Path]::GetFileNameWithoutExtension($found[0]) | Should -Be 'alpha'
        [System.IO.Path]::GetFileNameWithoutExtension($found[1]) | Should -Be 'zeta'
    }

    It 'prefers the explicit path over the config value' {
        $dirA = Join-Path $TestDrive 'prefA'
        $dirB = Join-Path $TestDrive 'prefB'
        New-Item -ItemType Directory -Path $dirA | Out-Null
        New-Item -ItemType Directory -Path $dirB | Out-Null
        Set-Content -LiteralPath (Join-Path $dirA 'fromA.ps1') -Value '# a' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $dirB 'fromB.ps1') -Value '# b' -Encoding ASCII
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dirB
        $found = @(Find-PSDKCustomCheck -ChecksPath $dirA -Config $cfg)
        $found.Count | Should -Be 1
        $found[0] | Should -Match 'fromA'
    }

    It 'falls back to the config ChecksPath when no explicit path is given' {
        $dir = Join-Path $TestDrive 'findcfg'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'fromcfg.ps1') -Value '# c' -Encoding ASCII
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dir
        $found = @(Find-PSDKCustomCheck -Config $cfg)
        $found.Count | Should -Be 1
        $found[0] | Should -Match 'fromcfg'
    }
}

Describe 'PSDiagKit custom checks: Invoke-PSDKCustomCheck' {
    BeforeAll {
        function script:Set-CustomScript {
            param([string]$Dir, [string]$Name, [string]$Body)
            if (-not (Test-Path -LiteralPath $Dir)) {
                New-Item -ItemType Directory -Path $Dir | Out-Null
            }
            $p = Join-Path $Dir $Name
            Set-Content -LiteralPath $p -Value $Body -Encoding ASCII
            return $p
        }
    }

    It 'passes a valid result through unchanged' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke1') -Name 'Good.ps1' -Body @'
New-PSDKCheckResult -Name 'Good' -Status 'Pass' -Message 'all good'
'@
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Pass'
        $r.Name | Should -Be 'Good'
        $r.Message | Should -Be 'all good'
    }

    It 'fills the name from the file name when the result omits it' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke2') -Name 'NoName.ps1' -Body @'
[pscustomobject]@{ Status = 'Warn'; Message = 'no name set' }
'@
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Warn'
        $r.Name | Should -Be 'NoName'
    }

    It 'passes the merged config to the script' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke3') -Name 'Cfg.ps1' -Body @'
New-PSDKCheckResult -Name 'Cfg' -Status 'Pass' -Message "reports=$($Config.Reports.Path)"
'@
        $cfg = Get-PSDKDefaultConfig
        $cfg.Reports.Path = 'R:\reports'
        $r = Invoke-PSDKCustomCheck -Path $p -Config $cfg
        $r.Message | Should -Be 'reports=R:\reports'
    }

    It 'does not leak variables defined by the script' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke4') -Name 'Leak.ps1' -Body @'
$PSDKLeakProbe = 'inner'
New-PSDKCheckResult -Name 'Leak' -Status 'Pass'
'@
        $null = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        Get-Variable -Name 'PSDKLeakProbe' -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It 'skips with a warning when the script throws' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke5') -Name 'Boom.ps1' -Body "throw 'simulated custom check failure'"
        $warnings = $null
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig) -WarningVariable warnings
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'simulated custom check failure'
        $warnings | Should -Not -BeNullOrEmpty
    }

    It 'skips when the script produces no output' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke6') -Name 'Quiet.ps1' -Body '$x = 1'
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'no result'
    }

    It 'skips when the script produces multiple outputs' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke7') -Name 'Two.ps1' -Body @'
New-PSDKCheckResult -Name 'A' -Status 'Pass'
New-PSDKCheckResult -Name 'B' -Status 'Pass'
'@
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'exactly one'
    }

    It 'skips when the result carries an unknown status' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke8') -Name 'Odd.ps1' -Body @'
[pscustomobject]@{ Name = 'Odd'; Status = 'Exploded'; Message = '' }
'@
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'unknown status'
    }

    It 'skips when the result is not a result object' {
        $p = Set-CustomScript -Dir (Join-Path $TestDrive 'invoke9') -Name 'String.ps1' -Body "'just a string'"
        $r = Invoke-PSDKCustomCheck -Path $p -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'must return a check result'
    }

    It 'skips with a warning when the file does not exist' {
        $missing = Join-Path (Join-Path $TestDrive 'invoke10') 'Gone.ps1'
        $warnings = $null
        $r = Invoke-PSDKCustomCheck -Path $missing -Config (Get-PSDKDefaultConfig) -WarningVariable warnings
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'does not exist'
        $warnings | Should -Not -BeNullOrEmpty
    }
}

Describe 'PSDiagKit custom checks: engine integration' {
    BeforeAll {
        function script:Set-CustomScript {
            param([string]$Dir, [string]$Name, [string]$Body)
            if (-not (Test-Path -LiteralPath $Dir)) {
                New-Item -ItemType Directory -Path $Dir | Out-Null
            }
            $p = Join-Path $Dir $Name
            Set-Content -LiteralPath $p -Value $Body -Encoding ASCII
            return $p
        }
    }

    It 'includes discovered custom checks alongside built-ins' {
        $dir = Join-Path $TestDrive 'integ1'
        $null = Set-CustomScript -Dir $dir -Name 'Alpha.ps1' -Body "New-PSDKCheckResult -Name 'Alpha' -Status 'Pass'"
        $null = Set-CustomScript -Dir $dir -Name 'Beta.ps1' -Body "New-PSDKCheckResult -Name 'Beta' -Status 'Warn' -Message 'careful'"
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dir
        $def = Get-PSDKCheckDefinition -Config $cfg
        $def.ContainsKey('Alpha') | Should -BeTrue
        $def.ContainsKey('Beta') | Should -BeTrue
        # 5 built-ins plus the two custom scripts.
        $def.Count | Should -Be 7
    }

    It 'lets a built-in name win a collision with a custom script' {
        $dir = Join-Path $TestDrive 'integ2'
        $null = Set-CustomScript -Dir $dir -Name 'Uptime.ps1' -Body "New-PSDKCheckResult -Name 'Uptime' -Status 'Fail' -Message 'should never run'"
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dir
        $warnings = $null
        $def = Get-PSDKCheckDefinition -Config $cfg -WarningVariable warnings
        ($warnings | ForEach-Object { $_.ToString() }) -join ' ' | Should -Match 'collides'
        $def.Count | Should -Be 5
    }

    It 'runs custom checks even when the config has no Checks section' {
        $dir = Join-Path $TestDrive 'integ3'
        $null = Set-CustomScript -Dir $dir -Name 'Only.ps1' -Body "New-PSDKCheckResult -Name 'Only' -Status 'Pass' -Message 'custom only'"
        $cfg = [pscustomobject]@{ ChecksPath = $dir }
        $def = Get-PSDKCheckDefinition -Config $cfg
        $def.Count | Should -Be 1
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $cfg
        @($results).Count | Should -Be 1
        $results[0].Status | Should -Be 'Pass'
        $results[0].Message | Should -Be 'custom only'
    }

    It 'keeps a run going when one custom script is broken' {
        $dir = Join-Path $TestDrive 'integ4'
        $null = Set-CustomScript -Dir $dir -Name 'Good.ps1' -Body "New-PSDKCheckResult -Name 'Good' -Status 'Pass'"
        $null = Set-CustomScript -Dir $dir -Name 'Broken.ps1' -Body "throw 'broken custom script'"
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dir
        # Disable every built-in so the run contains only the two custom scripts.
        foreach ($prop in @($cfg.Checks.PSObject.Properties)) { $cfg.Checks.($prop.Name).Enabled = $false }
        $def = Get-PSDKCheckDefinition -Config $cfg
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $cfg
        @($results).Count | Should -Be 2
        $broken = @($results | Where-Object { $_.Name -eq 'Broken' })
        $good = @($results | Where-Object { $_.Name -eq 'Good' })
        $broken[0].Status | Should -Be 'Skip'
        $broken[0].Message | Should -Match 'broken custom script'
        $good[0].Status | Should -Be 'Pass'
        # The runner stamps DurationMs on every result it accepts.
        $good[0].PSObject.Properties['DurationMs'] | Should -Not -BeNullOrEmpty
    }
}

Describe 'PSDiagKit custom checks: shipped example scripts' {
    BeforeAll {
        $script:ExamplesDir = Join-Path $script:ModulePath 'examples\checks'
    }

    It 'Check-MirrorHealth degrades to Skip when no disks are reported' {
        # Pester cannot mock Get-PhysicalDisk itself (its parameter
        # metadata produces an invalid type literal in the mock wrapper),
        # so shadow it with a global-scope stub instead: command
        # resolution from module scope falls through to global scope,
        # and a function beats a module cmdlet.
        Set-Item -Path 'function:global:Get-PhysicalDisk' -Value { return @() }
        try {
            $r = Invoke-PSDKCustomCheck -Path (Join-Path $script:ExamplesDir 'Check-MirrorHealth.ps1') -Config (Get-PSDKDefaultConfig)
            $r.Status | Should -Be 'Skip'
            $r.Message | Should -Match 'no devices'
        }
        finally {
            Remove-Item 'function:global:Get-PhysicalDisk'
        }
    }

    It 'Check-ShareReachable skips while the share path is unconfigured' {
        $r = Invoke-PSDKCustomCheck -Path (Join-Path $script:ExamplesDir 'Check-ShareReachable.ps1') -Config (Get-PSDKDefaultConfig)
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'not configured'
    }
}
