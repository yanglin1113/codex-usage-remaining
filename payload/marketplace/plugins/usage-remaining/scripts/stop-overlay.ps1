[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'overlay-process.ps1')

$dataDirectory = if (-not [string]::IsNullOrWhiteSpace($env:PLUGIN_DATA)) {
    $env:PLUGIN_DATA
}
else {
    Join-Path $env:LOCALAPPDATA 'CodexUsageRemaining'
}

$pidPath = Join-Path $dataDirectory 'overlay.pid'
if (-not (Test-Path -LiteralPath $pidPath)) {
    return
}

$startMutex = [Threading.Mutex]::new($false, 'Local\CodexUsageRemainingOverlayStarter')
$hasLock = $false
try {
    try { $hasLock = $startMutex.WaitOne([TimeSpan]::FromSeconds(40)) }
    catch [Threading.AbandonedMutexException] { $hasLock = $true }
    if (-not $hasLock) { throw 'Timed out waiting to stop the overlay.' }
    if (-not (Test-Path -LiteralPath $pidPath)) { return }
    $record = (Get-Content -Raw -LiteralPath $pidPath).Trim()
    $overlayPid = 0
    $process = $null
    if ([int]::TryParse($record, [ref]$overlayPid)) {
        $process = Get-VerifiedOverlayProcess -ProcessId $overlayPid -DataDirectory $dataDirectory
    }
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $process.Kill()
                if (-not $process.WaitForExit(5000)) { throw 'Overlay did not exit.' }
            }
            Write-UsageRuntimeLog $dataDirectory "Stopped verified overlay PID $overlayPid."
        }
        finally { $process.Dispose() }
    }
    else {
        Write-UsageRuntimeLog $dataDirectory "Cleared stale PID record '$record'; unrelated processes left running."
    }
    Remove-UsagePidRecord -Path $pidPath -ExpectedContent $record
}
finally {
    if ($hasLock) { [void]$startMutex.ReleaseMutex() }
    $startMutex.Dispose()
}

