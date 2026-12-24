# Troubleshooting

[Back to the README](../README.md).


- **The page says "Not signed in".** Click **Open that folder** in the note and double-click `Sign-In.cmd`, or run `pwsh -File .\tools\Open-Dashboard.ps1` (both use your default browser; for another one add `-Browser edge`, `chrome`, `firefox`, `waterfox` or the full path to its `.exe`). This happens in a new browser or browser profile, or after you clear site data.
- **"Another dashboard already uses …"** An instance already runs for this data directory, usually the scheduled task. Stop it first with `pwsh -File .\tools\Register-StartupTask.ps1 -Stop`. If you started it by hand, press Ctrl+C in its window: `-Stop` does not find it.
- **"… is not valid JSON".** The message names the file and the place in it. Often a comma is missing between two settings. A `\` in a path must be written as `\\`.
- **The dashboard is empty.** It found no transcripts. `pwsh -File .\Setup.ps1 -Check` shows the Claude Code folder that it reads. If yours is another one, set `"claudeDir"` in `config.local.json`.
- **"The dashboard cannot listen on …", or the port is in use.** Run `pwsh -File .\Setup.ps1 -Port 8790` with a free port. It saves the port in `config.local.json` and restarts the dashboard if the logon task runs it. If you use the firewall rule, run `Setup.ps1 -Firewall` for the new port. The rule for the old port stays until you remove it. The browser keeps pins, incognito names and panel sizes per port, so they start empty. With HTTPS on, Windows asks for administrator rights again: the certificate binding and the reservations move to the new port.
- **"HTTPS is on in config.local.json, but …"** The dashboard does not start, because a part that `Setup.ps1 -Https` made is gone or was changed. Run `pwsh -File .\Setup.ps1 -Https` to repair it. `Setup.ps1 -Check` names the part.
- **The browser warns about the certificate.** Do not continue to the page. Run `pwsh -File .\Setup.ps1 -Check`. A Firefox-based browser (Waterfox and others) must be restarted once after `Setup.ps1 -Https`; see [HTTPS](privacy-and-security.md#https).
- **Nothing happens at logon.** Run `Start-Dashboard.ps1` by hand to see the error: `pwsh -File .\Start-Dashboard.ps1`. For the last result of the task, run `Get-ScheduledTask "Coding Buddy Dashboard*" | Get-ScheduledTaskInfo`.
