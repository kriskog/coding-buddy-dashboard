#Requires -Version 7.2
<#
.SYNOPSIS
    Gets a fresh plan reading (ratelimits.json) from Claude Code's own /usage command.
.DESCRIPTION
    Runs `claude -p /usage` with no window and reads the limits from the text it prints: the 5-hour window ("Current
    session"), the week ("Current week (all models)") and the weeks per model ("Current week (Fable)"). /usage is a local
    command of Claude Code: it asks Anthropic for the limits with Claude Code's own login, sends no prompt to a model and
    uses no plan quota. This script never reads credentials. It starts no interactive session.

    The 5-hour window and the week go to <dataDir>\ratelimits.json, the same file that the status line writes
    (tools\statusline.ps1). The rule that mixes the two is in tools\lib\Plan-Reading.ps1. A new reading also goes to
    ratelimits-history.jsonl. The weeks per model go to ratelimits-models.json.

    Every run reads, also when Claude Code was not used since the last one. A run costs no quota and does not start a
    5-hour window, use on claude.ai or another computer moves the limits too, and after a window ended the next reading
    shows the new one. tools\Register-PlanReadingTask.ps1 runs it on a schedule.

    Prints one result, and keeps the last 200 in <dataDir>\plan-reading.log:
      updated      a % or a window changed.
      unchanged    the plan reports the same as the stored reading. Only its time is renewed.
      unreadable   a limit line is missing or has another form (a Claude Code update, an old version without these options, no
                   login, no network). Nothing stored for that limit changes. After two of these in a row, the dashboard
                   shows a warning by the weekly gauge.
      skipped      another run is in progress. This one is printed, but not logged.
      failed       the files in <dataDir> could not be written. Exit code 1; it is 0 for all others.
.PARAMETER DataDir
    Dashboard data folder. Default: dataDir from config.local.json / config.json, else <repo>\data.
.PARAMETER WorkingDirectory
    Folder the command runs in. Default: <repo>\.plan-reading (git-ignored). It is empty, so Claude Code finds no project
    files or settings in it, and the dashboard hides all sessions of this folder: Claude Code lists the command as a
    session while it runs. In another folder, it can show in the live list for some seconds.
.PARAMETER UsageCommand
    PowerShell command that prints Claude Code's /usage text.
    Default: claude --safe-mode --no-session-persistence -p /usage (no plugins or hooks, and no transcript).
.PARAMETER TimeoutSeconds
    How long the command can take before it is stopped. Default: 30.
#>
[CmdletBinding()]
param(
    [string]$DataDir,
    [string]$WorkingDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) '.plan-reading'),
    [ValidateNotNullOrEmpty()][string]$UsageCommand = 'claude --safe-mode --no-session-persistence -p /usage',
    [ValidateRange(1, 240)][int]$TimeoutSeconds = 30
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\Plan-Reading.ps1')

function Get-DataDir {
    if ($DataDir) { return [IO.Path]::GetFullPath($DataDir, $root) }
    foreach ($name in 'config.local.json', 'config.json') {
        $cfg = Read-JsonFile (Join-Path $root $name)
        if ($cfg -and $cfg['dataDir']) { return [IO.Path]::GetFullPath($cfg['dataDir'], $root) }
    }
    return Join-Path $root 'data'
}

$WorkingDirectory = [IO.Path]::GetFullPath($WorkingDirectory).TrimEnd('\')
$data = Get-DataDir
[void][IO.Directory]::CreateDirectory($data)
[void][IO.Directory]::CreateDirectory($WorkingDirectory)
$readingPath = Join-Path $data 'ratelimits.json'
$modelsPath = Join-Path $data 'ratelimits-models.json'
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

# Runs $UsageCommand with no window. Returns its text ('' on failure) and a note on what went wrong.
function Invoke-UsageCommand {
    $psi = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh -ErrorAction Stop).Source)
    foreach ($a in '-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-EncodedCommand', [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($UsageCommand))) { $psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = $null
    try {
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()   # a question gets no answer, so the command cannot wait for one
        $read = $p.StandardOutput.ReadToEndAsync(); $readErr = $p.StandardError.ReadToEndAsync()
        # A leftover child can keep the pipe open after the command exits: do not wait for it forever (the run lock is held).
        if (-not $p.WaitForExit($TimeoutSeconds * 1000) -or -not $read.Wait(5000)) {
            & taskkill.exe /T /F /PID $p.Id 2>&1 | Out-Null
            return @{ text = ''; note = "no answer in ${TimeoutSeconds}s" }
        }
        $note = if ($read.Result.Trim()) { '' } else { 'no output' }
        if ($note -and $readErr.Wait(1000)) {
            $first = ($readErr.Result -replace '\x1b\[[0-9;?]*[A-Za-z]', '').Trim() -split "`r?`n" | Select-Object -First 1
            if ($first) { $note += ': ' + $first.Substring(0, [Math]::Min(160, $first.Length)) }
        }
        return @{ text = $read.Result; note = $note }
    }
    catch { return @{ text = ''; note = $_.Exception.Message } }
    finally { if ($p) { $p.Dispose() } }
}

