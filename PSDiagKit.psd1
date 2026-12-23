@{
    RootModule           = 'PSDiagKit.psm1'
    ModuleVersion        = '0.2.0'
    GUID                 = 'e3a1c4d2-7b8f-4a6e-9c0d-5f2a8b1d4e73'
    Author               = 'Fopher'
    CompanyName          = ''
    Copyright            = 'Copyright (c) 2026 Fopher'
    Description          = 'Windows health monitoring toolkit: configurable checks, alerts, and reports for homelab and small-server administrators.'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport    = @(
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
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags       = @('health', 'monitoring', 'windows', 'homelab', 'selfhosted', 'diagnostics')
            LicenseUri = 'https://github.com/Fopher/PSDiagKit/blob/main/LICENSE'
            ProjectUri = 'https://github.com/Fopher/PSDiagKit'
            LicenseExpression = 'MIT'
        }
    }
}