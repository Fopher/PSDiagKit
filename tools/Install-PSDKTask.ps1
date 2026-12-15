<#
.SYNOPSIS
    Registers the PSDiagKit scheduled health-check task.
.DESCRIPTION
    Creates a daily Task Scheduler entry that runs a zero-dependency
    command line:

        powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass `
            -Command "Import-Module PSDiagKit; Invoke-PSDKCheck"

    The module must already be installed for the current user. The task
    runs as the current user with S4U logon by default, so it also runs
    while nobody is logged on. Some hosts deny S4U registration without
    elevation; the script then falls back to Interactive (runs only
    while the user is signed in) with a warning. Checks that need
    elevation (some disk health queries, the Security event log) degrade
    to Skip; see docs\SCHEDULING.md.

    PS 5.1 notes baked in below: no -Priority on
    New-ScheduledTaskSettingsSet (missing on older builds), and there is
    no Restart-ScheduledTask cmdlet (see Uninstall-PSDKTask.ps1).
.PARAMETER TaskName
    Task name in the Task Scheduler library. Default: 'PSDiagKit Health Check'.
.PARAMETER At
    Daily start time, any format Get-Date understands ('08:00', '8am').
.PARAMETER ConfigPath
    Optional config file passed to Invoke-PSDKCheck -ConfigPath.
.PARAMETER LogonType
    S4U (default) runs while logged off; Interactive only runs while
    the user is signed in.
.PARAMETER Force
    Replace an existing task with the same name instead of failing.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKTask.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskName = 'PSDiagKit Health Check',
    [string]$At = '08:00',
    [string]$ConfigPath = '',
    [ValidateSet('S4U', 'Interactive')]
    [string]$LogonType = 'S4U',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command -Name 'Register-ScheduledTask' -ErrorAction SilentlyContinue)) {
    throw 'The ScheduledTasks module is required (Get-Command Register-ScheduledTask found nothing). It ships with Windows 8/10/11 and Windows Server 2012+.'
}

# Validate all inputs before touching any existing task state.
# A double quote would terminate the outer -Command string at the native
# command-line level, so reject it up front.
if ($ConfigPath -and $ConfigPath.Contains('"')) {
    throw 'ConfigPath must not contain a double quote character.'
}

# Session-0-safe identity lookup: USERDOMAIN can be wrong under SSH
# (WindowsIdentity resolves the local SAM account correctly).
$identity = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    if (-not $Force) {
        throw "Task '$TaskName' already exists. Re-run with -Force to replace it."
    }
    if ($PSCmdlet.ShouldProcess($TaskName, 'Unregister existing scheduled task')) {
        Write-Output "Replacing existing task '$TaskName'."
        # Stop only when actually running; a failed stop is not fatal,
        # unregister proceeds either way.
        if ($existing.State -eq 'Running') {
            try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop }
            catch { Write-Output "Task '$TaskName' could not be stopped ($($_.Exception.Message)); continuing." }
        }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    }
}

# PowerShell argument string: single quotes inside the -Command payload
# are escaped PowerShell-style (doubled), the outer quotes stay double.
$command = 'Import-Module PSDiagKit; Invoke-PSDKCheck'
if ($ConfigPath) {
    $escaped = $ConfigPath.Replace("'", "''")
    $command += " -ConfigPath '$escaped'"
}
$argument = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "{0}"' -f $command

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 1)
# Deliberately no -Priority here: the parameter is missing on older
# PS 5.1 builds, and normal priority is the right default for a check.
$principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType $LogonType -RunLevel Limited

if ($PSCmdlet.ShouldProcess($TaskName, "Register daily scheduled task at $At as $identity ($LogonType)")) {
    $effectiveLogon = $LogonType
    try {
        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $trigger `
            -Settings $settings `
            -Principal $principal `
            -Description 'PSDiagKit scheduled health check' | Out-Null
    }
    catch {
        # Registering an S4U principal can require elevation on some
        # hosts. Fall back to Interactive (runs only while the user is
        # signed in) instead of failing outright.
        if ($LogonType -ne 'S4U' -or $_.Exception.Message -notmatch 'denied') {
            throw
        }
        Write-Warning "S4U registration was denied (elevation usually required); registering as Interactive instead."
        $effectiveLogon = 'Interactive'
        $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask `
            -TaskName $TaskName `
            -Action $action `
            -Trigger $trigger `
            -Settings $settings `
            -Principal $principal `
            -Description 'PSDiagKit scheduled health check' | Out-Null
    }
    Write-Output "Registered scheduled task '$TaskName' (daily at $At, logon $effectiveLogon)."
    Write-Output 'Smoke-test it once with notifications disabled before trusting alerts: docs\SCHEDULING.md'
}
