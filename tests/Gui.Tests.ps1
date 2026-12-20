# Pester tests for the PSDiagKit GUI (Show-PSDKGui hosting + helpers).
# Compatible with Pester 5.x and 6.x syntax. Run under Windows PowerShell 5.1 and 7.x.
#
# The XAML smoke test loads the window definition on a dedicated STA
# runspace and never shows it. Hosting-failure tests run a throwaway
# module copy in a child process of the current host, with a hard timeout,
# so a real window can never open inside the test session and a regression
# can never hang the suite.

BeforeAll {
    $script:RepoRoot = Split-Path -Parent $PSScriptRoot
    $script:GuiXamlPath = Join-Path $script:RepoRoot 'src\GuiWindow.xaml'

    function script:Invoke-PSDKGuiSTA {
        # Runs a scriptblock on a dedicated STA runspace; returns its output.
        # The apartment must be set before Open(); 5.1 has no
        # PowerShell.Create overload taking a runspace, so assign it after.
        param(
            [scriptblock]$ScriptBlock,
            [object[]]$Arguments = @()
        )
        $runspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::STA
        $runspace.Open()
        try {
            $ps = [System.Management.Automation.PowerShell]::Create()
            try {
                $ps.Runspace = $runspace
                $null = $ps.AddScript($ScriptBlock)
                foreach ($arg in $Arguments) { $null = $ps.AddArgument($arg) }
                return , @($ps.Invoke())
            }
            finally {
                $ps.Dispose()
            }
        }
        finally {
            $runspace.Close()
        }
    }

    function script:New-PSDKGuiModuleCopy {
        # Copies the minimal module skeleton (manifest, loader, src) to a
        # throwaway directory. Child-process tests never touch a real user
        # module path.
        param(
            [string]$BaseDirectory,
            [string]$Name
        )
        $dest = Join-Path $BaseDirectory $Name
        New-Item -ItemType Directory -Path $dest -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'PSDiagKit.psd1') -Destination $dest
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'PSDiagKit.psm1') -Destination $dest
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'src') -Destination $dest -Recurse
        return $dest
    }

    function script:Invoke-PSDKGuiChild {
        # Runs script text in a child process of the current host with a
        # hard timeout; returns exit code, combined output, and a timeout
        # flag. Kills the child on timeout so the suite can never hang.
        param(
            [string]$BaseDirectory,
            [string]$ScriptText,
            [int]$TimeoutMs = 45000
        )
        $scriptFile = Join-Path $BaseDirectory ('psdk-child-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        $encoding = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($scriptFile, $ScriptText, $encoding)
        $exe = (Get-Process -Id $PID).Path
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $scriptFile)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            # The child may exit in the window between the timeout firing
            # and the kill; treat that race as a normal completion.
            if (-not $proc.HasExited) {
                try { $proc.Kill() } catch { $null = $_ }
            }
            try { $proc.WaitForExit() } catch { $null = $_ }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }
        $proc.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            Output   = ($stdout.Result + [Environment]::NewLine + $stderr.Result)
            TimedOut = $false
        }
    }

    function script:Get-PSDKGuiQuoteSafePath {
        # Escapes a path for interpolation into single-quoted strings in
        # generated child scripts (doubles embedded single quotes).
        param([string]$Path)
        return ($Path -replace "'", "''")
    }

    # Imports the repo module once so the helper Describes can reach the
    # script-scoped GUI functions through InModuleScope. The M1 hosting
    # tests keep using child-process module copies and are unaffected.
    Import-Module (Join-Path $script:RepoRoot 'PSDiagKit.psd1') -Force
}

