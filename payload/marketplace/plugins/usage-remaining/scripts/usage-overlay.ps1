[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$DataDirectory,
    [switch]$Probe
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'account-rate-limits.ps1')
. (Join-Path $PSScriptRoot 'local-rate-limits.ps1')

Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName WindowsBase

Add-Type @'
using System;
using System.Runtime.InteropServices;

public static class UsageRemainingNative
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc callback, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    public static extern int GetWindowLong(IntPtr hWnd, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")]
    public static extern int SetWindowLong(IntPtr hWnd, int index, int value);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int x,
        int y,
        int width,
        int height,
        uint flags
    );

    [DllImport("user32.dll")]
    public static extern uint GetDpiForWindow(IntPtr hWnd);

    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(
        IntPtr hWnd,
        int attribute,
        out int value,
        int valueSize
    );
}
'@

$script:CodexProcessIds = [System.Collections.Generic.HashSet[int]]::new()
$script:BestCodexWindow = $null
$script:ForegroundCodexProcessId = 0
$script:WorkAreaLeftDip = $null
$script:WorkAreaTopDip = $null
$script:WorkAreaWidthDip = $null
$script:OverlayHandle = [IntPtr]::Zero
$script:RestartRequested = $false
$script:CleanupComplete = $false

function Get-CodexHome {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
        return $env:CODEX_HOME
    }
    return Join-Path $env:USERPROFILE '.codex'
}

function Update-CodexProcessIds {
    $script:CodexProcessIds.Clear()
    foreach ($process in (Get-Process -Name 'ChatGPT' -ErrorAction SilentlyContinue)) {
        try {
            if ($process.Path -like '*\OpenAI.Codex_*\app\ChatGPT.exe') {
                [void]$script:CodexProcessIds.Add($process.Id)
            }
        }
        catch {
            # Packaged helper processes without an accessible Path are not UI candidates.
        }
    }
}

function Test-WindowCloaked {
    param([IntPtr]$Handle)

    $cloaked = 0
    $result = [UsageRemainingNative]::DwmGetWindowAttribute(
        $Handle,
        14,
        [ref]$cloaked,
        4
    )
    return $result -eq 0 -and $cloaked -ne 0
}

function Get-ForegroundProcessId {
    $foreground = [UsageRemainingNative]::GetForegroundWindow()
    if ($foreground -eq [IntPtr]::Zero) {
        return 0
    }

    $foregroundProcessId = [uint32]0
    [void][UsageRemainingNative]::GetWindowThreadProcessId(
        $foreground,
        [ref]$foregroundProcessId
    )
    return [int]$foregroundProcessId
}

function Find-CodexWindow {
    Update-CodexProcessIds
    $script:BestCodexWindow = $null
    $script:ForegroundCodexProcessId = Get-ForegroundProcessId

    $callback = [UsageRemainingNative+EnumWindowsProc] {
        param([IntPtr]$windowHandle, [IntPtr]$state)

        if (-not [UsageRemainingNative]::IsWindowVisible($windowHandle)) {
            return $true
        }

        $processId = [uint32]0
        [void][UsageRemainingNative]::GetWindowThreadProcessId($windowHandle, [ref]$processId)
        if (-not $script:CodexProcessIds.Contains([int]$processId)) {
            return $true
        }
        if (Test-WindowCloaked -Handle $windowHandle) {
            return $true
        }

        $rect = New-Object UsageRemainingNative+RECT
        if (-not [UsageRemainingNative]::GetWindowRect($windowHandle, [ref]$rect)) {
            return $true
        }

        $width = $rect.Right - $rect.Left
        $height = $rect.Bottom - $rect.Top
        if ($width -lt 500 -or $height -lt 300) {
            return $true
        }

        $area = [long]$width * [long]$height
        $isForeground = [int]$processId -eq $script:ForegroundCodexProcessId
        $currentIsForeground = (
            $null -ne $script:BestCodexWindow -and
            $script:BestCodexWindow.ProcessId -eq $script:ForegroundCodexProcessId
        )
        if (
            $null -eq $script:BestCodexWindow -or
            ($isForeground -and -not $currentIsForeground) -or
            ($isForeground -eq $currentIsForeground -and
                $area -gt $script:BestCodexWindow.Area)
        ) {
            $script:BestCodexWindow = [pscustomobject]@{
                Handle    = $windowHandle
                ProcessId = [int]$processId
                Area      = $area
            }
        }
        return $true
    }

    [void][UsageRemainingNative]::EnumWindows($callback, [IntPtr]::Zero)

    if ($null -eq $script:BestCodexWindow) {
        return $null
    }

    return $script:BestCodexWindow
}

