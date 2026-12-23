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

Describe 'PSDiagKit GUI settings helpers: list and service text' {
    It 'round-trips comma-separated lists' {
        # Both conversions run inside ONE module scope: passing the parsed
        # array back through -ArgumentList splats it into separate
        # arguments, and param($a) would then bind only the first element.
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $items = @(ConvertFrom-PSDKGuiListText -Text ' a , b ,, c ')
            $back = ConvertTo-PSDKGuiListText -Items $items
            @{ Count = $items.Count; Joined = (@($items) -join '|'); Back = $back }
        }
        $r.Count | Should -Be 3
        $r.Joined | Should -Be 'a|b|c'
        $r.Back | Should -Be 'a, b, c'
    }

    It 'returns an empty array for blank list text' {
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            ConvertFrom-PSDKGuiListText -Text '   '
        }
        @($r).Count | Should -Be 0
    }

    It 'splits integer lists into items and invalid parts' {
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($t)
            ConvertFrom-PSDKGuiIntListText -Text $t
        } -ArgumentList @('1, 2, x, , 3')
        (@($r.Items) -join ',') | Should -Be '1,2,3'
        (@($r.Invalid) -join ',') | Should -Be 'x'
    }

    It 'parses line-based service text and skips name-less lines' {
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($t)
            ConvertFrom-PSDKGuiServicesText -Text $t
        } -ArgumentList @("wuauserv=Automatic`nBits`n=BadLine`nw32time = Manual ")
        @($r).Count | Should -Be 3
        $r[0].Name | Should -Be 'wuauserv'
        $r[0].StartType | Should -Be 'Automatic'
        $r[1].Name | Should -Be 'Bits'
        $r[1].StartType | Should -Be ''
        $r[2].Name | Should -Be 'w32time'
        $r[2].StartType | Should -Be 'Manual'
    }

    It 'round-trips service text' {
        # Same splat trap as the list round-trip: keep both conversions
        # inside one module scope instead of shuttling the array through
        # -ArgumentList.
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $entries = @(
                [pscustomobject]@{ Name = 'wuauserv'; StartType = 'Automatic' },
                [pscustomobject]@{ Name = 'Bits'; StartType = '' }
            )
            $text = ConvertTo-PSDKGuiServicesText -Entries $entries
            $back = @(ConvertFrom-PSDKGuiServicesText -Text $text)
            @{ Count = $back.Count; N0 = $back[0].Name; S0 = $back[0].StartType;
               N1 = $back[1].Name; S1 = $back[1].StartType }
        }
        $r.Count | Should -Be 2
        $r.N0 | Should -Be 'wuauserv'
        $r.S0 | Should -Be 'Automatic'
        $r.N1 | Should -Be 'Bits'
        $r.S1 | Should -Be ''
    }
}

Describe 'PSDiagKit GUI settings helpers: number parsing and field spec' {
    It 'parses invariant numbers and rejects junk' {
        $ok = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($t) Get-PSDKGuiParsedNumber -Text $t
        } -ArgumentList @('12.5')
        $ok.Ok | Should -BeTrue
        $ok.Value | Should -Be 12.5
        $bad = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($t) Get-PSDKGuiParsedNumber -Text $t
        } -ArgumentList @('abc')
        $bad.Ok | Should -BeFalse
        $blank = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiParsedNumber -Text '  '
        }
        $blank.Ok | Should -BeFalse
    }

    It 'rejects non-finite numbers (NaN, Infinity, overflow)' {
        # Probe-verified: 7.x TryParse with NumberStyles.Float accepts
        # 'nan' and '1e400' (Infinity); both poison JSON serialization or
        # overflow downstream Int casts, so the parser must reject them
        # on every host.
        foreach ($text in @('nan', 'NaN', 'inf', '-inf', '1e400', '-1e400')) {
            $p = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
                param($t) Get-PSDKGuiParsedNumber -Text $t
            } -ArgumentList @($text)
            $p.Ok | Should -BeFalse -Because "'$text' is not a finite number"
        }
    }

    It 'rejects whole numbers outside the 32-bit range' {
        # '1e10' parses as a whole number but would overflow the [int]
        # cast in the save path (probe-verified: OverflowException).
        $errs = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d) Get-PSDKGuiSettingsErrors -Draft $d
        } -ArgumentList @(@{ 'Logs.RetentionDays' = '1e10' })
        @($errs.Keys).Count | Should -Be 1
        $errs['Logs.RetentionDays'] | Should -Match 'out of the supported range'
        $edge = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d) Get-PSDKGuiSettingsErrors -Draft $d
        } -ArgumentList @(@{ 'Logs.RetentionDays' = '2147483647' })
        @($edge.Keys).Count | Should -Be 0 -Because 'Int32.MaxValue is in range'
    }

    It 'exposes the full settings field spec' {
        $spec = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiSettingsFieldSpec
        }
        @($spec.Keys).Count | Should -Be 27
        $spec['Checks.DiskHealth.Enabled'].Path | Should -Be 'Checks.DiskHealth.Enabled'
        $spec['Checks.DiskHealth.Enabled'].Kind | Should -Be 'Bool'
        $spec['Notifiers'].Kind | Should -Be 'NotifierList'
        $spec['Logs.RetentionDays'].Min | Should -Be 0
    }
}