Describe 'Show-PSDKGui WPF hosting' {
    It 'GuiWindow.xaml loads as a Window on an STA thread and is never shown' {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $result = Invoke-PSDKGuiSTA -ScriptBlock {
            param($path)
            $ErrorActionPreference = 'Stop'
            $text = [System.IO.File]::ReadAllText($path)
            $window = [System.Windows.Markup.XamlReader]::Parse($text)
            [pscustomobject]@{
                Type    = $window.GetType().FullName
                Title   = $window.Title
                IsShown = $window.IsVisible
            }
        } -Arguments @($script:GuiXamlPath)
        @($result)[0].Type | Should -Be 'System.Windows.Window'
        @($result)[0].Title | Should -Be 'PSDiagKit'
        @($result)[0].IsShown | Should -BeFalse
    }

    It 'module import exports Show-PSDKGui and loads no WPF assemblies' {
        $dest = New-PSDKGuiModuleCopy -BaseDirectory $TestDrive -Name 'ImportCopy'
        $destQ = Get-PSDKGuiQuoteSafePath -Path $dest
        $child = @"
`$ErrorActionPreference = 'Stop'
function Get-WpfAssemblies {
    @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object {
        `$name = `$_.GetName().Name
        (`$name -like 'Presentation*') -or (`$name -eq 'WindowsBase')
    } | ForEach-Object { `$_.FullName })
}
`$before = @(Get-WpfAssemblies)
Import-Module '$destQ\PSDiagKit.psd1' -Force
`$after = @(Get-WpfAssemblies)
`$cmd = Get-Command Show-PSDKGui -Module PSDiagKit -ErrorAction SilentlyContinue
Write-Output ('EXPORTED=' + [bool]`$cmd)
`$new = @(Compare-Object -ReferenceObject `$before -DifferenceObject `$after |
    Where-Object { `$_.SideIndicator -eq '=>' })
