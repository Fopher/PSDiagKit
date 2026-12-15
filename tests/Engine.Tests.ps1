# Pester tests for the PSDiagKit engine core.
# Compatible with Pester 5.x and 6.x syntax. Run under Windows PowerShell 5.1 and 7.x.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'Zero-config default path' {
    BeforeEach {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $TestDrive
    }
    AfterEach {
        $env:LOCALAPPDATA = $script:SavedLocalAppData
    }

    It 'Resolve-PSDKDefaultPath returns the PSDiagKit app root for an empty child' {
        { Resolve-PSDKDefaultPath -DefaultChild '' } | Should -Not -Throw
        $p = Resolve-PSDKDefaultPath -DefaultChild ''
        $p.TrimEnd('\') | Should -Be (Join-Path $TestDrive 'PSDiagKit')
    }

    It 'Resolve-PSDKDefaultPath nests children under the app root' {
        $p = Resolve-PSDKDefaultPath -DefaultChild 'logs'
        $p | Should -Be (Join-Path $TestDrive 'PSDiagKit\logs')
    }

    It 'falls back to USERPROFILE when LOCALAPPDATA is missing' {
        $script:SavedUserProfile = $env:USERPROFILE
        $env:USERPROFILE = $TestDrive
        $env:LOCALAPPDATA = ''
        try {
            $p = Resolve-PSDKDefaultPath -DefaultChild 'logs'
            $p | Should -Be (Join-Path $TestDrive 'PSDiagKit\logs')
        }
        finally {
            $env:LOCALAPPDATA = $script:SavedLocalAppData
            $env:USERPROFILE = $script:SavedUserProfile
        }
    }

    It 'Set-PSDKConfig with no arguments returns defaults without throwing' {
        { $script:ZeroCfg = Set-PSDKConfig } | Should -Not -Throw
        $script:ZeroCfg.Logs.RetentionDays | Should -Be 30
        $script:ZeroCfg.Checks.Uptime.Enabled | Should -BeTrue
    }

    It 'Set-PSDKConfig with no arguments reads config from the PSDiagKit subfolder' {
        $psdkDir = Join-Path $TestDrive 'PSDiagKit'
        New-Item -ItemType Directory -Path $psdkDir -Force | Out-Null
        @'
{ "Logs": { "RetentionDays": 7 } }
'@ | Set-Content -LiteralPath (Join-Path $psdkDir 'config.json') -Encoding ASCII
        $c = Set-PSDKConfig
        $c.Logs.RetentionDays | Should -Be 7
    }

    It 'Invoke-PSDKCheck with no arguments runs without throwing' {
        { $script:ZeroResults = Invoke-PSDKCheck } | Should -Not -Throw
        foreach ($r in @($script:ZeroResults)) {
            $r.Status | Should -BeIn @('Pass', 'Warn', 'Fail', 'Skip')
        }
    }
}

Describe 'New-PSDKCheckResult' {
    It 'creates a result with defaults' {
        $r = New-PSDKCheckResult -Name 'Demo' -Status 'Pass'
        $r.Name | Should -Be 'Demo'
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Be ''
        $r.Details | Should -BeNullOrEmpty
        $r.DurationMs | Should -Be 0
        $r.TimestampUtc | Should -Not -BeNullOrEmpty
    }

    It 'rejects an invalid status' {
        { New-PSDKCheckResult -Name 'Demo' -Status 'Exploded' } | Should -Throw
    }

    It 'accepts every valid status' {
        foreach ($s in @('Pass', 'Warn', 'Fail', 'Skip')) {
            { New-PSDKCheckResult -Name 'Demo' -Status $s } | Should -Not -Throw
        }
    }
}

