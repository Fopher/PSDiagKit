<#
.SYNOPSIS
    Installs the PSDiagKit module to a user-scoped module path so that
    'Import-Module PSDiagKit' and the scheduled health-check task can find it.
.DESCRIPTION
    Copies the module runtime (src, checks, PSDiagKit.psd1, PSDiagKit.psm1)
    from this repository into a PowerShell user module path, verifies the copy
    loads, bundles the scheduled-task scripts (Install-PSDKTask.ps1 and
    Uninstall-PSDKTask.ps1) under the installed module's tools\ folder,
    creates the per-user Start Menu shortcut for the GUI, and prints the
    commands to run next.

    By default the installer targets the module path of the PowerShell session
    you run it from:
      Windows PowerShell 5.1 (Desktop edition):
          Documents\WindowsPowerShell\Modules\PSDiagKit
      PowerShell 7 and later (Core edition):
          Documents\PowerShell\Modules\PSDiagKit

    Use -Both to install to both paths at once. This is recommended when you
    use both shells, because the scheduled task runs Windows PowerShell 5.1.

    The installer is idempotent: re-running it refreshes the installed copy so
    renamed or removed files do not linger. It never touches logs, reports, or
    config under %LOCALAPPDATA%\PSDiagKit.

    This script only installs the module. To register the daily scheduled task,
    run tools\Install-PSDKTask.ps1 afterwards (see docs\SCHEDULING.md).
.PARAMETER Both
    Install to both the Windows PowerShell 5.1 and the PowerShell 7 module
    paths instead of only the current shell's path.
.PARAMETER Destination
    Install to this exact module folder instead of auto-detecting. Advanced
    and testing use; when set, the installer copies a single module folder to
    this path and ignores shell detection and -Both.
.PARAMETER ShortcutDirectory
    Folder for the per-user Start Menu shortcut. Defaults to
    %APPDATA%\Microsoft\Windows\Start Menu\Programs\PSDiagKit. Override it in
    tests so assertions never write a real .lnk into the user profile.
.PARAMETER WhatIf
    Show what would be installed without copying anything.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKModule.ps1
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKModule.ps1 -Both
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Both,
    [string]$Destination = '',
    [string]$ShortcutDirectory = ''
)

$ErrorActionPreference = 'Stop'

# --- Locate the repository root and the runtime items to install. ---
# This script lives in <repo>\tools, so the repository root is its parent.
# Self-location means the installer works no matter which directory you run
# it from; there are no relative-path assumptions.
$repoRoot = Split-Path -Parent $PSScriptRoot
$runtimeItems = @('src', 'checks', 'PSDiagKit.psd1', 'PSDiagKit.psm1')
# The scheduled-task scripts are bundled under <module>\tools so the GUI
# Schedule tab (and manual runs) can invoke them from the installed copy.
# They must not live in src\ or checks\: PSDiagKit.psm1 dot-sources every
# file in those two folders at import, and the task scripts are not module
# functions.
$taskScriptSourceDir = 'tools'
$taskScriptItems = @('Install-PSDKTask.ps1', 'Uninstall-PSDKTask.ps1')

$missing = @()
foreach ($item in $runtimeItems) {
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot $item))) {
        $missing += $item
    }
}
foreach ($item in $taskScriptItems) {
    $rel = Join-Path $taskScriptSourceDir $item
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot $rel))) {
        $missing += $rel
    }
}
if ($missing.Count -gt 0) {
    throw ("Cannot install: missing runtime item(s) under {0}: {1}. " +
        'Run this script from a PSDiagKit repository clone.') -f $repoRoot, ($missing -join ', ')
}

# Read the version from the manifest so it can be reported after copying.
$manifestPath = Join-Path $repoRoot 'PSDiagKit.psd1'
$manifestData = Import-PowerShellDataFile -LiteralPath $manifestPath
$version = [string]$manifestData.ModuleVersion

# --- Resolve the target module folder or folders. ---
function Get-PSDKUserModulePath {
    param([string]$Edition)
    # GetFolderPath('MyDocuments') honors a redirected Documents folder
    # (for example OneDrive), unlike a hardcoded $HOME\Documents.
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if ($Edition -eq 'Core') {
        return (Join-Path $docs 'PowerShell\Modules\PSDiagKit')
    }
    return (Join-Path $docs 'WindowsPowerShell\Modules\PSDiagKit')
}

