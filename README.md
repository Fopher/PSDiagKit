# PSDiagKit

PSDiagKit is a Windows health-monitoring module for homelab and small-server
administrators. It runs a set of configurable checks on a schedule or on
demand, keeps a JSON-lines history, produces HTML or Markdown reports, and
pushes notifications through ntfy or a generic webhook when something needs
attention. It runs on Windows PowerShell 5.1 and PowerShell 7.x with no
external module dependencies.

## Features

- Five built-in checks: Uptime, Services, Network, EventLog, and DiskHealth.
  All are threshold-driven and return `Pass` / `Warn` / `Fail` / `Skip`.
- Custom checks: drop a `.ps1` file into the custom checks folder and it runs
  in the same pipeline.
- A JSON-lines log with automatic retention pruning, written on every run.
- Reports as a self-contained HTML page or Markdown file (opt-in).
- Alerts to ntfy and generic webhooks, sent only when at least one check is
  `Warn` or `Fail`.
- Helper scripts to register or remove a Windows Task Scheduler job.
- A WPF GUI (`Show-PSDKGui`) with a dashboard, guided settings editor,
  history and report browser, test alerts, and schedule control.
- Graceful degradation everywhere: a check that cannot run reports `Skip`
  with an explanation, and a broken custom check never fails the run.

## Requirements

- Windows with Windows PowerShell 5.1 or later, or PowerShell 7.x.
- Pester 5 or later, only for running the test suite (development, not
  runtime).

## Get the code

PSDiagKit is not published to the PSGallery. Download it from
GitHub, either by cloning or by using **Download ZIP** on the repository
page:

```powershell
git clone https://github.com/Fopher/PSDiagKit.git
Set-Location PSDiagKit
```

This folder is your *working copy*: the code you edit and pull updates into.
Installing (next step) makes a separate *installed copy* that PowerShell
loads when you run `Import-Module PSDiagKit` by name. The installed copy is
what the scheduled task runs, so after pulling new code you should re-run the
installer to refresh it.

### Try it in 30 seconds, no install

If you only want to see it work first, run straight from the clone. Loading
by path works from any directory, no install required:

```powershell
Import-Module .\PSDiagKit.psd1
Invoke-PSDKCheck
```

## Install

Run the installer script from the clone. It copies the module runtime
(`src`, `checks`, and the two module files) into your user module path and
verifies the copy loads:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKModule.ps1
```

Note that `powershell` always starts Windows PowerShell 5.1, so the command
above installs to the 5.1 path no matter which shell you typed it in. From
PowerShell 7, run the script directly instead to install to the PowerShell 7
path:

```powershell
pwsh -NoProfile -File .\tools\Install-PSDKModule.ps1
```

The installer targets the PowerShell you run it from: Windows PowerShell 5.1
installs to `Documents\WindowsPowerShell\Modules\PSDiagKit`, PowerShell 7 to
`Documents\PowerShell\Modules\PSDiagKit`. The scheduled task runs Windows
PowerShell 5.1, so if you use both shells (or ran the installer from
PowerShell 7), add `-Both` to install to both paths at once:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Install-PSDKModule.ps1 -Both
```

