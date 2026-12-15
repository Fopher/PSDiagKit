# Pester tests for PSDiagKit notifiers (ntfy + webhook). All HTTP is mocked.
# Compatible with Pester 5.x and 6.x syntax.

Describe 'PSDiagKit notifiers' {

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force

    # -ModuleName is required: the mocked call happens inside PSDiagKit module
    # code (Send-PSDKNtfy/Send-PSDKWebhook), and Pester 6 no longer injects
    # test-scope mocks into module session state automatically.
    Mock Invoke-RestMethod -ModuleName PSDiagKit {
        param($Uri, $Headers, $Body, $ContentType)
        $script:Calls += @{ Uri = $Uri; Headers = $Headers; Body = $Body; ContentType = $ContentType }
        if ($null -ne $script:ThrowNext) {
            $t = $script:ThrowNext
            $script:ThrowNext = $null
            throw $t
        }
        return @{ ok = $true }
    }

    function script:Get-PSDKTestConfig {
        param([object[]]$Notifiers = @())
        return [pscustomobject]@{ Notifiers = $Notifiers }
    }

    function script:Get-PSDKTestResultSample {
        return @(
            (New-PSDKCheckResult -Name 'Uptime' -Status 'Pass' -Message 'up 3 days'),
            (New-PSDKCheckResult -Name 'DiskHealth' -Status 'Fail' -Message 'SMART counters unavailable')
        )
    }
}

BeforeEach {
    $script:Calls = @()
    $script:ThrowNext = $null
}

Describe 'Send-PSDKAlert ntfy' {
    It 'posts to server/topic with priority, title, and bearer token from TokenFile' {
        $tokenFile = Join-Path $TestDrive 'ntfy.token'
        Set-Content -LiteralPath $tokenFile -Value "demoToken123`n" -Encoding ASCII
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{
                Type = 'ntfy'; Server = 'https://ntfy.example.com/'; Topic = 'alerts'
                TokenFile = $tokenFile; Priority = 5
            }
        )
        $out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg
        @($out).Count | Should -Be 1
        $out[0].Success | Should -BeTrue
        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Uri | Should -Be 'https://ntfy.example.com/alerts'
        $script:Calls[0].Headers['Priority'] | Should -Be '5'
        $script:Calls[0].Headers['Authorization'] | Should -Be 'Bearer demoToken123'
        $script:Calls[0].Headers['Title'] | Should -Match '1 fail / 0 warn'
    }

    It 'omits Authorization when no TokenFile is configured' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg | Out-Null
        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Headers.ContainsKey('Authorization') | Should -BeFalse
        $script:Calls[0].Headers['Priority'] | Should -Be '3'
    }

    It 'adds a Click header when configured' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{
                Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts'
                Click = 'https://example.com/status'
            }
        )
        Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg | Out-Null
        $script:Calls[0].Headers['Click'] | Should -Be 'https://example.com/status'
    }

    It 'sends UTF-8 body text listing non-Pass checks' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg | Out-Null
        $body = [System.Text.Encoding]::UTF8.GetString($script:Calls[0].Body)
        $body | Should -Match 'Fail - DiskHealth: SMART counters unavailable'
        $body | Should -Match 'Checks: 1 passed, 0 warnings, 1 failed, 0 skipped'
        $body | Should -Not -Match 'Pass - Uptime'
    }
}

Describe 'Send-PSDKAlert webhook' {
    It 'posts a deep JSON payload preserving nested Details' {
        $deep = New-PSDKCheckResult -Name 'Raid' -Status 'Fail' -Message 'mirror degraded'
        $deep.Details = @{ A = @{ B = @{ C = 'deep' } } }
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'webhook'; Url = 'https://hooks.example.com/abc' }
        )
        Send-PSDKAlert -Results @($deep) -Config $cfg | Out-Null
        $script:Calls.Count | Should -Be 1
        $script:Calls[0].ContentType | Should -Be 'application/json'
        $json = [System.Text.Encoding]::UTF8.GetString($script:Calls[0].Body) | ConvertFrom-Json
        $json.source | Should -Be 'PSDiagKit'
        $json.checks[0].Details.A.B.C | Should -Be 'deep'
    }

    It 'targets host only for URLs with secret path segments' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'webhook'; Url = 'https://hooks.example.com/abc123/tokenxyz' }
        )
        $out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg
        $out[0].Target | Should -Be 'hooks.example.com'
        ($out | ConvertTo-Json -Depth 3) | Should -Not -Match 'tokenxyz'
    }

    It 'sends Authorization when TokenFile is set' {
        $tokenFile = Join-Path $TestDrive 'hook.token'
        Set-Content -LiteralPath $tokenFile -Value 'whsec_abc' -Encoding ASCII
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'webhook'; Url = 'https://hooks.example.com/abc'; TokenFile = $tokenFile }
        )
        Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg | Out-Null
        $script:Calls[0].Headers['Authorization'] | Should -Be 'Bearer whsec_abc'
    }
}

