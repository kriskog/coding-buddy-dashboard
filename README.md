# Coding Buddy Dashboard

[![Tests](https://github.com/kriskog/coding-buddy-dashboard/actions/workflows/tests.yml/badge.svg?branch=main)](https://github.com/kriskog/coding-buddy-dashboard/actions/workflows/tests.yml)

**A local dashboard for Claude Code. See your live sessions, your token use and your plan limits on one page.**

![The live view, the details of a session, and a 30-day report](docs/demo.gif)

*Made-up data. Still pictures: [live view](docs/live.png), [report](docs/report.png).*

## Highlights

- **Live sessions.** Status, model, tokens per minute, context size and estimated value of each Claude Code session on the computer.
- **Plan gauges.** The 5-hour and weekly limits, and the weekly limits per model, in percent and in estimated value. The percentages come from Claude Code's own `/usage`.
- **Changes.** What a session changed, file by file.
- **Activity feed.** Prompts, replies and tool calls of the last 2 hours, with common secret formats masked.
- **Reports.** One period, or two side by side, by day, model, project and tool. Export as a single HTML file.
- **Incognito, forget and pins.** Hide a session or a whole project before you share your screen, or make the dashboard forget a session for good. Pin the sessions you want to keep in view.
- **Local only.** No telemetry, no CDN, no packages. The page is served on `localhost` only, and other computers are refused.

## Quick start

You need Windows, PowerShell 7.2 or later (`pwsh`), and Claude Code on the same user account.

```powershell
git clone https://github.com/kriskog/coding-buddy-dashboard "$HOME\coding-buddy-dashboard"
```

```powershell
pwsh -File "$HOME\coding-buddy-dashboard\Setup.ps1"
```

Setup asks for the port and about each optional part, and changes only what you say yes to. Then open the dashboard: double-click `tools\Sign-In.cmd` in the dashboard folder. If you said no to the start at logon, run `pwsh -File "$HOME\coding-buddy-dashboard\Start-Dashboard.ps1"` instead: it opens the browser signed in, and runs until you close its window.

- **No Git?** Download the zip of the latest release. [`SETUP.md`](SETUP.md) has the steps.
- **Let Claude Code do it.** Paste this into a session:

  ```text
  Set up the dashboard from https://github.com/kriskog/coding-buddy-dashboard on this computer. Read SETUP.md in that repository, follow its steps, and ask me before each optional part.
  ```

- **Only want a look?** `pwsh -File .\tools\dev\Start-Demo.ps1` runs it on made-up data and touches nothing of yours (needs Git).

## Good to know

> [!NOTE]
> **Claude Code sessions only.** The dashboard shows Claude Code sessions that run on this computer: in the terminal, in VS Code or in the Code tab of the Claude desktop app. It does not show chats, Cowork sessions or Claude Code sessions in the cloud. Those can still use the same plan limits. [More](docs/features.md#what-is-covered)

> [!NOTE]
> **Dollar amounts are API list prices, not what you pay.** They show how heavy the use is. With a subscription you pay a fixed price. [More](docs/features.md#what-the-dollar-amounts-mean)

This is an unofficial project. It is not made by, affiliated with or endorsed by Anthropic. "Claude" and "Claude Code" are trademarks of Anthropic.

## Everyday use

Run these in the dashboard folder.

| To | Do this |
|---|---|
| Open the dashboard signed in | Double-click `tools\Sign-In.cmd`, or run `pwsh -File .\tools\Open-Dashboard.ps1` |
| See the state of each part | `pwsh -File .\Setup.ps1 -Check` |
| Restart (with the logon task) | `pwsh -File .\tools\Register-StartupTask.ps1 -Restart` |
| Restart (started by hand) | Press Ctrl+C in its window, then `pwsh -File .\Start-Dashboard.ps1` |
| Update | `git pull`, then restart. From a zip: see [Update](SETUP.md#update) |
| Pause (with the logon task) | See [Pause](docs/manual-setup.md#manage-the-scheduled-task) |
| Remove | `pwsh -File .\Setup.ps1 -Uninstall`, then the rest of [Uninstall](docs/manual-setup.md#uninstall) |

The page says "Not signed in" in a new browser or after you clear site data. Click **Open that folder** in that note and double-click `Sign-In.cmd`. It signs in your default browser. For another one: `pwsh -File .\tools\Open-Dashboard.ps1 -Browser firefox` (or `edge`, `chrome`, `waterfox`).

## Documentation

| Page | What is in it |
|---|---|
| [`SETUP.md`](SETUP.md) | The setup steps, for people and for AI coding agents |
| [Setup by hand](docs/manual-setup.md) | Each part explained, the scheduled task, update and uninstall |
| [What the dashboard shows](docs/features.md) | The live view, reports, the changes panel, and how the numbers are made |
| [Plan gauges](docs/plan-gauges.md) | Readings from `/usage` and the status line, limit resets, budgets, excluded sessions |
| [Privacy and security](docs/privacy-and-security.md) | What it reads and writes, the access token, HTTPS, the firewall rule, the files |
| [Troubleshooting](docs/troubleshooting.md) | The usual problems and their fixes |

## Privacy

- The dashboard reads the transcripts that Claude Code already writes, and keeps a small store of counts in `data\`. It does not keep prompt or reply text.
- The server opens no outbound connections, and the page cannot load or send anything off the computer.
- One optional part uses the network: the plan reading task runs Claude Code's `/usage` once an hour. No prompt goes to a model.
- The API that reads your data needs a secret token, and the page answers on `localhost` only.

[Privacy and security](docs/privacy-and-security.md) has the details and the limits.

## Contributing

Bug fixes and ideas are welcome. See [`CONTRIBUTING.md`](CONTRIBUTING.md) before you open a pull request. To report a security problem in private, see [`SECURITY.md`](SECURITY.md).

## License

GNU General Public License, version 3 or (at your option) any later version (`GPL-3.0-or-later`). The full text is in [`LICENSE`](LICENSE).