Write-Output ('WPF_NEW=' + `$new.Count)
Write-Output 'DONE'
"@
        $r = Invoke-PSDKGuiChild -BaseDirectory $TestDrive -ScriptText $child
        $r.TimedOut | Should -BeFalse -Because 'importing the module must be fast'
        $r.ExitCode | Should -Be 0 -Because "child import failed: $($r.Output)"
        $r.Output | Should -Match 'EXPORTED=True' -Because 'Show-PSDKGui must be exported'
        $r.Output | Should -Match 'WPF_NEW=0' -Because 'module import must never load WPF assemblies'
    }

    It 'corrupt and missing XAML surface as terminating errors without hanging' {
        $dest = New-PSDKGuiModuleCopy -BaseDirectory $TestDrive -Name 'FailureCopy'
        $destQ = Get-PSDKGuiQuoteSafePath -Path $dest
        $child = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$destQ\PSDiagKit.psd1' -Force
Set-Content -LiteralPath '$destQ\src\GuiWindow.xaml' -Value 'this is not valid xaml' -Encoding ASCII
try { Show-PSDKGui; Write-Output 'CASE1=NOERROR' }
catch { Write-Output ('CASE1=THREW|' + `$_.Exception.Message) }
Remove-Item -LiteralPath '$destQ\src\GuiWindow.xaml' -Force
try { Show-PSDKGui; Write-Output 'CASE2=NOERROR' }
catch { Write-Output ('CASE2=THREW|' + `$_.Exception.Message) }
Write-Output 'DONE'
"@
        $r = Invoke-PSDKGuiChild -BaseDirectory $TestDrive -ScriptText $child
        $r.TimedOut | Should -BeFalse -Because 'a failed GUI launch must not hang the caller'
        $r.ExitCode | Should -Be 0 -Because "child run failed: $($r.Output)"
        $r.Output | Should -Match 'CASE1=THREW\|PSDiagKit GUI failed to start' `
            -Because 'corrupt XAML must throw on the caller thread with the runspace detail'
        $r.Output | Should -Match 'CASE2=THREW\|PSDiagKit GUI definition not found' `
            -Because 'missing XAML must throw before any runspace is created'
    }
}

Describe 'PSDiagKit GUI helpers: run history discovery' {
    BeforeAll {
        function script:Get-GuiTestStamp {
            # Fixed timestamp fixture: a [datetime]'...Z' cast converts to
            # local time on both hosts, so parse with RoundtripKind to keep
            # Kind=Utc identically on 5.1 and 7.x.
            param([Parameter(Mandatory)][string]$Iso)
            return [datetime]::Parse(
                $Iso,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
        }

        function script:New-GuiTestResult {
            # Fixture builder: uses the production factory, then pins the
            # timestamp so clustering is deterministic.
            param(
                [Parameter(Mandatory)][string]$Name,
                [string]$Status = 'Pass',
                [string]$Message = '',
                [datetime]$TimestampUtc = [datetime]::UtcNow,
                [double]$DurationMs = 1.0,
                $Details = $null
            )
            $r = New-PSDKCheckResult -Name $Name -Status $Status -Message $Message -Details $Details -DurationMs $DurationMs
            $r.TimestampUtc = $TimestampUtc
            return $r
        }

        function script:Set-GuiLogLines {
            # Writes fixture JSONL lines in the exact Write-PSDKLog shape
            # (one compact JSON object per line, UTF-8 without BOM).
            param(
                [Parameter(Mandatory)][string]$Directory,
                [Parameter(Mandatory)][string]$FileName,
                [object[]]$Results = @()
            )
            if (-not (Test-Path -LiteralPath $Directory)) {
                New-Item -ItemType Directory -Path $Directory -Force | Out-Null
            }
            $file = Join-Path $Directory $FileName
            $encoding = New-Object System.Text.UTF8Encoding($false)
            $lines = @($Results | ForEach-Object { $_ | ConvertTo-Json -Depth 6 -Compress })
            [System.IO.File]::WriteAllText($file, (($lines -join [Environment]::NewLine) + [Environment]::NewLine), $encoding)
            return $file
        }
    }

    It 'returns zero runs for a missing log directory' {
        $dir = Join-Path $TestDrive 'no-such-logs'
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        @($r.Runs).Count | Should -Be 0
        $r.MalformedLines | Should -Be 0
        $r.ExaminedFiles | Should -Be 0
    }

    It 'ignores empty files and blank lines' {
        $dir = Join-Path $TestDrive 'empty-logs'
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @()
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        @($r.Runs).Count | Should -Be 0
        $r.MalformedLines | Should -Be 0
        $r.ExaminedFiles | Should -Be 1
    }

    It 'counts and skips malformed lines while keeping valid ones' {
        $dir = Join-Path $TestDrive 'malformed'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $good = New-GuiTestResult -Name 'Good' -TimestampUtc (Get-GuiTestStamp '2026-12-19T10:00:00Z')
        $lines = @(
            ($good | ConvertTo-Json -Depth 6 -Compress),
            'this is not json',
            '{"Status":"Pass","TimestampUtc":"2026-12-19T10:00:01Z"}',
            '{"Name":"NoStatus","TimestampUtc":"2026-12-19T10:00:02Z"}',
            '{"Name":"BadStamp","Status":"Pass","TimestampUtc":"not-a-date"}',
            '{"Name":"NoStamp","Status":"Pass"}',
            # Naive (zone-less) timestamp: still valid, not malformed; the
            # writer-quirk handling reads it as a UTC wall clock. Dated far
            # in the future so the run order below does not depend on the
            # machine time zone.
            '{"Name":"Naive","Status":"Skip","Message":"","Details":null,"DurationMs":1,"TimestampUtc":"2030-01-01T12:00:00"}'
        )
        [System.IO.File]::WriteAllLines(
            (Join-Path $dir 'psdk-20261219.jsonl'), $lines,
            (New-Object System.Text.UTF8Encoding($false)))
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        $r.MalformedLines | Should -Be 5
        @($r.Runs).Count | Should -Be 2
        $r.Runs[0].Results[0].Name | Should -Be 'Good'
        $r.Runs[1].Results[0].Name | Should -Be 'Naive'
        $r.Runs[1].Results[0].TimestampUtc.Kind | Should -Be ([System.DateTimeKind]::Utc) `
            -Because 'naive timestamps are normalized to UTC'
    }

    It 'parses valid lines into a single run with UTC timestamps' {
        $dir = Join-Path $TestDrive 'valid-logs'
        $t0 = Get-GuiTestStamp '2026-12-19T10:00:00Z'
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'A' -Status 'Pass' -Message 'ok' -TimestampUtc $t0 -DurationMs 12.3),
            (New-GuiTestResult -Name 'B' -Status 'Fail' -Message 'bad' -TimestampUtc $t0.AddSeconds(2) -Details ([pscustomobject]@{ Code = 42 }))
        )
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        @($r.Runs).Count | Should -Be 1
        $run = $r.Runs[0]
        @($run.Results).Count | Should -Be 2
        $a = $run.Results[0]
        $a.Name | Should -Be 'A'
        $a.Status | Should -Be 'Pass'
        $a.Message | Should -Be 'ok'
        $a.DurationMs | Should -Be 12.3
        $a.TimestampUtc | Should -Be $t0
        $a.TimestampUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $run.Results[1].Details.Code | Should -Be 42
    }

    It 'clusters results into multiple runs per day by the gap threshold' {
        $dir = Join-Path $TestDrive 'clustering'
        $t0 = Get-GuiTestStamp '2026-12-19T10:00:00Z'
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'A' -TimestampUtc $t0),
            (New-GuiTestResult -Name 'B' -TimestampUtc $t0.AddSeconds(5)),
            (New-GuiTestResult -Name 'C' -TimestampUtc $t0.AddSeconds(3600)),
            (New-GuiTestResult -Name 'D' -TimestampUtc $t0.AddSeconds(3605))
        )
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        @($r.Runs).Count | Should -Be 2
        $r.Runs[0].StartedUtc | Should -Be $t0
        $r.Runs[0].FinishedUtc | Should -Be $t0.AddSeconds(5)
        $r.Runs[1].StartedUtc | Should -Be $t0.AddSeconds(3600)
        $r.Runs[1].FinishedUtc | Should -Be $t0.AddSeconds(3605)
        @($r.Runs[0].Results).Count | Should -Be 2
        $r.Runs[0].SourceFile | Should -Be (Join-Path $dir 'psdk-20261219.jsonl')
    }

    It 'splits runs only when the gap exceeds the threshold' {
        $t0 = Get-GuiTestStamp '2026-12-19T10:00:00Z'
        $dirSame = Join-Path $TestDrive 'boundary-same'
        Set-GuiLogLines -Directory $dirSame -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'A' -TimestampUtc $t0),
            (New-GuiTestResult -Name 'B' -TimestampUtc $t0.AddSeconds(600))
        )
        $r1 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dirSame)
        @($r1.Runs).Count | Should -Be 1 -Because 'a gap of exactly the threshold stays one run'

        $dirSplit = Join-Path $TestDrive 'boundary-split'
        Set-GuiLogLines -Directory $dirSplit -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'A' -TimestampUtc $t0),
            (New-GuiTestResult -Name 'B' -TimestampUtc $t0.AddSeconds(601))
        )
        $r2 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dirSplit)
        @($r2.Runs).Count | Should -Be 2 -Because 'a gap above the threshold starts a new run'
    }

    It 'sorts runs across daily files and ignores non-log files' {
        $dir = Join-Path $TestDrive 'multi-file'
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'Today' -TimestampUtc (Get-GuiTestStamp '2026-12-19T08:00:00Z')))
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261218.jsonl' -Results @(
            (New-GuiTestResult -Name 'Yesterday' -TimestampUtc (Get-GuiTestStamp '2026-12-18T08:00:00Z')))
        Set-Content -LiteralPath (Join-Path $dir 'notes.txt') -Value 'ignore me' -Encoding ASCII
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        $r.ExaminedFiles | Should -Be 2
        @($r.Runs).Count | Should -Be 2
        $r.Runs[0].Results[0].Name | Should -Be 'Yesterday'
        $r.Runs[1].Results[0].Name | Should -Be 'Today'
    }

    It 'finds the latest run or nothing at all' {
        $emptyDir = Join-Path $TestDrive 'latest-empty'
        $none = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiLatestRun -LogDirectory $d
        } -ArgumentList @($emptyDir)
        $null -eq $none.Run | Should -BeTrue

        $dir = Join-Path $TestDrive 'latest'
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261218.jsonl' -Results @(
            (New-GuiTestResult -Name 'Old' -TimestampUtc (Get-GuiTestStamp '2026-12-18T08:00:00Z')))
        Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'New' -TimestampUtc (Get-GuiTestStamp '2026-12-19T08:00:00Z')))
        $found = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiLatestRun -LogDirectory $d
        } -ArgumentList @($dir)
        $found.Run.Results[0].Name | Should -Be 'New'
        $found.History.ExaminedFiles | Should -Be 2
    }

    It 'round-trips through the production log writer' {
        $dir = Join-Path $TestDrive 'roundtrip'
        $results = @(
            (New-PSDKCheckResult -Name 'Alpha' -Status 'Pass' -Message 'ok' -DurationMs 2.5),
            (New-PSDKCheckResult -Name 'Beta' -Status 'Warn' -Message 'careful' -DurationMs 3.5),
            (New-PSDKCheckResult -Name 'Gamma' -Status 'Fail' -Message 'bad' -DurationMs 4.5)
        )
        $written = Write-PSDKLog -Results $results -LogDirectory $dir
        $written | Should -Not -BeNullOrEmpty
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            Get-PSDKGuiRunHistory -LogDirectory $d
        } -ArgumentList @($dir)
        @($r.Runs).Count | Should -Be 1
        $r.MalformedLines | Should -Be 0
        $run = $r.Runs[0]
        @($run.Results).Count | Should -Be 3
        (@($run.Results | ForEach-Object { $_.Name }) -join ',') | Should -Be 'Alpha,Beta,Gamma'
        $run.StartedUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }
}

