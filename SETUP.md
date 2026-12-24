# Setup, step by step

For people and for AI coding agents. The README and the pages in `docs/` have the background; this file has only the steps.

**If you are an agent:** the user decides about each optional part. Describe it in a sentence and ask before you add it. Do not read or print `data\token` (the access token). `Setup.ps1` with switches asks no questions.

Run all commands in PowerShell 7 (`pwsh`), in the dashboard folder.

## 1. Requirements

- Windows, and PowerShell 7.2 or later: `pwsh -Version`. To install it: `winget install --id Microsoft.PowerShell -e`
- Claude Code, with at least one session started by this Windows user.
- Optional: Git (`winget install --id Git.Git -e`), for updates, and for the Git diff of folders the user trusts (`gitDiffFolders`, see "Changes panel" in [`docs/features.md`](docs/features.md#changes-panel)). The dashboard does not use Git without that setting.

## 2. Put the files in a permanent folder

The scheduled tasks and the status line point to this folder, so do not use a temporary one. Use one in your user profile, for example `$HOME\coding-buddy-dashboard`: other accounts on the computer can change files in a new folder on `C:\`, and the scripts run as you. If you use another place, add `-ProtectFolder` in step 4.

- **With Git:** `git clone https://github.com/kriskog/coding-buddy-dashboard "$HOME\coding-buddy-dashboard"`
- **With a zip:** download "Source code (zip)" from the latest release. Unblock it **before** you extract it, or Windows refuses to run the scripts: `Unblock-File <path to the zip>`. The zip has one top folder. Move that folder's contents to the permanent folder. If you extracted it before you unblocked it: `Get-ChildItem <folder> -Recurse -File | Unblock-File`

## 3. Check

```powershell
pwsh -File .\Setup.ps1 -Check
```

This changes nothing. `MISSING` lines must be fixed first; each one says how. `OPTION` lines are parts that are not set up.

## 4. Choose the parts

| Switch | What it does | What to know |
|---|---|---|
| `-StartAtLogon` | Starts the dashboard now, and hidden at every logon | One scheduled task, no admin rights. Its name has the user's name in it, so each user of a shared computer can have one |
| `-StatusLine` | Records your plan percentages for the gauges, and shows them with the model in the terminal | Works only in the terminal: for the desktop app, use `-PlanReading`. Adds `statusLine` to Claude Code's `settings.json` and changes no other entry. It makes no copy of the file. It never replaces a status line you already have |
| `-PlanReading` | Gets a new plan reading every hour | One scheduled task that runs Claude Code's `/usage` command for some seconds. It talks to Anthropic with the user's Claude Code login, but sends no prompt to a model and uses no plan quota. It works with or without `-StatusLine` |
| `-ProtectFolder` | Lets only the user, SYSTEM and Administrators use this folder | Needed only when `-Check` says that other accounts can change the files. No admin rights, unless the folder was made as administrator: then the message has one command to run first. To undo it: `icacls <folder> /reset` |
| `-Firewall` | Closes the dashboard's port to other computers | An extra: without it, other computers can reach the port on some networks, but the dashboard refuses them. One Windows Firewall rule for this port, with the port in its name. Rules for other ports stay. Needs administrator rights: Windows asks the user for them. When it cannot ask, setup prints the command for the user to run |
| `-Https` | Serves the dashboard on `https://localhost:<port>/` only, so no other account on the computer can pose as it | For computers with more than one user; safe on every computer. It makes one certificate for the name `localhost` in the computer's certificate store and trusted roots, binds it to the port, and reserves three addresses for the user (`localhost`, `127.0.0.1` and `[::1]` with the port). Needs administrator rights once: Windows asks the user for them. When it cannot ask, setup prints the command for the user to run; then run `Setup.ps1 -Https` again. Bookmarks to `http://` stop working, and the user signs in once with `tools\Open-Dashboard.ps1`. Firefox accepts the certificate only with its setting `security.enterprise_roots.enabled` on. The "HTTPS" section in [`docs/privacy-and-security.md`](docs/privacy-and-security.md#https) has the details |

For example, the first two:

```powershell
pwsh -File .\Setup.ps1 -StartAtLogon -StatusLine
```

The dashboard uses port 8787. If that is taken, or the user wants another one, add `-Port <number>`. It is saved, so later runs keep it. To change the port later, run `Setup.ps1 -Port <number>` on its own, or with `-Firewall` if you use the firewall rule. With HTTPS on, that needs administrator rights again.

Without switches, `Setup.ps1` asks for the port and about each part. It asks about the folder only when other accounts can change it. When the dashboard starts at logon, it opens in the browser at the end (`-NoBrowser` turns that off).

Setup does not ask about a part that cannot be done, and says why. When a step fails, setup still does the steps that do not need it, names what was not done, and ends with exit code 1. The same goes for `-Https` or `-Firewall` when Windows did not give administrator rights. What setup can see before it changes anything, such as a taken port when you use `-StartAtLogon`, `-Port` or `-Https`, stops a run with switches at once.

With none of the parts, start the dashboard by hand when you want it: `pwsh -File .\Start-Dashboard.ps1`. It runs until Ctrl+C. To sign in another browser: `pwsh -File .\tools\Open-Dashboard.ps1`

## 5. Check again

```powershell
pwsh -File .\Setup.ps1 -Check
```

The parts you chose are `OK`. "No plan reading yet" is normal until the plan reading task has run (once an hour; `pwsh -File .\tools\Update-PlanReading.ps1` reads at once), or until the first reply in a terminal session of Claude Code. The desktop app does not run status lines.

## Update

With Git:

```powershell
git pull
pwsh -File .\tools\Register-StartupTask.ps1 -Restart
```

With a zip: unblock it as in step 2 and extract it to a temporary folder. Stop the dashboard (`pwsh -File .\tools\Register-StartupTask.ps1 -Stop`; without the logon task, press Ctrl+C in its window), copy the contents of the zip's top folder over the dashboard folder, and run the restart command above, or start the dashboard by hand again. This replaces `pricing.json` and `config.json`, so copy your own changes in them first (settings belong in `config.local.json`). Your `data\` folder and `config.local.json` are not in the zip, so they stay. An update from 1.2.1 or older leaves old copies of nine scripts in `tools\`, because they moved to `tools\lib\` and `tools\dev\`. Nothing uses the old copies, and you can delete them: `Browser.ps1`, `Folder-Access.ps1`, `Https.ps1`, `Instance.ps1`, `Plan-Reading.ps1`, `Build-Icons.ps1`, `Lint.ps1`, `Start-Demo.ps1` and `Test-NoEgress.ps1`.

Without the logon task there is nothing to restart: press Ctrl+C in the dashboard's window, and start it by hand again.

With HTTPS on, an update from version 1.1.0 needs one more step, with administrator rights: `pwsh -File .\Setup.ps1 -Https`. That version reserved one address, and the dashboard now starts only with all three. The restart command and `Setup.ps1 -Check` say so. The user then signs in once with `tools\Open-Dashboard.ps1`.

## Remove

```powershell
pwsh -File .\Setup.ps1 -Uninstall
```

This stops the dashboard and removes the tasks and the status line entry. Uninstall does every step it can. When something of this folder is left, it names it and ends with exit code 1. Parts that belong, or can belong, to another account or another copy are only named. With HTTPS on, it also removes the certificate, its binding to the port and the reservations. That needs administrator rights: Windows asks for them, or setup prints the command and says what is left. HTTPS parts of the dashboard that the config of this folder does not name (a second copy, or a setup that was not finished) are not removed: uninstall names them and prints the command with `-RemoveHttpsLeftovers`. Ask the user before you run that one. The "Uninstall" section in [`docs/manual-setup.md`](docs/manual-setup.md#uninstall) lists what is left.
