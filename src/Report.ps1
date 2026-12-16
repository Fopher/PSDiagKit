# PSDiagKit reporting: Markdown and self-contained HTML renderers.
# All dynamic text is escaped: HTML entities everywhere, pipes and
# newlines additionally neutralized for Markdown table cells.
# Baseline: Windows PowerShell 5.1 compatible, pure ASCII.

function script:Format-PSDKText {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text -replace "`r`n", ' '
    $t = $t -replace "`n", ' '
    $t = $t -replace "`r", ' '
    return [System.Net.WebUtility]::HtmlEncode($t)
}

function script:Format-PSDKCell {
    param([string]$Text)
    $t = Format-PSDKText -Text $Text
    return ($t -replace '\|', '\|')
}

function script:Get-PSDKStatusCounts {
    param([object[]]$Results)
    $counts = [ordered]@{ Pass = 0; Warn = 0; Fail = 0; Skip = 0 }
    foreach ($r in @($Results)) {
        $status = [string]$r.Status
        if ($counts.Contains($status)) {
            $counts[$status] = $counts[$status] + 1
        }
        else {
            if (-not $counts.Contains('Other')) { $counts['Other'] = 0 }
            $counts['Other'] = $counts['Other'] + 1
        }
    }
    return $counts
}

function ConvertTo-PSDKMarkdown {
    <#
    .SYNOPSIS
        Renders check results as a Markdown health report.
    .DESCRIPTION
        Summary table plus one row per check. Non-Pass checks include a
        compact JSON details block for troubleshooting.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$Title = 'PSDiagKit Health Report'
    )

    $counts = Get-PSDKStatusCounts -Results $Results
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# $Title")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine(("Generated: {0:u} UTC on {1}" -f [datetime]::UtcNow, [System.Environment]::MachineName))
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('## Summary')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('| Status | Count |')
    [void]$sb.AppendLine('| --- | --- |')
    foreach ($key in $counts.Keys) {
        [void]$sb.AppendLine("| $key | $($counts[$key]) |")
    }
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('## Checks')
    [void]$sb.AppendLine()
    [void]$sb.AppendLine('| Check | Status | Duration (ms) | Message |')
    [void]$sb.AppendLine('| --- | --- | --- | --- |')
    foreach ($r in @($Results)) {
        $cell = Format-PSDKCell -Text ([string]$r.Message)
        $statusCell = Format-PSDKCell -Text ([string]$r.Status)
        $durationCell = Format-PSDKCell -Text ([string]$r.DurationMs)
        [void]$sb.AppendLine("| $(Format-PSDKCell -Text ([string]$r.Name)) | $statusCell | $durationCell | $cell |")
    }

    foreach ($r in @($Results)) {
        if ([string]$r.Status -eq 'Pass') { continue }
        if ($null -eq $r.Details) { continue }
        $detailsJson = $r.Details | ConvertTo-Json -Depth 6 -Compress
        [void]$sb.AppendLine()
        [void]$sb.AppendLine("### Details: $(Format-PSDKText -Text ([string]$r.Name))")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('```json')
        [void]$sb.AppendLine([string]$detailsJson)
        [void]$sb.AppendLine('```')
    }

    return $sb.ToString()
}

function ConvertTo-PSDKHtml {
    <#
    .SYNOPSIS
        Renders check results as a self-contained HTML health report.
    .DESCRIPTION
        Single file with inline CSS, no external assets. Status badges are
        color-coded; all dynamic text is HTML-encoded.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [string]$Title = 'PSDiagKit Health Report'
    )

    $counts = Get-PSDKStatusCounts -Results $Results
    $safeTitle = Format-PSDKText -Text $Title
    $generated = ('{0:u} UTC on {1}' -f [datetime]::UtcNow, [System.Environment]::MachineName)

    $rows = New-Object System.Text.StringBuilder
    foreach ($r in @($Results)) {
        $status = [string]$r.Status
        $name = Format-PSDKText -Text ([string]$r.Name)
        $message = Format-PSDKText -Text ([string]$r.Message)
        $safeStatus = Format-PSDKText -Text $status
        $duration = Format-PSDKText -Text ([string]$r.DurationMs)
        # Only known statuses may become CSS class names; anything else is
        # rendered as encoded text with a plain badge.
        if ($status -in @('Pass', 'Warn', 'Fail', 'Skip')) { $badgeClass = "badge $status" }
        else { $badgeClass = 'badge' }
        [void]$rows.AppendLine('<tr>')
        [void]$rows.AppendLine("<td>$name</td><td><span class=""$badgeClass"">$safeStatus</span></td>")
        [void]$rows.AppendLine("<td class=""num"">$duration</td><td>$message</td>")
        [void]$rows.AppendLine('</tr>')
        if ($status -ne 'Pass' -and $null -ne $r.Details) {
            # Compressed JSON matches the Markdown renderer and keeps the
            # details row compact; the pre CSS wraps long lines.
            $detailsJson = Format-PSDKText -Text ([string]($r.Details | ConvertTo-Json -Depth 6 -Compress))
            [void]$rows.AppendLine("<tr class=""details""><td></td><td colspan=""3""><pre>$detailsJson</pre></td></tr>")
        }
    }

    $cards = New-Object System.Text.StringBuilder
    foreach ($key in $counts.Keys) {
        [void]$cards.AppendLine("<div class=""card $key""><span class=""cardnum"">$($counts[$key])</span> $key</div>")
    }

    return @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>$safeTitle</title>
