<#
.SYNOPSIS
    Claude Code status line that also records the plan's real usage limits for the dashboard.
.DESCRIPTION
    Claude Code runs this script and sends session JSON on stdin. On a subscription plan
    that JSON holds rate_limits.five_hour and rate_limits.seven_day (used_percentage, resets_at).
    The script writes them to <dataDir>\ratelimits.json, adds each new reading to <dataDir>\ratelimits-history.jsonl,
    and prints one short status line.
    It makes no network calls and reads no credentials.

    settings.json:
      "statusLine": { "type": "command", "command": "pwsh -NoProfile -File \"C:\\path\\to\\tools\\statusline.ps1\"" }
.PARAMETER DataDir
    Where to write ratelimits.json. Default: dataDir from config.local.json / config.json, else <repo>\data.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingEmptyCatchBlock', '', Justification = 'A status line must never fail.')]
param([string]$DataDir)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

function Get-DataDir {
    if ($DataDir) { return [IO.Path]::GetFullPath($DataDir, $root) }
    foreach ($name in 'config.local.json', 'config.json') {
        $p = Join-Path $root $name
        if (Test-Path -LiteralPath $p) {
            try { $d = (Get-Content -Raw -LiteralPath $p | ConvertFrom-Json).dataDir } catch { $d = $null }
            if ($d) { return [IO.Path]::GetFullPath($d, $root) }  # relative to the dashboard folder, as the server does
        }
    }
    return Join-Path $root 'data'
}

function ConvertTo-Window($w) {
    if ($null -eq $w -or $null -eq $w.used_percentage) { return $null }
    $resets = 0L
    if ($null -ne $w.resets_at) { $resets = [long]([double]$w.resets_at * 1000) }
    return [ordered]@{ usedPct = [double]$w.used_percentage; resetsAt = $resets }
}

$in = $null
try { $in = [Console]::In.ReadToEnd() | ConvertFrom-Json } catch { }

# Every Claude Code session runs this, and an idle session repeats its last (older) reading. So a reading never
# replaces a newer one: same window with a higher %, or a later window, wins.
function Select-Newer($old, $new) {
    if ($null -eq $new) { return $old }
    if ($null -eq $old -or $null -eq $old.usedPct -or $null -eq $old.resetsAt) { return $new }
    if ([long]$old.resetsAt -gt $new.resetsAt) { return $old }
    if ([long]$old.resetsAt -eq $new.resetsAt -and [double]$old.usedPct -ge $new.usedPct) { return $old }
    return $new
}

# Each window keeps the time the plan reported its %: now for the new reading, else the kept window's own time
# (older files have none: the time of the reading it came from). The dashboard needs it to tell a stale % from a new one.
function Add-WindowTime($chosen, $new, $prev, [long]$nowMs) {
    if ([object]::ReferenceEquals($chosen, $new)) { $at = $nowMs }
    elseif ($null -ne $chosen.capturedAt) { $at = [long]$chosen.capturedAt }
    elseif ($null -ne $prev -and $null -ne $prev.capturedAt) { $at = [long]$prev.capturedAt }
    else { $at = $nowMs }
    return [ordered]@{ usedPct = [double]$chosen.usedPct; resetsAt = [long]$chosen.resetsAt; capturedAt = $at }
}

# Every new reading also goes to a history file (one JSON line each), so the % at any past time can be looked up.
# Past HistoryMaxBytes, the older half is dropped. Several status lines can write at once: a line that loses the
# race is skipped (the next reading comes soon).
$HistoryMaxBytes = 4MB
function Add-ReadingHistory([string]$path, [string]$line) {
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try { $b = [Text.Encoding]::UTF8.GetBytes($line + "`n"); $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
        if ((Get-Item -LiteralPath $path).Length -gt $HistoryMaxBytes) {
            $lines = [IO.File]::ReadAllLines($path)
            $keep = $lines[[int]($lines.Length / 2)..($lines.Length - 1)]
            $tmp = "$path.$PID.tmp"
            [IO.File]::WriteAllLines($tmp, $keep)
            Move-Item -LiteralPath $tmp -Destination $path -Force
        }
    } catch { }
}

$five = $null; $week = $null
if ($in -and $in.rate_limits) {
    try {
        $five = ConvertTo-Window $in.rate_limits.five_hour
        $week = ConvertTo-Window $in.rate_limits.seven_day
    } catch { $five = $null; $week = $null }
    if ($five -or $week) {
        $tmp = $null
        try {
            $dir = Get-DataDir
            if (Test-Path -LiteralPath $dir) {
                $target = Join-Path $dir 'ratelimits.json'
                $prev = $null
                if (Test-Path -LiteralPath $target) { try { $prev = Get-Content -Raw -LiteralPath $target | ConvertFrom-Json } catch { } }
                $f = Select-Newer $prev.fiveHour $five
                $w = Select-Newer $prev.sevenDay $week
                $changed = -not $prev -or ($f -ne $prev.fiveHour) -or ($w -ne $prev.sevenDay)
                if ($changed) {
                    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
                    $rec = [ordered]@{ capturedAt = $nowMs }
                    if ($f) { $rec.fiveHour = Add-WindowTime $f $five $prev $nowMs }
                    if ($w) { $rec.sevenDay = Add-WindowTime $w $week $prev $nowMs }
                    $tmp = "$target.$PID.tmp"
                    $line = $rec | ConvertTo-Json -Compress
                    [IO.File]::WriteAllText($tmp, $line)
                    Move-Item -LiteralPath $tmp -Destination $target -Force
                    $tmp = $null
                    Add-ReadingHistory (Join-Path $dir 'ratelimits-history.jsonl') $line
                }
            }
        } catch { }
        finally { if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
    }
}
# The status line itself: model, then the plan windows when known.
$parts = @()
if ($in -and $in.model -and $in.model.display_name) { $parts += $in.model.display_name }
if ($five) { $parts += ('5h {0:0}%' -f $five.usedPct) }
if ($week) { $parts += ('wk {0:0}%' -f $week.usedPct) }
[Console]::Out.Write(($parts -join ' | '))
