#Requires -Version 7.2
<#
.SYNOPSIS
    Gets a fresh plan reading (ratelimits.json) by running a short, hidden Claude Code CLI session.
.DESCRIPTION
    The status line (tools\statusline.ps1) records the plan's usage % only in interactive CLI sessions,
    so this script starts one in a hidden window, waits until ratelimits.json changes, then kills it.
    It uses Claude Code's own login and token refresh; it never reads credentials.

    It runs only when Claude Code was used on this computer since its last run (a transcript under
    ProjectsDir is newer), so it does not start a 5-hour window by itself or spend quota while you are away.
    The first run always goes ahead. tools\Register-PlanReadingTask.ps1 runs it on a schedule.

    Output: 'updated', 'unchanged', 'stuck' or 'skipped', plus details. Exit code 0.
    Only one run at a time: a run that starts while another is going (the schedule and a manual -Force) is skipped,
    so neither closes the other's session.
.PARAMETER DataDir
    Dashboard data folder. Default: dataDir from config.local.json / config.json, else <repo>\data.
.PARAMETER ProjectsDir
    Where Claude Code writes transcripts. Default: projects in claudeDir from the config,
    else in $env:CLAUDE_CONFIG_DIR, else in ~\.claude (the same order as Start-Dashboard.ps1).
.PARAMETER WorkingDirectory
    Folder the session starts in. Default: <repo>\.plan-reading (git-ignored). Its own project folder keeps these
    sessions out of the other projects; the dashboard hides it. The folder needs its own trust: trusting the repo
    folder does not cover it. Accept "Do you trust this folder?" once by hand, from the same path the task uses.
.PARAMETER Command
    PowerShell command that starts the session. Default: claude --model haiku --no-chrome "Reply with just: ok (dashboard plan reading)"
    The prompt text (the last "...") also finds the session's processes when they leave its process tree, so keep it
    unusual: any process started during a run with that text in its command line is closed.
    Every model gets the plan reading; Haiku makes each run cost the least.
    A session that stops at a startup prompt (folder trust, a new dialog after an update, a login) gives no reading:
    run the same command once in a terminal to see and answer it.
.PARAMETER UsageCommand
    PowerShell command that prints Claude Code's /usage text. Default: claude -p /usage (a local command: no model call).
    Its "Current week (<model>): N% used · resets <time>" lines go to <dataDir>\ratelimits-models.json, and the
    "Current week (all models)" line goes there as "week": unlike the status line, it shows a % that fell (a limit reset). Runs in WorkingDirectory after the session. Empty: skip it.
.PARAMETER TimeoutSeconds
    How long to wait for a new reading before the session is killed. Default: 30.
.PARAMETER Force
    Run even when there was no activity since the last run.
#>
[CmdletBinding()]
param(
    [string]$DataDir,
    [string]$ProjectsDir,
    [string]$WorkingDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) '.plan-reading'),
    # --no-chrome: skips the one-time "Claude in Chrome extension detected" prompt, which nobody can answer in a hidden window.
    [string]$Command = 'claude --model haiku --no-chrome "Reply with just: ok (dashboard plan reading)"',
    [string]$UsageCommand = 'claude -p /usage',
    [int]$TimeoutSeconds = 30,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

