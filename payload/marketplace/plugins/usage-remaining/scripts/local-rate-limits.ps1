function Get-UsageAccountKey {
    param([string]$AccountId)
    if ([string]::IsNullOrWhiteSpace($AccountId)) { return $null }
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($AccountId))) }
    finally { $hash.Dispose() }
}

function Get-UsageLocalAccountKey {
    param([string]$CodexHomePath)
    $stamp = Get-UsageAuthStamp $CodexHomePath
    $key = '{0}|{1}' -f $CodexHomePath, $stamp
    if ($script:LocalAuthCacheKey -ceq $key) { return $script:LocalAuthAccountKey }
    if ($stamp -eq 'none') { return $null }
    try {
        # Select only the non-secret account_id metadata. Never use token fields.
        $metadata = Get-Content -Raw -LiteralPath (Join-Path $CodexHomePath 'auth.json') -Encoding UTF8 | ConvertFrom-Json
        $id = [string]$metadata.tokens.account_id
        if ([string]::IsNullOrWhiteSpace($id)) { $id = [string]$metadata.account_id }
        $accountKey = Get-UsageAccountKey $id
        if ((Get-UsageAuthStamp $CodexHomePath) -ne $stamp) { return $null }
        $script:LocalAuthCacheKey = $key
        $script:LocalAuthAccountKey = $accountKey
        return $accountKey
    }
    catch { return $null }
}

function Read-UsageLocalLimit {
    param([IO.FileInfo]$File, [string]$AccountKey)
    $stream = $null
    $reader = $null
    try {
        $stream = [IO.File]::Open($File.FullName, 'Open', 'Read', [IO.FileShare]::ReadWrite)
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8, $true, 4096, $true)
        $header = $reader.ReadLine() | ConvertFrom-Json
        if ($header.type -ne 'session_meta' -or $header.payload.account_scoped -ne $true -or
            (Get-UsageAccountKey ([string]$header.payload.creator_account_id)) -cne $AccountKey) { return $null }
        $reader.Dispose()
        $reader = $null
        $tailLength = [int][Math]::Min(2097152, $stream.Length)
        [void]$stream.Seek(-$tailLength, [IO.SeekOrigin]::End)
        if ($null -eq $script:LocalTailBuffer -or $script:LocalTailBuffer.Length -lt $tailLength) {
            $script:LocalTailBuffer = [byte[]]::new($tailLength)
        }
        $buffer = $script:LocalTailBuffer
        $count = 0
        while ($count -lt $tailLength) {
            $read = $stream.Read($buffer, $count, $tailLength - $count)
            if ($read -eq 0) { break }
            $count += $read
        }
        $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $count)
        $lineEnd = $text.Length
        while ($lineEnd -gt 0) {
            $lineBreak = $text.LastIndexOf([char]10, $lineEnd - 1)
            $lineStart = $lineBreak + 1
            $lineLength = $lineEnd - $lineStart
            $lineEnd = if ($lineBreak -lt 0) { 0 } else { $lineBreak }
            if ($text.IndexOf('"rate_limits"', $lineStart, $lineLength, [StringComparison]::Ordinal) -lt 0 -or
                $text.IndexOf('"token_count"', $lineStart, $lineLength, [StringComparison]::Ordinal) -lt 0) { continue }
            $line = $text.Substring($lineStart, $lineLength)
            try {
                $event = $line | ConvertFrom-Json
                $r = $event.payload.rate_limits
                if ($null -eq $r.primary -or $null -eq $r.primary.used_percent -or
                    ($r.limit_id -and $r.limit_id -ne 'codex')) { continue }
                return [pscustomobject]@{
                    PrimaryUsed = [double]$r.primary.used_percent
                    PrimaryMinutes = [int]$r.primary.window_minutes
                    PrimaryResetsAt = [long]$r.primary.resets_at
                    SecondaryUsed = if ($null -ne $r.secondary) { [double]$r.secondary.used_percent } else { $null }
                    SecondaryMinutes = if ($null -ne $r.secondary) { [int]$r.secondary.window_minutes } else { $null }
                    SecondaryResetsAt = if ($null -ne $r.secondary) { [long]$r.secondary.resets_at } else { $null }
                    PlanType = [string]$r.plan_type
                    Timestamp = [DateTimeOffset]::Parse([string]$event.timestamp)
                    Source = 'local-session'
                    TranscriptPath = $File.FullName
                    IsLocalFallback = $true
                }
            } catch { continue }
        }
    }
    catch { return $null }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
    }
    return $null
}

function Get-UsageLocalRateLimit {
    param([string]$CodexHomePath)
    $stamp = Get-UsageAuthStamp $CodexHomePath
    $accountKey = Get-UsageLocalAccountKey $CodexHomePath
    if ([string]::IsNullOrWhiteSpace($accountKey)) { return $null }
    $sessions = Join-Path $CodexHomePath 'sessions'
    if (-not (Test-Path -LiteralPath $sessions)) { return $null }
    if ($null -eq $script:LocalQuotaCache) { $script:LocalQuotaCache = @{} }
    $files = @(Get-ChildItem -LiteralPath $sessions -Filter '*.jsonl' -Recurse -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc -Descending)
    $seen = @{}
    $latest = $null
    foreach ($file in $files) {
        $seen[$file.FullName] = $true
        $signature = '{0}|{1}|{2}' -f $accountKey, $file.Length, $file.LastWriteTimeUtc.Ticks
        $cached = $script:LocalQuotaCache[$file.FullName]
        if ($null -eq $cached -or $cached.Signature -cne $signature) {
            $cached = @{ Signature = $signature; Limit = (Read-UsageLocalLimit $file $accountKey) }
            $script:LocalQuotaCache[$file.FullName] = $cached
        }
        if ($null -ne $cached.Limit -and ($null -eq $latest -or $cached.Limit.Timestamp -gt $latest.Timestamp)) {
            $latest = $cached.Limit
        }
        # Inspect the recent batch first. Only expand to older files when this
        # workspace has no eligible recent record; stop at the first older match.
        if ($seen.Count -ge 24 -and $null -ne $latest) { break }
    }
    foreach ($path in @($script:LocalQuotaCache.Keys)) {
        if (-not $seen.ContainsKey($path)) { $script:LocalQuotaCache.Remove($path) }
    }
    if ((Get-UsageAuthStamp $CodexHomePath) -ne $stamp) { return $null }
    return $latest
}