Describe 'PSDiagKit GUI helpers: report discovery' {
    BeforeAll {
        function script:New-GuiReportConfig {
            param([string]$ReportsPath)
            return [pscustomobject]@{
                Reports = [pscustomobject]@{ Path = $ReportsPath }
            }
        }
    }

    It 'returns null for missing or empty reports directories' {
        $missing = New-GuiReportConfig -ReportsPath (Join-Path $TestDrive 'no-reports')
        $r1 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c)
            Get-PSDKGuiLatestReport -Config $c
        } -ArgumentList @($missing)
        $null -eq $r1 | Should -BeTrue

        $emptyDir = Join-Path $TestDrive 'empty-reports'
        New-Item -ItemType Directory -Path $emptyDir | Out-Null
        $cfg2 = New-GuiReportConfig -ReportsPath $emptyDir
        $r2 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c)
            Get-PSDKGuiLatestReport -Config $c
        } -ArgumentList @($cfg2)
        $null -eq $r2 | Should -BeTrue
    }

    It 'picks the newest file by name and ignores unrelated files' {
        $dir = Join-Path $TestDrive 'reports-sort'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        foreach ($name in @('psdk-report-20261201-000000.html', 'psdk-report-20261203-000000.html', 'psdk-report-20261202-000000-markdown.md', 'notes.txt')) {
            Set-Content -LiteralPath (Join-Path $dir $name) -Value 'x' -Encoding ASCII
        }
        $cfg = New-GuiReportConfig -ReportsPath $dir
        $latest = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c)
            Get-PSDKGuiLatestReport -Config $c
        } -ArgumentList @($cfg)
        $latest | Should -Be (Join-Path $dir 'psdk-report-20261203-000000.html')
    }

    It 'falls back to the default reports directory under LOCALAPPDATA' {
        $drive = Join-Path $TestDrive 'appdata-reports'
        $defaultDir = Join-Path (Join-Path $drive 'PSDiagKit') 'reports'
        New-Item -ItemType Directory -Path $defaultDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $defaultDir 'psdk-report-20261219-000000.html') -Value 'x' -Encoding ASCII
        $latest = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            $saved = $env:LOCALAPPDATA
            try {
                $env:LOCALAPPDATA = $d
                # Config with no Reports.Path must fall through to the default.
                return (Get-PSDKGuiLatestReport -Config ([pscustomobject]@{ Reports = [pscustomobject]@{ Path = '' } }))
            }
            finally {
                $env:LOCALAPPDATA = $saved
            }
        } -ArgumentList @($drive)
        $latest | Should -Be (Join-Path $defaultDir 'psdk-report-20261219-000000.html')
    }
}