Describe 'PSDiagKit GUI settings helpers: validation' {
    It 'reports range, combo, integer-list, service, and notifier errors' {
        $draft = @{
            'Checks.DiskHealth.FreeSpaceWarnPercent' = '150'
            'Checks.EventLog.WindowHours' = '0'
            'Checks.Network.PingTimeoutMs' = 'abc'
            'Checks.Services.Services' = 'foo=Bogus'
            'Reports.Format' = 'Pdf'
            'Notifiers' = @([pscustomobject]@{ Type = 'ntfy' })
            'Checks.EventLog.IgnoreEventIds' = '1, bad'
        }
        $errs = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d) Get-PSDKGuiSettingsErrors -Draft $d
        } -ArgumentList @($draft)
        @($errs.Keys).Count | Should -Be 7
        $errs['Checks.DiskHealth.FreeSpaceWarnPercent'] | Should -Match 'at most 100'
        $errs['Checks.EventLog.WindowHours'] | Should -Match 'at least 1'
        $errs['Checks.Network.PingTimeoutMs'] | Should -Match 'whole number'
        $errs['Checks.Services.Services'] | Should -Match 'Bogus'
        $errs['Reports.Format'] | Should -Match 'Html, Markdown, Both'
        $errs['Notifiers'] | Should -Match 'Server and Topic'
        $errs['Checks.EventLog.IgnoreEventIds'] | Should -Match 'bad'
    }

    It 'accepts a valid draft' {
        $draft = @{
            'Checks.DiskHealth.FreeSpaceWarnPercent' = '15'
            'Checks.EventLog.WindowHours' = '24'
            'Checks.Network.PingTimeoutMs' = '3000'
            'Checks.Services.Services' = 'wuauserv=Automatic'
            'Reports.Format' = 'Html'
            'Notifiers' = @([pscustomobject]@{ Type = 'ntfy'; Server = 'https://x'; Topic = 't'; Priority = 3 })
        }
        $errs = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d) Get-PSDKGuiSettingsErrors -Draft $d
        } -ArgumentList @($draft)
        @($errs.Keys).Count | Should -Be 0
    }

    It 'validates notifier types and required fields' {
        $cases = @(
            @{ N = @([pscustomobject]@{ Type = 'ntfy'; Server = 'https://x'; Topic = 't' }); Ok = $true },
            @{ N = @([pscustomobject]@{ Type = 'ntfy'; Server = 'https://x' }); Ok = $false },
            @{ N = @([pscustomobject]@{ Type = 'webhook'; Url = 'https://x' }); Ok = $true },
            @{ N = @([pscustomobject]@{ Type = 'webhook' }); Ok = $false },
            @{ N = @([pscustomobject]@{ Type = 'pigeon'; Url = 'x' }); Ok = $false },
            @{ N = @([pscustomobject]@{ Type = 'ntfy'; Server = 'https://x'; Topic = 't'; Priority = 9 }); Ok = $false },
            @{ N = @(); Ok = $true }
        )
        foreach ($c in $cases) {
            $err = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
                param($n) Get-PSDKGuiNotifierDraftError -Notifiers $n
            } -ArgumentList @($c.N)
            if ($c.Ok) { $err | Should -Be '' } else { $err | Should -Not -Be '' }
        }
    }
}

Describe 'PSDiagKit GUI settings helpers: config draft and path' {
    It 'creates nested paths and wraps single-element arrays' {
        $cfg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $c = Set-PSDKGuiConfigValueAtPath -Config ([pscustomobject]@{ }) -Path 'Checks.DiskHealth.Enabled' -Value $true
            $c = Set-PSDKGuiConfigValueAtPath -Config $c -Path 'Checks.EventLog.IgnoreEventIds' -Value @('56')
            $c
        }
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Checks.DiskHealth.Enabled'
        } -ArgumentList @($cfg)) | Should -BeTrue
        $ids = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Checks.EventLog.IgnoreEventIds'
        } -ArgumentList @($cfg)
        @($ids).Count | Should -Be 1 -Because 'a single-element array must stay an array (PS 5.1 trap)'
        @($ids)[0] | Should -Be '56'
    }

    It 'returns null for a missing path' {
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiConfigValueAtPath -Config ([pscustomobject]@{ A = 1 }) -Path 'B.C'
        }
        $null -eq $r | Should -BeTrue
    }

    It 'converts draft values per field kind' {
        $spec = InModuleScope -ModuleName PSDiagKit -ScriptBlock { Get-PSDKGuiSettingsFieldSpec }
        $int = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($f, $v) Convert-PSDKGuiDraftValueToConfig -Field $f -DraftValue $v
        } -ArgumentList @($spec['Logs.RetentionDays'], '30')
        $int | Should -Be 30
        $list = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($f, $v) Convert-PSDKGuiDraftValueToConfig -Field $f -DraftValue $v
        } -ArgumentList @($spec['Checks.DiskHealth.ExcludedDrives'], 'E, F')
        @($list).Count | Should -Be 2
        $bool = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($f, $v) Convert-PSDKGuiDraftValueToConfig -Field $f -DraftValue $v
        } -ArgumentList @($spec['Checks.Services.Enabled'], $true)
        $bool | Should -BeTrue
    }

    It 'applies only edited fields and preserves unknown keys' {
        $raw = '{"ChecksPath":"old","Notifers":"typo","Checks":{"DiskHealth":{"Enabled":true,"FreeSpaceWarnPercent":15}}}'
        $cfg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($j, $d, $ed)
            $o = $j | ConvertFrom-Json
            Set-PSDKGuiConfigDraft -Config $o -Draft $d -EditedFields $ed
        } -ArgumentList @($raw, @{ 'Checks.DiskHealth.FreeSpaceWarnPercent' = '20' },
                @('Checks.DiskHealth.FreeSpaceWarnPercent'))
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Checks.DiskHealth.FreeSpaceWarnPercent'
        } -ArgumentList @($cfg)) | Should -Be 20
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'ChecksPath'
        } -ArgumentList @($cfg)) | Should -Be 'old' -Because 'untouched values survive'
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Notifers'
        } -ArgumentList @($cfg)) | Should -Be 'typo' -Because 'unknown keys survive'
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Checks.DiskHealth.Enabled'
        } -ArgumentList @($cfg)) | Should -BeTrue -Because 'sibling defaults survive'
    }

    It 'builds a sparse config when no file exists yet' {
        $cfg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d, $ed)
            Set-PSDKGuiConfigDraft -Config $null -Draft $d -EditedFields $ed
        } -ArgumentList @(@{ 'ChecksPath' = 'D:\c' }, @('ChecksPath'))
        ($cfg | ConvertTo-Json -Depth 6 -Compress) | Should -Match 'D:'
        (InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c) Get-PSDKGuiConfigValueAtPath -Config $c -Path 'Logs.RetentionDays'
        } -ArgumentList @($cfg)) | Should -BeNullOrEmpty -Because 'unedited properties are not dumped'
    }

    It 'keeps single-element list fields as JSON arrays' {
        # Probe-verified trap: a single-element array returned through the
        # function pipeline is enumerated to a scalar, so Set-PSDKGuiConfigDraft
        # re-wraps list-kind values by field kind before assignment.
        $draft = @{
            'Checks.EventLog.IgnoreEventIds' = '56'
            'Checks.Services.Services' = 'wuauserv=Automatic'
            'Notifiers' = @([pscustomobject]@{ Type = 'ntfy'; Server = 'https://x'; Topic = 't' })
        }
        $edited = @('Checks.EventLog.IgnoreEventIds', 'Checks.Services.Services', 'Notifiers')
        $cfg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d, $ed)
            Set-PSDKGuiConfigDraft -Config $null -Draft $d -EditedFields $ed
        } -ArgumentList @($draft, $edited)
        $json = ($cfg | ConvertTo-Json -Depth 6 -Compress)
        $json | Should -Match '"IgnoreEventIds":\s*\[\s*56\s*\]' -Because 'a single event ID must serialize as an array'
        $json | Should -Match '"Services":\s*\[\s*\{' -Because 'a single service must serialize as an array'
        $json | Should -Match '"Notifiers":\s*\[\s*\{' -Because 'a single notifier must serialize as an array'
        $back = $json | ConvertFrom-Json
        @($back.Checks.EventLog.IgnoreEventIds).Count | Should -Be 1
        @($back.Checks.Services.Services).Count | Should -Be 1
        @($back.Notifiers).Count | Should -Be 1
    }

    It 'serializes cleared list fields as empty arrays' {
        # Reviewer-flagged edge (N1): an empty list converts to a null-ish
        # value; the re-wrap must collapse it to [] and never write a
        # phantom [null] entry that would block the next save.
        $draft = @{
            'Checks.EventLog.IgnoreEventIds' = ''
            'Checks.Services.Services' = ''
            'Notifiers' = @()
        }
        $edited = @('Checks.EventLog.IgnoreEventIds', 'Checks.Services.Services', 'Notifiers')
        $cfg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d, $ed)
            Set-PSDKGuiConfigDraft -Config $null -Draft $d -EditedFields $ed
        } -ArgumentList @($draft, $edited)
        $json = ($cfg | ConvertTo-Json -Depth 6 -Compress)
        $json | Should -Match '"IgnoreEventIds":\s*\[\s*\]' -Because 'a cleared list must serialize as []'
        $json | Should -Match '"Services":\s*\[\s*\]'
        $json | Should -Match '"Notifiers":\s*\[\s*\]'
        $json | Should -Not -Match 'null'
        $back = $json | ConvertFrom-Json
        @($back.Checks.EventLog.IgnoreEventIds).Count | Should -Be 0
        @($back.Notifiers).Count | Should -Be 0
    }
}

