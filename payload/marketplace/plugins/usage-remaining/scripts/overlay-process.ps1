# A PID alone never proves ownership of a process.
function Write-UsageRuntimeLog {
    param([string]$DataDirectory, [string]$Message)
    Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
        -Value ('{0:o} {1}' -f [DateTimeOffset]::Now, $Message) -Encoding UTF8
}

function Get-VerifiedOverlayProcess {
    param([int]$ProcessId, [string]$DataDirectory)
    if ($ProcessId -le 0) { return $null }
    $details = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop
    if ($null -eq $details -or $details.Name -ne 'powershell.exe') { return $null }
    $fileMatch = [regex]::Match($details.CommandLine, '(?i)(?:^|\s)-File\s+"([^"]+)"')
    $dataMatch = [regex]::Match($details.CommandLine, '(?i)(?:^|\s)-DataDirectory\s+"([^"]+)"')
    if (-not $fileMatch.Success -or -not $dataMatch.Success) { return $null }
    $scriptPath = [IO.Path]::GetFullPath($fileMatch.Groups[1].Value)
    if ([IO.Path]::GetFileName($scriptPath) -ne 'usage-overlay.ps1' -or
        [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($scriptPath)) -ne 'scripts' -or
        [IO.Path]::GetFullPath($dataMatch.Groups[1].Value).TrimEnd('\') -ne
        [IO.Path]::GetFullPath($DataDirectory).TrimEnd('\')) { return $null }
    $pluginRoot = Split-Path (Split-Path $scriptPath -Parent) -Parent
    $manifestPath = Join-Path $pluginRoot '.codex-plugin\plugin.json'
    if (-not (Test-Path -LiteralPath $manifestPath)) { return $null }
    $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
    if ($manifest.name -ne 'usage-remaining') { return $null }
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $null }
    try {
        # Hold a handle and compare creation times to catch concurrent PID reuse.
        $null = $process.Handle
        if ([Math]::Abs(($process.StartTime - $details.CreationDate).TotalSeconds) -gt 0.01) {
            $process.Dispose()
            return $null
        }
        return $process
    }
    catch { $process.Dispose(); throw }
}

function Remove-UsagePidRecord {
    param([string]$Path, [string]$ExpectedContent)
    if ((Test-Path -LiteralPath $Path) -and
        (Get-Content -Raw -LiteralPath $Path).Trim() -eq $ExpectedContent) {
        Remove-Item -LiteralPath $Path -Force
    }
}
