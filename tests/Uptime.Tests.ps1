# Pester tests for the built-in Uptime check.
# Mocks use -ModuleName PSDiagKit (required under Pester 6 for module-internal calls).

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit check: Uptime' {
    BeforeAll {
        Mock Get-CimInstance -ModuleName PSDiagKit {
            param($ClassName)
            if ($ClassName -eq 'Win32_OperatingSystem') {
                return [pscustomobject]@{ LastBootUpTime = $script:MockLastBoot }
            }
            return $null
        }
        Mock Get-WinEvent -ModuleName PSDiagKit {
            param($FilterHashtable)
            if ($script:MockEventError) {
                throw [System.InvalidOperationException]::new($script:MockEventErrorMessage)
            }
            return @($script:MockEvents)
        }
    }
    BeforeEach {
        $script:MockLastBoot = (Get-Date).AddDays(-2).AddHours(-3)
        $script:MockEvents = @()
        $script:MockEventError = $false
        $script:MockEventErrorMessage = ''
    }

    It 'reports uptime and passes with no threshold or shutdown evidence' {
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'Up 2d 3h'
        $r.Details.UptimeDays | Should -BeGreaterThan 2
        $r.Details.LastBoot | Should -Not -BeNullOrEmpty
    }

    It 'warns when uptime exceeds MaxUptimeDays' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Uptime.MaxUptimeDays = 1
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'exceeds'
    }

    It 'ignores the threshold when MaxUptimeDays is 0' {
        $script:MockLastBoot = (Get-Date).AddDays(-100)
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'Up 100d'
    }

    It 'skips when the boot time cannot be read' {
        $script:MockLastBoot = $null
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'Could not read last boot time'
    }

    It 'fails on a Kernel-Power 41 event near boot' {
        $script:MockEvents = @(
            [pscustomobject]@{
                TimeCreated = (Get-Date).AddMinutes(-5)
                ProviderName = 'Microsoft-Windows-Kernel-Power'
                Id = 41
                Message = 'The system has rebooted without cleanly shutting down.'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'unexpected shutdown'
        @($r.Details.UnexpectedShutdownEvents).Count | Should -Be 1
    }

    It 'fails on an EventLog 6008 dirty-shutdown event' {
        $script:MockEvents = @(
            [pscustomobject]@{
                TimeCreated = (Get-Date).AddMinutes(-5)
                ProviderName = 'EventLog'
                Id = 6008
                Message = 'The previous system shutdown was unexpected.'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match '6008'
    }

    It 'treats a planned 1074 restart as information, not failure' {
        $script:MockEvents = @(
            [pscustomobject]@{
                TimeCreated = (Get-Date).AddMinutes(-5)
                ProviderName = 'EventLog'
                Id = 1074
                Message = 'The process C:\windows\system32\shutdown.exe has initiated the restart.'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
        @($r.Details.PlannedShutdownEvents).Count | Should -Be 1
    }

    It 'ignores shutdown-signature events from unrelated providers' {
        # Regression: 'continue' inside switch never reached the foreach, so
        # a wrong-provider 41/1001 used to be counted as an unexpected
        # shutdown and failed the check with a malformed message.
        $script:MockEvents = @(
            [pscustomobject]@{
                TimeCreated = (Get-Date).AddMinutes(-5)
                ProviderName = 'Some Other Provider'
                Id = 41
                Message = 'Unrelated event that happens to use id 41.'
            },
            [pscustomobject]@{
                TimeCreated = (Get-Date).AddMinutes(-5)
                ProviderName = 'Windows Error Reporting'
                Id = 1001
                Message = 'Unrelated event that happens to use id 1001.'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'Up'
    }

    It 'passes when the event query throws the zero-match error' {
        $script:MockEventError = $true
        $script:MockEventErrorMessage = 'No events were found matching the specified criteria.'
        $cfg = Get-PSDKDefaultConfig
        { Test-PSDKUptime -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
    }

    It 'does not query the event log when detection is disabled' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Uptime.DetectUnexpectedShutdown = $false
        $null = Test-PSDKUptime -Config $cfg
        Should -Invoke Get-WinEvent -ModuleName PSDiagKit -Times 0 -Exactly
    }

    It 'survives a config with a missing Uptime section' {
        $cfg = [pscustomobject]@{ Checks = [pscustomobject]@{} }
        { Test-PSDKUptime -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKUptime -Config $cfg
        $r.Status | Should -Be 'Pass'
    }
}