function Find-LatestRateLimit {
    $homePath = Get-CodexHome
    $authStamp = Get-UsageAuthStamp $homePath
    $ticks = [Diagnostics.Stopwatch]::GetTimestamp()
    if ($null -ne $script:LastQuotaAttemptTicks -and
        ($ticks - $script:LastQuotaAttemptTicks) / [double][Diagnostics.Stopwatch]::Frequency -lt 60) {
        # Never issue a second query inside the interval, or return the previous
        # workspace's cached result after login metadata has changed.
        if ($script:LastQuotaResultStamp -ceq $authStamp) { return $script:LastQuotaResult }
        return $null
    }
    $script:LastQuotaAttemptTicks = $ticks
    try {
        $limit = Get-CurrentAccountRateLimit -CodexHomePath $homePath
        if ($null -ne $script:LastQuotaError) {
            Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
                -Value ('{0:o} Account quota lookup recovered.' -f [DateTimeOffset]::Now) `
                -Encoding UTF8 -ErrorAction SilentlyContinue
            $script:LastQuotaError = $null
        }
        $script:LastQuotaResultStamp = $authStamp
        $script:LastQuotaResult = $limit
        return $limit
    }
    catch {
        $message = $_.Exception.Message
        if ($script:LastQuotaError -ne $message) {
            Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
                -Value ('{0:o} Account quota lookup failed: {1}' -f [DateTimeOffset]::Now, $message) `
                -Encoding UTF8 -ErrorAction SilentlyContinue
            $script:LastQuotaError = $message
        }
        $script:LastQuotaResultStamp = Get-UsageAuthStamp $homePath
        $script:LastQuotaResult = Get-UsageLocalRateLimit -CodexHomePath $homePath
        return $script:LastQuotaResult
    }
}

function Get-RemainingPercent {
    param([double]$UsedPercent, [long]$ResetsAt)

    if ($ResetsAt -gt 0 -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $ResetsAt) {
        return 100
    }
    return [int][Math]::Round([Math]::Max(0, [Math]::Min(100, 100 - $UsedPercent)))
}

function Format-ResetRemaining {
    param(
        [long]$ResetsAt,
        [long]$NowUnixSeconds = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    )

    if ($ResetsAt -le 0) { return '--' }
    $seconds = $ResetsAt - $NowUnixSeconds
    if ($seconds -le 0) { return '0m' }
    if ($seconds -lt 60) { return '<1m' }
    if ($seconds -lt 3600) { return '{0}m' -f [Math]::Ceiling($seconds / 60.0) }
    if ($seconds -ge 86400) {
        $value = $seconds / 86400.0
        $unit = 'd'
    }
    else {
        $value = $seconds / 3600.0
        $unit = 'h'
    }
    return [Math]::Round($value, 1, [MidpointRounding]::AwayFromZero).ToString(
        '0.#', [Globalization.CultureInfo]::InvariantCulture
    ) + $unit
}

