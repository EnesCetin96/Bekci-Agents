# Contributing

Thanks for considering a contribution to Claude Watchdog.

## Reporting a bug

Open an issue with:
- What you ran (`watchdog.ps1 -Start ...` / dashboard action)
- What you expected vs. what happened
- The relevant lines from `.watchdog/watchdog.log`, with anything sensitive
  (paths, task text) redacted
- Your OS/PowerShell/Node versions

## Suggesting a feature

Open an issue describing the problem first, not just the solution — there
may be a simpler fix than the one you have in mind.

## Sending a pull request

1. Fork the repo and create a branch off `main`.
2. Keep changes focused; unrelated cleanup makes a PR harder to review.
3. This project's `.ps1` files are deliberately **ASCII-only** (see
   "Known limitations" in the README) — don't introduce non-ASCII characters
   into PowerShell source, even in comments.
4. If you change `lib/*.ps1`, sanity-check the file parses:
   ```powershell
   $errors = $null; $tokens = $null
   [System.Management.Automation.Language.Parser]::ParseInput(
     (Get-Content your-file.ps1 -Raw), [ref]$tokens, [ref]$errors) | Out-Null
   $errors
   ```
5. If you change the dashboard, at minimum run `node --check` on the
   modified `.mjs`/`.js` files and click through the affected screens
   against a throwaway test project (a folder with a `TASKS.md` and a
   `.watchdog/` directory) — don't point it at a real project while testing.
6. Describe what you tested in the PR description; this project has no
   automated test suite yet, so a clear manual test plan is what a reviewer
   has to go on.

## Code style

- PowerShell: `Verb-Noun` function names, `Set-StrictMode -Version 2.0` at
  the top of every file, one file per concern under `lib/`.
- JavaScript: no build step, no framework, no dependencies — the dashboard
  is meant to stay a single `server.mjs` + a handful of static files.
- Keep status/state field names consistent across `lib/*.ps1`,
  `dashboard/server.mjs`, and `dashboard/public/app.js` — they read the same
  JSON files and compare the same string literals.
