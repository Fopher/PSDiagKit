# PSDiagKit logging: JSON-lines result log with day-based retention.
# Baseline: Windows PowerShell 5.1 compatible, pure ASCII.

function script:Get-PSDKLogDirectory {
    param(
        [pscustomobject]$Config,
        [string]$LogDirectory = ''
    )

    if ($LogDirectory) { return $LogDirectory }

    $cfgPath = ''
    if ($Config -and $Config.PSObject.Properties['Logs'] -and $Config.Logs.PSObject.Properties['Path']) {
        $cfgPath = [string]$Config.Logs.Path
    }
    if ($cfgPath) { return $cfgPath }

    return (Resolve-PSDKDefaultPath -DefaultChild 'logs')
}

function Write-PSDKLog {
    <#
    .SYNOPSIS
        Appends check results to the daily JSON-lines log file.
    .DESCRIPTION
        Writes one compact JSON object per result to psdk-<yyyyMMdd>.jsonl
        (UTC date) under the configured log directory. Files are UTF-8
        without BOM. Daily rotation keeps retention pruning simple.
        Returns the log file path, or $null when there is nothing to write.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [pscustomobject]$Config,
        [string]$LogDirectory = ''
    )

    if (@($Results).Count -eq 0) { return $null }

    $dir = Get-PSDKLogDirectory -Config $Config -LogDirectory $LogDirectory
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $day = [datetime]::UtcNow.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
    $file = Join-Path $dir "psdk-$day.jsonl"
    $encoding = New-Object System.Text.UTF8Encoding($false)
    foreach ($result in @($Results)) {
        $json = $result | ConvertTo-Json -Depth 6 -Compress
        [System.IO.File]::AppendAllText($file, $json + [Environment]::NewLine, $encoding)
    }

    return $file
}

function Update-PSDKLogRetention {
    <#
    .SYNOPSIS
        Deletes PSDiagKit daily log files older than the retention window.
    .DESCRIPTION
        Removes psdk-*.jsonl files whose last write time is older than
        RetentionDays (config value or parameter). RetentionDays of 0 or
        less disables pruning. Returns the number of files removed.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [pscustomobject]$Config,
        [string]$LogDirectory = '',
        [int]$RetentionDays = -1
    )

    if ($RetentionDays -lt 0) {
        $RetentionDays = 30
        if ($Config -and $Config.PSObject.Properties['Logs'] -and $Config.Logs.PSObject.Properties['RetentionDays']) {
            $RetentionDays = [int]$Config.Logs.RetentionDays
        }
    }
    if ($RetentionDays -le 0) { return 0 }

    $dir = Get-PSDKLogDirectory -Config $Config -LogDirectory $LogDirectory
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }

    $cutoff = [datetime]::UtcNow.AddDays(-$RetentionDays)
    $removed = 0
    Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -like 'psdk-*.jsonl' } | ForEach-Object {
        if ($_.LastWriteTimeUtc -lt $cutoff) {
            Remove-Item -LiteralPath $_.FullName
            $removed++
        }
    }

    return $removed
}