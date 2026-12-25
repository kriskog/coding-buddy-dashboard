#Requires -Version 7.2
<#
.SYNOPSIS
    Runs the dashboard on made-up data, for screenshots and for trying it out.
.DESCRIPTION
    Builds a demo folder with invented projects (small Git repositories with uncommitted changes), Claude Code
    transcripts for the last 30 days, three live sessions and a plan reading, then serves the dashboard on that data.
    Needs Git on PATH. Nothing is read from your own Claude Code folder, and your own dashboard and its data stay as they are.
    While it runs, the "working" session keeps writing new steps, so the live view moves.
    The paths on the page are the demo folder's: pick a short, neutral -Root for screenshots.
.PARAMETER Root
    Demo folder. Created when missing; its contents are replaced. Default: %TEMP%\ccdash-demo.
.PARAMETER Port
    Port for the demo dashboard. Default: 8799.
.PARAMETER NoBrowser
    Does not open the browser. To sign in, open the address with #t= and the content of <Root>\data\token.
.PARAMETER Seed
    Seed for the made-up data, so screenshots can be made again. Default: 7.
#>
[CmdletBinding()]
param(
    [string]$Root = (Join-Path ([IO.Path]::GetTempPath()) 'ccdash-demo'),
    [int]$Port = 8799,
    [switch]$NoBrowser,
    [int]$Seed = 7
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $repo 'src\Load-Core.ps1')

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'The demo needs git on PATH.' }
# Before anything is deleted: a demo that still runs uses the folder and the port.
if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { throw "Port $Port is in use. Stop the other demo, or use -Port." }

$Root = [IO.Path]::GetFullPath($Root)
$claude = Join-Path $Root 'claude'
$data = Join-Path $Root 'data'
$repos = Join-Path $Root 'work'
# Only a folder this script made is emptied: it holds a marker file.
$marker = Join-Path $Root '.ccdash-demo'
if (Test-Path -LiteralPath $Root) {
    if (-not (Test-Path -LiteralPath $marker) -and @(Get-ChildItem -LiteralPath $Root -Force).Count -gt 0) {
        throw "$Root exists and is not a demo folder. Pick another -Root."
    }
    foreach ($d in $claude, $data, $repos) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
}
New-Item -ItemType Directory -Force -Path $Root, $claude, $data, $repos | Out-Null
Set-Content -LiteralPath $marker -Value 'Made by tools\dev\Start-Demo.ps1. Safe to delete.'

$rnd = [Random]::new($Seed)
$utf8 = [Text.UTF8Encoding]::new($false)
$now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$MIN = 60000L; $HOUR = 3600000L; $DAY = 86400000L
function Get-Iso([long]$ms) { [DateTimeOffset]::FromUnixTimeMilliseconds($ms).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture) }
function Get-Pick([object[]]$a) { $a[$rnd.Next($a.Count)] }
function ConvertTo-Line($o) { $o | ConvertTo-Json -Compress -Depth 20 }
function Join-Map($a, $b) { foreach ($k in $b.Keys) { $a[$k] = $b[$k] }; $a }