Describe 'PSDiagKit GUI helpers: rows, config path, background script' {
    It 'shapes results into binding rows' {
        $r1 = New-PSDKCheckResult -Name 'WithDetails' -Status 'Warn' -Message 'disk low' -Details ([pscustomobject]@{ Disk = 'C:\'; FreeGB = 1.5 }) -DurationMs 12.3
        $r2 = New-PSDKCheckResult -Name 'NoDetails' -Status 'Skip' -DurationMs 0
        $rows = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($a, $b)
            ConvertTo-PSDKGuiResultRows -Results @($a, $b)
        } -ArgumentList @($r1, $r2)
        @($rows).Count | Should -Be 2
        $rows[0].Name | Should -Be 'WithDetails'
        $rows[0].Status | Should -Be 'Warn'
        $rows[0].DetailsJson | Should -Match '"Disk"'
        $rows[0].DetailsJson | Should -Match 'FreeGB'
        $rows[0].DurationMs | Should -Be 12.3
        $rows[1].DetailsJson | Should -Be ''
        $rows[1].DurationMs | Should -Be 0
    }

    It 'keeps rows flat through the production module invocation shape' {
        # Regression: the background run script and the UI wrappers reach
        # script-scoped helpers through & (Get-Module PSDiagKit) { ... }.
        # A comma-wrapped return there nests the rows one level (probe-
        # verified on 5.1 and 7.x), which crashed the dashboard callback
        # with an Object[] to Double conversion error. Call sites @()-wrap,
        # so the helper must return the array plainly.
        $results = @(
            (New-PSDKCheckResult -Name 'One' -Status 'Pass' -DurationMs 1.0),
            (New-PSDKCheckResult -Name 'Two' -Status 'Warn' -DurationMs 2.0)
        )
        $rows = & (Get-Module -Name PSDiagKit) {
            param($r)
            ConvertTo-PSDKGuiResultRows -Results $r
        } $results
        @($rows).Count | Should -Be 2 -Because 'rows must not nest into arrays'
        foreach ($row in @($rows)) {
            ($row -is [pscustomobject]) | Should -BeTrue -Because 'each row must be a flat row object'
            $row.DurationMs -is [double] | Should -BeTrue -Because 'DurationMs must stay a scalar double'
        }
    }

    It 'resolves the config path under LOCALAPPDATA' {
        $drive = Join-Path $TestDrive 'appdata-config'
        $resolved = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            $saved = $env:LOCALAPPDATA
            try {
                $env:LOCALAPPDATA = $d
                return (Get-PSDKGuiConfigPath)
            }
            finally {
                $env:LOCALAPPDATA = $saved
            }
        } -ArgumentList @($drive)
        $resolved | Should -Be (Join-Path (Join-Path $drive 'PSDiagKit') 'config.json')
    }

    It 'builds the background run script with the locked contract' {
        $text = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiBackgroundRunScript
        }
        $text | Should -Match 'param\(\$manifestPath, \$configPath, \$dispatcher, \$callback\)'
        $text | Should -Match 'Import-Module'
        $text | Should -Match 'Invoke-PSDKCheck'
        $text | Should -Match 'ConvertTo-PSDKGuiResultRows'
        $text | Should -Match 'BeginInvoke'
    }
}

