# PSDiagKit built-in check: network reachability (ICMP ping + DNS resolution).
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).
# Deliberately uses [System.Net.NetworkInformation.Ping] instead of
# Test-Connection, whose parameters and semantics changed between 5.1 and 7.x.

function script:Test-PSDKPingTarget {
    <#
    .SYNOPSIS
        Sends one ICMP echo and returns a normalized result object.
    .DESCRIPTION
        Wrapper around the .NET Ping class so tests can mock a single seam.
        Never throws: any exception becomes a failed probe result.
    #>
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Target,
        [int]$TimeoutMs = 3000
    )

    $ping = New-Object System.Net.NetworkInformation.Ping
    try {
        $reply = $ping.Send($Target, $TimeoutMs)
        if ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
            return [pscustomobject]@{
                Target      = $Target
                Success     = $true
                RoundtripMs = [int]$reply.RoundtripTime
                Detail      = ''
            }
        }
        return [pscustomobject]@{
            Target      = $Target
            Success     = $false
            RoundtripMs = $null
            Detail      = [string]$reply.Status
        }
    }
    catch {
        return [pscustomobject]@{
            Target      = $Target
            Success     = $false
            RoundtripMs = $null
            Detail      = $_.Exception.Message
        }
    }
    finally {
        $ping.Dispose()
    }
}

function script:Test-PSDKDnsName {
    <#
    .SYNOPSIS
        Resolves one DNS name and returns a normalized result object.
    .DESCRIPTION
        Never throws: a resolution failure becomes a failed probe with the
        error message. Returns $null when the Resolve-DnsName cmdlet itself
        is unavailable (caller degrades that part of the check).
    #>
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name
    )

    if (-not (Get-Command -Name 'Resolve-DnsName' -ErrorAction SilentlyContinue)) {
        return $null
    }

    try {
        $null = Resolve-DnsName -Name $Name -ErrorAction Stop
        # A successful call means the name resolved; failures throw.
        return [pscustomobject]@{
            Target = $Name
            Success = $true
            Detail  = ''
        }
    }
    catch {
        return [pscustomobject]@{
            Target  = $Name
            Success = $false
            Detail  = $_.Exception.Message
        }
    }
}

function Test-PSDKNetwork {
    <#
    .SYNOPSIS
        Probes configured ping targets and DNS names for reachability.
    .DESCRIPTION
        Config (Checks.Network): PingTargets (hostnames or IPs), DnsNames,
        PingTimeoutMs (default 3000). All probes failing is a Fail; some
        failing is a Warn; everything configured reachable is a Pass.
        With nothing configured the check reports a dormant Pass. When the
        DNS cmdlet is missing, DNS probes are skipped with a note instead of
        failing the whole check.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $section = Get-PSDKCheckSection -Config $Config -Name 'Network'

    $targets = @()
    foreach ($t in @(Get-PSDKSectionValue -Section $section -Name 'PingTargets' -Default @())) {
        $s = ([string]$t).Trim()
        if ($s) { $targets += $s }
    }
    $dnsNames = @()
    foreach ($d in @(Get-PSDKSectionValue -Section $section -Name 'DnsNames' -Default @())) {
        $s = ([string]$d).Trim()
        if ($s) { $dnsNames += $s }
    }
    $timeoutMs = Get-PSDKSectionValue -Section $section -Name 'PingTimeoutMs' -Default 3000
    try { $timeoutMs = [int]$timeoutMs } catch { $timeoutMs = 3000 }
    if ($timeoutMs -lt 1) { $timeoutMs = 3000 }

    if ($targets.Count -eq 0 -and $dnsNames.Count -eq 0) {
        return New-PSDKCheckResult -Name 'Network' -Status 'Pass' `
            -Message 'No ping targets or DNS names configured; nothing to probe.' `
            -Details ([ordered]@{ PingTargets = @(); DnsNames = @() })
    }

    $probes = @()
    $failures = @()
    $skipped = @()

    foreach ($t in $targets) {
        $r = Test-PSDKPingTarget -Target $t -TimeoutMs $timeoutMs
        $probes += $r
        if (-not $r.Success) { $failures += $r }
    }

    $dnsAvailable = $true
    foreach ($d in $dnsNames) {
        $r = Test-PSDKDnsName -Name $d
        if ($null -eq $r) {
            $dnsAvailable = $false
            continue
        }
        $probes += $r
        if (-not $r.Success) { $failures += $r }
    }
    if (-not $dnsAvailable -and $dnsNames.Count -gt 0) {
        $skipped += 'Resolve-DnsName cmdlet unavailable; DNS probes skipped.'
    }

    $ranCount = $probes.Count
    $failCount = $failures.Count

    if ($ranCount -eq 0) {
        return New-PSDKCheckResult -Name 'Network' -Status 'Skip' `
            -Message ($skipped -join ' ') `
            -Details ([ordered]@{ Probes = @(); Skipped = $skipped })
    }

    $status = 'Pass'
    if ($failCount -eq $ranCount) { $status = 'Fail' }
    elseif ($failCount -gt 0) { $status = 'Warn' }

    if ($status -eq 'Pass') {
        $message = "All {0} probe(s) succeeded." -f $ranCount
    }
    else {
        $bad = ($failures | ForEach-Object { $_.Target } | Select-Object -Unique) -join ', '
        $message = "{0} of {1} probe(s) failed: {2}." -f $failCount, $ranCount, $bad
    }
    if ($skipped.Count -gt 0) { $message += ' ' + ($skipped -join ' ') }

    $details = [ordered]@{
        PingTargets = @($probes | Where-Object { $_.PSObject.Properties['RoundtripMs'] } | ForEach-Object {
            [pscustomobject]@{ Target = $_.Target; Success = $_.Success; RoundtripMs = $_.RoundtripMs }
        })
        DnsNames    = @($probes | Where-Object { -not $_.PSObject.Properties['RoundtripMs'] } | ForEach-Object {
            [pscustomobject]@{ Target = $_.Target; Success = $_.Success; Detail = $_.Detail }
        })
        Failures    = $failures
        Skipped     = $skipped
    }

    return New-PSDKCheckResult -Name 'Network' -Status $status -Message $message -Details $details
}