# A value from config.local.json, else config.json; null when it is empty in both.
function Get-ConfigValue([string]$Key) {
    foreach ($name in 'config.local.json', 'config.json') {
        $p = Join-Path $root $name
        if (Test-Path -LiteralPath $p) {
            try { $v = (Get-Content -Raw -LiteralPath $p | ConvertFrom-Json).$Key } catch { $v = $null }
            if ($v) { return $v }
        }
    }
    return $null
}
function Get-DataDir {
    $d = if ($DataDir) { $DataDir } else { Get-ConfigValue 'dataDir' }
    if ($d) { return [IO.Path]::GetFullPath($d, $root) }
    return Join-Path $root 'data'
}
if (-not $ProjectsDir) {
    $claudeDir = Get-ConfigValue 'claudeDir'
    if (-not $claudeDir) { $claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' } }
    $ProjectsDir = Join-Path $claudeDir 'projects'
}

$ProjectsDir = [IO.Path]::GetFullPath($ProjectsDir).TrimEnd('\')
$WorkingDirectory = [IO.Path]::GetFullPath($WorkingDirectory).TrimEnd('\')
# Claude Code's transcript folder for a cwd: every character that is not a letter or digit becomes '-'.
$ownProjectDir = Join-Path $ProjectsDir ([regex]::Replace($WorkingDirectory, '[^A-Za-z0-9]', '-'))

# True when any transcript, other than this job's own, was written after $sinceUtc.
function Test-ActivitySince([DateTime]$sinceUtc) {
    if (-not (Test-Path -LiteralPath $ProjectsDir)) { return $false }
    foreach ($f in [IO.Directory]::EnumerateFiles($ProjectsDir, '*.jsonl', [IO.SearchOption]::AllDirectories)) {
        if ($f.StartsWith($ownProjectDir + '\', [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ([IO.File]::GetLastWriteTimeUtc($f) -gt $sinceUtc) { return $true }
    }
    return $false
}

function Get-WriteTime([string]$path) {
    if (Test-Path -LiteralPath $path) { return [IO.File]::GetLastWriteTimeUtc($path) }
    return [DateTime]::MinValue
}

$data = Get-DataDir
if (-not (Test-Path -LiteralPath $data)) { [void][IO.Directory]::CreateDirectory($data) }
$statePath = Join-Path $data 'plan-reading.json'
$logPath = Join-Path $data 'plan-reading.log'

# Prints the result and keeps the last 200 results in plan-reading.log.
function Write-Result([string]$text) {
    $text
    $lines = @()
    if (Test-Path -LiteralPath $logPath) { $lines = @(Get-Content -LiteralPath $logPath -Tail 199) }
    $lines += '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $text
    Set-Content -LiteralPath $logPath -Value $lines
}
$readingPath = Join-Path $data 'ratelimits.json'

# One run at a time. The lock is an open file with no sharing; Windows releases it when this process ends,
# also after a crash, so a stale lock cannot block later runs.
try {
    $runLock = [IO.File]::Open((Join-Path $data 'plan-reading.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
}
catch [IO.IOException] {
    # Printed only: the running one owns the log, and skip lines would push real results out of it.
    'skipped: another plan reading run is in progress'
    exit 0
}

$prev = $null
if (Test-Path -LiteralPath $statePath) {
    try { $prev = Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json } catch { $prev = $null }  # damaged: start over
}

if (-not $Force -and $prev) {
    $last = 0L
    try { $last = [long]$prev.lastRunEnd } catch { $last = 0L }
    if ($last -gt 0) {
        $lastUtc = [DateTimeOffset]::FromUnixTimeMilliseconds($last).UtcDateTime
        if (-not (Test-ActivitySince $lastUtc)) {
            Write-Result "skipped: no Claude Code activity since $($lastUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))"
            exit 0
        }
    }
}

$before = Get-WriteTime $readingPath
$startUtc = [DateTime]::UtcNow.AddSeconds(-1)
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
if (-not (Test-Path -LiteralPath $WorkingDirectory)) { [void][IO.Directory]::CreateDirectory($WorkingDirectory) }
# conhost --headless: a console with no window. -WindowStyle Hidden alone is not enough when Windows Terminal is
# the default terminal: it takes over the new console and can show a window. $proc is conhost; the session is its child.
$pwshPath = (Get-Command pwsh -ErrorAction Stop).Source
$proc = Start-Process (Join-Path $env:SystemRoot 'System32\conhost.exe') -WindowStyle Hidden -WorkingDirectory $WorkingDirectory -PassThru `
    -ArgumentList '--headless', "`"$pwshPath`"", '-NoProfile', '-EncodedCommand', $encoded
$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
$updated = $false
while ([DateTime]::UtcNow -lt $deadline) {
    if ((Get-WriteTime $readingPath) -ne $before) { $updated = $true; break }
    if ($proc.HasExited) { break }
    Start-Sleep -Milliseconds 500
}
if (-not $updated -and (Get-WriteTime $readingPath) -ne $before) { $updated = $true }

# Kill the whole tree (conhost -> pwsh -> claude -> node). The session is done once the reading is in.
if (-not $proc.HasExited) { & taskkill.exe /T /F /PID $proc.Id 2>&1 | Out-Null }
[void]$proc.WaitForExit(5000)

# Safety net: a session can leave the tree (for example when Windows Terminal takes over a console started by
# hand), and then taskkill /T misses it and it waits for minutes. Kill any process started during this run whose
# command line has the prompt text, the last "..." in $Command. Older processes, this script and its callers
# are never touched. Only a prompt-like text (12+ characters with a space) is used: a short or path-like match
# (a custom -Command with no prompt) could hit unrelated processes. A single-quoted prompt gives no sweep.
$swept = @()
$quoted = [regex]::Matches($Command, '"([^"]+)"')
$promptText = if ($quoted.Count -gt 0) { $quoted[$quoted.Count - 1].Groups[1].Value } else { '' }
if ($promptText.Length -ge 12 -and $promptText -match '\s') {
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CommandLine, CreationDate)
    $keep = [Collections.Generic.HashSet[int]]::new()
    $byId = @{}; foreach ($p in $all) { $byId[[int]$p.ProcessId] = $p }
    for ($id = $PID; $id -gt 0 -and $keep.Add($id); ) { $id = if ($byId.ContainsKey($id)) { [int]$byId[$id].ParentProcessId } else { 0 } }
    foreach ($p in $all) {
        if ($keep.Contains([int]$p.ProcessId) -or -not $p.CommandLine -or -not $p.CreationDate) { continue }
        if ($p.CreationDate.ToUniversalTime() -lt $startUtc) { continue }
        if ($p.CommandLine.Contains($promptText)) {
            & taskkill.exe /T /F /PID $p.ProcessId 2>&1 | Out-Null
            $swept += [int]$p.ProcessId
        }
    }
}

# A session that sent its prompt has created a transcript. None means it stopped before that:
# a startup prompt (folder trust, a new dialog after an update, a login) that nobody can answer in a hidden window.
function Test-TranscriptCreatedSince([DateTime]$sinceUtc) {
    if (-not (Test-Path -LiteralPath $ProjectsDir)) { return $false }
    foreach ($f in [IO.Directory]::EnumerateFiles($ProjectsDir, '*.jsonl', [IO.SearchOption]::AllDirectories)) {
        if ([IO.File]::GetCreationTimeUtc($f) -ge $sinceUtc) { return $true }
    }
    return $false
}
$result = if ($updated) { 'updated' } elseif (Test-TranscriptCreatedSince $startUtc) { 'unchanged' } else { 'stuck' }

$stuckCount = 0; $stuckSince = 0L
if ($result -eq 'stuck') {
    $prevCount = 0; $prevSince = 0L
    if ($prev) {
        try { $prevCount = [int]$prev.stuckCount; $prevSince = [long]$prev.stuckSince } catch { $prevCount = 0; $prevSince = 0L }
    }
    $stuckCount = $prevCount + 1
    $stuckSince = if ($prevCount -gt 0 -and $prevSince -gt 0) { $prevSince } else { [DateTimeOffset]::new($startUtc).ToUnixTimeMilliseconds() }
}

# The killed session may still have touched its transcript: start the activity check a bit later.
$end = [DateTimeOffset]::UtcNow.AddSeconds(5).ToUnixTimeMilliseconds()
$state = [ordered]@{ lastRunEnd = $end; lastResult = $result; stuckCount = $stuckCount; stuckSince = $stuckSince }
[IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json -Compress))

# ---------- per-model weekly limits from /usage ----------

# Reset text as /usage prints it ("Mar 3, 9am", "Mar 3, 9:30pm", "11:10pm"), in the time zone it names
# (IANA id), else local time. Returns Unix ms, or 0 when the text has another form.
function ConvertFrom-ResetText([string]$text, [string]$zone, [DateTime]$nowUtc) {
    $tz = [TimeZoneInfo]::Local
    if ($zone) { try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($zone) } catch { return 0L } }   # unknown zone: a guess would be wrong
    $t = ($text -replace '\s+', ' ').Trim() -replace '(?i)\s*(am|pm)$', '$1'
    $t = $t -replace '(?i)(am|pm)$', { $_.Value.ToUpperInvariant() }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $nowLocal = [TimeZoneInfo]::ConvertTimeFromUtc($nowUtc, $tz)
    $parsed = [DateTime]::MinValue
    if ([DateTime]::TryParseExact("$($nowLocal.Year) $t", [string[]]@('yyyy MMM d, htt', 'yyyy MMM d, h:mmtt'), $inv, 'None', [ref]$parsed)) {
        if ($parsed -lt $nowLocal.AddDays(-1)) { $parsed = $parsed.AddYears(1) }   # "Jan 2" read in late December
    }
    elseif ([DateTime]::TryParseExact($t, [string[]]@('htt', 'h:mmtt'), $inv, 'None', [ref]$parsed)) {
        $parsed = $nowLocal.Date + $parsed.TimeOfDay
        if ($parsed -lt $nowLocal) { $parsed = $parsed.AddDays(1) }
    }
    else { return 0L }
    try { $utc = [TimeZoneInfo]::ConvertTimeToUtc([DateTime]::SpecifyKind($parsed, 'Unspecified'), $tz) }
    catch { return 0L }   # a time inside a daylight saving gap
    return [DateTimeOffset]::new($utc).ToUnixTimeMilliseconds()
}

# The per-model lines of /usage: "Current week (Fable): 45% used · resets Mar 3, 9am (UTC)".
# The all-models line is left out here: ConvertFrom-UsageWeek reads it.
function ConvertFrom-UsageText([string]$text, [DateTime]$nowUtc) {
    $out = @()
    $text = $text -replace '\x1b\[[0-9;?]*[A-Za-z]', ''   # colour codes, if any
    foreach ($line in ($text -split "`r?`n")) {
        $m = [regex]::Match($line, '^\s*Current week \((?<name>[^)]+)\):\s*(?<pct>\d+(?:\.\d+)?)%\s*used\b(?:.*?\bresets\s+(?<reset>.+?)(?:\s*\((?<tz>[^)]+)\))?)?\s*$')
        if (-not $m.Success -or $m.Groups['name'].Value -match '^all models$') { continue }
        $resets = if ($m.Groups['reset'].Success) { ConvertFrom-ResetText $m.Groups['reset'].Value $m.Groups['tz'].Value $nowUtc } else { 0L }
        $out += [ordered]@{ name = $m.Groups['name'].Value.Trim(); usedPct = [double]::Parse($m.Groups['pct'].Value, [Globalization.CultureInfo]::InvariantCulture); resetsAt = $resets }
    }
    return , $out
}

# The all-models weekly line of /usage, or $null. The status line has it too, but never takes a lower % in the same
# window; this one is fresh on every run, so the dashboard sees a limit reset (a % that fell) in it.
function ConvertFrom-UsageWeek([string]$text, [DateTime]$nowUtc) {
    $text = $text -replace '\x1b\[[0-9;?]*[A-Za-z]', ''
    foreach ($line in ($text -split "`r?`n")) {
        $m = [regex]::Match($line, '^\s*Current week \(all models\):\s*(?<pct>\d+(?:\.\d+)?)%\s*used\b(?:.*?\bresets\s+(?<reset>.+?)(?:\s*\((?<tz>[^)]+)\))?)?\s*$')
        if (-not $m.Success -or -not $m.Groups['reset'].Success) { continue }
        $resets = ConvertFrom-ResetText $m.Groups['reset'].Value $m.Groups['tz'].Value $nowUtc
        if ($resets -le 0) { continue }   # a window the dashboard cannot place is no use
        return [ordered]@{ usedPct = [double]::Parse($m.Groups['pct'].Value, [Globalization.CultureInfo]::InvariantCulture); resetsAt = $resets }
    }
    return $null
}

# Runs $UsageCommand with no window and returns its output, or $null after 30 s or on failure.
function Invoke-UsageCommand {
    $psi = [Diagnostics.ProcessStartInfo]::new($pwshPath)
    foreach ($a in '-NoProfile', '-NonInteractive', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($UsageCommand))) { $psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = $null
    try {
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $read = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(30000)) { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null; return $null }
        # A leftover child can keep the pipe open after the command exits: do not wait for it forever (the run lock is held).
        if (-not $read.Wait(5000)) { & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null; return $null }
        return $read.Result
    }
    catch { return $null }
    finally { if ($p) { $p.Dispose() } }
}

$modelsNote = ''
# Best effort: nothing in this step may stop the run before its result is logged.
if ($UsageCommand) { try {
    $usageText = Invoke-UsageCommand
    $models = if ($usageText) { ConvertFrom-UsageText $usageText ([DateTime]::UtcNow) } else { @() }
    $weekAll = if ($usageText) { ConvertFrom-UsageWeek $usageText ([DateTime]::UtcNow) } else { $null }
    if ($models.Count -gt 0 -or $weekAll) {
        $modelsPath = Join-Path $data 'ratelimits-models.json'
        $windows = $models
        if ($models.Count -eq 0 -and (Test-Path -LiteralPath $modelsPath)) {
            # Only the week line this time: the last per-model reading stays.
            try { $windows = @((Get-Content -Raw -LiteralPath $modelsPath | ConvertFrom-Json).windows | Where-Object { $_ }) } catch { $windows = @() }
        }
        $rec = [ordered]@{ capturedAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); windows = $windows }
        if ($weekAll) { $rec.week = $weekAll }
        $tmp = "$modelsPath.$PID.tmp"
        [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Compress -Depth 4))
        Move-Item -LiteralPath $tmp -Destination $modelsPath -Force
        $modelsNote = '; per model: ' + (($models | ForEach-Object { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0} {1}%', $_.name, $_.usedPct) }) -join ', ')
        if ($weekAll) { $modelsNote += [string]::Format([Globalization.CultureInfo]::InvariantCulture, '; week {0}%', $weekAll.usedPct) }
    }
    else { $modelsNote = '; per model: no reading from /usage' }
} catch { $modelsNote = "; per model: failed ($($_.Exception.Message))" } }

$sweptNote = if ($swept.Count -gt 0) { " (also closed $($swept.Count) leftover process(es) outside the session's tree: PID $($swept -join ', '))" } else { '' }
$sweptNote += $modelsNote
switch ($result) {
    'updated' { Write-Result "updated: $readingPath$sweptNote" }
    'unchanged' { Write-Result "unchanged: the session ran, the plan reading is the same as before$sweptNote" }
    default { Write-Result "stuck: the session sent no prompt in ${TimeoutSeconds}s ($stuckCount run(s) in a row). In a terminal, run 'cd `"$WorkingDirectory`"; claude --model haiku --no-chrome `"hi`"' to see what it waits for.$sweptNote" }
}
$runLock.Dispose()
exit 0
