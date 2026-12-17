[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$dataDirectory = if (-not [string]::IsNullOrWhiteSpace($env:PLUGIN_DATA)) {
    $env:PLUGIN_DATA
}
else {
    Join-Path $env:LOCALAPPDATA 'CodexUsageRemaining'
}
New-Item -ItemType Directory -Path $dataDirectory -Force | Out-Null

try {
    $rawHookInput = [Console]::In.ReadToEnd()
    if (-not [string]::IsNullOrWhiteSpace($rawHookInput)) {
        $hookInput = $rawHookInput | ConvertFrom-Json
        if (-not [string]::IsNullOrWhiteSpace($hookInput.transcript_path)) {
            @{
                transcriptPath = [string]$hookInput.transcript_path
                sessionId      = [string]$hookInput.session_id
                updatedAt      = [DateTimeOffset]::UtcNow.ToString('o')
            } |
                ConvertTo-Json |
                Set-Content -LiteralPath (
                    Join-Path $dataDirectory 'active-session.json'
                ) -Encoding UTF8
        }
    }
}
catch {
    # Hook payload changes must not prevent startup.
}

$taskName = 'CodexUsageRemainingOverlay'
$overlayScript = Join-Path $PSScriptRoot 'start-overlay.ps1'
$overlayLauncher = Join-Path $PSScriptRoot 'usage-overlay.vbs'
$arguments = (
    '//B //Nologo "{0}" "{1}" "{2}"'
) -f $overlayLauncher, $overlayScript, $dataDirectory

try {
    $action = New-ScheduledTaskAction `
        -Execute 'wscript.exe' -Argument $arguments
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal `
        -UserId $currentUser `
        -LogonType Interactive -RunLevel Limited
    $logonTrigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $dailyCheckTime = [DateTime]::Today.AddHours(4)
    $dailyCheckTrigger = New-ScheduledTaskTrigger -Daily -At $dailyCheckTime
    $triggers = @($logonTrigger, $dailyCheckTrigger)
    $settings = New-ScheduledTaskSettingsSet `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit ([TimeSpan]::FromMinutes(5)) `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -Hidden

    $existingTask = Get-ScheduledTask -TaskName $taskName `
        -ErrorAction SilentlyContinue
    $hasLogonTrigger = $null -ne $existingTask -and @(
        $existingTask.Triggers | Where-Object {
            $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger'
        }
    ).Count -gt 0
    $hasDailyCheckTrigger = $null -ne $existingTask -and @(
        $existingTask.Triggers | Where-Object {
            $_.CimClass.CimClassName -eq 'MSFT_TaskDailyTrigger' -and
            ([DateTime]$_.StartBoundary).TimeOfDay -eq [TimeSpan]::FromHours(4)
        }
    ).Count -gt 0
    $requiresRegistration = (
        $null -eq $existingTask -or
        $existingTask.Actions[0].Execute -ne 'wscript.exe' -or
        $existingTask.Actions[0].Arguments -ne $arguments -or
        -not $hasLogonTrigger -or
        -not $hasDailyCheckTrigger
    )

    if ($requiresRegistration) {
        if ($null -ne $existingTask -and $existingTask.State -eq 'Running') {
            $previousPluginData = $env:PLUGIN_DATA
            try {
                $env:PLUGIN_DATA = $dataDirectory
                & (Join-Path $PSScriptRoot 'stop-overlay.ps1')
            }
            finally {
                $env:PLUGIN_DATA = $previousPluginData
            }
            Stop-ScheduledTask -TaskName $taskName
            for ($attempt = 0; $attempt -lt 20; $attempt++) {
                Start-Sleep -Milliseconds 100
                $existingTask = Get-ScheduledTask -TaskName $taskName
                if ($existingTask.State -ne 'Running') { break }
            }
        }

        Register-ScheduledTask -TaskName $taskName `
            -Action $action -Principal $principal -Trigger $triggers `
            -Settings $settings `
            -Force | Out-Null
        $existingTask = Get-ScheduledTask -TaskName $taskName
    }

    if ($existingTask.State -ne 'Running') {
        Start-ScheduledTask -TaskName $taskName
    }
}
catch {
    # Keep a direct-launch fallback for systems where Task Scheduler is disabled.
    $env:PLUGIN_DATA = $dataDirectory
    & (Join-Path $PSScriptRoot 'start-overlay.ps1') -Manual
}
