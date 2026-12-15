# PSDiagKit built-in check: required services state and start type.
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

function script:Normalize-PSDKStartType {
    <#
    .SYNOPSIS
        Normalizes a configured service start type for comparison.
    .DESCRIPTION
        Accepts the ServiceController strings plus common human spellings and
        maps them to the canonical values: Automatic, Manual,
        AutomaticDelayedStart, Disabled. Returns '' when unrecognized.
        Note: Get-Service cannot distinguish delayed auto-start (it reports
        Automatic), so the caller treats Automatic as an acceptable match
        for AutomaticDelayedStart.
    #>
    [OutputType([string])]
    param([string]$Value)

    if (-not $Value) { return '' }
    $v = $Value.Trim()
    switch -Regex ($v) {
        '^(?i)automatic\s*\(?\s*delayed\s*start\)?$|^(?i)automaticdelayedstart$|^(?i)delayed$' { return 'AutomaticDelayedStart' }
        '^(?i)automatic$' { return 'Automatic' }
        '^(?i)manual$' { return 'Manual' }
        '^(?i)disabled$' { return 'Disabled' }
        default { return '' }
    }
}

function Test-PSDKServices {
    <#
    .SYNOPSIS
        Verifies that configured services exist, are running, and have the
        expected start type.
    .DESCRIPTION
        Config (Checks.Services.Services): array of objects with Name
        (required) and optional StartType (Automatic, Manual,
        AutomaticDelayedStart, or Disabled; human spellings like
        "Automatic (Delayed Start)" are accepted). A missing or stopped
        service is a Fail; a start-type mismatch is a Warn (the service
        works today but may not survive a reboot). An empty list is a Pass
        with a dormant summary.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $section = Get-PSDKCheckSection -Config $Config -Name 'Services'
    $rawList = Get-PSDKSectionValue -Section $section -Name 'Services' -Default @()

    $entries = @()
    foreach ($item in @($rawList)) {
        if ($item -isnot [pscustomobject]) { continue }
        $nameProp = $item.PSObject.Properties['Name']
        if ($null -eq $nameProp -or -not $nameProp.Value) { continue }
        $startProp = $item.PSObject.Properties['StartType']
        $entries += [pscustomobject]@{
            Name      = ([string]$nameProp.Value).Trim()
            StartType = if ($startProp) { [string]$startProp.Value } else { '' }
        }
    }

    if ($entries.Count -eq 0) {
        return New-PSDKCheckResult -Name 'Services' -Status 'Pass' `
            -Message 'No services configured; nothing to verify.' `
            -Details ([ordered]@{ Configured = 0 })
    }

    $problems = @()
    $perService = @()

    foreach ($entry in $entries) {
        $svc = $null
        try {
            $svc = Get-Service -Name $entry.Name -ErrorAction Stop
        }
        catch {
            $svc = $null
        }

        if ($null -eq $svc) {
            $problems += [pscustomobject]@{ Service = $entry.Name; Problem = 'service not found' }
            $perService += [pscustomobject]@{
                Name = $entry.Name; Status = $null; StartType = $null
                ExpectedStartType = $entry.StartType; Problem = 'not found'
            }
            continue
        }

        $actualStatus = [string]$svc.Status
        $actualStart = [string]$svc.StartType
        $problem = ''

        if ($actualStatus -ne 'Running') {
            $problem = "not running (status: $actualStatus)"
            $problems += [pscustomobject]@{ Service = $entry.Name; Problem = $problem }
        }
        else {
            $expected = Normalize-PSDKStartType -Value $entry.StartType
            # Get-Service reports delayed auto-start services as Automatic: the
            # ServiceStartMode enum has no separate delayed value (only sc.exe
            # and the registry expose it). Treat Automatic as a match for
            # AutomaticDelayedStart instead of warning on a correct config.
            $startMatches = $true
            if ($expected) {
                $startMatches = ($expected -eq $actualStart) -or
                    ($expected -eq 'AutomaticDelayedStart' -and $actualStart -eq 'Automatic')
            }
            if (-not $startMatches) {
                $problem = "start type is $actualStart, expected $expected"
                $problems += [pscustomobject]@{ Service = $entry.Name; Problem = $problem }
            }
        }

        $perService += [pscustomobject]@{
            Name              = $entry.Name
            Status            = $actualStatus
            StartType         = $actualStart
            ExpectedStartType = $entry.StartType
            Problem           = $problem
        }
    }

    $failCount = @($problems | Where-Object { $_.Problem -like 'not running*' -or $_.Problem -eq 'service not found' }).Count
    $warnCount = $problems.Count - $failCount

    $status = 'Pass'
    if ($failCount -gt 0) { $status = 'Fail' }
    elseif ($warnCount -gt 0) { $status = 'Warn' }

    if ($status -eq 'Pass') {
        $message = "All {0} configured service(s) running with expected start type." -f $entries.Count
    }
    else {
        $names = ($problems | ForEach-Object { $_.Service } | Select-Object -Unique) -join ', '
        $message = "{0} service issue(s): {1}." -f $problems.Count, $names
    }

    $details = [ordered]@{
        Configured = $entries.Count
        Services   = $perService
        Problems   = $problems
    }

    return New-PSDKCheckResult -Name 'Services' -Status $status -Message $message -Details $details
}
