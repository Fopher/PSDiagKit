# PSDiagKit built-in check: disk health (physical disk status + free space).
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).
# Degrades gracefully: the Storage module cmdlets may be absent or may need
# elevation; unavailable parts are noted, never fatal.

function script:Get-PSDKRawPhysicalDisk {
    <#
    .SYNOPSIS
        Returns the raw Get-PhysicalDisk output as an array.
    .DESCRIPTION
        Thin seam around the Storage cmdlet. Pester 6 cannot generate a mock
        wrapper for Get-PhysicalDisk itself (its parameter metadata produces
        an invalid type literal), so tests mock this function instead.
        Deliberately does not catch: the caller decides how to degrade.
    #>
    [OutputType([object[]])]
    param()

    return @(Get-PhysicalDisk -ErrorAction Stop)
}

function script:Get-PSDKPhysicalDiskHealth {
    <#
    .SYNOPSIS
        Reports health status of physical disks via the Storage module.
    .DESCRIPTION
        Gates on Get-Command: the Storage module may not be installed, and
        Get-PhysicalDisk can require elevation on some systems. Each failure
        mode returns a note instead of throwing. Reliability counters
        (temperature, wear) are best-effort per disk: controllers that do not
        expose them simply omit them.
    #>
    [OutputType([hashtable])]
    param()

    $result = @{
        Available = $false
        Note      = ''
        Disks     = @()
        Issues    = @()
    }

    if (-not (Get-Command -Name 'Get-PhysicalDisk' -ErrorAction SilentlyContinue)) {
        $result.Note = 'Get-PhysicalDisk unavailable (Storage module not installed); physical disk health skipped.'
        return $result
    }

    $disks = @()
    try {
        # The @() re-wrap matters: a single disk reaches the caller unwrapped
        # from the pipeline, which would crash the += below and any Count use.
        $disks = @(Get-PSDKRawPhysicalDisk)
    }
    catch {
        $result.Note = "Get-PhysicalDisk failed: $($_.Exception.Message) (physical disk health may require elevation)."
        return $result
    }

    $result.Available = $true

    foreach ($d in $disks) {
        $friendly = ''
        $health = ''
        $operational = ''
        try { $friendly = [string]$d.FriendlyName } catch { $friendly = '' }
        try { $health = [string]$d.HealthStatus } catch { $health = '' }
        try { $operational = ([string]$d.OperationalStatus) } catch { $operational = '' }

        $counters = [ordered]@{}
        if (Get-Command -Name 'Get-StorageReliabilityCounter' -ErrorAction SilentlyContinue) {
            try {
                $rc = $d | Get-StorageReliabilityCounter -ErrorAction Stop
                if ($null -ne $rc) {
                    foreach ($propName in @('Temperature', 'Wear', 'ReadErrorsUncorrected', 'WriteErrorsUncorrected')) {
                        try {
                            $v = $rc.$propName
                            if ($null -ne $v) { $counters[$propName] = $v }
                        }
                        catch {
                            Write-Verbose "PSDiagKit: reliability counter '$propName' not available: $($_.Exception.Message)"
                        }
                    }
                }
            }
            catch {
                Write-Verbose "PSDiagKit: reliability counters unavailable: $($_.Exception.Message)"
            }
        }

        $issue = ''
        $severity = ''
        if ($health -eq 'Unhealthy' -or $health -eq 'Warning') {
            $severity = 'fail'
            $issue = "health status is $health"
            $result.Issues += [pscustomobject]@{ Disk = $friendly; Problem = $issue; Severity = $severity }
        }
        elseif ($health -eq 'Unknown') {
            # Some controllers never report health; warn rather than fail.
            $severity = 'warn'
            $issue = 'health status unknown (controller does not report it)'
            $result.Issues += [pscustomobject]@{ Disk = $friendly; Problem = $issue; Severity = $severity }
        }

        $result.Disks += [pscustomobject]@{
            Name          = $friendly
            HealthStatus  = $health
            Operational   = $operational
            Reliability   = $counters
            Issue         = $issue
        }
    }

    return $result
}