# ---------- projects: small Git repositories ----------
$projects = @(
    @{ name = 'orbit-api'; test = 'npm test'; files = @('src/server.ts', 'src/routes/tokens.ts', 'src/limits.ts', 'test/limits.test.ts', 'README.md') }
    @{ name = 'pixel-garden'; test = 'godot --headless --check-only'; files = @('game/main.gd', 'game/player.gd', 'game/garden.gd', 'shaders/water.gdshader', 'project.godot') }
    @{ name = 'ledger-cli'; test = 'python -m pytest -q'; files = @('ledger/cli.py', 'ledger/parse.py', 'ledger/report.py', 'tests/test_parse.py', 'pyproject.toml') }
    @{ name = 'docs-site'; test = 'hugo --quiet'; files = @('content/guide/install.md', 'content/guide/config.md', 'layouts/page.html', 'assets/site.css') }
)
# What the sessions change, for the Changes panel. An edit has the old and the new lines, a new file has only new ones.
$changes = @{
    'orbit-api'    = @(
        @{ file = 'src/limits.ts'; old = @('const MAX_REQUESTS = 100;'); new = @('export const WINDOW_MS = 60_000;', 'export const MAX_REQUESTS = 120;') }
        @{ file = 'src/limits.ts'; old = @('export function allow(bucket: Bucket): boolean {', '  bucket.count += 1;')
            new = @('export function allow(bucket: Bucket, now: number): boolean {', '  if (now - bucket.start >= WINDOW_MS) {', '    bucket.start = now;', '    bucket.count = 0;', '  }', '  bucket.count += 1;') }
        @{ file = 'src/routes/tokens.ts'; old = @('  const body = await req.json();'); new = @("  if (!allow(bucketFor(req.ip), Date.now())) return res.status(429).end();", '  const body = await req.json();') }
        @{ file = 'test/limits.test.ts'; new = @("import { allow } from '../src/limits';", '', "test('resets after the window', () => {", '  const b = { start: 0, count: 120 };', '  expect(allow(b, 1_000)).toBe(false);', '  expect(allow(b, 61_000)).toBe(true);', '});') }
    )
    'pixel-garden' = @(
        @{ file = 'game/garden.gd'; old = @('    moisture[tile] = 1.0'); new = @('    moisture[tile] = min(moisture.get(tile, 0.0) + 0.4, 1.0)') }
        @{ file = 'game/player.gd'; old = @('const SPEED = 80'); new = @('const SPEED = 96') }
        @{ file = 'shaders/water.gdshader'; new = @('shader_type canvas_item;', '', 'uniform vec2 player;', '', 'void fragment() {', '    float d = distance(UV, player);', '    COLOR.rgb += 0.05 * sin(d * 40.0 - TIME * 3.0);', '}') }
    )
    'ledger-cli'   = @(
        @{ file = 'ledger/parse.py'; old = @('    return Decimal(text)'); new = @('    text = text.strip().replace(".", "").replace(",", ".")', '    return Decimal(text)') }
        @{ file = 'ledger/cli.py'; old = @('commands = {"import": run_import}'); new = @('commands = {', '    "import": run_import,', '    "report": run_report,', '}') }
        @{ file = 'ledger/report.py'; new = @('from collections import defaultdict', '', '', 'def monthly(rows):', '    totals = defaultdict(int)', '    for row in rows:', '        totals[row.date.strftime("%Y-%m")] += row.amount', '    return dict(sorted(totals.items()))') }
    )
    'docs-site'    = @(
        @{ file = 'content/guide/install.md'; old = @('Run the installer.'); new = @('1. Download the installer.', '2. Run it and accept the defaults.', '3. Open a new terminal.') }
        @{ file = 'assets/site.css'; old = @('pre { overflow: hidden; }'); new = @('pre { overflow: auto; position: relative; }') }
        @{ file = 'content/guide/config.md'; new = @('# Configuration', '', '| Key | Default |', '|---|---|', '| `theme` | `light` |', '| `search` | `true` |') }
    )
}
# When a session has made all of these, it goes on with small edits that count up, so no two edits of a session are the same.
$tweaks = @{
    'orbit-api'    = @(@{ file = 'src/limits.ts'; text = 'const MAX_BURST = #;'; from = 10; step = 5 }, @{ file = 'src/routes/tokens.ts'; text = 'const TOKEN_TTL_S = #;'; from = 300; step = 60 })
    'pixel-garden' = @(@{ file = 'game/player.gd'; text = 'const REACH = #'; from = 16; step = 4 }, @{ file = 'game/garden.gd'; text = 'const DRY_SECONDS = #'; from = 30; step = 15 })
    'ledger-cli'   = @(@{ file = 'ledger/report.py'; text = 'PAGE_SIZE = #'; from = 20; step = 10 }, @{ file = 'ledger/cli.py'; text = 'MAX_ROWS = #'; from = 500; step = 250 })
    'docs-site'    = @(@{ file = 'assets/site.css'; text = 'pre { padding: #px; }'; from = 4; step = 2 }, @{ file = 'content/guide/install.md'; text = 'You need # MB of free disk space.'; from = 100; step = 50 })
}
foreach ($p in $projects) {
    $dir = Join-Path $repos $p.name
    $p.dir = $dir
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    foreach ($f in $p.files) {
        $path = Join-Path $dir $f
        New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
        $lines = 1..(12 + $rnd.Next(30)) | ForEach-Object { "// $($p.name) $f line $_" }
        [IO.File]::WriteAllLines($path, [string[]]$lines)
    }
    git -C $dir init -q -b main
    git -C $dir add -A
    # Without the user's own signing: it could ask for a passphrase.
    git -C $dir -c user.name=Demo -c user.email=demo@example.com -c commit.gpgsign=false commit -q -m 'Initial commit' 2>&1 | Out-Null
    if ($LASTEXITCODE) { throw "git commit failed in $dir. If you have global Git hooks, one of them can be the cause." }
}
# Uncommitted work for the Git view: the demo config trusts this one folder.
Add-Content -LiteralPath (Join-Path $repos 'pixel-garden\game\garden.gd') -Value @('', 'func water(tile: Vector2i) -> void:', '    moisture[tile] = min(moisture.get(tile, 0.0) + 0.4, 1.0)')

