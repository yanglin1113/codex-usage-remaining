[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$marketplaceName = 'usage-remaining-package'
$pluginSelector = "usage-remaining@$marketplaceName"
$taskName = 'CodexUsageRemainingOverlay'
$installRoot = [IO.Path]::GetFullPath(
    (Join-Path $env:LOCALAPPDATA 'UsageRemainingPlugin')
)
$localAppDataRoot = [IO.Path]::GetFullPath($env:LOCALAPPDATA).TrimEnd('\') + '\'

if (-not $installRoot.StartsWith(
    $localAppDataRoot,
    [StringComparison]::OrdinalIgnoreCase
)) {
    throw 'Refusing to remove a path outside LOCALAPPDATA.'
}

$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($null -ne $task) {
    $taskArguments = [string]$task.Actions[0].Arguments
    $ownsTask = (
        $taskArguments.IndexOf(
            $marketplaceName,
            [StringComparison]::OrdinalIgnoreCase
        ) -ge 0 -or
        $taskArguments.IndexOf(
            $installRoot,
            [StringComparison]::OrdinalIgnoreCase
        ) -ge 0
    )
    if ($ownsTask) {
        if ($task.State -eq 'Running') {
            Stop-ScheduledTask -TaskName $taskName
        }
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    }
    else {
        Write-Warning 'The existing overlay task belongs to another installation and was retained.'
    }
}

$codexCommand = $null
foreach ($name in @('codex.cmd', 'codex.exe', 'codex')) {
    $command = Get-Command $name -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($null -ne $command) {
        $codexCommand = $command.Source
        break
    }
}

if ($null -ne $codexCommand) {
    & $codexCommand plugin remove $pluginSelector 2>$null
    & $codexCommand plugin marketplace remove $marketplaceName 2>$null
}

if (Test-Path -LiteralPath $installRoot) {
    Remove-Item -LiteralPath $installRoot -Recurse -Force
}

Write-Host ''
Write-Host 'Usage Remaining was uninstalled.' -ForegroundColor Green
Write-Host 'Diagnostic data under .codex\plugins\data was retained.'
