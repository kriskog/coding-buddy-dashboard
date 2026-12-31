#Requires -Version 7.2
# Shared by statusline.ps1 and Update-PlanReading.ps1: the text of /usage, the rule that mixes the two sources of a plan
# reading, and the files they write.
#
# Two sources write ratelimits.json:
#   the status line   can have decimals and the exact reset time, but an idle session repeats its old reading;
#   /usage            is fresh on every run, but has whole percentages and a reset time as text.
# The rule, for each window (5-hour, week) on its own:
#   1. A later window wins over an earlier one. Two readings are for the same window when their reset times are at most
#      90 minutes apart. The exact reset time that is stored stays.
#   2. Status line, same window: only a higher % replaces the stored one.
#   3. /usage, same window: a % less than 1 point from the stored one agrees with it. The stored % stays, as it can be the
#      more exact one, and only its time is renewed. Any other % replaces the stored one, also a lower one: that is a limit reset.
#   4. After /usage lowered a %, the reading from before the fall is kept as "before" in ratelimits-models.json. Until the
#      window ends or passes that %, a status line % up to it can be an old one repeated, so it is not used.
#      The dashboard also needs "before", for its "Limit reset used?" note. So when the first of two falls has a recorded
#      reset (plan-resets.json), the second fall gets a "before" of its own. Its "maxPct" is then the higher % from before
#      the first fall, because an idle session can still repeat that one.

$SameWindowMs = 90 * 60000L

function Test-SameWindow($A, $B) { [Math]::Abs([long]$A['resetsAt'] - [long]$B['resetsAt']) -le $SameWindowMs }

# ---------- the text of /usage ----------

# Reset text as /usage prints it ("Mar 3, 9am", "Mar 3, 9:30pm", "11:10pm", "Jan 5, 2027, 9am"), in the time zone it names
# (IANA id), else local time. Returns Unix ms, or 0 when the text has another form.
function ConvertFrom-ResetText([string]$text, [string]$zone, [DateTime]$nowUtc) {
    $tz = [TimeZoneInfo]::Local
    if ($zone) { try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($zone.Trim()) } catch { return 0L } }   # unknown zone: a guess would be wrong
    $t = ($text -replace '\s+', ' ').Trim() -replace '(?i)\s*(am|pm)$', '$1'
    $t = $t -replace '(?i)(am|pm)$', { $_.Value.ToUpperInvariant() }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $nowLocal = [TimeZoneInfo]::ConvertTimeFromUtc($nowUtc, $tz)
    $parsed = [DateTime]::MinValue
    $best = $null
    # Claude Code writes the year when it is not this one. Without it, take the year that puts the time nearest to now:
    # "Jan 2" read in late December is next year, "Dec 31" read just after midnight on January 1 is last year.
    $years = ($nowLocal.Year - 1), $nowLocal.Year, ($nowLocal.Year + 1)
    if ($t -match '^(?<day>[a-z]+ \d{1,2}), (?<year>\d{4}), (?<time>.+)$') { $years = @($Matches['year']); $t = "$($Matches['day']), $($Matches['time'])" }
    foreach ($year in $years) {
        if (-not [DateTime]::TryParseExact("$year $t", [string[]]@('yyyy MMM d, htt', 'yyyy MMM d, h:mmtt'), $inv, 'None', [ref]$parsed)) { continue }
        if ($null -eq $best -or ($parsed - $nowLocal).Duration() -lt ($best - $nowLocal).Duration()) { $best = $parsed }
    }
    if ($null -eq $best) {
        if (-not [DateTime]::TryParseExact($t, [string[]]@('htt', 'h:mmtt'), $inv, 'None', [ref]$parsed)) { return 0L }
        $best = $nowLocal.Date + $parsed.TimeOfDay
        # A few minutes ago is a window that just ended, not one that ends tomorrow.
        if ($best -lt $nowLocal.AddMinutes(-10)) { $best = $best.AddDays(1) }
    }
    try { $utc = [TimeZoneInfo]::ConvertTimeToUtc([DateTime]::SpecifyKind($best, 'Unspecified'), $tz) }
    catch { return 0L }   # a time inside a daylight saving gap
    return [DateTimeOffset]::new($utc).ToUnixTimeMilliseconds()
}

