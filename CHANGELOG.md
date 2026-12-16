# Changelog

All notable changes to this project are documented here. The format follows
Keep a Changelog, and this project uses semantic versioning.

## [0.1.0] - 2026-12-15

Initial public release.

### Added

- Check engine with a stable result contract (`Pass` / `Warn` / `Fail` /
  `Skip`), per-check error isolation, and threshold-driven status decisions.
- Five built-in checks: Uptime (with unexpected-shutdown detection),
  Services, Network (ping and DNS), EventLog (error/critical counting with
  per-log samples), and DiskHealth (physical disk health plus volume free
  space). All degrade gracefully instead of failing.
- Custom-check loader: drop a `.ps1` into the checks folder and it joins the
  same pipeline; broken custom checks are reported as `Skip`, never `Fail`.
- JSON-lines logging with daily files and automatic retention pruning
  (30 days by default).
- Self-contained HTML and Markdown report renderers, opt-in per run or via
  configuration.
- Notifiers for ntfy (bearer tokens via token files, never echoed) and
  generic webhooks, with secret masking on failure, and alerts sent only
  when at least one check is `Warn` or `Fail`.
- Task Scheduler install/uninstall helper scripts with a service-account
  preference and an interactive fallback.
- Deep-merged JSON configuration over built-in defaults, with typo warnings
  for unknown keys.
- Pester test suite (168 tests) verified on Windows PowerShell 5.1 and
  PowerShell 7.x.