Describe 'PSDiagKit GUI: Run Now background orchestration' {
    It 'decides the timer tick state for the full Run Now lifecycle' {
        # Regression (M2 review): the tick guard once returned early on
        # RunInFlight alone. The callback clears RunInFlight and sets
        # RunCompleted in the same UI-thread step, so the disposal
        # branch became unreachable: the timer ticked forever and each
        # run orphaned an open runspace. The decision function must
        # keep completed runs alive until the async pipeline retires.
        $cases = @(
            @{ InFlight = $true;  Completed = $false; Retired = $false; Want = 'running' }
            @{ InFlight = $true;  Completed = $false; Retired = $true;  Want = 'running' }
            @{ InFlight = $false; Completed = $true;  Retired = $false; Want = 'wait' }
            @{ InFlight = $false; Completed = $true;  Retired = $true;  Want = 'disposed' }
            @{ InFlight = $false; Completed = $false; Retired = $false; Want = 'idle' }
            @{ InFlight = $false; Completed = $false; Retired = $true;  Want = 'idle' }
        )
        foreach ($c in $cases) {
            $got = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
                param($a, $b, $r)
                Get-PSDKGuiTickDecision -RunInFlight $a -RunCompleted $b -AsyncRetired $r
            } -ArgumentList @($c.InFlight, $c.Completed, $c.Retired)
            $got | Should -Be $c.Want -Because ('in-flight={0} completed={1} retired={2}' -f $c.InFlight, $c.Completed, $c.Retired)
        }
    }

    It 'completes a background run and writes the daily log' {
        $dest = New-PSDKGuiModuleCopy -BaseDirectory $TestDrive -Name 'RunNowCopy'
        $destQ = Get-PSDKGuiQuoteSafePath -Path $dest

        $drive = Join-Path $TestDrive 'runnow'
        $checksDir = Join-Path $drive 'checks'
        New-Item -ItemType Directory -Path $checksDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $checksDir 'FastProbe.ps1') -Encoding ASCII -Value @"
