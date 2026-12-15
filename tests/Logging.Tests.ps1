# Pester tests for PSDiagKit logging (JSON-lines daily log + retention).
# Compatible with Pester 5.x and 6.x syntax.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force
}

Describe 'Write-PSDKLog' {
    It 'writes one JSON line per result to the daily file' {
        $dir = Join-Path $TestDrive 'logs'
        $results = @(
            (New-PSDKCheckResult -Name 'A' -Status 'Pass' -Message 'fine'),
            (New-PSDKCheckResult -Name 'B' -Status 'Fail' -Message 'broken' -Details @{ Disk = 'C:' })
        )
        $file = Write-PSDKLog -Results $results -LogDirectory $dir
        Test-Path -LiteralPath $file | Should -BeTrue
        $expected = 'psdk-{0}.jsonl' -f [datetime]::UtcNow.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture)
        Split-Path -Leaf $file | Should -Be $expected

        $lines = @(Get-Content -LiteralPath $file)
        $lines.Count | Should -Be 2
        $parsed = $lines | ForEach-Object { $_ | ConvertFrom-Json }
        $parsed[0].Name | Should -Be 'A'
        $parsed[0].Status | Should -Be 'Pass'
        $parsed[1].Name | Should -Be 'B'
        $parsed[1].Details.Disk | Should -Be 'C:'
    }

    It 'appends across calls without corrupting prior lines' {
        $dir = Join-Path $TestDrive 'appendlogs'
        Write-PSDKLog -Results @(New-PSDKCheckResult -Name 'A' -Status 'Pass') -LogDirectory $dir | Out-Null
        Write-PSDKLog -Results @(New-PSDKCheckResult -Name 'B' -Status 'Warn') -LogDirectory $dir | Out-Null
        $file = Join-Path $dir ('psdk-{0}.jsonl' -f [datetime]::UtcNow.ToString('yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture))
        $lines = @(Get-Content -LiteralPath $file)
        $lines.Count | Should -Be 2
        ($lines | ForEach-Object { $_ | ConvertFrom-Json }).Name | Should -Be @('A', 'B')
    }

    It 'writes UTF-8 without BOM' {
        $dir = Join-Path $TestDrive 'bomlogs'
        $file = Write-PSDKLog -Results @(New-PSDKCheckResult -Name 'A' -Status 'Pass') -LogDirectory $dir
        $bytes = [System.IO.File]::ReadAllBytes($file)
        if ($bytes.Count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            throw 'log file starts with a UTF-8 BOM'
        }
    }

    It 'returns null and writes nothing for empty results' {
        $dir = Join-Path $TestDrive 'emptylogs'
        $file = Write-PSDKLog -Results @() -LogDirectory $dir
        $file | Should -BeNullOrEmpty
        Test-Path -LiteralPath $dir | Should -BeFalse
    }

    It 'uses the configured log directory when no override is given' {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $TestDrive
        try {
            $cfg = Get-PSDKDefaultConfig
            $file = Write-PSDKLog -Results @(New-PSDKCheckResult -Name 'A' -Status 'Pass') -Config $cfg
            $file | Should -Match ([regex]::Escape((Join-Path $TestDrive 'PSDiagKit\logs')))
        }
        finally {
            $env:LOCALAPPDATA = $script:SavedLocalAppData
        }
    }
}

Describe 'Update-PSDKLogRetention' {
    It 'deletes log files older than the retention window' {
        $dir = Join-Path $TestDrive 'retention'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null

        $old = Join-Path $dir 'psdk-20200101.jsonl'
        $recent = Join-Path $dir ('psdk-{0:yyyyMMdd}.jsonl' -f [datetime]::UtcNow)
        Set-Content -LiteralPath $old -Value '{}' -Encoding ASCII
        Set-Content -LiteralPath $recent -Value '{}' -Encoding ASCII
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-45)

        $removed = Update-PSDKLogRetention -LogDirectory $dir -RetentionDays 30
        $removed | Should -Be 1
        Test-Path -LiteralPath $old | Should -BeFalse
        Test-Path -LiteralPath $recent | Should -BeTrue
    }

    It 'reads retention days from config when parameter is not given' {
        $dir = Join-Path $TestDrive 'cfgretention'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $old = Join-Path $dir 'psdk-20200101.jsonl'
        Set-Content -LiteralPath $old -Value '{}' -Encoding ASCII
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-10)

        $cfg = Get-PSDKDefaultConfig
        $cfg.Logs.RetentionDays = 7
        $removed = Update-PSDKLogRetention -Config $cfg -LogDirectory $dir
        $removed | Should -Be 1
    }

    It 'does nothing when retention is disabled (0 or less)' {
        $dir = Join-Path $TestDrive 'noreten'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $old = Join-Path $dir 'psdk-20200101.jsonl'
        Set-Content -LiteralPath $old -Value '{}' -Encoding ASCII
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-999)

        $removed = Update-PSDKLogRetention -LogDirectory $dir -RetentionDays 0
        $removed | Should -Be 0
        Test-Path -LiteralPath $old | Should -BeTrue
    }

    It 'ignores files that do not match the PSDiagKit log pattern' {
        $dir = Join-Path $TestDrive 'pattern'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $other = Join-Path $dir 'some-other-app.log'
        $longExt = Join-Path $dir 'psdk-decoy.jsonlX'
        Set-Content -LiteralPath $other -Value 'x' -Encoding ASCII
        Set-Content -LiteralPath $longExt -Value 'x' -Encoding ASCII
        (Get-Item -LiteralPath $other).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-999)
        (Get-Item -LiteralPath $longExt).LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-999)

        $removed = Update-PSDKLogRetention -LogDirectory $dir -RetentionDays 1
        $removed | Should -Be 0
        Test-Path -LiteralPath $other | Should -BeTrue
        Test-Path -LiteralPath $longExt | Should -BeTrue
    }

    It 'returns 0 for a missing directory' {
        $removed = Update-PSDKLogRetention -LogDirectory (Join-Path $TestDrive 'nope') -RetentionDays 30
        $removed | Should -Be 0
    }
}