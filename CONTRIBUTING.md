# Contributing

Thanks for your interest. This is a small project, so a short note before you start saves work on both sides.

## Before you write code

- **A bug or a small fix:** open a pull request directly.
- **A new feature or a larger change:** open an issue first and say what you want to do. Some ideas do not fit the project, and it is better to find that out early.
- **A security problem:** do not open an issue or a pull request. See [`SECURITY.md`](SECURITY.md).

## What fits the project

- It runs on Windows with PowerShell 7.2 or later, and reads Claude Code sessions only.
- It has no dependencies: no packages, no build step, no CDN, no telemetry. The C# core compiles at start-up, and the page is plain JavaScript. A change that adds a dependency needs a very good reason.
- Everything stays on the user's computer. A change must not send data anywhere.
- Setup changes only what the user chooses, and uninstall removes it again.

## Set up

Clone the repository and work in that folder. You do not need to run `Setup.ps1` to develop.

To see the dashboard with made-up data, without touching your own sessions:

```powershell
pwsh -File .\tools\dev\Start-Demo.ps1
```

### If you also use the dashboard: keep two copies

Use one clone to run the dashboard and another clone to work in.

- **The copy you run** is a normal install: a clone in your user profile, set up with `Setup.ps1`. Do not edit it. Update it with `git pull` and a restart, as the README says.
- **The copy you work in** is a second clone, anywhere you like. Do not run `Setup.ps1` in it.

The reason: the scheduled tasks and the status line run the scripts of the installed folder, as you, at every logon, every hour and on every reply. If you develop in that folder, they run your half-finished code, and a branch switch changes the files under a running dashboard. The store in `data\` also belongs to the copy you run.

To try a change in the work copy:

- Use the demo above, or
- Start the work copy by hand on another port. Put `{ "port": 8790 }` in a file `config.local.json` in the work copy, then run `pwsh -File .\Start-Dashboard.ps1`. It opens the browser, and reads your real sessions into its own `data\` folder. Git ignores both. Stop it with Ctrl+C.

Your change reaches the copy you run only after it is merged: pull there, and restart.

## Tests and lint

Run both before you open a pull request:

```powershell
pwsh -NoProfile -File .\tests\Run-Tests.ps1 -Parallel
```

```powershell
pwsh -NoProfile -File .\tools\dev\Lint.ps1
```

- The tests need no extra tools. They work on throwaway copies in your temp folder, each with a free port of its own, and do not change your own setup. While you work, `-Filter 'links*'` runs one group, often in seconds.
- `-Parallel` runs the tests in several processes at once, with a lower priority than your other programs. It uses a quarter of your logical processors (2 to 8 processes; `-Jobs 4` sets another number). The full run takes about 1.5 minutes with 8 processes on a fast desktop computer, and longer with fewer. Without `-Parallel`, the tests run one after another, which takes 10 minutes or more.
- Run the tests in a normal PowerShell, not an elevated one. With administrator rights, a mistake in a test or in the code under test can change the computer. The only run that needs an elevated PowerShell is the HTTPS group, `-Filter 'https:*'`: never run the whole suite or another group elevated.
- One test is the exception, and it does not run unless you ask for it: the HTTPS end-to-end test. It runs only in an elevated PowerShell with the environment variable `CBD_TEST_HTTPS` set to `1`. It makes a certificate for `localhost` in the computer's personal store and trusted roots, binds it to a free port, reserves the three addresses of that port, moves all of it to a second and a third port, and removes it again. It leaves the HTTPS parts of a dashboard that you set up on other ports alone. If the run is stopped half way, these parts stay on the computer. To remove them, first find the ports: `netsh http show sslcert` lists the bindings (the dashboard's have the application ID `{b7c1d7f4-5a0e-4b0f-9d53-6c1a2e8f4a31}`), and `netsh http show urlacl` the reservations. Leave out the port of your own dashboard. For each port that is left, write `{ "port": <port>, "https": true }` to `config.local.json` in a copy of the dashboard, and run `pwsh -File .\Setup.ps1 -Uninstall` in that copy: a config that names no HTTPS removes nothing. It asks for administrator rights, and also removes certificates of this feature that no port uses. Do not use `-RemoveHttpsLeftovers` for this: it also removes the HTTPS parts of your own dashboard when that runs under the same account. GitHub runs this test on its throwaway runner. To run it yourself: `$env:CBD_TEST_HTTPS = '1'; pwsh -NoProfile -File .\tests\Run-Tests.ps1 -Filter 'https:*'`
- The linters are PSScriptAnalyzer and ESLint. `tools\dev\Lint.ps1` says how to install them.
- Add a test for what you change. The tests are in `tests\Run-Tests.ps1`, one `Test-Case` per behaviour.
- Fix what the linters report in the code you changed. Do not reformat code you did not change.

GitHub runs the same tests and linters on every pull request. For a pull request from outside the project, a maintainer must approve that run first, so it can take a while before you see a result. That is a setting of the repository on GitHub (approval for all outside contributors), not something the workflow file does.

## Reviewing a pull request

The tests and the linters run the code of the pull request as you, with your rights. That is not only `src\` and the scripts: it is also `tests\`, `tools\` (`tools\dev\Lint.ps1` is a script), `eslint.config.mjs`, `PSScriptAnalyzerSettings.psd1` and the workflow in `.github\workflows\`.

- Read the whole diff first, these files included, before you run anything from the branch.
- Never run it in an elevated PowerShell, also not the HTTPS group. GitHub's throwaway runner does that part.
- For a pull request from outside the project, approve the workflow run only after you read the diff.

## Rules for a change

- **Use made-up data only.** Tests, examples, docs and screenshots must not hold real names, user names, email addresses, home paths, host names, IP addresses, session text or tokens. Use placeholders such as `C:\Users\<user>` and `example.com`, and the documentation address ranges for IP addresses.
- **Treat outside text as untrusted.** Transcript text, file names and the content of repositories can come from anyone. Put it on the page as text only, and do not let it choose a program, a path or a network address.
- **Keep it small.** One topic per pull request. Follow the style of the code around your change.
- **Write in English**, in code, comments and docs. The docs use short, plain sentences.
- **Update the docs** when you change what they describe: `README.md` for the overview, the pages in `docs/` for the details, and `SETUP.md` for setup steps.

## License

The project is under GPL-3.0-or-later (see [`LICENSE`](LICENSE)). When you send a pull request, you agree that your contribution is under the same license.