New-PSDKCheckResult -Name 'FastProbe' -Status 'Pass' -Message 'integration probe'
"@
        $cfg = [pscustomobject]@{
            ChecksPath = $checksDir
            Logs       = [pscustomobject]@{ Path = (Join-Path $drive 'logs'); RetentionDays = 30 }
            Reports    = [pscustomobject]@{ Enabled = $false; Format = 'Html'; Path = '' }
            Checks     = [pscustomobject]@{
                DiskHealth = [pscustomobject]@{ Enabled = $false }
                Services   = [pscustomobject]@{ Enabled = $false }
                EventLog   = [pscustomobject]@{ Enabled = $false }
                Network    = [pscustomobject]@{ Enabled = $false }
                Uptime     = [pscustomobject]@{ Enabled = $false }
            }
            Notifiers  = @()
        }
        $cfgPath = Join-Path $drive 'config.json'
        $cfgQ = Get-PSDKGuiQuoteSafePath -Path $cfgPath
        $driveQ = Get-PSDKGuiQuoteSafePath -Path $drive
        [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

        $child = @"
`$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
. '$destQ\src\Gui.ps1'
`$bgText = Get-PSDKGuiBackgroundRunScript

`$script:Done = `$false
`$script:Summary = `$null
`$script:Frame = New-Object System.Windows.Threading.DispatcherFrame
`$callback = {
    param(`$summary)
    `$script:Summary = `$summary
    `$script:Done = `$true
    `$script:Frame.Continue = `$false
}
`$cb = [System.Windows.Threading.DispatcherOperationCallback]`$callback
`$dispatcher = [System.Windows.Threading.Dispatcher]::CurrentDispatcher

`$bgRs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
`$bgRs.ApartmentState = [System.Threading.ApartmentState]::MTA
`$bgRs.Open()
`$bgPs = [System.Management.Automation.PowerShell]::Create()
`$bgPs.Runspace = `$bgRs
`$null = `$bgPs.AddScript(`$bgText)
`$null = `$bgPs.AddArgument('$destQ\PSDiagKit.psd1')
`$null = `$bgPs.AddArgument('$cfgQ')
`$null = `$bgPs.AddArgument(`$dispatcher)
`$null = `$bgPs.AddArgument(`$cb)
`$async = `$bgPs.BeginInvoke()

`$script:Deadline = (Get-Date).AddSeconds(30)
`$timer = New-Object System.Windows.Threading.DispatcherTimer
`$timer.Interval = [TimeSpan]::FromMilliseconds(100)
`$timer.Add_Tick({
    if (`$script:Done -or (Get-Date) -gt `$script:Deadline) {
        `$timer.Stop()
        `$script:Frame.Continue = `$false
    }
})
`$timer.Start()
`$script:Frame.Continue = `$true
[System.Windows.Threading.Dispatcher]::PushFrame(`$script:Frame)