# The three kinds of limit lines:
#   Current session: 12% used · 1h 5m of 5h · resets Mar 3, 9pm (UTC)
#   Current week (all models): 34% used · day 2 of 7 · resets Mar 8, 9am (UTC)
#   Current week (Fable): 45% used · resets Mar 8, 9am (UTC)
# A reset in another year has the year: "resets Jan 5, 2027, 9am (UTC)".
# Returns fiveHour and sevenDay (usedPct, resetsAt; null when not read), models (name, usedPct, resetsAt; 0: reset time
# unknown) and unreadable: the names of the lines that are missing or have another form. A 5-hour or weekly line with 0 %
# and no reset time is a window that has not started: it is null, but not unreadable.
function ConvertFrom-UsageText([string]$text, [DateTime]$nowUtc) {
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $nowMs = [DateTimeOffset]::new([DateTime]::SpecifyKind($nowUtc, 'Utc')).ToUnixTimeMilliseconds()
    $found = @{}; $models = @(); $bad = @(); $seen = @{}
    $text = $text -replace '\x1b\[[0-9;?]*[A-Za-z]', ''   # colour codes, if any
    foreach ($line in ($text -split "`r?`n")) {
        $m = [regex]::Match($line, '(?i)^\s*Current\s+(?:session|week\s*\((?<name>[^)]+)\))\s*:(?<rest>.*)$')
        if (-not $m.Success) { continue }
        $name = ($m.Groups['name'].Value -replace '\s+', ' ').Trim()
        $key = if (-not $m.Groups['name'].Success) { 'fiveHour' } elseif ($name -eq 'all models') { 'sevenDay' } else { '' }
        $label = if ($key -eq 'fiveHour') { 'Current session' } else { "Current week ($name)" }
        if ($seen.ContainsKey($label)) { continue }   # the first one counts
        $seen[$label] = $true
        $u = [regex]::Match($m.Groups['rest'].Value, '(?i)^\s*(?<pct>\d{1,4}(?:\.\d+)?)\s*%\s*used\b(?<tail>.*)$')
        if (-not $u.Success) { $bad += $label; continue }
        $pct = [double]::Parse($u.Groups['pct'].Value, $inv)
        $r = [regex]::Match($u.Groups['tail'].Value, '(?i)\bresets\s+(?<reset>.+?)(?:\s*\((?<tz>[^)]+)\))?\s*$')
        $resets = if ($r.Success) { ConvertFrom-ResetText $r.Groups['reset'].Value $r.Groups['tz'].Value $nowUtc } else { 0L }
        if (-not $key) { $models += [ordered]@{ name = $name; usedPct = $pct; resetsAt = $resets }; continue }
        if (-not $r.Success -and $pct -eq 0) { continue }
        # A time that cannot be the end of this window was not understood.
        $span = if ($key -eq 'fiveHour') { 5 * 3600000L } else { 7 * 86400000L }
        if ($resets -lt $nowMs - $SameWindowMs -or $resets -gt $nowMs + $span + $SameWindowMs) { $bad += $label; continue }
        $found[$key] = [ordered]@{ usedPct = $pct; resetsAt = $resets }
    }
    foreach ($label in 'Current week (all models)', 'Current session') { if (-not $seen.ContainsKey($label)) { $bad = @($label) + $bad } }
    return @{ fiveHour = $found['fiveHour']; sevenDay = $found['sevenDay']; models = $models; unreadable = $bad }
}

# ---------- the rule ----------

# A window from a file (a hashtable) with its own capture time (older files have none: the reading's), or null.
function ConvertTo-StoredWindow($Record, [string]$Name) {
    if ($Record -isnot [Collections.IDictionary]) { return $null }
    $w = $Record[$Name]
    if ($w -isnot [Collections.IDictionary] -or $null -eq $w['usedPct'] -or $null -eq $w['resetsAt']) { return $null }
    $at = if ($null -ne $w['capturedAt']) { $w['capturedAt'] } else { $Record['capturedAt'] }
    try {
        $window = [ordered]@{ usedPct = [double]$w['usedPct']; resetsAt = [long]$w['resetsAt']; capturedAt = [long]$at }
        if ($null -ne $w['maxPct']) { $window['maxPct'] = [double]$w['maxPct'] }
        return $window
    }
    catch { return $null }   # not numbers: the next reading replaces it
}

# The highest % that a session can still repeat after a fall.
function Get-HighestPct($Before) { [Math]::Max([double]$Before['usedPct'], [double]$Before['maxPct']) }

# The recorded limit resets (plan-resets.json, written by the dashboard), in Unix ms.
function Get-RecordedReset([string]$Path) {
    $file = Read-JsonFile $Path
    if ($file -is [Collections.IDictionary]) { foreach ($t in $file['resets']) { if ($t -is [long] -or $t -is [int]) { [long]$t } } }
}

