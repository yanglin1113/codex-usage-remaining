function Find-UsageCodexExecutable {
    if (-not [string]::IsNullOrWhiteSpace($script:UsageCodexPath) -and
        [IO.File]::Exists($script:UsageCodexPath)) {
        return $script:UsageCodexPath
    }
    $native = Get-Command codex.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $native) {
        $script:UsageCodexPath = $native.Source
        return $script:UsageCodexPath
    }
    $wrapper = Get-Command codex.cmd -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $wrapper) {
        $package = Join-Path (Split-Path $wrapper.Source -Parent) 'node_modules\@openai'
        if (Test-Path -LiteralPath $package) {
            $binary = Get-ChildItem -LiteralPath $package -Filter 'codex.exe' -File -Recurse `
                -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -ne $binary) {
                $script:UsageCodexPath = $binary.FullName
                return $script:UsageCodexPath
            }
        }
    }
    foreach ($app in @(Get-AppxPackage -Name '*Codex*' -ErrorAction SilentlyContinue)) {
        $binary = Get-ChildItem -LiteralPath $app.InstallLocation -Filter 'codex.exe' -File -Recurse `
            -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $binary) {
            $script:UsageCodexPath = $binary.FullName
            return $script:UsageCodexPath
        }
    }
    throw 'Codex executable not found for account quota lookup.'
}

function Get-UsageAuthStamp {
    param([string]$CodexHomePath)
    # Metadata only. Authentication is handled by Codex; never read token contents.
    $file = Get-Item -LiteralPath (Join-Path $CodexHomePath 'auth.json') -ErrorAction SilentlyContinue
    if ($null -eq $file) { return 'none' }
    return '{0}:{1}' -f $file.LastWriteTimeUtc.Ticks, $file.Length
}

function Read-UsageRpcResponse {
    param($Process, [int]$Id, [Diagnostics.Stopwatch]$Clock, [int]$TimeoutMs = 15000)
    while ($Clock.Elapsed.TotalMilliseconds -lt $TimeoutMs) {
        $read = $Process.StandardOutput.ReadLineAsync()
        $milliseconds = [Math]::Max(1, [int]($TimeoutMs - $Clock.Elapsed.TotalMilliseconds))
        if (-not $read.Wait($milliseconds)) { throw 'Account quota lookup timed out.' }
        $line = $read.Result
        if ($null -eq $line) { throw 'Codex closed the account quota connection.' }
        $message = $line | ConvertFrom-Json -ErrorAction Stop
        if ($null -ne $message.id -and $message.id -eq $Id -and $null -eq $message.method) {
            if ($null -ne $message.error) {
                $detail = [string]$message.error.message
                $detail = $detail -replace '(?i)Bearer\s+\S+', 'Bearer [redacted]'
                $detail = $detail -replace '[A-Za-z0-9_\-]{48,}', '[redacted]'
                if ($detail.Length -gt 400) { $detail = $detail.Substring(0, 400) }
                throw ('Account quota request failed (code {0}): {1}' -f $message.error.code, $detail)
            }
            return $message.result
        }
        if ($null -ne $message.id -and $null -ne $message.method) {
            # No external-token refresh or login is performed by this reader.
            $Process.StandardInput.WriteLine((@{id=$message.id; error=@{code=-32601; message='Unsupported request'}} | ConvertTo-Json -Compress))
        }
    }
    throw 'Account quota lookup timed out.'
}

function Convert-UsageAccountLimit {
    param($Response)
    $limit = $Response.rateLimits
    if ($null -ne $Response.rateLimitsByLimitId.codex) { $limit = $Response.rateLimitsByLimitId.codex }
    if ($null -eq $limit.primary -or $null -eq $limit.primary.usedPercent) {
        throw 'Current account returned no usable Codex quota.'
    }
    return [pscustomobject]@{
        PrimaryUsed = [double]$limit.primary.usedPercent
        PrimaryMinutes = [int]$limit.primary.windowDurationMins
        PrimaryResetsAt = [long]$limit.primary.resetsAt
        SecondaryUsed = if ($null -ne $limit.secondary) { [double]$limit.secondary.usedPercent } else { $null }
        SecondaryMinutes = if ($null -ne $limit.secondary) { [int]$limit.secondary.windowDurationMins } else { $null }
        SecondaryResetsAt = if ($null -ne $limit.secondary) { [long]$limit.secondary.resetsAt } else { $null }
        PlanType = [string]$limit.planType
        Timestamp = [DateTimeOffset]::UtcNow
        Source = 'account/rateLimits/read'
    }
}

function Get-CurrentAccountRateLimit {
    param([string]$CodexHomePath)
    $authStamp = Get-UsageAuthStamp $CodexHomePath
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Find-UsageCodexExecutable
    $start.Arguments = 'app-server --stdio'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.EnvironmentVariables['CODEX_HOME'] = $CodexHomePath
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        [void]$process.Start()
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $process.StandardInput.AutoFlush = $true
        $process.StandardInput.WriteLine('{"id":0,"method":"initialize","params":{"clientInfo":{"name":"usage_remaining","version":"0.1.0"}}}')
        $null = Read-UsageRpcResponse $process 0 $clock
        $process.StandardInput.WriteLine('{"method":"initialized","params":{}}')
        $process.StandardInput.WriteLine('{"id":1,"method":"account/rateLimits/read","params":{}}')
        $response = Read-UsageRpcResponse $process 1 $clock
        if ((Get-UsageAuthStamp $CodexHomePath) -ne $authStamp) {
            throw 'Account changed during quota lookup; retry on next refresh.'
        }
        return Convert-UsageAccountLimit $response
    }
    finally {
        if ($null -ne $process -and $null -ne $process.StartInfo) {
            try {
                $process.StandardInput.Close()
                if (-not $process.WaitForExit(1000)) { $process.Kill(); [void]$process.WaitForExit(1000) }
            } catch { try { $process.Kill() } catch {} }
            $process.Dispose()
        }
    }
}