The installer is idempotent: re-run it after `git pull` to refresh the
installed copy. It only touches the module folder; logs, reports, and config
under `%LOCALAPPDATA%\PSDiagKit` are never modified. The installer also
creates a per-user Start Menu shortcut (**PSDiagKit GUI**) that launches
the GUI, and bundles the task scripts under the installed module's
`tools\` folder so the GUI's Schedule tab can run them.

To confirm it worked, open a new shell and load the module by name (no path):

```powershell
Import-Module PSDiagKit
Get-Module PSDiagKit | Select-Object Name, Version, ModuleBase
```

The `ModuleBase` shown should be the module folder you installed to.

## Run

A first run needs no configuration at all:

```powershell
Invoke-PSDKCheck
```

Every run writes one JSON object per check to
`%LOCALAPPDATA%\PSDiagKit\logs\psdk-<date>.jsonl` and deletes daily log files
older than the retention window (30 days by default). Reports are off by
default;
add `-Report` for a one-off HTML report in
`%LOCALAPPDATA%\PSDiagKit\reports`, or turn on scheduled reports in config.
Alerts are silent until at least one check is `Warn` or `Fail`, and no
notifiers are configured by default, so nothing is sent anywhere until you
add one.

To customize behavior, create `%LOCALAPPDATA%\PSDiagKit\config.json`. Your
values are deep-merged over the built-in defaults; unknown keys produce a
warning, and malformed JSON is an error rather than a silent fallback. See
`examples\config.sample.json` for a complete example.

## GUI

PSDiagKit ships a WPF desktop GUI, `Show-PSDKGui`. Launch it from the
Start Menu shortcut **PSDiagKit GUI** (created by the installer), or:

```powershell
Import-Module PSDiagKit
Show-PSDKGui
```

The window pairs a header (Run Now with an elapsed indicator), status
cards, and a footer (Open Latest Report) with four tabs:

- **Dashboard**: one row per check for the latest run, with expandable
  details.
- **Settings**: a guided editor for every config section with inline
  validation, plus the notifiers list with a **Send Test Alert** button
  that verifies a notifier using a clearly labeled sample payload. Saving
  is atomic, with a one-shot `.bak` backup on the first overwrite;
  unknown keys are preserved and surfaced, and a malformed config blocks
  saving instead of being overwritten.
- **History**: browse past runs from the JSON-lines logs and export a
  selected run as HTML, Markdown, or both.
- **Schedule**: view the registered scheduled task (state, next run, logon
  type, daily time, and config path), install or update it, enable or
  disable it, or remove it. It warns when the task's config path differs
  from the one the GUI edits, so scheduled results always show up here.

The GUI reads and writes the same `%LOCALAPPDATA%\PSDiagKit` data as the
CLI, so runs started from the GUI and scheduled runs stay consistent.
Closing the window quits; there is no tray icon and no background process.

## Built-in checks

| Check | What it does | Notable defaults |
| --- | --- | --- |
| Uptime | Reports system uptime and detects evidence of an unexpected shutdown near the last boot. | Threshold disabled (`MaxUptimeDays: 0`); shutdown detection on. |
| Services | Verifies configured services exist, are running, and match the expected start type. | Empty list, so the check stays dormant (Pass) until you add names. |
| Network | Pings configured targets and resolves configured DNS names. | Empty target list, dormant until configured. |
| EventLog | Counts errors and critical events in the last 24 hours. | Logs: System, Application. Any error is a Fail unless `MaxErrors` allows some. |
| DiskHealth | Checks physical disk health and volume free space. | Warn at or below 15% or 5 GB free; Fail at or below 5% or 2 GB free. |

## Elevation requirements

Nothing in PSDiagKit requires elevation by default. Each check degrades
instead of failing when elevated data is unavailable:

- **Uptime, Services, Network** run fine as a standard user.
- **EventLog** reads System and Application (the defaults), which standard
  users can read. The Security log needs elevation: an unreadable log marks
  that check `Warn`, and if every configured log is unreadable the check
  reports `Skip`.
- **DiskHealth** checks volume free space without elevation. Physical disk
  health via `Get-PhysicalDisk` (Storage module) requires elevation on some
  systems; where it is unavailable the physical-disk part is skipped and the
  result carries a note explaining what was not checked.

Running the whole module elevated (for example from the scheduled task with
an administrative account) simply yields more complete results.

## Sample report

Reports render as a self-contained HTML page (no external assets):

![Sample HTML report](docs/report-sample.png)

The Markdown renderer produces the same summary and per-check table as plain
text, suitable for pasting into issue trackers or notes.

## Custom checks

A custom check is a `.ps1` file in `%LOCALAPPDATA%\PSDiagKit\checks` that is
dot-sourced with your config and returns exactly one result object built with
`New-PSDKCheckResult`. A file that throws or returns the wrong shape is
reported as `Skip` with a warning, never `Fail`, and never blocks the run.
See [docs/CUSTOM-CHECKS.md](docs/CUSTOM-CHECKS.md) for the contract and
examples in `examples\checks`.

## Scheduling

`tools\Install-PSDKTask.ps1` registers a daily Task Scheduler job that runs
`Import-Module PSDiagKit; Invoke-PSDKCheck`. It prefers a service-account
registration and falls back to an interactive-logon task when registration is
denied unelevated. `tools\Uninstall-PSDKTask.ps1` removes it. The GUI's
Schedule tab manages the same task: view its state, install or update it,
enable or disable it, and remove it. Details in
[docs/SCHEDULING.md](docs/SCHEDULING.md).

## Development

Run the test suite (Pester 5 or later) on any supported host:

```powershell
.\tools\Run-Tests.ps1
```

The suite is pure ASCII and passes on Windows PowerShell 5.1 and PowerShell
7.x.

## License

MIT. See [LICENSE](LICENSE).