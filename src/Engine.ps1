# PSDiagKit engine core: result model, config handling, check runner.
# Baseline: Windows PowerShell 5.1 compatible, pure ASCII.

$script:PSDKStatuses = @('Pass', 'Warn', 'Fail', 'Skip')

function New-PSDKCheckResult {
    <#
    .SYNOPSIS
        Creates a standardized check result object.
    .DESCRIPTION
        All PSDiagKit checks return objects from this factory so reports,
        logs, and notifiers can rely on a stable shape.
        Note: when a result flows through Invoke-PSDKCheckRun, the runner
        overwrites DurationMs with the measured wall-clock time of the
        invocation; the factory parameter matters only for standalone use.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Pass', 'Warn', 'Fail', 'Skip')][string]$Status,
        [string]$Message = '',
        $Details = $null,
        [double]$DurationMs = 0
    )

    [pscustomobject]@{
        Name        = $Name
        Status      = $Status
        Message     = $Message
        Details     = $Details
        DurationMs  = [math]::Round($DurationMs, 1)
        TimestampUtc = [datetime]::UtcNow
    }
}

function Resolve-PSDKDefaultPath {
    <#
    .SYNOPSIS
        Resolves a PSDiagKit data folder under the local application data directory.
    .DESCRIPTION
        All default paths live under %LOCALAPPDATA%\PSDiagKit (or
        %USERPROFILE%\PSDiagKit when LOCALAPPDATA is unavailable) to avoid
        collisions with other applications. An empty $DefaultChild returns
        the app root itself.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$DefaultChild,
        [string]$Override = ''
    )

    if ($Override) { return $Override }

    $root = $env:LOCALAPPDATA
    if (-not $root) { $root = $env:USERPROFILE }
    if (-not $root) {
        throw 'Cannot resolve PSDiagKit default paths: neither LOCALAPPDATA nor USERPROFILE is set.'
    }
    $appRoot = Join-Path $root 'PSDiagKit'
    if ([string]::IsNullOrEmpty($DefaultChild)) { return $appRoot }
    return (Join-Path $appRoot $DefaultChild)
}

function Get-PSDKDefaultConfig {
    <#
    .SYNOPSIS
        Returns the built-in default configuration. A zero-config run uses these values.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject]@{
        ChecksPath = ''
        Logs = [pscustomobject]@{
            Path          = ''
            RetentionDays = 30
        }
        Reports = [pscustomobject]@{
            Enabled = $false
            Format  = 'Html'
            Path    = ''
        }
        Checks = [pscustomobject]@{
            DiskHealth = [pscustomobject]@{
                Enabled              = $true
                FreeSpaceWarnPercent = 15
                FreeSpaceCritPercent = 5
                FreeSpaceWarnGB      = 5
                FreeSpaceCritGB      = 2
                ExcludedDrives       = @()
            }
            Services   = [pscustomobject]@{ Enabled = $true; Services = @() }
            EventLog   = [pscustomobject]@{
                Enabled        = $true
                Logs           = @('System', 'Application')
                WindowHours    = 24
                MaxErrors      = 0
                IgnoreEventIds = @()
            }
            Network     = [pscustomobject]@{
                Enabled       = $true
                PingTargets   = @()
                DnsNames      = @()
                PingTimeoutMs = 3000
            }
            Uptime      = [pscustomobject]@{
                Enabled                  = $true
                MaxUptimeDays            = 0
                DetectUnexpectedShutdown = $true
            }
        }
        Notifiers = @()
    }
}

