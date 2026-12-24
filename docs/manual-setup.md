# Setup by hand, and running it

[Back to the README](../README.md). The short way is `pwsh -File .\Setup.ps1`; [`SETUP.md`](../SETUP.md) has those steps. This page does the same by hand and explains each part.

## Setup by hand

These steps do the same without `Setup.ps1`, and explain each part.

1. Install PowerShell 7, if you do not have it:

   ```powershell
   winget install --id Microsoft.PowerShell -e
   ```

   Install Git only if you clone the repository in step 2, or use [`gitDiffFolders`](features.md#changes-panel):

   ```powershell
   winget install --id Git.Git -e
   ```

2. Clone the repository to a folder you keep, or extract the zip of the latest release there (see [`SETUP.md`](../SETUP.md)). An example is `$HOME\coding-buddy-dashboard` (other accounts on the computer can change files in a new folder on `C:\`, and the scripts run as you). The scheduled task and the status line point to this folder, so do not move it later. In another place, run `pwsh -File .\Setup.ps1 -ProtectFolder` to let only you, SYSTEM and Administrators use the folder. It does not cover a parent folder that others can rename; `Setup.ps1 -Check` tells you about that.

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

5. Let the plan gauges show percentages. There are two sources, and you can use one or both: the plan reading task (every hour, whole percentages) and the status line (during terminal sessions, more exact). [Plan gauges](plan-gauges.md#plan-gauges) says how they mix.

   **The plan reading task.** Register it in the dashboard folder:

   ```powershell
   pwsh -File .\tools\Register-PlanReadingTask.ps1 -Start
   ```

   Every hour (`-EveryMinutes` to change it) it runs `claude --safe-mode --no-session-persistence -p /usage` and reads the 5-hour window, the week and the weekly limits per model (for example "Fable weekly") from the text. That takes some seconds. Claude Code uses its own login and asks Anthropic for the limits. No prompt goes to a model, no plan quota is used, no 5-hour window starts, no plugins or hooks run, and no transcript is written. So the task also runs when you did not use Claude Code: use on claude.ai or another computer moves the limits too. It never reads the credentials itself.

   The command runs in `.plan-reading`, an empty, git-ignored folder in the dashboard folder. The dashboard hides everything from that folder, so the run does not show in the live list. The task runs only while you are logged on. Both tasks start through `conhost.exe --headless`, so no window opens, also with Windows Terminal as the default terminal. To remove the task, run the script with `-Unregister`. To read at once, run `pwsh -File .\tools\Update-PlanReading.ps1`.

   Each run writes one result to `data\plan-reading.log`:

   | Result | Meaning |
   |---|---|
   | `updated` | A percentage or a window changed |
   | `unchanged` | The plan reports the same as the stored reading. Only the time of the reading is renewed |
   | `unreadable` | A limit line is missing or has another form. The log names the line. Nothing stored for that limit changes, and the lines that can be read are still used |
   | `failed` | The files in `data\` could not be written |

   A run that starts while another one is going prints `skipped`, and does not log it.

   After two `unreadable` runs in a row, the weekly gauge shows "Plan reading cannot read /usage since …". The next good run clears it. Causes: Claude Code is not signed in or offline, it is an old version without these options, or an update changed the text. To see what it prints, run this in PowerShell (Git Bash changes `/usage` to a path, and then it goes to a model as a prompt):

   ```powershell
   claude --safe-mode --no-session-persistence -p /usage
   ```

   **The status line.** Add it to `~/.claude/settings.json`. Use the folder from step 2:

   ```json
   "statusLine": { "type": "command", "command": "pwsh -NoProfile -File \"C:/Users/<user>/coding-buddy-dashboard/tools/statusline.ps1\"" }
   ```

   Only the terminal version of Claude Code (CLI) runs the status line. The desktop app does not. One reading is enough: the dashboard remembers the weekly reset time and a budget per window from it (see [Plan gauges](plan-gauges.md#plan-gauges)). If you work in the desktop app and do not use the plan reading task, start one short CLI session to get the first reading, and again now and then to recalibrate:

   ```powershell
   claude "hi"
   ```

   After the first reply, check that `data\ratelimits.json` exists. `data\` is git-ignored, so the readings stay on this computer.

6. Optional: put personal settings (port, budgets, weekly reset time) in `config.local.json`. It uses the same keys as `config.json` and git ignores it. In `claudeDir`, `~` is your home folder, and a relative path is relative to the dashboard folder. Budgets and the reset time here are only used until the first plan reading. Restart the dashboard after a change.

7. Optional, recommended: block the port in Windows Firewall, with `pwsh -File .\Setup.ps1 -Firewall` or by hand. See [Close the port to the network](privacy-and-security.md#close-the-port-to-the-network).

8. Optional: let Claude Code check its own pace before a big job. With the readings from step 5, Claude can see how much of the weekly limit is used, and ask before it starts something expensive. Paste this into your own `~/.claude/CLAUDE.md` and put the dashboard folder from step 2 in place of `<dashboard folder>`:

   ```markdown
   <!-- Optional: pace check from the Coding Buddy Dashboard (setup step 8). Remove both lines to turn it off. -->
   - Before you start work that will use a lot of the plan, read `<dashboard folder>\data\ratelimits.json`. The week starts 7 days before `sevenDay.resetsAt` (Unix ms). If `sevenDay.usedPct` is clearly higher than the part of the week that has passed, show me both numbers and wait for my answer.
   - No file, or a `capturedAt` from several hours ago: say that the reading is missing or old, and continue. Read only this file, not the dashboard's API.
   ```

   `ratelimits.json` holds the latest reading: `capturedAt`, and `fiveHour` and `sevenDay`, each with `usedPct` (0 to 100) and `resetsAt`. All times are Unix ms. Claude reads only this file, never the access token. `ratelimits-history.jsonl` in the same folder has one line per earlier reading, so you can also compare the % before and after a task.

9. Optional, for a computer with more than one user: serve the dashboard over HTTPS, with `pwsh -File .\Setup.ps1 -Https`. It needs administrator rights once. See [HTTPS](privacy-and-security.md#https).

After that, open the dashboard signed in. The scheduled task starts it without a browser, so double-click `tools\Sign-In.cmd`, or run:

```powershell
pwsh -File .\tools\Open-Dashboard.ps1
```

It opens `http://localhost:8787/` with the token in the link, without printing the token. The page keeps the token, so after that a bookmark to `http://localhost:8787/` is enough in that browser. Run it again for each new browser or profile, and after a token rotation. It finds the dashboard also when it was started with `-Port`. With HTTPS on, the address is `https://localhost:8787/`.

To pick the browser, add `-Browser edge`, `chrome`, `firefox`, `waterfox`, or the full path to a browser's `.exe` (for any other browser). To make a browser the default for this script and for `Start-Dashboard.ps1`, set `"browser"` in `config.local.json`, for example `"browser": "waterfox"`. Empty or `default` uses the system default browser.

## Run it by hand

```powershell
pwsh -File .\Start-Dashboard.ps1
```

| Option | Effect |
|---|---|
| `-Port 8790` | Use another port |
| `-NoBrowser` | Do not open the browser |
| `-Rebuild` | Delete the derived store and ingest all transcripts again. **The counts of transcripts that Claude Code has already deleted are lost for good**: copy `data\` first if you want to keep them |

Only one instance can run per data directory. Stop the scheduled one first (`pwsh -File .\tools\Register-StartupTask.ps1 -Stop`) before you start the dashboard by hand. `-Stop` does not find one that you started by hand: press Ctrl+C in its window.

## Manage the scheduled task

| Action | Command |
|---|---|
| Restart (for example after `git pull` or a config change) | `pwsh -File .\tools\Register-StartupTask.ps1 -Restart` |
| Stop | `pwsh -File .\tools\Register-StartupTask.ps1 -Stop` |
| Start again | `Start-ScheduledTask "Coding Buddy Dashboard ($env:USERNAME)"` |
| Show status | `Get-ScheduledTask "Coding Buddy Dashboard ($env:USERNAME)" \| Get-ScheduledTaskInfo` |
| Pause for some days | `-Stop` lasts until the next logon. For longer, remove the task as below, and the plan reading task with `pwsh -File .\tools\Register-PlanReadingTask.ps1 -Unregister`. To go on, run `pwsh -File .\Setup.ps1 -StartAtLogon -PlanReading` (leave out `-PlanReading` if you did not use it). Your counts stay |
| Remove | `pwsh -File .\tools\Register-StartupTask.ps1 -Unregister` |

`-Restart` needs the logon task: without it, nothing is stopped. The register scripts do not change a task that runs the dashboard of another folder.

A task from version 1.0.1 or older has the name without the user name: `Coding Buddy Dashboard`. The scripts find either name.

The task runs `Start-Dashboard.ps1 -NoBrowser` with no window (headless console), 30 s after logon, with no time limit, also on battery. `Stop-ScheduledTask` alone does not stop the dashboard: the `pwsh` behind the headless console keeps running, and a new start then exits because the old one still holds the instance lock. `-Stop` and `-Restart` stop that `pwsh` process itself (the one whose command line runs this folder's `Start-Dashboard.ps1`).

## Update

```powershell
git -C "$HOME\coding-buddy-dashboard" pull
pwsh -File "$HOME\coding-buddy-dashboard\tools\Register-StartupTask.ps1" -Restart
```

The derived store in `data\` stays. The first start after an update from version 1.4.0 or older reads all transcripts once more, to add what the old version did not count: edits made by subagents, and prompts that you typed while Claude worked. So the totals of old sessions can go up. Sessions whose transcript is gone keep the counts they had. If you start the dashboard by hand, press Ctrl+C in its window and start it again, instead of the second command above. With HTTPS on, after an update from version 1.1.0 the second command starts nothing and says that not all of the addresses are reserved: run `pwsh -File .\Setup.ps1 -Https` once (see [HTTPS](privacy-and-security.md#https)). For an update from a zip, see [`SETUP.md`](../SETUP.md#update).

## Uninstall

Skip the steps for parts you did not set up.

1. Stop the dashboard, and remove the scheduled tasks and the `statusLine` entry in `~/.claude/settings.json`:

   ```powershell
   pwsh -File .\Setup.ps1 -Uninstall
   ```

   With HTTPS on, this also removes the certificate, its binding to the port and the reservations (see [HTTPS](privacy-and-security.md#https)). Windows asks for administrator rights for that. HTTPS parts of the dashboard that the config of this folder does not name are only reported, with the command that removes them.

2. Remove the pace check lines from `~/.claude/CLAUDE.md`, and any `settings.json.bak-…` files in `~/.claude` that `Setup.ps1` made before version 1.1.0 (they hold everything that `settings.json` held, also keys in `env`; `Setup.ps1 -Check` lists them).
3. Remove the firewall rule (see [Close the port to the network](privacy-and-security.md#close-the-port-to-the-network)).
4. In the browser, clear the site data for `localhost:8787`, or the port you use (access token, pins, incognito names, panel sizes).
5. Delete the dashboard folder. It holds the store (`data\`), so this also deletes the counts. If you set another `dataDir`, delete that folder too.
6. Older versions of the plan reading task started a session for each reading. They left small transcripts in `~/.claude/projects`, in the folder whose name ends in `--plan-reading`. If you have that folder, you can delete it.

Two more things stay:

- The access rights that `-ProtectFolder` set on the dashboard folder. They go away with the folder. If you keep the folder, the table in [`SETUP.md`](../SETUP.md#4-choose-the-parts) has the command to undo them.
- Reports that you exported. They are HTML files in your Downloads folder, or where your browser saves downloads. Delete those you do not need.
