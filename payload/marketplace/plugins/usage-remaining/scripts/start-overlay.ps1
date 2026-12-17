[CmdletBinding()]
param(
    [switch]$Manual,
    [int]$WaitForProcessId = 0,
    [string]$DataDirectory
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'overlay-process.ps1')

function Get-OverlayDataDirectory {
    if (-not [string]::IsNullOrWhiteSpace($DataDirectory)) {
        return $DataDirectory
    }

    if (-not [string]::IsNullOrWhiteSpace($env:PLUGIN_DATA)) {
        return $env:PLUGIN_DATA
    }

    return Join-Path $env:LOCALAPPDATA 'CodexUsageRemaining'
}

Add-Type @'
using System;
using System.Runtime.InteropServices;

public static class UsageRemainingStartNative
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
}
'@

function Test-OverlayWindow {
    param([int]$ProcessId)

    $script:OverlayWindowFound = $false
    $script:OverlayWindowProcessId = $ProcessId
    $callback = [UsageRemainingStartNative+EnumWindowsProc] {
        param([IntPtr]$windowHandle, [IntPtr]$state)

        $windowProcessId = [uint32]0
        [void][UsageRemainingStartNative]::GetWindowThreadProcessId(
            $windowHandle,
            [ref]$windowProcessId
        )
        if (
            $windowProcessId -eq $script:OverlayWindowProcessId -and
            [UsageRemainingStartNative]::IsWindowVisible($windowHandle)
        ) {
            $script:OverlayWindowFound = $true
            return $false
        }
        return $true
    }

    [void][UsageRemainingStartNative]::EnumWindows($callback, [IntPtr]::Zero)
    return $script:OverlayWindowFound
}

function Remove-PidFileIfMatching {
    param(
        [string]$Path,
        [int]$ExpectedProcessId
    )

    if (-not (Test-Path -LiteralPath $Path)) { return }
    $currentProcessId = 0
    if (
        [int]::TryParse(
            (Get-Content -Raw -LiteralPath $Path).Trim(),
            [ref]$currentProcessId
        ) -and
        $currentProcessId -ne $ExpectedProcessId
    ) {
        return
    }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

$dataDirectory = Get-OverlayDataDirectory
New-Item -ItemType Directory -Path $dataDirectory -Force | Out-Null

if ($WaitForProcessId -gt 0) {
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        if ($null -eq (Get-Process -Id $WaitForProcessId -ErrorAction SilentlyContinue)) {
            break
        }
        Start-Sleep -Milliseconds 250
    }
}

if (-not $Manual) {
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
                    Set-Content -LiteralPath (Join-Path $dataDirectory 'active-session.json') -Encoding UTF8
            }
        }
    }
    catch {
        # A missing or evolving hook payload must not prevent the overlay from starting.
    }
}

$startMutex = [Threading.Mutex]::new($false, 'Local\CodexUsageRemainingOverlayStarter')
$hasStartLock = $false
try {
    try {
        $hasStartLock = $startMutex.WaitOne([TimeSpan]::FromSeconds(10))
    }
    catch [Threading.AbandonedMutexException] {
        $hasStartLock = $true
    }
    if (-not $hasStartLock) { throw 'Timed out waiting for the overlay startup lock.' }

    $pidPath = Join-Path $dataDirectory 'overlay.pid'
    if (Test-Path -LiteralPath $pidPath) {
        $existingPid = 0
        if (
            [int]::TryParse(
                (Get-Content -Raw -LiteralPath $pidPath).Trim(),
                [ref]$existingPid
            )
        ) {
            $existingProcess = Get-VerifiedOverlayProcess -ProcessId $existingPid `
                -DataDirectory $dataDirectory
            if ($null -ne $existingProcess) {
                try {
                    if (Test-OverlayWindow -ProcessId $existingPid) { exit 0 }
                    while (((Get-Date) - $existingProcess.StartTime).TotalSeconds -lt 30) {
                        if ($existingProcess.HasExited) { break }
                        if (Test-OverlayWindow -ProcessId $existingPid) { exit 0 }
                        Start-Sleep -Milliseconds 250
                    }
                    if (-not $existingProcess.HasExited) {
                        Write-UsageRuntimeLog $dataDirectory "Replacing overlay PID $existingPid without a visible window."
                        $existingProcess.Kill()
                        if (-not $existingProcess.WaitForExit(5000)) { throw 'Old overlay did not exit.' }
                    }
                }
                finally { $existingProcess.Dispose() }
            }
            else {
                Write-UsageRuntimeLog $dataDirectory "Discarding stale PID $existingPid; no matching overlay process."
            }
            Remove-PidFileIfMatching -Path $pidPath -ExpectedProcessId $existingPid
        }
        else {
            Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
        }
    }

    $overlayScript = Join-Path $PSScriptRoot 'usage-overlay.ps1'
    $arguments = @(
        '-NoProfile', '-NonInteractive', '-Sta', '-WindowStyle', 'Hidden',
        '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $overlayScript),
        '-DataDirectory', ('"{0}"' -f $dataDirectory)
    )

    $errorPath = Join-Path $dataDirectory ('startup-{0}.stderr.log' -f [DateTime]::UtcNow.ToString('yyyyMMddHHmmssfff'))
    $process = Start-Process `
        -FilePath 'powershell.exe' `
        -ArgumentList $arguments `
        -WindowStyle Hidden `
        -RedirectStandardError $errorPath `
        -PassThru

    $null = $process.Handle
    $process.Id | Set-Content -LiteralPath $pidPath -Encoding ASCII
    Write-UsageRuntimeLog $dataDirectory "Launched overlay PID $($process.Id); diagnostics: $errorPath"
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(30)
    try {
        while ([DateTimeOffset]::UtcNow -lt $deadline) {
            if ($process.HasExited) {
                $process.WaitForExit()
                throw "Overlay PID $($process.Id) exited during startup with code $($process.ExitCode). See $errorPath"
            }
            if (Test-OverlayWindow -ProcessId $process.Id) {
                Write-UsageRuntimeLog $dataDirectory "Overlay PID $($process.Id) has a visible window."
                return
            }
            Start-Sleep -Milliseconds 250
        }
        throw "Overlay PID $($process.Id) did not show a window within 30 seconds. See $errorPath"
    }
    catch {
        if (-not $process.HasExited) {
            $process.Kill()
            [void]$process.WaitForExit(5000)
        }
        Remove-PidFileIfMatching -Path $pidPath -ExpectedProcessId $process.Id
        throw
    }
    finally { $process.Dispose() }
}
catch {
    Write-UsageRuntimeLog $dataDirectory ('Startup failed: {0}' -f $_.Exception.Message)
    Write-Error -ErrorRecord $_ -ErrorAction Continue
    exit 1
}
finally {
    if ($hasStartLock) {
        try { $startMutex.ReleaseMutex() } catch {}
    }
    $startMutex.Dispose()
}