# ---------- transcripts ----------
$models = @('claude-opus-5-6', 'claude-opus-5-6', 'claude-opus-5-6', 'claude-sonnet-5-6', 'claude-fable-5-2')
$tools = @('Read', 'Read', 'Read', 'Edit', 'Edit', 'Bash', 'Bash', 'Grep', 'Glob', 'Write', 'TodoWrite', 'mcp__docs__search')
$prompts = @{
    'orbit-api'    = @('Add rate limiting to the token endpoint', 'Why does the refresh test fail on CI?', 'Move the limits into config and add tests', 'Review the error handling in routes')
    'pixel-garden' = @('Make the water shader ripple around the player', 'Plants should dry out over time', 'Fix the jitter when the camera follows', 'Add a watering can tool')
    'ledger-cli'   = @('Parse the bank CSV export with semicolons', 'Add a monthly report command', 'Handle negative amounts in the parser', 'Speed up the report for large files')
    'docs-site'    = @('Rewrite the install guide for Windows', 'Add a config reference page', 'Fix the broken links in the guide', 'Make the code blocks copyable')
}
$replies = @('Done. I added the check and a test for it.', 'The failure comes from a stale fixture; I updated it.', 'I moved it and kept the old name as an alias.', 'All tests pass now.', 'Here is what changed and why.')

function New-Usage([long]$ctx, [bool]$cold) {
    $cw = if ($cold) { $ctx } else { 800 + $rnd.Next(6000) }
    [ordered]@{
        input_tokens = 3 + $rnd.Next(400); cache_creation_input_tokens = $cw
        cache_creation = [ordered]@{ ephemeral_5m_input_tokens = 0; ephemeral_1h_input_tokens = $cw }
        cache_read_input_tokens = $(if ($cold) { 0 } else { $ctx }); output_tokens = 120 + $rnd.Next(2600); speed = 'standard'
    }
}

