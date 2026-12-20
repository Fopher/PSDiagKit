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

    $script:RenderRows = {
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

    $script:RunNowButton.Add_Click({ & $script:StartBackgroundRun })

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