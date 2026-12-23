# PSDiagKit GUI: Show-PSDKGui WPF hosting plus GUI helper logic.
# Baseline: Windows PowerShell 5.1 compatible, pure ASCII.
#
# WPF assemblies load lazily inside Show-PSDKGui only. Module import must
# never touch WPF: import stays engine-only, so the module remains safe to
# load on any host and a missing or broken GUI errors at launch, never at
# import.

# Captured at dot-source time so the GUI resolves its XAML definition and
# the module manifest from the module folder, whether the module is loaded
# from the repository clone or from an installed copy.
$script:PSDKGuiSrcDir = $PSScriptRoot
$script:PSDKGuiModuleRoot = Split-Path -Parent $PSScriptRoot

function script:Get-PSDKGuiXamlPath {
    # Path of the WPF window definition shipped beside this script.
    return (Join-Path $script:PSDKGuiSrcDir 'GuiWindow.xaml')
}

function script:Get-PSDKGuiManifestPath {
    # Path of the module manifest at the module root. Background runs
    # re-import from this deterministic path (Run Now orchestration).
    return (Join-Path $script:PSDKGuiModuleRoot 'PSDiagKit.psd1')
}

# Consecutive-result gap (seconds) above which a new run starts when
# clustering JSONL log lines. One Invoke-PSDKCheck run writes its results
# back to back, so gaps inside a run are check durations; a larger gap
# means the next run. Clusters never merge across daily files. A run
# crossing midnight UTC splits across two files; accepted for v0.2.
$script:PSDKGuiRunGapSeconds = 600

function script:Get-PSDKGuiConfigPath {
    # Effective config path, resolved exactly like Set-PSDKConfig's default
    # (<app root>\config.json). The file may not exist yet; callers treat a
    # missing file as "use defaults", matching CLI behavior.
    return (Join-Path (Resolve-PSDKDefaultPath -DefaultChild '') 'config.json')
}

function script:Read-PSDKGuiLogFile {
    # Parses one psdk-*.jsonl daily log defensively. Returns
    # @{ Results = @(); MalformedLines = 0 }. Each valid result is a
    # pscustomobject with the six Write-PSDKLog fields (Name, Status,
    # Message, Details, DurationMs, TimestampUtc as UTC [datetime]).
    # Bad JSON, missing fields, or unparseable timestamps count as
    # malformed and are skipped; the dashboard surfaces the count.
    param(
        [Parameter(Mandatory)][string]$Path
    )
    $results = @()
    $malformed = 0
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Results = $results; MalformedLines = $malformed }
    }
    $lines = @()
    try {
        $lines = @([System.IO.File]::ReadAllLines($Path))
    }
    catch {
        # A concurrent Write-PSDKLog append can hold the file open
        # (FileShare.Read); degrade to "no results from this file" rather
        # than failing GUI startup over a transient lock.
        return [pscustomobject]@{ Results = $results; MalformedLines = $malformed }
    }
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $obj = $null
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { $obj = $null }
        if ($null -eq $obj) { $malformed++; continue }
        $name = ''
        $status = ''
        try {
            $name = [string]$obj.Name
            $status = [string]$obj.Status
        }
        catch { $malformed++; continue }
        if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($status)) {
            $malformed++
            continue
        }
        # TimestampUtc arrives in one of two shapes depending on the host
        # that wrote the log (verified by probe on 5.1 and 7.x):
        #   PS 5.1 writer: ConvertTo-Json emits /Date(epoch_ms)/ and its
        #     ConvertFrom-Json deserializes that back into a [datetime].
        #   PS 7.x writer: ConvertTo-Json emits an ISO 8601 string.
        # The writer only ever stores [datetime]::UtcNow values, so an
        # unkinded (Unspecified) stamp can only mean a UTC wall clock.
        $stamp = $null
        $rawStamp = $obj.TimestampUtc
        if ($rawStamp -is [datetime]) {
            if ($rawStamp.Kind -eq [System.DateTimeKind]::Utc) { $stamp = $rawStamp }
            elseif ($rawStamp.Kind -eq [System.DateTimeKind]::Local) { $stamp = $rawStamp.ToUniversalTime() }
            else { $stamp = [datetime]::SpecifyKind($rawStamp, [System.DateTimeKind]::Utc) }
        }
        elseif ($null -ne $rawStamp -and -not [string]::IsNullOrWhiteSpace([string]$rawStamp)) {
            try {
                $parsed = [datetime]::Parse(
                    [string]$rawStamp,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::RoundtripKind)
                if ($parsed.Kind -eq [System.DateTimeKind]::Utc) { $stamp = $parsed }
                elseif ($parsed.Kind -eq [System.DateTimeKind]::Local) { $stamp = $parsed.ToUniversalTime() }
                else { $stamp = [datetime]::SpecifyKind($parsed, [System.DateTimeKind]::Utc) }
            }
            catch { $stamp = $null }
        }
        if ($null -eq $stamp) { $malformed++; continue }
        $duration = 0.0
        try { $duration = [double]$obj.DurationMs } catch { $duration = 0.0 }
        $message = ''
        if ($null -ne $obj.Message) { $message = [string]$obj.Message }
        $results += [pscustomobject]@{
            Name         = $name
            Status       = $status
            Message      = $message
            Details      = $obj.Details
            DurationMs   = $duration
            TimestampUtc = $stamp
        }
    }
    return [pscustomobject]@{ Results = $results; MalformedLines = $malformed }
}

function script:New-PSDKGuiRunFromCluster {
    # Builds one run object from a time-ordered cluster of results.
    param(
        [Parameter(Mandatory)][object[]]$Results,
        [string]$SourceFile = ''
    )
    $sorted = @($Results | Sort-Object -Property TimestampUtc)
    return [pscustomobject]@{
        Results     = $sorted
        StartedUtc  = $sorted[0].TimestampUtc
        FinishedUtc = $sorted[$sorted.Count - 1].TimestampUtc
        SourceFile  = $SourceFile
    }
}

function script:Get-PSDKGuiRunHistory {
    # Discovers and parses every daily log file under the log directory,
    # clustering lines into runs. Returns
    # @{ Runs = @() ordered oldest to newest by StartedUtc; MalformedLines = 0; ExaminedFiles = 0 }.
    # Empty or missing directory yields zero runs and zero malformed lines.
    param(
        [string]$LogDirectory = ''
    )
    $runs = @()
    $malformedTotal = 0
    $examined = 0
    if (-not $LogDirectory) { $LogDirectory = Get-PSDKLogDirectory -Config $null }
    if (-not (Test-Path -LiteralPath $LogDirectory -PathType Container)) {
        return [pscustomobject]@{ Runs = $runs; MalformedLines = $malformedTotal; ExaminedFiles = $examined }
    }
    $files = @(Get-ChildItem -LiteralPath $LogDirectory -Filter 'psdk-*.jsonl' -File |
        Sort-Object -Property Name)
    foreach ($file in $files) {
        $examined++
        $parsed = Read-PSDKGuiLogFile -Path $file.FullName
        $malformedTotal += $parsed.MalformedLines
        $valid = @($parsed.Results | Sort-Object -Property TimestampUtc)
        if ($valid.Count -eq 0) { continue }
        $cluster = @($valid[0])
        foreach ($item in @($valid | Select-Object -Skip 1)) {
            $gap = ($item.TimestampUtc - $cluster[$cluster.Count - 1].TimestampUtc).TotalSeconds
            if ($gap -gt $script:PSDKGuiRunGapSeconds) {
                $runs += ,(New-PSDKGuiRunFromCluster -Results $cluster -SourceFile $file.FullName)
                $cluster = @($item)
            }
            else {
                $cluster += $item
            }
        }
        $runs += ,(New-PSDKGuiRunFromCluster -Results $cluster -SourceFile $file.FullName)
    }
    $runs = @($runs | Sort-Object -Property StartedUtc)
    return [pscustomobject]@{ Runs = $runs; MalformedLines = $malformedTotal; ExaminedFiles = $examined }
}

function script:Get-PSDKGuiLatestRun {
    # Latest recorded run plus the discovery context the dashboard needs.
    # Every daily file is read and runs are sorted by start time, so today's
    # file wins when it has valid runs and the newest older file is used
    # otherwise (the plan's "today's log file, else newest").
    # Returns @{ History = <history object>; Run = <run object or $null> }.
    param(
        [string]$LogDirectory = ''
    )
    $history = Get-PSDKGuiRunHistory -LogDirectory $LogDirectory
    $run = $null
    if (@($history.Runs).Count -gt 0) { $run = $history.Runs[$history.Runs.Count - 1] }
    return [pscustomobject]@{ History = $history; Run = $run }
}

function script:Get-PSDKGuiLatestReport {
    # Newest report file under the effective reports directory, or $null.
    # Report names carry a UTC stamp (psdk-report-<yyyyMMdd-HHmmss>...), so
    # name sorting is chronological across distinct stamps. Same-second
    # collision suffixes (-1, -2, ...) only order approximately under
    # string sort ('-1.html' sorts before '.html'; 10+ collisions misorder
    # numerically); impact is negligible and the pick stays deterministic.
    # Mirrors Export-PSDKReport's directory resolution.
    param(
        [pscustomobject]$Config
    )
    $dir = ''
    if ($Config -and $Config.PSObject.Properties['Reports'] -and
        $Config.Reports.PSObject.Properties['Path']) {
        $dir = [string]$Config.Reports.Path
    }
    if (-not $dir) { $dir = Resolve-PSDKDefaultPath -DefaultChild 'reports' }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $dir -Filter 'psdk-report-*' -File |
        Sort-Object -Property Name)
    if ($files.Count -eq 0) { return $null }
    return $files[$files.Count - 1].FullName
}

function script:ConvertTo-PSDKGuiResultRows {
    # Shapes run results into flat binding rows for the dashboard. Values
    # are primitives (Details becomes compact JSON) so rows are safe to
    # carry across runspaces; the UI thread adds display fields later.
    param(
        [AllowEmptyCollection()][object[]]$Results = @()
    )
    $rows = @()
    foreach ($r in @($Results)) {
        $detailsJson = ''
        if ($null -ne $r.Details) {
            $detailsJson = [string]($r.Details | ConvertTo-Json -Depth 6 -Compress)
        }
        $duration = 0.0
        try { $duration = [double]$r.DurationMs } catch { $duration = 0.0 }
        $rows += [pscustomobject]@{
            Name        = [string]$r.Name
            Status      = [string]$r.Status
            Message     = [string]$r.Message
            DetailsJson = $detailsJson
            DurationMs  = $duration
        }
    }
    # Plain return (no comma wrap): call sites already @()-wrap the output.
    # A comma-wrapped return gets flattened by the module-invocation output
    # enumeration and then re-wrapped by @(), nesting the rows (probe-
    # verified); that made the dashboard render Object[] rows.
    return $rows
}

function script:Get-PSDKGuiTickDecision {
    # Pure top-level guard for the Run Now dispatcher timer, extracted
    # from the tick handler so the state machine is unit-testable. The
    # handler performs the UI work for each decision:
    #   idle      - no run in flight and nothing completed: do nothing.
    #   running   - a run is in flight: refresh the elapsed indicator;
    #               the death path also checks for a retired pipeline.
    #   wait      - the callback fired but the async pipeline has not
    #               retired yet: keep the timer alive so disposal can
    #               run on a later tick.
    #   disposed  - the callback fired AND the pipeline retired: dispose
    #               the worker and stop the timer.
    # Regression note: an earlier guard returned early on RunInFlight
    # alone; since the callback clears RunInFlight and sets RunCompleted
    # in the same UI-thread step, the disposal branch was unreachable
    # (timer ticked forever, each run orphaned an open runspace).
    param(
        [bool]$RunInFlight,
        [bool]$RunCompleted,
        [bool]$AsyncRetired
    )
    if (-not $RunInFlight -and -not $RunCompleted) { return 'idle' }
    if ($RunCompleted) {
        if ($AsyncRetired) { return 'disposed' }
        return 'wait'
    }
    return 'running'
}

# ---------- M3 settings editing: pure helpers (no UI, no disk) ----------
# Conventions: array-returning helpers return PLAINLY and every call site
# @()-wraps (the M2 comma-return nesting lesson). Numbers parse with
# InvariantCulture so the GUI behaves identically on every locale.