# One session: a prompt, then steps with tool calls, file edits and replies. Returns the last step time.
function Write-Session([string]$sid, $proj, [long]$start, [int]$steps, [string]$model, [string]$title, [string]$entry = 'cli', [bool]$withAgent = $false) {
    $cwd = $proj.dir
    $file = Join-Path $claude ("projects\{0}\{1}.jsonl" -f [CcDash.Store]::EncodeProjectDir($cwd), $sid)
    New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
    $out = [Collections.Generic.List[string]]::new()
    $base = [ordered]@{ sessionId = $sid; cwd = $cwd; gitBranch = 'main'; entrypoint = $entry; isSidechain = $false }
    if ($title) { $out.Add((ConvertTo-Line ([ordered]@{ type = 'custom-title'; customTitle = $title; sessionId = $sid }))) }
    $ts = $start; $ctx = 18000 + $rnd.Next(9000)
    $prompt = Get-Pick $prompts[$proj.name]
    $all = $changes[$proj.name]; $made = @(); $tweak = 0
    for ($i = 0; $i -lt $steps; $i++) {
        if ($i -eq 0 -or $rnd.Next(14) -eq 0) {
            $u = Join-Map ([ordered]@{ type = 'user'; uuid = [guid]::NewGuid().ToString(); timestamp = (Get-Iso $ts) }) $base
            $u.message = [ordered]@{ role = 'user'; content = $(if ($i -eq 0) { $prompt } else { Get-Pick $prompts[$proj.name] }) }
            $out.Add((ConvertTo-Line $u)); $ts += 4000 + $rnd.Next(20000)
        }
        $tool = Get-Pick $tools
        $tid = 'toolu_' + [guid]::NewGuid().ToString('N').Substring(0, 20)
        $target = Join-Path $cwd (Get-Pick $proj.files)
        $change = $null
        if ($tool -eq 'Edit' -or $tool -eq 'Write') {
            $open = @(0..($all.Count - 1) | Where-Object { $made -notcontains $_ -and [bool]$all[$_].old -eq ($tool -eq 'Edit') })
            if ($open.Count) { $at = Get-Pick $open; $made += $at; $change = $all[$at] }
            else {
                $t = $tweaks[$proj.name][$tweak % 2]
                $n = $t.from + $t.step * [Math]::Truncate($tweak / 2.0)
                $change = @{ file = $t.file; old = @($t.text.Replace('#', "$n")); new = @($t.text.Replace('#', "$($n + $t.step)")) }
                $tool = 'Edit'; $tweak++
            }
            $target = Join-Path $cwd $change.file.Replace('/', '\')
        }
        $toolInput = switch ($tool) {
            'Edit' { @{ file_path = $target; old_string = $change.old -join "`n"; new_string = $change.new -join "`n" } }
            'Write' { @{ file_path = $target; content = ($change.new -join "`n") + "`n" } }
            'Bash' { @{ command = (Get-Pick @($proj.test, $proj.test, 'git status', 'git diff --stat')); description = 'Run the check' } }
            'Grep' { @{ pattern = (Get-Pick @('allow\(', 'moisture', 'parse_amount', 'TODO')) } }
            'Glob' { @{ pattern = '**/*' } }
            'TodoWrite' { @{ todos = @() } }
            'mcp__docs__search' { @{ query = 'rate limit headers' } }
            default { @{ file_path = $target } }
        }
        $content = @(@{ type = 'tool_use'; id = $tid; name = $tool; input = $toolInput })
        if ($rnd.Next(5) -eq 0) { $content = @(@{ type = 'text'; text = (Get-Pick $replies) }) + $content }
        $cold = $i -gt 0 -and $rnd.Next(40) -eq 0
        $msgId = 'msg_' + [guid]::NewGuid().ToString('N')
        $a = Join-Map ([ordered]@{ type = 'assistant'; uuid = [guid]::NewGuid().ToString(); timestamp = (Get-Iso $ts) }) $base
        $a.requestId = 'req_' + $msgId.Substring(4, 20)
        $a.message = [ordered]@{ id = $msgId; model = $model; role = 'assistant'; content = $content; usage = (New-Usage $ctx $cold) }
        $out.Add((ConvertTo-Line $a))
        $ts += 1500 + $rnd.Next(5000)
        if ($change) {
            $r = Join-Map ([ordered]@{ type = 'user'; uuid = [guid]::NewGuid().ToString(); timestamp = (Get-Iso $ts) }) $base
            $r.message = [ordered]@{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = $tid; content = 'ok' }) }
            $r.toolUseResult = if ($tool -eq 'Write') { [ordered]@{ type = 'create'; filePath = $target; content = $toolInput.content; structuredPatch = @() } }
            else {
                # A last line that stays the same is context.
                $same = [int]($change.old[-1] -ceq $change.new[-1])
                $lines = @($change.old | Select-Object -SkipLast $same | ForEach-Object { "-$_" }) + @($change.new | Select-Object -SkipLast $same | ForEach-Object { "+$_" }) + @($change.new | Select-Object -Last $same | ForEach-Object { " $_" })
                [ordered]@{ filePath = $target; structuredPatch = @(@{ oldStart = 1; oldLines = $change.old.Count; newStart = 1; newLines = $change.new.Count; lines = $lines }) }
            }
            $out.Add((ConvertTo-Line $r))
        }
        $ctx += 900 + $rnd.Next(4000)
        if ($ctx -gt 160000 -and $rnd.Next(3) -eq 0) {
            $out.Add((ConvertTo-Line ([ordered]@{ type = 'system'; subtype = 'compact_boundary'; uuid = [guid]::NewGuid().ToString(); timestamp = (Get-Iso $ts); sessionId = $sid })))
            $ctx = 30000
        }
        $ts += 2000 + $rnd.Next(25000)
    }
    [IO.File]::AppendAllText($file, (($out -join "`n") + "`n"), $utf8)
    if ($withAgent) {
        $af = Join-Path (Split-Path $file) "$sid\subagents\agent-explore.jsonl"
        New-Item -ItemType Directory -Force -Path (Split-Path $af) | Out-Null
        $al = foreach ($k in 1..(6 + $rnd.Next(10))) {
            $at = $start + $k * 9000
            $m = 'msg_' + [guid]::NewGuid().ToString('N')
            ConvertTo-Line ([ordered]@{ type = 'assistant'; uuid = [guid]::NewGuid().ToString(); timestamp = (Get-Iso $at); sessionId = $sid; cwd = $cwd; isSidechain = $true; requestId = 'req_' + $m.Substring(4, 20)
                    message = [ordered]@{ id = $m; model = 'claude-haiku-5-5'; role = 'assistant'; content = @(@{ type = 'tool_use'; id = 'toolu_' + $m.Substring(4, 20); name = 'Grep'; input = @{ pattern = 'x' } }); usage = (New-Usage 9000 $false) } })
        }
        [IO.File]::WriteAllText($af, (($al -join "`n") + "`n"), $utf8)
    }
    return @{ file = $file; end = $ts; ctx = $ctx }
}

