# Local test runner for PSDiagKit.
# Usage: powershell -File tools\Run-Tests.ps1   (requires Pester 5+)
param(
    [string]$TestPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'tests')
)

$ErrorActionPreference = 'Stop'
Import-Module Pester -MinimumVersion 5.0
$result = Invoke-Pester -Path $TestPath -PassThru
Write-Host ("RESULT: Passed={0} Failed={1} Skipped={2}" -f $result.PassedCount, $result.FailedCount, $result.SkippedCount)
if ($result.FailedCount -gt 0) { exit 1 }
exit 0