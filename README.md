# Claude Watchdog

An autonomous supervisor for [Claude Code](https://docs.claude.com/en/docs/claude-code) that keeps large projects moving in the background and **resumes exactly where it left off**.

When a Claude Code session stalls, the chat gets too long, it needs a permission it doesn't have, or your usage limit runs out, the watchdog steps in: it opens a new session, carries a handoff note forward, picks a model for the task at hand, and keeps going until the work is done. When it hits a decision it genuinely can't make on its own, it **parks that task**, moves on to the next one, and asks you when you check back in.

A phone-friendly web dashboard lets you start/stop it, watch what it's doing, answer its questions, and send it new instructions from anywhere on your network.

---

## Why

Claude Code is great at a single guided session. It has no opinion about what happens across dozens of sessions, over many hours, across several projects, while you're asleep or away from your desk. Claude Watchdog is the missing loop around it:

- **Sequential task execution** — point it at a `TASKS.md` with `- [ ]` checkboxes, it works through them in order, one per turn.
- **Session rotation** — when a chat is about to hit its context limit, it has the closing session write a handoff note, then opens a fresh session that reads it and continues.
- **Cost-aware model selection** — cheap tasks (docs, renames, formatting) run on a cheap model; hard tasks (architecture, debugging, concurrency) escalate automatically, and de-escalate again once things are moving.
- **Stall detection** — if three turns in a row change nothing on disk, the task is parked and a question is filed instead of burning turns silently.
- **Usage-limit handling** — waits out a limit, or (optionally) keeps going through a Fable quota or a local fallback gateway instead of stopping.
- **Multi-project** — register as many projects as you want; each gets its own priority, task file, model ceiling, and daily cost cap.
- **A dashboard, not a terminal** — a small phone-installable web app shows what's running, lets you pause/resume any project, answer its questions, or send it a new instruction on the fly.

---

## Requirements

- Windows with PowerShell 5.1+ (the automation scripts are PowerShell; the dashboard is plain Node.js)
- [Node.js](https://nodejs.org) 18+ (dashboard only, zero npm dependencies)
- The [`claude` CLI](https://docs.claude.com/en/docs/claude-code) installed and authenticated
- Optional: the [GitHub CLI](https://cli.github.com) (`gh`), authenticated, if you want the dashboard's repo browser

---

## 1. Install

```powershell
git clone https://github.com/<you>/claude-watchdog.git
cd claude-watchdog
```

The watchdog drives `claude` headlessly, so its own CLI session needs to be signed in first:

```bash
claude auth login
```

Verify it:

```bash
echo "2+2" | claude -p --model haiku
```

If that doesn't return an answer (`Failed to authenticate...`), the watchdog can't run either — it detects this on its own and stops with the same warning.

Alternative: set the `ANTHROPIC_API_KEY` environment variable instead.

---

## 2. Register a project

```powershell
.\watchdog.ps1 -Add C:\path\to\your\project
```

| Parameter | Default | Meaning |
|---|---|---|
| `-TaskFile` | auto-detected | Looks for `TASKS.md`, `TODO.md`, `docs/TASKS.md`, in that order |
| `-Priority` | `5` | Higher-priority projects run first each cycle |
| `-MaxModel` | `opus` | Model ceiling — set to `sonnet` and it will never open opus |
| `-MinModel` | `haiku` | Model floor |
| `-PermissionMode` | `auto` | `auto`, `acceptEdits`, `bypassPermissions`, `dontAsk` |

If no task file exists yet, the watchdog creates a placeholder and **skips that project until real tasks are written in** — it won't spend a turn on it.

---

## 3. Run it

```powershell
# One cycle (one turn per project)
.\watchdog.ps1 -Start

# Continuous: keeps going until everything's done, waiting out limits as needed
.\watchdog.ps1 -Start -Continuous

# Show what it would do, without doing it (useful for checking model selection)
.\watchdog.ps1 -Start -DryRun

# Focus on a single project
.\watchdog.ps1 -Start -Continuous -Project my-app
```

To run continuously in the background:

```powershell
.\schedule-setup.ps1
```

This registers a hidden Windows Scheduled Task that starts at logon.

---

## 4. The dashboard

```powershell
.\dashboard\start-dashboard.ps1
```

or double-click `dashboard\Dashboard.cmd`. It prints two addresses:

```
From this computer : http://localhost:8787/?t=<token>
From your phone     : http://<your-lan-ip>:8787/?t=<token>
```

Open the phone link once in Safari/Chrome, then **Add to Home Screen** for a full-screen app. The access token is generated on first run and saved in `dashboard/settings.json` (see `dashboard/settings.example.json` for the shape); once you've opened the `?t=` link, your browser remembers it.

Start automatically at every login:

```powershell
.\dashboard\start-dashboard.ps1 -AtLogon      # undo with -RemoveAtLogon
```

**Reaching it from your phone:** the dashboard binds to `0.0.0.0:8787`, so any device on the same network can reach it. Windows Firewall blocks inbound connections by default — allow it once, in an **elevated** PowerShell:

```powershell
New-NetFirewallRule -DisplayName "Claude Watchdog Dashboard" -Direction Inbound -Protocol TCP -LocalPort 8787 -Action Allow -Profile Private
```

**What it shows:**
- **Main screen** — whether the watchdog is running, today's/total cost, a daily-cap bar, and a card per *active* project with its current task and progress. Tap a card to open it.
- **☰ menu** — every registered project (active or paused) with a one-tap toggle, plus every repo in your GitHub account (via `gh`) so you can see at a glance which ones have a watchdog attached yet.
- **Project screen** — the task in progress (model, effort, turn, cost), a box to send the watchdog a free-form instruction (it becomes the very next task), any questions waiting on your answer, the upcoming queue grouped by section, recently finished tasks, and the raw log.

---

## 5. How it decides things

### Picking a task
It takes the first `- [ ]` item in the task file. `- [x]` means done, `- [~]` means parked — both are skipped. Write your tasks in the order you want them done; the watchdog just follows the list.

### Model and effort
Every turn picks a model and effort level **based on that turn's task**:

| Signal | Effect |
|---|---|
| Task text (`readme`, `format`, `typo`, `lint`…) | base **haiku / low** |
| Task text (`architecture`, `refactor`, `debug`, `performance`, `security`, `concurrency`…) | base **opus / high** |
| Everything else | base **sonnet / medium** |
| The session's own reported `nextDifficulty` | shifts the base by one step |
| 1 failed turn | +1 step |
| 3 failed turns | +2 steps |
| 2 turns with no file changes | +1 step, effort forced to `xhigh` |
| A successful turn | counters reset, **back to the base model** |

So opus/Fable don't open unless something's actually hard; the moment it's stuck the model escalates, and it drops back to cheap once the work is flowing again. Lock a project's ceiling with `-MaxModel sonnet`. Fable is off by default (`fableEnabled: true` in `projects.json` to opt in for creative work; `fableOnLimit: true` to use it as a usage-limit bridge).

Each turn is asked to end with one line:

```
WATCHDOG_STATUS: {"task":"...","status":"taskDone|taskInProgress|parked","nextDifficulty":"low|medium|high","note":"..."}
```

The watchdog also feeds the next turn's model choice from this line. `status` describes **one task**, not the project — only `.watchdog/DONE.txt` means the project itself is finished, the same way `claude -p` exiting 0 doesn't mean "the work is done."

### When the chat gets too long
- After `maxTurnsPerSession` turns (default 25), or when the API reports "context/prompt too long", or a turn doesn't finish within `turnTimeoutMin` (45 min):
- The closing session writes `.watchdog/HANDOFF.md` (where things stand, what's unfinished and in which file, the next concrete step, pitfalls to avoid),
- A new session opens **immediately** (`--session-id <new uuid>`), the handoff note is embedded in its first prompt, and it continues **in the same project folder**.

This doesn't wait for the next cycle — the rotation turn runs right away, in the same cycle.

### When the usage limit is hit
The reset time is parsed from the CLI's output (either an epoch timestamp or a "resets at ..." string), and the watchdog sleeps in 30-second increments until then — checking `STOP.txt` the whole time — then resumes **the same session** the moment the limit clears. If the time can't be parsed, it waits a default 30 minutes.

Optionally, instead of waiting, it can keep working through the limit:
- **Fable bridge** — if `fableOnLimit: true` on a project, turns run on Fable (a separate quota) until the main limit resets.
- **Fallback route** — a local OpenAI-compatible gateway you point it at (see below). If neither bridge is configured, it just waits.

### When it's stuck
If the same task goes 3 turns in a row with no file changed (even after the model has escalated), the watchdog:
1. marks the task `- [~]`,
2. appends a question block to `.watchdog/QUESTIONS.md`,
3. **moves to the next task** — it doesn't stop.

### When it genuinely needs to ask you
The session's own instructions say "don't ask, make the most reasonable call." The exceptions: irreversible or outward-facing actions (publishing, money, messaging a real user, deleting data), legal/copyright ambiguity, and a fork between options that's a genuine **product decision** where the wrong pick throws away real work. In those cases the session appends a block like this to `QUESTIONS.md`, parks the task, and keeps going:

```markdown
## Q-0003 | 2026-08-27 14:22 | task: Integrate a payment provider
**Question:** Stripe or a regional provider?
**Why it's needed:** The integration effort and fee structure differ enough that switching later is expensive.
**Options:** A) Stripe B) Regional provider
**My recommendation:** A - closer to the existing infrastructure
**ANSWER:** (write your answer here)
**STATUS:** waiting
```

Fill in `**ANSWER:**` (from the dashboard, or by editing the file directly) and the watchdog carries it into the session on its next turn, flips the task from `- [~]` back to `- [ ]`, and keeps going. All open questions across every project are also rolled up into `PENDING.md`.

---

## 6. Fallback route (optional)

If you run a local OpenAI-compatible gateway in front of other models, the watchdog can route turns through it while your Claude usage limit is active, instead of waiting:

1. Create `fallback-route.env` next to `watchdog.ps1`:
   ```
   FALLBACK_ROUTE_KEY=your-gateway-key
   ```
2. Make sure your gateway is listening on `http://localhost:20128` (or edit `$script:FallbackRouteUrl` in `lib/Executor.ps1`).
3. Set `"fallbackOnLimit": true` in `projects.json` → `settings` (on by default).

Without this file, the feature is simply unused — the watchdog waits out the limit as normal.

---

## 7. Layout

```
claude-watchdog/
  watchdog.ps1              main controller (CLI + loop)
  schedule-setup.ps1        Windows Scheduled Task installer
  projects.json             registered projects + global settings (gitignored — see .example)
  global-state.json         account-wide: limit reset time, total cost (gitignored)
  PENDING.md                every project's pending questions, rolled up
  fallback-route.env        optional fallback-gateway key (gitignored)
  lib/
    Common.ps1               log, JSON, state, repo signature, STOP/DONE flags
    Model.ps1                difficulty scoring + model/effort selection
    Signal.ps1                classifies raw `claude` output
    Task.ps1                  task list + question blocks
    Executor.ps1               the `claude -p` call, sessions, handoff
    Prompt.ps1                 turn prompt generation
  templates/
    session-start.md          new-chat working agreement
    turn-continue.md          continuation-turn prompt
  dashboard/
    server.mjs                dashboard HTTP server
    settings.json              dashboard port/token (gitignored — see .example)
    start-dashboard.ps1        launcher (foreground / hidden / at-logon)
    public/                    the web app itself

<your-project>/.watchdog/
  state.json      session id, turn, model, counters, cost
  QUESTIONS.md    things it's asked you
  HANDOFF.md      the last session's handoff note
  PROGRESS.md     the progress log sessions append to
  DECISIONS.md    decisions a session made on its own
  DONE.txt        the finished signal
  watchdog.log    human-readable log
  log/            every turn's prompt, raw output, stderr
```

## 8. Settings

`projects.json` → `settings`:

| Key | Default | Meaning |
|---|---|---|
| `maxTurnsPerSession` | 25 | New chat after this many turns |
| `maxCostPerTurn` | 8.0 | Renew the session if a single turn costs more than this (USD) |
| `turnTimeoutMin` | 45 | A turn that hasn't finished by then counts as stuck |
| `cycleWaitSec` | 20 | Delay between cycles |
| `maxStalledTurns` | 3 | Park the task after this many no-op turns |
| `defaultLimitWaitMin` | 30 | Fallback wait time if the reset time can't be parsed |
| `fallbackModel` | sonnet | `--fallback-model` for when a model is overloaded |
| `fallbackOnLimit` | true | Allow the fallback-route bridge on a usage limit |

Per project, in addition to the fields shown in `projects.example.json`: `dailyCostCapUSD` (hard daily spending stop), `workStartTime`/`workEndTime` (e.g. `"22:00"`/`"07:00"` to only run overnight — leave both `null` for no restriction).

---

## 9. Known limitations

- `claude -p` runs a single turn per call and exits **0** regardless of whether the task is finished. Exit 0 does not mean "done" — the only completion signal is `DONE.txt`.
- PowerShell 5.1 can't use `$ErrorActionPreference = 'Stop'` here: a native exe writing to stderr would throw `NativeCommandError` and kill the script even on success.
- `.ps1` files are deliberately ASCII-only — PowerShell 5.1 misreads BOM-less UTF-8 as the system ANSI codepage and mangles non-ASCII characters.
- PowerShell 5.1's file redirection (`1>`, `2>`) writes UTF-16LE; the watchdog reads those files without an explicit `-Encoding`, relying on BOM detection.
- Because a single Claude account/subscription is shared across projects, the usage limit is **global** — tracked in `global-state.json`, not per project.

---

## License

[MIT](LICENSE)