# Past sessions: about four a day over 30 days, more on weekdays.
for ($d = 30; $d -ge 1; $d--) {
    $dayStart = $now - $d * $DAY
    $count = if (([DateTimeOffset]::FromUnixTimeMilliseconds($dayStart).DayOfWeek) -in 'Saturday', 'Sunday') { $rnd.Next(3) } else { 3 + $rnd.Next(4) }
    for ($k = 0; $k -lt $count; $k++) {
        $p = Get-Pick $projects
        $start = $dayStart + (8 + $rnd.Next(10)) * $HOUR + $rnd.Next(60) * $MIN
        $title = if ($rnd.Next(3) -gt 0) { Get-Pick $prompts[$p.name] } else { $null }
        [void](Write-Session ([guid]::NewGuid().ToString()) $p $start (100 + $rnd.Next(250)) (Get-Pick $models) $title (Get-Pick @('cli', 'cli', 'claude-desktop')) ($rnd.Next(4) -eq 0))
    }
}
# Today: a few ended sessions, then three live ones.
foreach ($h in 7, 5, 4, 3, 2) {
    $p = Get-Pick $projects
    [void](Write-Session ([guid]::NewGuid().ToString()) $p ($now - $h * $HOUR) (100 + $rnd.Next(100)) 'claude-opus-5-6' (Get-Pick $prompts[$p.name]) 'cli' $true)
}
$live = @(
    @{ sid = [guid]::NewGuid().ToString(); proj = $projects[0]; status = 'busy'; title = 'Add rate limiting to the token endpoint'; ago = 70 }
    @{ sid = [guid]::NewGuid().ToString(); proj = $projects[1]; status = 'waiting'; title = 'Plants should dry out over time'; ago = 40 }
    @{ sid = [guid]::NewGuid().ToString(); proj = $projects[2]; status = 'idle'; title = 'Add a monthly report command'; ago = 25 }
)
foreach ($l in $live) {
    $steps = [int]($l.ago * 0.9)
    $r = Write-Session $l.sid $l.proj ($now - $l.ago * $MIN) $steps $(if ($l.status -eq 'waiting') { 'claude-fable-5-2' } else { 'claude-opus-5-6' }) $l.title 'cli' ($l.status -eq 'busy')
    $l.file = $r.file; $l.ctx = $r.ctx
}