function Format-RateLimitText {
    param($RateLimit)

    if ($null -eq $RateLimit) {
        return [pscustomobject]@{ Text = 'Error'; Minimum = 0 }
    }

    $nowUnixSeconds = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $local = $RateLimit.IsLocalFallback -eq $true
    $prefix = if ($local) { '~' } else { '' }
    # Offline values retain their recorded usage, even after the old reset time.
    $primaryReset = if ($local) { 0 } else { $RateLimit.PrimaryResetsAt }
    $primaryRemaining = Get-RemainingPercent $RateLimit.PrimaryUsed $primaryReset
    if ($null -ne $RateLimit.SecondaryUsed) {
        $secondaryRemaining = Get-RemainingPercent `
            $RateLimit.SecondaryUsed $(if ($local) { 0 } else { $RateLimit.SecondaryResetsAt })
        return [pscustomobject]@{
            Text = $prefix + ('{0} {1}%  {2} {3}%' -f `
                (Format-ResetRemaining $RateLimit.PrimaryResetsAt $nowUnixSeconds), $primaryRemaining,
                (Format-ResetRemaining $RateLimit.SecondaryResetsAt $nowUnixSeconds), $secondaryRemaining)
            Minimum = [Math]::Min($primaryRemaining, $secondaryRemaining)
        }
    }

    return [pscustomobject]@{
        Text = $prefix + ('{0} {1}%' -f (Format-ResetRemaining $RateLimit.PrimaryResetsAt $nowUnixSeconds), $primaryRemaining)
        Minimum = $primaryRemaining
    }
}

function Get-ThemeColors {
    $useLightTheme = 1
    try {
        $theme = Get-ItemProperty `
            -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' `
            -Name 'AppsUseLightTheme' -ErrorAction Stop
        $useLightTheme = [int]$theme.AppsUseLightTheme
    }
    catch {}

    if ($useLightTheme -eq 0) {
        return @{
            Background = '#801C1C1C'; Border = '#2EFFFFFF'; Normal = '#E6FFFFFF'
            Warning = '#FFF0A94B'; Critical = '#FFFF6B6B'
            CriticalBackground = '#80B42318'; OnCritical = '#FFFFFFFF'
        }
    }
    return @{
        Background = '#80FFFFFF'; Border = '#22000000'; Normal = '#B3000000'
        Warning = '#FF9A6700'; Critical = '#FFD1242F'
        CriticalBackground = '#80D1242F'; OnCritical = '#FFFFFFFF'
    }
}

$codexWindow = Find-CodexWindow
$rateLimit = Find-LatestRateLimit
$formattedLimit = Format-RateLimitText $rateLimit

if ($Probe) {
    [pscustomobject]@{
        codexWindow = $codexWindow
        rateLimit = $rateLimit
        displayText = $formattedLimit.Text
    } | ConvertTo-Json -Depth 6
    exit 0
}

$createdNew = $false
$mutex = [Threading.Mutex]::new($true, 'Local\CodexUsageRemainingOverlay', [ref]$createdNew)
if (-not $createdNew) {
    $mutex.Dispose()
    exit 0
}

$PID | Set-Content -LiteralPath (Join-Path $DataDirectory 'overlay.pid') -Encoding ASCII

