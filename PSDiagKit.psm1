# PSDiagKit module loader: dot-sources engine and check files, exports public functions.

$psdkSrc = Join-Path $PSScriptRoot 'src'
if (Test-Path -LiteralPath $psdkSrc) {
    Get-ChildItem -LiteralPath $psdkSrc -Filter '*.ps1' | Sort-Object Name | ForEach-Object {
        . $_.FullName
    }
}

$psdkChecks = Join-Path $PSScriptRoot 'checks'
if (Test-Path -LiteralPath $psdkChecks) {
    Get-ChildItem -LiteralPath $psdkChecks -Filter '*.ps1' | Sort-Object Name | ForEach-Object {
        . $_.FullName
    }
}

Export-ModuleMember -Function @(
    'New-PSDKCheckResult'
    'Get-PSDKDefaultConfig'
    'Set-PSDKConfig'
    'Invoke-PSDKCheckRun'
    'Get-PSDKCheckDefinition'
    'Invoke-PSDKCheck'
    'Resolve-PSDKDefaultPath'
    'Find-PSDKCustomCheck'
    'Invoke-PSDKCustomCheck'
    'Write-PSDKLog'
    'Update-PSDKLogRetention'
    'ConvertTo-PSDKMarkdown'
    'ConvertTo-PSDKHtml'
    'Export-PSDKReport'
    'Send-PSDKAlert'
    'Test-PSDKDiskHealth'
    'Test-PSDKEventLog'
    'Test-PSDKNetwork'
    'Test-PSDKServices'
    'Test-PSDKUptime'
    'Show-PSDKGui'
)