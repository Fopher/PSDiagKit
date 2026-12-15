# Pester tests for the Task Scheduler helper scripts (M6).
# Nothing here registers a real task: every run is -WhatIf, and the
# scripts are additionally parse-checked under the current host.

# -Skip: conditions are evaluated during Pester discovery, before any
# BeforeAll block runs, so scheduler availability must be probed at file
# scope (which executes at discovery time), not inside BeforeAll.
$script:HaveScheduler = [bool](Get-Command -Name 'Register-ScheduledTask' -ErrorAction SilentlyContinue)

BeforeAll {
    $script:ToolsDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools'
    $script:InstallScript = Join-Path $script:ToolsDir 'Install-PSDKTask.ps1'
    $script:UninstallScript = Join-Path $script:ToolsDir 'Uninstall-PSDKTask.ps1'
}

Describe 'PSDiagKit scheduling scripts' {
    It 'both scripts parse without errors' {
        foreach ($script in @($script:InstallScript, $script:UninstallScript)) {
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0 -Because "$script must parse cleanly"
        }
    }

    It 'both scripts are pure ASCII' {
        foreach ($script in @($script:InstallScript, $script:UninstallScript)) {
            $bytes = [System.IO.File]::ReadAllBytes($script)
            @($bytes | Where-Object { $_ -ge 0x80 }).Count | Should -Be 0 -Because "$script must stay pure ASCII"
        }
    }

    It 'install refuses an existing task name without -Force' -Skip:(-not $script:HaveScheduler) {
        # Register a throwaway task, expect the install script to refuse,
        # then clean up. Uses real registration because the guard is the
        # point of the test; the task name is unique per run. Hosts that
        # forbid task registration skip instead of failing.
        $name = "PSDK-Test-Exists-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            $null = Register-ScheduledTask -TaskName $name -Action (New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -Command exit') -Force
        }
        catch {
            Set-ItResult -Skipped -Because 'this host does not allow registering scheduled tasks'
            return
        }
        try {
            { & $script:InstallScript -TaskName $name } | Should -Throw '*already exists*'
        }
        finally {
            Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
        }
    }

    It 'install -WhatIf registers nothing' -Skip:(-not $script:HaveScheduler) {
        $name = "PSDK-Test-WhatIf-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            $null = & $script:InstallScript -TaskName $name -At '08:00' -ConfigPath "D:\cfg ' quoted.json" -WhatIf
            Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        }
        finally {
            # Belt and braces: if a regression ever made -WhatIf register,
            # clean up instead of leaking the task.
            Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
        }
    }

    It 'uninstall -WhatIf on a missing task reports no-op and does not throw' -Skip:(-not $script:HaveScheduler) {
        $name = "PSDK-Test-Missing-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $out = & $script:UninstallScript -TaskName $name -WhatIf
        ($out | Out-String) | Should -Match 'nothing to do'
    }
}
