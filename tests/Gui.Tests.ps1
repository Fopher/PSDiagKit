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
            $proc.Kill()
            $proc.WaitForExit()
            return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }
        $proc.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            Output   = ($stdout.Result + [Environment]::NewLine + $stderr.Result)
            TimedOut = $false
        }
    }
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
        $child = @"
`$ErrorActionPreference = 'Stop'
function Get-WpfAssemblies {
    @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object {
        `$name = `$_.GetName().Name
        (`$name -like 'Presentation*') -or (`$name -eq 'WindowsBase')
    } | ForEach-Object { `$_.FullName })
}
`$before = @(Get-WpfAssemblies)
Import-Module '$dest\PSDiagKit.psd1' -Force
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
        $child = @"
`$ErrorActionPreference = 'Stop'
Import-Module '$dest\PSDiagKit.psd1' -Force
Set-Content -LiteralPath '$dest\src\GuiWindow.xaml' -Value 'this is not valid xaml' -Encoding ASCII
try { Show-PSDKGui; Write-Output 'CASE1=NOERROR' }
catch { Write-Output ('CASE1=THREW|' + `$_.Exception.Message) }
Remove-Item -LiteralPath '$dest\src\GuiWindow.xaml' -Force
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