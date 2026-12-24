<#
.SYNOPSIS
    Claude Code status line that also records the plan's real usage limits for the dashboard.
.DESCRIPTION
    Claude Code runs this script and sends session JSON on stdin. On a subscription plan
    that JSON holds rate_limits.five_hour and rate_limits.seven_day (used_percentage, resets_at).
    The script writes them to <dataDir>\ratelimits.json, adds each new reading to <dataDir>\ratelimits-history.jsonl,
    and prints one short status line. tools\Update-PlanReading.ps1 writes the same file; the rule that mixes the two is in
    tools\lib\Plan-Reading.ps1.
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
. (Join-Path $PSScriptRoot 'lib\Plan-Reading.ps1')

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

# Each window keeps the time the plan reported its %: now for a new one. The dashboard needs it to tell a stale % from a new one.
$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
function ConvertTo-Window($w) {
    if ($null -eq $w -or $null -eq $w.used_percentage) { return $null }
    $resets = 0L
    if ($null -ne $w.resets_at) { $resets = [long]([double]$w.resets_at * 1000) }
    return [ordered]@{ usedPct = [double]$w.used_percentage; resetsAt = $resets; capturedAt = $nowMs }
}

$in = $null
try { $in = [Console]::In.ReadToEnd() | ConvertFrom-Json } catch { }

$five = $null; $week = $null
if ($in -and $in.rate_limits) {
    try {
        $five = ConvertTo-Window $in.rate_limits.five_hour
        $week = ConvertTo-Window $in.rate_limits.seven_day
    } catch { $five = $null; $week = $null }
    if ($five -or $week) {
        try {
            $dir = Get-DataDir
            if (Test-Path -LiteralPath $dir) {
                # Every Claude Code session runs this, and an idle session repeats its last (older) reading, so a reading
                # never replaces a newer one (Plan-Reading.ps1 has the rule).
                $target = Join-Path $dir 'ratelimits.json'
                $prev = Read-JsonFile $target
                $models = Read-JsonFile (Join-Path $dir 'ratelimits-models.json')
                $before = if ($models -is [Collections.IDictionary]) { $models['before'] } else { $null }
                $oldFive = ConvertTo-StoredWindow $prev 'fiveHour'
                $oldWeek = ConvertTo-StoredWindow $prev 'sevenDay'
                $f = Select-StatusLineWindow $oldFive $five (ConvertTo-StoredWindow $before 'fiveHour')
                $w = Select-StatusLineWindow $oldWeek $week (ConvertTo-StoredWindow $before 'sevenDay')
                if (-not [object]::ReferenceEquals($f, $oldFive) -or -not [object]::ReferenceEquals($w, $oldWeek)) {
                    $line = ConvertTo-ReadingLine $f $w $nowMs
                    Write-FileAtomic $target $line
                    Add-ReadingHistory (Join-Path $dir 'ratelimits-history.jsonl') $line
                }
            }
        } catch { }
    }
}
# The status line itself: model, then the plan windows when known.
$parts = @()
if ($in -and $in.model -and $in.model.display_name) { $parts += $in.model.display_name }
if ($five) { $parts += ('5h {0:0}%' -f $five.usedPct) }
if ($week) { $parts += ('wk {0:0}%' -f $week.usedPct) }
[Console]::Out.Write(($parts -join ' | '))