function script:Get-PSDKGuiParsedNumber {
    # Invariant-culture double parse. Returns @{ Ok; Value }; Value is 0.0
    # when Ok is $false. Empty/whitespace is not a number. Non-finite
    # results are rejected too: TryParse with NumberStyles.Float accepts
    # 'nan'/'inf' on some hosts (probe-verified: 7.x accepts both, 5.1
    # rejects them), and NaN/Infinity poison JSON serialization while
    # huge values overflow the Int conversions downstream.
    param([string]$Text)
    $n = 0.0
    $ok = $false
    if ($null -ne $Text -and -not [string]::IsNullOrWhiteSpace($Text) -and
        [double]::TryParse($Text.Trim(), [System.Globalization.NumberStyles]::Float,
            [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
        if (-not [double]::IsNaN($n) -and -not [double]::IsInfinity($n)) {
            $ok = $true
        }
        else {
            $n = 0.0
        }
    }
    return [pscustomobject]@{ Ok = $ok; Value = $n }
}

function script:ConvertFrom-PSDKGuiListText {
    # Comma-separated text -> string[] (trim, drop empties). Returns
    # plainly; call sites @()-wrap.
    param([string]$Text)
    $items = @()
    if ($null -ne $Text -and -not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($part in ($Text -split ',')) {
            $t = $part.Trim()
            if ($t) { $items += $t }
        }
    }
    return $items
}

function script:ConvertTo-PSDKGuiListText {
    # string[] -> comma-separated text for the form.
    param([object[]]$Items)
    $parts = @()
    foreach ($i in @($Items)) {
        $s = [string]$i
        if ($s) { $parts += $s }
    }
    return ($parts -join ', ')
}

function script:ConvertFrom-PSDKGuiIntListText {
    # Comma-separated text -> @{ Items = int[]; Invalid = string[] }.
    # Non-numeric, non-empty parts land in Invalid (validation surfaces
    # them); valid integers land in Items. Returns plainly; call sites
    # @()-wrap Items/Invalid.
    param([string]$Text)
    $items = @()
    $invalid = @()
    if ($null -ne $Text -and -not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($part in ($Text -split ',')) {
            $t = $part.Trim()
            if (-not $t) { continue }
            $iv = 0
            if ([int]::TryParse($t, [System.Globalization.NumberStyles]::Integer,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$iv)) {
                $items += $iv
            }
            else {
                $invalid += $t
            }
        }
    }
    return [pscustomobject]@{ Items = $items; Invalid = $invalid }
}

function script:ConvertFrom-PSDKGuiServicesText {
    # Line-based service text -> object[] of @{ Name; StartType }.
    # Accepted line shapes: "Name" or "Name=StartType" (first '=' splits).
    # Blank lines and name-less lines are skipped. Returns plainly.
    param([string]$Text)
    $entries = @()
    if ($null -ne $Text -and -not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($line in ($Text -split "`r`n|`n|`r")) {
            $t = $line.Trim()
            if (-not $t) { continue }
            $idx = $t.IndexOf('=')
            if ($idx -lt 0) {
                $entries += [pscustomobject]@{ Name = $t; StartType = '' }
            }
            else {
                $name = $t.Substring(0, $idx).Trim()
                $st = $t.Substring($idx + 1).Trim()
                if ($name) { $entries += [pscustomobject]@{ Name = $name; StartType = $st } }
            }
        }
    }
    return $entries
}

function script:ConvertTo-PSDKGuiServicesText {
    # object[] of @{ Name; StartType } -> line-based text for the form.
    param([object[]]$Entries)
    $lines = @()
    foreach ($e in @($Entries)) {
        if ($e -isnot [pscustomobject]) { continue }
        $name = ''
        $st = ''
        if ($e.PSObject.Properties['Name']) { $name = [string]$e.Name }
        if ($e.PSObject.Properties['StartType']) { $st = [string]$e.StartType }
        $name = $name.Trim()
        if (-not $name) { continue }
        $st = $st.Trim()
        if ($st) { $lines += ($name + '=' + $st) } else { $lines += $name }
    }
    return ($lines -join [Environment]::NewLine)
}

function script:Get-PSDKGuiSettingsFieldSpec {
    # Single source of truth for the Settings tab: maps each editable
    # field id to its config path, value kind, and validation bounds.
    # Field id doubles as the dotted config path. Kinds: String, Int,
    # Double, Bool, Combo, StringList, IntList, Services, NotifierList.
    # The spec drives BOTH validation and the save mapping so they cannot
    # drift. Pure data (no UI, no disk).
    $defs = @(
        @{ Id = 'ChecksPath'; Kind = 'String' },
        @{ Id = 'Logs.Path'; Kind = 'String' },
        @{ Id = 'Logs.RetentionDays'; Kind = 'Int'; Min = 0 },
        @{ Id = 'Reports.Enabled'; Kind = 'Bool' },
        @{ Id = 'Reports.Format'; Kind = 'Combo'; Allowed = @('Html', 'Markdown', 'Both') },
        @{ Id = 'Reports.Path'; Kind = 'String' },
        @{ Id = 'Checks.DiskHealth.Enabled'; Kind = 'Bool' },
        @{ Id = 'Checks.DiskHealth.FreeSpaceWarnPercent'; Kind = 'Double'; Min = 0; Max = 100 },
        @{ Id = 'Checks.DiskHealth.FreeSpaceCritPercent'; Kind = 'Double'; Min = 0; Max = 100 },
        @{ Id = 'Checks.DiskHealth.FreeSpaceWarnGB'; Kind = 'Double'; Min = 0 },
        @{ Id = 'Checks.DiskHealth.FreeSpaceCritGB'; Kind = 'Double'; Min = 0 },
        @{ Id = 'Checks.DiskHealth.ExcludedDrives'; Kind = 'StringList' },
        @{ Id = 'Checks.Services.Enabled'; Kind = 'Bool' },
        @{ Id = 'Checks.Services.Services'; Kind = 'Services' },
        @{ Id = 'Checks.EventLog.Enabled'; Kind = 'Bool' },
        @{ Id = 'Checks.EventLog.Logs'; Kind = 'StringList' },
        @{ Id = 'Checks.EventLog.WindowHours'; Kind = 'Int'; Min = 1 },
        @{ Id = 'Checks.EventLog.MaxErrors'; Kind = 'Int'; Min = 0 },
        @{ Id = 'Checks.EventLog.IgnoreEventIds'; Kind = 'IntList' },
        @{ Id = 'Checks.Network.Enabled'; Kind = 'Bool' },
        @{ Id = 'Checks.Network.PingTargets'; Kind = 'StringList' },
        @{ Id = 'Checks.Network.DnsNames'; Kind = 'StringList' },
        @{ Id = 'Checks.Network.PingTimeoutMs'; Kind = 'Int'; Min = 1 },
        @{ Id = 'Checks.Uptime.Enabled'; Kind = 'Bool' },
        @{ Id = 'Checks.Uptime.MaxUptimeDays'; Kind = 'Double'; Min = 0 },
        @{ Id = 'Checks.Uptime.DetectUnexpectedShutdown'; Kind = 'Bool' },
        @{ Id = 'Notifiers'; Kind = 'NotifierList' }
    )
    $spec = [ordered]@{}
    foreach ($d in $defs) {
        $spec[$d.Id] = [pscustomobject]@{
            Id       = $d.Id
            Path     = $d.Id
            Kind     = $d.Kind
            Min      = $d.Min
            Max      = $d.Max
            Allowed  = $d.Allowed
            Required = [bool]$d.Required
        }
    }
    return $spec
}

function script:Get-PSDKGuiNotifierDraftError {
    # Validates the notifier draft list (object[]). Returns '' when valid,
    # otherwise one message naming the first problem. Type rules mirror
    # Send-PSDKNtfy / Send-PSDKWebhook: ntfy needs Server + Topic
    # (Priority optional, whole number 1-5), webhook needs Url. TokenFile
    # is a path string only and is never read here (TokenFile-only rule).
    # An absent/empty list is valid (no notifiers configured). Null guard
    # probe-verified: PS 7.x binds an unbound [object[]] parameter to $null
    # (where 5.1 binds an empty array), and @($null) would iterate once.
    param([object[]]$Notifiers)
    if ($null -eq $Notifiers) { return '' }
    $i = 0
    foreach ($n in @($Notifiers)) {
        $i++
        if ($n -isnot [pscustomobject]) {
            return ('Notifier {0} is not a valid object.' -f $i)
        }
        $type = ''
        if ($n.PSObject.Properties['Type']) { $type = ([string]$n.Type).Trim() }
        if ($type -notin @('ntfy', 'webhook')) {
            return ('Notifier {0} has unknown type "{1}" (expected ntfy or webhook).' -f $i, ([string]$n.Type))
        }
        if ($type -eq 'ntfy') {
            $server = ''
            if ($n.PSObject.Properties['Server']) { $server = ([string]$n.Server).Trim() }
            $topic = ''
            if ($n.PSObject.Properties['Topic']) { $topic = ([string]$n.Topic).Trim() }
            if (-not $server -or -not $topic) {
                return ('ntfy notifier {0} requires Server and Topic.' -f $i)
            }
            if ($n.PSObject.Properties['Priority'] -and $n.Priority) {
                $p = Get-PSDKGuiParsedNumber -Text ([string]$n.Priority)
                if (-not $p.Ok -or $p.Value -ne [math]::Round($p.Value) -or
                    $p.Value -lt 1 -or $p.Value -gt 5) {
                    return ('ntfy notifier {0} Priority must be a whole number from 1 to 5.' -f $i)
                }
            }
        }
        else {
            $url = ''
            if ($n.PSObject.Properties['Url']) { $url = ([string]$n.Url).Trim() }
            if (-not $url) {
                return ('webhook notifier {0} requires Url.' -f $i)
            }
        }
    }
    return ''
}

function script:Get-PSDKGuiSettingsErrors {
    # Validates a Settings draft (fieldId -> raw control value). Returns an
    # ordered hashtable of fieldId -> error message; only fields with errors
    # appear (empty hashtable = all valid). Pure: no UI, no disk. Ranges and
    # the allowed set come from the field spec; the canonical service start
    # types mirror the values the engine's Normalize-PSDKStartType accepts.
    param(
        [Parameter(Mandatory)][hashtable]$Draft
    )
    $errors = [ordered]@{}
    $spec = Get-PSDKGuiSettingsFieldSpec
    $canonicalStartTypes = @('Automatic', 'Manual', 'AutomaticDelayedStart', 'Disabled',
        'Automatic (Delayed Start)', 'Delayed')
    foreach ($id in @($spec.Keys)) {
        if (-not $Draft.Contains($id)) { continue }
        $field = $spec[$id]
        $value = $Draft[$id]
        $msg = ''
        switch ($field.Kind) {
            'String' {
                $msg = ''
            }
            'Bool' {
                if ($value -isnot [bool]) { $msg = 'Expected a true/false value.' }
            }
            'Combo' {
                $v = ([string]$value).Trim()
                if (@($field.Allowed) -notcontains $v) {
                    $msg = 'Choose one of: ' + (@($field.Allowed) -join ', ') + '.'
                }
            }
            'Int' {
                $p = Get-PSDKGuiParsedNumber -Text ([string]$value)
                if (-not $p.Ok -or $p.Value -ne [math]::Round($p.Value)) {
                    $msg = 'Enter a whole number.'
                }
                elseif ($p.Value -gt [int]::MaxValue -or $p.Value -lt [int]::MinValue) {
                    # The save path casts Int fields with [int]; a value
                    # outside the 32-bit range would throw OverflowException
                    # inside the click handler (probe-verified with '1e10').
                    $msg = 'Value is out of the supported range.'
                }
                elseif ($null -ne $field.Min -and $p.Value -lt $field.Min) {
                    $msg = ('Must be at least {0}.' -f $field.Min)
                }
                elseif ($null -ne $field.Max -and $p.Value -gt $field.Max) {
                    $msg = ('Must be at most {0}.' -f $field.Max)
                }
            }
            'Double' {
                $p = Get-PSDKGuiParsedNumber -Text ([string]$value)
                if (-not $p.Ok) {
                    $msg = 'Enter a number.'
                }
                elseif ($null -ne $field.Min -and $p.Value -lt $field.Min) {
                    $msg = ('Must be at least {0}.' -f $field.Min)
                }
                elseif ($null -ne $field.Max -and $p.Value -gt $field.Max) {
                    $msg = ('Must be at most {0}.' -f $field.Max)
                }
            }
            'StringList' {
                $msg = ''
            }
            'IntList' {
                $parsed = ConvertFrom-PSDKGuiIntListText -Text ([string]$value)
                if (@($parsed.Invalid).Count -gt 0) {
                    $msg = 'Not a whole number: ' + (@($parsed.Invalid) -join ', ')
                }
            }
            'Services' {
                foreach ($e in @(ConvertFrom-PSDKGuiServicesText -Text ([string]$value))) {
                    $st = ([string]$e.StartType).Trim()
                    if ($st -and ($canonicalStartTypes -notcontains $st)) {
                        $msg = ('Unknown start type "{0}" for service "{1}". Use one of: {2}.' -f `
                            $st, ([string]$e.Name), (@($canonicalStartTypes[0..3]) -join ', '))
                        break
                    }
                }
            }
            'NotifierList' {
                $msg = Get-PSDKGuiNotifierDraftError -Notifiers @($value)
            }
        }
        if ($msg) { $errors[$id] = $msg }
    }
    return $errors
}

function script:Get-PSDKGuiConfigValueAtPath {
    # Reads a dotted-path value from a config object; $null if any hop is
    # missing. Pure.
    param(
        $Config,
        [Parameter(Mandatory)][string]$Path
    )
    if ($null -eq $Config) { return $null }
    $cursor = $Config
    foreach ($key in (@($Path -split '\.'))) {
        $prop = $null
        if ($cursor -is [pscustomobject]) { $prop = $cursor.PSObject.Properties[$key] }
        if ($null -eq $prop) { return $null }
        $cursor = $prop.Value
    }
    return $cursor
}

function script:Set-PSDKGuiConfigValueAtPath {
    # Sets a dotted-path value in a config object, creating intermediate
    # pscustomobject sections as needed. Mutates and returns $Config.
    # Array values are @()-wrapped before assignment (PS 5.1
    # single-element-scalar trap). Pure apart from building the object.
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Path,
        $Value
    )
    $parts = @($Path -split '\.')
    $cursor = $Config
    for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
        $key = $parts[$i]
        $prop = $cursor.PSObject.Properties[$key]
        if ($null -eq $prop -or $prop.Value -isnot [pscustomobject]) {
            $new = [pscustomobject]@{ }
            if ($null -eq $prop) {
                $cursor | Add-Member -MemberType NoteProperty -Name $key -Value $new
            }
            else {
                $cursor.PSObject.Properties[$key].Value = $new
            }
            $cursor = $new
        }
        else {
            $cursor = $prop.Value
        }
    }
    $leaf = $parts[$parts.Count - 1]
    if ($Value -is [array]) { $Value = @($Value) }
    $lprop = $cursor.PSObject.Properties[$leaf]
    if ($null -eq $lprop) {
        $cursor | Add-Member -MemberType NoteProperty -Name $leaf -Value $Value
    }
    else {
        $cursor.PSObject.Properties[$leaf].Value = $Value
    }
    return $Config
}

function script:Convert-PSDKGuiDraftValueToConfig {
    # Turns a raw draft value into the typed config value for a field kind.
    # String/Combo: trimmed string. Bool: bool. Int: [int]. Double: [double].
    # StringList: string[]. IntList: int[]. Services: object[].
    # NotifierList: object[]. Array kinds return plainly; call sites @().
    param($Field, $DraftValue)
    switch ($Field.Kind) {
        'String' { return ([string]$DraftValue).Trim() }
        'Combo' { return ([string]$DraftValue).Trim() }
        'Bool' { return [bool]$DraftValue }
        'Int' { $p = Get-PSDKGuiParsedNumber -Text ([string]$DraftValue); return [int][math]::Round($p.Value) }
        'Double' { $p = Get-PSDKGuiParsedNumber -Text ([string]$DraftValue); return [double]$p.Value }
        'StringList' { return @(ConvertFrom-PSDKGuiListText -Text ([string]$DraftValue)) }
        'IntList' { $parsed = ConvertFrom-PSDKGuiIntListText -Text ([string]$DraftValue); return @($parsed.Items) }
        'Services' { return @(ConvertFrom-PSDKGuiServicesText -Text ([string]$DraftValue)) }
        'NotifierList' { if ($null -eq $DraftValue) { return @() }; return @($DraftValue) }
        default { return $DraftValue }
    }
}

function script:Set-PSDKGuiConfigDraft {
    # Applies a Settings draft's edited fields to a config object. $Config
    # is the raw parsed config.json, or $null when the file does not exist
    # yet (then a sparse object with only the edited properties is built -
    # the first-save policy, no full-defaults dump). Only $EditedFields are
    # written; unknown keys and untouched values in $Config survive.
    # Returns the config object.
    param(
        $Config,
        [Parameter(Mandatory)][hashtable]$Draft,
        [Parameter(Mandatory)][string[]]$EditedFields
    )
    $spec = Get-PSDKGuiSettingsFieldSpec
    if ($null -eq $Config) { $Config = [pscustomobject]@{ } }
    foreach ($id in @($EditedFields)) {
        if (-not $spec.Contains($id)) { continue }
        if (-not $Draft.Contains($id)) { continue }
        $field = $spec[$id]
        $typed = Convert-PSDKGuiDraftValueToConfig -Field $field -DraftValue $Draft[$id]
        # Probe-verified trap: a single-element array returned through the
        # function pipeline is enumerated to a scalar, so the -is [array]
        # guard in Set-PSDKGuiConfigValueAtPath never fires. Re-wrap by
        # field kind here so list fields always serialize as JSON arrays.
        if ($field.Kind -in @('StringList', 'IntList', 'Services', 'NotifierList')) {
            $typed = @($typed)
            # An empty list converts to a null-ish value; probe-verified
            # the re-wrap collapses it to an empty array today, but make
            # that explicit so a phantom [null] entry can never reach
            # config.json if the semantics ever differ.
            if ($typed.Count -eq 1 -and $null -eq $typed[0]) { $typed = @() }
        }
        $Config = Set-PSDKGuiConfigValueAtPath -Config $Config -Path $field.Path -Value $typed
    }
    return $Config
}

function script:Write-PSDKGuiConfigFile {
    # Atomically writes a config object to disk as UTF-8 (no BOM), JSON
    # depth 6. Durability: a temp file in the same directory is written
    # first, then moved into place. One-shot backup: the first save that
    # overwrites an existing file creates config.json.bak via File.Replace
    # (probe-verified both hosts); later saves use Move-Item -Force and
    # never re-touch the backup. A missing file gets only the (already
    # sparse) object. Returns @{ Ok; Error; BackupCreated }.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Config
    )
    $result = [pscustomobject]@{ Ok = $false; Error = ''; BackupCreated = $false }
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) {
        $result.Error = 'Configuration folder does not exist: ' + $dir
        return $result
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $temp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $backup = $Path + '.bak'
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    $backupNeeded = $exists -and (-not (Test-Path -LiteralPath $backup -PathType Leaf))
    try {
        # Serialization sits inside the try: a ConvertTo-Json failure
        # (e.g. a non-finite value that slipped past validation) surfaces
        # as an Error result, not an exception escaping the save handler.
        $json = ($Config | ConvertTo-Json -Depth 6)
        [System.IO.File]::WriteAllText($temp, $json, $utf8)
        if ($backupNeeded) {
            [System.IO.File]::Replace($temp, $Path, $backup)
            $result.BackupCreated = $true
        }
        else {
            Move-Item -LiteralPath $temp -Destination $Path -Force
        }
        $result.Ok = $true
    }
    catch {
        $result.Error = $_.Exception.Message
        try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { }
    }
    return $result
}

function script:Get-PSDKGuiUnknownKeysIn {
    # Recursive helper: unknown dotted paths under $Obj versus $Default
    # (both pscustomobjects). $Prefix is the dotted path so far ('' at the
    # root). Arrays are not descended into. Returns string[] plainly.
    param($Obj, $Default, [string]$Prefix)
    $found = @()
    if ($Obj -isnot [pscustomobject]) { return $found }
    foreach ($prop in $Obj.PSObject.Properties) {
        $name = $prop.Name
        if ($Prefix) { $path = $Prefix + '.' + $name } else { $path = $name }
        $defProp = $null
        if ($Default -is [pscustomobject]) { $defProp = $Default.PSObject.Properties[$name] }
        if ($null -eq $defProp) {
            $found += $path
            continue
        }
        if ($prop.Value -is [pscustomobject] -and $defProp.Value -is [pscustomobject]) {
            $found += @(Get-PSDKGuiUnknownKeysIn -Obj $prop.Value -Default $defProp.Value -Prefix $path)
        }
    }
    return $found
}

function script:Get-PSDKGuiUnknownKeys {
    # Unknown dotted paths in $Config versus the default schema. These are
    # the keys the editor surfaces as "preserved but not recognized".
    param($Config)
    if ($null -eq $Config) { return @() }
    return @(Get-PSDKGuiUnknownKeysIn -Obj $Config -Default (Get-PSDKDefaultConfig) -Prefix '')
}

function script:Read-PSDKGuiConfigForEditing {
    # Loads config.json for the Settings editor with the malformed guard.
    # Returns @{ Exists; Config; Error }:
    #   missing file  -> Exists=$false, Config=$null, Error=''
    #   empty file    -> Exists=$true,  Config=$null, Error (defaults used)
    #   malformed     -> Exists=$true,  Config=$null, Error (save BLOCKED)
    #   valid object  -> Exists=$true,  Config=$obj,  Error=''
    param([Parameter(Mandatory)][string]$Path)
    $result = [pscustomobject]@{ Exists = $false; Config = $null; Error = '' }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $result
    }
    $result.Exists = $true
    $raw = ''
    try {
        $raw = [string](Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)
    }
    catch {
        $result.Error = 'Could not read the config file: ' + $_.Exception.Message
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $result.Error = 'The config file is empty; defaults will be used on the next run.'
        return $result
    }
    $obj = $null
    try {
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $result.Error = 'The config file is not valid JSON: ' + $_.Exception.Message
        return $result
    }
    # Probe-verified quirk: on Windows PowerShell 5.1 the PSObject-wrapped
    # result of ConvertFrom-Json satisfies '-is [pscustomobject]' even for
    # a top-level JSON array, so the array case needs its own check.
    if ($obj -is [array] -or $obj -isnot [pscustomobject]) {
        $result.Error = 'The config file must contain a single JSON object.'
        return $result
    }
    $result.Config = $obj
    return $result
}

# ---------- M4 history browsing + test alert: pure helpers ----------
# Same conventions as M2/M3: array-returning helpers return PLAINLY and
# call sites @()-wrap; stamps and labels use InvariantCulture so display
# is identical on every locale.

function script:Get-PSDKGuiRunLabel {
    # One-line display label for a run in the history list: the UTC start
    # stamp plus the pass/warn/fail/skip counts, e.g.
    # '2026-12-20 14:32 UTC - 5 check(s): 3 pass, 1 warn, 1 fail, 1 skip'.
    param($Run)
    if ($null -eq $Run) { return '' }
    $started = [datetime]::MinValue
    if ($Run.PSObject.Properties['StartedUtc'] -and $null -ne $Run.StartedUtc) {
        $started = [datetime]$Run.StartedUtc
    }
    $results = @()
    if ($Run.PSObject.Properties['Results']) { $results = @($Run.Results) }
    $counts = Get-PSDKStatusCounts -Results $results
    $stamp = $started.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    return ('{0} UTC - {1} check(s): {2} pass, {3} warn, {4} fail, {5} skip' -f `
        $stamp, $results.Count, $counts['Pass'], $counts['Warn'], $counts['Fail'], $counts['Skip'])
}

function script:Get-PSDKGuiHistoryEntries {
    # Shapes a Get-PSDKGuiRunHistory result for browsing: entries are
    # NEWEST-FIRST (list index 0 is the newest run) and each pairs the run
    # with its display label. The malformed-line and examined-file counts
    # pass through so the tab can surface the visible note. A null history
    # yields zero entries and zero counts.
    param($History)
    $entries = @()
    $malformed = 0
    $examined = 0
    if ($null -ne $History) {
        if ($History.PSObject.Properties['MalformedLines']) { $malformed = [int]$History.MalformedLines }
        if ($History.PSObject.Properties['ExaminedFiles']) { $examined = [int]$History.ExaminedFiles }
        $runs = @()
        if ($History.PSObject.Properties['Runs']) { $runs = @($History.Runs) }
        for ($i = $runs.Count - 1; $i -ge 0; $i--) {
            $entries += [pscustomobject]@{
                Run   = $runs[$i]
                Label = (Get-PSDKGuiRunLabel -Run $runs[$i])
            }
        }
    }
    return [pscustomobject]@{ Entries = $entries; MalformedLines = $malformed; ExaminedFiles = $examined }
}

function script:Get-PSDKGuiExportBaseName {
    # Base file name for exporting a historical run: the engine's automatic
    # report stamp style with a 'psdk-run-' prefix so exported files stay
    # distinguishable from auto-generated ones. Export-PSDKReport appends
    # the format extensions (and a collision suffix only for its own
    # default-name branch).
    param($Run)
    $started = [datetime]::MinValue
    if ($null -ne $Run -and $Run.PSObject.Properties['StartedUtc'] -and $null -ne $Run.StartedUtc) {
        $started = [datetime]$Run.StartedUtc
    }
    return ('psdk-run-' + $started.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture))
}

function script:Get-PSDKGuiExportTitle {
    # Report title for a historical-run export. The renderers stamp
    # 'Generated: <UtcNow>' in the header, so the title carries the run's
    # own start stamp: the exported document states which run it describes.
    param($Run)
    $started = [datetime]::MinValue
    if ($null -ne $Run -and $Run.PSObject.Properties['StartedUtc'] -and $null -ne $Run.StartedUtc) {
        $started = [datetime]$Run.StartedUtc
    }
    $stamp = $started.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
    return ('PSDiagKit Health Report - ' + $stamp + ' UTC')
}

function script:New-PSDKGuiTestAlertPayload {
    # Sample payload for the Send Test Alert button. One Pass row plus an
    # explicit label: a synthetic Warn/Fail row would look like a real
    # incident in the notification body, and the caller sends with -Force
    # so the test goes out regardless of statuses. The title label is the
    # plan's contract phrase. Send-PSDKAlert never writes the log, so a
    # test row cannot pollute run history.
    $title = 'PSDiagKit test alert - not a real failure'
    $results = @(New-PSDKCheckResult -Name 'Test alert' -Status 'Pass' `
        -Message 'PSDiagKit GUI test notification. No action needed.')
    return [pscustomobject]@{ Title = $title; Results = $results }
}

function script:ConvertTo-PSDKGuiAlertStatusLines {
    # Shapes Send-PSDKAlert per-notifier results into display lines. The
    # Error strings are already masked by Protect-PSDKSecretText and the
    # webhook Target is host-only, so the lines are safe to render as-is.
    # Returns PLAINLY; call sites @()-wrap (M2 convention).
    param([AllowEmptyCollection()][object[]]$AlertResults = @())
    $lines = @()
    foreach ($r in @($AlertResults)) {
        if ($null -eq $r) { continue }
        $notifier = ''
        if ($r.PSObject.Properties['Notifier']) { $notifier = ([string]$r.Notifier).Trim() }
        $target = ''
        if ($r.PSObject.Properties['Target']) { $target = ([string]$r.Target).Trim() }
        $who = ''
        if ($notifier -and $target) { $who = ($notifier + ' ' + $target) }
        elseif ($notifier) { $who = $notifier }
        elseif ($target) { $who = $target }
        else { $who = 'notifier' }
        $success = $false
        if ($r.PSObject.Properties['Success']) { $success = [bool]$r.Success }
        if ($success) {
            $code = $null
            if ($r.PSObject.Properties['StatusCode'] -and $null -ne $r.StatusCode) {
                $code = [int]$r.StatusCode
            }
            if ($null -ne $code) { $lines += ($who + ': sent (HTTP ' + $code + ')') }
            else { $lines += ($who + ': sent') }
        }
        else {
            $err = ''
            if ($r.PSObject.Properties['Error']) { $err = ([string]$r.Error).Trim() }
            if (-not $err) { $err = 'unknown error' }
            $lines += ($who + ': FAILED - ' + $err)
        }
    }
    return $lines
}

# ---------- M5 schedule control: pure helpers ----------
# Same conventions as M2-M4: array-returning helpers return PLAINLY and
# call sites @()-wrap; labels use InvariantCulture. The task name matches
# tools\Install-PSDKTask.ps1's default so the GUI manages the same task
# the dogfood script registers.

$script:PSDKGuiScheduleTaskName = 'PSDiagKit Health Check'

function script:Get-PSDKGuiTaskConfigPath {
    # Recovers the -ConfigPath value from a registered task's argument
    # string. Install-PSDKTask.ps1 embeds it PowerShell-style (single
    # quotes, inner single quotes doubled) inside the -Command payload;
    # an absent or empty value means the task runs with the engine
    # default config, which callers treat as a match (see
    # Get-PSDKGuiScheduleMismatch).
    param([string]$Arguments = '')
    if (-not $Arguments) { return '' }
    $m = [regex]::Match($Arguments, "-ConfigPath\s+'((?:[^']|'')*)'")
    if (-not $m.Success) { return '' }
    return $m.Groups[1].Value.Replace("''", "'")
}

function script:Get-PSDKGuiTriggerTime {
    # Recovers the HH:mm daily start time from a task trigger's
    # StartBoundary ('2026-12-15T08:00:00-08:00' style). Returns ''
    # when no time is present so the caller can keep its default.
    param([string]$StartBoundary = '')
    if (-not $StartBoundary) { return '' }
    $m = [regex]::Match($StartBoundary, 'T(\d{2}:\d{2})')
    if (-not $m.Success) { return '' }
    return $m.Groups[1].Value
}

function script:Get-PSDKGuiScheduleTimeError {
    # Validates the GUI time field. The registration path hands -At to
    # New-ScheduledTaskTrigger, which accepts any format Get-Date
    # understands; the GUI mirrors that contract so an unparseable value
    # becomes a field-level error instead of a bundled-script throw.
    param([string]$Text = '')
    $t = ([string]$Text).Trim()
    if (-not $t) { return 'Enter a daily start time, for example 08:00.' }
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParse($t, [ref]$parsed)) {
        return ("'{0}' is not a time or date/time value." -f $t)
    }
    return ''
}

function script:Get-PSDKGuiScheduleMismatch {
    # True when the registered task's config path differs from the GUI
    # config path. An empty task path means "engine default": the task
    # resolves it at run time exactly like Get-PSDKGuiConfigPath does,
    # so it is a match, not a mismatch. Comparison is case-insensitive
    # (Windows path semantics).
    param([string]$TaskConfigPath = '', [string]$GuiConfigPath = '')
    if (-not $TaskConfigPath) { return $false }
    if (-not $GuiConfigPath) { return $false }
    return (-not [string]::Equals($TaskConfigPath, $GuiConfigPath,
        [System.StringComparison]::OrdinalIgnoreCase))
}

function script:ConvertTo-PSDKGuiScheduleStateLines {
    # Shapes the schedule state object into display lines. Returns
    # PLAINLY; call sites @()-wrap (M2 convention). The state comes from
    # the runspace's Get-PSDKGuiScheduleState wrapper; the config-path
    # mismatch renders as its own warning control, not as a line here.
    param($State)
    $lines = @()
    $name = $script:PSDKGuiScheduleTaskName
    if ($null -eq $State -or -not $State.Installed) {
        $lines += ('No scheduled task named "{0}" is registered.' -f $name)
        return $lines
    }
    $lines += ('Task "{0}": registered, state {1}.' -f $name, ([string]$State.State))
    $enabledText = 'disabled'
    if ($State.Enabled) { $enabledText = 'enabled' }
    $lines += ('Status: {0}.' -f $enabledText)
    $next = ([string]$State.NextRun).Trim()
    if ($next) { $lines += ('Next run: {0}.' -f $next) }
    else { $lines += 'Next run: unknown.' }
    $logon = ([string]$State.LogonType).Trim()
    if ($logon) { $lines += ('Logon type: {0}.' -f $logon) }
    $at = ([string]$State.At).Trim()
    if ($at) { $lines += ('Daily at {0}.' -f $at) }
    $cfg = ([string]$State.ConfigPath).Trim()
    if ($cfg) { $lines += ('Config path: {0}.' -f $cfg) }
    else { $lines += 'Config path: engine default.' }
    return $lines
}

function script:Get-PSDKGuiBundledTaskScript {
    # Path of a task script bundled under the module's tools\ folder (the
    # M5 installer change). Resolved from the module root captured at
    # dot-source time, so both the repo clone and an installed copy work.
    # Returns $null when the file is absent (a partial skeleton) so the
    # UI handlers can report instead of throwing. Lives in module scope
    # because $script:PSDKGuiModuleRoot is not visible in the GUI
    # runspace's script scope.
    param([Parameter(Mandatory)][string]$Name)
    $candidate = Join-Path $script:PSDKGuiModuleRoot ('tools\' + $Name)
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    return $null
}

function script:Get-PSDKGuiScheduleState {
    # Reads the PSDiagKit scheduled task for the Schedule tab. "Not
    # registered" is the normal first-run state and returns a clean
    # not-installed shape; a real scheduler problem surfaces as Error so
    # the window renders instead of crashing. The catch matches the CIM
    # not-found error id (probe-verified identical on 5.1 and 7.x). The
    # Enabled property does not exist on the CIM task object (also
    # probe-verified), so the enabled state derives from State:
    # Disable-ScheduledTask sets it to 'Disabled'. NextRunTime is local
    # wall clock (probe-verified).
    $taskName = $script:PSDKGuiScheduleTaskName
    $state = [pscustomobject]@{
        Installed = $false; TaskName = $taskName; Enabled = $false
        State = ''; NextRun = ''; LogonType = ''; ConfigPath = ''
        At = ''; Error = ''
    }
    if (-not (Get-Command -Name 'Get-ScheduledTask' -ErrorAction SilentlyContinue)) {
        $state.Error = 'The ScheduledTasks module is not available on this host.'
        return $state
    }
    try {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop
    }
    catch {
        if ($_.FullyQualifiedErrorId -match 'CmdletizationQuery_NotFound') {
            return $state
        }
        $state.Error = $_.Exception.Message
        return $state
    }
    if (-not $task) { return $state }
    $state.Installed = $true
    $state.Enabled = ([string]$task.State -ne 'Disabled')
    $state.State = [string]$task.State
    $state.LogonType = [string]$task.Principal.LogonType
    $taskArgs = ''
    if (@($task.Actions).Count -gt 0) { $taskArgs = [string]$task.Actions[0].Arguments }
    $state.ConfigPath = Get-PSDKGuiTaskConfigPath -Arguments $taskArgs
    if (@($task.Triggers).Count -gt 0) {
        $sb = ''
        if ($null -ne $task.Triggers[0].PSObject.Properties['StartBoundary']) {
            $sb = [string]$task.Triggers[0].StartBoundary
        }
        $state.At = Get-PSDKGuiTriggerTime -StartBoundary $sb
    }
    try {
        $info = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop
        # The MinValue guard covers a task that will never run again.
        if ($info -and $null -ne $info.NextRunTime -and
            $info.NextRunTime -gt [datetime]::MinValue) {
            $state.NextRun = $info.NextRunTime.ToString('yyyy-MM-dd HH:mm',
                [System.Globalization.CultureInfo]::InvariantCulture)
        }
    }
    catch {
        # Best effort: the state lines render without a next-run value.
    }
    return $state
}

function script:Get-PSDKGuiBackgroundRunScript {
    # The background runspace script text for Run Now. The runspace
    # re-imports the module from the deterministic manifest path (the plan
    # locks this to avoid clone-vs-installed version skew) and calls
    # Invoke-PSDKCheck, so logging, reports, and alerting stay consistent
    # with CLI runs. Runs always read the on-disk config. The script never
    # touches UI objects except the dispatcher callback handed to it, and
    # its final act is always $dispatcher.BeginInvoke with a summary
    # hashtable, even on failure.
    return @'
param($manifestPath, $configPath, $dispatcher, $callback)
$ErrorActionPreference = 'Stop'
try {
    Import-Module -Name $manifestPath -Force -ErrorAction Stop
    $results = @(Invoke-PSDKCheck -ConfigPath $configPath -ErrorAction Stop)
    # ConvertTo-PSDKGuiResultRows is script-scoped (not exported), so the
    # call runs in the imported module's session state.
    $rows = @(& (Get-Module -Name PSDiagKit) {
        param($r)
        ConvertTo-PSDKGuiResultRows -Results $r
    } $results)
    $summary = @{ Ok = $true; Error = ''; Rows = $rows; Count = $rows.Count; Note = '' }
    if ($rows.Count -eq 0) {
        $summary.Note = 'No checks are enabled in the configuration.'
    }
}
catch {
    $summary = @{ Ok = $false; Error = $_.ToString(); Rows = @(); Count = 0; Note = '' }
}
$null = $dispatcher.BeginInvoke($callback, $summary)
'@
}

function Show-PSDKGui {
    <#
    .SYNOPSIS
        Opens the PSDiagKit desktop window.
    .DESCRIPTION
        Creates a dedicated STA runspace that hosts the WPF dispatcher,
        loads GuiWindow.xaml from the module folder, and blocks until the
        window is closed. Closing the window quits the command; there is
        no tray residency and no background process.
        The dashboard shows the latest recorded run (status cards plus one
        expandable row per check) and can re-run all checks with Run Now:
        a dedicated background runspace re-imports the module from the
        manifest path captured at dot-source time and calls
        Invoke-PSDKCheck, so logging, reports, and alerting stay consistent
        with CLI runs. Results return to the UI through the dispatcher
        callback; the button stays disabled while a run is in flight.
        WPF assemblies load here and never at module import. Hosting
        failures (missing file, XAML parse error, assembly problems) are
        captured inside the runspace and re-thrown as terminating errors
        on the caller thread; the command never hangs when the dispatcher
        loop never starts.
    #>
    [CmdletBinding()]
    param()

    $xamlPath = Get-PSDKGuiXamlPath
    if (-not (Test-Path -LiteralPath $xamlPath)) {
        throw "PSDiagKit GUI definition not found: $xamlPath"
    }

    # Lazy load: on a fresh session (especially PS 5.1) XamlReader is
    # unresolvable until these assemblies load. Idempotent on repeat calls.
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

    $configPath = Get-PSDKGuiConfigPath
    $manifestPath = Get-PSDKGuiManifestPath
    $bgScriptText = Get-PSDKGuiBackgroundRunScript

    # The PowerShell console is MTA on 5.1 and WPF needs STA, so the window
    # and its dispatcher loop live on a dedicated STA runspace. The
    # apartment must be set before Open(); 5.1 has no PowerShell.Create
    # overload taking a runspace, so assign it afterwards. Invoke() is
    # synchronous: this command blocks until the window closes.
    $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $runspace.ApartmentState = [System.Threading.ApartmentState]::STA
    $runspace.Open()
    try {
        $ps = [System.Management.Automation.PowerShell]::Create()
        try {
            $ps.Runspace = $runspace
            $null = $ps.AddScript(@'
$ErrorActionPreference = 'Stop'
try {
    $xaml = [System.IO.File]::ReadAllText($args[0])
    $window = [System.Windows.Markup.XamlReader]::Parse($xaml)

    $manifestPath = [string]$args[1]
    $configPath = [string]$args[2]
    $bgScriptText = [string]$args[3]

    # Engine-only import: safe by contract (import never touches WPF) and
    # it gives the UI thread the same discovery helpers the background
    # runs use. A failure here is a hosting failure: it propagates to the
    # caller thread like any other startup error.
    Import-Module -Name $manifestPath -Force -ErrorAction Stop

    # The imported module exports Show-PSDKGui only; its script-scoped
    # helpers (log directory, history discovery, report discovery, row
    # shaping, status counts) live in the module session state. These
    # local wrappers route the dashboard's calls into that state; inside
    # each wrapper the same-named function resolves to the module's real
    # implementation (different session state, no recursion).
    $script:PSDKModule = Get-Module -Name PSDiagKit
    if ($null -eq $script:PSDKModule) {
        throw "PSDiagKit module did not load from $manifestPath"
    }
    function script:Get-PSDKLogDirectory {
        param($Config)
        & $script:PSDKModule { param($c) Get-PSDKLogDirectory -Config $c } $Config
    }
    function script:Get-PSDKGuiLatestRun {
        param($LogDirectory)
        & $script:PSDKModule { param($d) Get-PSDKGuiLatestRun -LogDirectory $d } $LogDirectory
    }
    function script:Get-PSDKGuiLatestReport {
        param($Config)
        & $script:PSDKModule { param($c) Get-PSDKGuiLatestReport -Config $c } $Config
    }
    function script:ConvertTo-PSDKGuiResultRows {
        param($Results)
        & $script:PSDKModule { param($r) ConvertTo-PSDKGuiResultRows -Results $r } $Results
    }
    function script:Get-PSDKStatusCounts {
        param($Results)
        & $script:PSDKModule { param($r) Get-PSDKStatusCounts -Results $r } $Results
    }
    function script:Get-PSDKGuiTickDecision {
        param($RunInFlight, $RunCompleted, $AsyncRetired)
        & $script:PSDKModule {
            param($a, $b, $r)
            Get-PSDKGuiTickDecision -RunInFlight $a -RunCompleted $b -AsyncRetired $r
        } $RunInFlight $RunCompleted $AsyncRetired
    }

    # ---------- M3 settings: module helper wrappers ----------
    # Same routing pattern as the dashboard wrappers: the script-scoped
    # helpers live in the module session state, so each wrapper calls
    # through $script:PSDKModule (no recursion: the wrapper names resolve
    # in this session state, the module's in its own).
    function script:Get-PSDKGuiSettingsFieldSpec {
        & $script:PSDKModule { Get-PSDKGuiSettingsFieldSpec }
    }
    function script:Get-PSDKGuiConfigValueAtPath {
        param($Config, $Path)
        & $script:PSDKModule { param($c, $p) Get-PSDKGuiConfigValueAtPath -Config $c -Path $p } $Config $Path
    }
    function script:ConvertTo-PSDKGuiListText {
        param($Items)
        & $script:PSDKModule { param($a) ConvertTo-PSDKGuiListText -Items $a } $Items
    }
    function script:ConvertTo-PSDKGuiServicesText {
        param($Entries)
        & $script:PSDKModule { param($a) ConvertTo-PSDKGuiServicesText -Entries $a } $Entries
    }
    function script:Read-PSDKGuiConfigForEditing {
        param($Path)
        & $script:PSDKModule { param($p) Read-PSDKGuiConfigForEditing -Path $p } $Path
    }
    function script:Get-PSDKGuiSettingsErrors {
        param($Draft)
        & $script:PSDKModule { param($d) Get-PSDKGuiSettingsErrors -Draft $d } $Draft
    }
    function script:Set-PSDKGuiConfigDraft {
        param($Config, $Draft, $EditedFields)
        & $script:PSDKModule {
            param($c, $d, $e)
            Set-PSDKGuiConfigDraft -Config $c -Draft $d -EditedFields $e
        } $Config $Draft $EditedFields
    }
    function script:Write-PSDKGuiConfigFile {
        param($Path, $Config)
        & $script:PSDKModule { param($p, $c) Write-PSDKGuiConfigFile -Path $p -Config $c } $Path $Config
    }
    function script:Get-PSDKGuiUnknownKeys {
        param($Config)
        & $script:PSDKModule { param($c) Get-PSDKGuiUnknownKeys -Config $c } $Config
    }
    function script:Get-PSDKGuiNotifierDraftError {
        param($Notifiers)
        & $script:PSDKModule { param($n) Get-PSDKGuiNotifierDraftError -Notifiers $n } $Notifiers
    }

    # ---------- M4 history + test alert: module helper wrappers ----------
    # Same routing pattern as the dashboard and settings wrappers.
    # Export-PSDKReport / Send-PSDKAlert / New-PSDKCheckResult are
    # exported, so the click handlers call them directly.
    function script:Get-PSDKGuiRunHistory {
        param($LogDirectory)
        & $script:PSDKModule { param($d) Get-PSDKGuiRunHistory -LogDirectory $d } $LogDirectory
    }
    function script:Get-PSDKGuiHistoryEntries {
        param($History)
        & $script:PSDKModule { param($h) Get-PSDKGuiHistoryEntries -History $h } $History
    }
    function script:Get-PSDKGuiExportBaseName {
        param($Run)
        & $script:PSDKModule { param($r) Get-PSDKGuiExportBaseName -Run $r } $Run
    }
    function script:Get-PSDKGuiExportTitle {
        param($Run)
        & $script:PSDKModule { param($r) Get-PSDKGuiExportTitle -Run $r } $Run
    }
    function script:New-PSDKGuiTestAlertPayload {
        & $script:PSDKModule { New-PSDKGuiTestAlertPayload }
    }
    function script:ConvertTo-PSDKGuiAlertStatusLines {
        param($AlertResults)
        & $script:PSDKModule { param($a) ConvertTo-PSDKGuiAlertStatusLines -AlertResults $a } $AlertResults
    }

    # ---------- M5 schedule control: module helper wrappers ----------
    # Same routing pattern as the earlier milestones. The scheduler query
    # and the bundled-script locator live here too: they support the
    # UI-thread handlers and run against Task Scheduler in-process.
    function script:Get-PSDKGuiTaskConfigPath {
        param($Arguments)
        & $script:PSDKModule { param($a) Get-PSDKGuiTaskConfigPath -Arguments $a } $Arguments
    }
    function script:Get-PSDKGuiTriggerTime {
        param($StartBoundary)
        & $script:PSDKModule { param($s) Get-PSDKGuiTriggerTime -StartBoundary $s } $StartBoundary
    }
    function script:Get-PSDKGuiScheduleTimeError {
        param($Text)
        & $script:PSDKModule { param($t) Get-PSDKGuiScheduleTimeError -Text $t } $Text
    }
    function script:Get-PSDKGuiScheduleMismatch {
        param($TaskConfigPath, $GuiConfigPath)
        & $script:PSDKModule {
            param($t, $g)
            Get-PSDKGuiScheduleMismatch -TaskConfigPath $t -GuiConfigPath $g
        } $TaskConfigPath $GuiConfigPath
    }
    function script:ConvertTo-PSDKGuiScheduleStateLines {
        param($State)
        & $script:PSDKModule { param($s) ConvertTo-PSDKGuiScheduleStateLines -State $s } $State
    }
    # Get-PSDKGuiBundledTaskScript / Get-PSDKGuiScheduleState are module
    # functions (the first needs module-scope $script:PSDKGuiModuleRoot;
    # the second is unit-testable with -ModuleName scheduler mocks), so
    # the runspace only routes to them.
    function script:Get-PSDKGuiBundledTaskScript {
        param($Name)
        & $script:PSDKModule { param($n) Get-PSDKGuiBundledTaskScript -Name $n } $Name
    }
    function script:Get-PSDKGuiScheduleState {
        & $script:PSDKModule { Get-PSDKGuiScheduleState }
    }

    # ---------- controls (resolved by name; no x:Class, no code-behind) ----------
    $script:RunNowButton = $window.FindName('RunNowButton')
    $script:ElapsedText = $window.FindName('ElapsedText')
    $script:StatusText = $window.FindName('StatusText')
    $script:PassCountText = $window.FindName('PassCountText')
    $script:WarnCountText = $window.FindName('WarnCountText')
    $script:FailCountText = $window.FindName('FailCountText')
    $script:SkipCountText = $window.FindName('SkipCountText')
    $script:CheckList = $window.FindName('CheckList')
    $script:EmptyState = $window.FindName('EmptyStateText')
    $script:OpenReportButton = $window.FindName('OpenReportButton')
    $script:ReportHintText = $window.FindName('ReportHintText')

    # ---------- M3 settings controls ----------
    $script:ConfigErrorBorder = $window.FindName('ConfigErrorBorder')
    $script:ConfigErrorText = $window.FindName('ConfigErrorText')
    $script:OpenConfigFileButton = $window.FindName('OpenConfigFileButton')
    $script:UnknownKeysText = $window.FindName('UnknownKeysText')
    $script:SaveSettingsButton = $window.FindName('SaveSettingsButton')
    $script:RevertSettingsButton = $window.FindName('RevertSettingsButton')
    $script:SettingsStatusText = $window.FindName('SettingsStatusText')
    $script:NotifierList = $window.FindName('NotifierList')
    $script:NotifierType = $window.FindName('NotifierType')
    $script:NotifierServer = $window.FindName('NotifierServer')
    $script:NotifierServerLabel = $window.FindName('NotifierServerLabel')
    $script:NotifierTopic = $window.FindName('NotifierTopic')
    $script:NotifierTopicLabel = $window.FindName('NotifierTopicLabel')
    $script:NotifierPriority = $window.FindName('NotifierPriority')
    $script:NotifierPriorityLabel = $window.FindName('NotifierPriorityLabel')
    $script:NotifierUrl = $window.FindName('NotifierUrl')
    $script:NotifierUrlLabel = $window.FindName('NotifierUrlLabel')
    $script:NotifierTokenFile = $window.FindName('NotifierTokenFile')
    $script:UpdateNotifierButton = $window.FindName('UpdateNotifierButton')
    $script:NotifierErrorText = $window.FindName('NotifierErrorText')
    $script:AddNtfyButton = $window.FindName('AddNtfyButton')
    $script:AddWebhookButton = $window.FindName('AddWebhookButton')
    $script:RemoveNotifierButton = $window.FindName('RemoveNotifierButton')

    # ---------- M4 history + test alert controls ----------
    $script:RefreshHistoryButton = $window.FindName('RefreshHistoryButton')
    $script:HistoryStatusText = $window.FindName('HistoryStatusText')
    $script:HistoryRunsList = $window.FindName('HistoryRunsList')
    $script:HistoryEmptyText = $window.FindName('HistoryEmptyText')
    $script:HistoryDetailList = $window.FindName('HistoryDetailList')
    $script:HistoryDetailEmptyText = $window.FindName('HistoryDetailEmptyText')
    $script:HistoryFormatCombo = $window.FindName('HistoryFormatCombo')
    $script:ExportRunButton = $window.FindName('ExportRunButton')
    $script:ExportStatusText = $window.FindName('ExportStatusText')
    $script:TestAlertButton = $window.FindName('TestAlertButton')
    $script:TestAlertStatusText = $window.FindName('TestAlertStatusText')

    # ---------- M5 schedule controls ----------
    $script:RefreshScheduleButton = $window.FindName('RefreshScheduleButton')
    $script:ScheduleStatusText = $window.FindName('ScheduleStatusText')
    $script:ScheduleStateList = $window.FindName('ScheduleStateList')
    $script:ScheduleMismatchText = $window.FindName('ScheduleMismatchText')
    $script:ScheduleAtText = $window.FindName('ScheduleAtText')
    $script:ScheduleInstallButton = $window.FindName('ScheduleInstallButton')
    $script:ScheduleEnableButton = $window.FindName('ScheduleEnableButton')
    $script:ScheduleDisableButton = $window.FindName('ScheduleDisableButton')
    $script:ScheduleRemoveButton = $window.FindName('ScheduleRemoveButton')
    $script:ScheduleHintText = $window.FindName('ScheduleHintText')
    $script:ScheduleActionStatusText = $window.FindName('ScheduleActionStatusText')

    # ---------- M3 settings state (UI thread only) ----------
    # SettingsConfig is the raw parsed config.json ($null when the file is
    # missing; defaults stand in for display when a field is absent).
    # NotifierDraft is the live notifier list being edited. SettingsSnapshot
    # holds the display strings as loaded so dirty detection compares like
    # with like. SettingsBlocked is $true while a malformed config file
    # prevents saving.
    $script:SettingsSpec = Get-PSDKGuiSettingsFieldSpec
    $script:SettingsControls = @{}
    $script:SettingsErrorControls = @{}
    foreach ($id in @($script:SettingsSpec.Keys)) {
        if ($id -eq 'Notifiers') { continue }
        $suffix = $id -replace '\.', '_'
        $ctl = $window.FindName('Fld_' + $suffix)
        if ($null -eq $ctl) { throw "PSDiagKit GUI settings control not found: Fld_$suffix" }
        $script:SettingsControls[$id] = $ctl
        $errCtl = $window.FindName('Err_' + $suffix)
        if ($null -eq $errCtl) { throw "PSDiagKit GUI settings error control not found: Err_$suffix" }
        $script:SettingsErrorControls[$id] = $errCtl
    }
    $script:SettingsDefaults = Get-PSDKDefaultConfig
    $script:SettingsConfig = $null
    $script:NotifierDraft = @()
    $script:SettingsSnapshot = @{}
    $script:SettingsBlocked = $false

    # ---------- state (UI thread only; never touched by workers) ----------
    $script:RunInFlight = $false
    $script:RunCompleted = $false
    $script:RetiredTicks = 0
    $script:BgPs = $null
    $script:BgRs = $null
    $script:BgAsync = $null
    $script:ElapsedStart = [datetime]::MinValue
    $script:LatestReport = $null

    # ---------- rendering helpers (run on the UI thread) ----------
    $script:GetStatusBrush = {
        param([string]$Status)
        switch ($Status) {
            'Pass' { return [System.Windows.Media.Brushes]::MediumSeaGreen }
            'Warn' { return [System.Windows.Media.Brushes]::Goldenrod }
            'Fail' { return [System.Windows.Media.Brushes]::IndianRed }
            'Skip' { return [System.Windows.Media.Brushes]::Gray }
            default { return [System.Windows.Media.Brushes]::DarkGray }
        }
    }

    # Shared row shaping: the dashboard list and the history details list
    # bind the same row shape, extracted so the two cannot drift. Plain
    # return (M2 convention); call sites @()-wrap.
    $script:BuildRowItems = {
        param($Rows)
        $items = @()
        foreach ($row in @($Rows)) {
            $detailsJson = [string]$row.DetailsJson
            $items += [pscustomobject]@{
                Name         = [string]$row.Name
                Status       = [string]$row.Status
                StatusBrush  = (& $script:GetStatusBrush ([string]$row.Status))
                Message      = [string]$row.Message
                DetailsJson  = $detailsJson
                DurationText = ('{0:0.#} ms' -f [double]$row.DurationMs)
                HasDetails   = (-not [string]::IsNullOrEmpty($detailsJson))
            }
        }
        return $items
    }

    $script:RenderRows = {
        param($Rows)
        $items = @(& $script:BuildRowItems $Rows)
        $script:CheckList.ItemsSource = $items
        if ($items.Count -gt 0) {
            $script:CheckList.Visibility = [System.Windows.Visibility]::Visible
            $script:EmptyState.Visibility = [System.Windows.Visibility]::Collapsed
        }
        else {
            $script:CheckList.Visibility = [System.Windows.Visibility]::Collapsed
            $script:EmptyState.Visibility = [System.Windows.Visibility]::Visible
        }
    }

    $script:SetCards = {
        param($Rows)
        $counts = Get-PSDKStatusCounts -Results @($Rows)
        $script:PassCountText.Text = [string]$counts['Pass']
        $script:WarnCountText.Text = [string]$counts['Warn']
        $script:FailCountText.Text = [string]$counts['Fail']
        $script:SkipCountText.Text = [string]$counts['Skip']
    }

    $script:SetStatusText = {
        param([string]$Text)
        $script:StatusText.Text = $Text
    }

    $script:SetReportButton = {
        if ($script:LatestReport) {
            $script:OpenReportButton.IsEnabled = $true
            $script:ReportHintText.Text = [System.IO.Path]::GetFileName([string]$script:LatestReport)
        }
        else {
            $script:OpenReportButton.IsEnabled = $false
            $script:ReportHintText.Text = 'No report files found yet.'
        }
    }

    # ---------- M3 settings: form <-> config conversion ----------
    # Display formatting is invariant-culture and shared by populate, dirty
    # detection, and the snapshot, so identical values always produce
    # identical display strings and dirty detection is exact.
    $script:GetNotifierSummary = {
        param($Notifier)
        if ($Notifier -isnot [pscustomobject]) { return '(invalid)' }
        $type = ''
        if ($Notifier.PSObject.Properties['Type']) { $type = ([string]$Notifier.Type).Trim().ToLowerInvariant() }
        $target = ''
        if ($type -eq 'ntfy') {
            $server = ''; $topic = ''
            if ($Notifier.PSObject.Properties['Server']) { $server = ([string]$Notifier.Server).Trim() }
            if ($Notifier.PSObject.Properties['Topic']) { $topic = ([string]$Notifier.Topic).Trim() }
            $target = ($server.TrimEnd('/') + '/' + $topic)
        }
        elseif ($type -eq 'webhook') {
            if ($Notifier.PSObject.Properties['Url']) { $target = ([string]$Notifier.Url).Trim() }
        }
        if (-not $target) { $target = '(not configured)' }
        return ($type + ': ' + $target)
    }

    $script:FormatSettingsDisplay = {
        param($Field, $Value)
        if ($null -eq $Value) { return '' }
        switch ($Field.Kind) {
            'Bool' { if ([bool]$Value) { return 'True' } else { return 'False' } }
            'String' { return ([string]$Value).Trim() }
            'Combo' { return ([string]$Value).Trim() }
            'Int' {
                $s = ([string]$Value).Trim()
                $n = 0.0
                if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float,
                    [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
                    return $n.ToString('0.######', [System.Globalization.CultureInfo]::InvariantCulture)
                }
                return $s
            }
            'Double' {
                $s = ([string]$Value).Trim()
                $n = 0.0
                if ([double]::TryParse($s, [System.Globalization.NumberStyles]::Float,
                    [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
                    return $n.ToString('0.######', [System.Globalization.CultureInfo]::InvariantCulture)
                }
                return $s
            }
            'StringList' { return (ConvertTo-PSDKGuiListText -Items @($Value)) }
            'IntList' {
                $parts = @()
                foreach ($i in @($Value)) { $parts += ([string]$i).Trim() }
                return ($parts -join ', ')
            }
            'Services' { return (ConvertTo-PSDKGuiServicesText -Entries @($Value)) }
            'NotifierList' {
                $parts = @()
                foreach ($n in @($Value)) { $parts += (& $script:GetNotifierSummary $n) }
                return ($parts -join ' | ')
            }
            default { return ([string]$Value) }
        }
    }

    $script:CollectSettingsDraft = {
        # Control state -> typed draft values (the shape the module's
        # Convert-PSDKGuiDraftValueToConfig expects). Bool comes back as a
        # real [bool] (a 'False' string would coerce to $true).
        $draft = @{}
        foreach ($id in @($script:SettingsSpec.Keys)) {
            $field = $script:SettingsSpec[$id]
            if ($id -eq 'Notifiers') {
                $draft[$id] = @($script:NotifierDraft)
                continue
            }
            $ctl = $script:SettingsControls[$id]
            switch ($field.Kind) {
                'Bool' { $draft[$id] = [bool]$ctl.IsChecked }
                'Combo' { $draft[$id] = [string]$ctl.SelectedItem }
                default { $draft[$id] = [string]$ctl.Text }
            }
        }
        return $draft
    }

    $script:GetDirtySettingsFields = {
        # Compares the current form against the load-time snapshot using
        # the same display formatting on both sides. Returns field ids.
        $draft = & $script:CollectSettingsDraft
        $dirty = @()
        foreach ($id in @($script:SettingsSpec.Keys)) {
            $field = $script:SettingsSpec[$id]
            $now = & $script:FormatSettingsDisplay $field $draft[$id]
            $was = ''
            if ($script:SettingsSnapshot.Contains($id)) { $was = [string]$script:SettingsSnapshot[$id] }
            if ($now -cne $was) { $dirty += $id }
        }
        return $dirty
    }

    $script:HasUnsavedSettingsChanges = {
        if ($script:SettingsBlocked) { return $false }
        return ((@(& $script:GetDirtySettingsFields)).Count -gt 0)
    }

    $script:ClearSettingsErrors = {
        foreach ($id in @($script:SettingsErrorControls.Keys)) {
            $script:SettingsErrorControls[$id].Text = ''
        }
    }

    $script:UpdateUnknownKeysText = {
        $keys = @()
        if ($null -ne $script:SettingsConfig) {
            $keys = @(Get-PSDKGuiUnknownKeys -Config $script:SettingsConfig)
        }
        if ($keys.Count -gt 0) {
            $script:UnknownKeysText.Text = 'Preserved but not recognized: ' + (@($keys) -join ', ')
            $script:UnknownKeysText.Visibility = [System.Windows.Visibility]::Visible
        }
        else {
            $script:UnknownKeysText.Text = ''
            $script:UnknownKeysText.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }

    $script:RenderNotifierList = {
        $script:NotifierList.Items.Clear()
        foreach ($n in @($script:NotifierDraft)) {
            $null = $script:NotifierList.Items.Add((& $script:GetNotifierSummary $n))
        }
    }

    $script:SetNotifierEditorVisibility = {
        # Type-driven field visibility: ntfy edits Server/Topic/Priority,
        # webhook edits Url; TokenFile applies to both.
        param([string]$Type)
        $vis = [System.Windows.Visibility]::Visible
        $hid = [System.Windows.Visibility]::Collapsed
        $isNtfy = ($Type -eq 'ntfy')
        $isHook = ($Type -eq 'webhook')
        $script:NotifierServerLabel.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierServer.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierTopicLabel.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierTopic.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierPriorityLabel.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierPriority.Visibility = $(if ($isNtfy) { $vis } else { $hid })
        $script:NotifierUrlLabel.Visibility = $(if ($isHook) { $vis } else { $hid })
        $script:NotifierUrl.Visibility = $(if ($isHook) { $vis } else { $hid })
    }

    $script:LoadNotifierEditor = {
        # Fills the editor from the selected draft entry (or clears it).
        $idx = $script:NotifierList.SelectedIndex
        if ($idx -lt 0 -or $idx -ge @($script:NotifierDraft).Count) {
            $script:NotifierType.SelectedIndex = -1
            $script:NotifierServer.Text = ''
            $script:NotifierTopic.Text = ''
            $script:NotifierPriority.Text = ''
            $script:NotifierUrl.Text = ''
            $script:NotifierTokenFile.Text = ''
            & $script:SetNotifierEditorVisibility ''
            return
        }
        $n = @($script:NotifierDraft)[$idx]
        $type = ''
        if ($n.PSObject.Properties['Type']) { $type = ([string]$n.Type).Trim() }
        $script:NotifierType.SelectedItem = $type
        $server = ''; $topic = ''; $priority = ''; $url = ''; $token = ''
        if ($n.PSObject.Properties['Server']) { $server = [string]$n.Server }
        if ($n.PSObject.Properties['Topic']) { $topic = [string]$n.Topic }
        if ($n.PSObject.Properties['Priority']) { $priority = [string]$n.Priority }
        if ($n.PSObject.Properties['Url']) { $url = [string]$n.Url }
        if ($n.PSObject.Properties['TokenFile']) { $token = [string]$n.TokenFile }
        $script:NotifierServer.Text = $server
        $script:NotifierTopic.Text = $topic
        $script:NotifierPriority.Text = $priority
        $script:NotifierUrl.Text = $url
        $script:NotifierTokenFile.Text = $token
        & $script:SetNotifierEditorVisibility $type
    }

    $script:PopulateSettingsForm = {
        # Reads config.json and fills every control plus the snapshot.
        # A missing file populates from defaults (first-save policy writes
        # only edited fields later); an empty/malformed file shows the
        # banner and blocks saving.
        $read = Read-PSDKGuiConfigForEditing -Path $configPath
        $script:SettingsConfig = $read.Config
        $script:SettingsBlocked = $false
        if ($read.Error) {
            $script:SettingsBlocked = $true
            $script:ConfigErrorText.Text = $read.Error
            $script:ConfigErrorBorder.Visibility = [System.Windows.Visibility]::Visible
            $script:SaveSettingsButton.IsEnabled = $false
            $script:RevertSettingsButton.IsEnabled = $false
        }
        else {
            $script:ConfigErrorBorder.Visibility = [System.Windows.Visibility]::Collapsed
            $script:SaveSettingsButton.IsEnabled = $true
            $script:RevertSettingsButton.IsEnabled = $true
        }
        $script:SettingsSnapshot = @{}
        foreach ($id in @($script:SettingsSpec.Keys)) {
            $field = $script:SettingsSpec[$id]
            $value = $null
            if ($null -ne $script:SettingsConfig) {
                $value = Get-PSDKGuiConfigValueAtPath -Config $script:SettingsConfig -Path $field.Path
            }
            if ($null -eq $value -and $null -ne $script:SettingsDefaults) {
                $value = Get-PSDKGuiConfigValueAtPath -Config $script:SettingsDefaults -Path $field.Path
            }
            $display = & $script:FormatSettingsDisplay $field $value
            $script:SettingsSnapshot[$id] = $display
            if ($id -eq 'Notifiers') {
                $script:NotifierDraft = @($value)
                & $script:RenderNotifierList
                & $script:LoadNotifierEditor
                continue
            }
            $ctl = $script:SettingsControls[$id]
            switch ($field.Kind) {
                'Bool' { $ctl.IsChecked = [bool]$value }
                'Combo' {
                    $items = @($ctl.Items)
                    if ($items -ccontains $display) { $ctl.SelectedItem = $display }
                    elseif ($display) {
                        # Keep a non-conforming configured value visible so
                        # the user can see it; save validation rejects it.
                        $null = $ctl.Items.Add($display)
                        $ctl.SelectedItem = $display
                    }
                    else { $ctl.SelectedIndex = -1 }
                }
                default { $ctl.Text = $display }
            }
        }
        & $script:ClearSettingsErrors
        & $script:UpdateUnknownKeysText
        $script:NotifierErrorText.Text = ''
        & $script:UpdateSettingsStatus
    }

    $script:UpdateSettingsStatus = {
        if (& $script:HasUnsavedSettingsChanges) {
            $script:SettingsStatusText.Text = 'Unsaved changes'
        }
        else {
            $script:SettingsStatusText.Text = ''
        }
    }

    $script:SaveSettings = {
        # Returns $true when the form is clean or the save succeeded,
        # $false when validation or the write failed (run prompt aborts).
        if ($script:SettingsBlocked) { return $false }
        $draft = & $script:CollectSettingsDraft
        $errors = Get-PSDKGuiSettingsErrors -Draft $draft
        & $script:ClearSettingsErrors
        if (@($errors.Keys).Count -gt 0) {
            foreach ($id in @($errors.Keys)) {
                if ($script:SettingsErrorControls.Contains($id)) {
                    $script:SettingsErrorControls[$id].Text = [string]$errors[$id]
                }
                elseif ($id -eq 'Notifiers') {
                    # The notifier list has no per-field Err_ control;
                    # surface its message in the editor's error line.
                    $script:NotifierErrorText.Text = [string]$errors[$id]
                }
            }
            $script:SettingsStatusText.Text = 'Fix the highlighted fields, then save.'
            return $false
        }
        $dirty = @(& $script:GetDirtySettingsFields)
        if ($dirty.Count -eq 0) {
            $script:SettingsStatusText.Text = 'No changes to save.'
            return $true
        }
        $newConfig = Set-PSDKGuiConfigDraft -Config $script:SettingsConfig -Draft $draft -EditedFields $dirty
        $written = Write-PSDKGuiConfigFile -Path $configPath -Config $newConfig
        if (-not $written.Ok) {
            $script:SettingsStatusText.Text = ('Save failed: ' + $written.Error)
            return $false
        }
        $script:SettingsConfig = $newConfig
        & $script:PopulateSettingsForm
        $msg = 'Settings saved.'
        if ($written.BackupCreated) { $msg += ' A one-time backup was created (config.json.bak).' }
        $script:SettingsStatusText.Text = $msg
        # Report discovery follows the config: refresh it after a save.
        $cfg = $null
        try { $cfg = Set-PSDKConfig -Path $configPath -ErrorAction Stop } catch { $cfg = $null }
        $script:LatestReport = Get-PSDKGuiLatestReport -Config $cfg
        & $script:SetReportButton
        # The test alert follows the saved config too.
        $notifierCount = 0
        if ($cfg -and $cfg.PSObject.Properties['Notifiers']) { $notifierCount = @($cfg.Notifiers).Count }
        & $script:SetTestAlertButton $notifierCount
        return $true
    }

    # ---------- M4 history browsing + test alert ----------
    # State (UI thread only): HistoryEntries is the newest-first browse
    # list from Get-PSDKGuiHistoryEntries; HistoryRuns parallels it
    # (index-aligned) so a list selection maps back to the run object.
    $script:HistoryEntries = @()
    $script:HistoryRuns = @()
    $script:SelectedHistoryRun = $null

    $script:RenderHistoryDetail = {
        # Renders the selected run's checks into the details list; an empty
        # selection shows the hint instead.
        $items = @()
        if ($null -ne $script:SelectedHistoryRun) {
            $rows = @(ConvertTo-PSDKGuiResultRows -Results @($script:SelectedHistoryRun.Results))
            $items = @(& $script:BuildRowItems $rows)
        }
        $script:HistoryDetailList.ItemsSource = $items
        if ($items.Count -gt 0) {
            $script:HistoryDetailEmptyText.Visibility = [System.Windows.Visibility]::Collapsed
        }
        else {
            $script:HistoryDetailEmptyText.Visibility = [System.Windows.Visibility]::Visible
        }
    }

    $script:RefreshHistory = {
        # Rebuilds the browse list from the logs on disk. The config is
        # re-resolved each time (Logs.Path can change under a scheduled
        # task or CLI edit), the selection resets, and the run/file counts
        # plus the malformed-line note are surfaced.
        $cfg = $null
        $cfgFailed = $false
        try { $cfg = Set-PSDKConfig -Path $configPath -ErrorAction Stop } catch { $cfg = $null; $cfgFailed = $true }
        $logDir = Get-PSDKLogDirectory -Config $cfg
        $history = Get-PSDKGuiRunHistory -LogDirectory $logDir
        $browse = Get-PSDKGuiHistoryEntries -History $history
        $script:HistoryEntries = @($browse.Entries)
        $script:HistoryRuns = @($script:HistoryEntries | ForEach-Object { $_.Run })
        $script:SelectedHistoryRun = $null
        $script:HistoryRunsList.Items.Clear()
        foreach ($entry in $script:HistoryEntries) {
            $null = $script:HistoryRunsList.Items.Add([string]$entry.Label)
        }
        if ($script:HistoryEntries.Count -gt 0) {
            $script:HistoryEmptyText.Visibility = [System.Windows.Visibility]::Collapsed
        }
        else {
            $script:HistoryEmptyText.Visibility = [System.Windows.Visibility]::Visible
        }
        $line = ('{0} run(s) from {1} log file(s).' -f $script:HistoryEntries.Count, $browse.ExaminedFiles)
        if ($browse.MalformedLines -gt 0) {
            $line += (' Skipped {0} malformed log line(s).' -f $browse.MalformedLines)
        }
        if ($cfgFailed) {
            $line += ' Config could not be loaded; using the default log folder.'
        }
        $script:HistoryStatusText.Text = $line
        & $script:RenderHistoryDetail
        $script:ExportRunButton.IsEnabled = $false
    }

    $script:SetTestAlertButton = {
        param([int]$NotifierCount)
        # The button tests the config on disk; with zero notifiers there is
        # nothing to test, so it stays disabled until one is saved.
        if ($NotifierCount -gt 0) {
            $script:TestAlertButton.IsEnabled = $true
            if ([string]::IsNullOrEmpty([string]$script:TestAlertStatusText.Text)) {
                $script:TestAlertStatusText.Text = 'Sends a clearly labeled sample notification.'
            }
        }
        else {
            $script:TestAlertButton.IsEnabled = $false
            $script:TestAlertStatusText.Text = 'Add and save a notifier to test alert delivery.'
        }
    }

    $script:ShowFolderDialog = {
        # Modal folder picker for the report export (the plan locks
        # WinForms FolderBrowserDialog; WinForms interop on the STA thread
        # is apartment-safe under WPF). The assembly loads lazily on first
        # use so module import and GUI startup never touch WinForms.
        # Returns the chosen path, or $null when cancelled.
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
            $dlg.Description = 'Choose the folder for the exported report'
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                $p = ([string]$dlg.SelectedPath).Trim()
                if ($p) { return $p }
                return $null
            }
            return $null
        }
        catch {
            $script:ExportStatusText.Text = ('Folder chooser failed: ' + $_.Exception.Message)
            return $null
        }
    }

    $script:ExportSelectedRun = {
        # Exports the selected historical run through Export-PSDKReport
        # (the production renderer is reused as-is). The title carries the
        # run's own stamp because the renderer would otherwise stamp
        # 'Generated: UtcNow' with no run identity.
        if ($null -eq $script:SelectedHistoryRun) { return }
        $folder = & $script:ShowFolderDialog
        if (-not $folder) { return }
        $format = ([string]$script:HistoryFormatCombo.SelectedItem).Trim()
        if ($format -notin @('Html', 'Markdown', 'Both')) { $format = 'Html' }
        $base = Get-PSDKGuiExportBaseName -Run $script:SelectedHistoryRun
        $title = Get-PSDKGuiExportTitle -Run $script:SelectedHistoryRun
        $target = Join-Path $folder $base
        try {
            # Bare assignment: Export-PSDKReport comma-wraps its return, so
            # @(call) would nest the written-file list one level (same M2
            # comma-return trap as Send-PSDKAlert).
            $written = Export-PSDKReport -Results @($script:SelectedHistoryRun.Results) `
                -Format $format -Path $target -Title $title -ErrorAction Stop
            $names = (@($written | ForEach-Object { [System.IO.Path]::GetFileName([string]$_) })) -join ', '
            $script:ExportStatusText.Text = ('Exported to ' + $folder + ': ' + $names)
        }
        catch {
            $script:ExportStatusText.Text = ('Export failed: ' + $_.Exception.Message)
        }
    }

    $script:SendTestAlert = {
        # Sends the clearly labeled sample payload through the saved
        # notifiers. Unsaved editor edits are offered to be saved first
        # (same contract as Run Now: the action uses the config on disk).
        # Per-notifier results render as display lines; the engine masks
        # secrets before they ever reach this UI.
        if (& $script:HasUnsavedSettingsChanges) {
            $answer = [System.Windows.MessageBox]::Show(
                'Settings have unsaved changes. The test alert uses the settings file on disk. Save now?',
                'PSDiagKit',
                [System.Windows.MessageBoxButton]::YesNoCancel,
                [System.Windows.MessageBoxImage]::Question)
            if ($answer -eq [System.Windows.MessageBoxResult]::Cancel) { return }
            if ($answer -eq [System.Windows.MessageBoxResult]::Yes) {
                $saved = & $script:SaveSettings
                if (-not $saved) { return }
            }
        }
        $cfg = $null
        try { $cfg = Set-PSDKConfig -Path $configPath -ErrorAction Stop }
        catch {
            $script:TestAlertStatusText.Text = ('Test alert failed: ' + $_.Exception.Message)
            return
        }
        $notifiers = @()
        if ($cfg -and $cfg.PSObject.Properties['Notifiers']) { $notifiers = @($cfg.Notifiers) }
        if ($notifiers.Count -eq 0) {
            $script:TestAlertStatusText.Text = 'No notifiers in the saved settings. Add one, then test again.'
            return
        }
        $payload = New-PSDKGuiTestAlertPayload
        $script:TestAlertButton.IsEnabled = $false
        $script:TestAlertStatusText.Text = 'Sending test alert...'
        try {
            # Bare assignment: Send-PSDKAlert comma-wraps its return, so
            # @(call) would nest the result array one level (the M2
            # comma-return trap; the M4 mocked-webhook test proves it).
            $results = Send-PSDKAlert -Results $payload.Results -Config $cfg -Title $payload.Title -Force -ErrorAction Stop
            $lines = @(ConvertTo-PSDKGuiAlertStatusLines -AlertResults @($results))
            if ($lines.Count -eq 0) {
                $script:TestAlertStatusText.Text = 'No notifier was eligible to send (check the Enabled flags and types).'
            }
            else {
                $script:TestAlertStatusText.Text = [string]::Join([Environment]::NewLine, $lines)
            }
        }
        catch {
            $script:TestAlertStatusText.Text = ('Test alert failed: ' + $_.Exception.Message)
        }
        finally {
            # Re-evaluate the enabled state from the resolved config rather
            # than blindly re-enabling (a settings change could have
            # removed the notifiers in between).
            $count = 0
            if ($cfg -and $cfg.PSObject.Properties['Notifiers']) { $count = @($cfg.Notifiers).Count }
            & $script:SetTestAlertButton $count
        }
    }

    # ---------- M5 schedule control ----------
    # State (UI thread only): ScheduleState is the shaped object from
    # Get-PSDKGuiScheduleState. Handlers re-read the state after every
    # mutation so the lines and button states never drift from Task
    # Scheduler. All task mutations run synchronously on this STA thread
    # (registration is fast); the acting button disables for the duration
    # so a double-click cannot race.

    $script:ScheduleState = $null

    $script:SetScheduleButtons = {
        param($State)
        # Install is always available (it replaces a stale registration);
        # enable/disable/remove follow the registered state.
        $installed = ($null -ne $State -and $State.Installed)
        $script:ScheduleEnableButton.IsEnabled = ($installed -and -not $State.Enabled)
        $script:ScheduleDisableButton.IsEnabled = ($installed -and $State.Enabled)
        $script:ScheduleRemoveButton.IsEnabled = $installed
    }

    $script:RefreshSchedule = {
        # Re-reads Task Scheduler and re-renders the state lines, the
        # config-path mismatch warning, the time field (seeded from the
        # registered trigger), and the button states. $configPath is the
        # GUI's own config path (runspace arg); the mismatch comparison
        # uses it as the reference.
        $state = Get-PSDKGuiScheduleState
        $script:ScheduleState = $state
        if ($state.Error) {
            $script:ScheduleStatusText.Text = ('Schedule state unavailable: ' + $state.Error)
            $script:ScheduleStateList.ItemsSource = @()
            $script:ScheduleMismatchText.Text = ''
            $script:ScheduleMismatchText.Visibility = [System.Windows.Visibility]::Collapsed
            & $script:SetScheduleButtons $null
            return
        }
        $script:ScheduleStateList.ItemsSource = @(ConvertTo-PSDKGuiScheduleStateLines -State $state)
        $mismatch = $false
        if ($state.Installed) {
            $mismatch = Get-PSDKGuiScheduleMismatch -TaskConfigPath ([string]$state.ConfigPath) `
                -GuiConfigPath ([string]$configPath)
        }
        if ($mismatch) {
            $script:ScheduleMismatchText.Text = ('Warning: the scheduled task uses a different config file than this GUI (' + [string]$state.ConfigPath + '). Results the task writes will not appear here. Install / Update from this GUI to align them.')
            $script:ScheduleMismatchText.Visibility = [System.Windows.Visibility]::Visible
        }
        else {
            $script:ScheduleMismatchText.Text = ''
            $script:ScheduleMismatchText.Visibility = [System.Windows.Visibility]::Collapsed
        }
        $at = ([string]$state.At).Trim()
        if ($state.Installed -and $at) {
            # Seed the time field from the registered trigger so a refresh
            # never shows a stale or default time.
            $script:ScheduleAtText.Text = $at
        }
        & $script:SetScheduleButtons $state
        if ($state.Installed) {
            $script:ScheduleStatusText.Text = 'Schedule state refreshed.'
        }
        else {
            $script:ScheduleStatusText.Text = 'No PSDiagKit scheduled task is registered.'
        }
    }

    $script:InvokeBundledTaskScript = {
        param([string]$ScriptName, [string[]]$ScriptArgs)
        # Runs a bundled task script from the module's tools\ folder.
        # -WarningVariable captures the script's Write-Warning stream (the
        # S4U-denied fallback notice) so the tab can surface it; the
        # script's own output lines join the action status. Returns the
        # combined text, or an error string when the script is missing or
        # fails.
        $scriptPath = Get-PSDKGuiBundledTaskScript -Name $ScriptName
        if (-not $scriptPath) {
            return ('The bundled script ' + $ScriptName + ' was not found in the module tools folder. Re-run the PSDiagKit installer.')
        }
        $warnings = @()
        $output = @()
        try {
            $output = @(& $scriptPath @ScriptArgs -WarningVariable warnings -ErrorAction Stop)
        }
        catch {
            return ('Task script failed: ' + $_.Exception.Message)
        }
        $parts = @()
        $outText = (@($output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })) -join ' '
        if ($outText) { $parts += $outText }
        $warnText = (@($warnings | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })) -join ' '
        if ($warnText) { $parts += ('Warning: ' + $warnText) }
        if ($parts.Count -eq 0) { return 'Done.' }
        return ($parts -join [Environment]::NewLine)
    }

    $script:InstallScheduledTask = {
        # Registers (or replaces) the daily task via the bundled script:
        # -Force replaces a stale registration, -ConfigPath aligns the
        # task with this GUI's config path, -At carries the validated
        # time field. Replacing an existing task asks first.
        $timeError = Get-PSDKGuiScheduleTimeError -Text ([string]$script:ScheduleAtText.Text)
        if ($timeError) {
            $script:ScheduleActionStatusText.Text = $timeError
            return
        }
        if ($script:ScheduleState -and $script:ScheduleState.Installed) {
            $answer = [System.Windows.MessageBox]::Show(
                'A PSDiagKit scheduled task already exists. Replace it with the daily time and config path shown on this tab?',
                'PSDiagKit',
                [System.Windows.MessageBoxButton]::YesNoCancel,
                [System.Windows.MessageBoxImage]::Question)
            if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }
        }
        $script:ScheduleInstallButton.IsEnabled = $false
        $script:ScheduleActionStatusText.Text = 'Registering the scheduled task...'
        try {
            $at = ([string]$script:ScheduleAtText.Text).Trim()
            $result = & $script:InvokeBundledTaskScript 'Install-PSDKTask.ps1' @(
                '-At', $at, '-ConfigPath', ([string]$configPath), '-Force')
            $script:ScheduleActionStatusText.Text = $result
        }
        finally {
            & $script:RefreshSchedule
            # Defensive: SetScheduleButtons never touches the install
            # button, but a refresh failure must not leave it disabled.
            $script:ScheduleInstallButton.IsEnabled = $true
        }
    }

    $script:SetScheduledTaskEnabled = {
        param([bool]$Enable)
        # Enables or disables the registered task. No bundled script
        # exists for these verbs, so the ScheduledTasks cmdlets run
        # directly; a failure surfaces as the action status line.
        if (-not $script:ScheduleState -or -not $script:ScheduleState.Installed) { return }
        $label = 'disabled'
        $button = $script:ScheduleDisableButton
        if ($Enable) { $label = 'enabled'; $button = $script:ScheduleEnableButton }
        $button.IsEnabled = $false
        $taskName = [string]$script:ScheduleState.TaskName
        try {
            if ($Enable) {
                $null = Enable-ScheduledTask -TaskName $taskName -ErrorAction Stop
            }
            else {
                $null = Disable-ScheduledTask -TaskName $taskName -ErrorAction Stop
            }
            $script:ScheduleActionStatusText.Text = ('Scheduled task ' + $label + '.')
        }
        catch {
            $script:ScheduleActionStatusText.Text = ('Task change failed: ' + $_.Exception.Message)
        }
        finally {
            & $script:RefreshSchedule
        }
    }

    $script:RemoveScheduledTask = {
        # Removes the registered task via the bundled uninstall script
        # (it stops a running task before unregistering). Destructive, so
        # a YesNoCancel confirmation precedes it; the module and config
        # are left untouched by the script.
        if (-not $script:ScheduleState -or -not $script:ScheduleState.Installed) { return }
        $answer = [System.Windows.MessageBox]::Show(
            'Remove the PSDiagKit scheduled task? The module and its settings stay installed.',
            'PSDiagKit',
            [System.Windows.MessageBoxButton]::YesNoCancel,
            [System.Windows.MessageBoxImage]::Question)
        if ($answer -ne [System.Windows.MessageBoxResult]::Yes) { return }
        $script:ScheduleRemoveButton.IsEnabled = $false
        $script:ScheduleActionStatusText.Text = 'Removing the scheduled task...'
        try {
            $result = & $script:InvokeBundledTaskScript 'Uninstall-PSDKTask.ps1' @()
            $script:ScheduleActionStatusText.Text = $result
        }
        finally {
            & $script:RefreshSchedule
        }
    }

    # ---------- Run Now orchestration ----------
    # The background script's final act is always $dispatcher.BeginInvoke
    # with a summary hashtable, even on failure, so the callback is the
    # single completion signal. The elapsed timer also polls the async
    # lifecycle: if the pipeline retires but the callback never fired, the
    # script died before that final step and EndInvoke surfaces the error
    # inline. Disposal happens only after the callback fired AND the
    # pipeline completed, so the worker is never torn down mid-script.
    $script:Timer = New-Object System.Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $script:Timer.Add_Tick({
        # The pure decision function owns the top-level state machine;
        # this handler does the UI work for each decision. Idle until a
        # run starts; after the callback fires (RunCompleted) the guard
        # must keep ticking so the worker disposal below runs once the
        # async pipeline retires too (the plan's contract: callback
        # fired AND async completed, then dispose + stop).
        $decision = Get-PSDKGuiTickDecision `
            -RunInFlight ([bool]$script:RunInFlight) `
            -RunCompleted ([bool]$script:RunCompleted) `
            -AsyncRetired ($null -eq $script:BgAsync -or $script:BgAsync.IsCompleted)
        if ($decision -eq 'idle') { return }
        if ($decision -eq 'running' -and $script:ElapsedStart -ne [datetime]::MinValue) {
            $elapsed = ([datetime]::UtcNow - $script:ElapsedStart).TotalSeconds
            $script:ElapsedText.Text = ('Running... {0:0.0} s' -f $elapsed)
        }
        if ($script:RunCompleted) {
            if ($decision -eq 'disposed') {
                try { if ($script:BgAsync) { $null = $script:BgPs.EndInvoke($script:BgAsync) } } catch { }
                try { if ($script:BgPs) { $script:BgPs.Dispose() } } catch { }
                try { if ($script:BgRs) { $script:BgRs.Close() } } catch { }
                $script:BgPs = $null
                $script:BgRs = $null
                $script:BgAsync = $null
                $script:Timer.Stop()
            }
            return
        }
        if ($script:BgAsync -and $script:BgAsync.IsCompleted) {
            $script:RetiredTicks++
            if ($script:RetiredTicks -ge 2) {
                # Two ticks retired without the callback: the script died
                # before its final BeginInvoke. Give a queued callback one
                # honest chance via EndInvoke, then fail inline.
                $script:RunInFlight = $false
                $script:ElapsedText.Visibility = [System.Windows.Visibility]::Collapsed
                & $script:SetRunNowEnabled $true
                $errorMsg = 'the background run stopped without reporting'
                $clean = $false
                try { $null = @($script:BgPs.EndInvoke($script:BgAsync)); $clean = $true } catch { }
                if (-not $clean) {
                    if ($script:BgPs.InvocationStateInfo -and $script:BgPs.InvocationStateInfo.Error) {
                        $errorMsg = [string]$script:BgPs.InvocationStateInfo.Error
                    }
                    & $script:SetStatusText ('Run failed: ' + $errorMsg)
                }
                try { $script:BgPs.Dispose() } catch { }
                try { $script:BgRs.Close() } catch { }
                $script:BgPs = $null
                $script:BgRs = $null
                $script:BgAsync = $null
                $script:Timer.Stop()
            }
        }
    })

    $script:SetRunNowEnabled = {
        param([bool]$Enabled)
        $script:RunNowButton.IsEnabled = $Enabled
    }

    $script:StartBackgroundRun = {
        if ($script:RunInFlight) { return }
        $script:RunInFlight = $true
        $script:RunCompleted = $false
        $script:RetiredTicks = 0
        $script:ElapsedStart = [datetime]::UtcNow
        & $script:SetRunNowEnabled $false
        $script:ElapsedText.Visibility = [System.Windows.Visibility]::Visible
        $script:ElapsedText.Text = 'Running... 0.0 s'
        & $script:SetStatusText 'Running checks...'

        $callback = {
            param($summary)
            # Runs on the UI thread via the background script's BeginInvoke.
            $script:RunInFlight = $false
            $script:RunCompleted = $true
            $script:ElapsedText.Visibility = [System.Windows.Visibility]::Collapsed
            & $script:SetRunNowEnabled $true
            if ($summary -and $summary.Ok) {
                $rows = @($summary.Rows)
                & $script:RenderRows $rows
                & $script:SetCards $rows
                $line = 'Completed: {0} check(s).' -f [int]$summary.Count
                if ($summary.Note) { $line = [string]$summary.Note }
                & $script:SetStatusText $line
            }
            else {
                $err = 'the background run reported no result'
                if ($summary -and $summary.Error) { $err = [string]$summary.Error }
                & $script:SetStatusText ('Run failed: ' + $err)
            }
            # A completed run may have produced a report: refresh discovery.
            $cfg = $null
            try { $cfg = Set-PSDKConfig -Path $configPath -ErrorAction Stop } catch { $cfg = $null }
            $script:LatestReport = Get-PSDKGuiLatestReport -Config $cfg
            & $script:SetReportButton
            # The run just appended to the JSONL log: refresh the history
            # browse list so the new run shows without a manual refresh.
            & $script:RefreshHistory
        }
        # BeginInvoke binds a concrete delegate type; an uncast scriptblock
        # cannot bind to its overloads (probe-verified), so cast here.
        $callback = [System.Windows.Threading.DispatcherOperationCallback]$callback

        # All runspace setup lives inside the try: a failure at any step
        # (Open, Create, AddScript, BeginInvoke) must fail inline rather
        # than escape the click handler. try/catch shares scope, so the
        # catch cleans up the locals (the $script: vars may not be
        # assigned yet when setup fails early).
        $bgRs = $null
        $bgPs = $null
        try {
            $bgRs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
            $bgRs.ApartmentState = [System.Threading.ApartmentState]::MTA
            $bgRs.Open()
            $bgPs = [System.Management.Automation.PowerShell]::Create()
            $bgPs.Runspace = $bgRs
            $null = $bgPs.AddScript($bgScriptText)
            $null = $bgPs.AddArgument($manifestPath)
            $null = $bgPs.AddArgument($configPath)
            $null = $bgPs.AddArgument([System.Windows.Threading.Dispatcher]::CurrentDispatcher)
            $null = $bgPs.AddArgument($callback)
            $script:BgPs = $bgPs
            $script:BgRs = $bgRs
            $script:BgAsync = $bgPs.BeginInvoke()
        }
        catch {
            # Runspace setup failed before the script could start: fail inline.
            $script:RunInFlight = $false
            $script:ElapsedText.Visibility = [System.Windows.Visibility]::Collapsed
            & $script:SetRunNowEnabled $true
            & $script:SetStatusText ('Run failed: ' + $_.Exception.Message)
            try { if ($bgPs) { $bgPs.Dispose() } } catch { }
            try { if ($bgRs) { $bgRs.Close() } } catch { }
            $script:BgPs = $null
            $script:BgRs = $null
            $script:BgAsync = $null
            return
        }
        $script:Timer.Start()
    }

    $script:RunNowButton.Add_Click({
        # M3: a run always uses the config file on disk, so warn before
        # running when the settings form holds unsaved edits. Yes saves
        # first (a failed save aborts the run); No runs with the file as
        # it is; Cancel aborts.
        if (& $script:HasUnsavedSettingsChanges) {
            $answer = [System.Windows.MessageBox]::Show(
                'Settings have unsaved changes. The run uses the settings file on disk. Save now?',
                'PSDiagKit',
                [System.Windows.MessageBoxButton]::YesNoCancel,
                [System.Windows.MessageBoxImage]::Question)
            if ($answer -eq [System.Windows.MessageBoxResult]::Cancel) { return }
            if ($answer -eq [System.Windows.MessageBoxResult]::Yes) {
                $saved = & $script:SaveSettings
                if (-not $saved) { return }
            }
        }
        & $script:StartBackgroundRun
    })

    # ---------- Open latest report ----------
    $script:OpenReportButton.Add_Click({
        if (-not $script:LatestReport) { return }
        try {
            Start-Process -FilePath ([string]$script:LatestReport) -ErrorAction Stop
        }
        catch {
            & $script:SetStatusText ('Could not open the report: ' + $_.Exception.Message)
        }
    })

    # ---------- M3 settings: event wiring ----------
    # Seed every combo from the spec's allowed set so the user can switch
    # values; populate only selects (it adds a non-conforming configured
    # value for visibility, never the options).
    foreach ($id in @($script:SettingsSpec.Keys)) {
        if ($id -eq 'Notifiers') { continue }
        $field = $script:SettingsSpec[$id]
        if ($field.Kind -ne 'Combo') { continue }
        $ctl = $script:SettingsControls[$id]
        foreach ($allowed in @($field.Allowed)) {
            if (@($ctl.Items) -cnotcontains $allowed) { $null = $ctl.Items.Add($allowed) }
        }
    }

    # Live dirty tracking: any field edit refreshes the status line so the
    # unsaved-changes indicator (and the Run Now prompt) stay honest.
    foreach ($id in @($script:SettingsSpec.Keys)) {
        if ($id -eq 'Notifiers') { continue }
        $ctl = $script:SettingsControls[$id]
        if ($ctl -is [System.Windows.Controls.CheckBox]) {
            $ctl.Add_Click({ & $script:UpdateSettingsStatus })
        }
        elseif ($ctl -is [System.Windows.Controls.ComboBox]) {
            $ctl.Add_SelectionChanged({ & $script:UpdateSettingsStatus })
        }
        else {
            $ctl.Add_TextChanged({ & $script:UpdateSettingsStatus })
        }
    }

    $script:SaveSettingsButton.Add_Click({
        $null = & $script:SaveSettings
    })

    $script:RevertSettingsButton.Add_Click({
        & $script:PopulateSettingsForm
    })

    $script:OpenConfigFileButton.Add_Click({
        try {
            Start-Process -FilePath ([string]$configPath) -ErrorAction Stop
        }
        catch {
            $script:ConfigErrorText.Text = ('Could not open the config file: ' + $_.Exception.Message)
        }
    })

    # Notifier type options (added in code so the editor stays in step
    # with the validation rules in the module helpers).
    $null = $script:NotifierType.Items.Add('ntfy')
    $null = $script:NotifierType.Items.Add('webhook')
    $script:NotifierType.Add_SelectionChanged({
        & $script:SetNotifierEditorVisibility ([string]$script:NotifierType.SelectedItem)
    })
    $script:NotifierList.Add_SelectionChanged({
        & $script:LoadNotifierEditor
    })

    $script:AddNtfyButton.Add_Click({
        $script:NotifierDraft += [pscustomobject]@{ Type = 'ntfy'; Server = ''; Topic = ''; Priority = 3 }
        & $script:RenderNotifierList
        $script:NotifierList.SelectedIndex = @($script:NotifierDraft).Count - 1
        $script:NotifierErrorText.Text = ''
        & $script:UpdateSettingsStatus
    })

    $script:AddWebhookButton.Add_Click({
        $script:NotifierDraft += [pscustomobject]@{ Type = 'webhook'; Url = '' }
        & $script:RenderNotifierList
        $script:NotifierList.SelectedIndex = @($script:NotifierDraft).Count - 1
        $script:NotifierErrorText.Text = ''
        & $script:UpdateSettingsStatus
    })

    $script:RemoveNotifierButton.Add_Click({
        $idx = $script:NotifierList.SelectedIndex
        if ($idx -lt 0 -or $idx -ge @($script:NotifierDraft).Count) { return }
        $list = @($script:NotifierDraft)
        $new = @()
        for ($i = 0; $i -lt $list.Count; $i++) { if ($i -ne $idx) { $new += $list[$i] } }
        $script:NotifierDraft = $new
        & $script:RenderNotifierList
        if ($new.Count -gt 0) {
            $script:NotifierList.SelectedIndex = [math]::Min($idx, $new.Count - 1)
        }
        else {
            & $script:LoadNotifierEditor
        }
        $script:NotifierErrorText.Text = ''
        & $script:UpdateSettingsStatus
    })

    $script:UpdateNotifierButton.Add_Click({
        $idx = $script:NotifierList.SelectedIndex
        if ($idx -lt 0 -or $idx -ge @($script:NotifierDraft).Count) {
            $script:NotifierErrorText.Text = 'Select a notifier to update.'
            return
        }
        $type = ([string]$script:NotifierType.SelectedItem).Trim()
        if ($type -notin @('ntfy', 'webhook')) {
            $script:NotifierErrorText.Text = 'Choose a type (ntfy or webhook) before updating.'
            return
        }
        $list = @($script:NotifierDraft)
        $old = $list[$idx]
        if ($old -isnot [pscustomobject]) {
            $script:NotifierErrorText.Text = 'The selected notifier is not a valid object.'
            return
        }
        # Start from the existing entry so unknown keys (Click, Enabled,
        # TokenFile when untouched) survive the update.
        $updated = [pscustomobject]@{ }
        foreach ($p in $old.PSObject.Properties) {
            $null = $updated | Add-Member -MemberType NoteProperty -Name $p.Name -Value $p.Value
        }
        # Type-specific fields are rebuilt from the editor; fields that
        # do not belong to the new type are dropped so a type switch does
        # not leave stale keys behind.
        foreach ($key in @('Server', 'Topic', 'Priority', 'Url')) {
            if ($updated.PSObject.Properties[$key]) { $null = $updated.PSObject.Properties.Remove($key) }
        }
        if ($type -eq 'ntfy') {
            $null = $updated | Add-Member -MemberType NoteProperty -Name Server -Value ([string]$script:NotifierServer.Text).Trim()
            $null = $updated | Add-Member -MemberType NoteProperty -Name Topic -Value ([string]$script:NotifierTopic.Text).Trim()
            $pTxt = ([string]$script:NotifierPriority.Text).Trim()
            if ($pTxt) {
                $pNum = 0
                if ([int]::TryParse($pTxt, [ref]$pNum)) {
                    $null = $updated | Add-Member -MemberType NoteProperty -Name Priority -Value $pNum
                }
                else {
                    # Keep the raw text so save validation reports it.
                    $null = $updated | Add-Member -MemberType NoteProperty -Name Priority -Value $pTxt
                }
            }
        }
        else {
            $null = $updated | Add-Member -MemberType NoteProperty -Name Url -Value ([string]$script:NotifierUrl.Text).Trim()
        }
        $tTxt = ([string]$script:NotifierTokenFile.Text).Trim()
        if ($tTxt) {
            $null = $updated | Add-Member -MemberType NoteProperty -Name TokenFile -Value $tTxt
        }
        elseif ($updated.PSObject.Properties['TokenFile']) {
            # An empty token-file field clears the setting instead of
            # silently keeping the old path.
            $null = $updated.PSObject.Properties.Remove('TokenFile')
        }
        if ($updated.PSObject.Properties['Type']) {
            $updated.PSObject.Properties['Type'].Value = $type
        }
        else {
            $null = $updated | Add-Member -MemberType NoteProperty -Name Type -Value $type
        }
        $list[$idx] = $updated
        $script:NotifierDraft = $list
        & $script:RenderNotifierList
        $script:NotifierList.SelectedIndex = $idx
        $script:NotifierErrorText.Text = ''
        & $script:UpdateSettingsStatus
    })

    # ---------- M4 event wiring ----------
    $script:RefreshHistoryButton.Add_Click({
        & $script:RefreshHistory
    })

    $script:HistoryRunsList.Add_SelectionChanged({
        # ListBox index 0 is the newest run (HistoryEntries order); the
        # index-aligned HistoryRuns array maps the selection back to the
        # run object the export uses.
        $idx = $script:HistoryRunsList.SelectedIndex
        if ($idx -ge 0 -and $idx -lt @($script:HistoryRuns).Count) {
            $script:SelectedHistoryRun = $script:HistoryRuns[$idx]
            $script:ExportRunButton.IsEnabled = $true
        }
        else {
            $script:SelectedHistoryRun = $null
            $script:ExportRunButton.IsEnabled = $false
        }
        & $script:RenderHistoryDetail
    })

    $script:ExportRunButton.Add_Click({
        & $script:ExportSelectedRun
    })

    $script:TestAlertButton.Add_Click({
        & $script:SendTestAlert
    })

    # ---------- M5 schedule event wiring ----------
    $script:ScheduleHintText.Text = 'Install / Update replaces the registration with the daily time and config path shown on this tab.'

    $script:RefreshScheduleButton.Add_Click({
        & $script:RefreshSchedule
    })

    $script:ScheduleInstallButton.Add_Click({
        & $script:InstallScheduledTask
    })

    $script:ScheduleEnableButton.Add_Click({
        & $script:SetScheduledTaskEnabled $true
    })

    $script:ScheduleDisableButton.Add_Click({
        & $script:SetScheduledTaskEnabled $false
    })

    $script:ScheduleRemoveButton.Add_Click({
        & $script:RemoveScheduledTask
    })

    # ---------- initial dashboard load ----------
    $config = $null
    $configError = ''
    try {
        $config = Set-PSDKConfig -Path $configPath -ErrorAction Stop
    }
    catch {
        $configError = $_.Exception.Message
    }

    $logDir = Get-PSDKLogDirectory -Config $config
    $latest = Get-PSDKGuiLatestRun -LogDirectory $logDir

    if ($configError) {
        & $script:SetStatusText ('Configuration could not be loaded: ' + $configError)
        & $script:RenderRows @()
        & $script:SetCards @()
    }
    elseif ($latest.Run) {
        $rows = ConvertTo-PSDKGuiResultRows -Results @($latest.Run.Results)
        & $script:RenderRows $rows
        & $script:SetCards $rows
        $started = $latest.Run.StartedUtc.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        $line = 'Latest run {0} UTC: {1} check(s), {2} pass, {3} warn, {4} fail, {5} skip.' -f `
            $started, $rows.Count, `
            @($rows | Where-Object { $_.Status -eq 'Pass' }).Count, `
            @($rows | Where-Object { $_.Status -eq 'Warn' }).Count, `
            @($rows | Where-Object { $_.Status -eq 'Fail' }).Count, `
            @($rows | Where-Object { $_.Status -eq 'Skip' }).Count
        if ($latest.History.MalformedLines -gt 0) {
            $line += ' Skipped {0} malformed log line(s).' -f $latest.History.MalformedLines
        }
        & $script:SetStatusText $line
    }
    else {
        & $script:RenderRows @()
        & $script:SetCards @()
        $line = 'No diagnostic runs recorded yet. Use Run Now to collect the first results.'
        if ($latest.History.MalformedLines -gt 0) {
            $line += ' Skipped {0} malformed log line(s).' -f $latest.History.MalformedLines
        }
        & $script:SetStatusText $line
    }

    $script:LatestReport = Get-PSDKGuiLatestReport -Config $config
    & $script:SetReportButton

    # ---------- initial settings load ----------
    & $script:PopulateSettingsForm

    # ---------- M4 initial load ----------
    # Seed the export-format combo from the allowed set; default the
    # selection to the configured report format (Html when absent or
    # non-conforming). Populate the history browse list and set the test
    # alert button state from the loaded config.
    foreach ($fmt in @('Html', 'Markdown', 'Both')) {
        $null = $script:HistoryFormatCombo.Items.Add($fmt)
    }
    $fmtDefault = 'Html'
    if ($config -and $config.PSObject.Properties['Reports'] -and
        $config.Reports.PSObject.Properties['Format']) {
        $cfgFmt = ([string]$config.Reports.Format).Trim()
        if ($cfgFmt -in @('Html', 'Markdown', 'Both')) { $fmtDefault = $cfgFmt }
    }
    $script:HistoryFormatCombo.SelectedItem = $fmtDefault
    & $script:RefreshHistory
    $notifierCount = 0
    if ($config -and $config.PSObject.Properties['Notifiers']) { $notifierCount = @($config.Notifiers).Count }
    & $script:SetTestAlertButton $notifierCount

    # ---------- M5 initial load ----------
    # Read the scheduled-task state once at startup so the tab opens with
    # real values; a scheduler hiccup degrades to the status line, never
    # to a startup failure.
    & $script:RefreshSchedule

    $window.ShowDialog() | Out-Null
    [pscustomobject]@{ Ok = $true; Error = '' }
}
catch {
    # Flatten the full exception chain (WPF dispatcher rethrows hide the
    # original script-block error) so the caller sees the real cause.
    $errText = $_.ToString()
    $stack = ''
    try { $stack = [string]$_.ScriptStackTrace } catch { $stack = '' }
    if ($stack) { $errText += "`nStack: $stack" }
    $inner = $null
    try { $inner = $_.Exception.InnerException } catch { $inner = $null }
    while ($inner) {
        $errText += "`nInner: " + $inner.ToString()
        try {
            if ($inner -is [System.Management.Automation.RuntimeException] -and $inner.ScriptStackTrace) {
                $errText += "`nInner stack: " + $inner.ScriptStackTrace
            }
        }
        catch { }
        $inner = $inner.InnerException
    }
    [pscustomobject]@{ Ok = $false; Error = $errText }
}
'@).AddArgument($xamlPath).AddArgument($manifestPath).AddArgument($configPath).AddArgument($bgScriptText)
            $output = @($ps.Invoke())
        }
        finally {
            $ps.Dispose()
        }
    }
    finally {
        $runspace.Close()
    }

    $result = $null
    if (@($output).Count -gt 0) { $result = @($output)[0] }
    if (-not $result -or -not $result.Ok) {
        $detail = 'the GUI runspace returned no result'
        if ($result -and $result.Error) { $detail = [string]$result.Error }
        throw "PSDiagKit GUI failed to start. $detail"
    }
}