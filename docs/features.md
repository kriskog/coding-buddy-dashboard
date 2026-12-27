# What the dashboard shows

[Back to the README](../README.md).

## What is covered

**This works with Claude Code sessions only. It does not read Claude chats or Cowork.**

- **Shown:** Claude Code sessions that run on this computer, in the terminal, in VS Code or in the Code tab of the Claude desktop app.
- **Not shown:** chats on claude.ai, in the desktop app or on the phone, Cowork sessions, and Claude Code sessions that run in the cloud. Their messages, tokens and value do not appear anywhere in the dashboard.

They can still use up the same plan limits. The plan percentages then go up, but the dashboard cannot show what used them.

The dashboard reads the transcripts from `~/.claude`, or from `$env:CLAUDE_CONFIG_DIR` if you set it. Other coding agents are not supported yet.

## What the dollar amounts mean

**All dollar amounts are API list prices, not what you pay.** Every value in the dashboard (session value, window value, re-cache cost, report totals) is token count × the per-token API price in `pricing.json`. It shows what the same usage would cost if you paid for it per token through the Anthropic API. With a subscription you pay a fixed price. The values only tell you how heavy the usage is, and how much of the plan's usage windows it is likely to take.

## The views


**Live**
- 5-hour and weekly gauges, and one for each weekly limit per model. Each shows the plan's %, and the window's estimated value next to about what the whole window is worth (see [Plan gauges](plan-gauges.md)).
- Sessions. Live sessions come from `~/.claude/sessions/<pid>.json` (only running processes), and the 30 latest sessions that ended in the last 7 days are listed too. One that ended without a single reply is not, unless it is pinned or in the list of excluded sessions. Untitled sessions, such as runs of `claude -p`, are named from the first line of their first prompt, unless `feedShowText` is off. These names are not stored, and known secret formats are masked in them as in the feed. For each session: status, model, output tokens/min, total tokens, estimated value and context size. The bar on a card shows what the value consists of: cache read, cache write, uncached input and output (hover for the amounts). It counts value and not tokens, because nearly all tokens are cache reads, the cheapest kind. Not listed, neither live nor ended: the run of the plan reading task, and sessions in `plugins\data` of the Claude Code folder, where plugins start their own short background runs. The totals and the reports do count those plugin sessions.
- Resizable panels. Drag the gap between Sessions and the right column, between Changes and Activity, or above the bottom row (or focus the handle and use the arrow keys). Sessions moves in steps of one card column, and the right column gets the rest. When the window changes size, the number of columns follows. A double-click resets it. Sizes are kept per browser; windows narrower than 1100 px have no handles.
- Pinned sessions. "Pin" on a card keeps the session in the live list after it ends, with no time limit (unless `forgetAfterDays` forgets it). If the chat goes on in a new transcript, the pin follows it. Pins are kept per browser.
- Incognito sessions. Click a session, then "Incognito", to show it under your own name, project, folder, description and amount (an empty amount or folder is hidden). Untick a field to show its real value; "Show the real amount in reports" keeps the amount hidden only in the live view. It covers the chat and its forks on the cards, in the session panel, in the prompt cache list and in the reports. The Changes panel, activity feed and edited files leave them out completely. "Also hide the real project" covers the project's folder and every folder below it, also for other sessions in it. The form names the folder. For a drive root or your home folder the box starts unticked, because it would hide every project below. A choice saved by an earlier version hides other sessions only in the folder itself, until you save it again. Those sessions show as "Private session" on the cards, in the session panel and in the prompt cache list, with no amounts. To undo it from one of them, click the session, then "Show this project again". In the reports and the HTML export, the project and the folders below it are one row under the project name you typed (or the session name, or "Private"), with the real total. When two settings hide the same folder, the first one names it. A chat that worked in two of its folders counts twice in the number of sessions. When you hide the amount in reports, for this chat or for another incognito chat in the project, that part is left out. The project's other sessions are always left out of the list of sessions. Its activity, edited files and diffs are left out. The bar on a card is left out when its amount is not the real one. The card of a session that started an incognito helper, or one in a hidden project, shows no amount and no helper names. When a session of another project worked on files in it, the Changes panel ("From the transcript"), the edited files and the activity feed leave those files out. A Git diff ("From Git") is hidden when its repository is in the project or contains it. A row whose project is not known is hidden too. The "Top tools" table of the report is left out while any session is incognito, also when no project is hidden: it counts the tools of all sessions, and a tool can be named after a project. Folders are compared by their text, so a hidden project that is reached through another spelling (a mapped drive, a UNC path, a junction) is not recognised. Text that sessions of other projects wrote can still name the project (titles, prompts, replies, commands). Totals still include the hidden sessions. The real data stays in the store and in the API; the page masks it, per browser. It is for screen sharing, not access control: anyone with the access token gets the real data.
- Forget a session. Click an ended session, then "Forget…", to delete what the dashboard keeps about it in words. Its counts stay in your totals. `forgetAfterDays` does the same for all old sessions. See [Forget sessions](privacy-and-security.md#forget-sessions).
- Forks and continued chats. A fork's transcript starts with a copy of its main session's history, and a chat that goes on in a new transcript (after a move to another folder, or when its context ran out) repeats the end of the old one. The dashboard finds that copy once per transcript and links the two; a fork with no copy is matched by its "<title> (fork)" name in the same project. It is a fork when both transcripts were used side by side, else a continuation. A fork keeps its own card with "fork of …" while it runs or is pinned; once ended, it folds into its main session's card ("+2 forks"). An ended older transcript folds into the card of the newest chat that continues it ("2 transcripts"), unless the older one is still running. In reports, forks and continued chats count as one session with their main session, and the session panel lists the links. Copied messages count once either way, for the session whose transcript file is older.
- Helpers. A session can run a script that starts more Claude Code sessions, for example to test something many times. Those get no cards of their own: the card of the session that started them says "3 helpers" while they run, with their names and how many are working when you point at it. The session panel lists the ones that run now. The card's value and steps include its helpers, also after they ended. The dashboard sees this from which program started which, so scripts need no setup. A helper that waits for your input, or that you pin, has a card of its own. Forks, sessions that you named, background sessions, and sessions in an editor, Windows Terminal or the Claude app that a session opened are never helpers. A plain console window that a session opened looks like a script: name or pin a session that you start in it yourself. When the program between the two ended before the dashboard saw the helper (it looks every 10 seconds, also with no page open, unless `backgroundScanMinutes` is 0), or when the session that started it has ended, a helper that still runs shows as a normal card. An excluded helper that runs is on the card too, but its value and steps are not in the card's numbers; when it has ended, it is in the list of excluded sessions. Apart from that, an excluded session does not share a card with one that is not excluded. A helper that saves no transcript shows no value or steps, because there is nothing to read them from. In reports, a helper is a session of its own.
- Session panel. Click a card to open it. Its amount, tokens, steps, prompts and tools count the same as the card: the older transcripts of the chat, its ended forks and its helpers too. "Includes" says how many of each. The prompt cache, the context chart, the lines and the files are of the current transcript only. When a helper is incognito or in a hidden project, the panel hides the amount and the tools. The tools are also hidden when a fork or an older transcript was in a hidden project.
- Changes: what the selected session changed, file by file. See [Changes panel](#changes-panel).
- Activity feed: prompts, replies and tool calls from the last 2 hours of the active sessions. The feed text is read from the end of a transcript when the file changes. The server keeps it in memory, already masked, until 10 minutes after the last feed request, and never writes it to disk. Common secret formats are masked. Set `feedShowText: false` to show only the event types.
- Token heat (output tokens/min), files touched today, and today's totals.

**Report**
- "Open in report" in the session panel opens the time range of that chat, with the projects of all that the panel counts (a chat that moved to another folder has more than one). Hidden projects, and the project of an incognito helper, are not selected. When the chat's own project is hidden, the report shows all projects. Other sessions in those projects are in the report too.
- One period, or two periods split at a point in time (for example "this week vs last week").
- The top has the short version: the estimated value, sessions and active hours, the value per day, the busiest day, the biggest project, the average prompt, and bars for projects, models and the most expensive sessions. **Show types** colors all bars by token type: cache read, cache write, uncached input and output.
- **All the numbers** opens the rest, described below. The page remembers both choices. A print and an exported file always have all the numbers and the token types.
- Raw tokens, weighted units and estimated value, each split into cache read / cache write / uncached input / output. Also the total input, an estimate of the tokens in your own messages, sessions, steps, active hours, prompts, tool calls, lines changed, compactions and rates. Breakdowns by day, model, project and tool.
- **Export HTML** writes a self-contained file with no scripts and a CSP that blocks all loading. It names your projects and the sessions in the report (their titles, up to 50; an untitled one has its project name), but leaves out the full folder paths and the text of prompts. Read it before you share it.

## Changes panel

The panel shows the files that Claude changed in the session with its edit tools (`Edit`, `MultiEdit`, `Write` and `NotebookEdit`), and what its subagents changed with `Edit` and `Write`. The file with the latest change comes first. It reads them from the session's transcript, and starts no other program for it.

- It does not show other changes in the folder: your own edits, or files that a shell command wrote.
- Each edit is shown as it was made. A later edit can have changed the same lines again.
- Failed edits are left out. The line counts are the same as in the session's details.
- The panel lists the 50 latest files. Only open files show lines: the latest 300 per file, and 2,000 for all open files together, so fold a file to make room for others. When the latest change alone is larger than that, its first lines are shown. **Show all lines** shows one file whole, up to 20,000 lines or 2 million characters, and does not count toward the 2,000; up to five files can be whole at the same time, with 5 million characters for all of them. Text that could not be checked for secrets is hidden, and the file says so. The counts cover everything, except files of a hidden project (see "Incognito sessions" above).
- Common secret formats are masked, as in the activity feed, also in file names and in the Git diff. See [what masking does not find](privacy-and-security.md). The text is not kept in the store.
- Claude Code deletes old transcripts. The panel then says that the transcript is gone.

For folders you trust, the panel can show the Git diff of the folder and its untracked files instead. List them in `config.local.json`, with full paths, and restart the dashboard:

```json
{
  "gitDiffFolders": ["C:\\work\\my-project"]
}
```

This covers the sessions in these folders and in the folders below them. The list is empty by default, because Git trusts the folder it runs in: a repository made for it can run programs or contact a network share. So list only folders whose content you trust. The dashboard also takes care itself: it runs Git read-only (`GIT_OPTIONAL_LOCKS=0`), with no prompts, hooks, filters or remote transports, and skips network paths. Use Git 2.45 or later.

The label in the panel says which one you see: "From the transcript" or "From Git". Set `diffEnabled: false` to turn the panel off.

## Numbers and how they are made

- **Steps** are API responses. Claude Code writes one transcript line per content block, so the lines are deduplicated on `message.id` + `requestId`.
- **Value** = tokens × list price from `pricing.json`. Cache writes are split into 5-minute and 1-hour writes, and fast mode is priced as such. This is what the usage would cost on the API. It is not your subscription bill. Update `pricing.json` when prices change.
- **Weighted units** use fixed weights, close to the price ratios: uncached input 1, cache write 1.25 (5 min) or 2 (1 h), cache read 0.1, output 5.
- **Input, total** is everything that was sent to the model: cache read, cache write and uncached input together. Each step sends the whole conversation again, so the same text counts many times. Uncached input is almost nothing, because Claude Code caches nearly the whole prompt: new text counts as cache write, at that price instead of the input price.
- **Your messages** is an estimate of the text that you typed or pasted, at 4 characters per token. No usage number has it: cache write also holds file contents, command output, the system prompt and Claude's own earlier replies. Images, slash commands and prompts from scripts (`claude -p`) are not in it. A prompt whose transcript was deleted before the dashboard measured it has no length: the row then says "over", or shows "–" when no prompt of the period has one.
- **Prompts**: what you typed, also while Claude worked. Slash commands, messages from programs and the tasks that Claude gives to subagents do not count.
- **Lines changed**: from the successful calls of the edit tools. For subagents, `Edit` and `Write` count, and the numbers are close, not exact: their transcripts have only the text of the call. So all lines of a file that `Write` replaced count as added, a `replace_all` counts one place, and a change inside a line can be off by a line.
- **Forks**: a fork starts with a copy of the history, and it can get copies of the subagent transcripts too. The copied steps count once, for the session that made them.
- **Active hours**: per session, the sum of the gaps between steps that are no longer than `activeGapMinutes`.
- **5-hour window**: opens at the first step after the previous window ended, rounded down to the full hour.
- **Weekly window**: repeats every 7 days from `weeklyResetAnchorUtc`.

## How the store is kept current

The first start reads all transcripts. On a large history (some GB) that can take a minute or more. After that, only new lines are read: every 2.5 s while the page is open, and every `backgroundScanMinutes` (default 5) while no page is open. While the page is open, the 2.5 s check looks only at the transcripts that grew in the last 30 minutes, and every 10 s all of them are checked. So a session that starts, or one that wakes up after a long pause, can take up to 10 s to show its first new numbers.

The page asks for news every 3 s. When nothing changed, the server answers with a few bytes and the page keeps what it has, for at most 10 s: rates, windows and the list of ended sessions also move with the clock, so the server then makes the whole answer again. The cost of the live view follows the use of the last week, not the size of the history. A change of the Git branch of a folder can take a little over a minute to show. So the store keeps counting sessions whose transcripts Claude Code later deletes, as long as the dashboard runs.
