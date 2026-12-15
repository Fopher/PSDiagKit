# Pester tests for the built-in Services check.
# Mocks use -ModuleName PSDiagKit (required under Pester 6 for module-internal calls).

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit check: Services' {
    BeforeAll {
        Mock Get-Service -ModuleName PSDiagKit {
            param($Name)
            $entry = $script:MockServices[$Name]
            if ($null -eq $entry) {
                throw [System.Exception]::new("Cannot find any service with name '$Name' on machine '.'.")
            }
            return [pscustomobject]@{
                Name      = $Name
                Status    = $entry.Status
                StartType = $entry.StartType
            }
        }
    }
    BeforeEach {
        $script:MockServices = @{}
    }

    It 'passes with a dormant summary when no services are configured' {
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'No services configured'
    }

    It 'passes when every service runs with the expected start type' {
        $script:MockServices['wuauserv'] = @{ Status = 'Running'; StartType = 'Manual' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'wuauserv'; StartType = 'Manual' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match '1 configured service'
    }

    It 'fails when a configured service is missing' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'nosuchservice'; StartType = 'Automatic' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'nosuchservice'
        @($r.Details.Problems).Count | Should -Be 1
    }

    It 'fails when a configured service is not running' {
        $script:MockServices['spooler'] = @{ Status = 'Stopped'; StartType = 'Automatic' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'spooler'; StartType = 'Automatic' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'spooler'
    }

    It 'warns on a start-type mismatch without failing' {
        $script:MockServices['wuauserv'] = @{ Status = 'Running'; StartType = 'Manual' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'wuauserv'; StartType = 'Automatic' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'wuauserv'
    }

    It 'accepts Automatic as a match for Automatic (Delayed Start)' {
        # Get-Service reports delayed auto-start as Automatic; the
        # ServiceStartMode enum has no distinct delayed value.
        $script:MockServices['wuauserv'] = @{ Status = 'Running'; StartType = 'Automatic' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'wuauserv'; StartType = 'Automatic (Delayed Start)' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Pass'
    }

    It 'warns when a delayed-start service regressed to Manual' {
        $script:MockServices['wuauserv'] = @{ Status = 'Running'; StartType = 'Manual' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'wuauserv'; StartType = 'Automatic (Delayed Start)' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'wuauserv'
    }

    It 'ignores entries without a name' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ StartType = 'Automatic' },
            [pscustomobject]@{ Name = ''; StartType = 'Automatic' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'No services configured'
    }

    It 'reports every problem in one result' {
        $script:MockServices['good'] = @{ Status = 'Running'; StartType = 'Manual' }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Services.Services = @(
            [pscustomobject]@{ Name = 'good'; StartType = 'Manual' },
            [pscustomobject]@{ Name = 'missing1' },
            [pscustomobject]@{ Name = 'missing2' }
        )
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Fail'
        @($r.Details.Problems).Count | Should -Be 2
    }

    It 'survives a config with a missing Services section' {
        $cfg = [pscustomobject]@{ Checks = [pscustomobject]@{} }
        { Test-PSDKServices -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKServices -Config $cfg
        $r.Status | Should -Be 'Pass'
    }
}