function script:Get-PSDKVolumeFreeSpace {
    <#
    .SYNOPSIS
        Evaluates free space on fixed local volumes (DriveType=3).
    .DESCRIPTION
        Dual thresholds per volume: low free percent OR low free gigabytes
        triggers. The gigabyte floor catches huge volumes where a small
        percentage is still fatal. Volumes with Size <= 0 are skipped
        silently; excluded drive letters are normalized (case-insensitive,
        colon optional). Zero discovered volumes is itself suspicious and
        reported as a Warn by the caller.
    #>
    [OutputType([hashtable])]
    param(
        [double]$WarnPercent = 15,
        [double]$CritPercent = 5,
        [double]$WarnGB = 5,
        [double]$CritGB = 2,
        [string[]]$ExcludedDrives = @()
    )

    $result = @{
        Available = $false
        Note      = ''
        Volumes   = @()
        Issues    = @()
    }

    $exclude = @()
    foreach ($x in @($ExcludedDrives)) {
        $s = ([string]$x).Trim().TrimEnd(':').ToUpperInvariant()
        if ($s) { $exclude += $s }
    }

    $vols = @()
    try {
        $vols = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
    }
    catch {
        $result.Note = "Win32_LogicalDisk query failed: $($_.Exception.Message)"
        return $result
    }

    $result.Available = $true

    foreach ($v in $vols) {
        $deviceId = ''
        try { $deviceId = ([string]$v.DeviceID).Trim().TrimEnd(':').ToUpperInvariant() } catch { $deviceId = '' }
        if ($deviceId -and $exclude -contains $deviceId) { continue }

        $size = [double]0
        $free = [double]0
        try { $size = [double]$v.Size } catch { $size = [double]0 }
        try { $free = [double]$v.FreeSpace } catch { $free = [double]0 }
        if ($size -le 0) { continue }

        $freePct = [math]::Round(($free * 100.0) / $size, 1)
        $freeGB = [math]::Round($free / 1GB, 1)
        $fs = ''
        try { $fs = [string]$v.FileSystem } catch { $fs = '' }

        $issue = ''
        $severity = ''
        # Invariant formatting keeps report strings identical on hosts with
        # comma-decimal cultures (otherwise "2,5 GB (12,5%)" would appear).
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $freeGBText = $freeGB.ToString('0.0', $inv)
        $freePctText = $freePct.ToString('0.0', $inv)
        if ($freePct -le $CritPercent -or $freeGB -le $CritGB) {
            $severity = 'crit'
            $issue = "only $freeGBText GB free ($freePctText%)"
        }
        elseif ($freePct -le $WarnPercent -or $freeGB -le $WarnGB) {
            $severity = 'warn'
            $issue = "low free space: $freeGBText GB ($freePctText%)"
        }

        $result.Volumes += [pscustomobject]@{
            Drive     = $deviceId
            FileSystem = $fs
            SizeGB    = [math]::Round($size / 1GB, 1)
            FreeGB    = $freeGB
            FreePercent = $freePct
            Issue     = $issue
            Severity  = $severity
        }
        if ($issue) {
            $result.Issues += [pscustomobject]@{ Disk = $deviceId; Problem = $issue; Severity = $severity }
        }
    }

    return $result
}

