# Pester tests for the built-in DiskHealth check.
# Storage cmdlets and CIM queries are mocked; no real disk enumeration happens.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'PSDiagKit check: DiskHealth' {
    BeforeAll {
        Mock Get-CimInstance -ModuleName PSDiagKit {
            param($ClassName, $Filter)
            if ($script:MockCimError) {
                throw [System.InvalidOperationException]::new($script:MockCimError)
            }
            if ($ClassName -eq 'Win32_LogicalDisk') {
                return @($script:MockVolumes)
            }
            return @()
        }
        Mock Get-PSDKRawPhysicalDisk -ModuleName PSDiagKit {
            if ($script:MockPhysicalError) {
                throw [System.Exception]::new($script:MockPhysicalError)
            }
            return @($script:MockPhysicalDisks)
        }
        Mock Get-Command -ModuleName PSDiagKit {
            param($Name)
            # Default: pretend the Storage module is present but reliability
            # counters are not available. Get-PSDKRawPhysicalDisk is mocked
            # instead of Get-PhysicalDisk because Pester 6 cannot generate a
            # mock wrapper for the Storage cmdlet (invalid type literal in
            # its parameter metadata).
            if ($Name -eq 'Get-PhysicalDisk') {
                if ($script:MockNoStorageModule) { return $null }
                return [pscustomobject]@{ Name = 'Get-PhysicalDisk'; CommandType = 'Function' }
            }
            return $null
        }
    }
    BeforeEach {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'C:'; FileSystem = 'NTFS'
                Size = 500GB; FreeSpace = 200GB
            }
        )
        $script:MockPhysicalDisks = @(
            [pscustomobject]@{
                FriendlyName = 'Mock Disk'; HealthStatus = 'Healthy'
                OperationalStatus = 'OK'
            }
        )
        $script:MockCimError = ''
        $script:MockPhysicalError = ''
        $script:MockNoStorageModule = $false
    }

    It 'passes when disks are healthy and volumes have free space' {
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'healthy'
    }

    It 'fails when a volume drops below the critical free-space percent' {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'C:'; FileSystem = 'NTFS'
                Size = 500GB; FreeSpace = 10GB   # 2% free, crit is 5%
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'C:'
    }

    It 'warns when a volume is below the warning percent but above critical' {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'C:'; FileSystem = 'NTFS'
                Size = 500GB; FreeSpace = 60GB   # 12% free, warn is 15%
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Warn'
    }

    It 'applies the gigabyte floor even when the percent looks safe' {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'D:'; FileSystem = 'NTFS'
                Size = 100GB; FreeSpace = 1.5GB   # 1.5% free; percent thresholds set to 0 below
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.DiskHealth.FreeSpaceCritPercent = 0
        $cfg.Checks.DiskHealth.FreeSpaceWarnPercent = 0
        $cfg.Checks.DiskHealth.FreeSpaceCritGB = 2
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Fail'
    }

    It 'skips volumes listed in ExcludedDrives' {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'C:'; FileSystem = 'NTFS'
                Size = 500GB; FreeSpace = 5GB    # would be crit (1%)
            },
            [pscustomobject]@{
                DeviceID = 'D:'; FileSystem = 'NTFS'
                Size = 500GB; FreeSpace = 400GB
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $cfg.Checks.DiskHealth.ExcludedDrives = @('c')
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Pass'
    }

    It 'ignores volumes with a reported size of zero' {
        $script:MockVolumes = @(
            [pscustomobject]@{
                DeviceID = 'C:'; FileSystem = 'NTFS'
                Size = 0; FreeSpace = 0
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        # Zero volumes discovered is suspicious on its own -> Warn, not Pass.
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'No volumes discovered'
    }

    It 'warns when no volumes and no physical disks are discovered' {
        $script:MockVolumes = @()
        $script:MockPhysicalDisks = @()
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Warn'
        $r.Message | Should -Match 'No physical disks discovered'
        $r.Message | Should -Match 'No volumes discovered'
    }

    It 'fails on an unhealthy physical disk' {
        $script:MockPhysicalDisks = @(
            [pscustomobject]@{
                FriendlyName = 'Bad Disk'; HealthStatus = 'Unhealthy'
                OperationalStatus = 'Warning'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Fail'
        $r.Message | Should -Match 'Bad Disk'
    }

    It 'warns on unknown physical disk health instead of failing' {
        $script:MockPhysicalDisks = @(
            [pscustomobject]@{
                FriendlyName = 'Quiet Controller Disk'; HealthStatus = 'Unknown'
                OperationalStatus = 'OK'
            }
        )
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Warn'
    }

    It 'notes and continues when the Storage module is absent' {
        $script:MockNoStorageModule = $true
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'Storage module not installed'
    }

    It 'notes and continues when Get-PhysicalDisk needs elevation' {
        $script:MockPhysicalError = 'Access is denied.'
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Pass'
        $r.Message | Should -Match 'may require elevation'
    }

    It 'skips when neither the Storage module nor CIM is available' {
        $script:MockNoStorageModule = $true
        $script:MockCimError = 'CIM query failed.'
        $cfg = Get-PSDKDefaultConfig
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Skip'
        $r.Message | Should -Match 'Storage module not installed'
        $r.Message | Should -Match 'CIM query failed'
    }

    It 'survives a config with a missing DiskHealth section' {
        $cfg = [pscustomobject]@{ Checks = [pscustomobject]@{} }
        { Test-PSDKDiskHealth -Config $cfg } | Should -Not -Throw
        $r = Test-PSDKDiskHealth -Config $cfg
        $r.Status | Should -Be 'Pass'
    }
}