function Merge-PSDKConfig {
    <#
    .SYNOPSIS
        Deep-merges user configuration over defaults. Unknown keys are kept but warned about.
    .DESCRIPTION
        Known object sections merge recursively. Arrays and scalars from the user
        configuration replace defaults entirely. Unknown top-level or nested keys
        produce a warning so typos surface, but user data is never silently dropped.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Defaults,
        [Parameter(Mandatory)][pscustomobject]$User,
        [string]$SectionPath = ''
    )

    $known = @{}
    foreach ($prop in $Defaults.PSObject.Properties) { $known[$prop.Name] = $true }

    $merged = [pscustomobject]@{}
    foreach ($prop in $Defaults.PSObject.Properties) {
        $defVal = $prop.Value
        $userProp = $User.PSObject.Properties[$prop.Name]
        if ($null -eq $userProp) {
            $merged | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $defVal
            continue
        }
        $userVal = $userProp.Value
        if (($defVal -is [pscustomobject]) -and ($userVal -is [pscustomobject])) {
            $childPath = if ($SectionPath) { "$SectionPath.$($prop.Name)" } else { $prop.Name }
            $merged | Add-Member -NotePropertyName $prop.Name -NotePropertyValue (Merge-PSDKConfig -Defaults $defVal -User $userVal -SectionPath $childPath)
        }
        else {
            $merged | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $userVal
        }
    }

    foreach ($prop in $User.PSObject.Properties) {
        if (-not $known[$prop.Name]) {
            $where = if ($SectionPath) { "section '$SectionPath'" } else { 'root config' }
            Write-Warning "PSDiagKit: unknown key '$($prop.Name)' in $where; value kept but ignored by the engine. Check for typos."
            $merged | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value -Force
        }
    }

    return $merged
}

function Set-PSDKConfig {
    <#
    .SYNOPSIS
        Loads a PSDiagKit config file (or raw object) and merges it over defaults.
    .DESCRIPTION
        Returns the effective configuration. Missing file means defaults.
        Malformed JSON is a terminating error: a broken config should not
        silently downgrade monitoring to defaults.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Path = '',
        $InputObject = $null
    )

    $defaults = Get-PSDKDefaultConfig

    if ($null -ne $InputObject) {
        if ($InputObject -isnot [pscustomobject]) {
            throw "PSDiagKit: config input must be a JSON object, got $($InputObject.GetType().Name)."
        }
        return (Merge-PSDKConfig -Defaults $defaults -User $InputObject)
    }

    if (-not $Path) {
        $Path = Join-Path (Resolve-PSDKDefaultPath -DefaultChild '') 'config.json'
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        return $defaults
    }

    $raw = Get-Content -LiteralPath $Path -Raw
    if (-not $raw.Trim()) {
        Write-Warning "PSDiagKit: config file '$Path' is empty; using defaults."
        return $defaults
    }

    try {
        $user = $raw | ConvertFrom-Json
    }
    catch {
        throw "PSDiagKit: config file '$Path' is not valid JSON: $($_.Exception.Message)"
    }

    if ($user -isnot [pscustomobject]) {
        throw "PSDiagKit: config file '$Path' must contain a single JSON object."
    }

    return (Merge-PSDKConfig -Defaults $defaults -User $user)
}

function Invoke-PSDKCheckRun {
    <#
    .SYNOPSIS
        Runs a set of check definitions and collects results. Never throws mid-run.
    .DESCRIPTION
        CheckDefinition is a hashtable mapping check name to a scriptblock.
        Each scriptblock receives -Config and must return a CheckResult
        (see New-PSDKCheckResult). A check that throws becomes a Fail result;
        a check returning nothing becomes a Skip result. The run continues either way.
        Results are emitted one per check; wrap the call in @() to collect them.
        A definition value may also be the string 'Missing:<FunctionName>', which
        produces a Skip result without invoking anything (used when a check
        function is not loaded).
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][hashtable]$CheckDefinition,
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $results = @()
    foreach ($name in ($CheckDefinition.Keys | Sort-Object)) {
        $entry = $CheckDefinition[$name]

        if ($entry -is [string] -and $entry.StartsWith('Missing:')) {
            $funcName = $entry.Substring(8)
            $results += New-PSDKCheckResult -Name $name -Status 'Skip' -Message "Check function '$funcName' is not loaded."
            continue
        }

        $sw = [system.diagnostics.stopwatch]::StartNew()
        try {
            $result = & $entry -Config $Config
            $sw.Stop()
            if ($null -eq $result) {
                $results += New-PSDKCheckResult -Name $name -Status 'Skip' -Message 'Check returned no result.'
            }
            elseif ($result -isnot [pscustomobject] -or $result.PSObject.Properties['Status'] -eq $null) {
                $results += New-PSDKCheckResult -Name $name -Status 'Fail' -Message 'Check returned an invalid result object.'
            }
            else {
                # Metadata fill can fail on result objects that reject
                # new members; accept the result as-is in that case
                # rather than turning a working check into a Fail via
                # the catch below.
                try {
                    if (-not $result.PSObject.Properties['Name']) {
                        $result | Add-Member -NotePropertyName 'Name' -NotePropertyValue $name -Force
                    }
                    # The runner owns DurationMs: wall-clock time of the invocation,
                    # even when the factory default of 0 is present.
                    if ($result.PSObject.Properties['DurationMs']) {
                        $result.DurationMs = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
                    }
                    else {
                        $result | Add-Member -NotePropertyName 'DurationMs' -NotePropertyValue ([math]::Round($sw.Elapsed.TotalMilliseconds, 1)) -Force
                    }
                }
                catch {
                    Write-Verbose "PSDiagKit: could not fill Name/DurationMs on the result for check '$name': $($_.Exception.Message)"
                }
                $results += $result
            }
        }
        catch {
            $sw.Stop()
            $results += New-PSDKCheckResult -Name $name -Status 'Fail' -Message "Check threw an exception: $($_.Exception.Message)"
        }
    }

    # Emit one result object per check (natural pipeline enumeration).
    # Do NOT comma-wrap here: callers normalize with @(), and @(function
    # output) double-wraps a comma-returned array into a single element.
    return $results
}

