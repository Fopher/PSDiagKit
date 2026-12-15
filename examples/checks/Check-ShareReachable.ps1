# PSDiagKit community example: backup share reachability.
#
# Install: copy this file into your ChecksPath (default
# %LOCALAPPDATA%\PSDiagKit\checks), then edit $SharePath below to point at
# the share you rely on. The file name without its extension becomes the
# check name in results and reports.
#
# This example is configured by editing $SharePath below. A script that
# reads config.json instead should declare param($Config) as its first
# line; the loader passes the merged config.
#
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

# EDIT ME: set this to the UNC path of the share that must stay
# reachable, for example '\\fileserver\backups'. Until you edit it the
# check degrades to Skip instead of alerting red on every run.
$SharePath = ''

$checkName = 'Check-ShareReachable'

if (-not $SharePath -or $SharePath -notlike '\\*') {
    New-PSDKCheckResult -Name $checkName -Status 'Skip' `
        -Message 'Share path is not configured; edit Check-ShareReachable.ps1 first.'
    return
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$reachable = $false
$failure = ''
try {
    $reachable = Test-Path -LiteralPath $SharePath -PathType Container -ErrorAction Stop
}
catch {
    $failure = $_.Exception.Message
}
$sw.Stop()

if ($reachable) {
    New-PSDKCheckResult -Name $checkName -Status 'Pass' `
        -Message "Share reachable in $($sw.ElapsedMilliseconds) ms." `
        -Details ([ordered]@{ Share = $SharePath; ElapsedMs = $sw.ElapsedMilliseconds })
}
else {
    # An unreachable backup share is exactly what this check exists to
    # catch, so it fails rather than degrades. Transient network blips
    # will show up as failures; tighten the schedule if that is noisy.
    $detail = 'path not accessible'
    if ($failure) { $detail = "probe error: $failure" }
    New-PSDKCheckResult -Name $checkName -Status 'Fail' `
        -Message "Share '$SharePath' is not reachable ($detail)." `
        -Details ([ordered]@{ Share = $SharePath; Detail = $detail })
}
