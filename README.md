# Coding Buddy Dashboard

[![Tests](https://github.com/kriskog/coding-buddy-dashboard/actions/workflows/tests.yml/badge.svg?branch=main)](https://github.com/kriskog/coding-buddy-dashboard/actions/workflows/tests.yml)

![The live view, the details of a session, and a 30-day report](docs/demo.gif)

*Made-up data. To try it yourself, run `pwsh -File .\tools\Start-Demo.ps1`. Still pictures: [live view](docs/live.png), [report](docs/report.png).*

A local dashboard for Claude Code. It shows live sessions, token use, the estimated value of that use at API list prices, and plan-window gauges, and it builds period reports you can export as a single HTML file.

> [!WARNING]
> **This works with Claude Code sessions only. It does not read Claude chats or Cowork.**
>
> - **Shown:** Claude Code sessions that run on this computer, in the terminal, in VS Code or in the Code tab of the Claude desktop app.
> - **Not shown:** chats on claude.ai, in the desktop app or on the phone, Cowork sessions, and Claude Code sessions that run in the cloud. Their messages, tokens and value do not appear anywhere in the dashboard.
>
> They can still use up the same plan limits. The plan percentages then go up, but the dashboard cannot show what used them.

It is an unofficial project. It is not made by, affiliated with or endorsed by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic.

> **All dollar amounts are API list prices, not what you pay.** Every value in the dashboard (session value, window value, re-cache cost, report totals) is token count × the per-token API price in `pricing.json`. It shows what the same usage would cost if you paid for it per token through the Anthropic API. With a subscription you pay a fixed price. The values only tell you how heavy the usage is, and how much of the plan's usage windows it is likely to take.

Everything stays on the machine. The dashboard reads the transcripts Claude Code already writes, keeps a small derived store in `./data`, and serves the UI on `http://localhost:8787` only (or on `https://localhost:8787`, see [HTTPS](#https)). It has no telemetry, no CDN and no external fonts, and the dashboard itself never calls any API. PowerShell itself sends basic usage telemetry to Microsoft at start-up, unless you set the environment variable `POWERSHELL_TELEMETRY_OPTOUT` to `1` in Windows. One part of the dashboard uses the network, and it is optional: the plan reading task (setup step 5) runs Claude Code once an hour, which talks to Anthropic like any other session and uses a little of your plan quota.

## Requirements

- Windows with PowerShell 7.2 or later (`pwsh`). No Node (only for the linter), no Python, no packages: the core is C# compiled at start-up with `Add-Type`.
- Git on `PATH` for the live diff panel. This is optional.
- Claude Code on the same machine and user account. Other coding agents are not supported yet. The dashboard reads its transcripts from `~/.claude` (or `$env:CLAUDE_CONFIG_DIR`).

## Setup

**The short way.** Get the files with `git clone`, or download the zip of the latest release. [`SETUP.md`](SETUP.md) has the steps for both. Then run this in the dashboard folder. It asks for the port (8787 unless you type another) and about each optional part. If other accounts on the computer can change the scripts, it also offers to remove their access, because the scripts run as you:

```powershell
pwsh -File .\Setup.ps1
```

**Or let Claude Code do it.** Paste this into a session:

```text
Set up the dashboard from https://github.com/kriskog/coding-buddy-dashboard on this computer. Read SETUP.md in that repository, follow its steps, and ask me before each optional part.
```

`Setup.ps1 -Check` shows the state of each part and changes nothing. `Setup.ps1 -Uninstall` removes the parts again.

### Setup by hand

These steps do the same without `Setup.ps1`, and explain each part.

1. Install PowerShell 7 and Git, if you do not have them:

   ```powershell
   winget install --id Microsoft.PowerShell -e
   winget install --id Git.Git -e
   ```

2. Clone the repository to a folder you keep, for example `$HOME\coding-buddy-dashboard` (other accounts on the computer can change files in a new folder on `C:\`, and the scripts run as you). The scheduled task and the status line point to this folder, so do not move it later. In another place, run `pwsh -File .\Setup.ps1 -ProtectFolder` to let only you, SYSTEM and Administrators use the folder. It does not cover a parent folder that others can rename; `Setup.ps1 -Check` tells you about that.

   ```powershell
   git clone https://github.com/kriskog/coding-buddy-dashboard "$HOME\coding-buddy-dashboard"
   ```

3. Start the dashboard once by hand to check that it works:

   ```powershell
   pwsh -File "$HOME\coding-buddy-dashboard\Start-Dashboard.ps1"
   ```

   The first start reads all transcripts and creates `data\` with the access token. The browser opens the sign-in link (`http://localhost:8787/#t=<token>`), and the page keeps the token. Press Ctrl+C to stop the dashboard.

4. Register the scheduled task, so the dashboard starts hidden at every logon (current user, no admin rights):

   ```powershell
   pwsh -File "$HOME\coding-buddy-dashboard\tools\Register-StartupTask.ps1" -Start
   ```

5. Add the status line to `~/.claude/settings.json`, so the plan gauges show percentages. Use the folder from step 2:

   ```json
   "statusLine": { "type": "command", "command": "pwsh -NoProfile -File \"C:/Users/<user>/coding-buddy-dashboard/tools/statusline.ps1\"" }
   ```

   Only the terminal version of Claude Code (CLI) runs the status line. The desktop app does not. One reading is enough: the dashboard remembers the weekly reset time and a budget per window from it (see [Plan gauges](#plan-gauges)). If you work in the desktop app, start one short CLI session to get the first reading, and again now and then to recalibrate:

   ```powershell
   claude "hi"
   ```

   After the first reply, check that `data\ratelimits.json` exists. `data\` is git-ignored, so the readings stay on this computer.

   To get readings automatically, first trust the folder of the hidden session (accept the question, then close the session), and then register the plan reading task. Run both in the dashboard folder:

   ```powershell
   New-Item -ItemType Directory -Force .plan-reading | Out-Null
   Push-Location .plan-reading; claude --model haiku --no-chrome "hi"; Pop-Location
   ```

   ```powershell
   pwsh -File .\tools\Register-PlanReadingTask.ps1 -Start
   ```

   Every hour (`-EveryMinutes` to change it) it starts a hidden `claude --model haiku` session (every model gets the plan reading, and Haiku costs the least), waits up to 30 s for a new reading, then closes it. It also closes any process started during the run that has the task's prompt text in its command line, in case a session left the process tree (for example when Windows Terminal takes over a console started by hand). An hour with no Claude Code use since the last run is skipped, so the task does not start a 5-hour window by itself or spend quota while you are away. Each run that goes ahead uses a little quota. The session starts in `.plan-reading`. The folder is git-ignored and inside this folder. Claude Code asks "Do you trust this folder?" for it even when you trust the repo folder, and a hidden session cannot answer. That is what the first command above is for. Use the same path spelling as the task (trust seems to be stored per path as typed, so the same folder spelled with different upper and lower case can count as two folders). The `stuck` message prints the exact command. Its transcripts get their own project, and the dashboard hides them from sessions, reports and the live list. Their value is not in the window gauges either; at Haiku prices that is under a cent per run. The task runs only while you are logged on, because it uses your Claude Code login. It never reads the credentials. Results are in `data\plan-reading.log`. To remove the task, run it with `-Unregister`. Both tasks start through `conhost.exe --headless`, and so does the hidden session itself, so no window opens, also with Windows Terminal as the default terminal. Each run logs `updated`, `unchanged` (the session ran, same %), `stuck` or `skipped`. A run is `stuck` when the hidden session sends no prompt, because it waits at a startup prompt nobody can answer (folder trust, a new dialog after an update, or a login). After two stuck runs in a row, the weekly gauge shows "Plan reading stuck since …". To see and answer the prompt, run `claude --model haiku --no-chrome "hi"` once in a terminal in the `.plan-reading` folder (the same folder and model as the task). The next good run clears the warning.

   Each run also runs `claude -p /usage` (a local command, no model call) in the same folder. The status line gets only the all-models windows, but `/usage` also lists per-model weekly limits, such as `Current week (Fable): 45% used`. The run writes those lines to `data\ratelimits-models.json`, and the dashboard shows one more gauge for each, for example "Fable weekly". That gauge shows the plan's % at the time of the reading, and the value of that model's steps on this computer in the window. Use since the reading is shown as "+$… since" and is not added to the %. A window whose reset has passed shows "reset since the last reading" until the next run. The parser depends on the `/usage` text. If Claude Code changes that text, the log shows `per model: no reading from /usage`, and the gauge keeps the last reading. Use `-UsageCommand ''` to turn this step off.

6. Optional: put personal settings (port, budgets, weekly reset time) in `config.local.json`. It uses the same keys as `config.json` and git ignores it. Budgets and the reset time here are only used until the first status line reading. Restart the dashboard after a change.

7. Optional, recommended: block the port in Windows Firewall, with `pwsh -File .\Setup.ps1 -Firewall` or by hand. See [Close the port to the network](#close-the-port-to-the-network).

8. Optional: let Claude Code check its own pace before a big job. With the readings from step 5, Claude can see how much of the weekly limit is used, and ask before it starts something expensive. Paste this into your own `~/.claude/CLAUDE.md` and put the dashboard folder from step 2 in place of `<dashboard folder>`:

   ```markdown
   <!-- Optional: pace check from the Coding Buddy Dashboard (setup step 8). Remove both lines to turn it off. -->
   - Before you start work that will use a lot of the plan, read `<dashboard folder>\data\ratelimits.json`. The week starts 7 days before `sevenDay.resetsAt` (Unix ms). If `sevenDay.usedPct` is clearly higher than the part of the week that has passed, show me both numbers and wait for my answer.
   - No file, or a `capturedAt` from several hours ago: say that the reading is missing or old, and continue. Read only this file, not the dashboard's API.
   ```

   `ratelimits.json` holds the latest reading: `capturedAt`, and `fiveHour` and `sevenDay`, each with `usedPct` (0 to 100) and `resetsAt`. All times are Unix ms. Claude reads only this file, never the access token. `ratelimits-history.jsonl` in the same folder has one line per earlier reading, so you can also compare the % before and after a task.

9. Optional, for a computer with more than one user: serve the dashboard over HTTPS, with `pwsh -File .\Setup.ps1 -Https`. It needs administrator rights once. See [HTTPS](#https).

After that, open the dashboard signed in. The scheduled task starts it without a browser, so use:

```powershell
pwsh -File .\tools\Open-Dashboard.ps1
```

It opens `http://localhost:8787/` with the token in the link, without printing the token. The page keeps the token, so after that a bookmark to `http://localhost:8787/` is enough in that browser. Run it again for each new browser or profile, and after a token rotation. With HTTPS on, the address is `https://localhost:8787/`.

To pick the browser, add `-Browser edge`, `chrome`, `firefox`, `waterfox`, or the full path to a browser's `.exe` (for any other browser). To make a browser the default for this script and for `Start-Dashboard.ps1`, set `"browser"` in `config.local.json`, for example `"browser": "waterfox"`. Empty or `default` uses the system default browser.

### Run it by hand

```powershell
pwsh -File .\Start-Dashboard.ps1
```

| Option | Effect |
|---|---|
| `-Port 8790` | Use another port |
| `-NoBrowser` | Do not open the browser |
| `-Rebuild` | Delete the derived store and ingest all transcripts again. **The counts of transcripts that Claude Code has already deleted are lost for good**: copy `data\` first if you want to keep them |

Only one instance can run per data directory. Stop the scheduled one first (`pwsh -File .\tools\Register-StartupTask.ps1 -Stop`) before you start the dashboard by hand.

### Manage the scheduled task

| Action | Command |
|---|---|
| Restart (for example after `git pull` or a config change) | `pwsh -File .\tools\Register-StartupTask.ps1 -Restart` |
| Stop | `pwsh -File .\tools\Register-StartupTask.ps1 -Stop` |
| Start again | `Start-ScheduledTask "Coding Buddy Dashboard ($env:USERNAME)"` |
| Show status | `Get-ScheduledTask "Coding Buddy Dashboard ($env:USERNAME)" \| Get-ScheduledTaskInfo` |
| Remove | `pwsh -File .\tools\Register-StartupTask.ps1 -Unregister` |

A task from version 1.0.1 or older has the name without the user name: `Coding Buddy Dashboard`. The scripts find either name.

The task runs `Start-Dashboard.ps1 -NoBrowser` with no window (headless console), 30 s after logon, with no time limit, also on battery. `Stop-ScheduledTask` alone does not stop the dashboard: the `pwsh` behind the headless console keeps running, and a new start then exits because the old one still holds the instance lock. `-Stop` and `-Restart` stop that `pwsh` process itself (the one whose command line runs this folder's `Start-Dashboard.ps1`).

### Update

```powershell
git -C "$HOME\coding-buddy-dashboard" pull
pwsh -File "$HOME\coding-buddy-dashboard\tools\Register-StartupTask.ps1" -Restart
```

The derived store in `data\` stays. If you start the dashboard by hand, press Ctrl+C and start it again instead of the second command. For an update from a zip, see [`SETUP.md`](SETUP.md#update).

### Uninstall

Skip the steps for parts you did not set up.

1. Stop the dashboard, and remove the scheduled tasks and the `statusLine` entry in `~/.claude/settings.json`:

   ```powershell
   pwsh -File .\Setup.ps1 -Uninstall
   ```

   With HTTPS on, this also removes the certificate, its binding to the port and the reservation (see [HTTPS](#https)). Windows asks for administrator rights for that.

2. Remove the pace check lines from `~/.claude/CLAUDE.md`, and any `settings.json.bak-…` files in `~/.claude` that `Setup.ps1` made before version 1.0.2 (they hold everything that `settings.json` held, also keys in `env`; `Setup.ps1 -Check` lists them).
3. Remove the firewall rule (see [Close the port to the network](#close-the-port-to-the-network)).
4. In the browser, clear the site data for `localhost:8787` (access token, pins, incognito names, panel sizes).
5. Delete the dashboard folder. It holds the store (`data\`), so this also deletes the counts. If you set another `dataDir`, delete that folder too.
6. The plan reading task leaves small transcripts in `~/.claude/projects`, in the folder whose name ends in `--plan-reading`. You can delete that folder.

### Troubleshooting

- **The page says "Not signed in".** Run `pwsh -File .\tools\Open-Dashboard.ps1` (add `-Browser <name>` for another browser). This happens in a new browser or browser profile, or after you clear site data.
- **"Another dashboard already uses …"** An instance already runs for this data directory, usually the scheduled task. Stop it first with `pwsh -File .\tools\Register-StartupTask.ps1 -Stop`.
- **The port is in use.** Run `pwsh -File .\Setup.ps1 -Port 8790` with a free port. It saves the port in `config.local.json` and restarts the dashboard if the logon task runs it. Then change the port in the firewall rule too, if you made one. The browser keeps pins, incognito names and panel sizes per port, so they start empty. With HTTPS on, Windows asks for administrator rights again: the certificate binding and the reservation move to the new port.
- **"HTTPS is on in config.local.json, but …"** The dashboard does not start, because a part that `Setup.ps1 -Https` made is gone or was changed. Run `pwsh -File .\Setup.ps1 -Https` to repair it. `Setup.ps1 -Check` names the part.
- **The browser warns about the certificate.** Do not continue to the page. Run `pwsh -File .\Setup.ps1 -Check`. For Firefox, see [HTTPS](#https).
- **Nothing happens at logon.** Check `Get-ScheduledTaskInfo` for `LastTaskResult`. Run the script by hand to see the error.

### How the store is kept current

The first start reads all transcripts. On a large history (hundreds of MB) that takes a few seconds. After that, only new lines are read: every 2.5 s while the page is open, and every `backgroundScanMinutes` (default 5) while no page is open. So the store keeps counting sessions whose transcripts Claude Code later deletes, as long as the dashboard runs.

## What it shows

**Live**
- 5-hour and weekly gauges. Each window's estimated value against your budget (see below).
- Sessions. Live sessions come from `~/.claude/sessions/<pid>.json` (only running processes), and the 30 latest sessions that ended in the last 7 days are listed too. For each session: status, model, output tokens/min, total tokens, estimated value and context size.
- Resizable panels. Drag the gap between Sessions and the right column, between Changes and Activity, or above the bottom row (or focus the handle and use the arrow keys). A double-click resets it. Sizes are kept per browser; windows narrower than 1100 px have no handles.
- Pinned sessions. "Pin" on a card keeps the session in the live list after it ends, with no time limit. If the chat goes on in a new transcript, the pin follows it. Pins are kept per browser.
- Incognito sessions. Click a session, then "Incognito", to show it under your own name, project, folder, description and amount (an empty amount or folder is hidden). Untick a field to show its real value; "Show the real amount in reports" keeps the amount hidden only in the live view. It covers the chat and its forks on the cards, in the session panel, in the prompt cache list and in the reports. The diff, activity feed and edited files leave them out completely. "Also hide the real project" removes the project's rows from the reports, and its files and diffs, also for other sessions in it. Totals still include the session. The real data stays in the store and in the API; the page masks it, per browser. It is for screen sharing, not access control: anyone with the access token gets the real data.
- Forks and continued chats. A fork's transcript starts with a copy of its main session's history, and a chat that goes on in a new transcript (after a move to another folder, or when its context ran out) repeats the end of the old one. The dashboard finds that copy once per transcript and links the two; a fork with no copy is matched by its "<title> (fork)" name in the same project. It is a fork when both transcripts were used side by side, else a continuation. A fork keeps its own card with "fork of …" while it runs or is pinned; once ended, it folds into its main session's card ("+2 forks"). An ended older transcript folds into the card of the newest chat that continues it ("2 transcripts"), unless the older one is still running. In reports, forks and continued chats count as one session with their main session, and the session panel lists the links. Copied messages count once either way.
- `git diff` for the selected session's working directory (read-only: `GIT_OPTIONAL_LOCKS=0`, no prompts, no hooks, no remote transports, network paths skipped). Set `diffEnabled: false` to turn it off.
- Activity feed: prompts, replies and tool calls from the last 2 hours of the active sessions. The feed text is read from the transcript tail on each request and is never stored. Common secret formats are masked. Set `feedShowText: false` to show only the event types.
- Token heat (output tokens/min), files touched today, and today's totals.

**Report**
- One period, or two periods split at a point in time (for example "this week vs last week").
- Raw tokens, weighted units and estimated value, each split into cache read / cache write / uncached input / output. Also sessions, steps, active hours, prompts, tool calls, lines changed, compactions and rates. Breakdowns by day, model, project and tool.
- **Export HTML** writes a self-contained file with no scripts and a CSP that blocks all loading. It names your projects and the sessions in the report (their titles, up to 50), but leaves out the full folder paths. Read it before you share it.

## Numbers and how they are made

- **Steps** are API responses. Claude Code writes one transcript line per content block, so the lines are deduplicated on `message.id` + `requestId`.
- **Value** = tokens × list price from `pricing.json`. Cache writes are split into 5-minute and 1-hour writes, and fast mode is priced as such. This is what the usage would cost on the API. It is not your subscription bill. Update `pricing.json` when prices change.
- **Weighted units** use the price ratios uncached input 1, cache write 1.25 (5 min) or 2 (1 h), cache read 0.1, output 5.
- **Active hours**: per session, the sum of the gaps between steps that are no longer than `activeGapMinutes`.
- **5-hour window**: opens at the first step after the previous window ended, rounded down to the full hour.
- **Weekly window**: repeats every 7 days from `weeklyResetAnchorUtc`.

## Plan gauges

### Real readings from the status line

The Claude Code CLI sends the plan's own 5-hour and weekly percentages to a status line command (on a subscription, after the first reply in a session). The desktop app does not run status line commands. `tools/statusline.ps1` writes the percentages to `data/ratelimits.json` and prints a short status line. Each new reading also goes to `data/ratelimits-history.jsonl`, one JSON line with the same fields (`capturedAt`, `fiveHour`, `sevenDay`; `usedPct`, `resetsAt` and the window's own `capturedAt`, which stays at the time of a kept older reading; times in Unix ms), so the % at a past time can be looked up later. Past about 4 MB the older half is dropped. It makes no network calls and reads no credentials. Setup: step 5 above.

With a current reading, a gauge uses the plan's window bounds and its %, plus the value used since the reading. The budget for that part comes from the reading: value in the window up to the reading divided by the % reported. Readings under 5 % are too coarse for a budget.

The dashboard keeps what a reading taught it in `data/plan-memory.json`:

- **Weekly reset time.** The weekly window resets at the same time every week, so one reading fixes it. It wins over `weeklyResetAnchorUtc`.
- **Weekly budget.** The last budget from a reading of 5 % or more. A newer good reading replaces it.
- **5-hour budget.** The median of the budgets from the last 20 windows, one per window (the last reading of 5 % or more in that window). One window with much use elsewhere then cannot take over.

When the reading is out of date (window reset, no CLI session since), the gauge shows an estimate, marked with `~`, at the remembered budget. The 5-hour window has no fixed start: it opens with your first message after the previous window ended, and the dashboard follows that from the transcripts.

The plan's % counts all use of your account, but the dashboard sees only Claude Code on this computer. So the budget from a reading builds in how your use was split at that time, and the estimate is right only while the split stays the same. A new reading corrects it.

This shows most in the 5-hour window: a long chat on claude.ai or the phone can fill most of a window that this computer barely touched. If the use since a reading would take a gauge over 100 % while the plan reported less, the gauge shows the reading with a `+` and the value since it (for example "40%+" and "40% at 14:00, +$2.50 since") until the next reading.

### Fable weight

The plan uses its limits faster for Fable models than for others. The plan's Fable page gives no factor. The default here, 2.5 times per list-price dollar, is an estimate from plan readings, not an official number, and it can differ for your plan. So in the % math (the budget from a reading, the use since it, and the estimates) a Fable step counts `fableWeight` times its list value. Budgets are then in these weighted dollars. The gauges still show the plain list value. When Fable is in the window (or a plan rate applies, see below), the budget is in the tooltip with the weighted value, and not next to the value. To change the factor, set `fableWeight` in `config.local.json` (above 0, up to 20). Budgets in `plan-memory.json` that were learned with another weight are dropped, and the next reading of 5 % or more learns them again. Until then, a gauge shows the plan's % with no projection.

### Excluded sessions

Some sessions on this computer may not count towards this account's plan, for example because they were billed to an API key. Counted here, they would make the budgets too high and move the gauges, although the plan did not change. Nothing in a transcript shows this, so you list them yourself: a text file with one session ID per line, and its path in `config.local.json`:

```json
{
  "excludedSessionsPath": "~\\my-excluded-sessions.txt",
  "excludedSessionsLabel": "Excluded"
}
```

The option is off by default. The dashboard only reads the file, and reads it again when it changes. Listed sessions are left out of the 5-hour, weekly and per-model gauges. All other totals and the reports still include them. Ended ones are in a closed list of their own under the ended sessions, with the label as its heading. Untitled ones are named from the first line of their first prompt, unless `feedShowText` is off. These names are not stored, and known secret formats are masked in them as in the feed.

A listed ID stays left out as long as it is in the file, also when you resume that session later.

### Plan rates (promotions)

During a promotion the plan can count use at another rate, for example half. Counted at the usual rate, that use would make the learned budgets too high: during the promotion and for some time after it, until the 5-hour median and the weekly budget have only windows without it. Set the promotion's time range and rate in `config.local.json`:

```json
{
  "planRates": [
    { "from": "2027-03-01T18:00:00Z", "to": "2027-03-08T18:00:00Z", "rate": 0.5 }
  ]
}
```

Times are ISO; a time without an offset is UTC. `rate` is above 0 and at most 10; 0.5 means use counts half. A range that overlaps an earlier one is left out. In the % math, a step in a range counts its weighted value (Fable weight included) times the rate. The gauges still show the plain list value, and the tooltip names the rate and when it ends. Budgets in `plan-memory.json` that a changed range reaches into are dropped: the weekly budget, and the 5-hour windows that ended after the earliest changed range started. The next reading learns them again. A range that has not started yet changes nothing that was learned. Keep a range in the config after it has ended: removing it counts that time at the usual rate again and drops the budgets learned since it started.

### Limit resets

Some plans offer a one-time reset that clears the 5-hour and weekly use, Fable included, but keeps the reset times. Counted from the start of the window, the use before the reset would go against a much lower %, and the learned budget would be far too high until the window resets. So the dashboard needs to know when it happened.

Within one weekly window the plan's % only goes up, so a % that fell means a reset. The status line cannot show that: it never takes a lower % in the same window, because an idle session repeats its old reading. The scheduled plan reading job (`tools/Update-PlanReading.ps1`) can: it also keeps the `Current week (all models)` line of `/usage`, which is fresh on every run. When that % is 3 points or more below the status line's for the same window, a note shows next to the gauges, for example "Weekly % fell from 60% to 5%. Limit reset used?". **Record reset…** asks for the time (HH:MM), between the two readings. The suggested time is where the use since then matches the new % at the learned budget. **Not a reset** hides the note for that drop, in this browser only (local storage). So the note comes with the first job run after the reset, at most an hour later if Claude Code was in use; until then, the gauges show the old %. A newer `/usage` weekly reading that is not lower is used as the weekly reading too.

The page lists the recorded resets of the last 7 days, each with an **undo** link. A window that holds a recorded reset counts its value from the reset on, for the budgets and for the gauges, and the lower `/usage` % becomes the weekly reading. When you record or remove a reset, the 5-hour budgets learned for windows that hold that time are dropped, except the current one, which the current reading learns again. Until the next 5-hour reading, the 5-hour gauge shows the use since the reset at the learned budget, marked with `~`, and a per-model gauge shows 0 % until the next `/usage` run. The resets are kept in `data/plan-resets.json` for 30 days (at most 50); a new one can be at most 7 days old, the length of the longest window. This is the only thing the page writes on the server: a `POST` to `/api/plan-reset` with the token.

### Budgets (fallback before the first reading)

Before the first reading the dashboard can estimate from a budget you set: the value used in the window divided by the budget.

To calibrate:
1. In the Claude app, open the usage card. Note the weekly % used, the reset time and the 5-hour % used.
2. Read the window values on the dashboard, or in the Report view for the same period.
3. Set the budget to the window value divided by the % used, in `config.local.json`. Budgets are in weighted dollars: if the window has Fable use, take the weighted value from the gauge tooltip, not the plain value (see Fable weight).

```json
{
  "weeklyResetAnchorUtc": "2026-01-04T00:00:00Z",
  "fiveHourBudgetUsd": 100,
  "weeklyBudgetUsd": 1000
}
```

Calibrate again now and then. Usage outside Claude Code (for example claude.ai chat on a shared plan) counts against the plan but is not in the transcripts.

## Files

| Path | Content |
|---|---|
| `config.json` | Shared defaults |
| `config.local.json` | Your overrides (git-ignored) |
| `pricing.json` | List prices per model |
| `data/` | Derived store: `steps.tsv`, `events.tsv`, `sessions.json`, `state.json`, `ratelimits.json` and `plan-memory.json` (plan readings, and the plan rate ranges the budgets were learned with), `ratelimits-history.jsonl` (every reading, one JSON line each, up to about 4 MB), `ratelimits-models.json` (per-model and all-models weekly limits from `/usage`), `plan-resets.json` (recorded limit resets; a damaged one is kept as `plan-resets.json.bad`), `plan-reading.json` and `plan-reading.log` (plan reading task), and the access `token` (git-ignored, private ACL) |
| `Setup.ps1`, `SETUP.md` | Setup, check and uninstall; the steps for people and agents |
| `tools/Start-Demo.ps1` | Runs the dashboard on made-up data (needs Git) |
| `tools/Instance.ps1` | The one-dashboard-per-data-folder lock, shared by the start, setup and open scripts |
| `src/` | C# core (ingest, analytics, server) and `Load-Core.ps1` |
| `www/` | UI (vanilla JS, inline SVG charts) |
| `tests/Run-Tests.ps1` | Test suite on synthetic fixtures |
| `tools/Test-NoEgress.ps1` | Checks for external URLs and connections |
| `tools/Register-StartupTask.ps1` | Registers or removes the logon task; `-Stop` and `-Restart` stop or restart the dashboard |
| `tools/Open-Dashboard.ps1` | Opens the dashboard signed in, in the browser you pick |
| `tools/Browser.ps1` | Browser lookup shared by the start and open scripts |
| `tools/Https.ps1` | The optional HTTPS: the command that runs as administrator, and the check of its parts (used by `Setup.ps1` and `Start-Dashboard.ps1`) |
| `tools/statusline.ps1` | Status line command that records the plan percentages |
| `tools/Folder-Access.ps1` | Finds and removes the access of other accounts to this folder (used by `Setup.ps1`) |
| `tools/Update-PlanReading.ps1` | Gets a plan reading from a short hidden CLI session |
| `tools/Register-PlanReadingTask.ps1` | Registers or removes the hourly plan reading task |
| `.plan-reading/` | Working folder of the hidden plan reading session (git-ignored) |
| `tools/Lint.ps1` | Runs PSScriptAnalyzer and ESLint (settings in the repo root) |

The store keeps token counts, timestamps, model names, project paths, tool names and edited file paths. For each session it also keeps the title, the Git branch, the path of the transcript and the links to forks and continued chats. It does not keep prompt or reply text, but a title can say what a session was about. Claude Code deletes transcripts after 30 days by default (`cleanupPeriodDays`), but the derived store keeps its counts after that.

## What it reads and writes

| | What |
|---|---|
| Reads | Transcripts in `~/.claude/projects`, the live session files in `~/.claude/sessions`, and the Git repositories your sessions work in (read-only, for the diff panel). Your excluded sessions list, if you set one |
| Writes | `data\` (or your `dataDir`). In the browser: local storage for `localhost:8787` |
| Writes, only if you set it up | `.plan-reading\`, the transcripts of the plan reading sessions in `~/.claude/projects`, two scheduled tasks, the `statusLine` entry in `~/.claude/settings.json` (no other entry is changed, and no copy of the file is made). With `-Firewall`: one Windows Firewall rule. With `-ProtectFolder`: the permissions and owner of the dashboard folder and its files. With `-Https`: one certificate in the computer's personal store and in its trusted roots, one certificate binding and one address reservation in Windows (http.sys) |

It does not read your Claude login. Only `Setup.ps1` changes your Claude Code settings, and only the `statusLine` entry. It saves the port, and the HTTPS setting with the certificate's thumbprint, in the dashboard's own `config.local.json`.

## Privacy checks

```powershell
pwsh -File .\tools\Test-NoEgress.ps1 -Watch 30
```

- HTTP (or HTTPS, see [HTTPS](#https)) is served through http.sys for the host name `localhost` only. http.sys holds the TCP port on all interfaces, so the port answers on the LAN too: a request with any other `Host` gets 400 from http.sys, and a remote client that sends `Host: localhost` reaches the dashboard and gets 403 (non-loopback client). The dashboard also rejects a foreign `Host` header with 403, which covers DNS rebinding. Do not open the port in the firewall or forward it through SSH or a reverse proxy: a forwarded request arrives from loopback and only the token protects it then.
- `/api/*` needs a secret token in an `X-Dash-Token` header. The start script opens `http://localhost:<port>/#t=<token>`; the fragment never goes to a server, and the page keeps the token in local storage, which is scoped to this port. There is no cookie, because browsers send cookies to every localhost port. Other users on a shared machine (RDS, jump host) and other local processes without the token get 401. With plain HTTP there is one gap on a shared machine: while the dashboard does not run, another user can listen on its port, and an open dashboard tab or a bookmark then gives that user the token. `Setup.ps1 -Https` closes the gap (see [HTTPS](#https)). Without it, close the dashboard tabs before you stop the dashboard, or get a new token afterwards: stop the dashboard, delete `data\token`, start it, and run `tools\Open-Dashboard.ps1`. The token is in `data/token`.
- A request that names an `Origin` other than the dashboard's own address gets 403.
- The API is read-only except `/api/plan-reset`, which records a limit reset (see Limit resets). It takes only `POST` with the token header; a form or a page on another port cannot send that header without a CORS preflight, which the server does not answer.
- `data/` gets a private ACL (your user, SYSTEM and Administrators) at start-up, because the store holds the access token, project paths and file names. This replaces all permissions of the folder and of the files in it, also when you point `dataDir` to a folder of your own: use one that holds nothing else. If that fails, the dashboard does not start. A token that another account owned or could read is replaced, so you sign in again with `tools\Open-Dashboard.ps1`.
- Only one dashboard can run per data directory (named mutex).
- Every response has a CSP with `connect-src 'self'` and `default-src 'none'`, so the page cannot load or send anything off-host.
- The server code opens no outbound sockets. The only child process it starts is local `git` (`rev-parse`, `diff`, `ls-files`, `config --get-regexp`), and none of those commands touch a remote. `Test-NoEgress.ps1 -Watch` checks this at runtime (it looks once a second, so it can miss a very short connection). For a repository whose Git config includes other files or names a network path, the dashboard runs no `git diff` at all.
- The optional plan reading task (`tools/Update-PlanReading.ps1`) is separate from the server and does reach the network: it starts a hidden Claude Code session (Haiku) with a one-line prompt, which goes to Anthropic and uses a little plan quota. It skips the run when there was no Claude Code activity since the last one. It reads no credentials itself; Claude Code uses its own login. Leave the task unregistered (or run `Register-PlanReadingTask.ps1 -Unregister`) to keep the setup fully offline.

### HTTPS

A port on `localhost` has no owner. While the dashboard does not run, another Windows account on the same computer can listen on its port. A dashboard tab that is still open then sends that program the access token, and a page from that program can read the token in the browser's storage. With HTTPS, the browser can tell the dashboard from such a program. This is for computers with more than one user. It is safe on every computer, and it is optional.

```powershell
pwsh -File .\Setup.ps1 -Https
```

Setup without switches asks about it. It needs administrator rights once: Windows asks for them. When it cannot ask, setup prints the command for you to run as administrator; then run `Setup.ps1 -Https` again. The part that runs as administrator is a fixed text with three values in it (the port, your account's SID, and the old certificate's thumbprint). It runs no file from the dashboard folder. It does this:

- It makes a certificate for the name `localhost` only, valid for five years, with the subject `CN=Coding Buddy Dashboard localhost`. The certificate is for servers only and cannot sign other certificates. Its private key is in the computer's personal certificate store (`Cert:\LocalMachine\My`), where only SYSTEM and Administrators can use it, and it cannot be exported.
- It adds the certificate, without the key, to the computer's trusted roots (`Cert:\LocalMachine\Root`), so Windows and the browsers accept it. It proves the name `localhost` and no other name.
- It binds the certificate to the dashboard's port in http.sys (`netsh http add sslcert`), and reserves `https://localhost:<port>/` for your account (`netsh http add urlacl`). So the dashboard can listen there without administrator rights, and other accounts cannot.

What changes for you:

- The dashboard serves `https://localhost:<port>/` only. Bookmarks to `http://` stop working.
- The access token is replaced, because the old one is in the browser's storage for the `http://` address. Sign in once with `pwsh -File .\tools\Open-Dashboard.ps1`.
- Before each start, the dashboard checks that the port has the certificate that setup saved (the thumbprint is in `config.local.json`), that Windows trusts it, and that the address is reserved for you alone. If not, it does not start, and names the command that repairs it.
- `Setup.ps1 -Port <number>` asks for administrator rights again, and moves the binding and the reservation to the new port.
- `Setup.ps1 -Check` tells you 30 days before the certificate expires. `Setup.ps1 -Https` then makes a new one and removes the old one.

Browsers: Edge, Chrome and other Chromium browsers use the certificate store of Windows, so they accept the certificate. Firefox has its own store. It reads the Windows store only when its setting `security.enterprise_roots.enabled` is on (in `about:config`). If Firefox shows a warning for the dashboard, turn that setting on. Do not add an exception for the page.

If a browser warns about the certificate of `https://localhost:<port>/`, do not continue: another program can be on the port. Run `Setup.ps1 -Check`.

To undo it, run `pwsh -File .\Setup.ps1 -Uninstall`. It removes the binding, the reservation and the certificate from both stores, and the dashboard uses plain HTTP again. This needs administrator rights too. When setup cannot ask for them, it prints the command and says what is left. Setup removes only what it made: a binding with its own application id, a reservation for your account alone, and a certificate with the saved thumbprint and its own subject.

The demo (`tools\Start-Demo.ps1`) always uses plain HTTP.

### Close the port to the network

http.sys holds the port on all network interfaces, not only on 127.0.0.1. Windows Firewall blocks inbound traffic by default, but some built-in Windows rules allow inbound TCP to the System process on any port (for example "WFD Driver-only (TCP-In)" for Wi-Fi Direct). http.sys runs as System, so a computer on the same network can possibly open a connection to the port. It cannot read anything: http.sys answers 400, the dashboard answers 403, and the API also needs the token. To close the port fully, add a block rule. A block rule overrides all allow rules, and Windows Firewall does not filter loopback traffic, so the dashboard still works in your browser.

Run in an elevated PowerShell (change 8787 if you use another port):

```powershell
New-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound' -Direction Inbound -Protocol TCP -LocalPort 8787 -Action Block
```

To check it, run `Get-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound'`. To remove it, run `Remove-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound'` (elevated). On a managed PC, a GPO or Intune policy can ignore local rules. Check `(Get-NetFirewallProfile -PolicyStore ActiveStore).AllowLocalFirewallRules`: it must be `True` (or not set).

## Tests

```powershell
pwsh -NoProfile -File .\tests\Run-Tests.ps1
```

GitHub runs the tests and the linters on every push to `main` and on every pull request (`.github/workflows/tests.yml`). A maintainer starts the run for a pull request from outside.

## Lint

```powershell
pwsh -NoProfile -File .\tools\Lint.ps1
```

This runs PSScriptAnalyzer on the PowerShell scripts and ESLint on `www/`. The rules are in `PSScriptAnalyzerSettings.psd1` and `eslint.config.mjs`. The script exits with 1 when a linter finds a problem or is not installed. The C# core has no separate linter, because `Add-Type` compiles it on each start and test run. To install the linters:

```powershell
Install-Module PSScriptAnalyzer -Scope CurrentUser
```

```powershell
npm install -g eslint
```

## Security

To report a security problem in private, see [`SECURITY.md`](SECURITY.md).

## License

GNU General Public License, version 3 or (at your option) any later version (`GPL-3.0-or-later`). The full text is in [`LICENSE`](LICENSE).