<style>
body { font-family: 'Segoe UI', Arial, sans-serif; margin: 2rem; background: #f5f6f8; color: #222; }
h1 { font-size: 1.4rem; }
.meta { color: #667; font-size: 0.9rem; }
.cards { margin: 1rem 0; }
.card { display: inline-block; padding: 0.5rem 1rem; margin-right: 0.5rem; border-radius: 6px; background: #fff; border: 1px solid #ddd; }
.cardnum { font-weight: bold; margin-right: 0.4rem; }
.card.Pass .cardnum { color: #1a7f37; }
.card.Warn .cardnum { color: #9a6700; }
.card.Fail .cardnum { color: #c62828; }
.card.Skip .cardnum { color: #57606a; }
.card.Other .cardnum { color: #6b7280; }
table { border-collapse: collapse; width: 100%; background: #fff; }
th, td { border: 1px solid #ddd; padding: 0.45rem 0.6rem; text-align: left; font-size: 0.92rem; }
th { background: #eef1f4; }
td.num { text-align: right; white-space: nowrap; }
.badge { padding: 0.1rem 0.5rem; border-radius: 10px; font-size: 0.82rem; font-weight: 600; }
.badge.Pass { background: #dcfce7; color: #1a7f37; }
.badge.Warn { background: #fef3c7; color: #9a6700; }
.badge.Fail { background: #fee2e2; color: #c62828; }
.badge.Skip { background: #e5e7eb; color: #57606a; }
tr.details td { background: #fafbfc; }
pre { white-space: pre-wrap; word-break: break-word; margin: 0.2rem 0; font-size: 0.82rem; }
</style>
</head>
<body>
<h1>$safeTitle</h1>
<p class="meta">$generated</p>
<div class="cards">
$($cards.ToString())
</div>
<table>
<thead><tr><th>Check</th><th>Status</th><th>Duration (ms)</th><th>Message</th></tr></thead>
<tbody>
$($rows.ToString())
</tbody>
</table>
</body>
</html>
"@
}

function Export-PSDKReport {
    <#
    .SYNOPSIS
        Writes a health report to disk in HTML, Markdown, or both formats.
    .DESCRIPTION
        Default output directory is the configured reports path (or
        %LOCALAPPDATA%\PSDiagKit\reports). With -Format Both and an
        explicit -Path, two files are written beside each other with
        .html and -markdown.md suffixes. A bare filename in -Path resolves
        against the current directory. Files are UTF-8 without BOM.
        Returns the written file paths.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Results,
        [pscustomobject]$Config,
        [ValidateSet('Html', 'Markdown', 'Both')]
        [string]$Format = 'Html',
        [string]$Path = '',
        [string]$Title = 'PSDiagKit Health Report'
    )

    $dir = ''
    if ($Config -and $Config.PSObject.Properties['Reports'] -and $Config.Reports.PSObject.Properties['Path'] -and $Config.Reports.Path) {
        $dir = [string]$Config.Reports.Path
    }
    if (-not $dir) { $dir = Resolve-PSDKDefaultPath -DefaultChild 'reports' }

    $encoding = New-Object System.Text.UTF8Encoding($false)
    $written = @()

    if ($Path) {
        $parent = Split-Path -Parent $Path
        if (-not $parent) { $parent = $PWD.Path }
        $dir = $parent
        $base = [System.IO.Path]::GetFileNameWithoutExtension($Path)
    }
    else {
        $stamp = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
        $base = "psdk-report-$stamp"
        # Avoid silent same-second overwrites.
        $n = 1
        while ((Test-Path -LiteralPath (Join-Path $dir "$base.html")) -or
               (Test-Path -LiteralPath (Join-Path $dir "$base-markdown.md"))) {
            $base = "psdk-report-$stamp-$n"
            $n++
        }
    }

    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    if ($Format -in @('Html', 'Both')) {
        $file = Join-Path $dir "$base.html"
        $html = ConvertTo-PSDKHtml -Results $Results -Title $Title
        [System.IO.File]::WriteAllText($file, $html, $encoding)
        $written += $file
    }
    if ($Format -in @('Markdown', 'Both')) {
        $file = Join-Path $dir "$base-markdown.md"
        $md = ConvertTo-PSDKMarkdown -Results $Results -Title $Title
        [System.IO.File]::WriteAllText($file, $md, $encoding)
        $written += $file
    }

    return ,$written
}