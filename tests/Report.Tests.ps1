# Pester tests for PSDiagKit report renderers and export.
# Compatible with Pester 5.x and 6.x syntax.

BeforeAll {
    $script:ModulePath = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:ModulePath 'PSDiagKit.psd1') -Force

    $script:Results = @(
        (New-PSDKCheckResult -Name 'Uptime' -Status 'Pass' -Message 'up 3 days' -DurationMs 12),
        (New-PSDKCheckResult -Name 'EventLog' -Status 'Fail' -Message '2 errors found' -DurationMs 45 -Details @{ System = 2 }),
        (New-PSDKCheckResult -Name 'Services' -Status 'Warn' -Message 'slow start' -DurationMs 8),
        (New-PSDKCheckResult -Name 'DiskHealth' -Status 'Skip' -Message 'counters unavailable' -DurationMs 1)
    )
}

Describe 'ConvertTo-PSDKMarkdown' {
    It 'renders a table row for every check' {
        $md = ConvertTo-PSDKMarkdown -Results $script:Results
        foreach ($name in @('Uptime', 'EventLog', 'Services', 'DiskHealth')) {
            $md | Should -Match ([regex]::Escape("| $name |"))
        }
    }

    It 'counts statuses correctly in the summary' {
        $md = ConvertTo-PSDKMarkdown -Results $script:Results
        $md | Should -Match '\| Pass \| 1 \|'
        $md | Should -Match '\| Warn \| 1 \|'
        $md | Should -Match '\| Fail \| 1 \|'
        $md | Should -Match '\| Skip \| 1 \|'
    }

    It 'escapes pipes and flattens newlines in messages' {
        $risky = New-PSDKCheckResult -Name 'X' -Status 'Fail' -Message "a|b`nc <d> & `"e`""
        $md = ConvertTo-PSDKMarkdown -Results @($risky)
        $md | Should -Match 'a\\\|b'
        $md | Should -Not -Match 'a\|b c'
        $lines = @($md -split "`n" | Where-Object { $_ -like '| X |*' })
        $lines.Count | Should -Be 1
    }

    It 'HTML-encodes markup in messages' {
        $risky = New-PSDKCheckResult -Name 'X' -Status 'Fail' -Message '<script>alert(1)</script>'
        $md = ConvertTo-PSDKMarkdown -Results @($risky)
        $md | Should -Not -Match '<script>'
        $md | Should -Match '&lt;script&gt;'
    }

    It 'includes details JSON only for non-Pass checks that have details' {
        $md = ConvertTo-PSDKMarkdown -Results $script:Results
        $md | Should -Match '### Details: EventLog'
        $md | Should -Not -Match '### Details: Uptime'
        $md | Should -Not -Match '### Details: Services'
        $md | Should -Not -Match '### Details: DiskHealth'
    }

    It 'escapes pipes in unknown statuses and counts them under Other' {
        $rogue = [pscustomobject]@{ Name = 'X'; Status = 'a|b'; Message = 'm'; DurationMs = 0 }
        $md = ConvertTo-PSDKMarkdown -Results @($rogue)
        $md | Should -Match 'a\\\|b'
        $md | Should -Match '\| Other \| 1 \|'
    }
}

