<#
.SYNOPSIS
    Removes the PSDiagKit scheduled health-check task (rollback for
    tools\Install-PSDKTask.ps1).
.DESCRIPTION
    Stops the task if it is running and unregisters it. The PSDiagKit
    module itself is left installed; remove it separately with
    Uninstall-Module PSDiagKit if wanted. Log and report files under
    %LOCALAPPDATA%\PSDiagKit are also left untouched.
.PARAMETER TaskName
    Task name to remove. Default: 'PSDiagKit Health Check'.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Uninstall-PSDKTask.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskName = 'PSDiagKit Health Check'
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command -Name 'Unregister-ScheduledTask' -ErrorAction SilentlyContinue)) {
    throw 'The ScheduledTasks module is required (Get-Command Unregister-ScheduledTask found nothing). It ships with Windows 8/10/11 and Windows Server 2012+.'
}

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $task) {
    Write-Output "No scheduled task named '$TaskName' is registered; nothing to do."
    return
}

if ($PSCmdlet.ShouldProcess($TaskName, 'Stop and unregister scheduled task')) {
    # PS 5.1 has no Restart-ScheduledTask; Stop then (implicit) Unregister
    # is the supported way to deal with a running task. Stop only when the
    # task is actually running; a failed stop is not fatal for the
    # unregister.
    if ($task.State -eq 'Running') {
        try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop }
        catch { Write-Output "Task '$TaskName' could not be stopped ($($_.Exception.Message)); continuing with unregister." }
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output "Removed scheduled task '$TaskName'."
}