try {
$colors = Get-ThemeColors
$brushConverter = [Windows.Media.BrushConverter]::new()
$brushes = @{}
foreach ($name in $colors.Keys) {
    $brushes[$name] = $brushConverter.ConvertFromString($colors[$name])
}
$window = New-Object Windows.Window
$window.AllowsTransparency = $true
$window.Background = [Windows.Media.Brushes]::Transparent
$window.WindowStyle = [Windows.WindowStyle]::None
$window.ResizeMode = [Windows.ResizeMode]::NoResize
$window.ShowInTaskbar = $false
$window.ShowActivated = $false
$window.Topmost = $true
$window.Focusable = $false
$window.Height = 26
$window.Width = 1

$border = New-Object Windows.Controls.Border
$border.Background = $brushes.Background
$border.BorderBrush = $brushes.Border
$border.BorderThickness = New-Object Windows.Thickness -ArgumentList 1
$border.CornerRadius = New-Object Windows.CornerRadius -ArgumentList 7
$border.Padding = New-Object Windows.Thickness -ArgumentList 3, 0, 3, 0
$border.IsHitTestVisible = $false

$label = New-Object Windows.Controls.TextBlock
$label.Text = $formattedLimit.Text
$label.FontFamily = New-Object Windows.Media.FontFamily -ArgumentList 'Segoe UI'
$label.FontSize = 12
$label.FontWeight = [Windows.FontWeights]::Medium
$label.Foreground = $brushes.Normal
$label.VerticalAlignment = [Windows.VerticalAlignment]::Center
$label.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
$label.IsHitTestVisible = $false
$border.Child = $label
$window.Content = $border
$script:LastDisplayText = $null
$script:LastDisplayBand = $null

$applyDisplay = {
    param($display)

    if ($script:LastDisplayText -cne $display.Text) {
        $label.Text = $display.Text
        $label.Measure(
            [Windows.Size]::new([double]::PositiveInfinity, $window.Height)
        )
        $window.Width = [Math]::Max(36, [Math]::Ceiling($label.DesiredSize.Width + 8))
        $script:LastDisplayText = $display.Text
    }
    $band = if ($display.Minimum -le 5) { 0 }
        elseif ($display.Minimum -le 20) { 1 }
        elseif ($display.Minimum -le 50) { 2 }
        else { 3 }
    if ($script:LastDisplayBand -eq $band) { return }
    if ($band -eq 0) {
        $border.Background = $brushes.CriticalBackground
        $border.BorderBrush = $brushes.CriticalBackground
        $label.Foreground = $brushes.OnCritical
    }
    else {
        $border.Background = $brushes.Background
        $border.BorderBrush = $brushes.Border
        $label.Foreground = if ($band -eq 1) {
            $brushes.Critical
        }
        elseif ($band -eq 2) {
            $brushes.Warning
        }
        else {
            $brushes.Normal
        }
    }
    $script:LastDisplayBand = $band
}

$window.Add_SourceInitialized({
    $helper = New-Object Windows.Interop.WindowInteropHelper -ArgumentList $window
    $handle = $helper.Handle
    $script:OverlayHandle = $handle
    $extendedStyle = [UsageRemainingNative]::GetWindowLong($handle, -20)
    $extendedStyle = $extendedStyle -bor 0x20 -bor 0x80 -bor 0x08000000
    [void][UsageRemainingNative]::SetWindowLong($handle, -20, $extendedStyle)
})

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMinutes(1)
$script:UseInitialRefresh = $true

function Write-OverlayLog {
    param([string]$Message)

    try {
        Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
            -Value ('{0:o} {1}' -f [DateTimeOffset]::Now, $Message) `
            -Encoding UTF8
    }
    catch {}
}

function Stop-OverlayRuntime {
    if ($script:CleanupComplete) { return }
    $script:CleanupComplete = $true

    Write-OverlayLog -Message ('Cleaning up overlay PID {0}; restart requested: {1}.' -f $PID, $script:RestartRequested)
    try { $timer.Stop() } catch {}

    try {
        $pidPath = Join-Path $DataDirectory 'overlay.pid'
        if (Test-Path -LiteralPath $pidPath) {
            $recordedProcessId = 0
            if (
                [int]::TryParse(
                    (Get-Content -Raw -LiteralPath $pidPath).Trim(),
                    [ref]$recordedProcessId
                ) -and
                $recordedProcessId -eq $PID
            ) {
                Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch {}

    try { $mutex.ReleaseMutex() } catch {}
    try { $mutex.Dispose() } catch {}
}

function Request-OverlayRestart {
    param([string]$Reason)

    if ($script:RestartRequested) { return }
    $script:RestartRequested = $true
    Write-OverlayLog -Message ('Self-restart requested: {0}' -f $Reason)

    try {
        $startScript = Join-Path $PSScriptRoot 'start-overlay.ps1'
        $restartArguments = @(
            '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden',
            '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $startScript),
            '-Manual', '-WaitForProcessId', $PID,
            '-DataDirectory', ('"{0}"' -f $DataDirectory)
        )
        [void](Start-Process `
            -FilePath 'powershell.exe' `
            -ArgumentList $restartArguments `
            -WindowStyle Hidden `
            -PassThru)
    }
    catch {
        Write-OverlayLog -Message ('Failed to launch self-restart helper: {0}' -f $_.Exception.Message)
    }

    Stop-OverlayRuntime
    [Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvokeShutdown(
        [Windows.Threading.DispatcherPriority]::Send
    )
}

function Test-OverlayWindowHealth {
    if (
        $script:OverlayHandle -eq [IntPtr]::Zero -or
        -not [UsageRemainingNative]::IsWindow($script:OverlayHandle) -or
        -not [UsageRemainingNative]::IsWindowVisible($script:OverlayHandle)
    ) {
        Request-OverlayRestart -Reason `
            'The overlay process was alive without a visible window after its data refresh.'
        return $false
    }
    return $true
}

function Ensure-OverlayTopmost {
    if ($script:OverlayHandle -eq [IntPtr]::Zero) { return }

    # HWND_TOPMOST plus NOMOVE/NOSIZE/NOACTIVATE/SHOWWINDOW reasserts the
    # z-order without changing position, focus, or click-through behavior.
    [void][UsageRemainingNative]::SetWindowPos(
        $script:OverlayHandle,
        [IntPtr](-1),
        0,
        0,
        0,
        0,
        0x0053
    )
}

$updateOverlay = {
    try {
        if ($script:UseInitialRefresh) {
            $script:UseInitialRefresh = $false
            $target = $codexWindow
            $display = $formattedLimit
        }
        else {
            $target = Find-CodexWindow
            $display = Format-RateLimitText (Find-LatestRateLimit)
        }
        & $applyDisplay $display

        if ($null -ne $target) {
            $dpi = [UsageRemainingNative]::GetDpiForWindow($target.Handle)
            if ($dpi -le 0) { $dpi = 96 }
            $dipPerPixel = 96.0 / $dpi

            $workArea = [Windows.Forms.Screen]::FromHandle($target.Handle).WorkingArea
            $script:WorkAreaLeftDip = $workArea.Left * $dipPerPixel
            $script:WorkAreaTopDip = $workArea.Top * $dipPerPixel
            $script:WorkAreaWidthDip = $workArea.Width * $dipPerPixel
        }
        elseif ($null -eq $script:WorkAreaWidthDip) {
            $workArea = [Windows.SystemParameters]::WorkArea
            $script:WorkAreaLeftDip = $workArea.Left
            $script:WorkAreaTopDip = $workArea.Top
            $script:WorkAreaWidthDip = $workArea.Width
        }

        # Place the overlay center one quarter of the work-area width from the right.
        $window.Left = $script:WorkAreaLeftDip +
            ($script:WorkAreaWidthDip * 0.75) - ($window.Width / 2.0)
        $window.Top = $script:WorkAreaTopDip + 2

        if (-not $window.IsVisible) { $window.Show() }
        Ensure-OverlayTopmost
        [void](Test-OverlayWindowHealth)
    }
    catch {
        Write-OverlayLog -Message (($_ | Out-String).Trim())

        & $applyDisplay (Format-RateLimitText $null)
        try {
            if (-not $window.IsVisible) { $window.Show() }
        }
        catch {
            Request-OverlayRestart -Reason 'The WPF window could not be shown.'
        }
        if (-not $script:RestartRequested) {
            [void](Test-OverlayWindowHealth)
        }
    }
}

$window.Add_Closed({
    if (-not $script:RestartRequested) {
        Request-OverlayRestart -Reason 'The WPF window closed unexpectedly.'
    }
    else {
        Stop-OverlayRuntime
    }
})

$timer.Add_Tick($updateOverlay)
& $updateOverlay
if (-not $script:RestartRequested) {
    $timer.Start()
    [void][Windows.Threading.Dispatcher]::Run()
}
}
catch {
    Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
        -Value ('{0:o} Runtime failure in PID {1}: {2}' -f [DateTimeOffset]::Now, $PID, ($_ | Out-String).Trim()) `
        -Encoding UTF8
    throw
}
finally {
    # This also runs if WPF initialization fails before cleanup functions exist.
    if ($null -ne $timer) { $timer.Stop() }
    Add-Content -LiteralPath (Join-Path $DataDirectory 'overlay.log') `
        -Value ('{0:o} Overlay PID {1} exited; restart requested: {2}.' -f [DateTimeOffset]::Now, $PID, $script:RestartRequested) `
        -Encoding UTF8 -ErrorAction SilentlyContinue
    $pidPath = Join-Path $DataDirectory 'overlay.pid'
    if ((Test-Path -LiteralPath $pidPath) -and
        (Get-Content -Raw -LiteralPath $pidPath).Trim() -eq [string]$PID) {
        Remove-Item -LiteralPath $pidPath -Force -ErrorAction SilentlyContinue
    }
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}

