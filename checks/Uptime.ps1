# PSDiagKit built-in check: system uptime and unexpected-shutdown detection.
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

function script:Get-PSDKLastBootTime {
    <#
    .SYNOPSIS
        Returns the last boot time as [datetime], or $null when unavailable.
    .DESCRIPTION
        Uses Get-CimInstance (Get-WmiObject no longer exists in PowerShell 7).
        Never throws: a failed or empty query yields $null so the caller can
        return a Skip result with an explanation.
    #>
    [OutputType([datetime])]
    param()

    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -eq $os) { return $null }
        $boot = $os.LastBootUpTime
        if ($null -eq $boot) { return $null }
        return [datetime]$boot
    }
    catch {
        return $null
    }
}

function script:Get-PSDKShutdownEvents {
    <#
    .SYNOPSIS
        Queries the System log for shutdown/reboot signature events.
    .DESCRIPTION
        Looks for Kernel-Power 41 (power loss or crash), BugCheck 1001 (BSOD),
        EventLog 6008 (dirty shutdown flag from the previous session), and
        User32/EventLog 1074 (planned restart record) inside a window that
        starts shortly before the current boot. PowerShell 5.1 throws when a
        filter matches nothing; that is treated as zero events, not an error.
        Returns an array of normalized event descriptions; an empty array
        means "nothing found or log unreadable" with any error noted.
    #>
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][datetime]$StartTime
    )

    $result = @{ Events = @(); Error = '' }
    $events = @()
    try {
        $filter = @{
            LogName   = 'System'
            StartTime = $StartTime
            Id        = @(41, 1001, 6008, 1074)
        }
        $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction Stop)
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match 'No events were found') {
            $events = @()
        }
        else {
            $result.Error = $msg
            return $result
        }
    }

    foreach ($e in $events) {
        $provider = [string]$e.ProviderName
        $id = 0
        try { $id = [int]$e.Id } catch { $id = 0 }
        $kind = ''
        # if/elseif instead of switch: 'continue' inside a switch does not
        # propagate to the enclosing foreach (the switch swallows the loop
        # control), which would silently defeat the provider guards.
        if ($id -eq 41 -and $provider -like '*Kernel-Power*') {
            $kind = 'unexpected power loss or hard reset (Kernel-Power 41)'
        }
        elseif ($id -eq 1001 -and $provider -like '*BugCheck*') {
            $kind = 'bugcheck / blue screen (BugCheck 1001)'
        }
        elseif ($id -eq 6008) {
            $kind = 'previous shutdown was unexpected (EventLog 6008)'
        }
        elseif ($id -eq 1074) {
            $kind = 'planned restart or shutdown recorded (1074)'
        }
        else {
            continue
        }
        $time = ''
        try {
            $time = ([datetime]$e.TimeCreated).ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
        }
        catch { $time = '' }
        $result.Events += [pscustomobject]@{
            Time     = $time
            EventId  = $id
            Provider = $provider
            Kind     = $kind
        }
    }
    return $result
}

function Test-PSDKUptime {
    <#
    .SYNOPSIS
        Checks system uptime against an optional day threshold and looks for
        evidence that the last boot followed an unexpected shutdown.
    .DESCRIPTION
        Config (Checks.Uptime): MaxUptimeDays (0 disables the threshold),
        DetectUnexpectedShutdown (default true). A long uptime is a Warn
        (often means missed reboot/patching); an unexpected shutdown event
        near the current boot is a Fail. Cannot read the boot time -> Skip.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $section = Get-PSDKCheckSection -Config $Config -Name 'Uptime'
    $maxDays = Get-PSDKSectionValue -Section $section -Name 'MaxUptimeDays' -Default 0
    $detect = Get-PSDKSectionValue -Section $section -Name 'DetectUnexpectedShutdown' -Default $true

    try { $maxDays = [double]$maxDays } catch { $maxDays = 0 }
    $detect = [bool]$detect

    $lastBoot = Get-PSDKLastBootTime
    if ($null -eq $lastBoot) {
        return New-PSDKCheckResult -Name 'Uptime' -Status 'Skip' `
            -Message 'Could not read last boot time from Win32_OperatingSystem.'
    }

    $now = Get-Date
    $uptime = $now - $lastBoot
    if ($uptime.TotalSeconds -lt 0) { $uptime = [timespan]::Zero }
    $days = [math]::Floor($uptime.TotalDays)
    $hours = $uptime.Hours
    $uptimeText = '{0}d {1}h' -f $days, $hours

    $details = [ordered]@{
        LastBoot     = $lastBoot.ToString('yyyy-MM-dd HH:mm:ss')
        UptimeDays   = [math]::Round($uptime.TotalDays, 2)
        UptimeText   = $uptimeText
        MaxUptimeDays = $maxDays
    }

    $status = 'Pass'
    $message = "Up $uptimeText (since $($details.LastBoot))."

    # Unexpected-shutdown detection first: it is the more serious signal.
    $unexpected = @()
    $planned = @()
    if ($detect) {
        $windowStart = $lastBoot.AddMinutes(-10)
        $sweep = Get-PSDKShutdownEvents -StartTime $windowStart
        if ($sweep.Error) {
            $details.ShutdownLogError = $sweep.Error
        }
        foreach ($e in @($sweep.Events)) {
            if ($e.EventId -eq 1074) { $planned += $e } else { $unexpected += $e }
        }
        $details.UnexpectedShutdownEvents = $unexpected
        $details.PlannedShutdownEvents = $planned
    }

    if ($unexpected.Count -gt 0) {
        $status = 'Fail'
        $kinds = ($unexpected | ForEach-Object { $_.Kind } | Select-Object -Unique) -join '; '
        $when = ($unexpected | ForEach-Object { $_.Time } | Where-Object { $_ } | Select-Object -First 3) -join ', '
        $message = "Evidence of unexpected shutdown near last boot: $kinds."
        if ($when) { $message += " Events at: $when." }
    }
    elseif ($maxDays -gt 0 -and $uptime.TotalDays -gt $maxDays) {
        $status = 'Warn'
        $message = "Up $uptimeText, which exceeds the configured maximum of $maxDays day(s). Consider a planned reboot."
    }

    return New-PSDKCheckResult -Name 'Uptime' -Status $status -Message $message -Details $details
}