# A run that cannot read keeps the time of the first one in a row; the dashboard warns from the second on.
function Write-JobState([string]$Result, [long]$StartMs) {
    $count = 0; $since = 0L
    if ($Result -eq 'unreadable') {
        $old = Read-JsonFile $statePath
        try { if ($old) { $count = [int]$old['unreadableCount']; $since = [long]$old['unreadableSince'] } } catch { $count = 0; $since = 0L }
        if ($count -le 0 -or $since -le 0) { $count = 0; $since = $StartMs }
        $count++
    }
    $state = [ordered]@{ lastRunEnd = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); lastResult = $Result; unreadableCount = $count; unreadableSince = $since }
    Write-FileAtomic $statePath ($state | ConvertTo-Json -Compress)
}

function Format-Limit([string]$Name, $Window) { [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0} {1}%', $Name, $Window['usedPct']) }

$exitCode = 0
try {
    $startMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $run = Invoke-UsageCommand
    $usage = ConvertFrom-UsageText $run.text ([DateTime]::UtcNow)
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

    $stored = Read-JsonFile $readingPath
    $oldModels = Read-JsonFile $modelsPath
    $oldBefore = if ($oldModels -is [Collections.IDictionary]) { $oldModels['before'] } else { $null }
    $resets = @(Get-RecordedReset (Join-Path $data 'plan-resets.json'))
    $five = Merge-UsageWindow (ConvertTo-StoredWindow $stored 'fiveHour') $usage.fiveHour (ConvertTo-StoredWindow $oldBefore 'fiveHour') $nowMs $resets
    $week = Merge-UsageWindow (ConvertTo-StoredWindow $stored 'sevenDay') $usage.sevenDay (ConvertTo-StoredWindow $oldBefore 'sevenDay') $nowMs $resets

    # The weeks per model: as read. With none, or with one that cannot be read, the last ones stay, with their time.
    $keepModels = -not $usage.models.Count -or @($usage.unreadable | Where-Object { $_ -notin 'Current session', 'Current week (all models)' }).Count
    $windows = $usage.models; $modelsAt = $nowMs
    if ($keepModels -and $oldModels -is [Collections.IDictionary]) {
        $windows = @($oldModels['windows'] | Where-Object { $_ })
        if ($oldModels['capturedAt'] -gt 0) { $modelsAt = $oldModels['capturedAt'] }
    }
    elseif ($keepModels) { $windows = @() }
    $before = [ordered]@{}
    if ($five.before) { $before['fiveHour'] = $five.before }
    if ($week.before) { $before['sevenDay'] = $week.before }
    if ($windows.Count -or $before.Count -or $oldModels) {
        $rec = [ordered]@{ capturedAt = $modelsAt; windows = @($windows) }
        if ($before.Count) { $rec['before'] = $before }
        # This file first: from here on, a status line that repeats the % from before a fall is refused.
        if (-not $keepModels -or $five.changed -or $week.changed) { Write-FileAtomic $modelsPath ($rec | ConvertTo-Json -Compress -Depth 4) }
    }
    if ($usage.fiveHour -or $usage.sevenDay) {
        $line = ConvertTo-ReadingLine $five.window $week.window $nowMs
        Write-FileAtomic $readingPath $line
        if ($five.changed -or $week.changed) { Add-ReadingHistory (Join-Path $data 'ratelimits-history.jsonl') $line }
    }

    $list = { param($Items) (@($Items) | ForEach-Object { '{0}|{1}|{2}' -f $_['name'], [double]$_['usedPct'], $_['resetsAt'] }) -join ';' }
    $modelsChanged = -not $keepModels -and (& $list $usage.models) -cne $(if ($oldModels -is [Collections.IDictionary] -and $oldModels['windows']) { & $list $oldModels['windows'] } else { '' })
    $result = if ($usage.unreadable.Count) { 'unreadable' } elseif ($five.changed -or $week.changed -or $modelsChanged) { 'updated' } else { 'unchanged' }

    $parts = @()
    if ($usage.unreadable.Count) { $parts += "cannot read $($usage.unreadable -join ', ')" + $(if ($run.note) { " ($($run.note))" }) }
    if ($usage.fiveHour) { $parts += Format-Limit '5-hour' $usage.fiveHour }
    if ($usage.sevenDay) { $parts += Format-Limit 'week' $usage.sevenDay }
    if (-not $keepModels) { $parts += 'per model: ' + (@($usage.models | ForEach-Object { Format-Limit $_['name'] $_ }) -join ', ') }
    if (-not $parts.Count) { $parts += 'no window is open' }
    Write-JobState $result $startMs
    Write-Result "${result}: $($parts -join '; ')"
}
catch {
    $exitCode = 1
    try { Write-Result "failed: $($_.Exception.Message)" } catch { "failed: $($_.Exception.Message)" }
}
finally { $runLock.Dispose() }
exit $exitCode
