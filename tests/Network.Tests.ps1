# Pester tests for the built-in Network check.
# The .NET Ping call is isolated behind Test-PSDKPingTarget so no real ICMP
# traffic ever leaves the machine; mocks use -ModuleName PSDiagKit.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit check: Network' {
    BeforeAll {
        Mock Test-PSDKPingTarget -ModuleName PSDiagKit {
            param($Target, $TimeoutMs)
            $script:SeenTimeouts += $TimeoutMs
            $entry = $script:MockPing[$Target]
            if ($null -eq $entry) {
                return [pscustomobject]@{ Target = $Target; Success = $true; RoundtripMs = 1; Detail = '' }
            }
            return [pscustomobject]@{
                Target = $Target; Success = $entry; RoundtripMs = $null; Detail = 'TimingOut'
            }
        }
        Mock Resolve-DnsName -ModuleName PSDiagKit {
            param($Name)
            if ($script:MockDnsFail.Contains($Name)) {
                throw [System.Exception]::new("DNS name '$Name' does not exist.")
            }
            return [pscustomobject]@{ Name = $Name; Type = 'A' }
        }
    }
    BeforeEach {
        $script:MockPing = @{}
        $script:MockDnsFail = @()
        $script:SeenTimeouts = @()
    }

    It 'passes with a dormant summary when nothing is configured' {
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'nothing to probe'
    }

    It 'filters out empty and whitespace targets' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('', '   ')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'nothing to probe'
    }

    It 'passes when all ping targets reply' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('gw.example.com', 'dns.example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match '2 probe'
        @($r.Details.PingTargets).Count | Should -Be 2
    }

    It 'fails when every probe fails' {
        $script:MockPing['down1.example.com'] = $false
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('down1.example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'down1.example.com'
    }

    It 'warns when only some probes fail' {
        $script:MockPing['up.example.com'] = $true
        $script:MockPing['down.example.com'] = $false
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('up.example.com', 'down.example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'down.example.com'
    }

    It 'counts DNS failures as probe failures' {
        $script:MockDnsFail = @('bad.example.com')
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.DnsNames = @('bad.example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'bad.example.com'
    }

    It 'warns on DNS failure while pings still succeed' {
        $script:MockDnsFail = @('bad.example.com')
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('gw.example.com')
        $cfg.Checks.Network.DnsNames = @('ok.example.com', 'bad.example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Warn'
    }

    It 'passes the configured ping timeout to every probe' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTimeoutMs = 750
        $cfg.Checks.Network.PingTargets = @('a.example.com', 'b.example.com')
        $null = Test-PSDKNetwork -Config $cfg
        $script:SeenTimeouts | Should -Be @(750, 750)
    }

    It 'notes skipped DNS probes when the cmdlet is unavailable' {
        Mock Get-Command -ModuleName PSDiagKit {
            param($Name)
            if ($Name -eq 'Resolve-DnsName') { return $null }
            return $null
        }
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.Network.PingTargets = @('gw.example.com')
        $cfg.Checks.Network.DnsNames = @('example.com')
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'DNS probes skipped'
    }

    It 'survives a config with a missing Network section' {
        $cfg = [pscustomobject]@{ Checks = [pscustomobject]@{} }
        { Test-PSDKNetwork -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKNetwork -Config $cfg
        $r.Status | Should -Be 'Pass'
    }
}