Describe 'PSDiagKit GUI settings helpers: atomic write, unknown keys, load' {
    It 'writes atomically with a one-shot backup and no BOM' {
        $dir = Join-Path $TestDrive 'cfgwrite'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $cfgPath = Join-Path $dir 'config.json'
        $r1 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p)
            Write-PSDKGuiConfigFile -Path $p -Config ([pscustomobject]@{ ChecksPath = 'c1' })
        } -ArgumentList @($cfgPath)
        $r1.Ok | Should -BeTrue
        $r1.BackupCreated | Should -BeFalse -Because 'a first save creates no backup'
        Test-Path -LiteralPath $cfgPath | Should -BeTrue

        $r2 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p)
            Write-PSDKGuiConfigFile -Path $p -Config ([pscustomobject]@{ ChecksPath = 'c2' })
        } -ArgumentList @($cfgPath)
        $r2.Ok | Should -BeTrue
        $r2.BackupCreated | Should -BeTrue -Because 'the first overwrite backs up'
        Test-Path -LiteralPath ($cfgPath + '.bak') | Should -BeTrue

        $r3 = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p)
            Write-PSDKGuiConfigFile -Path $p -Config ([pscustomobject]@{ ChecksPath = 'c3' })
        } -ArgumentList @($cfgPath)
        $r3.Ok | Should -BeTrue
        $r3.BackupCreated | Should -BeFalse -Because 'the backup is one-shot and must not be re-touched'
        ([System.IO.File]::ReadAllText($cfgPath)) | Should -Match 'c3'
        ([System.IO.File]::ReadAllText($cfgPath + '.bak')) | Should -Match 'c1'
        ([System.IO.File]::ReadAllBytes($cfgPath))[0] | Should -Be 123 -Because 'UTF-8 without BOM'
    }

    It 'reports a missing config folder' {
        $r = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Write-PSDKGuiConfigFile -Path $p -Config ([pscustomobject]@{ A = 1 })
        } -ArgumentList @(Join-Path $TestDrive 'no-such-dir\config.json')
        $r.Ok | Should -BeFalse
        $r.Error | Should -Match 'folder does not exist'
    }

    It 'surfaces unknown keys at every level' {
        $uk = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($j)
            $o = $j | ConvertFrom-Json
            Get-PSDKGuiUnknownKeys -Config $o
        } -ArgumentList @('{"ChecksPath":"x","Notifers":"typo","Checks":{"DiskHealth":{"Enabled":true,"OldKey":1}}}')
        ((@($uk) | Sort-Object) -join ',') | Should -Be 'Checks.DiskHealth.OldKey,Notifers'
    }

    It 'classifies missing, empty, malformed, array, and valid config files' {
        $dir = Join-Path $TestDrive 'cfgload'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $missing = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Read-PSDKGuiConfigForEditing -Path $p
        } -ArgumentList @(Join-Path $dir 'nope.json')
        $missing.Exists | Should -BeFalse
        $null -eq $missing.Config | Should -BeTrue
        $missing.Error | Should -Be ''

        $empty = Join-Path $dir 'empty.json'
        [System.IO.File]::WriteAllText($empty, '', (New-Object System.Text.UTF8Encoding($false)))
        $re = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Read-PSDKGuiConfigForEditing -Path $p
        } -ArgumentList @($empty)
        $re.Exists | Should -BeTrue
        $null -eq $re.Config | Should -BeTrue
        $re.Error | Should -Not -BeNullOrEmpty

        $bad = Join-Path $dir 'bad.json'
        [System.IO.File]::WriteAllText($bad, '{not json', (New-Object System.Text.UTF8Encoding($false)))
        $rb = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Read-PSDKGuiConfigForEditing -Path $p
        } -ArgumentList @($bad)
        $rb.Exists | Should -BeTrue
        $null -eq $rb.Config | Should -BeTrue
        $rb.Error | Should -Not -BeNullOrEmpty

        $arr = Join-Path $dir 'arr.json'
        [System.IO.File]::WriteAllText($arr, '[1,2]', (New-Object System.Text.UTF8Encoding($false)))
        $ra = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Read-PSDKGuiConfigForEditing -Path $p
        } -ArgumentList @($arr)
        $null -eq $ra.Config | Should -BeTrue
        $ra.Error | Should -Match 'single JSON object'

        $good = Join-Path $dir 'good.json'
        [System.IO.File]::WriteAllText($good, '{"ChecksPath":"x"}', (New-Object System.Text.UTF8Encoding($false)))
        $rg = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($p) Read-PSDKGuiConfigForEditing -Path $p
        } -ArgumentList @($good)
        $rg.Exists | Should -BeTrue
        $null -ne $rg.Config | Should -BeTrue
        $rg.Error | Should -Be ''
    }
}

