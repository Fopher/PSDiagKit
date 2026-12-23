# Scheduling PSDiagKit

PSDiagKit ships two helper scripts in `tools\` that register and remove a
daily Task Scheduler entry. They are plain scripts, not module functions:
run them directly.

## Install

First make the module resolvable for the account that will run the task
(the scheduled task runs plain `powershell.exe`, i.e. Windows PowerShell
5.1). Run the module installer from the clone; it copies the module into the
user module path and verifies it loads. Because the task runs Windows
PowerShell 5.1, use `-Both` if you ran the installer from PowerShell 7:

```powershell
# From the root of the PSDiagKit clone:
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKModule.ps1 -Both
```

Verify with `Import-Module PSDiagKit` (no path). Then register the task:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKTask.ps1
```

Useful parameters:

| Parameter      | Default                    | Meaning                                    |
| -------------- | -------------------------- | ------------------------------------------ |
| `-TaskName`    | `PSDiagKit Health Check`   | Name in the Task Scheduler library         |
| `-At`          | `08:00`                    | Daily start time (`'08:00'`, `'8am'`)      |
| `-ConfigPath`  | (none)                     | Config file passed to `Invoke-PSDKCheck`   |
| `-LogonType`   | `S4U`                      | `S4U` runs while logged off; `Interactive` only while signed in |
| `-Force`       | off                        | Replace an existing task instead of failing |

Dry-run first with `-WhatIf` to see exactly what would be registered.

The installer also creates a per-user Start Menu shortcut, `PSDiagKit
GUI`, that launches the GUI (`Import-Module PSDiagKit; Show-PSDKGui`).
Re-running the installer updates the shortcut in place.

## What gets registered

```text
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass ^
    -Command "Import-Module PSDiagKit; Invoke-PSDKCheck"
```

Notes:

- The module must already be installed for the current user. The task
  does not track the clone location; it relies on module resolution.
- The task runs as the current user with **S4U** logon by default, so
  checks also run while nobody is logged on. Some hosts deny S4U
  registration without elevation; the installer then falls back to
  `Interactive` (runs only while the user is signed in) and says so.
  Checks that need elevation (some disk-health queries, the Security
  event log) degrade to `Skip` with a warning; that is expected, not a
  failure.
- Settings: start on batteries, do not stop on batteries, start when
  available if the machine was off at the scheduled time, ignore overlap
  (a new run never queues behind a running one), 1-hour execution limit.
- No `-Priority` is passed to the task settings: that parameter is
  missing on older PS 5.1 builds, and normal priority is fine.

## Recommended first run (dogfood)

Before trusting notifications, verify the pipeline once with alerts
disabled:

1. Make sure your config has no `Notifiers` entries (or all
   `Enabled: false`).
2. Register the task and start it manually:

   ```powershell
   Start-ScheduledTask -TaskName 'PSDiagKit Health Check'
   ```

3. Check the log file under `%LOCALAPPDATA%\PSDiagKit\logs` and, if
   reports are enabled, `%LOCALAPPDATA%\PSDiagKit\reports`.
4. Only after a clean run, enable a notifier and re-test with
   `Invoke-PSDKCheck -ForceAlert` manually.

## Uninstall / rollback

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Uninstall-PSDKTask.ps1
```

Stops the task if it is running and unregisters it. The module itself and
any log/report files are left untouched. If the task is stuck and cannot
be removed, `schtasks /End /TN "PSDiagKit Health Check"` and
`schtasks /Delete /TN "PSDiagKit Health Check" /F` are the cmd.exe
fallbacks.

## GUI schedule control

The PSDiagKit GUI (Start Menu shortcut `PSDiagKit GUI`, or
`Import-Module PSDiagKit; Show-PSDKGui`) manages the same scheduled task
from its Schedule tab:

- It shows the registered state: task name, state, enabled or disabled,
  next run time, logon type, daily time, and the config path the task
  runs with.
- Install / Update replaces the registration with the daily time and
  config path shown on the tab (it asks first, because it replaces).
- Enable and Disable toggle the task; Remove unregisters it (it asks
  first).
- When the task's `-ConfigPath` differs from the config the GUI edits,
  the tab warns: scheduled runs would read the other file, and their
  results would not appear in the GUI.

The GUI runs the same bundled scripts from the installed module's
`tools\` folder, so the registration rules above (S4U default,
Interactive fallback, settings) apply unchanged. A fallback warning
surfaces in the GUI instead of scrolling past in a console.

## Manual runs

The same command line works interactively:

```powershell
Import-Module PSDiagKit
Invoke-PSDKCheck                     # zero-config run
Invoke-PSDKCheck -Report             # one-off report export
Invoke-PSDKCheck -ForceAlert         # bypass the Warn/Fail alert gate
```
