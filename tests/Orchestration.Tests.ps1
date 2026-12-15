# Pester tests for the Invoke-PSDKCheck orchestration pipeline (M6).
# Mocks use -ModuleName PSDiagKit (required under Pester 6 for module-internal calls).
# All runs are hermetic: a trivial custom check stands in for real system probes.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'Invoke-PSDKCheck orchestration' {
    BeforeAll {
        function script:New-HermeticConfig {
            param([string]$Dir)
            if (-not (Test-Path -LiteralPath $Dir)) {
                New-Item -ItemType Directory -Path $Dir | Out-Null
            }
            Set-Content -LiteralPath (Join-Path $Dir 'Trivial.ps1') -Encoding ASCII -Value @'
New-PSDKCheckResult -Name 'Trivial' -Status 'Pass' -Message 'ok'
'@
            $cfg = Get-PSDKDefaultConfig
            $cfg.ChecksPath = $Dir
            foreach ($prop in @($cfg.Checks.PSObject.Properties)) { $cfg.Checks.($prop.Name).Enabled = $false }
            return $cfg
        }

        # Side-effect seams. Mock bodies stay empty: the tests assert the
        # pipeline wiring, not the log/report/alert implementations.
        Mock Write-PSDKLog -ModuleName PSDiagKit { 'mock-log' }
        Mock Update-PSDKLogRetention -ModuleName PSDiagKit { }
        Mock Export-PSDKReport -ModuleName PSDiagKit { @('mock-report') }
        Mock Send-PSDKAlert -ModuleName PSDiagKit { @() }
    }

    It 'logs every run and prunes retention' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch1')
        $results = Invoke-PSDKCheck -Config $cfg
        @($results).Count | Should -Be 1
        Should -Invoke Write-PSDKLog -ModuleName PSDiagKit -Times 1 -Exactly
        Should -Invoke Update-PSDKLogRetention -ModuleName PSDiagKit -Times 1 -Exactly
    }

    It 'does not export a report by default' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch2')
        $null = Invoke-PSDKCheck -Config $cfg
        Should -Not -Invoke Export-PSDKReport -ModuleName PSDiagKit
    }

    It 'exports one report with -Report using the default format' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch3')
        $null = Invoke-PSDKCheck -Config $cfg -Report
        Should -Invoke Export-PSDKReport -ModuleName PSDiagKit -Times 1 -Exactly -ParameterFilter { $Format -eq 'Html' }
    }

    It 'honours Reports.Enabled and Reports.Format from config' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch4')
        $cfg.Reports.Enabled = $true
        $cfg.Reports.Format = 'Both'
        $null = Invoke-PSDKCheck -Config $cfg
        Should -Invoke Export-PSDKReport -ModuleName PSDiagKit -Times 1 -Exactly -ParameterFilter { $Format -eq 'Both' }
    }

    It 'falls back to Html and warns on an unknown Reports.Format' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch5')
        $cfg.Reports.Enabled = $true
        $cfg.Reports.Format = 'PDF'
        $warnings = $null
        $null = Invoke-PSDKCheck -Config $cfg -WarningVariable warnings
        ($warnings | ForEach-Object { $_.ToString() }) -join ' ' | Should -Match "unknown Reports.Format 'PDF'"
        Should -Invoke Export-PSDKReport -ModuleName PSDiagKit -Times 1 -Exactly -ParameterFilter { $Format -eq 'Html' }
    }

    It 'delegates the alert step with -ForceAlert and -AlertTitle' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch6')
        $null = Invoke-PSDKCheck -Config $cfg -ForceAlert -AlertTitle 'nightly'
        Should -Invoke Send-PSDKAlert -ModuleName PSDiagKit -Times 1 -Exactly -ParameterFilter { $Title -eq 'nightly' -and $Force.IsPresent }
    }

    It 'delegates the alert step without -ForceAlert by default' {
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch7')
        $null = Invoke-PSDKCheck -Config $cfg
        Should -Invoke Send-PSDKAlert -ModuleName PSDiagKit -Times 1 -Exactly -ParameterFilter { -not $Force.IsPresent }
    }

    It 'a broken report path warns but the alert still runs' {
        Mock Export-PSDKReport -ModuleName PSDiagKit { throw 'simulated report failure' }
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch7b')
        $warnings = $null
        $results = Invoke-PSDKCheck -Config $cfg -Report -WarningVariable warnings
        ($warnings | ForEach-Object { $_.ToString() }) -join ' ' | Should -Match 'report export failed'
        @($results).Count | Should -Be 1
        Should -Invoke Send-PSDKAlert -ModuleName PSDiagKit -Times 1 -Exactly
    }

    It 'a broken log path warns but report and alert still run' {
        Mock Write-PSDKLog -ModuleName PSDiagKit { throw 'simulated log failure' }
        $cfg = New-HermeticConfig -Dir (Join-Path $TestDrive 'orch7c')
        $warnings = $null
        $results = Invoke-PSDKCheck -Config $cfg -Report -WarningVariable warnings
        ($warnings | ForEach-Object { $_.ToString() }) -join ' ' | Should -Match 'logging failed'
        @($results).Count | Should -Be 1
        Should -Invoke Export-PSDKReport -ModuleName PSDiagKit -Times 1 -Exactly
        Should -Invoke Send-PSDKAlert -ModuleName PSDiagKit -Times 1 -Exactly
    }

    It 'does nothing but warn when no checks are enabled' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = Join-Path $TestDrive 'orch8'
        foreach ($prop in @($cfg.Checks.PSObject.Properties)) { $cfg.Checks.($prop.Name).Enabled = $false }
        $warnings = $null
        $results = Invoke-PSDKCheck -Config $cfg -WarningVariable warnings
        $warnings | Should -Not -BeNullOrEmpty
        $results | Should -BeNullOrEmpty
        Should -Not -Invoke Write-PSDKLog -ModuleName PSDiagKit
    }
}

Describe 'Invoke-PSDKCheck end-to-end (real log and report files)' {
    BeforeEach {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = Join-Path $TestDrive 'e2e-localappdata'
    }
    AfterEach {
        $env:LOCALAPPDATA = $script:SavedLocalAppData
    }

    It 'writes the daily log and the report when enabled' {
        $dir = Join-Path $TestDrive 'checks'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'Trivial.ps1') -Encoding ASCII -Value "New-PSDKCheckResult -Name 'Trivial' -Status 'Warn' -Message 'careful'"
        $cfg = Get-PSDKDefaultConfig
        $cfg.ChecksPath = $dir
        foreach ($prop in @($cfg.Checks.PSObject.Properties)) { $cfg.Checks.($prop.Name).Enabled = $false }
        $cfg.Reports.Enabled = $true
        $cfg.Reports.Format = 'Both'

        $results = Invoke-PSDKCheck -Config $cfg
        @($results).Count | Should -Be 1

        $day = [datetime]::UtcNow.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
        $logFile = Join-Path $env:LOCALAPPDATA "PSDiagKit\logs\psdk-$day.jsonl"
        Test-Path -LiteralPath $logFile | Should -BeTrue
        (Get-Content -LiteralPath $logFile -Raw) | Should -Match 'Trivial'

        $reportFiles = @(Get-ChildItem -LiteralPath (Join-Path $env:LOCALAPPDATA 'PSDiagKit\reports') -File)
        @($reportFiles | Where-Object { $_.Name -like 'psdk-report-*.html' }).Count | Should -Be 1
        @($reportFiles | Where-Object { $_.Name -like 'psdk-report-*-markdown.md' }).Count | Should -Be 1
    }
}
