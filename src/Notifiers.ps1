# PSDiagKit notifiers: ntfy push and generic webhook senders.
# Rules baked in: TLS 1.2 forced (version-guarded), ConvertTo-Json -Depth 6+
# (PS 5.1 default depth 2 truncates), no -SkipCertificateCheck (7.x-only),
# HTTP errors surfaced by status code and never fatal, tokens read from
# TokenFile only and masked in every string that leaves this module.
# Baseline: Windows PowerShell 5.1 compatible, pure ASCII.

function script:Initialize-PSDKSecurityProtocol {
    # Adds TLS 1.2 to the process SecurityProtocol without removing existing
    # values. Wrapped defensively: if the API is unavailable, the system
    # default (which already includes TLS 1.2 on supported platforms) applies.
    try {
        $current = [Net.ServicePointManager]::SecurityProtocol
        if (-not ($current -band [Net.SecurityProtocolType]::Tls12)) {
            [Net.ServicePointManager]::SecurityProtocol = ($current -bor [Net.SecurityProtocolType]::Tls12)
        }
    }
    catch {
        Write-Verbose 'PSDiagKit: SecurityProtocol adjustment skipped; using system default.'
    }
}

function script:Protect-PSDKSecretText {
    # Scrubs common secret patterns from free-form text (exception messages,
    # URLs) before it is stored in a result object or written to a log.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    $t = $t -replace '(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+', 'Bearer ***'
    # [\w-]* prefix also catches compound keys like access_token=, client_secret=
    # (a plain \b cannot match after an underscore, since _ is a word character).
    $t = $t -replace '(?i)\b[\w-]*(token|key|secret|auth)=([^&\s"'']*)', '$1=***'
    return $t
}

function script:Get-PSDKNotifierToken {
    # Resolves a notifier token from TokenFile. Returns $null when absent.
    # The value is used only in request headers and never returned to callers.
    param([pscustomobject]$Notifier)

    $file = ''
    if ($Notifier.PSObject.Properties['TokenFile'] -and $Notifier.TokenFile) {
        $file = [string]$Notifier.TokenFile
    }
    if (-not $file) { return $null }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Token file not found: $file"
    }
    $token = (Get-Content -LiteralPath $file -Raw)
    if ($null -eq $token) { return $null }
    return $token.Trim()
}

function script:Get-PSDKHttpStatus {
    # Extracts an HTTP status code from a caught error record, or $null when
    # the request never reached a server (DNS failure, refused, timeout).
    param($ErrorRecord)
    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response -and $null -ne $response.StatusCode) {
            return [int]$response.StatusCode
        }
    }
    catch {
        Write-Verbose 'PSDiagKit: error carried no HTTP response; treating as connectivity failure.'
    }
    return $null
}

function script:Format-PSDKAlertMessage {
    # Builds the alert title and body from check results. Calm, factual copy.
    param(
        [object[]]$Results,
        [string]$Title = ''
    )

    $machine = [System.Environment]::MachineName
    $fail = 0; $warn = 0; $pass = 0; $skip = 0
    foreach ($r in @($Results)) {
        switch ([string]$r.Status) {
            'Fail' { $fail++ }
            'Warn' { $warn++ }
            'Pass' { $pass++ }
            'Skip' { $skip++ }
        }
    }

    if (-not $Title) {
        if ($fail -gt 0 -or $warn -gt 0) {
            $Title = "PSDiagKit: $fail fail / $warn warn on $machine"
        }
        else {
            $Title = "PSDiagKit: all checks passed on $machine"
        }
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("Checks: $pass passed, $warn warnings, $fail failed, $skip skipped.")
    foreach ($r in @($Results)) {
        $status = [string]$r.Status
        if ($status -eq 'Pass') { continue }
        $msg = [string]$r.Message
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = 'no message' }
        [void]$sb.AppendLine("$status - $($r.Name): $msg")
    }

    return @{ Title = $Title; Body = $sb.ToString().TrimEnd() }
}

function script:Send-PSDKNtfy {
    # Posts one alert to an ntfy server. Never throws: returns a result object.
    param(
        [pscustomobject]$Notifier,
        [string]$Title,
        [string]$Body
    )

    $result = [pscustomobject]@{
        Notifier   = 'ntfy'
        Target     = ''
        Success    = $false
        StatusCode = $null
        Error      = ''
    }

    $server = ''
    $topic = ''
    if ($Notifier.PSObject.Properties['Server']) { $server = [string]$Notifier.Server }
    if ($Notifier.PSObject.Properties['Topic']) { $topic = [string]$Notifier.Topic }
    if (-not $server -or -not $topic) {
        $result.Error = 'ntfy notifier requires Server and Topic.'
        return $result
    }
    $server = $server.TrimEnd('/')
    $uri = "$server/$topic"

    try {
        $result.Target = "$(([uri]$server).Host)/$topic"

        $headers = @{}
        $priority = 3
        if ($Notifier.PSObject.Properties['Priority'] -and $Notifier.Priority) {
            $priority = [int]$Notifier.Priority
        }
        $headers['Priority'] = [string]$priority
        $headers['Title'] = $Title
        if ($Notifier.PSObject.Properties['Click'] -and $Notifier.Click) {
            $headers['Click'] = [string]$Notifier.Click
        }
        $token = Get-PSDKNotifierToken -Notifier $Notifier
        if ($token) { $headers['Authorization'] = "Bearer $token" }

        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -Body $bytes -TimeoutSec 15 | Out-Null
        $result.Success = $true
    }
    catch {
        $result.StatusCode = Get-PSDKHttpStatus -ErrorRecord $_
        $detail = Protect-PSDKSecretText -Text ([string]$_.Exception.Message)
        if ($result.StatusCode) {
            $result.Error = "ntfy server returned HTTP $($result.StatusCode): $detail"
        }
        else {
            $result.Error = "ntfy request failed: $detail"
        }
    }

    return $result
}