function Remove-PSDKInstalledItem {
    # Deletes one previously installed item from a destination folder.
    # Junction-safe: Windows PowerShell 5.1 Remove-Item -Recurse can follow
    # a junction or symlink and delete the link target's contents, so a
    # reparse point is removed as a link itself and the copy recreates a
    # real folder.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $attributes = (Get-Item -LiteralPath $Path -Force).Attributes
    if ($attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        if (Test-Path -LiteralPath $Path -PathType Container) {
            [System.IO.Directory]::Delete($Path, $false)
        }
        else {
            [System.IO.File]::Delete($Path)
        }
    }
    else {
        Remove-Item -LiteralPath $Path -Recurse -Force
    }
}

$targets = @()
if ($Destination) {
    # Guard the -Destination seam against misuse. The clean-replace step
    # deletes files with the runtime item names inside the destination, so a
    # destination pointing at the repository (or its root) would destroy the
    # source tree before copying from it.
    if ($Destination -match '[\*\?\[\]]') {
        throw ("Invalid -Destination '{0}': wildcard characters are not " +
            'allowed in a module folder path.') -f $Destination
    }
    # Check a bare drive ('C:' or 'C:\') before GetFullPath, which would
    # resolve 'C:' to the caller's current directory on that drive.
    if ($Destination -match '^[A-Za-z]:\\?$') {
        throw ("Invalid -Destination '{0}': a drive root is not a module " +
            'folder. Choose a dedicated subfolder.') -f $Destination
    }
    $Destination = [System.IO.Path]::GetFullPath($Destination)
    if ([string]::IsNullOrEmpty((Split-Path -Path $Destination -NoQualifier))) {
        throw ("Invalid -Destination '{0}': a drive root is not a module " +
            'folder. Choose a dedicated subfolder.') -f $Destination
    }
    $fullRepo = [System.IO.Path]::GetFullPath($repoRoot)
    if ($Destination -eq $fullRepo -or
        $Destination.StartsWith($fullRepo + [System.IO.Path]::DirectorySeparatorChar,
            [System.StringComparison]::OrdinalIgnoreCase)) {
        throw ("Invalid -Destination '{0}': the destination must not be the " +
            'repository folder or a subfolder of it. Installing there would ' +
            'delete the source files before copying them.') -f $Destination
    }
    $targets += $Destination
}
elseif ($Both) {
    $targets += (Get-PSDKUserModulePath -Edition 'Desktop')
    $targets += (Get-PSDKUserModulePath -Edition 'Core')
}
else {
    $targets += (Get-PSDKUserModulePath -Edition $PSVersionTable.PSEdition)
}

Write-Output ("PSDiagKit {0} installer." -f $version)
Write-Output ("Source: {0}" -f $repoRoot)

