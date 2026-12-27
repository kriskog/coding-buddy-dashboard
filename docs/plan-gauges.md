# Plan gauges

[Back to the README](../README.md).


## Real readings from /usage and the status line

The plan reading task ([setup step 5](manual-setup.md#setup-by-hand)) runs Claude Code's `/usage` command every hour. It writes the 5-hour and weekly percentages to `data/ratelimits.json`, and the weekly limits per model to `data/ratelimits-models.json`.

The Claude Code CLI also sends the plan's own 5-hour and weekly percentages to a status line command (on a subscription, after the first reply in a session). The desktop app does not run status line commands. `tools/statusline.ps1` writes the percentages to the same `data/ratelimits.json` and prints a short status line. Each new reading also goes to `data/ratelimits-history.jsonl`, one JSON line with the same fields (`capturedAt`, `fiveHour`, `sevenDay`; `usedPct`, `resetsAt` and the window's own `capturedAt`, which stays at the time of a kept older reading; times in Unix ms), so the % at a past time can be looked up later. Past about 4 MB the older half is dropped. The status line script makes no network calls and reads no credentials.

The two sources mix like this, for the 5-hour window and the week separately (the code is in `tools/lib/Plan-Reading.ps1`):

- A later window replaces an earlier one. Two reset times at most 90 minutes apart are the same window, because `/usage` prints the time as text. The stored reset time stays, as it can be the exact one from the status line.
- In the same window, the status line only raises the %. An idle session repeats its old reading, so a lower % from it means nothing.
- In the same window, a `/usage` % less than 1 point from the stored one agrees with it. The stored % stays, because the status line can give decimals and `/usage` gives whole percentages. Only the time of the reading is renewed, with no new line in the history.
- Any other `/usage` % replaces the stored one, also a lower one. `/usage` is fresh on every run, so a % that fell is a limit reset (see [Limit resets](#limit-resets)). After a fall, a status line % up to the one before the fall can be an old one, so it is not used until the window ends or `/usage` passes that %.
- A line of `/usage` that cannot be read changes nothing.

The weekly limits per model come only from `/usage`, and each gets its own gauge, for example "Fable weekly". That gauge shows the plan's % at the time of the reading, and the value of that model's steps on this computer in the window. Use since the reading is shown as "+$… since" and is not added to the %. From a reading of 5 % or more, the gauge also shows about what the whole limit is worth at list prices, marked with `~`. It does not while a limit reset is not recorded (see below). Use of that model outside Claude Code on this computer makes that amount too low. A window whose reset has passed shows "reset since the last reading" until the next run.

With a current reading, a gauge uses the plan's window bounds and its %, plus the value used since the reading. The budget for that part comes from the reading: value in the window up to the reading divided by the % reported. Readings under 5 % are too coarse for a budget.

The dashboard keeps what a reading taught it in `data/plan-memory.json`:

- **Weekly reset time.** The weekly window resets at the same time every week, so one reading fixes it. It wins over `weeklyResetAnchorUtc`.
- **Weekly budget.** The last budget from a reading of 5 % or more. A newer good reading replaces it.
- **5-hour budget.** The median of the budgets from the last 20 windows, one per window (the last reading of 5 % or more in that window). One window with much use elsewhere then cannot take over.

When the reading is out of date (window reset, no reading since), the gauge shows an estimate, marked with `~`, at the remembered budget. The 5-hour window has no fixed start: it opens with your first message after the previous window ended, and the dashboard follows that from the transcripts.

The plan's % counts all use of your account, but the dashboard sees only Claude Code on this computer. So the budget from a reading builds in how your use was split at that time, and the estimate is right only while the split stays the same. A new reading corrects it.

This shows most in the 5-hour window: a long chat on claude.ai or the phone can fill most of a window that this computer barely touched. If the use since a reading would take a gauge over 100 % while the plan reported less, the gauge shows the reading with a `+` and the value since it (for example "40%+" and "40% at 14:00, +$2.50 since") until the next reading.

## Fable weight

The plan uses its limits faster for Fable models than for others. The plan's Fable page gives no factor. The default here, 2.5 times per list-price dollar, is an estimate from plan readings, not an official number, and it can differ for your plan. So in the % math (the budget from a reading, the use since it, and the estimates) a Fable step counts `fableWeight` times its list value. Budgets are then in these weighted dollars. The gauges still show the plain list value. When Fable is in the window (or a plan rate applies, see below), the budget next to the value is converted to list prices and marked with `~`: about what the whole window is worth. That is the value so far, and the rest of the budget with the same share of Fable as so far, at the plan rates of the time that is left. So it moves when you use more or less Fable. The weighted value and budget are in the tooltip. To change the factor, set `fableWeight` in `config.local.json` (above 0, up to 20). Budgets in `plan-memory.json` that were learned with another weight are dropped, and the next reading of 5 % or more learns them again. Until then, a gauge shows the plan's % with no projection.

## Excluded sessions

Some sessions on this computer may not count towards this account's plan, for example because they were billed to an API key. Counted here, they would make the budgets too high and move the gauges, although the plan did not change. Nothing in a transcript shows this, so you list them yourself: a text file with one session ID per line, and its path in `config.local.json`:

```json
{
  "excludedSessionsPath": "~\\my-excluded-sessions.txt",
  "excludedSessionsLabel": "Excluded"
}
```

The option is off by default. The dashboard only reads the file, and reads it again when it changes. Listed sessions are left out of the 5-hour, weekly and per-model gauges. All other totals and the reports still include them. One that another session started is on that session's card while it runs, without its value. Ended ones are in a closed list of their own under the ended sessions, with the label as its heading.

When a session started some of them, its session panel says what is not included, for example "Excluded: 3 sessions, $5.50". Click **Include** there to count them in the numbers of the cards and the panel, as normal helpers. Ended ones then move from the closed list to the card of the session that started them. The choice is for all cards in this browser, and **Leave out** undoes it. It never changes the gauges.

When you change the list, the dashboard drops the 5-hour budgets of the windows in which a session that you added or removed was used, and the weekly budget. The next reading learns them again.

A listed ID stays left out as long as it is in the file, also when you resume that session later.

## Plan rates (promotions)

During a promotion the plan can count use at another rate, for example half. Counted at the usual rate, that use would make the learned budgets too high: during the promotion and for some time after it, until the 5-hour median and the weekly budget have only windows without it. Set the promotion's time range and rate in `config.local.json`:

```json
{
  "planRates": [
    { "from": "2027-03-01T18:00:00Z", "to": "2027-03-08T18:00:00Z", "rate": 0.5 }
  ]
}
```

Times are ISO; a time without an offset is UTC. `rate` is above 0 and at most 10; 0.5 means use counts half. A range that overlaps an earlier one is left out. In the % math, a step in a range counts its weighted value (Fable weight included) times the rate. The gauges still show the plain list value, and the tooltip names the rate and when it ends. Budgets in `plan-memory.json` that a changed range reaches into are dropped: the weekly budget, and the 5-hour windows that ended after the earliest changed range started. The next reading learns them again. A range that has not started yet changes nothing that was learned. Keep a range in the config after it has ended: removing it counts that time at the usual rate again and drops the budgets learned since it started.

## Limit resets

Some plans offer a one-time reset that clears the 5-hour and weekly use, Fable included, but keeps the reset times. Counted from the start of the window, the use before the reset would go against a much lower %, and the learned budget would be far too high until the window resets. So the dashboard needs to know when it happened.

Within one window the plan's % only goes up, so a % that fell means a reset. The status line cannot show that: it never takes a lower % in the same window, because an idle session repeats its old reading. The plan reading task can, because `/usage` is fresh on every run. It writes the lower % to `ratelimits.json`, and keeps the reading from before the fall as `before` in `ratelimits-models.json`. When the % fell by 3 points or more, a note shows next to the gauges, for example "Weekly % fell from 60% to 5%. Limit reset used?" (or "5-hour % fell", when only that window shows it). **Record reset…** asks for the time (HH:MM), between the two readings. The suggested time is where the use since then matches the new % at the learned budget. **Not a reset** hides the note for that drop, in this browser only (local storage). So the note comes with the first task run after the reset, at most an hour later. Until you record the reset, the gauges keep the old, higher %.

The page lists the recorded resets of the last 24 hours, each with an **undo** link. Older ones still count. A window that holds a recorded reset counts its value from the reset on, for the budgets and for the gauges, and the lower `/usage` % becomes the reading. When you record or remove a reset, the 5-hour budgets learned for windows that hold that time are dropped, except the current one, which the current reading learns again. If there is no reading after the reset yet, the 5-hour gauge shows the use since the reset at the learned budget, marked with `~`, and a per-model gauge shows 0 % until the next `/usage` run. The resets are kept in `data/plan-resets.json` for 30 days (at most 50); a new one can be at most 7 days old, the length of the longest window. This is the only thing the page writes on the server: a `POST` to `/api/plan-reset` with the token.

## Budgets (fallback before the first reading)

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
