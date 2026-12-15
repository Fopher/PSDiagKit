# PSDiagKit built-in check: error/critical event counting in Windows event logs.
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

function script:Get-PSDKLogEvents {
    <#
    .SYNOPSIS
        Counts Critical and Error events in one log within a time window.
    .DESCRIPTION
        Windows PowerShell 5.1 throws "No events were found matching the
        specified criteria" when a filter matches nothing; that is a healthy
        quiet log, not an error, and is treated as zero counts. Any other
        failure (log disabled, access denied without elevation) is reported
        separately so the caller can degrade per log. Event ids listed in
        IgnoreEventIds are filtered out before counting.
    #>
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$LogName,
        [Parameter(Mandatory)][datetime]$StartTime,
        [int[]]$IgnoreEventIds = @()
    )

    $result = @{
        Log       = $LogName
        Critical  = 0
        Error     = 0
        Samples   = @()
        Failure   = ''
    }

    $events = @()
    try {
        $filter = @{
            LogName   = $LogName
            StartTime = $StartTime
            Level     = @(1, 2)
        }
        $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction Stop)
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match 'No events were found') {
            $events = @()
        }
        else {
            $result.Failure = $msg
            return $result
        }
    }

    foreach ($e in $events) {
        $id = 0
        try { $id = [int]$e.Id } catch { $id = -1 }
        if ($id -ge 0 -and $IgnoreEventIds -contains $id) { continue }

        $level = 0
        try { $level = [int]$e.Level } catch { $level = 0 }

        if ($level -eq 1) { $result.Critical++ }
        elseif ($level -eq 2) { $result.Error++ }
        else { continue }

        if ($result.Samples.Count -lt 5) {
            $text = ''
            try { $text = [string]$e.Message } catch { $text = '' }
            # Event messages routinely contain newlines and pipes that break
            # Markdown tables; collapse whitespace and truncate.
            $text = ($text -replace '\s+', ' ').Trim()
            if ($text.Length -gt 140) { $text = $text.Substring(0, 137) + '...' }
            $time = ''
            try { $time = ([datetime]$e.TimeCreated).ToString('yyyy-MM-dd HH:mm:ss') } catch { $time = '' }
            $result.Samples += [pscustomobject]@{
                Time     = $time
                Log      = $LogName
                EventId  = $id
                Level    = $level
                Provider = [string]$e.ProviderName
                Message  = $text
            }
        }
    }

    return $result
}

function Test-PSDKEventLog {
    <#
    .SYNOPSIS
        Counts Critical and Error events in configured logs over a lookback
        window and applies count thresholds.
    .DESCRIPTION
        Config (Checks.EventLog): Logs (array of log names), WindowHours
        (default 24), MaxErrors (default 0: tolerated Error-level events
        before escalation), IgnoreEventIds (array of ids to skip).
        Any Critical event is a Fail. More Error events than MaxErrors is a
        Fail; a non-zero count within tolerance is a Warn. Logs that cannot
        be read (access denied, disabled) degrade to a Warn with a note, or
        Skip when every configured log is unreadable. The Security log
        typically requires elevation; this check never requires it itself.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $section = Get-PSDKCheckSection -Config $Config -Name 'EventLog'

    $logs = @()
    foreach ($l in @(Get-PSDKSectionValue -Section $section -Name 'Logs' -Default @())) {
        $s = ([string]$l).Trim()
        if ($s) { $logs += $s }
    }
    if ($logs.Count -eq 0) {
        return New-PSDKCheckResult -Name 'EventLog' -Status 'Pass' `
            -Message 'No logs configured; nothing to scan.' `
            -Details ([ordered]@{ Logs = @() })
    }

    $windowHours = Get-PSDKSectionValue -Section $section -Name 'WindowHours' -Default 24
    try { $windowHours = [double]$windowHours } catch { $windowHours = 24 }
    if ($windowHours -le 0) { $windowHours = 24 }

    $maxErrors = Get-PSDKSectionValue -Section $section -Name 'MaxErrors' -Default 0
    try { $maxErrors = [int]$maxErrors } catch { $maxErrors = 0 }
    if ($maxErrors -lt 0) { $maxErrors = 0 }

    $ignoreIds = @()
    foreach ($i in @(Get-PSDKSectionValue -Section $section -Name 'IgnoreEventIds' -Default @())) {
        $n = 0
        if ([int]::TryParse([string]$i, [ref]$n)) { $ignoreIds += $n }
    }

    $startTime = (Get-Date).AddHours(-$windowHours)
    $perLog = @()
    $failures = @()
    $critical = 0
    $errors = 0

    foreach ($log in $logs) {
        $r = Get-PSDKLogEvents -LogName $log -StartTime $startTime -IgnoreEventIds $ignoreIds
        if ($r.Failure) {
            $failures += [pscustomobject]@{ Log = $log; Problem = $r.Failure }
            $perLog += [pscustomobject]@{
                Log = $log; Critical = $null; Error = $null
                Samples = @(); Problem = $r.Failure
            }
            continue
        }
        $critical += $r.Critical
        $errors += $r.Error
        $perLog += [pscustomobject]@{
            Log      = $log
            Critical = $r.Critical
            Error    = $r.Error
            Samples  = $r.Samples
            Problem  = ''
        }
    }

    $readable = $logs.Count - $failures.Count

    if ($readable -eq 0) {
        $why = ($failures | ForEach-Object { "$($_.Log): $($_.Problem)" }) -join ' | '
        return New-PSDKCheckResult -Name 'EventLog' -Status 'Skip' `
            -Message "No configured event log could be read. $Why" `
            -Details ([ordered]@{ Logs = $perLog; Failures = $failures })
    }

    $status = 'Pass'
    if ($critical -gt 0) { $status = 'Fail' }
    elseif ($errors -gt $maxErrors) { $status = 'Fail' }
    elseif ($errors -gt 0) { $status = 'Warn' }

    $message = "{0} error / {1} critical event(s) in {2} log(s) over the last {3}h." `
        -f $errors, $critical, $readable, $windowHours

    if ($failures.Count -gt 0) {
        $names = ($failures | ForEach-Object { $_.Log }) -join ', '
        $message += " Unreadable log(s): $names (check permissions or elevation)."
        if ($status -eq 'Pass') { $status = 'Warn' }
    }

    $details = [ordered]@{
        WindowHours   = $windowHours
        MaxErrors     = $maxErrors
        CriticalCount = $critical
        ErrorCount    = $errors
        Logs          = $perLog
        Failures      = $failures
    }

    return New-PSDKCheckResult -Name 'EventLog' -Status $status -Message $message -Details $details
}