function script:Send-PSDKWebhook {
    # Posts one JSON alert payload to a generic webhook. Never throws.
    param(
        [pscustomobject]$Notifier,
        [string]$Title,
        [string]$Body,
        [object[]]$Results
    )

    $result = [pscustomobject]@{
        Notifier   = 'webhook'
        Target     = ''
        Success    = $false
        StatusCode = $null
        Error      = ''
    }

    $url = ''
    if ($Notifier.PSObject.Properties['Url']) { $url = [string]$Notifier.Url }
    if (-not $url) {
        $result.Error = 'webhook notifier requires Url.'
        return $result
    }

    try {
        # Target is host only: webhook URLs sometimes carry a token in the
        # path or query string (Discord-style), which must never be logged.
        $result.Target = ([uri]$url).Host

        $checks = @()
        foreach ($r in @($Results)) {
            $entry = [ordered]@{
                Name       = [string]$r.Name
                Status     = [string]$r.Status
                Message    = [string]$r.Message
                DurationMs = $r.DurationMs
            }
            if ([string]$r.Status -ne 'Pass' -and $null -ne $r.Details) {
                $entry['Details'] = $r.Details
            }
            $checks += [pscustomobject]$entry
        }

        $payload = [ordered]@{
            source    = 'PSDiagKit'
            machine   = [System.Environment]::MachineName
            generated = [datetime]::UtcNow.ToString('u')
            title     = $Title
            summary   = $Body
            checks    = $checks
        }
        # Depth 6+: PS 5.1 default of 2 would silently truncate nested Details.
        $json = $payload | ConvertTo-Json -Depth 6
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

        $headers = @{}
        $token = Get-PSDKNotifierToken -Notifier $Notifier
        if ($token) { $headers['Authorization'] = "Bearer $token" }

        Invoke-RestMethod -Method Post -Uri $url -Headers $headers -ContentType 'application/json' -Body $bytes -TimeoutSec 15 | Out-Null
        $result.Success = $true
    }
    catch {
        $result.StatusCode = Get-PSDKHttpStatus -ErrorRecord $_
        $detail = Protect-PSDKSecretText -Text ([string]$_.Exception.Message)
        if ($result.StatusCode) {
            $result.Error = "webhook endpoint returned HTTP $($result.StatusCode): $detail"
        }
        else {
            $result.Error = "webhook request failed: $detail"
        }
    }

    return $result
}

function Send-PSDKAlert {
    <#
    .SYNOPSIS
        Sends check results to the configured notifiers.
    .DESCRIPTION
        Iterates the config Notifiers array and dispatches each enabled entry
        (Type: ntfy or webhook). Alerts are sent only when at least one check
        is Warn or Fail, unless -Force is given. Notifier failures are
        recorded and never thrown: one broken notifier cannot block another
        or the monitoring run. Tokens come from TokenFile only and are never
        included in returned values, warnings, or errors.
    .EXAMPLE
        Send-PSDKAlert -Results $results -Config $config
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [pscustomobject]$Config,
        [string]$Title = '',
        [switch]$Force
    )

    $notifiers = @()
    if ($Config -and $Config.PSObject.Properties['Notifiers']) {
        $notifiers = @($Config.Notifiers)
    }
    if ($notifiers.Count -eq 0) { return ,@() }

    $hasProblem = $false
    foreach ($r in @($Results)) {
        if ([string]$r.Status -in @('Warn', 'Fail')) { $hasProblem = $true; break }
    }
    if (-not $hasProblem -and -not $Force) {
        Write-Verbose 'PSDK: no Warn/Fail results; alert not sent (use -Force to override).'
        return ,@()
    }

    Initialize-PSDKSecurityProtocol
    $message = Format-PSDKAlertMessage -Results $Results -Title $Title

    $out = @()
    foreach ($notifier in $notifiers) {
        if (($notifier -isnot [pscustomobject])) {
            Write-Warning 'PSDiagKit: skipping a Notifiers entry that is not an object.'
            continue
        }
        if ($notifier.PSObject.Properties['Enabled'] -and -not $notifier.Enabled) { continue }

        $type = ''
        if ($notifier.PSObject.Properties['Type']) { $type = [string]$notifier.Type }

        switch ($type.ToLowerInvariant()) {
            'ntfy' {
                $out += Send-PSDKNtfy -Notifier $notifier -Title $message.Title -Body $message.Body
            }
            'webhook' {
                $out += Send-PSDKWebhook -Notifier $notifier -Title $message.Title -Body $message.Body -Results $Results
            }
            default {
                Write-Warning "PSDiagKit: unknown notifier type '$type'; entry skipped."
                $out += [pscustomobject]@{
                    Notifier   = $type
                    Target     = ''
                    Success    = $false
                    StatusCode = $null
                    Error      = 'Unknown notifier type.'
                }
            }
        }
    }

    foreach ($o in $out) {
        if (-not $o.Success) {
            Write-Warning "PSDiagKit: notifier '$($o.Notifier)' failed: $($o.Error)"
        }
    }

    return ,$out
}
