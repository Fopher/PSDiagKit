# PSDiagKit community example: redundant array (mirror / RAID-1) member health.
#
# Install: copy this file into your ChecksPath (default
# %LOCALAPPDATA%\PSDiagKit\checks). The file name without its extension
# becomes the check name in results and reports.
#
# This example needs no configuration. A script that does should declare
# param($Config) as its first line; the loader passes the merged config.
#
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

$checkName = 'Check-MirrorHealth'

# Get-PhysicalDisk ships with the Storage module. Some systems do not have
# it, and some controllers need elevation. Degrade to Skip, never Fail.
if (-not (Get-Command -Name 'Get-PhysicalDisk' -ErrorAction SilentlyContinue)) {
    New-PSDKCheckResult -Name $checkName -Status 'Skip' `
        -Message 'Get-PhysicalDisk unavailable (Storage module not installed); array health not verified.'
    return
}

try {
    $disks = @(Get-PhysicalDisk -ErrorAction Stop)
}
catch {
    New-PSDKCheckResult -Name $checkName -Status 'Skip' `
        -Message "Get-PhysicalDisk failed: $($_.Exception.Message) (array health may require elevation)."
    return
}

# Optional filter: narrow to the devices that back your mirror, for example
#   $disks = @($disks | Where-Object { $_.BusType -eq 'RAID' })
# For Storage Spaces, check Get-VirtualDisk instead and adapt the loop.

# Nothing to verify is a Skip, not a Pass: Pass means "verified healthy".
if ($disks.Count -eq 0) {
    New-PSDKCheckResult -Name $checkName -Status 'Skip' `
        -Message 'Get-PhysicalDisk reported no devices; array health not verified.'
    return
}

$failIssues = @()
$warnIssues = @()

foreach ($d in $disks) {
    $name = ''
    try { $name = [string]$d.FriendlyName } catch { $name = 'unknown disk' }
    $health = ''
    $operational = ''
    try { $health = [string]$d.HealthStatus } catch { $health = '' }
    try { $operational = [string]$d.OperationalStatus } catch { $operational = '' }

    if ($health -and $health -ne 'Healthy' -and $health -ne 'Unknown') {
        $failIssues += "$($name): health $health"
    }
    elseif ($health -eq 'Unknown' -or $operational -eq 'Warning') {
        $warnIssues += "$($name): health $health, operational $operational"
    }
}

if ($failIssues.Count -gt 0) {
    New-PSDKCheckResult -Name $checkName -Status 'Fail' `
        -Message "Array member problem(s): $($failIssues -join '; ')." `
        -Details ([ordered]@{ Failures = $failIssues; Warnings = $warnIssues })
}
elseif ($warnIssues.Count -gt 0) {
    New-PSDKCheckResult -Name $checkName -Status 'Warn' `
        -Message "Array health not fully reportable: $($warnIssues -join '; ')." `
        -Details ([ordered]@{ Warnings = $warnIssues })
}
else {
    New-PSDKCheckResult -Name $checkName -Status 'Pass' `
        -Message "All $($disks.Count) disk(s) report healthy status." `
        -Details ([ordered]@{ Disks = $disks.Count })
}
