# Custom Checks

PSDiagKit ships five built-in checks. Custom checks let you add your own
with a small PowerShell script, no module changes and no redeploy.

## Where custom checks live

Custom checks are discovered from the `ChecksPath` config value:

- Default: `%LOCALAPPDATA%\PSDiagKit\checks` (or `%USERPROFILE%\PSDiagKit\
checks` if `%LOCALAPPDATA%` is unavailable; the directory is created by
  you, not by the installer, and a missing directory simply means no
  custom checks).
- Override in `config.json` with an absolute path:

```json
{
  "ChecksPath": "D:\\psdiagkit\\checks"
}
```

Only top-level `*.ps1` files are discovered; subdirectories are ignored.
Discovery happens on every run, so adding or removing a script needs no
restart and no re-import of the module.

## Naming

The file name without its extension becomes the check name in results,
reports, and alert titles. Pick something descriptive, for example
`Check-BackupShare.ps1` produces a check named `Check-BackupShare`.

A custom script whose name collides with an *enabled* built-in check
(`Uptime`, `Services`, `Network`, `EventLog`, `DiskHealth`) never runs:
the built-in wins and the loader warns once about the collision.
Disabling the built-in in config frees its name for a custom script.

## The contract

A custom check script must:

1. Optionally declare `param($Config)` as its first line. The loader
   passes the full merged configuration, so the script can read any
   config value it needs.
2. Emit exactly one check result, normally from the `New-PSDKCheckResult`
   factory:

```powershell
param($Config)

New-PSDKCheckResult -Name 'MyCheck' -Status 'Pass' -Message 'everything is fine'
```

`Status` must be one of `Pass`, `Warn`, `Fail`, `Skip`. Use `Skip` when
the check could not run (missing tooling, no permission) rather than
`Fail`: `Skip` means "not verified", `Fail` means "verified problem".

If the result does not set `Name`, the loader fills it from the file name.

## Copy-paste template

```powershell
# MyCheck: one short paragraph about what this verifies.

$checkName = 'MyCheck'

$threshold = 10

$actual = 0
$note = ''
try {
    # Replace with the probe for your environment. Keep it read-only
    # and fast; a slow check delays every scheduled run.
    $actual = 42
}
catch {
    $note = $_.Exception.Message
}

if ($note) {
    New-PSDKCheckResult -Name $checkName -Status 'Skip' -Message "Could not verify: $note"
}
elseif ($actual -gt $threshold) {
    New-PSDKCheckResult -Name $checkName -Status 'Fail' `
        -Message "Value $actual exceeds threshold $threshold." `
        -Details ([ordered]@{ Actual = $actual; Threshold = $threshold })
}
else {
    New-PSDKCheckResult -Name $checkName -Status 'Pass' `
        -Message "Value $actual is within threshold $threshold." `
        -Details ([ordered]@{ Actual = $actual; Threshold = $threshold })
}
```

## What happens when a script is broken

One bad script can never take down a run. The loader turns each of these
into a `Skip` result plus a warning, and the remaining checks continue:

- the script throws or has a parse error
- the script emits nothing
- the script emits more than one object
- the emitted object is not a result (missing `Status`, or an unknown
  `Status` value)

## Running a custom check on its own

Custom checks are plain scripts. Test one before installing it:

```powershell
Import-Module PSDiagKit
Invoke-PSDKCustomCheck -Path .\Check-MyCheck.ps1 -Config (Get-PSDKDefaultConfig)
```

`Invoke-PSDKCheck` picks the script up automatically on the next run; no
registration step exists.

## Security notes

- Custom check scripts are dot-sourced: they run with your user
  privileges and full access to the session. Only place scripts under
  `ChecksPath` that you would run yourself. Avoid `exit` in a check
  script: it terminates the whole session, which no error handling can
  intercept.
- PSDiagKit never elevates. Checks that need admin rights (some disk
  health queries, the Security event log) should degrade to `Skip` with
  an explanatory message instead of failing.
- Keep checks read-only where possible. A monitoring tool that changes
  state is hard to trust in an alert pipeline.

## Examples

Two worked examples live in `examples/checks/`:

- `Check-MirrorHealth.ps1`: redundant array member health via
  `Get-PhysicalDisk`, with graceful degradation when the Storage module
  is unavailable or elevation is required.
- `Check-ShareReachable.ps1`: verifies a UNC backup share stays
  reachable, and fails when it does not.