# Status line: the stored window or the new one (rules 1, 2 and 4).
function Select-StatusLineWindow($Stored, $New, $Before) {
    if ($null -eq $New) { return $Stored }
    if ($null -eq $Stored) { return $New }
    if (-not (Test-SameWindow $Stored $New)) { if ($Stored['resetsAt'] -gt $New['resetsAt']) { return $Stored } else { return $New } }
    if ($Stored['usedPct'] -ge $New['usedPct']) { return $Stored }
    if ($null -ne $Before -and (Test-SameWindow $Before $Stored) -and $New['usedPct'] -le (Get-HighestPct $Before)) { return $Stored }
    return $New
}

# /usage (rules 1, 3 and 4): the window to store, the reading from before a fall, and whether the % or the window changed.
# Resets: the recorded limit resets.
function Merge-UsageWindow($Stored, $Fresh, $Before, [long]$NowMs, [long[]]$Resets = @()) {
    if ($null -eq $Fresh) { return @{ window = $Stored; before = $Before; changed = $false } }
    $new = [ordered]@{ usedPct = [double]$Fresh['usedPct']; resetsAt = [long]$Fresh['resetsAt']; capturedAt = $NowMs }
    if ($null -eq $Stored) { return @{ window = $new; before = $null; changed = $true } }
    if (-not (Test-SameWindow $Stored $Fresh)) {
        if ($Stored['resetsAt'] -gt $Fresh['resetsAt']) { return @{ window = $Stored; before = $Before; changed = $false } }
        return @{ window = $new; before = $null; changed = $true }
    }
    $new['resetsAt'] = $Stored['resetsAt']
    if ($null -ne $Before -and -not (Test-SameWindow $Before $Stored)) { $Before = $null }
    $diff = $new['usedPct'] - $Stored['usedPct']
    if ([Math]::Abs($diff) -lt 1) {
        $new['usedPct'] = $Stored['usedPct']
        return @{ window = $new; before = $Before; changed = $false }
    }
    if ($diff -lt 0) {
        if ($null -eq $Before) { $Before = $Stored }
        # After a second fall the first, higher reading stays, unless a reset is recorded between it and the stored one, or the
        # use has passed it since. Then the stored reading is the one from before this fall.
        elseif ($Stored['usedPct'] -ge $Before['usedPct'] -or
            @($Resets | Where-Object { $_ -gt $Before['capturedAt'] -and $_ -le $Stored['capturedAt'] }).Count) {
            $max = Get-HighestPct $Before
            $Before = [ordered]@{ usedPct = $Stored['usedPct']; resetsAt = $Stored['resetsAt']; capturedAt = $Stored['capturedAt'] }
            if ($max -gt $Stored['usedPct']) { $Before['maxPct'] = $max }
        }
    }
    elseif ($null -ne $Before -and $new['usedPct'] -ge (Get-HighestPct $Before)) { $Before = $null }
    return @{ window = $new; before = $Before; changed = $true }
}

# ---------- files ----------

# A JSON file as a hashtable, or null when it is missing or damaged.
function Read-JsonFile([string]$Path) {
    try { if (Test-Path -LiteralPath $Path) { return Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable } } catch { return $null }
    return $null
}

# Writes a file in one step, so no reader sees half of it.
function Write-FileAtomic([string]$Path, [string]$Text) {
    $tmp = "$Path.$PID.tmp"
    try {
        [IO.File]::WriteAllText($tmp, $Text)
        Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
    }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
}

# ratelimits.json as one line. Other tools read this file: keep its format.
function ConvertTo-ReadingLine($Five, $Week, [long]$NowMs) {
    $rec = [ordered]@{ capturedAt = $NowMs }
    if ($Five) { $rec['fiveHour'] = $Five }
    if ($Week) { $rec['sevenDay'] = $Week }
    return $rec | ConvertTo-Json -Compress
}

# Every new reading also goes to a history file (one JSON line each), so the % at any past time can be looked up.
# Past HistoryMaxBytes, the older half is dropped. Several writers can come at once: a line that loses the
# race is skipped (the next reading comes soon).
$HistoryMaxBytes = 4MB
function Add-ReadingHistory([string]$path, [string]$line) {
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try { $b = [Text.Encoding]::UTF8.GetBytes($line + "`n"); $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
        if ((Get-Item -LiteralPath $path).Length -gt $HistoryMaxBytes) {
            $lines = [IO.File]::ReadAllLines($path)
            Write-FileAtomic $path (($lines[[int]($lines.Length / 2)..($lines.Length - 1)] -join "`n") + "`n")
        }
    } catch { return }
}
