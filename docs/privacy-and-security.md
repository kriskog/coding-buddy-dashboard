# Privacy and security

[Back to the README](../README.md). To report a security problem, see [`SECURITY.md`](../SECURITY.md).

## What stays on the computer

Everything stays on the machine. The dashboard reads the transcripts Claude Code already writes, keeps a small derived store in `./data`, and serves the UI on `http://localhost:8787` only (or on `https://localhost:8787`, see [HTTPS](#https)). It has no telemetry, no CDN and no external fonts, and the dashboard itself never calls any API. PowerShell itself sends basic usage telemetry to Microsoft at start-up, unless you set the environment variable `POWERSHELL_TELEMETRY_OPTOUT` to `1` in Windows. One part of the dashboard uses the network, and it is optional: the plan reading task ([setup step 5](manual-setup.md#setup-by-hand)) runs Claude Code's `/usage` command once an hour. Claude Code then asks Anthropic for your plan limits. No prompt goes to a model, and no plan quota is used. Claude Code itself may also send its own telemetry and error reports and check for updates at each of these starts, as it does in normal use.

## What it reads and writes

| | What |
|---|---|
| Reads | Transcripts in `~/.claude/projects`, the live session files in `~/.claude/sessions`, and the `.git` files that name the branch in the folders your sessions work in. The names, numbers and start times of running programs, to see which session started another one (only the link between two sessions is kept). With `gitDiffFolders`: the Git repositories in those folders (read-only). Your excluded sessions list, if you set one |
| Writes | `data\` (or your `dataDir`). In the browser: local storage for `localhost:8787`, and session storage (the session and projects that the Changes panel shows), which goes when the tab closes |
| Writes, only if you set it up | `.plan-reading\`, two scheduled tasks, the `statusLine` entry in `~/.claude/settings.json` (no other entry is changed, and no copy of the file is made). With `-Firewall`: one Windows Firewall rule. With `-ProtectFolder`: the permissions and owner of the dashboard folder and its files. With `-Https`: one certificate in the computer's personal store and in its trusted roots, one certificate binding and three address reservations in Windows (http.sys). With the demo: `ccdash-demo` in your temp folder |

In memory only, the server keeps the masked feed texts of the sessions in the feed (dropped 10 minutes after the last feed request) and what the changes panel read: the text of all edits in the sessions that you looked at, not only of the files you opened, and the Git diffs. This text is kept as it is in the transcript and masked when it is sent to the page. It is dropped after about 10 minutes without use.

Masking covers common secret formats in prompts, replies, tool calls, edits, Git diffs and session titles. It looks for known token shapes, private keys, passwords in URLs and command lines, and the values of keys with a secret name (`password`, `token`, `api_key` and similar). After such a key it masks every quoted text in the rest of the statement, and all values below it in YAML, so some harmless text is masked too.

It is best effort. It does not find:

- A secret in plain words, such as "the password is …".
- An unquoted password in SQL.
- Some values of a YAML block or a list in a very long change, when their own names are not secret names.

Folder names, branch names and project names are shown as they are.

It does not read your Claude login. Only `Setup.ps1` changes your Claude Code settings, and only the `statusLine` entry. It saves the port, and the HTTPS setting with the certificate's thumbprint, in the dashboard's own `config.local.json`.

## Forget sessions

There are two ways to delete the text that the dashboard keeps about a session. Tokens, times, models and line counts stay in both, so your totals do not change. Neither can be undone.

**One session.** Click an ended session, then **Forget…**. The card goes away, and the store keeps nothing about the session that says what it was: no title, project folder, branch, file names, transcript path or names of tools from connected servers. Older parts of the chat, and its ended forks and helpers, go with it, except those you pinned and those on your list of excluded sessions. A fork that stays keeps its own title, which can be the old title with "(fork)" behind it: forget the fork too if that says too much. In reports it counts under "Forgotten sessions".

**By age.** Set `forgetAfterDays` in `config.local.json` and restart the dashboard:

```json
{
  "forgetAfterDays": 90
}
```

This deletes the same things from each session that was not used for that many days. A pinned one goes too, with its card. A session that is still open is left alone until it ends. It is off by default. Reports then show the old use under "Forgotten sessions" and no longer per project.

What is left in the data files for a session that you forgot is its random ID, times, numbers, model names, Claude Code's own tool names, how it was started (`cli`, for example) and links to other session IDs. Each edited file has a random name, so the number of files stays right. `forgotten.json` has the IDs, times and links, so the text does not come back when the dashboard reads all transcripts again.

What this does not do:

- **It does not delete Claude Code's own transcript.** That file still has the whole chat, and its name is the session ID, so someone with access to your account can find it until Claude Code deletes it: after 30 days by default (`cleanupPeriodDays`), but it keeps sessions of the Claude desktop app with no time limit, unless you set `desktopSessionCleanupPeriodDays`.
- It does not change reports that you exported, or backups of the data folder.
- An incognito setting keeps the path of the project folder, and the names you typed, in the browser's storage. **Forget…** removes the path, unless the setting hides the whole project (or the project would show again). Forgetting by age does not change the browser's storage.
- If you use the session again, the dashboard keeps its text from then on. What was there before stays deleted, but Claude Code can write the same title again.

## Privacy checks

```powershell
pwsh -File .\tools\dev\Test-NoEgress.ps1 -Watch 30
```

- HTTP (or HTTPS, see [HTTPS](#https)) is served through http.sys for the host name `localhost` only. http.sys holds the TCP port on all interfaces, so the port answers on the LAN too: a request with any other `Host` gets 400 from http.sys (with HTTPS on, the dashboard also holds the addresses `127.0.0.1` and `[::1]`, and a request with one of those as `Host` gets 403 from the dashboard), and a remote client that sends `Host: localhost` reaches the dashboard and gets 403 (non-loopback client). The dashboard also rejects a foreign `Host` header with 403, which covers DNS rebinding. Do not open the port in the firewall or forward it through SSH or a reverse proxy: a forwarded request arrives from loopback and only the token protects it then.
- `/api/*` needs a secret token in an `X-Dash-Token` header. The start script opens `http://localhost:<port>/#t=<token>` (`https://` with HTTPS on); the fragment never goes to a server, and the page keeps the token in local storage, which is scoped to this port. While the start script or `Open-Dashboard.ps1` opens the browser, the link with the token is on the browser's command line, which programs under your account and administrators can read. There is no cookie, because browsers send cookies to every localhost port. Other users on a shared machine (RDS, jump host) and other local processes without the token get 401 (one route is an exception, see below). With plain HTTP there is one gap on a shared machine: while the dashboard does not run, another user can listen on its port, and an open dashboard tab or a bookmark then gives that user the token. `Setup.ps1 -Https` closes the gap (see [HTTPS](#https)). Without it, close the dashboard tabs before you stop the dashboard, or get a new token afterwards: stop the dashboard, delete `data\token`, start it, and run `tools\Open-Dashboard.ps1`. The token is in `data/token`.
- A request that names an `Origin` other than the dashboard's own address gets 403.
- The API is read-only except `/api/plan-reset`, which records a limit reset (see [Limit resets](plan-gauges.md#limit-resets)), and `/api/forget`, which [forgets a session](#forget-sessions). They take only `POST` with the token header; a form or a page on another port cannot send that header without a CORS preflight, which the server does not answer.
- One route works without the token: `POST /api/open-tools-folder`, behind the **Open that folder** button of the "Not signed in" note. It shows the dashboard's own `tools` folder in Explorer, where `Sign-In.cmd` is. It takes no input, so the folder is fixed, and it runs nothing else. It needs the page's own `Origin` and a header that a page on another origin cannot send. Any program on this computer can send such a request too, so there is a limit: two windows at least 3 seconds apart, then one per minute, until 5 minutes pass without a new window.
- `data/` gets a private ACL (your user, SYSTEM and Administrators) at start-up, because the store holds the access token, project paths and file names. This replaces all permissions of the folder and of the files in it, also when you point `dataDir` to a folder of your own: use one that holds nothing else. If that fails, the dashboard does not start. A token that another account owned or could read is replaced, so you sign in again with `tools\Open-Dashboard.ps1`.
- Only one dashboard can run per data directory (named mutex).
- Every response has a CSP with `connect-src 'self'` and `default-src 'none'`, so the page cannot load or send anything off-host.
- The server code opens no outbound sockets. By default it starts one child process only: Explorer, when you click **Open that folder**. `tools\dev\Test-NoEgress.ps1 -Watch` checks the connections at runtime (it looks once a second, so it can miss a very short one). `-StaticOnly` does only the check of the source files (exit code 0 or 1). Lines that are only a comment do not count.
- Only for folders in `gitDiffFolders`, the server starts local `git` (`rev-parse`, `diff`, `ls-files`, `config`). None of those commands touch a remote. For a repository whose Git config includes other files or names a network path, it runs no `git diff` at all.
- The optional plan reading task (`tools/Update-PlanReading.ps1`) is separate from the server and does reach the network: once an hour it runs Claude Code's `/usage` command, which asks Anthropic for your plan limits. It sends no prompt to a model, and nothing about your sessions from this dashboard. It reads no credentials itself; Claude Code uses its own login. Leave the task unregistered (or run `Register-PlanReadingTask.ps1 -Unregister`) to keep the setup fully offline.

## HTTPS

A port on `localhost` has no owner. While the dashboard does not run, another Windows account on the same computer can listen on its port. A dashboard tab that is still open then sends that program the access token, and a page from that program can read the token in the browser's storage. With HTTPS, the browser can tell the dashboard from such a program. This is for computers with more than one user. It is safe on every computer, and it is optional.

What is tested: setup, the dashboard over HTTPS, a port change, the repair of a setup from version 1.1.0 and uninstall, with administrator rights. What is not tested: an attempt by a second Windows account to listen on one of the addresses. The protection rests on documented Windows behaviour (the address reservations in http.sys), not on such a test. If you try it, please report what you find.

```powershell
pwsh -File .\Setup.ps1 -Https
```

Setup without switches asks about it. It needs administrator rights once: Windows asks for them. When it cannot ask, setup prints the command for you to run as administrator; then run `Setup.ps1 -Https` again. When you answered the questions and HTTPS cannot be set up, setup still does the other steps, says how to do HTTPS later, and ends with exit code 1. The part that runs as administrator is a fixed text with six values in front of it: the port, your account's SID, the old port (after a port change), the old certificate's thumbprint, whether to make or to remove, and whether to remove the parts on all other ports too (`-RemoveHttpsLeftovers`). It runs no file from the dashboard folder. The fixed text itself comes from `tools\lib\Https.ps1`, so setup refuses `-Https` while another account can change the files of the dashboard folder (run `Setup.ps1 -ProtectFolder` first) or can put another folder in its place (move the folder). That does not undo a change that someone already made: read the command that setup prints before you run it by hand. The dashboard must not run during this step. Setup stops the one that its logon task started, and starts it again afterwards. It does this, in this order:

- It refuses when the port has any other address reservation, for `http` or `https`, with any host name (also `+` and `*`) or path: the account that such a reservation names could listen behind the certificate. The dashboard checks the same before each start, and `Setup.ps1 -Check` too. `netsh http show urlacl` shows the reservations.
- It reserves three addresses for your account (`netsh http add urlacl`), unless they are reserved for you already: `https://localhost:<port>/`, `https://127.0.0.1:<port>/` and `https://[::1]:<port>/`. So the dashboard can listen there without administrator rights, and other accounts cannot. The two loopback addresses are part of it because Windows lets every account listen on a loopback address that has no reservation, and a reservation for the name does not cover them. It refuses when one of the three is reserved for another account. If a later step fails, it removes the reservations that it made.
- It makes sure that no program listens on the port, and holds the address itself until the certificate is bound. If a program is there, it stops and binds nothing.

- It makes a certificate for the name `localhost` only, valid for five years, with the subject `CN=Coding Buddy Dashboard localhost`. The certificate is for servers only and cannot sign other certificates. Its private key is in the computer's personal certificate store (`Cert:\LocalMachine\My`), where only SYSTEM and Administrators can use it, and it cannot be exported.
- It adds the certificate, without the key, to the computer's trusted roots (`Cert:\LocalMachine\Root`), so Windows and the browsers accept it. It proves the name `localhost` and no other name.
- It binds the certificate to the dashboard's port in http.sys (`netsh http add sslcert`), as the last step.
- Then it removes the old certificate, and after a port change the parts of the old port. If you changed the port by hand in `config.local.json`, the old port is the one that still has the saved certificate bound: its parts go too.

What changes for you:

- The dashboard serves `https://localhost:<port>/` only. Bookmarks to `http://` stop working. While it runs, it also holds the two loopback addresses, and answers 403 there.
- The access token is replaced with every new certificate: at the switch from `http://`, after a port change and after a renewal. Sign in once with `pwsh -File .\tools\Open-Dashboard.ps1`.
- Before each start, the dashboard checks that the port has the certificate that setup saved (the thumbprint is in `config.local.json`), that Windows trusts it, that all three addresses are reserved for you alone, and that the port has no other reservation. If not, it does not start, and names the command that repairs it. A setup from version 1.1.0 reserved only `https://localhost:<port>/`: run `Setup.ps1 -Https` once after the update. It makes a new certificate, so sign in again.
- `"https"` in the config must be `true` or `false`. Any other value, such as `"true"` in quotes, is refused.
- `Setup.ps1 -Port <number>` asks for administrator rights again, and moves the binding and the reservations to the new port. The old port keeps its parts until the new ones work.
- `Setup.ps1 -Check` tells you 30 days before the certificate expires. `Setup.ps1 -Https` then makes a new one and removes the old one.

Browsers: Edge, Chrome and other Chromium browsers use the certificate store of Windows, so they accept the certificate. Firefox and browsers built on it (Waterfox, LibreWolf, Zen and others) have their own store, and read the Windows store only at start-up. So after `Setup.ps1 -Https`, close such a browser completely and start it again. If it still shows a warning for the dashboard, open `about:config` and make sure that `security.enterprise_roots.enabled` is `true`, then restart the browser once more. Do not continue past the warning: it is what tells you that a page is not the dashboard.

If a browser warns about the certificate of `https://localhost:<port>/`, do not continue: another program can be on the port. Run `Setup.ps1 -Check`.

To undo it, run `pwsh -File .\Setup.ps1 -Uninstall`. It removes the binding, the three reservations and the certificate from both stores, and the dashboard uses plain HTTP again. This needs administrator rights too. When setup cannot ask for them, it prints the command and says what is left. Setup removes only what it made: a binding with its own application id, reservations for your account alone, and certificates with its own subject (the saved one, the one bound to the port, and those that no port uses).

Removal goes by owner, not only by port:

- A port where one of the three addresses is reserved for another account belongs to that account. Setup never removes the binding or the certificate there, also not as administrator.
- Uninstall removes the parts that the config of this folder names: those of the saved port, and those of any other port that has the saved certificate bound. When the config names no HTTPS, it removes no HTTPS part and asks for no rights.
- If the binding or the certificate that the config names stays for that reason, uninstall says so. The dashboard then uses plain HTTP, and the config keeps the thumbprint, so a later uninstall can find the parts.
- A certificate that any port still uses is never removed.
- Other parts of the dashboard under your account can belong to a second copy of the dashboard, or to a setup that was not finished. `Setup.ps1 -Check` and `Setup.ps1 -Uninstall` report these: bindings on all ports, reservations without a binding on the port of this folder, and certificates that no port uses. They do not look for reservations without a binding on other ports: `netsh http show urlacl` lists those, and `netsh http delete urlacl url=…` removes one, as administrator.
- `pwsh -File .\Setup.ps1 -Uninstall -RemoveHttpsLeftovers` removes the parts that are reported. It is a full uninstall of this folder too. `Setup.ps1 -Https -RemoveHttpsLeftovers` keeps HTTPS for this folder, and removes the bindings on all other ports with their reservations and certificates, but not certificates that no port uses. With both, a second copy under your account loses its HTTPS.

The demo (`tools\dev\Start-Demo.ps1`) always uses plain HTTP.

## Close the port to the network

http.sys holds the port on all network interfaces, not only on 127.0.0.1. Windows Firewall blocks inbound traffic by default, but some built-in Windows rules allow inbound TCP to the System process on any port (for example "WFD Driver-only (TCP-In)" for Wi-Fi Direct). http.sys runs as System, so a computer on the same network can possibly open a connection to the port. It cannot read anything: http.sys answers 400, the dashboard answers 403, and the API also needs the token. To close the port fully, add a block rule. A block rule overrides all allow rules, and Windows Firewall does not filter loopback traffic, so the dashboard still works in your browser.

Run in an elevated PowerShell (change 8787 if you use another port):

```powershell
New-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound (port 8787)' -Direction Inbound -Protocol TCP -LocalPort 8787 -Action Block
```

To check it, run `Get-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound*'`. To remove it, run `Remove-NetFirewallRule -DisplayName 'Coding Buddy Dashboard - block inbound (port 8787)'` (elevated). Rules from version 1.2.1 or older have no port in the name. On a managed PC, a GPO or Intune policy can ignore local rules. Check `(Get-NetFirewallProfile -PolicyStore ActiveStore).AllowLocalFirewallRules`: it must be `True` (or not set).

## Files

| Path | Content |
|---|---|
| `config.json` | Shared defaults |
| `config.local.json` | Your overrides (git-ignored) |
| `pricing.json` | List prices per model |
| `data/` | Derived store: `steps.tsv`, `events.tsv`, `sessions.json`, `state.json`, `ratelimits.json` and `plan-memory.json` (plan readings, and the plan rate ranges and the excluded session IDs the budgets were learned with), `ratelimits-history.jsonl` (every reading, one JSON line each, up to about 4 MB), `ratelimits-models.json` (per-model weekly limits from `/usage`, and the reading from before a % fell), `forgotten.json` (IDs, times and links of forgotten sessions), `plan-resets.json` (recorded limit resets; a damaged one is kept as `plan-resets.json.bad`, and a damaged `sessions.json`, `state.json` or `forgotten.json` in the same way), `plan-reading.json`, `plan-reading.log` and `plan-reading.lock` (plan reading task), `port` (the port of the running dashboard), and the access `token` (git-ignored, private ACL) |
| `Setup.ps1`, `SETUP.md` | Setup, check and uninstall; the steps for people and agents |
| `tools/dev/Start-Demo.ps1` | Runs the dashboard on made-up data (needs Git) |
| `tools/lib/Instance.ps1` | The one-dashboard-per-data-folder lock, shared by the start, setup and open scripts |
| `tools/lib/Config.ps1` | Reads the port and `claudeDir` for the scripts |
| `src/` | C# core (ingest, analytics, server) and `Load-Core.ps1` |
| `www/` | UI (vanilla JS, inline SVG charts) |
| `tests/Run-Tests.ps1` | Test suite on synthetic fixtures |
| `tools/dev/Test-NoEgress.ps1` | Checks for external URLs and connections |
| `tools/Register-StartupTask.ps1` | Registers or removes the logon task; `-Stop` and `-Restart` stop or restart the dashboard |
| `tools/Open-Dashboard.ps1` | Opens the dashboard signed in, in the browser you pick |
| `tools/Sign-In.cmd` | Runs `Open-Dashboard.ps1` with a double-click, and keeps the window open on an error |
| `tools/lib/Browser.ps1` | Browser lookup shared by the start and open scripts |
| `tools/lib/Https.ps1` | The optional HTTPS: the command that runs as administrator, and the check of its parts (used by `Setup.ps1` and `Start-Dashboard.ps1`) |
| `tools/statusline.ps1` | Status line command that records the plan percentages |
| `tools/lib/Folder-Access.ps1` | Finds and removes the access of other accounts to this folder (used by `Setup.ps1`) |
| `tools/Update-PlanReading.ps1` | Gets a plan reading from Claude Code's `/usage` command |
| `tools/lib/Plan-Reading.ps1` | Reads the `/usage` text and mixes it with the status line's readings (used by the two scripts) |
| `tools/Register-PlanReadingTask.ps1` | Registers or removes the hourly plan reading task |
| `.plan-reading/` | Empty working folder of the plan reading task (git-ignored) |
| `tools/dev/Lint.ps1` | Runs PSScriptAnalyzer and ESLint (settings in the repo root) |

The store keeps token counts, timestamps, model names, project paths, tool names and edited file paths. For each session it also keeps the title, the Git branch, the path of the transcript and the links to forks, to continued chats and to the session that started it. For each prompt it keeps the number of characters. It does not keep prompt or reply text, but a title can say what a session was about. Claude Code deletes transcripts after 30 days by default (`cleanupPeriodDays`; those of the Claude desktop app only when `desktopSessionCleanupPeriodDays` is set), but the derived store keeps all this after that, unless you [forget it](#forget-sessions). If `sessions.json` is missing, or `steps.tsv` or `events.tsv` is shorter than at the last save, the dashboard reads all transcripts again at the next start. Counts of transcripts that are deleted cannot be read again.
