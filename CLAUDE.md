# Claude Watchdog - working notes

This file orients a Claude Code session working *on* this repo (not a
project the watchdog is supervising).

## What this is

A PowerShell CLI (`watchdog.ps1` + `lib/*.ps1`) that drives `claude -p` in a
loop across one or more registered projects, plus a dependency-free Node.js
dashboard (`dashboard/server.mjs` + `dashboard/public/`) for phone/browser
control. See `README.md` for the full behavior.

## Source of truth for status values

`lib/Signal.ps1`'s `ConvertTo-WatchdogResult` defines the `status` enum
(`ok|limit|context|overloaded|network|error|timeout|permission|auth`) and
`watchdog.ps1`'s `Invoke-ProjectTurn` defines the per-project state's
`status` field (`active|done|authError|limitWaiting|networkWaiting|
questionWaiting|contextExceeded|noTask|...`) and `Invoke-ProjectTurn`'s own
return values (`continue|rotation|transient|error|timeout|permission|limit|
network|auth|done|dailyCap|windowClosed|noTask|questionWaiting|stopped|
dryRun`). These string literals are compared **exactly** in three places
that must stay in sync:
- `watchdog.ps1` (writes them)
- `dashboard/server.mjs`'s `projectSummary`/`projectDetail` (reads state.json)
- `dashboard/public/app.js`'s `STATUS_LABEL` map (renders them)

If you rename one, grep for the old string in all three files.

## Task file format

`- [ ]` open, `- [x]` done, `- [~]` parked. Parsed by the same regex in two
places: `lib/Task.ps1`'s `Get-TaskList` (PowerShell) and
`dashboard/server.mjs`'s `parseTasks` (JS). Keep them identical.

## Testing changes

There's no automated test suite. Verify by hand:
- **PowerShell**: parse-check with
  `[System.Management.Automation.Language.Parser]::ParseInput(...)` (see
  CONTRIBUTING.md) - it won't catch logic errors, only syntax.
- **Dashboard**: `node --check dashboard/server.mjs` /
  `dashboard/public/app.js`, then run `node dashboard/server.mjs` against a
  **throwaway** test project (a temp folder with a `TASKS.md` and a
  `.watchdog/` directory containing a hand-written `state.json` and
  `QUESTIONS.md`) - never point a manual test at a real project's files.
- **Never actually run `watchdog.ps1 -Start`** during testing/review unless
  you intend to spend real API credits - it calls `claude -p` for real. Use
  `-DryRun` to see model/session decisions without spending a turn, or read
  the code path instead.

## Style constraints (deliberate, not oversights)

- `.ps1` files are **ASCII-only** - see README "Known limitations" for why.
- `dashboard/` has zero npm dependencies by design - don't add a
  `package.json` with a build step for a small change.
- Turkish-language comments/identifiers should never reappear here - this
  codebase was translated in full for the public release; if you're porting
  a fix from a private fork, translate identifiers and comments as you go.