# ---------- plan readings ----------
# The percentages come from the made-up use and budgets of about the size of a Max plan. So the maximum on each gauge
# is realistic on any day. Fable may take half of the week.
function Write-PlanReading([double]$FivePct, [double]$WeekPct, [double]$FablePct) {
    $at = $now - 12 * $MIN; $weekReset = $now + 2 * $DAY + 5 * $HOUR
    $rl = [ordered]@{ capturedAt = $at
        fiveHour = [ordered]@{ usedPct = $FivePct; resetsAt = $now + 2 * $HOUR + 20 * $MIN; capturedAt = $at }
        sevenDay = [ordered]@{ usedPct = $WeekPct; resetsAt = $weekReset; capturedAt = $at } }
    [IO.File]::WriteAllText((Join-Path $data 'ratelimits.json'), (ConvertTo-Line $rl), $utf8)
    $modelLimits = [ordered]@{ capturedAt = $at; windows = @([ordered]@{ name = 'Fable'; usedPct = $FablePct; resetsAt = $weekReset }) }
    [IO.File]::WriteAllText((Join-Path $data 'ratelimits-models.json'), (ConvertTo-Line $modelLimits), $utf8)
}
function Get-Percent([double]$Used, [double]$Budget) { [Math]::Clamp([Math]::Round(100 * $Used / $Budget), 5, 95) }