Describe 'ConvertTo-PSDKHtml' {
    It 'produces a self-contained document' {
        $html = ConvertTo-PSDKHtml -Results $script:Results
        $html | Should -Match '^<!DOCTYPE html>'
        $html | Should -Match '<style>'
        $html | Should -Not -Match '<link '
        $html | Should -Not -Match '<script'
        $html | Should -Not -Match 'src="http'
    }

    It 'color-codes every status' {
        $html = ConvertTo-PSDKHtml -Results $script:Results
        foreach ($status in @('Pass', 'Warn', 'Fail', 'Skip')) {
            $html | Should -Match "badge $status"
        }
    }

    It 'HTML-encodes injected markup in names and messages' {
        $risky = New-PSDKCheckResult -Name '<img src=x onerror=alert(1)>' -Status 'Fail' -Message '<script>bad()</script>'
        $html = ConvertTo-PSDKHtml -Results @($risky)
        $html | Should -Not -Match '<script>'
        $html | Should -Not -Match '<img '
        $html | Should -Match '&lt;img src=x'
        $html | Should -Match '&lt;script&gt;'
    }

    It 'renders details for non-Pass checks only' {
        $html = ConvertTo-PSDKHtml -Results $script:Results
        $html | Should -Match '<pre>'
        ([regex]::Matches($html, '<pre>')).Count | Should -Be 1
    }

    It 'renders details JSON as a single compressed line' {
        $html = ConvertTo-PSDKHtml -Results $script:Results
        $pre = [regex]::Match($html, '(?s)<pre>(.*?)</pre>').Groups[1].Value
        # Format-PSDKText collapses newlines to spaces, so a newline-only
        # assertion would pass even for pretty-printed JSON. Compressed
        # output has no whitespace at all, which makes this discriminating.
        $pre | Should -Be '{&quot;System&quot;:2}'
    }

    It 'encodes unknown statuses and never uses them as CSS classes' {
        $rogue = [pscustomobject]@{
            Name = 'X'; Status = '"><img src=x onerror=alert(1)>'; Message = 'm'; DurationMs = 0
        }
        $html = ConvertTo-PSDKHtml -Results @($rogue)
        $html | Should -Not -Match '<img '
        $html | Should -Match '&lt;img src=x'
        $html | Should -Match 'class="badge"'
    }
}

Describe 'Export-PSDKReport' {
    It 'writes an HTML file with a timestamped default name' {
        $dir = Join-Path $TestDrive 'reports'
        $written = Export-PSDKReport -Results $script:Results -Config (Get-PSDKDefaultConfig) -Format Html -Path (Join-Path $dir 'run.html')
        @($written).Count | Should -Be 1
        Test-Path -LiteralPath $written[0] | Should -BeTrue
        (Get-Content -LiteralPath $written[0] -Raw) | Should -Match '<!DOCTYPE html>'
    }

    It 'writes both formats side by side for Format Both' {
        $dir = Join-Path $TestDrive 'both'
        $written = Export-PSDKReport -Results $script:Results -Format Both -Path (Join-Path $dir 'run.html')
        @($written).Count | Should -Be 2
        $htmlFile = $written | Where-Object { $_ -like '*.html' }
        $mdFile = $written | Where-Object { $_ -like '*-markdown.md' }
        Test-Path -LiteralPath $htmlFile | Should -BeTrue
        Test-Path -LiteralPath $mdFile | Should -BeTrue
    }

    It 'uses the configured reports directory by default' {
        $script:SavedLocalAppData = $env:LOCALAPPDATA
        $env:LOCALAPPDATA = $TestDrive
        try {
            $written = Export-PSDKReport -Results $script:Results -Config (Get-PSDKDefaultConfig) -Format Html
            $written[0] | Should -Match ([regex]::Escape((Join-Path $TestDrive 'PSDiagKit\reports')))
            Test-Path -LiteralPath $written[0] | Should -BeTrue
        }
        finally {
            $env:LOCALAPPDATA = $script:SavedLocalAppData
        }
    }

    It 'writes UTF-8 without BOM' {
        $dir = Join-Path $TestDrive 'bomreport'
        $written = Export-PSDKReport -Results $script:Results -Format Markdown -Path (Join-Path $dir 'r.md')
        $bytes = [System.IO.File]::ReadAllBytes($written[0])
        if ($bytes.Count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            throw 'report file starts with a UTF-8 BOM'
        }
    }

    It 'handles empty results without throwing' {
        { Export-PSDKReport -Results @() -Format Html -Path (Join-Path $TestDrive 'empty\run.html') } | Should -Not -Throw
    }

    It 'resolves a bare -Path filename against the current directory' {
        Push-Location $TestDrive
        try {
            $written = Export-PSDKReport -Results $script:Results -Format Html -Path 'bare.html'
            @($written).Count | Should -Be 1
            Test-Path -LiteralPath (Join-Path $TestDrive 'bare.html') | Should -BeTrue
        }
        finally {
            Pop-Location
        }
    }
}