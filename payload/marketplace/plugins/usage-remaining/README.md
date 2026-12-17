# Usage Remaining

Usage Remaining is a Windows-only Codex plugin that keeps rate-limit remaining
percentages visible at 75% of the work-area width of the display containing Codex.

Codex does not currently expose a plugin slot in that native footer. The plugin
therefore uses a transparent, click-through WPF overlay. It does not patch the
Codex app or intercept network traffic.

## Display

- One active limit: `1.5h 60%`
- Primary and secondary windows: `1.5h 89%  3.2d 55%`
- Each percentage is preceded by the time until its recorded reset: days or
  hours with at most one decimal, minutes rounded up below one hour,
  `<1m` below one minute.
  An elapsed reset shows `0m`; an unknown reset shows `--`. The countdown
  updates every minute from the current account's quota response.
- Centered at 75% of the work-area width, one quarter from the right edge
- Sizes to the rendered text with minimal horizontal padding
- Uses a 50%-opacity background while keeping the text fully opaque
- Text turns amber at 50% or lower and red at 20% or lower
- Background turns red when any remaining limit is 5% or lower
- Read failures display `Error` with the critical red background
- Refreshes once per minute after an immediate initial read
- Reasserts topmost z-order after each one-minute refresh without taking focus

Once started, the overlay remains visible. If the Codex window is temporarily
unavailable, it keeps its last known position and resumes tracking the window
when it can be found again. After each one-minute data refresh, the plugin
checks that the WPF window is still visible and automatically restarts the
overlay if its PowerShell process remains alive after the window has
disappeared. The startup hook also replaces stale PID records that do not own
a visible overlay window. A short-lived scheduled check runs at Windows logon
and daily at 04:00 local time; it exits after checking and does not remain as a
background watcher.

## Data and privacy

Startup and stop commands verify process identity before trusting a PID record.
Reused PIDs belonging to other programs are discarded without stopping them.
Startup checks for a visible window for up to 30 seconds and returns failure
if the overlay exits or never shows. Diagnostics are written to `overlay.log`
and `startup-*.stderr.log` in the overlay data directory.

The plugin uses the official Codex app-server `account/rateLimits/read` method
once per minute. A hidden, short-lived Codex process loads the current login,
queries the quota service, and exits. No model turn or conversation is started.
Codex handles authentication; the plugin does not use or log authentication tokens.
It checks the auth file's modification metadata to discard a response
if login changes during a request. The lookup times out after 15 seconds.
On network/query failure it reads local session `rate_limits` records, prefixed
with `~` to mark recorded rather than live usage. The local login `account_id`
is matched against `creator_account_id` in account-scoped session headers;
only matching records are eligible. Token fields are not used or logged.
Records without verified account ownership are skipped; no matching record
means `Error`. The most recent 24 session files are considered first; if none
matches, older records are searched until a matching record is found. Unchanged
files reuse cached parsing results. Scanning occurs only when online lookup fails.
An expired local reset shows `0m` with its recorded percentage, rather than
assuming an offline reset restored the quota to 100%.
Executable discovery is cached until the binary disappears. Text measurement
and width changes run only when displayed text changes; colors change only at
warning thresholds. Identical consecutive quota errors are logged once, with
a recovery entry after success. No filesystem watcher or fast polling is used.
Offline tail reads reuse a buffer capped at 2 MiB and scan backwards without
splitting an entire file tail into a line array. RPC waits share a monotonic
15-second budget, unaffected by system clock adjustments.
A monotonic-clock guard prevents repeat quota lookups inside 60 seconds. The
existing one-minute timer remains the only refresh timer. Login metadata changes
invalidate cached results, including within the guarded interval. Sleeping or
powered-off computers cannot refresh; missed intervals are not replayed in a burst.

## Install and first run

1. Add the plugin from the personal marketplace.
2. Enable it.
3. Review and trust its bundled `SessionStart` hook when Codex asks.
4. Start a new Codex task. The hook registers and runs an on-demand current-user
   task so the overlay is created on the interactive Windows desktop.

There is no background watcher: Codex startup checks and starts the overlay,
while closing Codex leaves the overlay running.

The first value appears after the signed-in account quota query succeeds.
A Codex executable with app-server support and network access is required.

## Manual controls

From the plugin root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\start-overlay.ps1 -Manual
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\stop-overlay.ps1
```

Read-only diagnostic:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\usage-overlay.ps1 `
  -DataDirectory "$env:LOCALAPPDATA\CodexUsageRemaining" -Probe
```

