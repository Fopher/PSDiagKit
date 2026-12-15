# PSDiagKit custom check discovery and invocation (M5).
# Pure ASCII, Windows PowerShell 5.1 compatible (verified on 7.x).

function script:Resolve-PSDKChecksPath {
    <#
    .SYNOPSIS
        Resolves the directory that custom check scripts are discovered from.
    .DESCRIPTION
        An explicit -Path wins over the config ChecksPath value. An empty
        config value falls back to %LOCALAPPDATA%\PSDiagKit\checks (see
        Resolve-PSDKDefaultPath). Returns '' when nothing can be resolved,
        so callers can treat it as "no custom checks configured".
    #>
    [OutputType([string])]
    param(
        [string]$Path = '',
        $Config = $null
    )

    if ($Path) { return $Path }

    if ($null -ne $Config) {
        $prop = $Config.PSObject.Properties['ChecksPath']
        if ($null -ne $prop -and $prop.Value) { return [string]$prop.Value }
    }

    try {
        return (Resolve-PSDKDefaultPath -DefaultChild 'checks')
    }
    catch {
        return ''
    }
}

function Find-PSDKCustomCheck {
    <#
    .SYNOPSIS
        Discovers custom check scripts under the configured ChecksPath.
    .DESCRIPTION
        Returns the full paths of top-level *.ps1 files, sorted by file
        name. The file name without its extension becomes the check name
        in results and reports. Custom checks are optional: a missing
        directory simply yields no scripts. Subdirectories are ignored so
        discovery stays predictable.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [string]$ChecksPath = '',
        $Config = $null
    )

    $dir = Resolve-PSDKChecksPath -Path $ChecksPath -Config $Config
    if (-not $dir) { return @() }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }

    $files = @(
        Get-ChildItem -LiteralPath $dir -Filter '*.ps1' -File -ErrorAction SilentlyContinue |
            Sort-Object Name |
            ForEach-Object { $_.FullName }
    )
    # Plain return (no comma wrapper): callers wrap with @() and the empty
    # case must enumerate to nothing, not to one empty-array item.
    return $files
}

function Invoke-PSDKCustomCheck {
    <#
    .SYNOPSIS
        Runs one custom check script and validates its result.
    .DESCRIPTION
        Dot-sources the script and passes the merged config via -Config.
        The dot-source runs in this function's scope, so anything the
        script defines is discarded when the call returns.
        The script must emit exactly one check result (see
        New-PSDKCheckResult). A broken script never throws and never
        blocks a run: a missing file, a dot-source error, zero output,
        multiple outputs, or an invalid result shape all become Skip
        results plus a warning. When the result does not set a Name, the
        file name without extension is used.
    .NOTES
        Dot-sourcing executes arbitrary code with the privileges of the
        caller, and no elevation is attempted. Only place scripts under
        ChecksPath that you would run yourself.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        $Config = $null
    )

    $checkName = [System.IO.Path]::GetFileNameWithoutExtension($Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Warning "PSDiagKit: custom check '$checkName' does not exist; skipping."
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message 'Custom check script does not exist.')
    }

    $output = $null
    $runFailed = $false
    $runError = ''
    try {
        $output = @( . $Path -Config $Config )
    }
    catch {
        $runFailed = $true
        $runError = $_.Exception.Message
    }

    if ($runFailed) {
        Write-Warning "PSDiagKit: custom check '$checkName' failed to run: $runError"
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message "Custom check script threw an exception: $runError")
    }

    if ($output.Count -eq 0) {
        Write-Warning "PSDiagKit: custom check '$checkName' produced no output; skipping."
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message 'Custom check script produced no result.')
    }

    if ($output.Count -gt 1) {
        Write-Warning "PSDiagKit: custom check '$checkName' produced $($output.Count) outputs; expected exactly one. Skipping."
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message 'Custom check script must emit exactly one result object.')
    }

    $result = $output[0]
    if (($result -isnot [pscustomobject]) -or ($null -eq $result.PSObject.Properties['Status'])) {
        Write-Warning "PSDiagKit: custom check '$checkName' returned an invalid result object; skipping."
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message 'Custom check script must return a check result (see New-PSDKCheckResult).')
    }

    if ($script:PSDKStatuses -notcontains [string]$result.Status) {
        Write-Warning "PSDiagKit: custom check '$checkName' returned unknown status '$($result.Status)'; skipping."
        return (New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message "Custom check script returned an unknown status: '$($result.Status)'.")
    }

    if ((-not $result.PSObject.Properties['Name']) -or (-not $result.Name)) {
        # Add-Member can fail on non-extensible objects; never let that
        # escape as an exception (the runner would turn it into a Fail).
        try {
            $result | Add-Member -NotePropertyName 'Name' -NotePropertyValue $checkName -Force
        }
        catch {
            # Truly non-extensible: keep the result as-is (empty Name)
            # rather than converting a working check into a failure.
            Write-Warning "PSDiagKit: custom check '$checkName' returned a non-extensible result object; accepting it without a Name field."
        }
    }

    return $result
}
