---
name: usage-remaining
description: Start, stop, restart, probe, or troubleshoot the Windows Usage Remaining overlay for Codex. Use when the user asks about this plugin or its on-screen quota indicator; do not use for general OpenAI API billing questions.
---

# Usage Remaining

The bundled `SessionStart` hook checks and starts the click-through Windows
overlay through a current-user scheduled task. The same task runs at Windows
logon and daily at 04:00 local time, so rebooting does not depend on Codex
reopening a new task session. Each task invocation is a short-lived health
check; no separate watcher or polling process runs in the background.
The overlay queries `account/rateLimits/read` through the official Codex
app-server in a hidden, short-lived process once per minute. Codex handles
authentication and its network quota request; the plugin never uses or logs
token values and does not start model turns.

When asked to manage the overlay:

1. Resolve the plugin root from this skill's path.
2. On Windows, run `scripts/start-overlay.ps1 -Manual` to start or restart it.
3. Run `scripts/stop-overlay.ps1` to stop it.
4. Run `scripts/usage-overlay.ps1 -DataDirectory <data-dir> -Probe` for a
   read-only diagnostic. Use `%LOCALAPPDATA%\CodexUsageRemaining` as the data
   directory when `PLUGIN_DATA` is unavailable.

Explain these implementation boundaries accurately:

- Codex plugins do not expose an extension point for inserting a native control
  into the composer footer.
- This plugin uses a transparent, non-activating, mouse-pass-through overlay
  positioned at the top of the display containing Codex, with its center at
  75% of the work-area width (one quarter from the right edge).
- It supports the Windows Codex desktop app. Other Codex surfaces quietly skip
  the startup hook.
- Windows logon starts the overlay, and Codex task startup checks it again;
  closing Codex does not stop it.
- The scheduled task starts at Windows logon and checks the overlay daily at
  04:00 local time. Its launcher exits after the check, leaving the task ready
  for the next trigger. If the process is alive without a visible window, the
  check replaces it; if the process is absent, the check starts it.
- Startup and stop commands verify the process executable, overlay script,
  plugin manifest, data directory and creation time before trusting a PID.
  Stale records referring to unrelated processes are cleared without stopping
  those processes. Startup waits up to 30 seconds for a visible window and
  propagates failures through the scheduled-task launcher. Startup stderr and
  runtime lifecycle diagnostics are saved in the overlay data directory.
- Once started, the overlay remains visible even when Codex loses focus or its
  window is temporarily unavailable. It keeps the last known position until
  the Codex window can be located again.
- Each one-minute data refresh checks whether the WPF window is still visible
  and reasserts its native topmost z-order without activating it. It requests a
  restart when it can detect that the window has disappeared.
  The external daily check and the startup hook also replace stale PID records
  that no longer own a visible overlay window.
- The overlay queries the current signed-in account at startup and once per
  minute, with a 15-second timeout. On failure it reads local session quota
  records only if account-scoped headers match the login's `account_id`.
  Only that non-secret ID is selected from login metadata; token fields are
  not used or logged. Local fallback values start with `~`; no matching record
  means `Error`. Each query starts a fresh Codex
  app-server so personal/team workspace login changes take effect on the next
  refresh. Auth-file modification metadata (not token contents) is checked to
  reject a result if login changes during the query.
- Each percentage is preceded by a reset countdown instead of the fixed window
  length, e.g. `1.5h 89%  3.2d 55%`. Days and hours use at most one decimal;
  below one hour it shows minutes rounded up and below one minute it shows
  `<1m`. The countdown updates every minute from
  `resets_at`; elapsed resets show `0m` and unknown reset times show `--`.
- A Codex executable with app-server support and network access is required.
- There is no filesystem watcher or sub-minute polling. Executable discovery
  is cached and re-run only if that binary disappears. Unchanged display text
  skips measurement/width updates; unchanged warning bands skip color updates.
  Consecutive identical quota errors produce one log entry until recovery.
- Local fallback considers the newest 24 session files only after query
  failure, searches older files only when no recent record matches, and caches
  unchanged files. It never substitutes another workspace's
  records. Expired local resets retain recorded usage rather than inferring
  100% remaining. The fallback works without a prior successful online query.
- The one-minute timer has a monotonic 60-second guard against duplicate quota
  lookups. Cached results are invalidated on login metadata changes. No burst
  catch-up queries run after sleep; refresh requires an awake, logged-in desktop.
- Local file tails share a reusable buffer of at most 2 MiB and are scanned
  backwards without allocating a whole line array. Network RPC waits share a
  monotonic 15-second budget, so system clock changes cannot prolong them.