# ---------- live sessions: a hidden placeholder process stands in for Claude Code ----------
$psi = [Diagnostics.ProcessStartInfo]::new('pwsh', '-NoProfile -NonInteractive -Command Start-Sleep 86400')
$psi.CreateNoWindow = $true; $psi.UseShellExecute = $false
$holder = [Diagnostics.Process]::Start($psi)
$writer = $null
try {
    Start-Sleep -Milliseconds 500
    $sessDir = Join-Path $claude 'sessions'
    New-Item -ItemType Directory -Force -Path $sessDir | Out-Null
    $i = 0
    # The dashboard counts a session as live only when its process started before the session did.
    $started = [DateTimeOffset]::new($holder.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds() + 1000
    foreach ($l in $live) {
        $o = [ordered]@{ pid = $holder.Id; sessionId = $l.sid; cwd = $l.proj.dir; name = $l.title; status = $l.status; kind = 'interactive'; entrypoint = 'cli'
            startedAt = $started; updatedAt = $started; statusUpdatedAt = $started - $rnd.Next(5) * $MIN }
        [IO.File]::WriteAllText((Join-Path $sessDir "demo-$i.json"), (ConvertTo-Line $o), $utf8); $i++
    }

    # ---------- server ----------
    $cfg = [ordered]@{ port = $Port; claudeDir = $claude; dataDir = $data; wwwDir = (Join-Path $repo 'www'); pricingPath = (Join-Path $repo 'pricing.json')
        feedShowText = $true; activeGapMinutes = 5; backgroundScanMinutes = 0; fableWeight = 2.5
        # One folder shows the Git diff. The others show the changes from the transcripts, as by default.
        gitDiffFolders = @((Join-Path $repos 'pixel-garden')) }
    $config = [CcDash.Config]::FromJson(($cfg | ConvertTo-Json -Depth 5))
    $store = [CcDash.Store]::new($config, [CcDash.Pricing]::Load($config.PricingPath))
    $store.Load(); [void]$store.Scan()
    # A first reading of 50 %: the use up to it is then half of the budget that the dashboard works out.
    Write-PlanReading 50 50 50
    $w = [CcDash.Analytics]::new($store).Live().windows
    Remove-Item -LiteralPath (Join-Path $data 'plan-memory.json') -ErrorAction SilentlyContinue
    $fable = @($w.models)[0]
    Write-PlanReading (Get-Percent ($w.fiveHour.budgetUsd / 2) 180) (Get-Percent ($w.weekly.budgetUsd / 2) 1250) (Get-Percent ($fable.valueUsd - $fable.sinceUsd) 250)
    $server = [CcDash.Server]::new($store, [CcDash.Analytics]::new($store))
    $server.Start()
    Write-Host "Demo dashboard on $($server.BaseUrl) (data in $Root). Ctrl+C to stop."
    if (-not $NoBrowser) { Start-Process $server.Url }

    # The working session keeps going: a step every few seconds.
    $busy = $live[0]
    $writer = Start-ThreadJob -ScriptBlock {
        $session = $using:busy
        $sid = $session.sid; $cwd = $session.proj.dir; [long]$ctx = $session.ctx
        $rnd = [Random]::new($using:Seed + 1)
        $tools = 'Read', 'Edit', 'Bash', 'Grep', 'Edit'
        $limit = 120; $target = Join-Path $cwd 'src\limits.ts'
        while ($true) {
            Start-Sleep -Milliseconds (1800 + $rnd.Next(2500))
            $ts = [DateTimeOffset]::UtcNow.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
            $m = 'msg_' + [guid]::NewGuid().ToString('N')
            $ctx += 600 + $rnd.Next(2500)
            $tool = $tools[$rnd.Next($tools.Count)]
            $toolInput = switch ($tool) {
                'Bash' { @{ command = 'npm test' } }
                'Grep' { @{ pattern = 'allow\(' } }
                'Edit' { @{ file_path = $target; old_string = "export const MAX_REQUESTS = $limit;"; new_string = "export const MAX_REQUESTS = $($limit + 10);" } }
                default { @{ file_path = $target } }
            }
            $line = [ordered]@{ type = 'assistant'; uuid = [guid]::NewGuid().ToString(); timestamp = $ts; sessionId = $sid; cwd = $cwd; gitBranch = 'main'; entrypoint = 'cli'; isSidechain = $false
                requestId = 'req_' + $m.Substring(4, 20)
                message = [ordered]@{ id = $m; model = 'claude-opus-5-6'; role = 'assistant'
                    content = @(@{ type = 'tool_use'; id = 'toolu_' + $m.Substring(4, 20); name = $tool; input = $toolInput })
                    usage = [ordered]@{ input_tokens = 40; cache_creation_input_tokens = 1500; cache_creation = [ordered]@{ ephemeral_5m_input_tokens = 0; ephemeral_1h_input_tokens = 1500 }
                        cache_read_input_tokens = $ctx; output_tokens = 400 + $rnd.Next(3500); speed = 'standard' } } }
            [IO.File]::AppendAllText($session.file, (($line | ConvertTo-Json -Compress -Depth 20) + "`n"))
            if ($tool -eq 'Edit') {
                $line = [ordered]@{ type = 'user'; uuid = [guid]::NewGuid().ToString(); timestamp = $ts; sessionId = $sid; cwd = $cwd; gitBranch = 'main'; entrypoint = 'cli'; isSidechain = $false
                    message = [ordered]@{ role = 'user'; content = @(@{ type = 'tool_result'; tool_use_id = 'toolu_' + $m.Substring(4, 20); content = 'ok' }) }
                    toolUseResult = [ordered]@{ filePath = $target; structuredPatch = @(@{ oldStart = 3; oldLines = 1; newStart = 3; newLines = 1; lines = @("-$($toolInput.old_string)", "+$($toolInput.new_string)") }) } }
                [IO.File]::AppendAllText($session.file, (($line | ConvertTo-Json -Compress -Depth 20) + "`n"))
                $limit += 10
            }
        }
    }
    $server.Run()
}
finally {
    if ($writer) { Stop-Job $writer -ErrorAction SilentlyContinue; Remove-Job $writer -Force -ErrorAction SilentlyContinue }
    if (-not $holder.HasExited) { $holder.Kill() }
}