Describe 'Send-PSDKAlert behavior' {
    It 'sends only when a Warn or Fail result exists' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        $results = @(New-PSDKCheckResult -Name 'A' -Status 'Pass' -Message 'ok')
        $out = Send-PSDKAlert -Results $results -Config $cfg
        @($out).Count | Should -Be 0
        $script:Calls.Count | Should -Be 0
    }

    It '-Force sends even when all results pass' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        $results = @(New-PSDKCheckResult -Name 'A' -Status 'Pass' -Message 'ok')
        Send-PSDKAlert -Results $results -Config $cfg -Force | Out-Null
        $script:Calls.Count | Should -Be 1
    }

    It 'HTTP 401 becomes a failed result instead of a throw' {
        # Mirror the real WebException shape: an exception carrying a Response
        # with a StatusCode. A bare pscustomobject would be wrapped by
        # PowerShell and lose the Response property.
        $ex = [System.InvalidOperationException]::new('The remote server returned an error: (401) Unauthorized.')
        $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 401 })
        $script:ThrowNext = $ex
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        { $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg } | Should -Not -Throw
        $script:Out[0].Success | Should -BeFalse
        $script:Out[0].StatusCode | Should -Be 401
        $script:Out[0].Error | Should -Match '401'
    }

    It 'connectivity failure yields null status and the next notifier still runs' {
        $script:ThrowNext = [System.InvalidOperationException]::new('Unable to connect to the remote server')
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' },
            [pscustomobject]@{ Type = 'webhook'; Url = 'https://hooks.example.com/abc' }
        )
        { $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg } | Should -Not -Throw
        $script:Calls.Count | Should -Be 2
        $script:Out[0].Success | Should -BeFalse
        $script:Out[0].StatusCode | Should -BeNullOrEmpty
        $script:Out[0].Error | Should -Match 'Unable to connect'
        $script:Out[1].Success | Should -BeTrue
    }

    It 'a missing token file fails only that notifier' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{
                Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts'
                TokenFile = (Join-Path $TestDrive 'no-such-token.txt')
            },
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts2' }
        )
        { $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg } | Should -Not -Throw
        $script:Out[0].Success | Should -BeFalse
        $script:Out[0].Error | Should -Match 'Token file not found'
        $script:Out[1].Success | Should -BeTrue
        $script:Calls.Count | Should -Be 1
    }

    It 'masks token values in error text' {
        $ex = [System.InvalidOperationException]::new('Bad request for url https://example.com/hook?token=sup3rs3cret&access_token=comp0und&key=abc')
        $ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 400 })
        $script:ThrowNext = $ex
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'webhook'; Url = 'https://example.com/hook' }
        )
        $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg -WarningAction SilentlyContinue
        $script:Out[0].Error | Should -Not -Match 'sup3rs3cret'
        $script:Out[0].Error | Should -Not -Match 'comp0und'
        $script:Out[0].Error | Should -Match 'token=\*\*\*'
    }

    It 'unknown notifier types produce a failed result and a warning' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'pagerduty'; RoutingKey = 'x' }
        )
        $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg -WarningVariable warns -WarningAction SilentlyContinue
        $script:Out[0].Success | Should -BeFalse
        $script:Out[0].Error | Should -Be 'Unknown notifier type.'
        ($warns -join ' ') | Should -Match 'pagerduty'
        $script:Calls.Count | Should -Be 0
    }

    It 'disabled and non-object entries are skipped' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            'oops-not-an-object',
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'a'; Enabled = $false },
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'b' }
        )
        $script:Out = Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg -WarningVariable warns -WarningAction SilentlyContinue
        @($script:Out).Count | Should -Be 1
        $script:Out[0].Target | Should -Match 'b$'
        $script:Calls.Count | Should -Be 1
        ($warns -join ' ') | Should -Match 'not an object'
    }

    It 'empty or missing Notifiers config returns an empty array' {
        $r = @(New-PSDKCheckResult -Name 'A' -Status 'Fail' -Message 'x')
        # Assign to a variable first: Send-PSDKAlert returns via the ,@()
        # anti-enumeration trick, so @(cmd) directly would count the empty
        # array itself as one pipeline object.
        $out = Send-PSDKAlert -Results $r -Config (Get-PSDKTestConfig)
        @($out).Count | Should -Be 0
        $out = Send-PSDKAlert -Results $r -Config $null
        @($out).Count | Should -Be 0
        $out = Send-PSDKAlert -Results $r -Config ([pscustomobject]@{})
        @($out).Count | Should -Be 0
        $script:Calls.Count | Should -Be 0
    }

    It 'a custom Title overrides the generated one' {
        $cfg = Get-PSDKTestConfig -Notifiers @(
            [pscustomobject]@{ Type = 'ntfy'; Server = 'https://ntfy.example.com'; Topic = 'alerts' }
        )
        Send-PSDKAlert -Results (Get-PSDKTestResultSample) -Config $cfg -Title 'Nightly check' | Out-Null
        $script:Calls[0].Headers['Title'] | Should -Be 'Nightly check'
    }
}

}
