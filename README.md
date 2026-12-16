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
- Graceful degradation everywhere: a check that cannot run reports `Skip`
  with an explanation, and a broken custom check never fails the run.

## Requirements

- Windows with Windows PowerShell 5.1 or later, or PowerShell 7.x.
- Pester 5 or later, only for running the test suite (development, not
  runtime).

## Installation

PSDiagKit is not published to the PSGallery in v0.1.0, and Windows PowerShell
5.1's `Install-Module` has no `-Path` parameter, so install by copying the
repository contents to a user-scoped module path:

```powershell
# From the root of the PSDiagKit repository.
$dest = Join-Path $HOME 'Documents\WindowsPowerShell\Modules\PSDiagKit'
New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item -Path 'src', 'checks', 'PSDiagKit.psd1', 'PSDiagKit.psm1' -Destination $dest -Recurse -Force
```

For PowerShell 7 only, use `Documents\PowerShell\Modules` instead. To use the
module from both shells, copy it to both paths. Then load it with:

```powershell
Import-Module PSDiagKit
```

## Quick start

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
denied unelevated. `tools\Uninstall-PSDKTask.ps1` removes it. Details in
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