function Test-PSDKDiskHealth {
    <#
    .SYNOPSIS
        Checks physical disk health and per-volume free space against
        configurable thresholds.
    .DESCRIPTION
        Config (Checks.DiskHealth): FreeSpaceWarnPercent (15),
        FreeSpaceCritPercent (5), FreeSpaceWarnGB (5), FreeSpaceCritGB (2),
        ExcludedDrives (e.g. @('D')). Physical disk status comes from the
        Storage module when available and may require elevation; free space
        comes from Win32_LogicalDisk. Unavailable parts degrade to notes.
        Skip is returned only when neither part could run at all.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $section = Get-PSDKCheckSection -Config $Config -Name 'DiskHealth'

    $warnPct = Get-PSDKSectionValue -Section $section -Name 'FreeSpaceWarnPercent' -Default 15
    $critPct = Get-PSDKSectionValue -Section $section -Name 'FreeSpaceCritPercent' -Default 5
    $warnGB = Get-PSDKSectionValue -Section $section -Name 'FreeSpaceWarnGB' -Default 5
    $critGB = Get-PSDKSectionValue -Section $section -Name 'FreeSpaceCritGB' -Default 2
    $excluded = @(Get-PSDKSectionValue -Section $section -Name 'ExcludedDrives' -Default @())

    try { $warnPct = [double]$warnPct } catch { $warnPct = 15 }
    try { $critPct = [double]$critPct } catch { $critPct = 5 }
    try { $warnGB = [double]$warnGB } catch { $warnGB = 5 }
    try { $critGB = [double]$critGB } catch { $critGB = 2 }

    $phys = Get-PSDKPhysicalDiskHealth
    $space = Get-PSDKVolumeFreeSpace -WarnPercent $warnPct -CritPercent $critPct `
        -WarnGB $warnGB -CritGB $critGB -ExcludedDrives $excluded

    if (-not $phys.Available -and -not $space.Available) {
        $notes = @()
        if ($phys.Note) { $notes += $phys.Note }
        if ($space.Note) { $notes += $space.Note }
        return New-PSDKCheckResult -Name 'DiskHealth' -Status 'Skip' `
            -Message ($notes -join ' ') `
            -Details ([ordered]@{ Notes = $notes })
    }

    $status = 'Pass'
    $notes = @()
    if ($phys.Note) { $notes += $phys.Note }
    if ($space.Note) { $notes += $space.Note }

    # Physical disk issues carry their own severity; volume issues likewise.
    $physFail = @($phys.Issues | Where-Object { $_.Severity -eq 'fail' })
    $physWarn = @($phys.Issues | Where-Object { $_.Severity -eq 'warn' })
    $volumeIssues = @($space.Issues)
    $volCrit = @($volumeIssues | Where-Object { $_.Severity -eq 'crit' })
    $volWarn = @($volumeIssues | Where-Object { $_.Severity -eq 'warn' })

    # A monitoring host that sees no disks (or no volumes) is suspicious.
    $emptyDiscovery = $false
    if ($phys.Available -and @($phys.Disks).Count -eq 0) {
        $notes += 'No physical disks discovered.'
        $emptyDiscovery = $true
    }
    if ($space.Available -and @($space.Volumes).Count -eq 0) {
        $notes += 'No volumes discovered.'
        $emptyDiscovery = $true
    }

    if ($physFail.Count -gt 0 -or $volCrit.Count -gt 0) { $status = 'Fail' }
    elseif ($physWarn.Count -gt 0 -or $volWarn.Count -gt 0 -or $emptyDiscovery) {
        $status = 'Warn'
    }

    if ($status -eq 'Pass') {
        $parts = @()
        if ($phys.Available) { $parts += "$(@($phys.Disks).Count) physical disk(s) healthy" }
        if ($space.Available) { $parts += "$(@($space.Volumes).Count) volume(s) with adequate free space" }
        $message = ($parts -join '; ') + '.'
    }
    else {
        $problems = @()
        foreach ($p in $physFail) { $problems += "$($p.Disk): $($p.Problem)" }
        foreach ($p in $volCrit) { $problems += "$($p.Disk): $($p.Problem)" }
        foreach ($p in $physWarn) { $problems += "$($p.Disk): $($p.Problem)" }
        foreach ($p in $volWarn) { $problems += "$($p.Disk): $($p.Problem)" }
        $message = ($problems -join '; ') + '.'
    }
    if ($notes.Count -gt 0) { $message += ' ' + ($notes -join ' ') }

    $details = [ordered]@{
        PhysicalDisks = @($phys.Disks)
        Volumes       = @($space.Volumes)
        Notes         = $notes
    }

    return New-PSDKCheckResult -Name 'DiskHealth' -Status $status -Message $message -Details $details
}
