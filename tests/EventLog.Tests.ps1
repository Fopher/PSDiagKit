# Pester tests for the built-in EventLog check.
# The zero-match throw of Get-WinEvent on PS 5.1 is simulated explicitly.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit check: EventLog' {
    BeforeAll {
        Mock Get-WinEvent -ModuleName PSDiagKit {
            param($FilterHashtable)
            # -FilterHashtable is typed [Hashtable[]]: a single hashtable
            # reaches the mock body wrapped in a one-element array, and
            # hashtable lookup with a $null key throws on PowerShell 7.
            # Unwrap before reading keys.
            $fh = $FilterHashtable
            if ($fh -is [array]) { $fh = @($fh)[0] }
            $log = ''
            if ($fh -is [System.Collections.Hashtable]) { $log = [string]$fh['LogName'] }
            $script:SeenFilters += $fh
            if (-not $log) { return @() }
            $entry = $script:MockLogData[$log]
            if ($null -eq $entry) { return @() }
            if ($entry -is [string]) {
                # Simulated query failure (zero-match message or access denied).
                throw [System.InvalidOperationException]::new($entry)
            }
            return @($entry)
        }
        function script:New-FakeEvent {
            param([int]$Id = 100, [int]$Level = 2, [string]$Provider = 'TestProvider')
            return [pscustomobject]@{
                TimeCreated  = (Get-Date)
                Id           = $Id
                Level        = $Level
                ProviderName = $Provider
                Message      = "Simulated event $Id with a long-ish message."
            }
        }
    }
    BeforeEach {
        $script:MockLogData = @{}
        $script:SeenFilters = @()
    }

    It 'passes with a summary when no logs are configured' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.EventLog.Logs = @()
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'No logs configured'
    }

    It 'passes when logs are quiet' {
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match '0 error / 0 critical'
    }

    It 'fails on any error event with the default MaxErrors of 0' {
        $script:MockLogData['System'] = @(
            (New-FakeEvent -Id 7 -Level 2),
            (New-FakeEvent -Id 8 -Level 2)
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match '2 error'
    }

    It 'warns when error count is within the MaxErrors tolerance' {
        $script:MockLogData['System'] = @(
            (New-FakeEvent -Id 1), (New-FakeEvent -Id 2), (New-FakeEvent -Id 3)
        )
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.EventLog.MaxErrors = 5
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Warn'
    }

    It 'fails on a critical event regardless of MaxErrors' {
        $script:MockLogData['Application'] = @(New-FakeEvent -Id 99 -Level 1)
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.EventLog.Logs = @('Application')
        $cfg.Checks.EventLog.MaxErrors = 100
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match '1 critical'
    }

    It 'treats the PS 5.1 zero-match throw as a quiet log' {
        $script:MockLogData['System'] = 'No events were found matching the specified criteria.'
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Pass'
    }

    It 'warns with a note when one log is unreadable but another is clean' {
        $script:MockLogData['System'] = 'Access is denied.'
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'Unreadable'
        $r.Message | Should -Match 'System'
    }

    It 'skips when every configured log is unreadable' {
        $script:MockLogData['System'] = 'Access is denied.'
        $script:MockLogData['Application'] = 'The data is invalid.'
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'could be read'
    }

    It 'filters out events listed in IgnoreEventIds' {
        $script:MockLogData['System'] = @(
            (New-FakeEvent -Id 1),
            (New-FakeEvent -Id 4657 -Level 2)
        )
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.EventLog.IgnoreEventIds = @(4657)
        # Tolerance of 1 keeps the single surviving Error at Warn; a broken
        # filter would leave two Errors and Fail instead.
        $cfg.Checks.EventLog.MaxErrors = 1
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Details.ErrorCount | Should -Be 1
    }

    It 'caps sample messages at five per log and truncates long text' {
        $events = @()
        for ($i = 1; $i -le 8; $i++) {
            $e = New-FakeEvent -Id $i
            $e.Message = ('x' * 300)
            $events += $e
        }
        $script:MockLogData['System'] = $events
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKEventLog -Config $cfg
        @($r.Details.Logs[0].Samples).Count | Should -Be 5
        $r.Details.Logs[0].Samples[0].Message.Length | Should -BeLessOrEqual 141
    }

    It 'applies the configured window to the query' {
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.EventLog.WindowHours = 48
        $null = Test-PSDKEventLog -Config $cfg
        $script:SeenFilters.Count | Should -Be 2
        foreach ($f in $script:SeenFilters) {
            $delta = (Get-Date) - $f['StartTime']
            $delta.TotalHours | Should -BeGreaterThan 47
            $delta.TotalHours | Should -BeLessThan 49
        }
    }

    It 'survives a config with a missing EventLog section' {
        $cfg = [pscustomobject]@{ Checks = [pscustomobject]@{} }
        { Test-PSDKEventLog -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKEventLog -Config $cfg
        $r.Status | Should -Be 'Pass'
    }
}