if (-not `$script:Done) { Write-Output 'INTEG=TIMEOUT'; exit 1 }
`$s = `$script:Summary
Write-Output ('INTEG_OK=' + `$s.Ok)
Write-Output ('INTEG_COUNT=' + `$s.Count)
if (`$s.Rows.Count -gt 0) {
    Write-Output ('INTEG_ROW0_NAME=' + `$s.Rows[0].Name)
    Write-Output ('INTEG_ROW0_STATUS=' + `$s.Rows[0].Status)
}
`$logFiles = @(Get-ChildItem -LiteralPath '$driveQ\logs' -Filter 'psdk-*.jsonl' -File -ErrorAction SilentlyContinue)
Write-Output ('INTEG_LOGFILES=' + `$logFiles.Count)
try { `$null = `$bgPs.EndInvoke(`$async) } catch { `$null = `$_ }
`$bgPs.Dispose()
`$bgRs.Close()
Write-Output 'DONE'
"@
        $r = Invoke-PSDKGuiChild -BaseDirectory $TestDrive -ScriptText $child
        $r.TimedOut | Should -BeFalse -Because 'the background run must finish well inside the timeout'
        $r.ExitCode | Should -Be 0 -Because "child run failed: $($r.Output)"
        $r.Output | Should -Match 'INTEG_OK=True'
        $r.Output | Should -Match 'INTEG_COUNT=1'
        $r.Output | Should -Match 'INTEG_ROW0_NAME=FastProbe'
        $r.Output | Should -Match 'INTEG_ROW0_STATUS=Pass'
        $r.Output | Should -Match 'INTEG_LOGFILES=1' -Because 'the run must write the daily JSONL log'
    }

    It 'surfaces module import failures through the callback' {
        $dest = New-PSDKGuiModuleCopy -BaseDirectory $TestDrive -Name 'RunNowBadCopy'
        $destQ = Get-PSDKGuiQuoteSafePath -Path $dest
        $cfgPath = Join-Path $TestDrive 'runnow-bad-config.json'
        $cfgQ = Get-PSDKGuiQuoteSafePath -Path $cfgPath
        Set-Content -LiteralPath $cfgPath -Value '{}' -Encoding ASCII

        $child = @"
`$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
. '$destQ\src\Gui.ps1'
`$bgText = Get-PSDKGuiBackgroundRunScript

`$script:Done = `$false
`$script:Summary = `$null
`$script:Frame = New-Object System.Windows.Threading.DispatcherFrame
`$callback = {
    param(`$summary)
    `$script:Summary = `$summary
    `$script:Done = `$true
    `$script:Frame.Continue = `$false
}
`$cb = [System.Windows.Threading.DispatcherOperationCallback]`$callback
`$dispatcher = [System.Windows.Threading.Dispatcher]::CurrentDispatcher

`$bgRs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
`$bgRs.ApartmentState = [System.Threading.ApartmentState]::MTA
`$bgRs.Open()
`$bgPs = [System.Management.Automation.PowerShell]::Create()
`$bgPs.Runspace = `$bgRs
`$null = `$bgPs.AddScript(`$bgText)
# A manifest path that cannot be loaded must fail inside the background
# script's try/catch and still reach the callback.
`$null = `$bgPs.AddArgument('$destQ\NoSuchModule.psd1')
`$null = `$bgPs.AddArgument('$cfgQ')
`$null = `$bgPs.AddArgument(`$dispatcher)
`$null = `$bgPs.AddArgument(`$cb)
`$async = `$bgPs.BeginInvoke()

`$script:Deadline = (Get-Date).AddSeconds(30)
`$timer = New-Object System.Windows.Threading.DispatcherTimer
`$timer.Interval = [TimeSpan]::FromMilliseconds(100)
`$timer.Add_Tick({
    if (`$script:Done -or (Get-Date) -gt `$script:Deadline) {
        `$timer.Stop()
        `$script:Frame.Continue = `$false
    }
})
`$timer.Start()
`$script:Frame.Continue = `$true
[System.Windows.Threading.Dispatcher]::PushFrame(`$script:Frame)

if (-not `$script:Done) { Write-Output 'INTEG=TIMEOUT'; exit 1 }
`$s = `$script:Summary
Write-Output ('INTEG_OK=' + `$s.Ok)
Write-Output ('INTEG_HASERROR=' + (-not [string]::IsNullOrEmpty([string]`$s.Error)))
try { `$null = `$bgPs.EndInvoke(`$async) } catch { `$null = `$_ }
`$bgPs.Dispose()
`$bgRs.Close()
Write-Output 'DONE'
"@
        $r = Invoke-PSDKGuiChild -BaseDirectory $TestDrive -ScriptText $child
        $r.TimedOut | Should -BeFalse -Because 'the failure path must not hang'
        $r.ExitCode | Should -Be 0 -Because "child run failed: $($r.Output)"
        $r.Output | Should -Match 'INTEG_OK=False'
        $r.Output | Should -Match 'INTEG_HASERROR=True'
    }
}