Describe 'PSDiagKit GUI M4: history browse, export shaping, test alert' {
    BeforeAll {
        # Self-contained copies of the M2 fixture trio (same bodies), so
        # this Describe also works when run in isolation.
        function script:Get-GuiTestStamp {
            param([Parameter(Mandatory)][string]$Iso)
            return [datetime]::Parse(
                $Iso,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
        }

        function script:New-GuiTestResult {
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

        # Mocked HTTP for the test-alert integration. -ModuleName is
        # mandatory: the mocked call happens inside PSDiagKit module code
        # (Send-PSDKNtfy/Send-PSDKWebhook) and Pester 6 no longer injects
        # test-scope mocks into module session state. Same shape as
        # Notifiers.Tests.ps1.
        Mock Invoke-RestMethod -ModuleName PSDiagKit {
            param($Uri, $Headers, $Body, $ContentType)
            $script:M4Calls += @{ Uri = $Uri; Headers = $Headers; Body = $Body; ContentType = $ContentType }
            if ($null -ne $script:M4ThrowNext) {
                $t = $script:M4ThrowNext
                $script:M4ThrowNext = $null
                throw $t
            }
            return @{ ok = $true }
        }
    }

    BeforeEach {
        $script:M4Calls = @()
        $script:M4ThrowNext = $null
    }

    It 'labels a run with its UTC stamp and status counts' {
        $label = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $stamp = [datetime]::Parse(
                '2026-12-20T14:32:00Z',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
            function script:New-FixResult {
                param($n, $s)
                $r = New-PSDKCheckResult -Name $n -Status $s
                $r.TimestampUtc = $stamp
                $r
            }
            $results = @(
                (New-FixResult 'A' 'Pass'),
                (New-FixResult 'B' 'Pass'),
                (New-FixResult 'C' 'Pass'),
                (New-FixResult 'D' 'Warn'),
                (New-FixResult 'E' 'Fail')
            )
            $run = New-PSDKGuiRunFromCluster -Results $results
            Get-PSDKGuiRunLabel -Run $run
        }
        $label | Should -Be '2026-12-20 14:32 UTC - 5 check(s): 3 pass, 1 warn, 1 fail, 0 skip'
    }

    It 'returns an empty label for a null run' {
        $label = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiRunLabel -Run $null
        }
        $label | Should -Be ''
    }

    It 'shapes history entries newest-first with labels and counts' {
        $dir = Join-Path $TestDrive 'm4-logs'
        $stampOld = Get-GuiTestStamp '2026-12-19T08:00:00Z'
        $stampNew = Get-GuiTestStamp '2026-12-20T09:15:00Z'
        $null = Set-GuiLogLines -Directory $dir -FileName 'psdk-20261219.jsonl' -Results @(
            (New-GuiTestResult -Name 'Old1' -Status 'Pass' -TimestampUtc $stampOld),
            (New-GuiTestResult -Name 'Old2' -Status 'Warn' -TimestampUtc $stampOld)
        )
        $fileNew = Set-GuiLogLines -Directory $dir -FileName 'psdk-20261220.jsonl' -Results @(
            (New-GuiTestResult -Name 'New1' -Status 'Fail' -TimestampUtc $stampNew),
            (New-GuiTestResult -Name 'New2' -Status 'Pass' -TimestampUtc $stampNew)
        )
        # One malformed raw line so the visible note has something to count.
        [System.IO.File]::AppendAllText($fileNew, "{not valid json" + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
        $browse = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($d)
            $history = Get-PSDKGuiRunHistory -LogDirectory $d
            Get-PSDKGuiHistoryEntries -History $history
        } -ArgumentList @($dir)
        $entries = @($browse.Entries)
        $entries.Count | Should -Be 2
        # Newest first: the 2026-12-20 run leads.
        $entries[0].Label | Should -Be '2026-12-20 09:15 UTC - 2 check(s): 1 pass, 0 warn, 1 fail, 0 skip'
        $entries[1].Label | Should -Be '2026-12-19 08:00 UTC - 2 check(s): 1 pass, 1 warn, 0 fail, 0 skip'
        $entries[0].Run.StartedUtc.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture) | Should -Be '2026-12-20 09:15'
        $browse.MalformedLines | Should -Be 1
        $browse.ExaminedFiles | Should -Be 2
    }

    It 'returns empty entries for a null history' {
        $browse = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            Get-PSDKGuiHistoryEntries -History $null
        }
        @($browse.Entries).Count | Should -Be 0
        $browse.MalformedLines | Should -Be 0
        $browse.ExaminedFiles | Should -Be 0
    }

    It 'shapes a clearly labeled test-alert payload' {
        $payload = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            New-PSDKGuiTestAlertPayload
        }
        $payload.Title | Should -Be 'PSDiagKit test alert - not a real failure'
        @($payload.Results).Count | Should -Be 1
        $row = @($payload.Results)[0]
        $row.Status | Should -Be 'Pass' -Because 'a synthetic Warn/Fail row would look like a real incident'
        $row.Name | Should -Be 'Test alert'
        ([string]$row.Message) | Should -Not -Be ''
    }

    It 'shapes per-notifier alert results into display lines' {
        $lines = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $a = [pscustomobject]@{ Notifier = 'ntfy'; Target = 'host/topic'; Success = $true; StatusCode = 200; Error = '' }
            $b = [pscustomobject]@{ Notifier = 'webhook'; Target = 'example.com'; Success = $true; StatusCode = $null; Error = '' }
            $c = [pscustomobject]@{ Notifier = 'webhook'; Target = 'example.com'; Success = $false; StatusCode = $null; Error = 'connection refused' }
            $d = [pscustomobject]@{ Notifier = 'ntfy'; Target = ''; Success = $false; StatusCode = $null; Error = '' }
            ConvertTo-PSDKGuiAlertStatusLines -AlertResults @($a, $b, $c, $d)
        }
        $arr = @($lines)
        $arr.Count | Should -Be 4
        $arr[0] | Should -Be 'ntfy host/topic: sent (HTTP 200)'
        $arr[1] | Should -Be 'webhook example.com: sent'
        $arr[2] | Should -Be 'webhook example.com: FAILED - connection refused'
        $arr[3] | Should -Be 'ntfy: FAILED - unknown error'
    }

    It 'returns no lines for an empty alert result' {
        $lines = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            ConvertTo-PSDKGuiAlertStatusLines -AlertResults @()
        }
        @($lines).Count | Should -Be 0
    }

    It 'stamps export base names and titles from the run start' {
        $shaping = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $stamp = [datetime]::Parse(
                '2026-12-20T14:32:00Z',
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
            $r = New-PSDKCheckResult -Name 'A' -Status 'Pass'
            $r.TimestampUtc = $stamp
            $run = New-PSDKGuiRunFromCluster -Results @($r)
            [pscustomobject]@{
                Base  = (Get-PSDKGuiExportBaseName -Run $run)
                Title = (Get-PSDKGuiExportTitle -Run $run)
            }
        }
        $shaping.Base | Should -Be 'psdk-run-20261220-143200'
        $shaping.Title | Should -Be 'PSDiagKit Health Report - 2026-12-20 14:32 UTC'
    }

    It 'exports a historical run through the production renderer' {
        $dir = Join-Path $TestDrive 'm4-export'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $stamp = Get-GuiTestStamp '2026-12-20T14:32:00Z'
        $null = Set-GuiLogLines -Directory $dir -FileName 'psdk-20261220.jsonl' -Results @(
            (New-GuiTestResult -Name 'DiskHealth' -Status 'Pass' -Message 'all volumes healthy' -TimestampUtc $stamp),
            (New-GuiTestResult -Name 'Uptime' -Status 'Warn' -Message 'uptime below threshold' -TimestampUtc $stamp),
            (New-GuiTestResult -Name 'Network' -Status 'Fail' -Message 'ping lost' -TimestampUtc $stamp)
        )
        # Mirrors the GUI export path: helper base name + helper title +
        # the run's own results through Export-PSDKReport.
        $written = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($drive)
            $history = Get-PSDKGuiRunHistory -LogDirectory $drive
            $run = @($history.Runs)[-1]
            $base = Get-PSDKGuiExportBaseName -Run $run
            $title = Get-PSDKGuiExportTitle -Run $run
            $target = Join-Path $drive $base
            $out = Export-PSDKReport -Results @($run.Results) -Format 'Both' -Path $target -Title $title
            return ,@($out)
        } -ArgumentList @($dir)
        $files = @($written)
        $files.Count | Should -Be 2
        $html = Join-Path $dir 'psdk-run-20261220-143200.html'
        $md = Join-Path $dir 'psdk-run-20261220-143200-markdown.md'
        Test-Path -LiteralPath $html | Should -BeTrue
        Test-Path -LiteralPath $md | Should -BeTrue
        $htmlText = [System.IO.File]::ReadAllText($html)
        $mdText = [System.IO.File]::ReadAllText($md)
        $htmlText | Should -Match 'DiskHealth'
        $htmlText | Should -Match 'ping lost'
        $htmlText | Should -Match '2026-12-20 14:32 UTC' -Because 'the title carries the run stamp the renderers would otherwise omit'
        $mdText | Should -Match 'Uptime'
        # UTF-8 without BOM.
        $bytes = [System.IO.File]::ReadAllBytes($html)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
    }

    It 'sends the test payload through a mocked webhook and shapes the result' {
        $cfg = [pscustomobject]@{
            Notifiers = @([pscustomobject]@{ Type = 'webhook'; Url = 'https://example.invalid/hook' })
        }
        $outcome = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c)
            $payload = New-PSDKGuiTestAlertPayload
            # Bare assignment mirrors the production SendTestAlert handler:
            # Send-PSDKAlert comma-wraps its return, so @(call) would nest
            # the result array one level and the row shaper would see the
            # array (not the result objects) as a single notifier.
            $out = Send-PSDKAlert -Results $payload.Results -Config $c -Title $payload.Title -Force
            $lines = @(ConvertTo-PSDKGuiAlertStatusLines -AlertResults @($out))
            [pscustomobject]@{
                Count   = $out.Count
                Success = [bool]$out[0].Success
                Target  = [string]$out[0].Target
                Lines   = $lines
            }
        } -ArgumentList @($cfg)
        $outcome.Count | Should -Be 1
        $outcome.Success | Should -BeTrue
        # The webhook Target is host-only by contract (URLs may carry
        # secret path segments).
        $outcome.Target | Should -Be 'example.invalid'
        @($outcome.Lines).Count | Should -Be 1
        @($outcome.Lines)[0] | Should -Be 'webhook example.invalid: sent'
        # The labeled payload reached the wire (the webhook body is a UTF-8
        # byte array; decode before asserting, same as Notifiers.Tests).
        @($script:M4Calls).Count | Should -Be 1
        [string]$script:M4Calls[0].Uri | Should -Match 'example\.invalid'
        $json = [System.Text.Encoding]::UTF8.GetString($script:M4Calls[0].Body) | ConvertFrom-Json
        $json.title | Should -Be 'PSDiagKit test alert - not a real failure'
        $json.source | Should -Be 'PSDiagKit'
        @($json.checks).Count | Should -Be 1
    }

    It 'surfaces a notifier failure as a FAILED display line' {
        $cfg = [pscustomobject]@{
            Notifiers = @([pscustomobject]@{ Type = 'webhook'; Url = 'https://example.invalid/hook' })
        }
        $script:M4ThrowNext = [System.InvalidOperationException]::New('simulated transport failure')
        $outcome = InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            param($c)
            $payload = New-PSDKGuiTestAlertPayload
            # Bare assignment: same comma-wrap trap as the success test
            # above; @() at the shaper call site per the M2 convention.
            $out = Send-PSDKAlert -Results $payload.Results -Config $c -Title $payload.Title -Force
            @(ConvertTo-PSDKGuiAlertStatusLines -AlertResults @($out))
        } -ArgumentList @($cfg)
        $lines = @($outcome)
        $lines.Count | Should -Be 1
        # The engine wraps the caught message ('webhook request failed: ...')
        # and masks secret-looking detail; ordinary text survives, so the
        # display line keeps the failure readable.
        $lines[0] | Should -Match 'webhook example\.invalid: FAILED - webhook request failed: simulated transport failure'
    }

    It 'history and test-alert controls resolve in the window XAML' {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $result = Invoke-PSDKGuiSTA -ScriptBlock {
            param($path)
            $ErrorActionPreference = 'Stop'
            $text = [System.IO.File]::ReadAllText($path)
            $window = [System.Windows.Markup.XamlReader]::Parse($text)
            $missing = @()
            foreach ($n in @(
                'RefreshHistoryButton','HistoryStatusText','HistoryRunsList','HistoryEmptyText',
                'HistoryDetailList','HistoryDetailEmptyText','HistoryFormatCombo','ExportRunButton',
                'ExportStatusText','TestAlertButton','TestAlertStatusText'
            )) {
                if ($null -eq $window.FindName($n)) { $missing += $n }
            }
            $tabControl = $null
            foreach ($child in $window.Content.Children) {
                if ($child -is [System.Windows.Controls.TabControl]) { $tabControl = $child }
            }
            $headers = @()
            foreach ($t in @($tabControl.Items)) {
                if ($t -is [System.Windows.Controls.TabItem]) { $headers += [string]$t.Header }
            }
            [pscustomobject]@{
                Missing   = $missing
                Headers   = $headers
                ExportOn  = [bool]$window.FindName('ExportRunButton').IsEnabled
                AlertOn   = [bool]$window.FindName('TestAlertButton').IsEnabled
            }
        } -Arguments @($script:GuiXamlPath)
        $r = @($result)[0]
        @($r.Missing).Count | Should -Be 0
        @($r.Headers) | Should -Be @('Dashboard','Settings','History','Schedule')
        $r.ExportOn | Should -BeFalse -Because 'no run is selected before the first browse load'
        $r.AlertOn | Should -BeFalse -Because 'the saved config decides; wiring enables it when notifiers exist'
    }
}