Describe 'Get-PSDKDefaultConfig' {
    It 'has all expected sections' {
        $c = Get-PSDKDefaultConfig
        foreach ($section in @('ChecksPath', 'Logs', 'Reports', 'Checks', 'Notifiers')) {
            $c.PSObject.Properties[$section] | Should -Not -BeNullOrEmpty
        }
        foreach ($check in @('DiskHealth', 'Services', 'EventLog', 'Network', 'Uptime')) {
            $c.Checks.PSObject.Properties[$check] | Should -Not -BeNullOrEmpty
            $c.Checks.$check.Enabled | Should -BeTrue
        }
    }

    It 'round-trips through JSON without losing structure' {
        $c = Get-PSDKDefaultConfig
        $json = $c | ConvertTo-Json -Depth 10
        $back = $json | ConvertFrom-Json
        $back.Checks.EventLog.WindowHours | Should -Be 24
        $back.Logs.RetentionDays | Should -Be 30
    }
}

Describe 'Set-PSDKConfig' {
    It 'returns defaults when no config file exists' {
        $missing = Join-Path $TestDrive 'no-such-config.json'
        $c = Set-PSDKConfig -Path $missing
        $c.Logs.RetentionDays | Should -Be 30
    }

    It 'deep-merges user values over defaults' {
        $user = @'
{
  "Logs": { "RetentionDays": 7 },
  "Checks": { "EventLog": { "WindowHours": 48 } }
}
'@ | ConvertFrom-Json
        $c = Set-PSDKConfig -InputObject $user
        $c.Logs.RetentionDays | Should -Be 7
        $c.Checks.EventLog.WindowHours | Should -Be 48
        $c.Checks.EventLog.Logs.Count | Should -Be 2
        $c.Checks.Uptime.Enabled | Should -BeTrue
    }

    It 'replaces arrays entirely rather than merging' {
        $user = '{"Checks": {"EventLog": {"Logs": ["System"]}}}' | ConvertFrom-Json
        $c = Set-PSDKConfig -InputObject $user
        $c.Checks.EventLog.Logs | Should -Be @('System')
    }

    It 'warns on unknown top-level keys but keeps the value' {
        $user = '{"Notifers": [], "Logs": {"RetentionDays": 5}}' | ConvertFrom-Json
        $warnings = $null
        $c = Set-PSDKConfig -InputObject $user -WarningVariable warnings
        $warnings | Should -Not -BeNullOrEmpty
        ($warnings -join ' ') | Should -Match 'Notifers'
        $c.PSObject.Properties['Notifers'] | Should -Not -BeNullOrEmpty
        @($c.Notifers).Count | Should -Be 0
    }

    It 'throws on malformed JSON' {
        $bad = Join-Path $TestDrive 'bad.json'
        Set-Content -LiteralPath $bad -Value '{ not json' -Encoding ASCII
        { Set-PSDKConfig -Path $bad } | Should -Throw
    }

    It 'warns and uses defaults on an empty file' {
        $empty = Join-Path $TestDrive 'empty.json'
        Set-Content -LiteralPath $empty -Value '' -Encoding ASCII
        $warnings = $null
        $c = Set-PSDKConfig -Path $empty -WarningVariable warnings
        $warnings | Should -Not -BeNullOrEmpty
        $c.Logs.RetentionDays | Should -Be 30
    }

    It 'throws when input object is not a JSON object' {
        { Set-PSDKConfig -InputObject @(1, 2, 3) } | Should -Throw
    }
}