function script:Get-PSDKCheckSection {
    <#
    .SYNOPSIS
        Returns the config section for a built-in check, or an empty object.
    .DESCRIPTION
        Built-in checks receive the full merged config and read their own
        section. This helper keeps that defensive: a missing or malformed
        section yields an empty pscustomobject so callers fall back to their
        own defaults instead of throwing.
    #>
    [OutputType([pscustomobject])]
    param(
        $Config,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -ne $Config) {
        $checksProp = $Config.PSObject.Properties['Checks']
        if ($null -ne $checksProp -and $null -ne $checksProp.Value) {
            $sectionProp = $checksProp.Value.PSObject.Properties[$Name]
            if ($null -ne $sectionProp -and $sectionProp.Value -is [pscustomobject]) {
                return $sectionProp.Value
            }
        }
    }
    return [pscustomobject]@{}
}

function script:Get-PSDKSectionValue {
    <#
    .SYNOPSIS
        Reads one property from a check section with a default fallback.
    .DESCRIPTION
        Guards against missing keys, null values, and wrong-typed values
        coming from hand-edited JSON. Returns $Default when the key is absent
        or the value is null; type coercion is left to the caller.
    #>
    param(
        [pscustomobject]$Section,
        [Parameter(Mandatory)][string]$Name,
        $Default = $null
    )

    if ($null -eq $Section) { return $Default }
    $prop = $Section.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    return $prop.Value
}

function Get-PSDKCheckDefinition {
    <#
    .SYNOPSIS
        Builds the enabled-check definition table from configuration and loaded check functions.
    .DESCRIPTION
        Each config Checks section key maps to a function named Test-PSDK<Section>.
        Built-in checks live in the module; user checks are discovered from
        ChecksPath (see CustomChecks.ps1): every top-level *.ps1 file becomes
        a check named after the file, and custom checks run even when the
        config has no Checks section. An enabled built-in check name wins a
        collision with a custom script of the same name, which is then
        skipped with a warning; a disabled built-in frees its name.
        A missing built-in function maps to a 'Missing:<name>' sentinel string
        that the runner turns into a Skip result rather than an error.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Config
    )

    $definition = @{}
    $checksSection = $Config.PSObject.Properties['Checks']
    if ($null -ne $checksSection -and $null -ne $checksSection.Value) {
        foreach ($prop in $checksSection.Value.PSObject.Properties) {
            $sectionConfig = $prop.Value
            if (($sectionConfig -isnot [pscustomobject]) -or (-not $sectionConfig.PSObject.Properties['Enabled'])) {
                continue
            }
            if (-not $sectionConfig.Enabled) { continue }

            $funcName = "Test-PSDK$($prop.Name)"
            $cmd = Get-Command -Name $funcName -ErrorAction SilentlyContinue
            if ($null -eq $cmd) {
                $definition[$prop.Name] = "Missing:$funcName"
                continue
            }
            $definition[$prop.Name] = $cmd.ScriptBlock
        }
    }

    # Custom checks (M5): every discovered script becomes a check entry.
    # The scriptblock is closure-bound so each entry keeps its own path.
    foreach ($scriptPath in @(Find-PSDKCustomCheck -Config $Config)) {
        $checkName = [System.IO.Path]::GetFileNameWithoutExtension($scriptPath)
        if ($definition.ContainsKey($checkName)) {
            Write-Warning "PSDiagKit: custom check '$checkName' collides with an existing check name; the custom script will not run."
            continue
        }
        $boundPath = $scriptPath
        $definition[$checkName] = {
            param($Config)
            Invoke-PSDKCustomCheck -Path $boundPath -Config $Config
        }.GetNewClosure()
    }

    return $definition
}