foreach ($target in $targets) {
    if (-not $PSCmdlet.ShouldProcess($target,
        'Install PSDiagKit module (replaces any previously installed copy)')) {
        continue
    }

    # Create the destination module folder if it does not exist yet.
    New-Item -ItemType Directory -Path $target -Force | Out-Null

    # Clean replace: remove any previously installed runtime items first so a
    # renamed or deleted file cannot linger and still be dot-sourced by the
    # module loader on the next run. The bundled tools\ folder is cleaned the
    # same way so a retired task script cannot linger.
    foreach ($item in $runtimeItems) {
        Remove-PSDKInstalledItem -Path (Join-Path $target $item)
    }
    Remove-PSDKInstalledItem -Path (Join-Path $target $taskScriptSourceDir)

    # Copy the runtime items fresh. Wrapped so a locked or permission-denied
    # destination produces a clear message instead of a raw stack trace.
    try {
        foreach ($item in $runtimeItems) {
            Copy-Item -LiteralPath (Join-Path $repoRoot $item) -Destination $target -Recurse -Force
        }
        # Bundle the scheduled-task scripts under <module>\tools. The module
        # loader dot-sources src\ and checks\ only, so tools\ is safe.
        $targetTools = Join-Path $target $taskScriptSourceDir
        New-Item -ItemType Directory -Path $targetTools -Force | Out-Null
        foreach ($item in $taskScriptItems) {
            Copy-Item -LiteralPath (Join-Path $repoRoot (Join-Path $taskScriptSourceDir $item)) `
                -Destination $targetTools -Force
        }
    }
    catch {
        throw (("Could not copy PSDiagKit files to {0}: {1} " +
            'Close other PowerShell windows that may be using the module, then retry.') -f $target, $_.Exception.Message)
    }

    Write-Output ("Installed PSDiagKit {0} to {1}" -f $version, $target)

    # Verify the copied module actually loads. Best effort: a conflicting
    # already-loaded instance should not fail the install, so warn instead.
    $installedManifest = Join-Path $target 'PSDiagKit.psd1'
    try {
        # -Name is the positional parameter for a manifest path on PS 5.1;
        # -Path/-LiteralPath do not exist there.
        Import-Module -Name $installedManifest -Force -ErrorAction Stop
        # Compare ModuleBase, not Path: a loaded module's Path points at the
        # .psm1 script file, and ModuleBase is the folder we installed to.
        $loaded = Get-Module -Name 'PSDiagKit' -ErrorAction SilentlyContinue |
            Where-Object { $_.ModuleBase -eq $target } |
            Select-Object -First 1
        if ($loaded) {
            Write-Output ("Verified: PSDiagKit loads (version {0})." -f $loaded.Version)
        }
        else {
            Write-Warning (("Copied to {0} and it imports, but the loaded instance " +
                'could not be matched to that folder. Confirm with ''Get-Module ' +
                "PSDiagKit | Select-Object Name, Version, ModuleBase''.") -f $target)
        }
    }
    catch {
        Write-Warning (("Files copied to {0}, but the load check failed: {1} " +
            'The install itself is fine; confirm with ''Import-Module PSDiagKit'' in a new shell.') -f $target, $_.Exception.Message)
    }
}

# --- Per-user Start Menu shortcut. Created once after the target loop:
# the shortcut is per-user, not per module path, and -Both must not create
# two identical .lnk files. Idempotent: Save() overwrites an existing
# shortcut. A failure here is fatal - the shortcut is part of the promised
# install outcome, and a raw COM stack trace would not help. ---
$shortcutDir = $ShortcutDirectory
if (-not $shortcutDir) {
    $shortcutDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\PSDiagKit'
}
if ($PSCmdlet.ShouldProcess($shortcutDir, 'Create the PSDiagKit GUI Start Menu shortcut')) {
    try {
        if (-not (Test-Path -LiteralPath $shortcutDir)) {
            New-Item -ItemType Directory -Path $shortcutDir -Force | Out-Null
        }
        $lnkPath = Join-Path $shortcutDir 'PSDiagKit GUI.lnk'
        # A local module import needs no -ExecutionPolicy Bypass; the brief
        # console flash on launch is the accepted trade for a plain
        # powershell.exe target (the plan locks this command line).
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $null
        try {
            $shortcut = $shell.CreateShortcut($lnkPath)
            $shortcut.TargetPath = 'powershell.exe'
            $shortcut.Arguments = '-NoProfile -Command "Import-Module PSDiagKit; Show-PSDKGui"'
            $shortcut.WorkingDirectory = ''
            $shortcut.Description = 'Open the PSDiagKit diagnostics window'
            $shortcut.Save()
        }
        finally {
            # Release both COM objects (IShellLink + WScript.Shell); the
            # shortcut may be unassigned if CreateShortcut threw.
            if ($null -ne $shortcut) {
                [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut)
            }
            [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
        }
        Write-Output ("Start Menu shortcut created: {0}" -f $lnkPath)
    }
    catch {
        throw (("Could not create the Start Menu shortcut in {0}: {1} " +
            'The module files are installed; fix the folder or re-run with ' +
            '-ShortcutDirectory pointing at a writable location.') -f $shortcutDir, $_.Exception.Message)
    }
}

# --- Next steps. Printed always so a -WhatIf run still shows the plan. ---
Write-Output ''
Write-Output 'Next steps:'
Write-Output '  Run a check now:       Import-Module PSDiagKit; Invoke-PSDKCheck'
Write-Output '  One-off HTML report:   Invoke-PSDKCheck -Report'
Write-Output '  Launch the GUI:        Start Menu -> PSDiagKit -> PSDiagKit GUI'
Write-Output '  Schedule daily checks: PSDiagKit GUI -> Schedule tab (or run the bundled tools\Install-PSDKTask.ps1)'

if (-not $Destination -and -not $Both) {
    $editionNote = 'Windows PowerShell 5.1'
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $editionNote = 'PowerShell 7'
    }
    Write-Output ''
    Write-Output (("Note: the scheduled task runs Windows PowerShell 5.1. You installed from {0}. " +
        'If you also use the other shell, or want the scheduled task to resolve the module ' +
        'regardless of where you ran this, re-run with -Both.') -f $editionNote)
}