Describe 'PSDiagKit GUI M5: schedule control helpers' {
    BeforeAll {
        # Scheduler mocks for Get-PSDKGuiScheduleState (a module function
        # since the M5 refactor, so -ModuleName mocks reach it exactly
        # like the M4 Invoke-RestMethod mock). Flags shape the mock:
        # $script:M5NotFound throws the CIM not-found error shape (the
        # FQID was probe-verified against a real missing task on 5.1 and
        # 7.x), $script:M5Denied throws an access-denied failure, and
        # $script:M5NullTask returns $null (defensive path).
        Mock Get-ScheduledTask -ModuleName PSDiagKit {
            param($TaskName)
            if ($script:M5NotFound) {
                $er = [System.Management.Automation.ErrorRecord]::New(
                    [System.InvalidOperationException]::New(
                        ("No MSFT_ScheduledTask objects found with property 'TaskName' equal to '{0}'." -f $TaskName)),
                    'CmdletizationQuery_NotFound_TaskName,Get-ScheduledTask',
                    [System.Management.Automation.ErrorCategory]::ObjectNotFound,
                    $TaskName)
                throw $er
            }
            if ($script:M5Denied) {
                throw [System.UnauthorizedAccessException]::New('Access is denied.')
            }
            if ($script:M5NullTask) { return $null }
            $trigger = [pscustomobject]@{ StartBoundary = '2026-12-15T08:00:00-08:00' }
            $action = [pscustomobject]@{
                Arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass ' +
                    '-Command "Import-Module PSDiagKit; Invoke-PSDKCheck -ConfigPath ''C:\psdk cfg\test.json''"')
            }
            return [pscustomobject]@{
                # The real CIM task object has no Enabled property
                # (probe-verified); the module derives it from State.
                State     = 'Ready'
                Principal = [pscustomobject]@{ LogonType = 'S4U' }
                Actions   = @($action)
                Triggers  = @($trigger)
            }
        }
        Mock Get-ScheduledTaskInfo -ModuleName PSDiagKit {
            param($TaskName)
            return [pscustomobject]@{
                NextRunTime    = [datetime]'2026-12-24T08:00:00'
                LastTaskResult = 0
            }
        }
    }

    BeforeEach {
        $script:M5NotFound = $false
        $script:M5Denied = $false
        $script:M5NullTask = $false
    }

    # Multi-value returns from InModuleScope use a composite object: the
    # output pipeline unwraps a 1-element comma-wrap and enumerates a
    # plain array, so array indices would land on the first VALUE instead
    # of the first element. A single pscustomobject passes through whole.

    It 'recovers the config path from a registered task argument string' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $quoted = Get-PSDKGuiTaskConfigPath -Arguments ('-NoProfile -Command "Import-Module PSDiagKit; ' +
                'Invoke-PSDKCheck -ConfigPath ''C:\psdk cfg\test.json''"')
            # Install-PSDKTask output for a path containing a single quote:
            # the inner quote is doubled inside the payload's single quotes.
            $doubled = Get-PSDKGuiTaskConfigPath -Arguments ("-Command `"Invoke-PSDKCheck -ConfigPath 'C:\d''x.json'`"")
            $absent = Get-PSDKGuiTaskConfigPath -Arguments '-Command "Import-Module PSDiagKit; Invoke-PSDKCheck"'
            $empty = Get-PSDKGuiTaskConfigPath -Arguments ''
            [pscustomobject]@{ Quoted = $quoted; Doubled = $doubled; Absent = $absent; Empty = $empty }
        })[0]
        $r.Quoted | Should -Be 'C:\psdk cfg\test.json'
        # Install-PSDKTask escapes inner single quotes PowerShell-style
        # (doubled); the helper undoes exactly that.
        $r.Doubled | Should -Be "C:\d'x.json"
        $r.Absent | Should -Be ''
        $r.Empty | Should -Be ''
    }

    It 'parses the daily time from a trigger StartBoundary' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            [pscustomobject]@{
                WithZone = (Get-PSDKGuiTriggerTime -StartBoundary '2026-12-15T08:00:00-08:00')
                Empty    = (Get-PSDKGuiTriggerTime -StartBoundary '')
                Garbage  = (Get-PSDKGuiTriggerTime -StartBoundary 'not-a-stamp')
            }
        })[0]
        $r.WithZone | Should -Be '08:00'
        $r.Empty | Should -Be ''
        $r.Garbage | Should -Be ''
    }

    It 'validates the time field the way the registration path does' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            [pscustomobject]@{
                Ok    = (Get-PSDKGuiScheduleTimeError -Text '08:00')
                AmPm  = (Get-PSDKGuiScheduleTimeError -Text '8am')
                Blank = (Get-PSDKGuiScheduleTimeError -Text '')
                Bad   = (Get-PSDKGuiScheduleTimeError -Text 'not-a-time')
            }
        })[0]
        $r.Ok | Should -Be ''
        $r.AmPm | Should -Be ''
        [string]$r.Blank | Should -Not -BeNullOrEmpty
        # The error echoes the offending value so the field is fixable.
        [string]$r.Bad | Should -Match 'not-a-time'
    }

    It 'compares config paths case-insensitively for the mismatch warning' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            [pscustomobject]@{
                Different   = (Get-PSDKGuiScheduleMismatch -TaskConfigPath 'C:\a.json' -GuiConfigPath 'D:\b.json')
                CaseVariant = (Get-PSDKGuiScheduleMismatch -TaskConfigPath 'C:\a.json' -GuiConfigPath 'c:\A.JSON')
                Same        = (Get-PSDKGuiScheduleMismatch -TaskConfigPath 'C:\a.json' -GuiConfigPath 'C:\a.json')
                # An empty task path means "engine default", which the task
                # resolves at run time exactly like the GUI path: a match.
                EmptyTask   = (Get-PSDKGuiScheduleMismatch -TaskConfigPath '' -GuiConfigPath 'C:\a.json')
                EmptyGui    = (Get-PSDKGuiScheduleMismatch -TaskConfigPath 'C:\a.json' -GuiConfigPath '')
            }
        })[0]
        $r.Different | Should -BeTrue
        $r.CaseVariant | Should -BeFalse
        $r.Same | Should -BeFalse
        $r.EmptyTask | Should -BeFalse
        $r.EmptyGui | Should -BeFalse
    }

    It 'shapes the not-installed state as a single line' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            [pscustomobject]@{ Lines = @(ConvertTo-PSDKGuiScheduleStateLines -State $null) }
        })[0]
        $lines = @($r.Lines)
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match 'No scheduled task named "PSDiagKit Health Check"'
    }

    It 'shapes an installed state into display lines' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            $state = [pscustomobject]@{
                Installed = $true; TaskName = 'PSDiagKit Health Check'; Enabled = $true
                State = 'Ready'; NextRun = '2026-12-24 08:00'; LogonType = 'S4U'
                ConfigPath = 'C:\psdk cfg\test.json'; At = '08:00'; Error = ''
            }
            $state2 = [pscustomobject]@{
                Installed = $true; TaskName = 'PSDiagKit Health Check'; Enabled = $false
                State = 'Disabled'; NextRun = ''; LogonType = 'Interactive'
                ConfigPath = ''; At = ''; Error = ''
            }
            [pscustomobject]@{
                Lines  = @(ConvertTo-PSDKGuiScheduleStateLines -State $state)
                Lines2 = @(ConvertTo-PSDKGuiScheduleStateLines -State $state2)
            }
        })[0]
        $lines = @($r.Lines)
        $lines.Count | Should -Be 6
        ($lines -join "`n") | Should -Match 'PSDiagKit Health Check'
        ($lines -join "`n") | Should -Match 'enabled'
        ($lines -join "`n") | Should -Match '2026-12-24 08:00'
        ($lines -join "`n") | Should -Match 'S4U'
        ($lines -join "`n") | Should -Match '08:00'
        ($lines -join "`n") | Should -Match 'C:\\psdk cfg\\test\.json'
        $lines2 = @($r.Lines2)
        ($lines2 -join "`n") | Should -Match 'disabled'
        ($lines2 -join "`n") | Should -Match 'Next run: unknown'
        ($lines2 -join "`n") | Should -Match 'Config path: engine default'
    }

    It 'finds the bundled task scripts under the module tools folder' {
        $r = @(InModuleScope -ModuleName PSDiagKit -ScriptBlock {
            [pscustomobject]@{
                Install   = (Get-PSDKGuiBundledTaskScript -Name 'Install-PSDKTask.ps1')
                Uninstall = (Get-PSDKGuiBundledTaskScript -Name 'Uninstall-PSDKTask.ps1')
                Missing   = (Get-PSDKGuiBundledTaskScript -Name 'PSDK-DoesNotExist.ps1')
            }
        })[0]
        [string]$r.Install | Should -Match 'tools\\Install-PSDKTask\.ps1$'
        Test-Path -LiteralPath ([string]$r.Install) | Should -BeTrue
        [string]$r.Uninstall | Should -Match 'tools\\Uninstall-PSDKTask\.ps1$'
        Test-Path -LiteralPath ([string]$r.Uninstall) | Should -BeTrue
        $null -eq $r.Missing | Should -BeTrue -Because 'a missing script must come back as $null, not a throw'
    }

    It 'shapes a registered task into the schedule state' {
        $state = InModuleScope -ModuleName PSDiagKit -ScriptBlock { Get-PSDKGuiScheduleState }
        $state.Installed | Should -BeTrue
        $state.Enabled | Should -BeTrue -Because 'State Ready is not Disabled'
        $state.State | Should -Be 'Ready'
        $state.LogonType | Should -Be 'S4U'
        $state.ConfigPath | Should -Be 'C:\psdk cfg\test.json'
        $state.At | Should -Be '08:00'
        $state.NextRun | Should -Be '2026-12-24 08:00'
        [string]$state.Error | Should -Be ''
    }

    It 'treats a missing task as the normal not-installed state' {
        $script:M5NotFound = $true
        $state = InModuleScope -ModuleName PSDiagKit -ScriptBlock { Get-PSDKGuiScheduleState }
        $state.Installed | Should -BeFalse
        $state.Enabled | Should -BeFalse
        [string]$state.Error | Should -Be '' -Because 'the normal first-run state is not an error'
    }

    It 'treats a null task result as not-installed' {
        $script:M5NullTask = $true
        $state = InModuleScope -ModuleName PSDiagKit -ScriptBlock { Get-PSDKGuiScheduleState }
        $state.Installed | Should -BeFalse
        [string]$state.Error | Should -Be ''
    }

    It 'surfaces a real scheduler failure as an error' {
        $script:M5Denied = $true
        $state = InModuleScope -ModuleName PSDiagKit -ScriptBlock { Get-PSDKGuiScheduleState }
        $state.Installed | Should -BeFalse
        [string]$state.Error | Should -Not -BeNullOrEmpty
        $state.Error | Should -Match 'Access is denied'
    }

    It 'schedule controls resolve in the window XAML' {
        Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
        $result = Invoke-PSDKGuiSTA -ScriptBlock {
            param($path)
            $ErrorActionPreference = 'Stop'
            $text = [System.IO.File]::ReadAllText($path)
            $window = [System.Windows.Markup.XamlReader]::Parse($text)
            $missing = @()
            foreach ($n in @(
                'RefreshScheduleButton', 'ScheduleStatusText', 'ScheduleStateList',
                'ScheduleMismatchText', 'ScheduleAtText', 'ScheduleInstallButton',
                'ScheduleEnableButton', 'ScheduleDisableButton', 'ScheduleRemoveButton',
                'ScheduleHintText', 'ScheduleActionStatusText'
            )) {
                if ($null -eq $window.FindName($n)) { $missing += $n }
            }
            $tabControl = $null
            foreach ($child in $window.Content.Children) {
                if ($child -is [System.Windows.Controls.TabControl]) { $tabControl = $child }
            }
            $headers = @()
            foreach ($t in @($tabControl.Items)) {
                if ($t -is [System.Windows.Controls.TabItem]) { $headers += [string]$t.Header }
            }
            [pscustomobject]@{
                Missing   = $missing
                Headers   = $headers
                InstallOn = [bool]$window.FindName('ScheduleInstallButton').IsEnabled
                EnableOn  = [bool]$window.FindName('ScheduleEnableButton').IsEnabled
                DisableOn = [bool]$window.FindName('ScheduleDisableButton').IsEnabled
                RemoveOn  = [bool]$window.FindName('ScheduleRemoveButton').IsEnabled
                AtText    = [string]$window.FindName('ScheduleAtText').Text
            }
        } -Arguments @($script:GuiXamlPath)
        $r = @($result)[0]
        @($r.Missing).Count | Should -Be 0
        @($r.Headers) | Should -Be @('Dashboard', 'Settings', 'History', 'Schedule')
        $r.InstallOn | Should -BeTrue -Because 'install can always register or replace'
        $r.EnableOn | Should -BeFalse -Because 'the registered state decides; wiring enables it when installed and disabled'
        $r.DisableOn | Should -BeFalse -Because 'the registered state decides; wiring enables it when installed and enabled'
        $r.RemoveOn | Should -BeFalse -Because 'the registered state decides; wiring enables it when installed'
        $r.AtText | Should -Be '08:00'
    }
}