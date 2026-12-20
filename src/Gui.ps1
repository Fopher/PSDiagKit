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

function Show-PSDKGui {
    <#
    .SYNOPSIS
        Opens the PSDiagKit desktop window.
    .DESCRIPTION
        Creates a dedicated STA runspace that hosts the WPF dispatcher,
        loads GuiWindow.xaml from the module folder, and blocks until the
        window is closed. Closing the window quits the command; there is
        no tray residency and no background process.
        WPF assemblies load here and never at module import. Hosting
        failures (missing file, XAML parse error, assembly problems) are
        captured inside the runspace and re-thrown as terminating errors
        on the caller thread; the command never hangs when the dispatcher
        loop never starts.
    #>
    [CmdletBinding()]
    param()

    # Lazy load: on a fresh session (especially PS 5.1) XamlReader is
    # unresolvable until these assemblies load. Idempotent on repeat calls.
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

    $xamlPath = Get-PSDKGuiXamlPath
    if (-not (Test-Path -LiteralPath $xamlPath)) {
        throw "PSDiagKit GUI definition not found: $xamlPath"
    }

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
    $window.ShowDialog() | Out-Null
    [pscustomobject]@{ Ok = $true; Error = '' }
}
catch {
    [pscustomobject]@{ Ok = $false; Error = $_.ToString() }
}
'@).AddArgument($xamlPath)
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