Describe 'Invoke-PSDKCheckRun' {
    BeforeAll {
        $script:Cfg = Get-PSDKDefaultConfig
    }

    It 'passes through well-formed results' {
        $def = @{
            Alpha = { param($Config) New-PSDKCheckResult -Name 'Alpha' -Status 'Pass' -Message 'ok' }
        }
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $script:Cfg
        $results.Count | Should -Be 1
        $results[0].Status | Should -Be 'Pass'
    }

    It 'isolates a throwing check and continues the run' {
        $def = @{
            Boom  = { param($Config) throw 'simulated failure' }
            Alpha = { param($Config) New-PSDKCheckResult -Name 'Alpha' -Status 'Pass' }
        }
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $script:Cfg
        $results.Count | Should -Be 2
        $boom = $results | Where-Object Name -eq 'Boom'
        $alpha = $results | Where-Object Name -eq 'Alpha'
        $boom.Status | Should -Be 'Fail'
        $boom.Message | Should -Match 'simulated failure'
        $alpha.Status | Should -Be 'Pass'
    }

    It 'marks a null return as Skip' {
        $def = @{ Quiet = { param($Config) $null } }
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $script:Cfg
        $results[0].Status | Should -Be 'Skip'
    }

    It 'marks an invalid return as Fail' {
        $def = @{ Junk = { param($Config) 'not a result' } }
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $script:Cfg
        $results[0].Status | Should -Be 'Fail'
    }

    It 'stamps duration and name on results missing them' {
        Start-Sleep -Milliseconds 5
        $def = @{
            Slow = {
                param($Config)
                Start-Sleep -Milliseconds 25
                New-PSDKCheckResult -Name 'Slow' -Status 'Pass'
            }
        }
        $results = Invoke-PSDKCheckRun -CheckDefinition $def -Config $script:Cfg
        $results[0].DurationMs | Should -BeGreaterThan 10
        $results[0].Name | Should -Be 'Slow'
    }

    It 'returns an empty array for an empty definition' {
        $results = Invoke-PSDKCheckRun -CheckDefinition @{} -Config $script:Cfg
        @($results).Count | Should -Be 0
    }
}

Describe 'Get-PSDKCheckDefinition and Invoke-PSDKCheck' {
    It 'excludes disabled checks' {
        $c = Get-PSDKDefaultConfig
        $c.ChecksPath = Join-Path $TestDrive 'no-custom-checks'
        $c.Checks.Uptime.Enabled = $false
        $def = Get-PSDKCheckDefinition -Config $c
        $def.ContainsKey('Uptime') | Should -BeFalse
        $def.ContainsKey('Network') | Should -BeTrue
    }

    It 'maps a missing check function to a Skip result' {
        $c = Get-PSDKDefaultConfig
        $c.ChecksPath = Join-Path $TestDrive 'no-custom-checks'
        # Use a config section with no matching function: built-in checks
        # (Test-PSDKUptime etc.) now ship with the module, so a fake section
        # name is needed to exercise the Missing: sentinel path.
        $c.Checks | Add-Member -NotePropertyName 'Bogus' -NotePropertyValue ([pscustomobject]@{ Enabled = $true })
        $def = Get-PSDKCheckDefinition -Config $c
        $def['Bogus'] | Should -Be 'Missing:Test-PSDKBogus'
        $results = Invoke-PSDKCheckRun -CheckDefinition @{ Bogus = $def['Bogus'] } -Config $c
        $results[0].Status | Should -Be 'Skip'
        $results[0].Message | Should -Match 'Test-PSDKBogus'
    }

    It 'warns and returns empty when no checks are enabled' {
        $c = Get-PSDKDefaultConfig
        $c.ChecksPath = Join-Path $TestDrive 'no-custom-checks'
        foreach ($p in $c.Checks.PSObject.Properties) { $c.Checks.($p.Name).Enabled = $false }
        $warnings = $null
        $results = Invoke-PSDKCheck -Config $c -WarningVariable warnings
        $warnings | Should -Not -BeNullOrEmpty
        @($results).Count | Should -Be 0
    }

    It 'accepts a config file path' {
        $cfgPath = Join-Path $TestDrive 'cfg.json'
        $cfgObj = [pscustomobject]@{
            ChecksPath = (Join-Path $TestDrive 'no-custom-checks')
            Checks     = [pscustomobject]@{ Uptime = [pscustomobject]@{ Enabled = $false } }
        }
        $cfgObj | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cfgPath -Encoding ASCII
        $results = Invoke-PSDKCheck -ConfigPath $cfgPath -WarningVariable warnings 3>$null
        @($results).Count | Should -BeGreaterThan 0
    }
}