function Invoke-PSDKCheck {
    <#
    .SYNOPSIS
        Runs all enabled PSDiagKit checks, logs results, optionally exports
        a report, and alerts configured notifiers.
    .DESCRIPTION
        Entry point for manual and scheduled runs. Pipeline per run:
        checks -> JSON-lines log (plus retention prune) -> report -> alert.
        The report step runs only when Reports.Enabled is true in config
        or -Report is given for a one-off export. The alert step is
        delegated to Send-PSDKAlert, which sends only when at least one
        check is Warn or Fail (unless -ForceAlert). Side effects are the
        log file, the report files, and any notifications; the check
        results are returned to the caller (one result object per check;
        wrap the call in @() to collect them).
    .EXAMPLE
        Invoke-PSDKCheck
    .EXAMPLE
        Invoke-PSDKCheck -ConfigPath 'D:\psdiagkit\config.json' -Report -ForceAlert
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [string]$ConfigPath = '',
        [pscustomobject]$Config,
        [switch]$Report,
        [switch]$ForceAlert,
        [string]$AlertTitle = ''
    )

    if ($null -eq $Config) {
        $Config = Set-PSDKConfig -Path $ConfigPath
    }

    $definition = Get-PSDKCheckDefinition -Config $Config
    if ($definition.Count -eq 0) {
        Write-Warning 'PSDiagKit: no enabled checks found in configuration.'
        return
    }

    $results = @(Invoke-PSDKCheckRun -CheckDefinition $definition -Config $Config)

    # Step 2: JSON-lines log plus retention prune. Logging is unconditional:
    # a monitoring run without a history is of little use. A broken log
    # path warns but never blocks the report and alert steps.
    try {
        $null = Write-PSDKLog -Results $results -Config $Config
        $null = Update-PSDKLogRetention -Config $Config
    }
    catch {
        Write-Warning "PSDiagKit: logging failed: $($_.Exception.Message)"
    }

    # Step 3: report (opt-in via config, or -Report for a one-off export).
    $reportEnabled = $Report.IsPresent
    $reportFormat = 'Html'
    $reportsProp = $Config.PSObject.Properties['Reports']
    if ($null -ne $reportsProp -and $null -ne $reportsProp.Value) {
        $reportsConfig = $reportsProp.Value
        if (($reportsConfig -is [pscustomobject]) -and $reportsConfig.PSObject.Properties['Enabled'] -and $reportsConfig.Enabled) {
            $reportEnabled = $true
        }
        if ($reportsConfig -is [pscustomobject]) {
            $formatProp = $reportsConfig.PSObject.Properties['Format']
            if ($null -ne $formatProp -and $formatProp.Value) { $reportFormat = [string]$formatProp.Value }
        }
    }
    if ($reportEnabled -and @($results).Count -gt 0) {
        if ($reportFormat -notin @('Html', 'Markdown', 'Both')) {
            Write-Warning "PSDiagKit: unknown Reports.Format '$reportFormat'; using 'Html'."
            $reportFormat = 'Html'
        }
        # A report failure (bad path, full disk) warns but never blocks
        # the alert step, so an unattended run keeps its notification.
        try {
            $null = Export-PSDKReport -Results $results -Config $Config -Format $reportFormat
        }
        catch {
            Write-Warning "PSDiagKit: report export failed: $($_.Exception.Message)"
        }
    }

    # Step 4: alert. Send-PSDKAlert applies the Warn/Fail gate itself and
    # never throws, so a broken notifier cannot break the run.
    $null = Send-PSDKAlert -Results $results -Config $Config -Title $AlertTitle -Force:$ForceAlert

    return $results
}