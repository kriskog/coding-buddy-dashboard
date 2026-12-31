#Requires -Version 7.2
<#
.SYNOPSIS
    Test suite for the C# core of the dashboard (src\Core.cs, src\Analytics.cs).
.DESCRIPTION
    No Pester dependency. All fixtures are synthetic and built under fresh temp dirs.
    Run:  pwsh -NoProfile -File tests\Run-Tests.ps1 [-Filter 'report:*'] [-Parallel]
    Exit code 1 when any test fails.
.PARAMETER Filter
    Run only the tests with a name like this.
.PARAMETER Parallel
    Run the tests in several processes at once, with a lower priority than your other programs.
.PARAMETER Jobs
    How many processes -Parallel starts. Default: a quarter of the logical processors, from 2 to 8.
.PARAMETER Shard
    Run one part of the tests, for example 2/4: the second of four parts. For a run that is spread over several computers.
.PARAMETER ClaimDir
    Only for the processes that -Parallel starts: the folder in which they agree who runs which test.
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'i', Justification = 'Counter used inside a ForEach-Object block.')]
param([string]$Filter = '*', [switch]$Parallel, [ValidateRange(0, 64)][int]$Jobs = 0, [ValidatePattern('^([1-9]\d?/[1-9]\d?)?$')][string]$Shard = '', [string]$ClaimDir = '')

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$PricingPath = Join-Path $RepoRoot 'pricing.json'
$ShardNo, $ShardCount = if ($Shard) { [int[]]($Shard -split '/') } else { 1, 1 }
if ($ShardNo -gt $ShardCount) { throw "-Shard $Shard : there are only $ShardCount parts" }
if (-not $Parallel) { . (Join-Path $RepoRoot 'src\Load-Core.ps1') }
Set-StrictMode -Version 3.0

$script:Results = [Collections.Generic.List[object]]::new()
$Utf8 = [Text.UTF8Encoding]::new($false)
$MS_MIN = 60000L; $MS_HOUR = 3600000L; $MS_DAY = 86400000L

# ---------------------------------------------------------------- harness

function Format-Val($v) { if ($null -eq $v) { '<null>' } elseif ($v -is [string]) { "'$v'" } else { "$v" } }
function Fail([string]$Message) { throw "ASSERT: $Message" }
function Assert-True($Cond, [string]$What) { if (-not $Cond) { Fail $What } }
function Assert-Equal($Actual, $Expected, [string]$What) {
    if (-not ($Actual -ceq $Expected)) { Fail "$What : expected $(Format-Val $Expected) but got $(Format-Val $Actual)" }
}
function Assert-Near([double]$Actual, [double]$Expected, [string]$What, [double]$Tol = 1e-9) {
    if ([math]::Abs($Actual - $Expected) -gt $Tol) { Fail "$What : expected $Expected but got $Actual" }
}
function Assert-SetEqual($Actual, $Expected, [string]$What) {
    $a = (@($Actual) | ForEach-Object { "$_" } | Sort-Object) -join ','
    $b = (@($Expected) | ForEach-Object { "$_" } | Sort-Object) -join ','
    if ($a -cne $b) { Fail "$What : expected [$b] but got [$a]" }
}
function Skip-Test([string]$Why) { throw "SKIP: $Why" }

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    if ($Name -notlike $Filter) { return }
    $script:Matched++
    if (($script:Matched - 1) % $ShardCount -ne $ShardNo - 1) { return }
    $script:Chosen++
    $claim = if ($ClaimDir) { Join-Path $ClaimDir $script:Matched }
    # The process that makes the file runs the test.
    if ($claim) { try { [IO.File]::Open("$claim.claim", 'CreateNew').Dispose() } catch [IO.IOException] { return } }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Invoke-TestBody $Name $Body
    if ($claim) { [IO.File]::WriteAllText("$claim.json", (@{ Name = $Name; Status = $script:Results[-1].Status; Seconds = $watch.Elapsed.TotalSeconds } | ConvertTo-Json)) }
}
$script:Matched = $script:Chosen = 0

function Invoke-TestBody([string]$Name, [scriptblock]$Body) {
    try {
        & $Body
        $script:Results.Add([pscustomobject]@{ Name = $Name; Status = 'PASS' })
        Write-Host "PASS  $Name" -ForegroundColor Green
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -like 'SKIP:*') {
            $script:Results.Add([pscustomobject]@{ Name = $Name; Status = 'SKIP' })
            Write-Host "SKIP  $Name ($($msg.Substring(5).Trim()))" -ForegroundColor Yellow
        }
        else {
            $script:Results.Add([pscustomobject]@{ Name = $Name; Status = 'FAIL' })
            Write-Host "FAIL  $Name" -ForegroundColor Red
            Write-Host "        $msg" -ForegroundColor Red
            Write-Host "        at line $($_.InvocationInfo.ScriptLineNumber)" -ForegroundColor DarkRed
        }
    }
}

# ---------------------------------------------------------------- fixture helpers

# All files of one run are in one folder of the temp folder, with a lock file that the run keeps open. A run that is stopped
# cannot clean up, but Windows closes its lock file. So the next run knows which folders nobody uses, and deletes them.
function New-RunDir([string]$Base) {
    $dir = Join-Path $Base ('ccdash-test-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    [void][IO.Directory]::CreateDirectory($dir)
    @{ dir = $dir; lock = [IO.File]::Open((Join-Path $dir 'run.lock'), 'CreateNew', 'ReadWrite', 'None') }
}
function Remove-StaleRunDir([string]$Base) {
    foreach ($d in [IO.DirectoryInfo]::new($Base).GetDirectories('ccdash-test-*')) {
        if ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        try {
            $lock = Join-Path $d.FullName 'run.lock'
            if ([IO.File]::Exists($lock)) { [IO.File]::Open($lock, 'Open', 'ReadWrite', 'None').Dispose() }
            # No lock file: a run that starts just now, or a folder that is only half deleted.
            elseif ($d.CreationTimeUtc -gt [DateTime]::UtcNow.AddHours(-1)) { continue }
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
        }
        catch { Write-Verbose "$($d.FullName): $($_.Exception.Message)" <# in use, or another run deletes it #> }
    }
}
$tempBase = [IO.Path]::GetTempPath()
Remove-StaleRunDir $tempBase

# Runs this script in several processes. Each one goes through all tests and runs those that no other has claimed.
function Invoke-ParallelRun([int]$Count) {
    $run = New-RunDir $tempBase
    $me = [Diagnostics.Process]::GetCurrentProcess(); $priority = $me.PriorityClass
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        # The processes that this one starts, and those that they start, get the same priority.
        $me.PriorityClass = 'BelowNormal'
        $script = $PSCommandPath; $filter = $Filter; $shard = $Shard
        1..$Count | ForEach-Object -ThrottleLimit $Count -Parallel {
            $block = [Collections.Generic.List[string]]::new()
            $options = @('-Filter', $using:filter, '-ClaimDir', ($using:run).dir) + $(if ($using:shard) { '-Shard', $using:shard })
            pwsh -NoProfile -File $using:script @options 2>&1 | ForEach-Object {
                # A failure and its details stay together, also when another process writes at the same time. What other programs
                # print between two tests is left out.
                if ("$_" -match '^(PASS|FAIL|SKIP)  |^Summary: ' -and $block.Count) {
                    if ($block[0] -like 'FAIL  *') { $block -join "`n" } elseif ($block[0] -match '^(PASS|SKIP)  ') { $block[0] }
                    $block.Clear()
                }
                if ("$_".Trim()) { $block.Add("$_") }
            }
            # A process that stopped before its summary: the last lines can say why.
            if ($block.Count -and $block[0] -notlike 'Summary: *') { $block -join "`n" }
        } | ForEach-Object {
            Write-Host $_ -ForegroundColor $(if ($_ -like 'PASS  *' -and $_ -notlike "*`n*") { 'Green' } elseif ($_ -like 'SKIP  *') { 'Yellow' } else { 'Red' })
        }
        $results = @(Get-ChildItem -LiteralPath $run.dir -Filter *.json | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName | ConvertFrom-Json })
        $done = @(Get-ChildItem -LiteralPath $run.dir -Filter *.total | ForEach-Object { [int](Get-Content -Raw -LiteralPath $_.FullName) })
    }
    finally {
        try { $me.PriorityClass = $priority } catch { Write-Verbose $_.Exception.Message }
        $run.lock.Dispose()
        Remove-Item -LiteralPath $run.dir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $by = @{ PASS = 0; FAIL = 0; SKIP = 0 }; foreach ($r in $results) { $by[$r.Status]++ }
    Write-Host ''
    Write-Host "Slowest: $(($results | Sort-Object Seconds -Descending | Select-Object -First 5 | ForEach-Object { "$([math]::Round($_.Seconds)) s  $($_.Name)" }) -join "`n         ")"
    Write-Host "Summary: $($by.PASS) passed, $($by.FAIL) failed, $($by.SKIP) skipped, $($results.Count) total, in $([math]::Round($watch.Elapsed.TotalSeconds)) s with $Count processes"
    # A process that stopped half way has no total, and its last test has no result.
    if ($done.Count -ne $Count -or @($done | Where-Object { $_ -ne $results.Count }).Count) {
        Write-Host "Not all tests ran: $($done.Count) of $Count processes came to the end." -ForegroundColor Red
        return 1
    }
    if ($by.FAIL) {
        Write-Host 'Failed tests:' -ForegroundColor Red
        $results | Where-Object Status -eq 'FAIL' | ForEach-Object { Write-Host "  - $($_.Name)" -ForegroundColor Red }
        return 1
    }
    0
}
if ($Parallel) { exit (Invoke-ParallelRun $(if ($Jobs) { $Jobs } else { [math]::Clamp([int][math]::Floor([Environment]::ProcessorCount / 4), 2, 8) })) }

$script:Run = New-RunDir $tempBase
# The programs that the tests start use the folder too. This process is the only one that sees the change.
$oldTemp = $env:TEMP, $env:TMP
# The "finally" is at the end of the file, and also runs after Ctrl+C. The tests between are not indented for it.
try {
$env:TEMP = $env:TMP = $script:Run.dir

function New-TempDir {
    $p = Join-Path $script:Run.dir ([guid]::NewGuid().ToString('N').Substring(0, 16))
    [void][IO.Directory]::CreateDirectory($p)
    $p
}
function Get-NowMs { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function Get-Ms([int]$Y, [int]$Mo, [int]$D, [int]$H = 0, [int]$Mi = 0, [int]$S = 0) {
    [DateTimeOffset]::new($Y, $Mo, $D, $H, $Mi, $S, [TimeSpan]::Zero).ToUnixTimeMilliseconds()
}
function Get-Iso([long]$Ms) {
    [DateTimeOffset]::FromUnixTimeMilliseconds($Ms).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
}
function ConvertTo-Plain($Obj) { [CcDash.J]::ToJson($Obj) | ConvertFrom-Json -Depth 30 }
$T0 = Get-Ms 2026 12 1 10

function ConvertTo-JsonLine($o) { $o | ConvertTo-Json -Compress -Depth 20 }

function New-Usage {
    param([long]$In = 10, [long]$Cw5 = 60, [long]$Cw1h = 40, [long]$Cr = 1000, [long]$Out = 50, [string]$Speed = 'standard', [switch]$NoSplit)
    $u = [ordered]@{ input_tokens = $In; cache_creation_input_tokens = ($Cw5 + $Cw1h) }
    if (-not $NoSplit) { $u['cache_creation'] = [ordered]@{ ephemeral_5m_input_tokens = $Cw5; ephemeral_1h_input_tokens = $Cw1h } }
    $u['cache_read_input_tokens'] = $Cr
    $u['output_tokens'] = $Out
    $u['speed'] = $Speed
    $u
}
function New-ToolUse { param([string]$Id, [string]$Name = 'Bash', $Data = @{ command = 'echo hi' }) @{ type = 'tool_use'; id = $Id; name = $Name; input = $Data } }
function New-TextBlock([string]$Text) { @{ type = 'text'; text = $Text } }

function New-AssistantLine {
    param([string]$Sid = 'S1', [string]$Uuid = ([guid]::NewGuid().ToString()), [Parameter(Mandatory)][long]$Ts,
        [string]$MsgId = ([guid]::NewGuid().ToString('N')), [string]$ReqId, [string]$Model = 'claude-opus-5-5',
        [object[]]$Content = @(), $Usage = $null, [string]$Cwd = 'C:\work\alpha', [string]$Branch = 'main', [string]$Entry = 'cli', [switch]$Side)
    if (-not $PSBoundParameters.ContainsKey('Usage')) { $Usage = New-Usage }
    if (-not $PSBoundParameters.ContainsKey('ReqId')) { $ReqId = 'req_' + $MsgId }
    $msg = [ordered]@{ id = $MsgId; model = $Model; role = 'assistant'; content = $Content; usage = $Usage }
    ConvertTo-JsonLine ([ordered]@{
            type = 'assistant'; sessionId = $Sid; uuid = $Uuid; timestamp = (Get-Iso $Ts); cwd = $Cwd; gitBranch = $Branch
            entrypoint = $Entry; isSidechain = [bool]$Side; requestId = $ReqId; message = $msg
        })
}
function New-UserLine {
    param([string]$Sid = 'S1', [string]$Uuid = ([guid]::NewGuid().ToString()), [Parameter(Mandatory)][long]$Ts, $Content = 'hello',
        $ToolUseResult = $null, [string]$Cwd = 'C:\work\alpha', [string]$Branch = 'main', [string]$Entry = 'cli', [switch]$Side, [switch]$Meta)
    $o = [ordered]@{ type = 'user'; sessionId = $Sid; uuid = $Uuid; timestamp = (Get-Iso $Ts); cwd = $Cwd; gitBranch = $Branch; entrypoint = $Entry; isSidechain = [bool]$Side }
    if ($Meta) { $o['isMeta'] = $true }
    $o['message'] = [ordered]@{ role = 'user'; content = $Content }
    if ($null -ne $ToolUseResult) { $o['toolUseResult'] = $ToolUseResult }
    ConvertTo-JsonLine $o
}
function New-EditResultLine {
    param([string]$Sid = 'S1', [string]$Uuid, [long]$Ts, $Result, [string]$Cwd = 'C:\work\alpha', [switch]$Side)
    New-UserLine -Sid $Sid -Uuid $Uuid -Ts $Ts -Cwd $Cwd -Side:$Side -ToolUseResult $Result -Content @(@{ type = 'tool_result'; tool_use_id = 'toolu_x'; content = 'done' })
}
# What Claude Code writes for a subagent: only the text of the result, no data about the change.
function New-PlainResultLine {
    param([string]$Sid = 'S1', [string]$Uuid, [long]$Ts, [string]$ToolId, $Text, [switch]$Failed)
    $block = [ordered]@{ type = 'tool_result'; tool_use_id = $ToolId; content = $Text }
    if ($Failed) { $block['is_error'] = $true }
    New-UserLine -Sid $Sid -Uuid $Uuid -Ts $Ts -Side -Content @($block)
}
# A prompt typed while Claude works, or with another Kind a message from a program.
function New-QueuedLine {
    param([string]$Sid = 'S1', [string]$Uuid, [long]$Ts, $Prompt = 'and one more thing', [string]$Kind = 'human', [string]$Mode = 'prompt', [switch]$Meta, [switch]$Side)
    $att = [ordered]@{ type = 'queued_command'; prompt = $Prompt; commandMode = $Mode; origin = @{ kind = $Kind } }
    if ($Meta) { $att['isMeta'] = $true }
    ConvertTo-JsonLine ([ordered]@{ type = 'attachment'; sessionId = $Sid; uuid = $Uuid; timestamp = (Get-Iso $Ts); cwd = 'C:\work\alpha'; isSidechain = [bool]$Side; attachment = $att })
}
function New-Patch([string[]]$Lines) { @{ oldStart = 1; oldLines = 1; newStart = 1; newLines = 1; lines = $Lines } }
function New-CompactLine { param([string]$Sid = 'S1', [string]$Uuid = 'u9', [long]$Ts) ConvertTo-JsonLine ([ordered]@{ type = 'system'; subtype = 'compact_boundary'; sessionId = $Sid; uuid = $Uuid; timestamp = (Get-Iso $Ts) }) }
function New-TitleLine([string]$Sid, [string]$Title) { ConvertTo-JsonLine ([ordered]@{ type = 'custom-title'; customTitle = $Title; sessionId = $Sid }) }

function Add-Lines([string]$Path, [string[]]$Lines) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [IO.File]::AppendAllText($Path, (($Lines -join "`n") + "`n"), $Utf8)
}
function Add-Bytes([string]$Path, [byte[]]$Bytes) {
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try { $fs.Write($Bytes, 0, $Bytes.Length) } finally { $fs.Dispose() }
}

function New-TestEnv {
    param([string]$Anchor = '', [int]$ActiveGap = 5, [bool]$FeedShowText = $true, $FiveHourBudget = $null, $WeeklyBudget = $null, $FableWeight = $null, [switch]$NoProjectsDir)
    $root = New-TempDir
    $claude = Join-Path $root 'claude'
    $data = Join-Path $root 'data'
    $proj = Join-Path $claude 'projects\C--work-alpha'
    if ($NoProjectsDir) { [void][IO.Directory]::CreateDirectory($claude) } else { [void][IO.Directory]::CreateDirectory($proj) }
    $c = [ordered]@{ claudeDir = $claude; dataDir = $data; pricingPath = $PricingPath; weeklyResetAnchorUtc = $Anchor; activeGapMinutes = $ActiveGap; feedShowText = $FeedShowText }
    if ($null -ne $FiveHourBudget) { $c['fiveHourBudgetUsd'] = $FiveHourBudget }
    if ($null -ne $WeeklyBudget) { $c['weeklyBudgetUsd'] = $WeeklyBudget }
    if ($null -ne $FableWeight) { $c['fableWeight'] = $FableWeight }
    $cfg = [CcDash.Config]::FromJson(($c | ConvertTo-Json -Compress))
    [pscustomobject]@{ Root = $root; ClaudeDir = $claude; DataDir = $data; ProjDir = $proj; Cfg = $cfg }
}
function Get-Pricing { [CcDash.Pricing]::Load($PricingPath) }
function New-Store($TestEnv) { [CcDash.Store]::new($TestEnv.Cfg, (Get-Pricing)) }
function New-LoadedStore($TestEnv) { $s = New-Store $TestEnv; $s.Load(); $s }
function Get-TranscriptPath($TestEnv, [string]$Sid, [string]$ProjName = 'C--work-alpha') { Join-Path $TestEnv.ClaudeDir "projects\$ProjName\$Sid.jsonl" }
function Get-SubagentPath($TestEnv, [string]$ParentSid, [string]$Agent = 'agent-x', [string]$ProjName = 'C--work-alpha') { Join-Path $TestEnv.ClaudeDir "projects\$ProjName\$ParentSid\subagents\$Agent.jsonl" }
function Get-Ev($Store, [string]$K) { @($Store.Events.Values | Where-Object { [string]$_.K -ceq $K }) }
function Get-StateOffset($TestEnv, [string]$Path) {
    $st = Get-Content -Raw (Join-Path $TestEnv.DataDir 'state.json') | ConvertFrom-Json
    # A hash of the path: the folder names the project.
    $key = '#' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Path.ToLowerInvariant()))).Substring(0, 32)
    foreach ($p in $st.offsets.PSObject.Properties) { if ($p.Name -eq $key) { return [long]$p.Value } }
    return $null
}
function New-StepObj {
    param([string]$Model = 'claude-opus-5-5', [long]$In = 0, [long]$Cw5 = 0, [long]$Cw1h = 0, [long]$Cr = 0, [long]$Out = 0, [switch]$Fast)
    $s = [CcDash.Step]::new()
    $s.Model = $Model; $s.In = $In; $s.Cw5 = $Cw5; $s.Cw1h = $Cw1h; $s.Cr = $Cr; $s.Out = $Out; $s.Fast = [bool]$Fast
    $s
}
function Get-DeadPid {
    $used = [Diagnostics.Process]::GetProcesses().Id
    $p = 2100000000
    while ($used -contains $p) { $p++ }
    $p
}
function Write-LiveSession($TestEnv, [string]$FileName, [int]$ProcId, [string]$Sid, [string]$Status, [string]$Name = '', [string]$Cwd = 'C:\work\alpha', [string]$NameSource = '', [string]$Kind = 'interactive') {
    $dir = Join-Path $TestEnv.ClaudeDir 'sessions'
    [void][IO.Directory]::CreateDirectory($dir)
    $now = Get-NowMs
    $o = [ordered]@{ pid = $ProcId; sessionId = $Sid; cwd = $Cwd; name = $Name; status = $Status; kind = $Kind; entrypoint = 'cli'; startedAt = $now; updatedAt = $now }
    if ($NameSource) { $o.nameSource = $NameSource }
    [IO.File]::WriteAllText((Join-Path $dir $FileName), ($o | ConvertTo-Json -Compress), $Utf8)
}

# Free ports, each another one: they are held until all are found.
function Get-FreePort([int]$Count = 1) {
    $all = @(1..$Count | ForEach-Object { $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $l })
    $all | ForEach-Object { $_.LocalEndpoint.Port; $_.Stop() }
}
function Get-PrivateField($Obj, [string]$Name) {
    $f = $Obj.GetType().GetField($Name, [Reflection.BindingFlags]'NonPublic,Public,Instance')
    if (-not $f) { Fail "$($Obj.GetType().Name) has no field $Name" }
    , $f.GetValue($Obj)
}
function Set-PrivateField($Obj, [string]$Name, $Value) {
    $f = $Obj.GetType().GetField($Name, [Reflection.BindingFlags]'NonPublic,Public,Instance')
    if (-not $f) { Fail "$($Obj.GetType().Name) has no field $Name" }
    $f.SetValue($Obj, $Value)
}

# Standard report-style step: 10000 in, 60000 cw5, 40000 cw1h, 1000000 cr, 50000 out = 1,160,000 raw, 1.86 USD on opus-5-5.
function New-StdStepLine {
    param([string]$Sid, [long]$Ts, [string]$MsgId, [object[]]$Tools = @(), [string]$Cwd = 'C:\work\alpha', [string]$Model = 'claude-opus-5-5', [switch]$Side)
    New-AssistantLine -Sid $Sid -Ts $Ts -MsgId $MsgId -Model $Model -Cwd $Cwd -Side:$Side -Content $Tools `
        -Usage (New-Usage -In 10000 -Cw5 60000 -Cw1h 40000 -Cr 1000000 -Out 50000)
}
function Write-MixedFixture($TestEnv) {
    $f = Get-TranscriptPath $TestEnv 'S1'
    Add-Lines $f @(
        (New-TitleLine S1 'Mixed session'),
        (New-UserLine -Uuid 'mp1' -Ts $T0 -Content 'please fix it'),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'mm1' -Content @((New-ToolUse 'mt1' 'Edit' @{ file_path = 'C:\work\alpha\a.txt' }), (New-ToolUse 'mt2' 'mcp__srv__lookup')) -Usage (New-Usage -Out 5)),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'mm1' -Content @((New-TextBlock 'done')) -Usage (New-Usage -Out 40)),
        (New-AssistantLine -Ts ($T0 + 5000) -MsgId 'mm2' -Usage (New-Usage -Speed fast -Out 77)),
        (New-EditResultLine -Uuid 'me1' -Ts ($T0 + 2000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-old', '+new', '+new2', ' ctx'))) }),
        (New-CompactLine -Uuid 'mc1' -Ts ($T0 + 3000))
    )
    $sub = Get-SubagentPath $TestEnv 'S1'
    Add-Lines $sub @(
        (New-AssistantLine -Sid 'ignored' -Ts ($T0 + 4000) -MsgId 'ms1' -Side -Content @((New-ToolUse 'mt3' 'Read')) -Usage (New-Usage -Out 9))
    )
}

# ---------------------------------------------------------------- config, J helpers

Test-Case 'config: defaults when keys are missing' {
    $c = [CcDash.Config]::FromJson('{}')
    Assert-Equal $c.Port 8787 'port'
    Assert-Equal $c.ActiveGapMinutes 5 'gap'
    Assert-Equal $c.FeedShowText $true 'feedShowText'
    Assert-Equal $c.ClaudeDir '' 'claudeDir'
    Assert-Equal $c.FiveHourBudgetUsd $null 'five budget'
    Assert-Equal ($c.HeatThresholds -join ',') '500,2000,5000' 'heat'
}
Test-Case 'config: values are parsed' {
    $c = [CcDash.Config]::FromJson('{"port":9000,"claudeDir":"C:\\x","dataDir":"D:\\d","pricingPath":"p.json","fiveHourBudgetUsd":12.5,"weeklyBudgetUsd":100,"feedShowText":false,"activeGapMinutes":10,"heatThresholdsOutputPerMin":[1,2,3],"weeklyResetAnchorUtc":"2026-11-02T08:00:00Z"}')
    Assert-Equal $c.Port 9000 'port'
    Assert-Equal $c.ClaudeDir 'C:\x' 'claudeDir'
    Assert-Equal $c.DataDir 'D:\d' 'dataDir'
    Assert-Equal $c.PricingPath 'p.json' 'pricing'
    Assert-Near $c.FiveHourBudgetUsd 12.5 'five'
    Assert-Near $c.WeeklyBudgetUsd 100 'weekly'
    Assert-Equal $c.FeedShowText $false 'feedShowText'
    Assert-Equal $c.ActiveGapMinutes 10 'gap'
    Assert-Equal ($c.HeatThresholds -join ',') '1,2,3' 'heat'
    Assert-Equal $c.WeeklyResetAnchorUtc '2026-11-02T08:00:00Z' 'anchor'
}
Test-Case 'config: explicit nulls keep defaults' {
    $c = [CcDash.Config]::FromJson('{"fiveHourBudgetUsd":null,"weeklyBudgetUsd":null,"claudeDir":null}')
    Assert-Equal $c.FiveHourBudgetUsd $null 'five'
    Assert-Equal $c.ClaudeDir '' 'claudeDir'
}
Test-Case 'config: forgetAfterDays is off by default, and a wrong value is refused' {
    foreach ($json in '{}', '{"forgetAfterDays":null}', '{"forgetAfterDays":0}') { Assert-Equal ([CcDash.Config]::FromJson($json).ForgetAfterDays) 0 $json }
    Assert-Equal ([CcDash.Config]::FromJson('{"forgetAfterDays":90}').ForgetAfterDays) 90 'days'
    foreach ($bad in '"90"', '-1', '1.5', 'true', '99999999999') {
        $msg = ''
        try { [void][CcDash.Config]::FromJson("{`"forgetAfterDays`":$bad}") } catch { $msg = "$_" }
        Assert-True ($msg -like '*forgetAfterDays must be*') "refused: $bad ($msg)"
    }
}
Test-Case 'J: ParseTs and CountLines' {
    Assert-Equal ([CcDash.J]::ParseTs('2026-12-01T10:00:00.000Z')) $T0 'zulu'
    Assert-Equal ([CcDash.J]::ParseTs('2026-12-01T11:00:00+01:00')) $T0 'offset'
    Assert-Equal ([CcDash.J]::ParseTs('2026-12-01T10:00:00')) $T0 'no zone is UTC'
    Assert-Equal ([CcDash.J]::ParseTs('2026-12-01T10:00:00.250Z')) ($T0 + 250) 'millis'
    Assert-Equal ([CcDash.J]::ParseTs('garbage')) 0 'garbage'
    Assert-Equal ([CcDash.J]::ParseTs($null)) 0 'null'
    Assert-Equal ([CcDash.J]::CountLines("a`nb`nc")) 3 'no trailing nl'
    Assert-Equal ([CcDash.J]::CountLines("a`nb`n")) 2 'trailing nl'
    Assert-Equal ([CcDash.J]::CountLines('')) 0 'empty'
    Assert-Equal ([CcDash.J]::CountLines('x')) 1 'single'
}
Test-Case 'Store: ShortTool and ProjectName' {
    Assert-Equal ([CcDash.Store]::ShortTool('Edit')) 'Edit' 'plain'
    Assert-Equal ([CcDash.Store]::ShortTool('mcp__srv__do_thing')) 'do_thing' 'mcp'
    Assert-Equal ([CcDash.Store]::ShortTool('mcp__ccd_session__list_start_targets')) 'list_start_targets' 'mcp underscore server'
    Assert-Equal ([CcDash.Store]::ShortTool('mcp__x')) 'mcp__x' 'mcp without tool'
    Assert-Equal ([CcDash.Store]::ShortTool($null)) 'tool' 'null'
    Assert-Equal ([CcDash.Store]::ShortTool('')) 'tool' 'empty'
    Assert-Equal ([CcDash.Store]::ProjectName('C:\work\alpha')) 'alpha' 'win path'
    Assert-Equal ([CcDash.Store]::ProjectName('C:\work\alpha\')) 'alpha' 'trailing backslash'
    Assert-Equal ([CcDash.Store]::ProjectName('/home/u/proj/')) 'proj' 'posix'
    Assert-Equal ([CcDash.Store]::ProjectName('C:\')) 'C:' 'drive root'
    Assert-Equal ([CcDash.Store]::ProjectName('')) '(unknown)' 'empty'
    Assert-Equal ([CcDash.Store]::ProjectName($null)) '(unknown)' 'null'
}
Test-Case 'Store: PromptText (static)' {
    $cases = @(
        @{ J = '{"content":"hi there"}'; Exp = 'hi there' },
        @{ J = '{"content":[{"type":"text","text":"first"},{"type":"text","text":"second"}]}'; Exp = 'first' },
        @{ J = '{"content":[{"type":"text","text":"<system-reminder>x</system-reminder>"},{"type":"text","text":"real"}]}'; Exp = 'real' },
        @{ J = '{"content":[{"type":"text","text":"hello"},{"type":"tool_result","content":"x"}]}'; Exp = $null },
        @{ J = '{"content":[{"type":"tool_result","content":"x"}]}'; Exp = $null },
        @{ J = '{"content":"<command-name>/clear</command-name>"}'; Exp = $null },
        @{ J = '{"content":"   "}'; Exp = $null },
        @{ J = '{"content":42}'; Exp = $null },
        @{ J = '{"role":"user"}'; Exp = $null }
    )
    foreach ($c in $cases) {
        $doc = [System.Text.Json.JsonDocument]::Parse($c.J)
        $r = [CcDash.Store]::PromptText($doc.RootElement)
        $doc.Dispose()
        Assert-Equal $r $c.Exp "PromptText $($c.J)"
    }
}

# ---------------------------------------------------------------- 1. ingest

Test-Case 'ingest: dedupe on message.id + requestId keeps the copy with the highest output' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $l1 = New-AssistantLine -Ts $T0 -MsgId 'msg_1' -ReqId 'req_1' -Content @((New-ToolUse 'toolu_1' 'Edit' @{ file_path = 'C:\work\alpha\a.txt' })) -Usage (New-Usage -In 10 -Out 5)
    $l2 = New-AssistantLine -Ts $T0 -MsgId 'msg_1' -ReqId 'req_1' -Content @((New-TextBlock 'text')) -Usage (New-Usage -In 10 -Out 30)
    $l3 = New-AssistantLine -Ts $T0 -MsgId 'msg_1' -ReqId 'req_1' -Content @((New-ToolUse 'toolu_2' 'Read')) -Usage (New-Usage -In 11 -Out 50)
    $m2hi = New-AssistantLine -Ts ($T0 + 1000) -MsgId 'msg_2' -ReqId 'req_2' -Content @((New-ToolUse 'toolu_3' 'Bash'), (New-ToolUse 'toolu_4' 'mcp__srv__lookup')) -Usage (New-Usage -Out 80)
    $m2lo = New-AssistantLine -Ts ($T0 + 1000) -MsgId 'msg_2' -ReqId 'req_2' -Content @((New-TextBlock 'x')) -Usage (New-Usage -Out 20)
    $other = New-AssistantLine -Ts ($T0 + 2000) -MsgId 'msg_1' -ReqId 'req_9' -Usage (New-Usage -Out 7)
    Add-Lines $f @($l1, $l2, $l3, $l1, $m2hi, $m2lo, $other)   # $l1 again = replayed line; msg_2: high copy first
    $s = New-LoadedStore $e
    [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 3 'step count'
    Assert-Equal $s.Steps['msg_1:req_1'].Out 50 'msg_1 out'
    Assert-Equal $s.Steps['msg_1:req_1'].In 11 'msg_1 In taken from the kept copy'
    Assert-Equal $s.Steps['msg_2:req_2'].Out 80 'msg_2 out (high copy first)'
    Assert-Equal $s.Steps['msg_1:req_9'].Out 7 'same message id, other request id'
    $t = Get-Ev $s 't'
    Assert-SetEqual ($t | ForEach-Object Key) @('toolu_1', 'toolu_2', 'toolu_3', 'toolu_4') 'tool events per tool_use id'
    Assert-Equal $s.Events['toolu_1'].File 'Edit' 'tool name'
    Assert-Equal $s.Events['toolu_4'].File 'lookup' 'mcp short name'
    Assert-Equal $s.Events['toolu_1'].Sid 'S1' 'tool sid'
    Assert-Equal $s.Events['toolu_1'].Agent $false 'tool agent'
}
Test-Case 'ingest: usage fields, model, fast speed, cache write split' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @(
        (New-AssistantLine -Ts $T0 -MsgId 'a' -Usage (New-Usage -In 10 -Cw5 60 -Cw1h 40 -Cr 1000 -Out 50)),
        (New-AssistantLine -Ts ($T0 + 1) -MsgId 'b' -Usage (New-Usage -In 1 -Cw5 100 -Cw1h 0 -Cr 2 -Out 3 -Speed fast -NoSplit) -Model 'claude-opus-4-8')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $a = $s.Steps['a:req_a']; $b = $s.Steps['b:req_b']
    Assert-Equal $a.In 10 'a.In'; Assert-Equal $a.Cw5 60 'a.Cw5'; Assert-Equal $a.Cw1h 40 'a.Cw1h'
    Assert-Equal $a.Cr 1000 'a.Cr'; Assert-Equal $a.Out 50 'a.Out'
    Assert-Equal $a.Cw 100 'a.Cw'; Assert-Equal $a.Raw 1160 'a.Raw'; Assert-Equal $a.Context 1110 'a.Context'
    Assert-Equal $a.Model 'claude-opus-5-5' 'model'; Assert-Equal $a.Fast $false 'a.Fast'; Assert-Equal $a.Agent $false 'a.Agent'
    Assert-Equal $a.Sid 'S1' 'sid'; Assert-Equal $a.Cwd 'C:\work\alpha' 'cwd'; Assert-Equal $a.Ts $T0 'ts'
    Assert-Equal $b.Fast $true 'b.Fast'
    Assert-Equal $b.Cw5 100 'no breakdown: whole cache write counts as 5m'
    Assert-Equal $b.Cw1h 0 'no breakdown: 1h is zero'
}
Test-Case 'ingest: <synthetic> model and zero-usage lines are ignored' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @(
        (New-AssistantLine -Ts $T0 -MsgId 'syn' -Model '<synthetic>' -Usage (New-Usage -In 5 -Out 100)),
        (New-AssistantLine -Ts $T0 -MsgId 'zero' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0)),
        (New-AssistantLine -Ts $T0 -MsgId 'nousage' -Usage $null),
        (New-AssistantLine -Ts $T0 -MsgId 'real' -Usage (New-Usage -Out 1))
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 1 'only the real step'
    Assert-True $s.Steps.ContainsKey('real:req_real') 'real step present'
}
Test-Case 'ingest: prompt detection and exclusions' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $ctr = @{ n = 0 }
    $mk = { param($Uuid, $Content, [switch]$Meta, [switch]$Side) $ctr.n++; New-UserLine -Uuid $Uuid -Ts ($T0 + $ctr.n * 1000) -Content $Content -Meta:$Meta -Side:$Side }
    $yes = @{
        p_str   = 'please fix it'
        p_arr   = @(@{ type = 'text'; text = 'hello there' })
        p_arr2  = @(@{ type = 'text'; text = '<system-reminder>x</system-reminder>' }, @{ type = 'text'; text = 'real prompt' })
        p_ws    = "  `n please with leading whitespace"
        p_img   = @(@{ type = 'image'; source = @{ type = 'base64'; data = 'AAAA' } }, @{ type = 'text'; text = 'look at this' })
    }
    $no = @{
        n_sr    = '<system-reminder>hook output</system-reminder>'
        n_srws  = "   `n<system-reminder>hook output</system-reminder>"
        n_cmd   = '<command-name>/clear</command-name>'
        n_cmd2  = '<command-message>init</command-message>'
        n_lc    = '<local-command-stdout>ok</local-command-stdout>'
        n_cav   = 'Caveat: The messages below were generated by the user while running local commands.'
        n_int   = '[Request interrupted by user]'
        n_int2  = @(@{ type = 'text'; text = '[Request interrupted by user for tool use]' })
        n_tr    = @(@{ type = 'tool_result'; tool_use_id = 'x'; content = 'out' })
        n_tr2   = @(@{ type = 'text'; text = 'hello' }, @{ type = 'tool_result'; tool_use_id = 'x'; content = 'out' })
        n_tr3   = @(@{ type = 'tool_result'; tool_use_id = 'x'; content = 'out' }, @{ type = 'text'; text = 'hello' })
        n_empty = ''
        n_blank = '   '
        n_bash  = '<bash-input>ls</bash-input>'
        n_arrsr = @(@{ type = 'text'; text = '<system-reminder>only</system-reminder>' })
    }
    $lines = @()
    foreach ($k in $yes.Keys) { $lines += (& $mk $k $yes[$k]) }
    foreach ($k in $no.Keys) { $lines += (& $mk $k $no[$k]) }
    $lines += (& $mk 'n_meta' 'meta text' -Meta)
    $lines += (& $mk 'n_side' 'sidechain prompt' -Side)
    Add-Lines $f $lines
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $got = Get-Ev $s 'p'
    Assert-SetEqual ($got | ForEach-Object Key) $yes.Keys 'prompt keys'
    foreach ($p in $got) { Assert-Equal $p.Sid 'S1' 'prompt sid'; Assert-Equal $p.Agent $false 'prompt agent' }
}
Test-Case 'ingest: edit add/del from structuredPatch and from create' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $r = @{
        e1  = @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-old', '+new', '+new2', ' ctx'))) }
        e2  = @{ type = 'create'; filePath = 'C:\work\alpha\b.txt'; content = "a`nb`nc" }
        e2b = @{ type = 'create'; filePath = 'C:\work\alpha\b2.txt'; content = "a`nb`nc"; structuredPatch = @() }
        e3  = @{ filePath = 'C:\work\alpha\c.txt'; structuredPatch = @((New-Patch @('+a', '+b')), (New-Patch @('-x', '-y', '-z', '+c'))) }
        e4  = @{ filePath = 'C:\work\alpha\d.txt'; structuredPatch = @() }
        e5  = @{ type = 'create'; filePath = 'C:\work\alpha\e.txt'; content = "a`nb`n" }
        e6  = @{ filePath = 'C:\work\alpha\f.txt'; structuredPatch = @((New-Patch @('-', '+', ' '))) }
        e7  = 'Error: file not found'
        e8  = @{ stdout = 'x'; stderr = '' }
    }
    $i = 0; $lines = @()
    foreach ($k in $r.Keys) { $i++; $lines += (New-EditResultLine -Uuid $k -Ts ($T0 + $i * 1000) -Result $r[$k]) }
    Add-Lines $f $lines
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $ed = @{}
    foreach ($x in (Get-Ev $s 'e')) { $ed[$x.Key] = $x }
    Assert-SetEqual $ed.Keys @('e1:e', 'e2:e', 'e2b:e', 'e3:e', 'e5:e', 'e6:e') 'edit event keys'
    Assert-Equal $ed['e1:e'].Add 2 'e1 add'; Assert-Equal $ed['e1:e'].Del 1 'e1 del'
    Assert-Equal $ed['e1:e'].File 'C:\work\alpha\a.txt' 'e1 file'
    Assert-Equal $ed['e2:e'].Add 3 'create add'; Assert-Equal $ed['e2:e'].Del 0 'create del'
    Assert-Equal $ed['e2b:e'].Add 3 'create with empty patch add'
    Assert-Equal $ed['e3:e'].Add 3 'e3 add (two hunks)'; Assert-Equal $ed['e3:e'].Del 3 'e3 del (two hunks)'
    Assert-Equal $ed['e5:e'].Add 2 'create with trailing newline'
    Assert-Equal $ed['e6:e'].Add 1 'blank added line'; Assert-Equal $ed['e6:e'].Del 1 'blank removed line'
    Assert-Equal @(Get-Ev $s 'p').Count 0 'tool_result messages are no prompts'
}
Test-Case 'ingest: compaction events' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $noUuid = ConvertTo-JsonLine ([ordered]@{ type = 'system'; subtype = 'compact_boundary'; sessionId = 'S1'; timestamp = (Get-Iso $T0) })
    Add-Lines $f @((New-CompactLine -Uuid 'u9' -Ts $T0), (New-CompactLine -Uuid 'u9' -Ts $T0), (New-CompactLine -Uuid 'u10' -Ts ($T0 + 5000)), $noUuid)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $c = Get-Ev $s 'c'
    Assert-SetEqual ($c | ForEach-Object Key) @('u9', 'u10') 'compaction keys'
    Assert-Equal $s.Events['u10'].Ts ($T0 + 5000) 'ts'
}
Test-Case 'ingest: session meta (cwd, branch, entry, first/last, file) and custom title' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @(
        (New-AssistantLine -Ts ($T0 + 60000) -MsgId 'm2' -Cwd 'C:\work\alpha' -Branch 'feature/x' -Entry 'cli'),
        (New-UserLine -Uuid 'u1' -Ts $T0 -Content 'start' -Cwd 'C:\work\alpha' -Branch 'feature/x' -Entry 'cli'),
        (New-TitleLine S1 'First title'),
        (New-TitleLine S1 'My session'),
        (New-TitleLine S9 'Orphan title')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $m = $s.Sessions['S1']
    Assert-Equal $m.Cwd 'C:\work\alpha' 'cwd'; Assert-Equal $m.Branch 'feature/x' 'branch'; Assert-Equal $m.Entry 'cli' 'entry'
    Assert-Equal $m.First $T0 'first (earliest line, even out of order)'
    Assert-Equal $m.Last ($T0 + 60000) 'last'
    Assert-Equal $m.Title 'My session' 'latest title wins'
    Assert-Equal $m.File $f 'file'
    Assert-Equal $s.Sessions['S9'].Title 'Orphan title' 'title-only session'
    Assert-Equal $s.Sessions.Count 2 'session count'
}
Test-Case 'ingest: subagent transcripts belong to the parent session and are flagged Agent' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Uuid 'p1' -Ts $T0 -Content 'main prompt'),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'main1' -Content @((New-ToolUse 'tmain' 'Task'))),
        (New-AssistantLine -Ts ($T0 + 2000) -MsgId 'side1' -Side -Content @((New-ToolUse 'tside' 'Bash'))),
        (New-UserLine -Uuid 'psd' -Ts ($T0 + 2500) -Content 'sidechain prompt' -Side)
    )
    Add-Lines (Get-SubagentPath $e 'S1' 'agent-a') @(
        (New-UserLine -Sid 'AGENTSID' -Uuid 'sp1' -Ts ($T0 + 3000) -Content 'subagent task text' -Side),
        (New-AssistantLine -Sid 'AGENTSID' -Ts ($T0 + 4000) -MsgId 'sub1' -Side -Content @((New-ToolUse 'tsub1' 'Read'))),
        (New-EditResultLine -Sid 'AGENTSID' -Uuid 'se1' -Ts ($T0 + 5000) -Side -Result @{ filePath = 'C:\work\alpha\z.txt'; structuredPatch = @((New-Patch @('+a'))) })
    )
    Add-Lines (Get-SubagentPath $e 'S1' 'agent-b') @((New-AssistantLine -Sid 'AGENTSID' -Ts ($T0 + 9000) -MsgId 'sub2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 4 'steps'
    Assert-Equal $s.Steps['main1:req_main1'].Agent $false 'main step'
    foreach ($k in 'side1:req_side1', 'sub1:req_sub1', 'sub2:req_sub2') { Assert-Equal $s.Steps[$k].Agent $true "$k Agent" }
    Assert-Equal $s.Steps['sub1:req_sub1'].Sid 'S1' 'subagent step sid is the parent'
    Assert-Equal $s.Steps['sub2:req_sub2'].Sid 'S1' 'second subagent file sid'
    Assert-Equal $s.Events['tsub1'].Agent $true 'subagent tool agent'; Assert-Equal $s.Events['tsub1'].Sid 'S1' 'subagent tool sid'
    Assert-Equal $s.Events['tside'].Agent $true 'sidechain tool in main file'
    Assert-Equal $s.Events['tmain'].Agent $false 'main tool'
    Assert-Equal $s.Events['se1:e'].Agent $true 'subagent edit'
    Assert-SetEqual ((Get-Ev $s 'p') | ForEach-Object Key) @('p1') 'only the main prompt counts'
    Assert-Equal $s.Sessions.Count 1 'no session for the subagent sessionId'
    Assert-Equal $s.Sessions['S1'].Cwd 'C:\work\alpha' 'cwd'
    Assert-Equal $s.Sessions['S1'].File (Get-TranscriptPath $e 'S1') 'file is the main transcript'
    Assert-Equal $s.Sessions['S1'].Last ($T0 + 9000) 'last includes subagent activity'
}
Test-Case 'ingest: malformed lines and blank lines are skipped' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @('{"type":"assistant","usage": broken', '', '   ', '[1,2,3]', '"usage"', (New-AssistantLine -Ts $T0 -MsgId 'ok'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 1 'valid line after garbage is ingested'
}
Test-Case 'ingest: a line with half a character pair is counted, and costs only that character' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    # A text that was cut in the middle of an emoji: the escape of the first half, with no second half.
    $half = '\ud83d'; $mark = [char]0xFFFD
    $prompt = (New-UserLine -Uuid 'hp2' -Ts ($T0 + 2000) -Content 'cut HALF here').Replace('HALF', $half)
    $title = (New-TitleLine 'S1' 'name HALF').Replace('HALF', $half)
    $edit = (New-EditResultLine -Uuid 'hp4' -Ts ($T0 + 4000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-old', '+new HALF', '+new2'))) }).Replace('HALF', $half)
    Add-Lines $f @((New-UserLine -Uuid 'hp1' -Ts $T0 -Content 'whole'), (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'hm1'), $prompt, (New-AssistantLine -Ts ($T0 + 3000) -MsgId 'hm2'), $title, $edit)
    $s = New-LoadedStore $e; [void]$s.Scan()
    Assert-SetEqual (Get-Ev $s 'p').Key @('hp1', 'hp2') 'both prompts are counted'
    Assert-Equal $s.Sessions['S1'].Title "name $mark" 'the title, with a mark for the half'
    Assert-True ($s.Events.ContainsKey('hp4:e')) 'the edit is counted'
    Assert-Equal "$($s.Events['hp4:e'].Add)/$($s.Events['hp4:e'].Del)" '2/1' 'with its lines'
    $text = { param($json) $d = [Text.Json.JsonDocument]::Parse($json); try { [CcDash.J]::Str($d.RootElement, 'x') } finally { $d.Dispose() } }
    Assert-Equal (& $text '{"x":"a\ud83db"}') "a${mark}b" 'the first half alone'
    Assert-Equal (& $text '{"x":"a\ude00b"}') "a${mark}b" 'the second half alone'
    Assert-Equal (& $text '{"x":"\ud83d\ude00 \ud83d"}') "$([char]::ConvertFromUtf32(0x1F600)) $mark" 'a whole pair stays'
    Assert-Equal (& $text '{"x":"\\ud83d \ud83d \n\"q\""}') "\ud83d $mark `n`"q`"" 'a backslash before the same letters is text'
    Assert-Equal (& $text '{"x":"plain \u00e5 \\ \/"}') "plain $([char]0xE5) \ /" 'other text is as before'
}

# ---------------------------------------------------------------- 2. incremental scan and persistence

Test-Case 'scan: no change returns 0; missing projects dir returns 0' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'a'), (New-UserLine -Uuid 'p1' -Ts $T0 -Content 'x'))
    $s = New-LoadedStore $e
    Assert-Equal $s.Scan($null) 2 'first scan: one step + one prompt'
    Assert-Equal $s.Scan($null) 0 'second scan'
    $e2 = New-TestEnv -NoProjectsDir
    Assert-Equal (New-LoadedStore $e2).Scan($null) 0 'no projects dir'
}
Test-Case 'scan: incremental, appended lines and a partial trailing line' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'm1'), (New-UserLine -Uuid 'p1' -Ts ($T0 + 1000) -Content 'first prompt'))
    $s = New-LoadedStore $e
    [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 1 'steps after scan 1'; Assert-Equal $s.Events.Count 1 'events after scan 1'

    $c = New-AssistantLine -Ts ($T0 + 2000) -MsgId 'm2' -Content @((New-ToolUse 'toolu_n' 'Bash'))
    $d = New-UserLine -Uuid 'p2' -Ts ($T0 + 3000) -Content 'Bonjour, café déjà vu'
    $dBytes = $Utf8.GetBytes($d)
    $cut = [Array]::IndexOf($dBytes, [byte]0xC3) + 1      # cut inside a multi-byte character
    Assert-True ($cut -gt 1) 'fixture: multibyte char found'
    Add-Lines $f @($c)
    $afterC = (Get-Item $f).Length
    Add-Bytes $f ([byte[]]$dBytes[0..($cut - 1)])
    $added = $s.Scan($null)
    Assert-Equal $added 2 'scan 2 adds the step and its tool event only'
    Assert-Equal $s.Steps.Count 2 'steps after scan 2'
    Assert-True $s.Events.ContainsKey('toolu_n') 'tool event from the complete line'
    Assert-True (-not $s.Events.ContainsKey('p2')) 'partial line is not ingested'
    Assert-Equal (Get-StateOffset $e $f) $afterC 'offset stops after the last complete line'
    Assert-Equal $s.Scan($null) 0 'partial line still pending'

    Add-Bytes $f ([byte[]]($dBytes[$cut..($dBytes.Length - 1)] + [byte]10))
    Assert-Equal $s.Scan($null) 1 'completed line is picked up'
    Assert-True $s.Events.ContainsKey('p2') 'p2 ingested'
    Assert-Equal $s.Steps.Count 2 'steps unchanged'
    Assert-Equal $s.Scan($null) 0 'nothing left'
}
Test-Case 'scan: persistence round trip (new Store on the same DataDir)' {
    $e = New-TestEnv
    Write-MixedFixture $e
    $s1 = New-LoadedStore $e
    [void]$s1.Scan($null)
    Assert-True ($s1.Steps.Count -ge 3) 'fixture produced steps'
    $s2 = New-Store $e; $s2.Load()
    Assert-Equal $s2.Steps.Count $s1.Steps.Count 'step count'
    Assert-Equal $s2.Events.Count $s1.Events.Count 'event count'
    Assert-Equal $s2.Sessions.Count $s1.Sessions.Count 'session count'
    foreach ($k in $s1.Steps.Keys) {
        $a = $s1.Steps[$k]; $b = $s2.Steps[$k]
        foreach ($p in 'Ts', 'Sid', 'Cwd', 'Model', 'Key', 'Agent', 'Fast', 'In', 'Cw5', 'Cw1h', 'Cr', 'Out') { Assert-Equal $b.$p $a.$p "step $k $p" }
    }
    foreach ($k in $s1.Events.Keys) {
        $a = $s1.Events[$k]; $b = $s2.Events[$k]
        foreach ($p in 'Ts', 'Sid', 'Key', 'File', 'Add', 'Del', 'Agent') { Assert-Equal "$($b.$p)" "$($a.$p)" "event $k $p" }
        Assert-Equal ([string]$b.K) ([string]$a.K) "event $k K"
    }
    foreach ($k in $s1.Sessions.Keys) {
        $a = $s1.Sessions[$k]; $b = $s2.Sessions[$k]
        foreach ($p in 'Cwd', 'Title', 'Branch', 'Entry', 'File', 'First', 'Last') { Assert-Equal $b.$p $a.$p "session $k $p" }
    }
    Assert-Equal $s2.Steps['mm1:req_mm1'].Out 40 'deduped value survives'
    Assert-Equal $s2.Steps['mm2:req_mm2'].Fast $true 'fast flag survives'
    Assert-Equal $s2.Scan($null) 0 'offsets persisted: no re-ingest'
    # new lines after reload: only those are read
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts ($T0 + 20000) -MsgId 'later'))
    Assert-Equal $s2.Scan($null) 1 'only the new line'
    $s3 = New-Store $e; $s3.Load()
    Assert-Equal $s3.Steps.Count ($s1.Steps.Count + 1) 'third store sees the new step'
}
Test-Case 'scan: a later higher-output copy replaces the stored one and survives reload' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'x' -Usage (New-Usage -Out 5)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'x' -Usage (New-Usage -Out 50)), (New-AssistantLine -Ts $T0 -MsgId 'x' -Usage (New-Usage -Out 10)))
    [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 1 'one step'; Assert-Equal $s.Steps['x:req_x'].Out 50 'live store'
    $s2 = New-Store $e; $s2.Load()
    Assert-Equal $s2.Steps.Count 1 'reloaded count'; Assert-Equal $s2.Steps['x:req_x'].Out 50 'reloaded value'
}
Test-Case 'scan: duplicate TSV lines and garbage lines are deduped on Load' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'a' -Content @((New-ToolUse 't1'))), (New-AssistantLine -Ts ($T0 + 1) -MsgId 'b'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $lines = Get-Content $s.StepsPath
    $first = $lines | Where-Object { $_ -like '*a:req_a*' } | Select-Object -First 1
    $parts = $first -split "`t"
    $lo = ($parts[0..10] + '1') -join "`t"
    $hi = ($parts[0..10] + '99999') -join "`t"
    Add-Lines $s.StepsPath @($lo, $hi, $lo, 'garbage', "a`tb")
    Add-Lines $s.EventsPath @((Get-Content $s.EventsPath | Select-Object -First 1), 'garbage')
    $s2 = New-Store $e; $s2.Load()
    Assert-Equal $s2.Steps.Count 2 'step count'
    Assert-Equal $s2.Steps['a:req_a'].Out 99999 'highest output wins regardless of line order'
    Assert-Equal $s2.Events.Count 1 'event count'
}
Test-Case 'scan: truncated/rewritten shorter file is re-read from 0 without double counting' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $pad = 'x' * 300
    $A = New-AssistantLine -Ts $T0 -MsgId 'm1' -Content @((New-TextBlock $pad), (New-ToolUse 'tA'))
    $B = New-AssistantLine -Ts ($T0 + 1000) -MsgId 'm2' -Content @((New-TextBlock $pad), (New-ToolUse 'tB'))
    $C = New-AssistantLine -Ts ($T0 + 2000) -MsgId 'm3' -Content @((New-TextBlock $pad), (New-ToolUse 'tC'))
    Add-Lines $f @($A, $B, $C)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $old = (Get-Item $f).Length
    $D = New-AssistantLine -Ts ($T0 + 3000) -MsgId 'm4' -Content @((New-TextBlock $pad), (New-ToolUse 'tD'))
    [IO.File]::WriteAllText($f, "$A`n$D`n", $Utf8)
    Assert-True ((Get-Item $f).Length -lt $old) 'fixture: file is shorter'
    [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 4 'in-memory steps'
    Assert-Equal $s.Events.Count 4 'in-memory events'
    Assert-Equal @(Get-Content $s.StepsPath).Count 4 'steps.tsv has no duplicate lines'
    Assert-Equal @(Get-Content $s.EventsPath).Count 4 'events.tsv has no duplicate lines'
    $s2 = New-Store $e; $s2.Load()
    Assert-Equal $s2.Steps.Count 4 'reloaded steps'
}
Test-Case 'scan: file truncated to a partial line, then regrown past the old offset' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $pad = 'x' * 300
    $mk = { param($n, $i) New-AssistantLine -Ts ($T0 + $i * 1000) -MsgId $n -Content @((New-TextBlock $pad)) }
    Add-Lines $f @((& $mk 'o1' 1), (& $mk 'o2' 2), (& $mk 'o3' 3))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 3 'initial'
    $old = (Get-Item $f).Length
    [IO.File]::WriteAllText($f, '{"type":"assistant","partial":', $Utf8)    # rewritten, no complete line yet
    [void]$s.Scan($null)
    [IO.File]::WriteAllText($f, ((@('n1', 'n2', 'n3', 'n4') | ForEach-Object -Begin { $i = 10 } -Process { $i++; & $mk $_ $i }) -join "`n") + "`n", $Utf8)
    Assert-True ((Get-Item $f).Length -gt $old) 'fixture: regrown past the old offset'
    [void]$s.Scan($null)
    Assert-Equal $s.Steps.Count 7 'all four new lines are ingested (3 old + 4 new)'
}
Test-Case 'scan: the offset of a file rewritten shorter does not wait, so a crash before the next save skips no lines' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $pad = 'x' * 300
    $mk = { param($n, $i) New-AssistantLine -Ts ($T0 + $i * 1000) -MsgId $n -Content @((New-TextBlock $pad)) }
    Add-Lines $f @(1..6 | ForEach-Object { & $mk "o$_" $_ })
    $s = New-LoadedStore $e; $s.SaveEveryMs = 600000; [void]$s.Scan()
    $old = (Get-Item $f).Length
    Assert-Equal (Get-StateOffset $e $f) $old 'the first save'
    [IO.File]::WriteAllText($f, ((& $mk 'n1' 11) + "`n"), $Utf8)
    [void]$s.Scan()
    Assert-Equal (Get-StateOffset $e $f) ([IO.FileInfo]::new($f).Length) 'the new offset is saved at once'
    # The dashboard is killed here. The session writes on, past the old offset, before the next start.
    Add-Lines $f @(2..12 | ForEach-Object { & $mk "n$_" (10 + $_) })
    Assert-True ((Get-Item $f).Length -gt $old) 'fixture: longer than the old offset'
    $s2 = New-LoadedStore $e; [void]$s2.Scan()
    Assert-Equal @($s2.Steps.Keys | Where-Object { $_ -like 'n*' }).Count 12 'no new line is skipped'
    Assert-Equal $s2.Steps.Count 18 'and the old steps stay'
    # The same for a file that has no complete line yet.
    [IO.File]::WriteAllText($f, '{"type":"assistant","partial":', $Utf8)
    $s2.SaveEveryMs = 600000; [void]$s2.Scan()
    Assert-Equal (Get-StateOffset $e $f) 0 'no complete line: the offset on the disk is 0'
}
Test-Case 'scan: several files are tracked independently' {
    $e = New-TestEnv
    $f1 = Get-TranscriptPath $e 'S1'; $f2 = Get-TranscriptPath $e 'S2' 'C--work-beta'
    Add-Lines $f1 @((New-AssistantLine -Sid S1 -Ts $T0 -MsgId 'a'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines $f2 @((New-AssistantLine -Sid S2 -Ts $T0 -MsgId 'b' -Cwd 'C:\work\beta'))
    Add-Lines $f1 @((New-AssistantLine -Sid S1 -Ts $T0 -MsgId 'c'))
    Assert-Equal $s.Scan($null) 2 'new file + appended file'
    Assert-Equal $s.Steps.Count 3 'steps'
    Assert-Equal $s.Sessions['S2'].Cwd 'C:\work\beta' 'S2 cwd'
}

# ---------------------------------------------------------------- 3. pricing

Test-Case 'pricing: longest-prefix match, dated ids, case-insensitive' {
    $p = Get-Pricing
    $cases = @(
        @('claude-opus-5-6', 4, 0.20), @('claude-sonnet-5-6', 2, 0.10), @('claude-opus-5-5', 4, 0.20), @('claude-opus-5', 5, 0.50), @('claude-opus-5-5-20260301', 4, 0.20),
        @('claude-opus-5-1', 5, 0.50), @('claude-opus-5-20260101', 5, 0.50),
        @('claude-opus-4-5-20251101', 5, 0.50), @('claude-opus-4-1-20250805', 15, 1.50), @('claude-opus-4-8', 5, 0.50),
        @('claude-sonnet-5-5-20260301', 2, 0.10), @('claude-sonnet-5-2', 2, 0.20), @('claude-sonnet-4-20250514', 3, 0.30),
        @('claude-haiku-4-5-20251001', 1, 0.10), @('claude-haiku-5-5', 0.10, 0.01), @('claude-3-5-haiku-20241022', 0.80, 0.08),
        @('claude-fable-5-2', 8, 0.20), @('claude-fable-5-1', 10, 0.25), @('claude-fable-5', 10, 1.00),
        @('CLAUDE-OPUS-5-5', 4, 0.20)
    )
    foreach ($c in $cases) {
        $k = $false
        $price = $p.Get($c[0], [ref]$k)
        Assert-Equal $k $true "$($c[0]) known"
        Assert-Near $price.In $c[1] "$($c[0]) input"
        Assert-Near $price.Cr $c[2] "$($c[0]) cache read"
    }
    $k = $false
    $o55 = $p.Get('claude-opus-5-5', [ref]$k)
    Assert-Near $o55.Cw5 5 'cw5'; Assert-Near $o55.Cw1h 8 'cw1h'; Assert-Near $o55.Out 20 'out'; Assert-Near $o55.FastMult 2 'fast mult'
    Assert-Near ($p.Get('claude-opus-4-8', [ref]$k)).FastMult 1 'no fast multiplier defaults to 1'
}
Test-Case 'pricing: longest prefix wins regardless of file order' {
    $d = New-TempDir
    $path = Join-Path $d 'p.json'
    '{"fallback":"m-a","models":{"m-a":{"input":1,"output":1},"m-a-b":{"input":2,"output":2},"m-a-b-c":{"input":3,"output":3}}}' | Set-Content -Path $path
    $p = [CcDash.Pricing]::Load($path)
    $k = $false
    Assert-Near ($p.Get('m-a-b-c-1', [ref]$k)).In 3 'three levels'
    Assert-Near ($p.Get('m-a-b-x', [ref]$k)).In 2 'two levels'
    Assert-Near ($p.Get('m-a-x', [ref]$k)).In 1 'one level'
}
Test-Case 'pricing: unknown model uses the fallback with known=false' {
    $p = Get-Pricing
    foreach ($m in 'gpt-4', '', $null, '<synthetic>') {
        $k = $true
        $price = $p.Get($m, [ref]$k)
        Assert-Equal $k $false "known for $(Format-Val $m)"
        Assert-Near $price.In 4 'fallback input (claude-opus-5-5)'
        Assert-Near $price.Out 20 'fallback output'
    }
}
Test-Case 'pricing: Value math (cache write 5m/1h split, fast multiplier, fallback)' {
    $st = New-Store (New-TestEnv)
    Assert-Near ($st.Value((New-StepObj -In 10 -Cw5 60 -Cw1h 40 -Cr 1000 -Out 50))) 0.00186 'standard step' 1e-12
    Assert-Near ($st.Value((New-StepObj -In 1000000))) 4 'input'
    Assert-Near ($st.Value((New-StepObj -Cw5 1000000))) 5 'cache write 5m'
    Assert-Near ($st.Value((New-StepObj -Cw1h 1000000))) 8 'cache write 1h'
    Assert-Near ($st.Value((New-StepObj -Cr 1000000))) 0.2 'cache read'
    Assert-Near ($st.Value((New-StepObj -Out 1000000))) 20 'output'
    Assert-Near ($st.Value((New-StepObj -In 1000000 -Fast))) 8 'fast x2'
    Assert-Near ($st.Value((New-StepObj -Model 'claude-opus-4-8' -In 1000000 -Fast))) 5 'fast on a model without multiplier'
    Assert-Near ($st.Value((New-StepObj -Model 'who-knows' -In 1000000 -Out 1000000))) 24 'unknown model uses fallback'
    Assert-Near ($st.Value((New-StepObj -Model 'claude-opus-4-5-20251101' -In 1000000 -Out 1000000))) 30 'dated id'
}
Test-Case 'pricing: ValueParts sums to Value and uses [cacheRead, cacheWrite, input, output]' {
    $st = New-Store (New-TestEnv)
    $std = New-StepObj -In 10 -Cw5 60 -Cw1h 40 -Cr 1000 -Out 50
    $parts = $st.ValueParts($std)
    Assert-Near $parts[0] 0.0002 'cache read' 1e-12
    Assert-Near $parts[1] 0.00062 'cache write' 1e-12
    Assert-Near $parts[2] 0.00004 'input' 1e-12
    Assert-Near $parts[3] 0.001 'output' 1e-12
    $steps = @(
        $std,
        (New-StepObj -In 123 -Cw5 456 -Cw1h 789 -Cr 12345 -Out 678 -Fast),
        (New-StepObj -Model 'claude-sonnet-4-20250514' -In 5 -Cw5 7 -Cr 9 -Out 11),
        (New-StepObj -Model 'nope' -In 1000 -Cw1h 1000 -Out 1000 -Fast)
    )
    foreach ($s in $steps) { Assert-Near (($st.ValueParts($s) | Measure-Object -Sum).Sum) $st.Value($s) "parts sum for $($s.Model)" 1e-12 }
}
Test-Case 'pricing: Weighted and Step helpers' {
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -In 10 -Cw5 60 -Cw1h 40 -Cr 1000 -Out 50))) 515 'weighted'
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -In 1))) 1 'input 1'
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -Cw5 1))) 1.25 'cw5 1.25'
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -Cw1h 1))) 2 'cw1h 2'
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -Cr 10))) 1 'cr 0.1'
    Assert-Near ([CcDash.Store]::Weighted((New-StepObj -Out 1))) 5 'out 5'
}

# ---------------------------------------------------------------- 4. windows

Test-Case 'windows: five-hour chaining, hour snapping and the "now is inside" rule' {
    $now = Get-NowMs
    $hr = $now - ($now % $MS_HOUR)
    $mk = {
        param([long[]]$Ts)
        $e = New-TestEnv; $i = 0
        Add-Lines (Get-TranscriptPath $e 'S1') ($Ts | ForEach-Object { $i++; New-AssistantLine -Ts $_ -MsgId "w$i" })
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        [CcDash.Analytics]::new($s)
    }
    # t, t+1h, t+6h make two windows; the current one starts at the third step (snapped to the hour)
    $an = & $mk @(($hr - 7 * $MS_HOUR + 20 * $MS_MIN), ($hr - 6 * $MS_HOUR + 20 * $MS_MIN), ($hr - 1 * $MS_HOUR + 20 * $MS_MIN))
    $w = $an.CurrentFiveHourWindow($now)
    Assert-Equal $w.Item1 ($hr - $MS_HOUR) 'start snapped down to the full hour'
    Assert-Equal $w.Item2 ($hr + 4 * $MS_HOUR) 'end = start + 5h'
    Assert-Equal ($an.CurrentFiveHourWindow($hr + 4 * $MS_HOUR).Item1) 0 'now == end is outside'

    # a step exactly at the previous end opens a new window
    $an = & $mk @(($hr - 9 * $MS_HOUR + 5 * $MS_MIN), ($hr - 4 * $MS_HOUR))
    $w = $an.CurrentFiveHourWindow($now)
    Assert-Equal $w.Item1 ($hr - 4 * $MS_HOUR) 'boundary step starts a new window'
    Assert-Equal $w.Item2 ($hr + $MS_HOUR) 'boundary end'

    # steps inside the window do not move or extend it
    $an = & $mk @(($hr - 4 * $MS_HOUR + 50 * $MS_MIN), ($hr - 2 * $MS_HOUR), ($hr + 10 * $MS_MIN))
    $w = $an.CurrentFiveHourWindow($now)
    Assert-Equal $w.Item1 ($hr - 4 * $MS_HOUR) 'window start is fixed by the first step'
    Assert-Equal $w.Item2 ($hr + $MS_HOUR) 'window end is fixed'
    Assert-Equal ($an.CurrentFiveHourWindow($hr + $MS_HOUR).Item2) 0 'after the end nothing is current'

    # snapping with a single step
    $an = & $mk @($hr - 2 * $MS_HOUR + 37 * $MS_MIN)
    Assert-Equal ($an.CurrentFiveHourWindow($now).Item1) ($hr - 2 * $MS_HOUR) 'snap 37 minutes down'

    # ended window
    $an = & $mk @($hr - 8 * $MS_HOUR + 5 * $MS_MIN)
    $w = $an.CurrentFiveHourWindow($now)
    Assert-Equal $w.Item1 0 'ended window: start'; Assert-Equal $w.Item2 0 'ended window: end'

    # no steps
    $e = New-TestEnv
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal ($an.CurrentFiveHourWindow($now).Item2) 0 'empty store'
}
Test-Case 'windows: CurrentWeek with an anchor' {
    $e = New-TestEnv -Anchor '2026-11-02T08:00:00Z'
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    $anchor = Get-Ms 2026 11 2 8
    $wk = 7 * $MS_DAY
    $now = Get-Ms 2026 12 5 12
    $wnd = $an.CurrentWeek($now)
    Assert-Equal $wnd.Item1 (Get-Ms 2026 11 30 8) 'start'
    Assert-Equal $wnd.Item2 (Get-Ms 2026 12 7 8) 'end'
    foreach ($n in @($now, $anchor, ($anchor + $wk - 1), ($anchor + $wk), ($anchor - 1), ($anchor - 3 * $wk - 5), (Get-NowMs))) {
        $wnd = $an.CurrentWeek($n)
        Assert-True ($wnd.Item1 -le $n -and $n -lt $wnd.Item2) "now $n inside [start,end)"
        Assert-Equal ($wnd.Item2 - $wnd.Item1) $wk 'length is 7 days'
        Assert-Equal ((($wnd.Item1 - $anchor) % $wk + $wk) % $wk) 0 'aligned to the anchor'
    }
    Assert-Equal ($an.CurrentWeek($anchor + $wk).Item1) ($anchor + $wk) 'boundary belongs to the new week'
}
Test-Case 'windows: CurrentWeek without an anchor (rolling 7 days) and with an invalid anchor' {
    $now = Get-NowMs
    foreach ($anchor in '', 'not a date') {
        $e = New-TestEnv -Anchor $anchor
        $an = [CcDash.Analytics]::new((New-LoadedStore $e))
        $w = $an.CurrentWeek($now)
        Assert-Equal $w.Item2 $now "end == now ('$anchor')"
        Assert-Equal $w.Item1 ($now - 7 * $MS_DAY) "start == now-7d ('$anchor')"
    }
}

# ---------------------------------------------------------------- 5. report

$script:ReportFx = $null
function Get-ReportFixture {
    if ($script:ReportFx) { return $script:ReportFx }
    $e = New-TestEnv -ActiveGap 30
    $now = Get-NowMs
    $base = $now - 3 * $MS_DAY
    $m = { param([int]$Min) $base + $Min * $MS_MIN }
    $alpha = 'C:\work\alpha'; $beta = 'C:\work\beta'
    Add-Lines (Get-TranscriptPath $e 'S-R1') @(
        (New-StdStepLine -Sid S-R1 -Ts (& $m 0) -MsgId r1a -Tools @((New-ToolUse 'tu1' 'Edit'))),
        (New-StdStepLine -Sid S-R1 -Ts (& $m 30) -MsgId r1b -Tools @((New-ToolUse 'tu2' 'Edit'))),
        (New-StdStepLine -Sid S-R1 -Ts (& $m 60) -MsgId r1c -Tools @((New-ToolUse 'tu3' 'Bash'))),
        (New-StdStepLine -Sid S-R1 -Ts (& $m 100) -MsgId r1d),
        (New-StdStepLine -Sid S-R1 -Ts (& $m 110) -MsgId r1e -Tools @((New-ToolUse 'tu4' 'Bash'), (New-ToolUse 'tu5' 'mcp__srv__do_thing'))),
        (New-UserLine -Sid S-R1 -Uuid r1p1 -Ts (& $m 1) -Content 'one'),
        (New-UserLine -Sid S-R1 -Uuid r1p2 -Ts (& $m 31) -Content 'two'),
        (New-UserLine -Sid S-R1 -Uuid r1p3 -Ts (& $m 101) -Content 'three'),
        (New-EditResultLine -Sid S-R1 -Uuid r1e1 -Ts (& $m 2) -Result @{ filePath = "$alpha\a.txt"; structuredPatch = @((New-Patch @('-old', '+new', '+new2', ' ctx'))) }),
        (New-EditResultLine -Sid S-R1 -Uuid r1e2 -Ts (& $m 32) -Result @{ type = 'create'; filePath = "$alpha\b.txt"; content = "a`nb`nc" }),
        (New-CompactLine -Sid S-R1 -Uuid r1c1 -Ts (& $m 50))
    )
    Add-Lines (Get-TranscriptPath $e 'S-R2' 'C--work-beta') @(
        (New-StdStepLine -Sid S-R2 -Ts (& $m 10) -MsgId r2a -Cwd $beta -Tools @((New-ToolUse 'tu6' 'Read'))),
        (New-StdStepLine -Sid S-R2 -Ts (& $m 20) -MsgId r2b -Cwd $beta),
        (New-StdStepLine -Sid S-R2 -Ts (& $m 300) -MsgId r2c -Cwd $beta -Model 'mystery-model-1'),
        (New-UserLine -Sid S-R2 -Uuid r2p1 -Ts (& $m 11) -Content 'beta prompt' -Cwd $beta),
        (New-EditResultLine -Sid S-R2 -Uuid r2e1 -Ts (& $m 12) -Cwd $beta -Result @{ filePath = "$beta\x.txt"; structuredPatch = @((New-Patch @('+1', '+2', '+3', '+4', '+5'))) })
    )
    Add-Lines (Get-SubagentPath $e 'S-R3' 'agent-1') @(
        (New-StdStepLine -Sid S-R3 -Ts (& $m 200) -MsgId r3a -Side -Tools @((New-ToolUse 'tu7' 'Bash'))),
        (New-StdStepLine -Sid S-R3 -Ts (& $m 205) -MsgId r3b -Side -Tools @((New-ToolUse 'tu8' 'Bash')))
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $script:ReportFx = [pscustomobject]@{ Env = $e; Store = $s; An = [CcDash.Analytics]::new($s); Now = $now; Base = $base; From = $now - 5 * $MS_DAY }
    $script:ReportFx
}
function Invoke-Report($Fx, [long]$From, [long]$To, [long]$Split = 0, $Projects = $null, $Scope = 'all') {
    ConvertTo-Plain ($Fx.An.Report($From, $To, $Split, $Projects, $Scope))
}
function New-ProjectSet([string[]]$Names) { [System.Collections.Generic.HashSet[string]]::new([string[]]$Names) }

Test-Case 'report: fixture ingest sanity' {
    $fx = Get-ReportFixture
    Assert-Equal $fx.Store.Steps.Count 10 'steps'
    Assert-Equal (Get-Ev $fx.Store 'p').Count 4 'prompts'
    Assert-Equal (Get-Ev $fx.Store 't').Count 8 'tools'
}
Test-Case 'report: totals without split (sums, steps, sessions, prompts, tools, lines, compactions)' {
    $fx = Get-ReportFixture
    $r = Invoke-Report $fx $fx.From $fx.Now
    Assert-Equal $r.periods.Count 1 'one period'
    $p = $r.periods[0]
    Assert-Equal $p.label 'Period' 'label'
    Assert-Equal $p.from $fx.From 'from'; Assert-Equal $p.to $fx.Now 'to'
    Assert-Equal $p.calendarHours 120 'calendar hours'
    Assert-Equal $p.steps 10 'steps'
    Assert-Equal $p.raw 11600000 'raw'
    Assert-Equal $p.cacheRead 10000000 'cache read'
    Assert-Equal $p.cacheWrite 1000000 'cache write'
    Assert-Equal $p.uncachedInput 100000 'uncached input'
    Assert-Equal $p.output 500000 'output'
    Assert-Equal ($p.cacheRead + $p.cacheWrite + $p.uncachedInput + $p.output) $p.raw 'categories add up to raw'
    Assert-Equal $p.inputTotal 11100000 'total input'; Assert-Equal $p.typedMissing 0 'all prompts measured'
    Assert-Equal $p.sessions 3 'sessions'; Assert-Equal $r.sessionsTotal 3 'sessionsTotal'
    Assert-Equal $p.prompts 4 'prompts'
    Assert-Equal $p.toolCalls 8 'tool calls'
    Assert-Equal $p.linesAdded 10 'lines added (2 + 3 + 5)'
    Assert-Equal $p.linesRemoved 1 'lines removed'
    Assert-Equal $p.compactions 1 'compactions'
    Assert-Equal $p.agentSteps 2 'agent steps'
    Assert-Near $p.agentValueUsd 3.72 'agent value' 1e-6
    Assert-Near $p.valueUsd 18.6 'value' 1e-6
    Assert-Near $p.vCacheRead 2.0 'vCacheRead' 1e-6; Assert-Near $p.vCacheWrite 6.2 'vCacheWrite' 1e-6
    Assert-Near $p.vUncachedInput 0.4 'vUncachedInput' 1e-6; Assert-Near $p.vOutput 10.0 'vOutput' 1e-6
    Assert-Near ($p.vCacheRead + $p.vCacheWrite + $p.vUncachedInput + $p.vOutput) $p.valueUsd 'value parts add up' 1e-6
    Assert-Equal $p.weighted 5150000 'weighted'
    Assert-Equal $p.wCacheRead 1000000 'wCacheRead'; Assert-Equal $p.wCacheWrite 1550000 'wCacheWrite'
    Assert-Equal $p.wUncachedInput 100000 'wUncachedInput'; Assert-Equal $p.wOutput 2500000 'wOutput'
    Assert-Equal $p.rawPerStep 1160000 'rawPerStep'
    Assert-Near $p.valuePerPrompt 4.65 'valuePerPrompt' 1e-6
}
Test-Case 'report: models, tools, projects, daily breakdowns and unknown models' {
    $fx = Get-ReportFixture
    $r = Invoke-Report $fx $fx.From $fx.Now
    $p = $r.periods[0]
    Assert-SetEqual $r.unknownModels @('mystery-model-1') 'unknownModels'
    $mod = @{}; foreach ($x in $p.models) { $mod[$x.model] = $x }
    Assert-Equal $mod['claude-opus-5-5'].steps 9 'opus steps'; Assert-Equal $mod['mystery-model-1'].steps 1 'unknown steps'
    Assert-Near $mod['mystery-model-1'].valueUsd 1.86 'unknown model is priced with the fallback' 1e-6
    $tools = @{}; foreach ($x in $p.tools) { $tools[$x.tool] = $x.calls }
    Assert-Equal $tools['Bash'] 4 'Bash'; Assert-Equal $tools['Edit'] 2 'Edit'; Assert-Equal $tools['Read'] 1 'Read'; Assert-Equal $tools['do_thing'] 1 'mcp short name'
    Assert-Equal $p.tools[0].tool 'Bash' 'tools sorted by calls'
    $proj = @{}; foreach ($x in $p.projects) { $proj[$x.project] = $x }
    Assert-Equal $proj['alpha'].steps 7 'alpha steps'; Assert-Equal $proj['beta'].steps 3 'beta steps'
    Assert-Equal $proj['alpha'].sessions 2 'alpha sessions'
    Assert-Equal $p.projects[0].project 'alpha' 'projects sorted by value'
    $sumRaw = 0; $sumOut = 0; foreach ($d in $p.daily) { $sumRaw += $d.raw; $sumOut += $d.output }
    Assert-Equal $sumRaw 11600000 'daily raw sums to total'; Assert-Equal $sumOut 500000 'daily output sums to total'
    Assert-True ($p.daily.Count -ge 1) 'daily rows'
}
Test-Case 'report: split into Before/After periods' {
    $fx = Get-ReportFixture
    $split = $fx.Base + 90 * $MS_MIN
    $r = Invoke-Report $fx $fx.From $fx.Now $split
    Assert-Equal $r.periods.Count 2 'two periods'
    Assert-Equal $r.split $split 'split echoed'
    $b = $r.periods[0]; $a = $r.periods[1]
    Assert-Equal $b.label 'Before' 'label'; Assert-Equal $a.label 'After' 'label'
    Assert-Equal $b.from $fx.From 'before.from'; Assert-Equal $b.to $split 'before.to'; Assert-Equal $a.from $split 'after.from'; Assert-Equal $a.to $fx.Now 'after.to'
    Assert-Equal $b.steps 5 'before steps'; Assert-Equal $a.steps 5 'after steps'
    Assert-Equal $b.raw 5800000 'before raw'; Assert-Equal $a.raw 5800000 'after raw'
    Assert-Equal $b.sessions 2 'before sessions'; Assert-Equal $a.sessions 3 'after sessions'
    Assert-Equal $b.prompts 3 'before prompts'; Assert-Equal $a.prompts 1 'after prompts'
    Assert-Equal $b.toolCalls 4 'before tools'; Assert-Equal $a.toolCalls 4 'after tools'
    Assert-Equal $b.linesAdded 10 'before added'; Assert-Equal $a.linesAdded 0 'after added'
    Assert-Equal $b.compactions 1 'before compactions'; Assert-Equal $a.compactions 0 'after compactions'
    Assert-Near $b.valueUsd 9.3 'before value' 1e-6; Assert-Near $a.valueUsd 9.3 'after value' 1e-6
    Assert-Near $b.activeHours 1.17 'before active (R1 60m + R2 10m)' 0.0051
    Assert-Near $a.activeHours 0.25 'after active (R1 10m + S3 5m); gaps never span the split' 0.0051
    # a step exactly at the split belongs to After
    $r2 = Invoke-Report $fx $fx.From $fx.Now ($fx.Base + 30 * $MS_MIN)
    Assert-Equal $r2.periods[0].steps 3 'before: m0, m10, m20'
    Assert-Equal $r2.periods[1].steps 7 'after includes the step at the split'
    # split outside the range is ignored
    foreach ($bad in ($fx.From - $MS_HOUR), ($fx.Now + $MS_HOUR), $fx.From) {
        $r3 = Invoke-Report $fx $fx.From $fx.Now $bad
        Assert-Equal $r3.periods.Count 1 "split $bad ignored"
        Assert-Equal $r3.split 0 'split reported as 0'
    }
}
Test-Case 'report: activeHours gap rule' {
    $fx = Get-ReportFixture
    $cfg = $fx.Env.Cfg
    try {
        $cfg.ActiveGapMinutes = 30     # R1 70 + R2 10 + S3 5 = 85 min
        Assert-Near (Invoke-Report $fx $fx.From $fx.Now).periods[0].activeHours 1.42 'gap 30 (gaps equal to the limit count)' 0.0051
        $cfg.ActiveGapMinutes = 29     # R1 gaps of 30 no longer count: 10 + 10 + 5 = 25 min
        Assert-Near (Invoke-Report $fx $fx.From $fx.Now).periods[0].activeHours 0.42 'gap 29' 0.0051
        $cfg.ActiveGapMinutes = 45     # R1 all chained: 110 + 10 + 5 = 125 min
        Assert-Near (Invoke-Report $fx $fx.From $fx.Now).periods[0].activeHours 2.08 'gap 45' 0.0051
        $cfg.ActiveGapMinutes = 5      # only S3 (5 min gap) counts
        Assert-Near (Invoke-Report $fx $fx.From $fx.Now).periods[0].activeHours 0.08 'gap 5' 0.0051
        $r = (Invoke-Report $fx $fx.From $fx.Now).periods[0]
        Assert-Near $r.rawPerActiveHour (11600000 / (5 / 60)) 'rawPerActiveHour' 1000
    }
    finally { $cfg.ActiveGapMinutes = 30 }
}
Test-Case 'report: project filter' {
    $fx = Get-ReportFixture
    $a = (Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet 'alpha')).periods[0]
    Assert-Equal $a.steps 7 'alpha steps'; Assert-Equal $a.sessions 2 'alpha sessions'; Assert-Equal $a.raw 8120000 'alpha raw'
    Assert-Equal $a.prompts 3 'alpha prompts'; Assert-Equal $a.toolCalls 7 'alpha tools'
    Assert-Equal $a.linesAdded 5 'alpha added'; Assert-Equal $a.linesRemoved 1 'alpha removed'; Assert-Equal $a.compactions 1 'alpha compactions'
    $b = (Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet 'beta')).periods[0]
    Assert-Equal $b.steps 3 'beta steps'; Assert-Equal $b.sessions 1 'beta sessions'; Assert-Equal $b.prompts 1 'beta prompts'
    Assert-Equal $b.toolCalls 1 'beta tools'; Assert-Equal $b.linesAdded 5 'beta added'; Assert-Equal $b.compactions 0 'beta compactions'
    $both = (Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet @('alpha', 'beta'))).periods[0]
    Assert-Equal $both.steps 10 'both'
    $none = Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet 'nope')
    Assert-Equal $none.periods[0].steps 0 'unknown project'; Assert-Equal $none.sessionsTotal 0 'unknown project sessions'
    $empty = (Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet @())).periods[0]
    Assert-Equal $empty.steps 10 'empty filter = all'
    $r = Invoke-Report $fx $fx.From $fx.Now 0 (New-ProjectSet 'alpha')
    Assert-SetEqual $r.projectsFilter @('alpha') 'projectsFilter echoed'
}
Test-Case 'report: scope main / sub / all' {
    $fx = Get-ReportFixture
    $m = (Invoke-Report $fx $fx.From $fx.Now 0 $null 'main').periods[0]
    Assert-Equal $m.steps 8 'main steps'; Assert-Equal $m.agentSteps 0 'main agent steps'; Assert-Equal $m.prompts 4 'main prompts'
    Assert-Equal $m.toolCalls 6 'main tools'; Assert-Near $m.activeHours 1.33 'main active (80 min)' 0.0051; Assert-Equal $m.sessions 2 'main sessions'
    $s = (Invoke-Report $fx $fx.From $fx.Now 0 $null 'sub').periods[0]
    Assert-Equal $s.steps 2 'sub steps'; Assert-Equal $s.agentSteps 2 'sub agent steps'; Assert-Equal $s.prompts 0 'sub prompts'
    Assert-Equal $s.toolCalls 2 'sub tools'; Assert-Near $s.activeHours 0.08 'sub active (5 min)' 0.0051; Assert-Equal $s.sessions 1 'sub sessions'
    $a = Invoke-Report $fx $fx.From $fx.Now 0 $null 'all'
    Assert-Equal $a.scope 'all' 'scope echoed'; Assert-Equal $a.periods[0].steps 10 'all steps'
    Assert-Equal (Invoke-Report $fx $fx.From $fx.Now 0 $null ([NullString]::Value)).scope 'all' 'null scope = all'
}
Test-Case 'report: range defaults and clamping' {
    $fx = Get-ReportFixture
    $r = ConvertTo-Plain ($fx.An.Report(0, 0, 0, $null, $null))
    Assert-Equal $r.periods[0].calendarHours 168 'default: last 7 days'
    Assert-Equal $r.periods[0].steps 10 'fixture steps (3 days old) are inside'
    $r = ConvertTo-Plain ($fx.An.Report($fx.From, $fx.Now + 5 * $MS_DAY, 0, $null, $null))
    Assert-True ($r.to -le (Get-NowMs)) 'to is clamped to now'
    $r = ConvertTo-Plain ($fx.An.Report($fx.Base + 25 * $MS_MIN, $fx.Base + 35 * $MS_MIN, 0, $null, $null))
    Assert-Equal $r.periods[0].steps 1 'to is exclusive, from inclusive: only the step at m30'
}
Test-Case 'projects: grouping by project in a range' {
    $fx = Get-ReportFixture
    $r = ConvertTo-Plain ($fx.An.Projects($fx.From, $fx.Now))
    Assert-Equal $r.projects.Count 2 'two projects'
    Assert-Equal $r.projects[0].project 'alpha' 'sorted by value'
    Assert-Equal $r.projects[0].steps 7 'alpha steps'; Assert-Equal $r.projects[0].sessions 2 'alpha sessions'; Assert-Equal $r.projects[0].raw 8120000 'alpha raw'
    Assert-Near $r.projects[0].valueUsd 13.02 'alpha value' 1e-6
    Assert-Equal $r.projects[1].project 'beta' 'beta'; Assert-Equal $r.projects[1].steps 3 'beta steps'
}

# ---------------------------------------------------------------- 6. live

Test-Case 'live: ReadLiveSessions keeps alive PIDs only' {
    $e = New-TestEnv
    $dead = Get-DeadPid
    Write-LiveSession $e "$PID.json" $PID 'SL1' 'busy' 'alive one'
    Write-LiveSession $e "$dead.json" $dead 'SL4' 'busy' 'dead one'
    Write-LiveSession $e 'nosid.json' $PID '' 'busy'
    Write-LiveSession $e 'zeropid.json' 0 'SL5' 'busy'
    [IO.File]::WriteAllText((Join-Path $e.ClaudeDir 'sessions\broken.json'), '{ not json', $Utf8)
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    $l = @($an.ReadLiveSessions())
    Assert-Equal $l.Count 1 'only the alive, valid session'
    Assert-Equal $l[0].Sid 'SL1' 'sid'; Assert-Equal $l[0].Pid $PID 'pid'; Assert-Equal $l[0].Status 'busy' 'status'
    Assert-Equal $l[0].Name 'alive one' 'name'; Assert-Equal $l[0].Entry 'cli' 'entry'; Assert-Equal $l[0].Kind 'interactive' 'kind'
    $e2 = New-TestEnv
    Assert-Equal @([CcDash.Analytics]::new((New-LoadedStore $e2)).ReadLiveSessions()).Count 0 'no sessions dir'
}
Test-Case 'live: a reused PID (process started after the session) does not count' {
    $e = New-TestEnv
    $procStart = ([DateTimeOffset](Get-Process -Id $PID).StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
    $dir = Join-Path $e.ClaudeDir 'sessions'
    [void][IO.Directory]::CreateDirectory($dir)
    $mk = { param($Name, $Started) [IO.File]::WriteAllText((Join-Path $dir $Name), (@{ pid = $PID; sessionId = $Name; status = 'idle'; startedAt = $Started; updatedAt = $Started } | ConvertTo-Json -Compress), $Utf8) }
    & $mk 'old.json' ($procStart - 3600000)
    & $mk 'ok.json' ($procStart + 1000)
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-SetEqual (@($an.ReadLiveSessions()) | ForEach-Object Sid) @('ok.json') 'only the session that started after the process'
}
Test-Case 'live: working/idle/waiting counts and today totals' {
    $e = New-TestEnv
    $dead = Get-DeadPid
    Write-LiveSession $e "$PID.json" $PID 'S-LT' 'busy' 'work session'
    Write-LiveSession $e "$PID-b.json" $PID 'SL2' 'idle'
    Write-LiveSession $e "$PID-c.json" $PID 'SL3' 'waiting'
    Write-LiveSession $e "$dead.json" $dead 'SL4' 'busy'
    $now = Get-NowMs
    $midnight = [DateTimeOffset]::new([datetime]::Today).ToUnixTimeMilliseconds()
    $t = [math]::Max($midnight + 1000, $now - 120000)
    $y = $midnight - 2 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'S-LT') @(
        (New-UserLine -Sid S-LT -Uuid ly1 -Ts $y -Content 'yesterday prompt'),
        (New-StdStepLine -Sid S-LT -Ts $y -MsgId my1 -Tools @((New-ToolUse 'ty1' 'Bash'))),
        (New-UserLine -Sid S-LT -Uuid lt1 -Ts $t -Content 'today 1'),
        (New-UserLine -Sid S-LT -Uuid lt2 -Ts ($t + 1000) -Content 'today 2'),
        (New-StdStepLine -Sid S-LT -Ts ($t + 2000) -MsgId mt1 -Tools @((New-ToolUse 'tt1' 'Bash'), (New-ToolUse 'tt2' 'Read'))),
        (New-StdStepLine -Sid S-LT -Ts ($t + 3000) -MsgId mt2 -Tools @((New-ToolUse 'tt3' 'Edit'))),
        (New-EditResultLine -Sid S-LT -Uuid le1 -Ts ($t + 4000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-a', '+b', '+c'))) }),
        (New-EditResultLine -Sid S-LT -Uuid le2 -Ts ($t + 5000) -Result @{ type = 'create'; filePath = 'C:\work\alpha\b.txt'; content = "1`n2`n3" }),
        (New-CompactLine -Sid S-LT -Uuid lc1 -Ts ($t + 6000))
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Live())
    Assert-Equal $r.counts.working 1 'working'; Assert-Equal $r.counts.idle 1 'idle'; Assert-Equal $r.counts.waiting 1 'waiting (dead PID not counted)'
    Write-LiveSession $e 'unknown.json' $PID 'SL6' 'something-new'
    Assert-Equal (ConvertTo-Plain ($an.Live())).counts.idle 2 'unknown status counts as idle'
    Assert-Equal @($an.ReadLiveSessions()).Count 4 'files with the same pid are separate sessions'
    Assert-Equal $r.today.prompts 2 'today prompts'
    Assert-Equal $r.today.toolCalls 3 'today tool calls'
    Assert-Equal $r.today.linesAdded 5 'today lines added'; Assert-Equal $r.today.linesRemoved 1 'today lines removed'
    Assert-Equal $r.today.compactions 1 'today compactions'
    Assert-Equal $r.today.steps 2 'today steps'; Assert-Equal $r.today.raw 2320000 'today raw'; Assert-Near $r.today.valueUsd 3.72 'today value' 1e-6
    $live = @($r.sessions | Where-Object { $_.live })
    Assert-SetEqual ($live | ForEach-Object sid) @('S-LT', 'SL2', 'SL3') 'live rows'
    $row = $live | Where-Object sid -eq 'S-LT'
    Assert-Equal $row.steps 3 'session steps cover all time'; Assert-Equal $row.project 'alpha' 'project'; Assert-Equal $row.group 'working' 'group'
    Assert-Equal $row.name 'work session' 'name'
    Assert-Equal $r.store.steps 3 'store steps'
}
Test-Case 'live: five-hour and weekly windows from the real clock' {
    $e = New-TestEnv -FiveHourBudget 40 -WeeklyBudget 100
    $now = Get-NowMs
    $t1 = $now - 8 * $MS_HOUR; $t2 = $now - $MS_HOUR
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk $t1 'w1'), (& $mk $t2 'w2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    $f = $r.windows.fiveHour
    Assert-Equal $f.active $true 'active'
    Assert-Equal $f.start ($t2 - ($t2 % $MS_HOUR)) 'start snapped to the hour'
    Assert-Equal $f.end ($f.start + 5 * $MS_HOUR) 'end'
    Assert-Equal $f.steps 1 'only the step inside the window'; Assert-Near $f.valueUsd 4 'value'; Assert-Near $f.pct 10 'pct of budget'; Assert-Equal $f.budgetUsd 40 'budget'
    $w = $r.windows.weekly
    Assert-Equal $w.active $true 'weekly active'; Assert-Equal $w.steps 2 'weekly steps (rolling 7 days)'; Assert-Near $w.valueUsd 8 'weekly value'; Assert-Near $w.pct 8 'weekly pct'
    Assert-Equal $r.windows.weeklyAnchorSet $false 'no anchor'
    # no current window
    $e2 = New-TestEnv
    Add-Lines (Get-TranscriptPath $e2 'S1') @((& $mk $t1 'w1'))
    $s2 = New-LoadedStore $e2; [void]$s2.Scan($null)
    $r2 = ConvertTo-Plain ([CcDash.Analytics]::new($s2).Live())
    Assert-Equal $r2.windows.fiveHour.active $false 'inactive'; Assert-Equal $r2.windows.fiveHour.steps 0 'inactive steps'; Assert-Equal $r2.windows.fiveHour.pct $null 'no budget no pct'
    # anchored week
    $e3 = New-TestEnv -Anchor '2026-11-02T08:00:00Z'
    $r3 = ConvertTo-Plain ([CcDash.Analytics]::new((New-LoadedStore $e3)).Live())
    Assert-Equal $r3.windows.weeklyAnchorSet $true 'anchor set'
    Assert-Equal ($r3.windows.weekly.end - $r3.windows.weekly.start) (7 * $MS_DAY) 'week length'
    Assert-True ($r3.windows.weekly.start -le $r3.now -and $r3.now -lt $r3.windows.weekly.end) 'now inside the week'
}
function Write-PlanLimits($TestEnv, [long]$CapturedAt, $Five, $Week) {
    $o = [ordered]@{ capturedAt = $CapturedAt }
    if ($Five) { $o.fiveHour = $Five }
    if ($Week) { $o.sevenDay = $Week }
    [void][IO.Directory]::CreateDirectory($TestEnv.DataDir)
    [IO.File]::WriteAllText((Join-Path $TestEnv.DataDir 'ratelimits.json'), ($o | ConvertTo-Json -Compress), $Utf8)
}
Test-Case 'live: real plan limits from ratelimits.json' {
    $e = New-TestEnv -FiveHourBudget 999 -WeeklyBudget 100
    $now = Get-NowMs
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk ($now - 3 * $MS_HOUR) 'p1'), (& $mk ($now - $MS_HOUR) 'p2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 20; resetsAt = $now + $MS_HOUR } @{ usedPct = 2; resetsAt = $now + 3 * $MS_DAY }
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    $f = $r.windows.fiveHour
    Assert-Equal $f.source 'plan' 'five source'; Assert-Equal $f.planPct 20 'five plan pct'
    Assert-Equal $f.start ($now - 4 * $MS_HOUR) 'five start from resets_at'; Assert-Equal $f.end ($now + $MS_HOUR) 'five end = resets_at'
    Assert-Equal $f.budgetSource 'plan' 'implied budget'; Assert-Near $f.budgetUsd 20 'value before reading / 20 %'
    Assert-Near $f.pct 40 'plan pct plus value since reading at the implied budget'; Assert-Equal $f.steps 2 'steps'
    $w = $r.windows.weekly
    Assert-Equal $w.source 'plan' 'week source'; Assert-Equal $w.budgetSource 'config' 'reading under 5 % falls back to config budget'
    Assert-Near $w.pct 6 'week pct = 2 + 4/100'; Assert-Equal $w.end ($now + 3 * $MS_DAY) 'week end'
    Assert-Equal $r.windows.weeklyAnchorSet $true 'a real week counts as anchored'
}
Test-Case 'live: expired plan window still calibrates the estimate' {
    $e = New-TestEnv
    $now = Get-NowMs
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    $reset = $now - 30 * 60000
    # Up to 10 min ago but inside the current clock hour: x1's 5-hour window ends at the top of this hour,
    # so x2 must start the new window at any time of day.
    $t3 = $now - [Math]::Min(10 * 60000, $now % $MS_HOUR)
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk ($now - 5 * $MS_HOUR) 'x1'), (& $mk $t3 'x2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - $MS_HOUR) @{ usedPct = 50; resetsAt = $reset } $null
    $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Equal $f.source 'estimate' 'expired reading is not current'
    Assert-Equal $f.start ([Math]::Max($reset, $t3 - ($t3 % $MS_HOUR))) 'new window follows the known reset'
    Assert-Near $f.budgetUsd 8 'budget implied by the old window'; Assert-Near $f.pct 50 'estimate at the implied budget'
    # broken file: estimate, no error; the budget from the earlier reading is remembered
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'ratelimits.json'), '{', $Utf8)
    $f2 = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Equal $f2.source 'estimate' 'bad JSON falls back'; Assert-Near $f2.budgetUsd 8 'remembered budget'; Assert-Near $f2.pct 50 'estimate at the remembered budget'
}
# Before: fiveHour and sevenDay from before a fall, each with capturedAt.
function Write-ModelLimits($TestEnv, [long]$CapturedAt, [object[]]$Windows, $Before = $null) {
    [void][IO.Directory]::CreateDirectory($TestEnv.DataDir)
    $o = [ordered]@{ capturedAt = $CapturedAt; windows = $Windows }
    if ($Before) { $o.before = $Before }
    [IO.File]::WriteAllText((Join-Path $TestEnv.DataDir 'ratelimits-models.json'), ($o | ConvertTo-Json -Compress -Depth 4), $Utf8)
}
Test-Case 'live: per-model weekly limits from ratelimits-models.json' {
    $e = New-TestEnv
    $now = Get-NowMs
    $mk = { param($Ts, $Id, $Model) New-AssistantLine -Ts $Ts -MsgId $Id -Model $Model -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (& $mk ($now - 2 * $MS_DAY) 'f1' 'claude-fable-5-2'), (& $mk ($now - $MS_HOUR) 'f2' 'claude-fable-5-2'),
        (& $mk ($now - $MS_HOUR) 'o1' 'claude-opus-5-5'), (& $mk ($now - 8 * $MS_DAY) 'f0' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $a = [CcDash.Analytics]::new($s)
    Assert-Equal @((ConvertTo-Plain $a.Live()).windows.models).Count 0 'no file: no model gauges'
    Write-ModelLimits $e ($now - 2 * $MS_HOUR) @(
        [ordered]@{ name = 'Fable'; usedPct = 60; resetsAt = $now + 3 * $MS_DAY },
        [ordered]@{ name = 'Old'; usedPct = 10; resetsAt = $now - $MS_HOUR },
        [ordered]@{ name = ''; usedPct = 5; resetsAt = $now + $MS_DAY }, [ordered]@{ name = 'Bad'; usedPct = 'x' },
        [ordered]@{ name = 'Opus only'; usedPct = 30; resetsAt = $now + 3 * $MS_DAY },
        [ordered]@{ name = 'Unknown'; usedPct = 40; resetsAt = 0 })
    $m = @((ConvertTo-Plain $a.Live()).windows.models)
    Assert-Equal $m.Count 4 'empty name and non-numeric % dropped'
    Assert-True ($m[2].valueUsd -gt 0) 'a name with more words matches on its first word (the Opus step)'
    Assert-Equal $m[3].current $true 'unknown reset: the % stays current'; Assert-Equal $m[3].resetKnown $false 'reset unknown'
    Assert-Equal $m[3].valueUsd 0 'unknown reset: no window, no value'; Assert-Equal $m[0].resetKnown $true 'known reset'
    Assert-Equal $m[0].name 'Fable' 'name'; Assert-Equal $m[0].current $true 'current'; Assert-Equal $m[0].planPct 60 'plan pct'
    Assert-Equal $m[0].start ($now - 4 * $MS_DAY) 'start = reset - 7 days'; Assert-Equal $m[0].end ($now + 3 * $MS_DAY) 'end = reset'
    # All steps have the same size: f2 is the one Fable step since the reading, f1 and f2 are in the window.
    Assert-True ($m[0].sinceUsd -gt 0) 'Fable value since the reading'
    Assert-Near $m[0].valueUsd (2 * $m[0].sinceUsd) 'only Fable steps inside the window'
    Assert-Near $m[0].listBudgetUsd (8 / 0.6) 'the whole limit: $8 at the reading of 60 %' 0.01
    Assert-Equal $m[2].listBudgetUsd $null 'no use of the model before the reading: not known'
    Assert-Equal $m[3].listBudgetUsd $null 'unknown reset: not known'
    Assert-Equal $m[1].current $false 'a window whose reset has passed is not current'; Assert-Equal $m[1].valueUsd 0 'no value for it'
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'ratelimits-models.json'), '{', $Utf8)
    Assert-Equal @((ConvertTo-Plain $a.Live()).windows.models).Count 4 'bad JSON keeps the last good reading'
}
Test-Case 'config: fableWeight defaults to 2.5 and ignores bad values' {
    Assert-Near ([CcDash.Config]::FromJson('{}').FableWeight) 2.5 'default'
    Assert-Near ([CcDash.Config]::FromJson('{"fableWeight": 3}').FableWeight) 3 'number'
    Assert-Near ([CcDash.Config]::FromJson('{"fableWeight": "2"}').FableWeight) 2 'numeric string'
    foreach ($bad in '0', '-1', '"abc"', 'null', '100') { Assert-Near ([CcDash.Config]::FromJson("{`"fableWeight`": $bad}").FableWeight) 2.5 "bad value $bad" }
}
# 1M input tokens: $4 for Opus 5.5, $8 for Fable 5.2 (pricing.json).
function New-InputStep([long]$Ts, [string]$Id, [string]$Model = 'claude-opus-5-5') {
    New-AssistantLine -Ts $Ts -MsgId $Id -Model $Model -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0)
}
Test-Case 'plan weight: Fable counts fableWeight times its list value in the % math, not in the shown value' {
    $e = New-TestEnv -FiveHourBudget 999
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'p1'), (New-InputStep ($now - $MS_HOUR) 'f1' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } $null
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    $f = $r.windows.fiveHour
    Assert-Near $f.budgetUsd 40 'budget from the Opus step before the reading ($4 / 10 %)'
    Assert-Near $f.valueUsd 12 'shown value is the plain list value ($4 + $8)'
    Assert-Near $f.planValueUsd 24 'plan value: $4 Opus + 2.5 x $8 Fable'
    Assert-Near $f.pct 60 '10 % + 2.5 x $8 / $40'
    Assert-Near $r.windows.fableWeight 2.5 'weight sent to the page'
}
Test-Case 'plan weight: the implied budget and the estimate use the weighted value too' {
    $e = New-TestEnv -WeeklyBudget 100 -FableWeight 3
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'f1' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $w = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.weekly
    Assert-Equal $w.budgetSource 'config' 'no reading: config budget'
    Assert-Near $w.pct 24 'estimate: 3 x $8 / $100'
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 20; resetsAt = $now + $MS_HOUR } $null
    $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Near $f.budgetUsd 120 'implied budget: 3 x $8 / 20 %'
}
Test-Case 'plan weight: budgets learned with another weight are dropped, the reset time is kept' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $mem = Join-Path $e.DataDir 'plan-memory.json'
    [IO.File]::WriteAllText($mem, '{"version":1,"weekAnchor":1790000000000,"fiveBudgetUsd":50,"weekBudgetUsd":900,"fiveSamples":[{"resetsAt":1790000000000,"budgetUsd":50}]}', $Utf8)
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Equal $m.WeekAnchor 1790000000000 'anchor kept'
    Assert-Equal $m.WeekBudgetUsd 0 'unweighted week budget dropped'; Assert-Equal $m.FiveBudgetUsd 0 'five budget dropped'
    Assert-Equal $m.FiveSamples.Count 0 'samples dropped'
    # Learned at weight 2.5: kept with 2.5, dropped when the config weight changes.
    [IO.File]::WriteAllText($mem, '{"version":2,"fableWeight":2.5,"weekAnchor":1790000000000,"fiveBudgetUsd":50,"weekBudgetUsd":900,"fiveSamples":[]}', $Utf8)
    Assert-Equal ([CcDash.Analytics]::new((New-LoadedStore $e)).Memory().WeekBudgetUsd) 0 'version 2 counted excluded sessions: dropped'
    [IO.File]::WriteAllText($mem, '{"version":3,"fableWeight":2.5,"weekAnchor":1790000000000,"fiveBudgetUsd":50,"weekBudgetUsd":900,"fiveSamples":[]}', $Utf8)
    Assert-Near ([CcDash.Analytics]::new((New-LoadedStore $e)).Memory().WeekBudgetUsd) 900 'same weight: kept'
    $e3 = New-TestEnv -FableWeight 3; [void][IO.Directory]::CreateDirectory($e3.DataDir)
    Copy-Item $mem (Join-Path $e3.DataDir 'plan-memory.json')
    Assert-Equal ([CcDash.Analytics]::new((New-LoadedStore $e3)).Memory().WeekBudgetUsd) 0 'other weight: dropped'
    # The next good reading writes the memory again in the new format, with the current weight.
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e3 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'p1'))
    $s3 = New-LoadedStore $e3; [void]$s3.Scan($null)
    Write-PlanLimits $e3 ($now - 2 * $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } $null
    [void][CcDash.Analytics]::new($s3).Live()
    $saved = Get-Content -Raw (Join-Path $e3.DataDir 'plan-memory.json') | ConvertFrom-Json
    Assert-Equal ([int]$saved.version) 3 'rewritten as version 3'; Assert-Near $saved.fableWeight 3 'with the current weight'
    Assert-Equal ([long]$saved.weekAnchor) 1790000000000 'anchor still there'
}
Test-Case 'config: planRates keeps valid ranges, sorted, without overlaps' {
    $j = '{"planRates":[' +
        '{"from":"2026-12-24T00:00:00Z","to":"2026-12-31T00:00:00Z","rate":0.5},' +
        '{"from":"2026-12-01T00:00:00","to":"2026-12-02T00:00:00Z","rate":"2"},' +
        '{"from":"2026-12-25T00:00:00Z","to":"2027-01-02T00:00:00Z","rate":0.25},' +
        '{"from":"2026-12-10T00:00:00Z","to":"2026-12-09T00:00:00Z","rate":0.5},' +
        '{"from":"2026-12-11T00:00:00Z","to":"2026-12-12T00:00:00Z","rate":0},' +
        '{"from":"2026-12-13T00:00:00Z","to":"2026-12-14T00:00:00Z","rate":11},' +
        '{"from":"nope","to":"2026-12-14T00:00:00Z","rate":0.5},' +
        '{"from":"2026-12-15T00:00:00Z","to":"2026-12-16T00:00:00Z"}, 5]}'
    $c = [CcDash.Config]::FromJson($j)
    Assert-Equal $c.PlanRates.Count 2 'two valid, non-overlapping ranges'
    Assert-Equal $c.PlanRates[0].From (Get-Ms 2026 12 1) 'sorted; no offset means UTC'; Assert-Near $c.PlanRates[0].Rate 2 'numeric string rate'
    Assert-Equal $c.PlanRates[1].To (Get-Ms 2026 12 31) 'the overlapping later range is left out'
    Assert-Near $c.PlanRateAt((Get-Ms 2026 12 24)) 0.5 'start is inside'; Assert-Near $c.PlanRateAt((Get-Ms 2026 12 31)) 1 'end is outside'
    Assert-Near $c.PlanRateAt((Get-Ms 2026 12 20)) 1 'between ranges'
    Assert-Equal ([CcDash.Config]::FromJson('{}').PlanRates.Count) 0 'none by default'
}
function Set-PlanRates($TestEnv, [object[]]$Ranges) {
    $TestEnv.Cfg.PlanRates = [CcDash.Config]::FromJson((@{ planRates = $Ranges } | ConvertTo-Json -Compress -Depth 4)).PlanRates
}
Test-Case 'plan rate: use in a rate range counts at that rate in the % math and the budget, not in the shown value' {
    $e = New-TestEnv
    $now = Get-NowMs
    Set-PlanRates $e @(@{ from = (Get-Iso ($now - 2 * $MS_HOUR - 1000)); to = (Get-Iso ($now + $MS_DAY)); rate = 0.5 })
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'p1'), (New-InputStep ($now - 2 * $MS_HOUR) 'p2'), (New-InputStep ($now - $MS_HOUR) 'p3'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 90 * $MS_MIN) @{ usedPct = 15; resetsAt = $now + $MS_HOUR } $null
    $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Near $f.budgetUsd 40 'implied budget: ($4 + 0.5 x $4) / 15 %'
    Assert-Near $f.valueUsd 12 'shown value: plain list value'; Assert-Near $f.planValueUsd 8 'plan value: $4 + 2 x 0.5 x $4'
    Assert-Near $f.pct 20 '15 % + 0.5 x $4 / $40'
    Assert-Near $f.rate 0.5 'current rate sent to the page'; Assert-True ($f.rateUntil -gt $now) 'with its end'
    Assert-Equal $f.rated $true 'the window holds rated use'; Assert-Equal $f.hasFable $false 'and no Fable'
}
Test-Case 'plan rate: the budget at list prices takes the rates of the time that is left, and the share of Fable so far' {
    $now = Get-NowMs
    # The window ends in 2 hours. Each case: the steps (hours ago, model), the rate ranges (hours from now, rate), the result.
    # A step has a list value of $4, for Fable $8. The budget in the config is $100.
    $cases = @(
        @('no rates, no Fable', @(, @(1, 'claude-opus-5-5')), @(), 100),
        @('Fable only', @(, @(1, 'claude-fable-5-2')), @(), 40),
        @('half rate all the time', @(, @(1, 'claude-opus-5-5')), @(, @(-9, 9, 0.5)), 200),
        # $4 + ($100 - $2) at the usual rate.
        @('half rate that is over', @(, @(2, 'claude-opus-5-5')), @(, @(-9, -1, 0.5)), 102),
        # $4 + ($100 - $2) / 0.75: half rate in the first of the last two hours.
        @('half rate that ends in the window', @(, @(1, 'claude-opus-5-5')), @(, @(-9, 1, 0.5)), (4 + 98 / 0.75)),
        # $12 + ($100 - $12) / (2 x 0.5): $4, and $8 for Fable at 2.5, so $24 for $12.
        @('Fable and half rate', @(@(1, 'claude-opus-5-5'), @(1, 'claude-fable-5-2')), @(, @(-9, 9, 0.5)), 100)
    )
    foreach ($c in $cases) {
        $e = New-TestEnv -FiveHourBudget 100
        if ($c[2].Count) { Set-PlanRates $e @($c[2] | ForEach-Object { @{ from = (Get-Iso ($now + $_[0] * $MS_HOUR)); to = (Get-Iso ($now + $_[1] * $MS_HOUR)); rate = $_[2] } }) }
        $i = 0
        Add-Lines (Get-TranscriptPath $e 'S1') @($c[1] | ForEach-Object { $i++; New-InputStep ($now - $_[0] * $MS_HOUR) "lb$i" $_[1] })
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        # Under 5 %: the budget is the one in the config.
        Write-PlanLimits $e ($now - $MS_MIN) @{ usedPct = 1; resetsAt = $now + 2 * $MS_HOUR } $null
        $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
        Assert-Equal $f.budgetSource 'config' "fixture: $($c[0])"
        Assert-Near $f.listBudgetUsd $c[3] $c[0] 0.1
    }
}
Test-Case 'plan rate: the maximum of a per-model gauge takes the plan rates too, and needs a reading of 5 %' {
    $e = New-TestEnv
    $now = Get-NowMs
    # Half rate up to one day before the reset, which is in 3 days.
    Set-PlanRates $e @(@{ from = (Get-Iso ($now - 9 * $MS_DAY)); to = (Get-Iso ($now + 2 * $MS_DAY)); rate = 0.5 })
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - $MS_DAY) 'pm1' 'claude-fable-5-2'), (New-InputStep ($now - $MS_MIN) 'pm2' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $a = [CcDash.Analytics]::new($s)
    $read = { param($Pct) Write-ModelLimits $e ($now - $MS_HOUR) @(, [ordered]@{ name = 'Fable'; usedPct = $Pct; resetsAt = $now + 3 * $MS_DAY }); @((ConvertTo-Plain $a.Live()).windows.models)[0] }
    # $4 of the plan at 10 %: $40. Used: $16 at list prices, $8 of the plan. The other $32 are at 2/3 (two days of 0.5, one of 1).
    Assert-Near (& $read 10).listBudgetUsd (16 + 32 / (2 / 3)) 'maximum' 0.01
    Assert-Equal (& $read 4).listBudgetUsd $null 'under 5 %: too coarse'
    # The weekly % fell, and no reset is recorded: the value holds use from before it, the 10 % does not.
    $end = $now + 3 * $MS_DAY
    Write-PlanLimits $e ($now - $MS_HOUR) $null @{ usedPct = 8; resetsAt = $end }
    Write-ModelLimits $e ($now - $MS_HOUR) @(, [ordered]@{ name = 'Fable'; usedPct = 10; resetsAt = $end }) @{ sevenDay = @{ usedPct = 70; resetsAt = $end; capturedAt = $now - 3 * $MS_HOUR } }
    $w = (ConvertTo-Plain $a.Live()).windows
    Assert-True ($null -ne $w.planDrop) 'fixture: a fall'; Assert-Equal @($w.models)[0].listBudgetUsd $null 'not known until the reset is recorded'
}
Test-Case 'plan rate: a range that has not started yet keeps the learned budgets' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'),
        ('{"version":3,"fableWeight":2.5,"weekAnchor":1790000000000,"weekBudgetUsd":900,"fiveSamples":[{"resetsAt":' + ($now - $MS_HOUR) + ',"budgetUsd":40}]}'), $Utf8)
    Set-PlanRates $e @(@{ from = (Get-Iso ($now + $MS_DAY)); to = (Get-Iso ($now + 2 * $MS_DAY)); rate = 0.5 })
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Near $m.WeekBudgetUsd 900 'week kept'; Assert-Equal $m.FiveSamples.Count 1 'samples kept'
}
Test-Case 'plan rate: changed ranges drop the budgets learned over them, earlier five-hour samples stay' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $mem = Join-Path $e.DataDir 'plan-memory.json'
    $from = Get-Ms 2026 6 1 12
    $old = '{"version":3,"fableWeight":2.5,"weekAnchor":1790000000000,"fiveBudgetUsd":50,"weekBudgetUsd":900,' +
        '"fiveSamples":[{"resetsAt":' + ($from - $MS_HOUR) + ',"budgetUsd":40},{"resetsAt":' + ($from + $MS_HOUR) + ',"budgetUsd":100}]'
    [IO.File]::WriteAllText($mem, $old + '}', $Utf8)
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Equal $m.FiveSamples.Count 2 'no ranges on either side: kept'; Assert-Near $m.WeekBudgetUsd 900 'week kept'
    Set-PlanRates $e @(@{ from = (Get-Iso $from); to = (Get-Iso ($from + 7 * $MS_DAY)); rate = 0.5 })
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Equal $m.FiveSamples.Count 1 'the window that ends after the new range starts is dropped'
    Assert-Near $m.FiveBudgetUsd 40 'median of what is left'; Assert-Equal $m.WeekBudgetUsd 0 'week budget dropped'
    Assert-Equal $m.WeekAnchor 1790000000000 'anchor kept'
    $same = $old + ',"planRates":[{"from":' + $from + ',"to":' + ($from + 7 * $MS_DAY) + ',"rate":0.5}]}'
    [IO.File]::WriteAllText($mem, $same, $Utf8)
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Equal $m.FiveSamples.Count 2 'learned with the same ranges: kept'; Assert-Near $m.WeekBudgetUsd 900 'week kept'
}
Test-Case 'plan reset: a reset before the reading makes the budget count from it' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 4 * $MS_HOUR) 'p1'), (New-InputStep ($now - 2 * $MS_HOUR) 'p2'), (New-InputStep ($now - 30 * $MS_MIN) 'p3'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } @{ usedPct = 10; resetsAt = $now + $MS_DAY }
    $a = [CcDash.Analytics]::new($s)
    Assert-True $a.ChangePlanReset($now - 3 * $MS_HOUR, $false) 'recorded'
    $r = ConvertTo-Plain $a.Live()
    foreach ($g in $r.windows.fiveHour, $r.windows.weekly) {
        Assert-Near $g.budgetUsd 40 'only the step after the reset: $4 / 10 %'
        Assert-Near $g.valueUsd 8 'value from the reset on'; Assert-Near $g.pct 20 '10 % + $4 / $40'
        Assert-Equal $g.resetAfterReading $false 'reset before the reading'; Assert-Equal $g.resetAt ($now - 3 * $MS_HOUR) 'reset time sent'
    }
    Assert-Equal @($r.windows.planResets).Count 1 'listed for the page'
    $saved = Get-Content -Raw (Join-Path $e.DataDir 'plan-memory.json') | ConvertFrom-Json
    Assert-Near $saved.weekBudgetUsd 40 'learned again at once'
}
Test-Case 'plan reset: a reset after the reading counts from it, without the reading''s %' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'p1'), (New-InputStep ($now - 30 * $MS_MIN) 'p2'),
        (New-InputStep ($now - 20 * $MS_MIN) 'f1' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } $null
    Write-ModelLimits $e ($now - 2 * $MS_HOUR) @(, [ordered]@{ name = 'Fable'; usedPct = 30; resetsAt = $now + $MS_DAY })
    $a = [CcDash.Analytics]::new($s)
    [void]$a.ChangePlanReset($now - $MS_HOUR, $false)
    $r = ConvertTo-Plain $a.Live()
    $f = $r.windows.fiveHour
    Assert-Near $f.budgetUsd 40 'budget from the reading before the reset'
    Assert-Equal $f.resetAfterReading $true 'flagged'; Assert-Equal $f.hasFable $true 'Fable in the window'; Assert-Equal $f.rated $false 'no rate'
    Assert-Near $f.valueUsd 12 'value since the reset only'; Assert-Near $f.pct 60 '($4 + 2.5 x $8) / $40, without the 10 %'
    $mg = @($r.windows.models)[0]
    Assert-Equal $mg.planPct 0 'Fable gauge: the old % is gone'; Assert-Equal $mg.resetAfterReading $true 'flagged'
    Assert-Near $mg.valueUsd 8 'Fable value since the reset'; Assert-Equal $mg.listBudgetUsd $null 'no maximum until the next reading'
}
Test-Case 'plan drop: a lower /usage weekly % in the same window is a suggested reset, not a reading' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    $weekEnd = $now + 2 * $MS_DAY
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'), '{"version":3,"fableWeight":2.5,"weekBudgetUsd":100,"fiveSamples":[]}', $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 5 * $MS_HOUR) 'p0'), (New-InputStep ($now - 2 * $MS_HOUR) 'p1'), (New-InputStep ($now - $MS_HOUR) 'p2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 10 * $MS_MIN) $null @{ usedPct = 8; resetsAt = $weekEnd }
    # The same window within 90 minutes: one source has the reset time as text.
    Write-ModelLimits $e ($now - 10 * $MS_MIN) @() @{ sevenDay = @{ usedPct = 70; resetsAt = $weekEnd + 30 * $MS_MIN; capturedAt = $now - 3 * $MS_HOUR } }
    $a = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain $a.Live()
    Assert-Near $r.windows.weekly.planPct 70 'the higher reading stays until a reset is recorded'
    $d = $r.windows.planDrop
    Assert-True ($null -ne $d) 'drop reported'; Assert-Equal $d.weekly $true 'in the week'
    Assert-Equal $d.from ($now - 3 * $MS_HOUR) 'from the higher reading'; Assert-Equal $d.to ($now - 10 * $MS_MIN) 'to the lower one'
    Assert-Near $d.fromPct 70 'from %'; Assert-Near $d.toPct 8 'to %'
    Assert-Equal $d.suggestedAt ($now - 2 * $MS_HOUR - $MS_MIN) 'suggested: just before the use that makes 8 % of $100'
    Assert-True $a.ChangePlanReset($d.suggestedAt, $false) 'recorded'
    $r = ConvertTo-Plain $a.Live()
    Assert-Equal $r.windows.planDrop $null 'no drop once a reset is recorded between the readings'
    $w = $r.windows.weekly
    Assert-Near $w.planPct 8 'the /usage reading is used'; Assert-Equal $w.capturedAt ($now - 10 * $MS_MIN) 'with its time'
    Assert-Equal $w.end $weekEnd 'with the stored reset time'
    Assert-Near $w.budgetUsd 100 'budget from the use since the reset: $8 / 8 %'
}
Test-Case 'plan drop: a window time after the reading''s own time is not trusted' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    $o = [ordered]@{ capturedAt = $now - 5 * $MS_MIN; sevenDay = [ordered]@{ usedPct = 70; resetsAt = $now + 2 * $MS_DAY; capturedAt = $now + $MS_HOUR } }
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'ratelimits.json'), ($o | ConvertTo-Json -Compress), $Utf8)
    $w = (ConvertTo-Plain ([CcDash.Analytics]::new((New-LoadedStore $e)).Live())).windows
    Assert-Equal $w.weekly.capturedAt ($now - 5 * $MS_MIN) 'clamped to the reading''s time'
}
Test-Case 'plan drop: a small fall, a higher % and another window are no drop' {
    $e = New-TestEnv
    $now = Get-NowMs
    $weekEnd = $now + 2 * $MS_DAY
    $s = New-LoadedStore $e
    foreach ($c in @(48, 0, 'a small fall'), @(55, 0, 'higher'), @(2, (7 * $MS_DAY), 'a later window')) {
        Write-PlanLimits $e ($now - $MS_HOUR) $null @{ usedPct = $c[0]; resetsAt = $weekEnd + $c[1] }
        Write-ModelLimits $e ($now - $MS_HOUR) @() @{ sevenDay = @{ usedPct = 50; resetsAt = $weekEnd; capturedAt = $now - 3 * $MS_HOUR } }
        $w = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows
        Assert-Near $w.weekly.planPct $c[0] "$($c[2]): the new reading is used"; Assert-Equal $w.planDrop $null "$($c[2]): no drop"
    }
}
Test-Case 'plan drop: a reset clears both windows, and one recorded time releases both' {
    $e = New-TestEnv
    $now = Get-NowMs
    $weekEnd = $now + 2 * $MS_DAY; $fiveEnd = $now + 2 * $MS_HOUR
    $s = New-LoadedStore $e
    $five = @{ usedPct = 40; resetsAt = $fiveEnd; capturedAt = $now - $MS_HOUR }
    Write-PlanLimits $e ($now - 10 * $MS_MIN) @{ usedPct = 1; resetsAt = $fiveEnd } @{ usedPct = 0; resetsAt = $weekEnd }
    Write-ModelLimits $e ($now - 10 * $MS_MIN) @() @{ fiveHour = $five; sevenDay = @{ usedPct = 70; resetsAt = $weekEnd; capturedAt = $now - 2 * $MS_HOUR } }
    $a = [CcDash.Analytics]::new($s)
    $w = (ConvertTo-Plain $a.Live()).windows
    Assert-Near $w.fiveHour.planPct 40 '5-hour window held'; Assert-Near $w.weekly.planPct 70 'week held'
    Assert-Equal $w.planDrop.weekly $true 'the week is named'; Assert-Equal $w.planDrop.from ($now - $MS_HOUR) 'after the later of the two old readings'
    Assert-True $a.ChangePlanReset($w.planDrop.suggestedAt, $false) 'recorded'
    $w = (ConvertTo-Plain $a.Live()).windows
    Assert-Near $w.fiveHour.planPct 1 '5-hour window released'; Assert-Near $w.weekly.planPct 0 'week released'; Assert-Equal $w.planDrop $null 'no note'
    # Only the 5-hour window shows the reset, because the week had little use.
    Assert-True $a.ChangePlanReset(@($w.planResets)[0], $true) 'removed again'
    Write-PlanLimits $e ($now - 9 * $MS_MIN) @{ usedPct = 1; resetsAt = $fiveEnd } @{ usedPct = 0; resetsAt = $weekEnd }
    Write-ModelLimits $e ($now - 9 * $MS_MIN) @() @{ fiveHour = $five; sevenDay = @{ usedPct = 2; resetsAt = $weekEnd; capturedAt = $now - 2 * $MS_HOUR } }
    $d = (ConvertTo-Plain $a.Live()).windows.planDrop
    Assert-Equal $d.weekly $false 'the 5-hour window is named'; Assert-Near $d.fromPct 40 'with its %'
}
Test-Case 'plan reset: times out of range are refused; a reset can be removed' {
    $e = New-TestEnv
    $now = Get-NowMs
    $a = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal $a.ChangePlanReset($now + 10 * $MS_MIN, $false) $false 'future refused'
    Assert-Equal $a.ChangePlanReset($now - 8 * $MS_DAY, $false) $false 'older than 7 days refused'
    Assert-Equal $a.ChangePlanReset(0, $false) $false 'no time refused'
    Assert-True $a.ChangePlanReset($now - $MS_HOUR, $false) 'recorded'
    Assert-True $a.ChangePlanReset($now - $MS_HOUR, $false) 'twice is fine'
    Assert-Equal $a.PlanResets().Count 1 'kept once'
    Assert-Equal ([CcDash.Analytics]::new((New-LoadedStore $e))).PlanResets().Count 1 'saved to the file'
    Assert-True $a.ChangePlanReset($now - $MS_HOUR, $true) 'removed'
    Assert-Equal $a.PlanResets().Count 0 'gone'
    [IO.File]::WriteAllText($a.PlanResetsPath, '{', $Utf8)
    Assert-Equal ([CcDash.Analytics]::new((New-LoadedStore $e))).PlanResets().Count 0 'bad JSON: none'
    Assert-True (Test-Path ($a.PlanResetsPath + '.bad')) 'the damaged file is kept aside'
    foreach ($i in 1..55) { [void]$a.ChangePlanReset($now - $i * $MS_MIN, $false) }
    Assert-Equal $a.PlanResets().Count 50 'at most 50 kept'
    Assert-Equal $a.PlanResets()[0] ($now - 50 * $MS_MIN) 'the oldest go first'
}
Test-Case 'plan reset: recorded late, it drops the sample of the older window that holds it' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    $old = $now - 3 * $MS_HOUR
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'),
        ('{"version":3,"fableWeight":2.5,"weekAnchor":1790000000000,"fiveSamples":[{"resetsAt":' + ($old - 6 * $MS_HOUR) + ',"budgetUsd":40},{"resetsAt":' + $old + ',"budgetUsd":200}]}'), $Utf8)
    $a = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Near $a.Memory().FiveBudgetUsd 120 'median before'
    Assert-True $a.ChangePlanReset($old - $MS_HOUR, $false) 'recorded'
    Assert-Equal $a.Memory().FiveSamples.Count 1 'the window that holds the reset is dropped'
    $saved = Get-Content -Raw (Join-Path $e.DataDir 'plan-memory.json') | ConvertFrom-Json
    Assert-Near $saved.fiveBudgetUsd 40 'saved with the new median'
    Assert-Equal @($saved.planRates).Count 0 'with the current (no) ranges'
}
function Set-ExcludedSessions($TestEnv, [string[]]$Sids) {
    $p = Join-Path $TestEnv.Root 'excluded.txt'
    [IO.File]::WriteAllText($p, (($Sids -join "`r`n") + "`r`n"), $Utf8)
    $TestEnv.Cfg.ExcludedSessionsPath = $p
}
function New-CliStep([string]$Sid, [long]$Ts, [string]$Model = 'claude-opus-5-5') {
    New-AssistantLine -Sid $Sid -Ts $Ts -Model $Model -Entry 'sdk-cli' -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0)
}
Test-Case 'excluded: listed sessions are left out of the plan gauges, not out of the totals' {
    $e = New-TestEnv -FiveHourBudget 999
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'p1'), (New-InputStep ($now - $MS_HOUR) 'p2' 'claude-fable-5-2'))
    Add-Lines (Get-TranscriptPath $e 'X1') @((New-CliStep 'X1' ($now - 3 * $MS_HOUR)), (New-CliStep 'X1' ($now - $MS_HOUR) 'claude-fable-5-2'))
    Set-ExcludedSessions $e @('X1')
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } @{ usedPct = 10; resetsAt = $now + $MS_DAY }
    Write-ModelLimits $e ($now - 2 * $MS_HOUR) @(, [ordered]@{ name = 'Fable'; usedPct = 20; resetsAt = $now + $MS_DAY })
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    foreach ($g in $r.windows.fiveHour, $r.windows.weekly) {
        Assert-Near $g.budgetUsd 40 'budget from the own step only'; Assert-Near $g.valueUsd 12 'own value only'
        Assert-Near $g.pct 60 'projection from own use only'; Assert-Equal $g.steps 2 'own steps only'
    }
    Assert-Near @($r.windows.models)[0].valueUsd 8 'Fable gauge: own Fable only'
    Assert-Equal $r.store.steps 4 'their steps stay in the store'
    $row = $r.sessions | Where-Object { $_.sid -eq 'X1' }
    Assert-Equal $row.excluded $true 'row marked'; Assert-Near $row.valueUsd 12 'the row keeps its value'
    Assert-Equal ($r.sessions | Where-Object { $_.sid -eq 'S1' }).excluded $false 'other rows not marked'
}
Test-Case 'excluded: their steps do not open a 5-hour window' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'X1') @((New-CliStep 'X1' ($now - 1000)))
    Set-ExcludedSessions $e @('X1')
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour.active $false 'no window'
}
Test-Case 'excluded: the list is read again when it changes; a missing file means none' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'X1') @((New-CliStep 'X1' ($now - 1000)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.IsExcluded('X1') $false 'no path set'
    $e.Cfg.ExcludedSessionsPath = Join-Path $e.Root 'missing.txt'
    Assert-Equal $s.IsExcluded('X1') $false 'missing file'
    Set-ExcludedSessions $e @('OTHER')
    Assert-Equal $s.IsExcluded('X1') $false 'not listed yet'
    Set-ExcludedSessions $e @('OTHER', 'x1')
    Assert-Equal $s.IsExcluded('X1') $true 'listed now (case does not matter)'
    Assert-Equal $s.IsExcluded($null) $false 'null'
}
Test-Case 'names: untitled sessions are named from their first prompt' {
    $e = New-TestEnv
    $now = Get-NowMs
    $prompts = @{ X1 = "# Goal: check the example texts`n`nMore text"; X2 = "`n  ## Context: " + ('long ' * 40); X3 = 'Count the files'; X4 = 'https://example.com is down'; X5 = 'C: is full' }
    foreach ($k in $prompts.Keys) {
        Add-Lines (Get-TranscriptPath $e $k) @((New-UserLine -Sid $k -Ts ($now - 5000) -Content $prompts[$k] -Entry 'sdk-cli'), (New-CliStep $k ($now - 1000)))
    }
    Add-Lines (Get-TranscriptPath $e 'T1') @((New-TitleLine 'T1' 'My title'), (New-UserLine -Sid 'T1' -Ts ($now - 5000) -Content 'Other text'))
    Set-ExcludedSessions $e @('X2', 'NOTRANSCRIPT')
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['X1'].Name 'check the example texts' 'heading and label removed'
    Assert-True ($s.Sessions['X2'].Name -match '^long .*…$' -and $s.Sessions['X2'].Name.Length -le 90) 'long line cut'
    Assert-Equal $s.Sessions['X3'].Name 'Count the files' 'plain first line'
    Assert-Equal $s.Sessions['X4'].Name 'https://example.com is down' 'an address is no label'; Assert-Equal $s.Sessions['X5'].Name 'C: is full' 'nor is a drive'
    Assert-Equal $s.Sessions['T1'].Name 'My title' 'a title wins'
    Add-Lines (Get-TranscriptPath $e 'X3') @((New-TitleLine 'X3' 'Late title')); [void]$s.Scan($null)
    Assert-Equal $s.Sessions['X3'].Name 'Late title' 'also one that comes later'
    Assert-Equal $s.Sessions['X1'].Title $null 'not stored as the title'
    # The setting can change between two starts: the name follows it.
    $e.Cfg.FeedShowText = $false
    $s2 = New-LoadedStore $e; [void]$s2.Scan($null)
    Assert-Equal $s2.Sessions['X1'].Name $null 'setting off after it was named'
}
Test-Case 'names: a summary of an older chat is no name' {
    $e = New-TestEnv
    $sum = (New-UserLine -Sid 'C1' -Uuid c1a -Ts $T0 -Content 'This session continues another one') -replace '^\{', '{"isCompactSummary":true,'
    Add-Lines (Get-TranscriptPath $e 'C1') @($sum, (New-UserLine -Sid 'C1' -Uuid c1b -Ts ($T0 + 1000) -Content 'Count the files'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['C1'].Name 'Count the files' 'the first real prompt'
}
Test-Case 'names: the time budget of a scan is kept, and the next scan goes on' {
    $e = New-TestEnv
    foreach ($id in 'B1', 'B2', 'B3') { Add-Lines (Get-TranscriptPath $e $id) @((New-UserLine -Sid $id -Uuid "u$id" -Ts $T0 -Content 'Count the files')) }
    $s = New-LoadedStore $e
    $keep = [CcDash.Store]::NameBudgetMs
    [CcDash.Store]::NameBudgetMs = 0
    try {
        foreach ($n in 1..3) {
            [void]$s.Scan($null)
            Assert-Equal @($s.Sessions.Values | Where-Object Name).Count $n "after scan $n"
        }
    }
    finally { [CcDash.Store]::NameBudgetMs = $keep }
}
Test-Case 'excluded: a secret is masked in the name, and a late prompt is still found' {
    $e = New-TestEnv
    $now = Get-NowMs
    $key = 'sk-ant-api03-' + ('a1B2' * 12)
    Add-Lines (Get-TranscriptPath $e 'X1') @((New-UserLine -Sid 'X1' -Ts ($now - 5000) -Content "Use $key for the call"))
    Add-Lines (Get-TranscriptPath $e 'X2') @((New-UserLine -Sid 'X2' -Ts ($now - 5000) -Content 'only a note' -Meta))
    Set-ExcludedSessions $e @('X1', 'X2')
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-True ($s.Sessions['X1'].Name -like 'Use *' -and $s.Sessions['X1'].Name -notlike '*a1B2*') 'key masked'
    Assert-Equal $s.Sessions['X2'].Name $null 'no prompt yet'
    Add-Lines (Get-TranscriptPath $e 'X2') @((New-UserLine -Sid 'X2' -Ts ($now - 4000) -Content 'Count the files'))
    [void]$s.Scan($null)
    Assert-Equal $s.Sessions['X2'].Name 'Count the files' 'found when it came'
}
Test-Case 'excluded: an excluded and a normal session never share a card' {
    $e = New-TestEnv
    $now = Get-NowMs
    # F1 is a normal fork of the excluded X1; X2 is an excluded fork of the normal session S1.
    $first = { param($Sid) New-UserLine -Sid $Sid -Ts ($now - $MS_HOUR) -Content 'hi' }
    Add-Lines (Get-TranscriptPath $e 'X1') @((& $first 'X1'), (New-CliStep 'X1' ($now - $MS_HOUR)))
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $first 'S1'), (New-CliStep 'S1' ($now - $MS_HOUR)))
    Add-Lines (Get-TranscriptPath $e 'F1') @((& $first 'X1'), (New-UserLine -Sid 'F1' -Ts ($now - 5000)), (New-CliStep 'F1' ($now - 4000)))
    Add-Lines (Get-TranscriptPath $e 'X2') @((& $first 'S1'), (New-UserLine -Sid 'X2' -Ts ($now - 5000)), (New-CliStep 'X2' ($now - 4000)))
    $s = New-LoadedStore $e; [void]$s.Scan($null); [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('F1').Item1 'X1' 'F1 is linked'; Assert-Equal $s.ParentOf('X2').Item1 'S1' 'X2 is linked'
    Set-ExcludedSessions $e @('X1', 'X2')
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-SetEqual @($r.sessions | ForEach-Object sid) @('S1', 'F1', 'X1', 'X2') 'four cards'
    foreach ($x in $r.sessions) { Assert-Near $x.valueUsd 4 "own value only: $($x.sid)" }
    Assert-Equal $r.excludedSummary.count 2 'both counted'; Assert-Near $r.excludedSummary.valueUsd 8 'and only their value'
}
Test-Case 'excluded: feedShowText off keeps the prompt out of the name' {
    $e = New-TestEnv -FeedShowText $false
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'X1') @((New-UserLine -Sid 'X1' -Ts ($now - 5000) -Content '# Goal: private words'), (New-CliStep 'X1' ($now - 1000)))
    Set-ExcludedSessions $e @('X1')
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['X1'].Name $null 'no prompt text'
}
Test-Case 'excluded: they do not use up the places of other ended sessions' {
    $e = New-TestEnv
    $now = Get-NowMs
    $max = [CcDash.Analytics]::RecentEndedMax
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - $MS_DAY) 'p1'))
    $ids = 1..($max + 3) | ForEach-Object { "X$_" }
    foreach ($id in $ids) { Add-Lines (Get-TranscriptPath $e $id) @((New-CliStep $id ($now - 1000))) }
    Set-ExcludedSessions $e $ids
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-Equal @($r.sessions | Where-Object { $_.sid -eq 'S1' }).Count 1 'the older normal session is still listed'
    Assert-Equal @($r.sessions | Where-Object { $_.excluded }).Count $max 'their cards have their own limit'
    Assert-Equal $r.excludedSummary.count ($max + 3) 'the summary counts all of them'
    Assert-Near $r.excludedSummary.valueUsd (4 * ($max + 3)) 'and their value'
}
Test-Case 'excluded: off by default, and the label comes from the config' {
    $c = [CcDash.Config]::FromJson('{}')
    Assert-Equal $c.ExcludedSessionsPath '' 'no path'; Assert-Equal $c.ExcludedSessionsLabel 'Excluded' 'default label'
    $c = [CcDash.Config]::FromJson('{"excludedSessionsPath": "C:\\x\\ids.txt", "excludedSessionsLabel": " Batch jobs "}')
    Assert-Equal $c.ExcludedSessionsPath 'C:\x\ids.txt' 'path'; Assert-Equal $c.ExcludedSessionsLabel 'Batch jobs' 'label'
    $shared = Get-Content -Raw (Join-Path $RepoRoot 'config.json') | ConvertFrom-Json
    Assert-Equal $shared.excludedSessionsPath '' 'the shared config sets no path'
}
Test-Case 'plan memory: the last good budget survives a low reading and a restart' {
    $e = New-TestEnv -FiveHourBudget 999
    $now = Get-NowMs
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk ($now - 3 * $MS_HOUR) 'p1'), (& $mk ($now - $MS_HOUR) 'p2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 20; resetsAt = $now + $MS_HOUR } $null
    $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Near $f.budgetUsd 20 'implied budget'
    Assert-True (Test-Path (Join-Path $e.DataDir 'plan-memory.json')) 'memory file written'
    # A later reading under 5 % gives no budget of its own: the remembered one is used, not the config budget.
    Write-PlanLimits $e ($now - 10 * $MS_MIN) @{ usedPct = 2; resetsAt = $now + $MS_HOUR } $null
    $f2 = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Equal $f2.source 'plan' 'low reading is still current'
    Assert-Equal $f2.budgetSource 'plan' 'budget from the plan, not config'; Assert-Near $f2.budgetUsd 20 'remembered budget after a low reading'
    # No reading at all (new computer state, file removed): the memory alone still gives the estimate.
    Remove-Item (Join-Path $e.DataDir 'ratelimits.json')
    $f3 = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Equal $f3.source 'estimate' 'no reading'; Assert-Equal $f3.budgetSource 'plan' 'remembered'
    Assert-Near $f3.budgetUsd 20 'remembered budget without a reading'; Assert-Near $f3.pct 40 'both steps in the estimated window ($8) / remembered budget ($20)'
}
# ---------------------------------------------------------------- forks and continued chats

Test-Case 'links: a fork with copied history points to its main session' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'P1') @(
        (New-UserLine -Sid P1 -Uuid pu1 -Ts $t), (New-StdStepLine -Sid P1 -Ts ($t + 1000) -MsgId pm1),
        (New-UserLine -Sid P1 -Uuid pu2 -Ts ($t + 2000)), (New-StdStepLine -Sid P1 -Ts ($t + 3000) -MsgId pm2))
    # The fork starts with a copy of the main session's lines, which keep the main session's id.
    Add-Lines (Get-TranscriptPath $e 'F1') @(
        (New-UserLine -Sid P1 -Uuid pu1 -Ts $t), (New-StdStepLine -Sid P1 -Ts ($t + 1000) -MsgId pm1),
        (New-TitleLine 'F1' 'Alpha (fork)'),
        (New-UserLine -Sid F1 -Uuid fu1 -Ts ($t + 9000)), (New-StdStepLine -Sid F1 -Ts ($t + 10000) -MsgId fm1))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['F1'].ForkOf 'P1' 'fork of P1'
    Assert-Equal $s.Sessions['P1'].ForkOf $null 'main session has no parent'
    Assert-Equal $s.Steps.Count 3 'copied steps counted once'
    Assert-Equal $s.ParentOf('F1').Item1 'P1' 'parent'; Assert-Equal $s.ParentOf('F1').Item2 'fork' 'kind'
    Assert-Equal $s.RootOf('F1') 'P1' 'root'
    Assert-Equal (New-LoadedStore $e).Sessions['F1'].ForkOf 'P1' 'kept after a restart'
    # A store from before links existed: the transcripts were read already, the next scan still links them.
    $sp = Join-Path $e.DataDir 'sessions.json'
    $raw = Get-Content -Raw $sp | ConvertFrom-Json -AsHashtable
    foreach ($v in $raw.Values) { $v.Remove('forkOf'); $v.Remove('contOf'); $v.Remove('linkV'); $v.Remove('born') }
    [IO.File]::WriteAllText($sp, ($raw | ConvertTo-Json -Depth 5 -Compress), $Utf8)
    $s2 = New-LoadedStore $e
    Assert-Equal $s2.Sessions['F1'].ForkOf $null 'old store has no link'
    [void]$s2.Scan($null)
    Assert-Equal $s2.Sessions['F1'].ForkOf 'P1' 'linked without new lines'
}

Test-Case 'links: an old transcript that is open for writing is still searched' {
    $e = New-TestEnv
    $t = $T0
    $old = Get-TranscriptPath $e 'O5'
    Add-Lines $old @((New-UserLine -Sid O5 -Uuid o5u -Ts $t), (New-StdStepLine -Sid O5 -Ts ($t + 1000) -MsgId o5m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    # Claude Code may hold the old file open for writing while the new transcript appears.
    $writer = [IO.File]::Open($old, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
    try {
        Add-Lines (Get-TranscriptPath $e 'N5') @((New-UserLine -Sid N5 -Uuid o5u -Ts $t), (New-UserLine -Sid N5 -Uuid n5u -Ts (Get-NowMs)))
        [void]$s.Scan($null)
        Assert-Equal $s.Sessions['N5'].ContOf 'O5' 'linked while the old file is open'
    }
    finally { $writer.Dispose() }
}

Test-Case 'links: a chat that went on twice points to the transcript that continued it, not past it' {
    $e = New-TestEnv
    $t = $T0
    # O7 -> N7 (repeats O7's end, then goes on) -> M7 (repeats N7's end, a message written fresh in N7).
    Add-Lines (Get-TranscriptPath $e 'O7') @((New-UserLine -Sid O7 -Uuid o7u -Ts $t), (New-StdStepLine -Sid O7 -Ts ($t + 1000) -MsgId o7m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $n = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'N7') @((New-UserLine -Sid N7 -Uuid o7u -Ts $t), (New-UserLine -Sid N7 -Uuid n7u -Ts $n), (New-StdStepLine -Sid N7 -Ts ($n + 1000) -MsgId n7m))
    [void]$s.Scan($null)
    # M7 appears later: its file is newer than the repeated message by more than a minute.
    Add-Lines (Get-TranscriptPath $e 'M7') @((New-UserLine -Sid M7 -Uuid n7u -Ts $n), (New-UserLine -Sid M7 -Uuid m7u -Ts ($n + 3 * $MS_MIN)))
    (Get-Item (Get-TranscriptPath $e 'M7')).CreationTimeUtc = [DateTimeOffset]::FromUnixTimeMilliseconds($n + 2 * $MS_MIN).UtcDateTime
    [void]$s.Scan($null)
    Assert-Equal $s.Sessions['N7'].ContOf 'O7' 'N7 continues O7'
    Assert-Equal $s.Sessions['M7'].ContOf 'N7' 'M7 continues N7'
}

Test-Case 'links: a check cut short by the time budget is finished on the next scan' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'O6') @((New-UserLine -Sid O6 -Uuid o6u -Ts $t), (New-StdStepLine -Sid O6 -Ts ($t + 1000) -MsgId o6m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N6') @((New-UserLine -Sid N6 -Uuid o6u -Ts $t), (New-UserLine -Sid N6 -Uuid n6u -Ts (Get-NowMs)))
    Add-Lines (Get-TranscriptPath $e 'M6') @((New-UserLine -Sid M6 -Uuid o6u -Ts $t), (New-UserLine -Sid M6 -Uuid m6u -Ts (Get-NowMs)))
    $keep = [CcDash.Store]::LinkBudgetMs
    [CcDash.Store]::LinkBudgetMs = 0   # every check after the first of a scan is over budget
    try {
        [void]$s.Scan($null)
        $done = @('N6', 'M6' | Where-Object { $s.Sessions[$_].LinkChecked })
        Assert-Equal $done.Count 1 'one session per scan when the budget is used up'
        [void]$s.Scan($null)
        Assert-Equal $s.Sessions['N6'].ContOf 'O6' 'N6 linked'; Assert-Equal $s.Sessions['M6'].ContOf 'O6' 'M6 linked'
    }
    finally { [CcDash.Store]::LinkBudgetMs = $keep }
}

Test-Case 'links: a continued chat (copied messages under its own id) points to the old transcript' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'O1') @(
        (New-UserLine -Sid O1 -Uuid ou1 -Ts $t), (New-StdStepLine -Sid O1 -Ts ($t + 1000) -MsgId om1),
        (New-UserLine -Sid O1 -Uuid ou2 -Ts ($t + 2000)), (New-StdStepLine -Sid O1 -Ts ($t + 3000) -MsgId om2))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    # The new transcript appears later: it repeats the end of the old one under its own id, then goes on.
    Add-Lines (Get-TranscriptPath $e 'N1') @(
        (New-UserLine -Sid N1 -Uuid ou2 -Ts ($t + 2000)), (New-StdStepLine -Sid N1 -Ts ($t + 3000) -MsgId om2),
        (New-UserLine -Sid N1 -Uuid nu1 -Ts (Get-NowMs)), (New-StdStepLine -Sid N1 -Ts (Get-NowMs) -MsgId nm1))
    [void]$s.Scan($null)
    Assert-Equal $s.Sessions['N1'].ContOf 'O1' 'continues O1'
    Assert-Equal $s.ParentOf('N1').Item2 'continuation' 'kind'
    Assert-Equal $s.RootOf('N1') 'O1' 'root'
    Assert-Equal $s.Sessions['O1'].ContOf $null 'old one continues nothing'
    Assert-True $s.Sessions['O1'].LinkChecked 'old one checked'
    Assert-Equal (New-LoadedStore $e).Sessions['N1'].ContOf 'O1' 'kept after a restart'
    # Two later transcripts that repeat the same messages: each points to an older one, never at each other.
    Add-Lines (Get-TranscriptPath $e 'R1') @((New-UserLine -Sid R1 -Uuid ou2 -Ts ($t + 2000)), (New-UserLine -Sid R1 -Uuid ru1 -Ts (Get-NowMs)))
    Start-Sleep -Milliseconds 50
    Add-Lines (Get-TranscriptPath $e 'R2') @((New-UserLine -Sid R2 -Uuid ou2 -Ts ($t + 2000)), (New-UserLine -Sid R2 -Uuid ru2 -Ts (Get-NowMs)))
    [void]$s.Scan($null)
    # Both point to O1, where the message was written, not to a transcript that holds a copy of it.
    Assert-Equal $s.Sessions['R1'].ContOf 'O1' 'R1 from the original'
    Assert-Equal $s.Sessions['R2'].ContOf 'O1' 'R2 from the original, not its sibling'
    Assert-True ($s.RootOf('R2') -eq 'O1') 'one chain, no loop'
    # A new chat that copies nothing is not linked.
    Add-Lines (Get-TranscriptPath $e 'Q1') @((New-UserLine -Sid Q1 -Uuid qu1 -Ts (Get-NowMs)), (New-StdStepLine -Sid Q1 -Ts (Get-NowMs) -MsgId qm1))
    [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('Q1').Item1 $null 'no parent'; Assert-True $s.Sessions['Q1'].LinkChecked 'checked once'
}

Test-Case 'links: copied history is a fork when the source went on, a continuation when it stopped' {
    $e = New-TestEnv
    $now = Get-NowMs
    $old = $now - 2 * $MS_HOUR
    # S5 is still used after K5 was created (side by side): K5 is a fork, even without "(fork)" in its title.
    Add-Lines (Get-TranscriptPath $e 'S5') @((New-UserLine -Sid S5 -Uuid s5u -Ts $old), (New-StdStepLine -Sid S5 -Ts ($now + 30 * $MS_MIN) -MsgId s5m))
    Add-Lines (Get-TranscriptPath $e 'K5') @((New-UserLine -Sid S5 -Uuid s5u -Ts $old), (New-UserLine -Sid K5 -Uuid k5u -Ts $now))
    # T5 stopped before M5 was created (moved to another folder): M5 continues it.
    Add-Lines (Get-TranscriptPath $e 'T5') @((New-UserLine -Sid T5 -Uuid t5u -Ts $old), (New-StdStepLine -Sid T5 -Ts ($old + 1000) -MsgId t5m))
    Add-Lines (Get-TranscriptPath $e 'M5') @((New-UserLine -Sid T5 -Uuid t5u -Ts $old), (New-UserLine -Sid M5 -Uuid m5u -Ts $now))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('K5').Item2 'fork' 'side by side = fork'
    Assert-Equal $s.ParentOf('M5').Item1 'T5' 'M5 from T5'; Assert-Equal $s.ParentOf('M5').Item2 'continuation' 'stopped = continuation'
}

Test-Case 'links: a fork of a fork points to its direct source; nested types and bad lines are skipped' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 3 * $MS_HOUR
    # A has a long history; B (fork of A) adds a little; C (fork of B) copies all of B, with A's lines first.
    $aLines = for ($i = 0; $i -lt 6; $i++) { New-UserLine -Sid A6 -Uuid "a6u$i" -Ts ($t + $i * 1000) }
    Add-Lines (Get-TranscriptPath $e 'A6') @($aLines)
    Add-Lines (Get-TranscriptPath $e 'B6') @(@($aLines) + @((New-UserLine -Sid B6 -Uuid b6u -Ts ($t + 10000))))
    # A progress line whose nested message has "type":"user": not C's own first message.
    $nested = ConvertTo-JsonLine ([ordered]@{ type = 'progress'; sessionId = 'C6'; uuid = 'c6nested'; timestamp = (Get-Iso ($t + 11000)); data = @{ message = @{ type = 'user'; content = 'x' } } })
    Add-Lines (Get-TranscriptPath $e 'C6') @(@($aLines) + @((New-UserLine -Sid B6 -Uuid b6u -Ts ($t + 10000)), $nested, '{"type":"user","uuid":"broken', (New-UserLine -Sid C6 -Uuid c6u -Ts $now)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['C6'].ForkOf 'B6' 'direct source, not the grandparent'
    Assert-Equal $s.Sessions['B6'].ForkOf 'A6' 'B from A'
    Assert-Equal $s.RootOf('C6') 'A6' 'root'
    # A copied or restored fork gets a new creation time; its first own message keeps Born early.
    $cp = Get-TranscriptPath $e 'C6'
    (Get-Item $cp).CreationTimeUtc = [DateTime]::UtcNow.AddDays(1)
    $raw = Get-Content -Raw (Join-Path $e.DataDir 'sessions.json') | ConvertFrom-Json -AsHashtable
    foreach ($v in $raw.Values) { $v.Remove('linkV'); $v.Remove('born') }
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'sessions.json'), ($raw | ConvertTo-Json -Depth 5 -Compress), $Utf8)
    $s2 = New-LoadedStore $e; [void]$s2.Scan($null)
    Assert-True ($s2.Sessions['C6'].Born -le $now) "Born from the first own message: $($s2.Sessions['C6'].Born)"
}

Test-Case 'links: a transcript with no message of its own is not read again until it grows' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'A7') @((New-UserLine -Sid A7 -Uuid a7u -Ts $t), (New-StdStepLine -Sid A7 -Ts ($t + 1000) -MsgId a7m))
    # D7 has only a step of its own (no user line yet) after A7's copied line.
    Add-Lines (Get-TranscriptPath $e 'D7') @((New-UserLine -Sid A7 -Uuid a7u -Ts $t), (New-TitleLine 'D7' 'Delta'))
    Add-Lines (Get-TranscriptPath $e 'D7') @((ConvertTo-JsonLine ([ordered]@{ type = 'system'; sessionId = 'D7'; uuid = 'd7s'; timestamp = (Get-Iso ($t + 5000)); subtype = 'compact_boundary' })))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-True (-not $s.Sessions['D7'].LinkChecked) 'not checked without an own message'
    [void]$s.Scan($null)
    Assert-True (-not $s.Sessions['D7'].LinkChecked) 'still waiting'
    Add-Lines (Get-TranscriptPath $e 'D7') @((New-UserLine -Sid D7 -Uuid d7u -Ts (Get-NowMs)))
    [void]$s.Scan($null)
    Assert-True $s.Sessions['D7'].LinkChecked 'checked after it grew'; Assert-Equal $s.Sessions['D7'].ForkOf 'A7' 'linked'
}

Test-Case 'live: an older transcript folds into one continuation only' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 3 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'O8') @((New-UserLine -Sid O8 -Uuid o8u -Ts $t), (New-StdStepLine -Sid O8 -Ts ($t + 1000) -MsgId o8m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N8') @((New-UserLine -Sid O8 -Uuid o8u -Ts $t), (New-UserLine -Sid N8 -Uuid n8u -Ts ($now - 60000)), (New-StdStepLine -Sid N8 -Ts ($now - 50000) -MsgId n8m))
    Start-Sleep -Milliseconds 50
    Add-Lines (Get-TranscriptPath $e 'M8') @((New-UserLine -Sid O8 -Uuid o8u -Ts $t), (New-UserLine -Sid M8 -Uuid m8u -Ts ($now - 40000)), (New-StdStepLine -Sid M8 -Ts ($now - 30000) -MsgId m8m))
    [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('N8').Item2 'continuation' 'N8 continues O8'; Assert-Equal $s.ParentOf('M8').Item2 'continuation' 'M8 continues O8'
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    $total = ($r.sessions | Measure-Object valueUsd -Sum).Sum
    Assert-Near $total 5.58 'O8 counted once across the cards' 1e-6
    Assert-True (@($r.sessions | Where-Object sid -eq 'O8').Count -eq 0) 'O8 folded'
    Assert-Equal ($r.sessions | Where-Object sid -eq 'M8').parts 2 'newest one takes it'
    # The split adds up to the amount on the card, with the older parts, and a second answer has the same one.
    foreach ($live in $r, (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live()))) {
        $mix = ($live.sessions | Where-Object sid -eq 'M8').valueMix
        Assert-Equal ($mix | ConvertTo-Json -Compress) '{"cacheRead":0.4,"cacheWrite":1.24,"input":0.08,"output":2}' 'two steps, by category'
    }
    Assert-Equal ($r.sessions | Where-Object sid -eq 'N8').parts 1 'the other does not'
    # Projects() counts the chain once.
    $p = ConvertTo-Plain ([CcDash.Analytics]::new($s).Projects($t - $MS_HOUR, $now + $MS_HOUR))
    Assert-Equal $p.projects[0].sessions 1 'one chain in the project'
}

# The session panel must count what the card counts.
function Assert-PanelIsCard($An, $Row, [string[]]$Pins = @(), [switch]$WithExcluded) {
    $d = ConvertTo-Plain $An.Session($Row.sid, $Pins, $WithExcluded.IsPresent)
    Assert-Near $d.valueUsd $Row.valueUsd "panel of $($Row.sid): value" 1e-4
    Assert-Equal "$($d.steps) $($d.raw) $($d.parts) $($d.forks) $($d.outPerMin)" "$($Row.steps) $($Row.raw) $($Row.parts) $($Row.forks) $($Row.outPerMin)" "panel of $($Row.sid): steps, tokens, transcripts, forks, rate"
    Assert-Equal ($d.helpers | ConvertTo-Json -Depth 5 -Compress) ($Row.helpers | ConvertTo-Json -Depth 5 -Compress) "panel of $($Row.sid): helpers"
    Assert-Near ($d.main.valueUsd + $d.sub.valueUsd) $d.valueUsd "panel of $($Row.sid): the parts" 1e-3
}

Test-Case 'report: a chat that went on in another folder has the total of its panel' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 3 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'O9' 'C--work-old') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t -Cwd 'C:\work\old'), (New-StdStepLine -Sid O9 -Ts ($t + 1000) -MsgId o9m -Cwd 'C:\work\old'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N9') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t), (New-UserLine -Sid N9 -Uuid n9u -Ts ($now - 60000)), (New-StdStepLine -Sid N9 -Ts ($now - 50000) -MsgId n9m))
    [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $d = ConvertTo-Plain $an.Session('N9')
    Assert-Equal $d.parts 2 'fixture: the older transcript is in the panel'
    # As the page asks: with the folders of all that the panel counts.
    [string[]]$folders = @($d.projectKey) + @($d.keys | ForEach-Object projectKey) | Select-Object -Unique
    Assert-SetEqual $folders @('c:\work\alpha', 'c:\work\old') 'both folders'
    $total = { param($Keys) (ConvertTo-Plain $an.Report($d.firstStep, $d.lastStep + 1, 0, [Collections.Generic.HashSet[string]]::new([string[]]$Keys), 'all')).periods[0].valueUsd }
    Assert-Near (& $total $folders) $d.valueUsd 'the same total' 1e-6
    Assert-Near (& $total $d.projectKey) ($d.valueUsd / 2) 'its own folder has only a part' 1e-6
}

Test-Case 'live: ended forks fold into the main session card, whatever their age' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 5 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'MB') @((New-TitleLine 'MB' 'Main'), (New-UserLine -Sid MB -Uuid mbu -Ts $t), (New-StdStepLine -Sid MB -Ts ($now - 60000) -MsgId mbm))
    # G1: fork of MB, ended today. G2: fork of G1, ended days ago. G3: fork of MB, running.
    Add-Lines (Get-TranscriptPath $e 'G1') @((New-UserLine -Sid MB -Uuid mbu -Ts $t), (New-TitleLine 'G1' 'Main (fork)'), (New-UserLine -Sid G1 -Uuid g1u -Ts ($t + 1000)), (New-StdStepLine -Sid G1 -Ts ($now - $MS_HOUR) -MsgId g1m))
    Add-Lines (Get-TranscriptPath $e 'G2') @((New-UserLine -Sid G1 -Uuid g1u -Ts ($t + 1000)), (New-TitleLine 'G2' 'Main (fork) (fork)'), (New-UserLine -Sid G2 -Uuid g2u -Ts ($t + 2000)), (New-StdStepLine -Sid G2 -Ts ($now - 3 * $MS_DAY) -MsgId g2m))
    Add-Lines (Get-TranscriptPath $e 'G3') @((New-UserLine -Sid MB -Uuid mbu -Ts $t), (New-TitleLine 'G3' 'Main (fork)'), (New-UserLine -Sid G3 -Uuid g3u -Ts $now), (New-StdStepLine -Sid G3 -Ts $now -MsgId g3m))
    Write-LiveSession $e "$PID.json" $PID 'MB' 'idle'
    Write-LiveSession $e "$PID-f.json" $PID 'G3' 'idle'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $rows = @((ConvertTo-Plain $an.Live()).sessions)
    Assert-SetEqual @($rows | ForEach-Object sid) @('MB', 'G3') 'the ended forks have no card'
    $mb = $rows | Where-Object sid -eq 'MB'
    Assert-Equal $mb.forks 2 'both ended forks'; Assert-Equal $mb.steps 3 'steps'; Assert-Near $mb.valueUsd 5.58 'value' 1e-6
    Assert-Equal ($mb.valueMix | ConvertTo-Json -Compress) '{"cacheRead":0.6,"cacheWrite":1.86,"input":0.12,"output":3}' 'the split has the folded forks too'
    Assert-Equal ($rows | Where-Object sid -eq 'G3').forks 0 'the running fork has its own card'
    foreach ($x in $rows) { Assert-PanelIsCard $an $x }
    Assert-Equal "$((ConvertTo-Plain $an.Session('MB')).forks) $((ConvertTo-Plain $an.Session('G2')).steps)" '2 1' 'what the panel includes; a folded fork by itself'
    foreach ($x in $rows) { Assert-Equal $x.root 'MB' 'the chat and its forks share a root' }
    Assert-Equal (ConvertTo-Plain $an.Session('G2')).root 'MB' 'root in the details'
    Assert-SetEqual @((ConvertTo-Plain $an.Feed(80)).items | ForEach-Object root | Select-Object -Unique) @('MB') 'root in the feed'
    # A pinned fork keeps its card.
    $pinned = @((ConvertTo-Plain $an.Live([string[]]@('G1'))).sessions)
    foreach ($x in $pinned) { Assert-PanelIsCard $an $x @('G1') }
    Assert-SetEqual @($pinned | ForEach-Object sid) @('MB', 'G3', 'G1') 'pinned fork shown'
    Assert-Near ($pinned | Measure-Object valueUsd -Sum).Sum 7.44 'nothing counted twice' 1e-6
}

Test-Case 'live: an ended fork keeps its card while its main session has none' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 10 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'MC') @((New-TitleLine 'MC' 'Main'), (New-UserLine -Sid MC -Uuid mcu -Ts $t), (New-StdStepLine -Sid MC -Ts ($t + 1000) -MsgId mcm))
    Add-Lines (Get-TranscriptPath $e 'H1') @((New-UserLine -Sid MC -Uuid mcu -Ts $t), (New-TitleLine 'H1' 'Main (fork)'), (New-UserLine -Sid H1 -Uuid h1u -Ts ($now - $MS_HOUR)), (New-StdStepLine -Sid H1 -Ts ($now - $MS_HOUR) -MsgId h1m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).sessions)
    Assert-Equal $rows.Count 1 'one card'; Assert-Equal $rows[0].sid 'H1' 'the fork'
}

Test-Case 'live: a main session with a recently used fork stays within the row limit' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 20 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'MD') @((New-TitleLine 'MD' 'Main'), (New-UserLine -Sid MD -Uuid mdu -Ts $t), (New-StdStepLine -Sid MD -Ts ($t + 1000) -MsgId mdm))
    Add-Lines (Get-TranscriptPath $e 'D1') @((New-UserLine -Sid MD -Uuid mdu -Ts $t), (New-TitleLine 'D1' 'Main (fork)'), (New-UserLine -Sid D1 -Uuid d1u -Ts ($t + 500)), (New-StdStepLine -Sid D1 -Ts ($now - 1000) -MsgId d1m))
    $max = [CcDash.Analytics]::RecentEndedMax
    for ($i = 0; $i -lt $max + 2; $i++) { Add-Lines (Get-TranscriptPath $e "D9-$i") @((New-StdStepLine -Sid "D9-$i" -Ts ($now - ($i + 1) * $MS_MIN) -MsgId "d9m$i")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).sessions)
    Assert-Equal $rows.Count $max 'the row limit'
    Assert-Equal $rows[0].sid 'MD' 'the main session counts as used when its fork was'; Assert-Equal $rows[0].forks 1 'with its fork'
    Assert-True ($rows[0].projectKey.Length -gt 0) 'cards have a project key'
}

Test-Case 'live: edited files name their project key and the chats that edited them' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'TF') @((New-StdStepLine -Sid TF -Ts $now -MsgId tfm),
        (New-EditResultLine -Sid TF -Uuid tfe -Ts $now -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('+b'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $f = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).touched)
    Assert-Equal $f.Count 1 'one file'; Assert-SetEqual @($f[0].roots) @('TF') 'chats'; Assert-Equal $f[0].projectKey 'c:\work\alpha' 'project key'
    Assert-Equal $f[0].folder 'c:\work\alpha' 'folder of the file'
}

Test-Case 'live: ended sessions are listed for 7 days' {
    $e = New-TestEnv
    $now = Get-NowMs
    $limit = [CcDash.Analytics]::RecentEndedMs
    Add-Lines (Get-TranscriptPath $e 'IN7') @((New-StdStepLine -Sid IN7 -Ts ($now - $limit + $MS_HOUR) -MsgId in7m))
    Add-Lines (Get-TranscriptPath $e 'OUT7') @((New-StdStepLine -Sid OUT7 -Ts ($now - $limit - $MS_HOUR) -MsgId out7m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).sessions)
    Assert-Equal $limit (7 * $MS_DAY) '7 days'
    Assert-SetEqual @($rows | ForEach-Object sid) @('IN7') 'an hour inside is listed, an hour outside is not'
}

Test-Case 'live: an ended session without a step has no card, unless it is pinned or still runs' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($id in 'EMPTY', 'PINNED', 'RUNS', 'MAIN') { Add-Lines (Get-TranscriptPath $e $id) @((New-UserLine -Sid $id -Uuid "u$id" -Ts ($now - 5000))) }
    Add-Lines (Get-TranscriptPath $e 'USED') @((New-StdStepLine -Sid USED -Ts ($now - 5000) -MsgId usedm))
    Add-Lines (Get-TranscriptPath $e 'HELPER') @((New-StdStepLine -Sid HELPER -Ts ($now - 5000) -MsgId helperm))
    Write-LiveSession $e "$PID.json" $PID 'RUNS' 'idle'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void]$s.SetHelperOf('HELPER', 'MAIN')
    $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@('PINNED')))).sessions)
    Assert-SetEqual @($rows | ForEach-Object sid) @('PINNED', 'RUNS', 'USED', 'MAIN') 'the empty one is left out'
}

Test-Case 'gauges: the page lists a recorded reset for 24 hours' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $fn = [regex]::Match($js, '(?m)^  function recentResets\(.*$').Value
    Assert-True ($fn.Length -gt 0) 'the function was found'
    $script = Join-Path (New-TempDir) 'resets.js'
    [IO.File]::WriteAllText($script, "$fn`nvar H = 3600000; console.log(JSON.stringify([recentResets([1 * H, 25 * H, 47 * H], 48 * H), recentResets(null, 0)]));")
    Assert-Equal "$(node $script)" '[[90000000,169200000],[]]' 'the one from 47 hours ago is left out'
}

Test-Case 'live: pinned sessions stay listed past 7 days and the row limit' {
    $e = New-TestEnv
    $now = Get-NowMs
    $old = $now - 10 * $MS_DAY
    $max = [CcDash.Analytics]::RecentEndedMax
    Add-Lines (Get-TranscriptPath $e 'OLD9') @((New-UserLine -Sid OLD9 -Uuid old9u -Ts $old), (New-StdStepLine -Sid OLD9 -Ts ($old + 1000) -MsgId old9m))
    # Two more recent sessions than the list shows.
    for ($i = 0; $i -lt $max + 2; $i++) { Add-Lines (Get-TranscriptPath $e "E9-$i") @((New-StdStepLine -Sid "E9-$i" -Ts ($now - ($i + 1) * $MS_MIN) -MsgId "e9m$i")) }
    Add-Lines (Get-TranscriptPath $e 'L9') @((New-StdStepLine -Sid L9 -Ts ($now - 1000) -MsgId l9m))
    Write-LiveSession $e "$PID.json" $PID 'L9' 'idle'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $plain = @((ConvertTo-Plain $an.Live()).sessions)
    Assert-Equal $plain.Count ($max + 1) 'no pins: one live and the row limit of ended ones'
    Assert-Equal @($plain | Where-Object { $_.pins.Count -gt 0 }).Count 0 'no pins: nothing marked'
    $lastE = "E9-$($max + 1)"
    $rows = @((ConvertTo-Plain $an.Live([string[]]@('OLD9', $lastE, 'L9', 'OLD9', 'no-such-session', ''))).sessions)
    Assert-Equal $rows.Count ($max + 3) 'pinned rows come on top of the row limit'
    Assert-SetEqual @($rows | Where-Object { $_.pins.Count -gt 0 } | ForEach-Object sid) @('OLD9', $lastE, 'L9') 'pinned rows'
    $o = @($rows | Where-Object sid -eq 'OLD9')
    Assert-Equal $o.Count 1 'listed once'; Assert-Equal $o[0].live $false 'still shown as ended'; Assert-Equal $o[0].group 'ended' 'group'
    Assert-Equal $o[0].steps 1 'values filled in'
    Assert-True (@($rows | Where-Object sid -eq 'L9')[0].live) 'a live session can be pinned too'
}

Test-Case 'live: a pin follows the chat into the transcript that continues it' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 20 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'OA') @((New-UserLine -Sid OA -Uuid oau -Ts $t), (New-StdStepLine -Sid OA -Ts ($t + 1000) -MsgId oam))
    Add-Lines (Get-TranscriptPath $e 'NA') @((New-UserLine -Sid OA -Uuid oau -Ts $t), (New-UserLine -Sid NA -Uuid nau -Ts ($now - 10 * $MS_DAY)), (New-StdStepLine -Sid NA -Ts ($now - 10 * $MS_DAY + 1000) -MsgId nam))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $rows = @((ConvertTo-Plain $an.Live([string[]]@('OA'))).sessions)
    Assert-Equal $rows.Count 1 'one card'; Assert-Equal $rows[0].sid 'NA' 'the newer transcript'
    Assert-SetEqual @($rows[0].pins) @('OA') 'the row names the pin, so the page can remove it'
    Assert-Equal $rows[0].parts 2 'the older one folded in'
    # An older transcript that is running again keeps its own pin.
    Write-LiveSession $e "$PID.json" $PID 'OA' 'idle'
    $rows2 = @((ConvertTo-Plain $an.Live([string[]]@('OA'))).sessions)
    Assert-Equal $rows2.Count 1 'only the live one'; Assert-Equal $rows2[0].sid 'OA' 'pin stays on the running session'
}

Test-Case 'links: a fork without copied history is linked by its "(fork)" title in the same project' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'P2') @((New-TitleLine 'P2' 'Beta work'), (New-StdStepLine -Sid P2 -Ts $t -MsgId p2m))
    Add-Lines (Get-TranscriptPath $e 'F2') @((New-TitleLine 'F2' 'Beta work (fork)'), (New-StdStepLine -Sid F2 -Ts ($t + $MS_HOUR) -MsgId f2m))
    # Same title in another project: not the parent.
    Add-Lines (Get-TranscriptPath $e 'X2' 'C--work-other') @((New-TitleLine 'X2' 'Gamma (fork)'), (New-StdStepLine -Sid X2 -Ts ($t + $MS_HOUR) -MsgId x2m -Cwd 'C:\work\other'))
    Add-Lines (Get-TranscriptPath $e 'G2') @((New-TitleLine 'G2' 'Gamma'), (New-StdStepLine -Sid G2 -Ts $t -MsgId g2m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('F2').Item1 'P2' 'linked by title'; Assert-Equal $s.ParentOf('F2').Item2 'fork' 'kind'
    Assert-Equal $s.ParentOf('X2').Item1 $null 'other project not linked'
}

Test-Case 'live: an ended chat folds into the card that continues it, and forks get a label' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 3 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'O3') @(
        (New-TitleLine 'O3' 'Gamma'),
        (New-UserLine -Sid O3 -Uuid o3u1 -Ts $t), (New-StdStepLine -Sid O3 -Ts ($t + 1000) -MsgId o3m1),
        (New-UserLine -Sid O3 -Uuid o3u2 -Ts ($t + 2000)), (New-StdStepLine -Sid O3 -Ts ($t + 3000) -MsgId o3m2),
        (New-CompactLine -Sid O3 -Uuid o3c -Ts ($t + 1500)), (New-EditResultLine -Sid O3 -Uuid o3e -Ts ($t + 1600) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('+y'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N3') @(
        (New-TitleLine 'N3' 'Gamma'),
        (New-UserLine -Sid N3 -Uuid o3u2 -Ts ($t + 2000)),
        (New-UserLine -Sid N3 -Uuid n3u1 -Ts ($now - 60000)), (New-StdStepLine -Sid N3 -Ts ($now - 50000) -MsgId n3m1))
    Add-Lines (Get-TranscriptPath $e 'F3') @(
        (New-UserLine -Sid N3 -Uuid n3u1 -Ts ($now - 60000)),
        (New-TitleLine 'F3' 'Gamma (fork)'),
        (New-UserLine -Sid F3 -Uuid f3u1 -Ts ($now - 30000)), (New-StdStepLine -Sid F3 -Ts ($now - 20000) -MsgId f3m1))
    [void]$s.Scan($null)
    Write-LiveSession $e "$PID.json" $PID 'N3' 'idle' 'Gamma'
    Write-LiveSession $e "$PID-f.json" $PID 'F3' 'idle' 'Gamma (fork)'
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain $an.Live()
    $sids = @($r.sessions | ForEach-Object sid)
    Assert-True ($sids -notcontains 'O3') "old transcript folded in: $($sids -join ',')"
    $n3 = $r.sessions | Where-Object sid -eq 'N3'
    Assert-Equal $n3.steps 3 'steps of both transcripts'; Assert-Near $n3.valueUsd 5.58 'value of both transcripts' 1e-6
    Assert-Equal $n3.parts 2 'two transcripts'
    $f3 = $r.sessions | Where-Object sid -eq 'F3'
    Assert-True ($null -ne $f3 -and $f3.live) 'fork keeps its own live card'
    Assert-Equal $f3.forkOf.sid 'N3' 'fork label points to the main session'; Assert-Equal $f3.forkOf.name 'Gamma' 'label name'
    Assert-Near $f3.valueUsd 1.86 'fork card has only its own value' 1e-6
    # Details list the links.
    foreach ($x in $r.sessions) { Assert-PanelIsCard $an $x }
    $d = ConvertTo-Plain $an.Session('N3')
    Assert-Equal "$($d.parts) $($d.newest) $((ConvertTo-Plain $an.Session('O3')).newest)" '2 N3 N3' 'the transcript that shows the chat'
    Assert-Equal "$(@($d.contextSeries).Count) $(@($d.compactions).Count) $($d.linesAdded) $($d.filesEdited)" '1 0 0 0' 'context, compactions and edits are of this transcript only'
    $old = ConvertTo-Plain $an.Session('O3')
    Assert-Equal "$(@($old.compactions).Count) $($old.linesAdded) $($old.filesEdited)" '1 1 1' 'the older one has them'
    Assert-Equal @($d.keys).Count 1 'what the page needs to hide the tools of the older transcript'
    Assert-Equal $d.links.parent.sid 'O3' 'details: continues O3'; Assert-Equal $d.links.parent.kind 'continuation' 'details kind'
    Assert-SetEqual @($d.links.children | ForEach-Object sid) @('F3') 'details: fork listed'
}

Test-Case 'report: forks and continued chats roll up under their main session' {
    $e = New-TestEnv
    $t = $T0
    Add-Lines (Get-TranscriptPath $e 'P4') @((New-TitleLine 'P4' 'Main'), (New-UserLine -Sid P4 -Uuid p4u -Ts $t), (New-StdStepLine -Sid P4 -Ts ($t + 1000) -MsgId p4m))
    Add-Lines (Get-TranscriptPath $e 'F4') @((New-UserLine -Sid P4 -Uuid p4u -Ts $t), (New-StdStepLine -Sid F4 -Ts ($t + 5000) -MsgId f4m))
    Add-Lines (Get-TranscriptPath $e 'Z4') @((New-TitleLine 'Z4' 'Other'), (New-StdStepLine -Sid Z4 -Ts ($t + 6000) -MsgId z4m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($t - $MS_HOUR, $t + $MS_HOUR, 0, $null, 'all'))
    Assert-Equal $r.sessionsTotal 2 'fork counts with its main session'
    $main = $r.sessionsAll | Where-Object sid -eq 'P4'
    Assert-Equal $main.steps 2 'steps rolled up'; Assert-Near $main.valueUsd 3.72 'value rolled up' 1e-6; Assert-Equal $main.parts 2 'parts'
    Assert-True (@($r.sessionsAll | Where-Object sid -eq 'F4').Count -eq 0) 'no separate fork row'
    Assert-Equal $r.periods[0].sessions 2 'period sessions'
    Assert-Equal $r.projectsAll[0].sessions 2 'project sessions'
    # The parts of the value: of the chain, of the project and of the model.
    $p = $r.periods[0]
    foreach ($x in @(@($main, (2 / 3)), @($r.projectsAll[0], 1), @($p.models[0], 1))) {
        $m = $x[0].valueMix
        Assert-Near ($m.cacheRead + $m.cacheWrite + $m.input + $m.output) $x[0].valueUsd 'the parts add up' 1e-5
        Assert-Near $m.cacheRead ($p.vCacheRead * $x[1]) 'cache read' 1e-5; Assert-Near $m.cacheWrite ($p.vCacheWrite * $x[1]) 'cache write' 1e-5
        Assert-Near $m.input ($p.vUncachedInput * $x[1]) 'uncached input' 1e-5; Assert-Near $m.output ($p.vOutput * $x[1]) 'output' 1e-5
    }
}

Test-Case 'plan memory: the five-hour budget is the median of recent windows, one sample per window' {
    $e = New-TestEnv
    $now = Get-NowMs
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    # Three older windows, $4 each before their reading: 20 % -> $20, 10 % -> $40, 16 % -> $25.
    $resets = @(($now - 30 * $MS_HOUR), ($now - 20 * $MS_HOUR), ($now - 10 * $MS_HOUR))
    $lines = for ($i = 0; $i -lt 3; $i++) { & $mk ($resets[$i] - 2 * $MS_HOUR) "m$i" }
    Add-Lines (Get-TranscriptPath $e 'S1') @($lines)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $pcts = 20, 10, 16
    for ($i = 0; $i -lt 3; $i++) {
        Write-PlanLimits $e ($resets[$i] - $MS_HOUR) @{ usedPct = $pcts[$i]; resetsAt = $resets[$i] } $null
        $an.LearnFromReading()
    }
    Assert-Near $an.Memory().FiveBudgetUsd 25 'median of 20, 40, 25'
    # A second reading in the same window replaces that window's sample, it does not add one.
    Write-PlanLimits $e ($resets[2] - 30 * $MS_MIN) @{ usedPct = 8; resetsAt = $resets[2] } $null
    $an.LearnFromReading()
    Assert-Near $an.Memory().FiveBudgetUsd 40 'median of 20, 40, 50'
    # A reset time that drifts by under a minute is still the same window.
    Write-PlanLimits $e ($resets[2] - 20 * $MS_MIN) @{ usedPct = 10; resetsAt = $resets[2] + 800 } $null
    $an.LearnFromReading()
    Assert-Equal $an.Memory().FiveSamples.Count 3 'drifted reset replaces, not adds'
    Assert-Near $an.Memory().FiveBudgetUsd 40 'median of 20, 40, 40'
    Write-PlanLimits $e ($resets[2] - 30 * $MS_MIN) @{ usedPct = 8; resetsAt = $resets[2] } $null
    $an.LearnFromReading()
    # One odd window (most use was elsewhere, so a tiny budget) does not take over.
    $r4 = $now + $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk ($now - 2 * $MS_HOUR) 'm4'))
    [void]$s.Scan($null)
    Write-PlanLimits $e ($now - $MS_HOUR) @{ usedPct = 80; resetsAt = $r4 } $null
    $f = (ConvertTo-Plain $an.Live()).windows.fiveHour
    Assert-Near $f.budgetUsd 30 'median of 20, 40, 50, 5 = 30, not the $5 of the odd window'
    # Kept after a restart.
    $an2 = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Near $an2.Memory().FiveBudgetUsd 30 'median after restart'
}
Test-Case 'plan memory: an old memory file without samples still gives its budget' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'), '{"version":3,"fableWeight":2.5,"weekAnchor":0,"fiveBudgetUsd":12.5,"weekBudgetUsd":0}', $Utf8)
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Near $an.Memory().FiveBudgetUsd 12.5 'old value kept'
}
Test-Case 'plan memory: a changed list of excluded sessions drops the budgets learned over their steps' {
    $e = New-TestEnv
    $ex = Join-Path $e.Root 'excluded.txt'; $e.Cfg.ExcludedSessionsPath = $ex
    $now = Get-NowMs
    $mk = { param($Sid, $Ts, $Id) New-AssistantLine -Sid $Sid -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    # Three windows with $4 of S1 in each. S-KEY (paid with an API key) adds $4 to the second one. Each reading says 20 %.
    $resets = @(($now - 30 * $MS_HOUR), ($now - 20 * $MS_HOUR), ($now - 10 * $MS_HOUR))
    Add-Lines (Get-TranscriptPath $e 'S1') @(for ($i = 0; $i -lt 3; $i++) { & $mk 'S1' ($resets[$i] - 2 * $MS_HOUR) "xm$i" })
    Add-Lines (Get-TranscriptPath $e 'S-KEY') @((& $mk 'S-KEY' ($resets[1] - 2 * $MS_HOUR + $MS_MIN) 'xk1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $week = @{ usedPct = 10; resetsAt = $now + 2 * $MS_DAY }
    for ($i = 0; $i -lt 3; $i++) {
        Write-PlanLimits $e ($resets[$i] - $MS_HOUR) @{ usedPct = 20; resetsAt = $resets[$i] } $week
        $an.LearnFromReading()
    }
    $m = $an.Memory()
    Assert-Equal (@($m.FiveSamples | ForEach-Object { $_.Item2 }) -join ' ') '20 40 20' 'fixture: the second window has the use of both sessions'
    Assert-Near $m.WeekBudgetUsd 160 'fixture: the week has all four steps'
    # A session with no steps changes no budget.
    [IO.File]::WriteAllText($ex, "S-NONE`n", $Utf8)
    Assert-Equal "$($an.Memory().FiveSamples.Count) $($an.Memory().WeekBudgetUsd)" '3 160' 'nothing was learned over it'
    # S-KEY is excluded from now on: the window with its step was learned on another scale.
    [IO.File]::WriteAllText($ex, "S-NONE`nS-KEY`n", $Utf8)
    $m = $an.Memory()
    Assert-Equal (@($m.FiveSamples | ForEach-Object { $_.Item2 }) -join ' ') '20 20' 'the sample of that window is gone, the others stay'
    Assert-Near $m.FiveBudgetUsd 20 'the median of the rest'
    Assert-Equal $m.WeekBudgetUsd 0 'the weekly budget waits for the next reading'
    $an.LearnFromReading()
    Assert-Near $an.Memory().WeekBudgetUsd 120 'and that one counts without the excluded session'
    # Kept with the list, so a restart does not drop it again, and sees a change made while the dashboard was down.
    $an2 = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal "$($an2.Memory().FiveSamples.Count) $($an2.Memory().WeekBudgetUsd)" '2 120' 'the same list: nothing is dropped'
    [IO.File]::WriteAllText($ex, "S-NONE`n", $Utf8)
    $an3 = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal "$($an3.Memory().FiveSamples.Count) $($an3.Memory().WeekBudgetUsd)" '2 0' 'S-KEY counts again: its windows have no sample now, and the week is learned again'
    # A list that cannot be read yet (its drive is not there, or an editor replaces the file) says nothing: no budget is dropped.
    [IO.File]::WriteAllText($ex, "S-KEY`n", $Utf8); [void]$an3.Memory(); $an3.LearnFromReading()
    Assert-True ($an3.Memory().WeekBudgetUsd -gt 0) 'fixture: a budget that can be lost'
    $kept = "$($an3.Memory().FiveSamples.Count) $($an3.Memory().WeekBudgetUsd)"
    [IO.File]::Move($ex, "$ex.away")
    $gone = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal "$($gone.Memory().FiveSamples.Count) $($gone.Memory().WeekBudgetUsd)" $kept 'the file is missing at the start'
    [IO.File]::Move("$ex.away", $ex)
    $lock = [IO.File]::Open($ex, 'Open', 'Read', 'None')
    try {
        $gone = [CcDash.Analytics]::new((New-LoadedStore $e))
        Assert-Equal "$($gone.Memory().FiveSamples.Count) $($gone.Memory().WeekBudgetUsd)" $kept 'the file is locked at the start'
    }
    finally { $lock.Dispose() }
    Assert-Equal "$($gone.Memory().FiveSamples.Count) $($gone.Memory().WeekBudgetUsd)" $kept 'and it is the same list when it can be read'
    # A memory file from before the list was kept: it was learned with the list of that time, which is taken as the one of now.
    $file = Join-Path $e.DataDir 'plan-memory.json'
    $old = Get-Content -Raw $file | ConvertFrom-Json; $old.PSObject.Properties.Remove('excluded')
    $old.fiveSamples = @($resets | ForEach-Object { @{ resetsAt = $_; budgetUsd = 30 } }); $old.fiveBudgetUsd = 30
    [IO.File]::WriteAllText($file, ($old | ConvertTo-Json -Compress -Depth 5), $Utf8)
    [IO.File]::WriteAllText($ex, "S-KEY`n", $Utf8)
    $an4 = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal $an4.Memory().FiveSamples.Count 3 'nothing is dropped at the update'
    $an4.LearnFromReading()
    Assert-True ((Get-Content -Raw $file).Contains('"excluded":["S-KEY"]')) 'and the file names the list from the next reading on'
}
Test-Case 'live: the projection past a reading stops at 100 % until the plan says so' {
    $e = New-TestEnv
    $now = Get-NowMs
    $mk = { param($Ts, $Id) New-AssistantLine -Ts $Ts -MsgId $Id -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0) }
    # $4 before the reading at 28 % (budget about $14.3), then $20 after it: projected 28 + 140 %.
    $after = for ($i = 0; $i -lt 5; $i++) { & $mk ($now - 30 * $MS_MIN + $i * 1000) "a$i" }
    Add-Lines (Get-TranscriptPath $e 'S1') @(@((& $mk ($now - 3 * $MS_HOUR) 'b0')) + @($after))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 28; resetsAt = $now + $MS_HOUR } $null
    $f = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.fiveHour
    Assert-Equal $f.capped $true 'capped'
    Assert-Near $f.pct 28 'shows the plan reading, not 168 %'
    Assert-Near $f.sinceUsd 20 'use since the reading'
    # Under 100 %: not capped, the projection is shown.
    $e2 = New-TestEnv
    Add-Lines (Get-TranscriptPath $e2 'S1') @((& $mk ($now - 3 * $MS_HOUR) 'c0'), (& $mk ($now - 30 * $MS_MIN) 'c1'))
    $s2 = New-LoadedStore $e2; [void]$s2.Scan($null)
    Write-PlanLimits $e2 ($now - 2 * $MS_HOUR) @{ usedPct = 28; resetsAt = $now + $MS_HOUR } $null
    $f2 = (ConvertTo-Plain ([CcDash.Analytics]::new($s2).Live())).windows.fiveHour
    Assert-Equal $f2.capped $false 'not capped'; Assert-Near $f2.pct 56 '28 + 28'
    # The plan itself over 100 %: shown as reported.
    Write-PlanLimits $e2 ($now - 2 * $MS_HOUR) @{ usedPct = 104; resetsAt = $now + $MS_HOUR } $null
    $f3 = (ConvertTo-Plain ([CcDash.Analytics]::new($s2).Live())).windows.fiveHour
    Assert-True ($f3.pct -ge 104) 'plan over 100 % is not hidden'
    # The weekly gauge is never capped.
    Write-PlanLimits $e2 ($now - 2 * $MS_HOUR) $null @{ usedPct = 90; resetsAt = $now + 3 * $MS_DAY }
    $w = (ConvertTo-Plain ([CcDash.Analytics]::new($s2).Live())).windows.weekly
    Assert-Equal $w.capped $false 'weekly not capped'; Assert-Near $w.pct 180 'weekly projection shown: 90 + 90'
}
Test-Case 'plan memory: the weekly reset is learned from a reading and kept' {
    $e = New-TestEnv -Anchor '2026-11-02T08:00:00Z'
    $now = Get-NowMs
    $reset = $now - 2 * $MS_DAY - 17 * $MS_MIN   # a reading from an earlier week; the reset repeats every 7 days
    $s = New-LoadedStore $e
    Write-PlanLimits $e ($reset - $MS_HOUR) $null @{ usedPct = 40; resetsAt = $reset }
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-Equal $r.windows.weekly.source 'estimate' 'expired week is not current'
    Assert-Equal $r.windows.weekly.start $reset 'week starts at the learned reset, not the config anchor'
    Assert-Equal $r.windows.weekly.end ($reset + 7 * $MS_DAY) 'week end'
    Assert-Equal $r.windows.weeklyAnchorSet $true 'anchored'
    # After a restart without the reading and without a config anchor, the learned reset is kept.
    Remove-Item (Join-Path $e.DataDir 'ratelimits.json')
    $e2cfg = [CcDash.Config]::FromJson((@{ claudeDir = $e.ClaudeDir; dataDir = $e.DataDir; pricingPath = $PricingPath } | ConvertTo-Json -Compress))
    $s2 = [CcDash.Store]::new($e2cfg, (Get-Pricing)); $s2.Load()
    $an2 = [CcDash.Analytics]::new($s2)
    $w = $an2.CurrentWeek($now)
    Assert-Equal $w.Item1 $reset 'learned week start after restart'
    Assert-Equal (ConvertTo-Plain $an2.Live()).windows.weeklyAnchorSet $true 'still anchored'
}
Test-Case 'statusline script: records rate limits and prints a line' {
    $dir = New-TempDir
    $script = Join-Path $PSScriptRoot '..\tools\statusline.ps1'
    $json = '{"model":{"display_name":"Opus"},"rate_limits":{"five_hour":{"used_percentage":30.4,"resets_at":1900000000},"seven_day":{"used_percentage":25,"resets_at":1900500000}}}'
    $out = $json | pwsh -NoProfile -File $script -DataDir $dir
    Assert-Equal ($out -join '') 'Opus | 5h 30% | wk 25%' 'status text'
    $rec = Get-Content -Raw (Join-Path $dir 'ratelimits.json') | ConvertFrom-Json
    Assert-Near $rec.fiveHour.usedPct 30.4 'five pct'; Assert-Equal ([long]$rec.fiveHour.resetsAt) 1900000000000 'resets in ms'
    Assert-Equal ([long]$rec.sevenDay.resetsAt) 1900500000000 'week resets'; Assert-True ($rec.capturedAt -gt 0) 'captured'
    $dir2 = New-TempDir
    $out2 = '{"model":{"display_name":"Opus"}}' | pwsh -NoProfile -File $script -DataDir $dir2
    Assert-Equal ($out2 -join '') 'Opus' 'no limits, model only'
    Assert-True (-not (Test-Path (Join-Path $dir2 'ratelimits.json'))) 'no file without limits'
    $out3 = 'not json' | pwsh -NoProfile -File $script -DataDir $dir2
    Assert-Equal ($out3 -join '') '' 'bad input prints nothing and does not fail'
}

# ---------------------------------------------------------------- 7. redact

Test-Case 'redact: secrets are masked' {
    $cases = @(
        @('key sk-ant-api03-AbCdEf1234567890xyz here', 'key [redacted] here'),
        @('x ghp_1234567890abcdefghijABCDEFGHIJ123456 y', 'x [redacted] y'),  # gitleaks:allow (fake test fixture)
        @('x github_pat_11ABCDEFG0123456789_abcdefghijklmnop y', 'x [redacted] y'),
        @('aws AKIAIOSFODNN7EXAMPLE x', 'aws [redacted] x'),
        @('x xoxb-1234567890-abcdefghijkl y', 'x [redacted] y'),
        @('jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r end', 'jwt [redacted] end'),  # gitleaks:allow (fake test fixture)
        @("before -----BEGIN RSA PRIVATE KEY-----`nMIIEfakekeydata`nline2`n-----END RSA PRIVATE KEY----- after", 'before [redacted] after'),  # gitleaks:allow (fake test fixture)
        @("before -----BEGIN PRIVATE KEY-----`nMIIEtruncated", 'before [redacted]'),
        @('password=hunter2', 'password=[redacted]'),
        @('run --password=hunter2 now', 'run --password=[redacted] now'),
        @('token: abc123xyz', 'token: [redacted]'),
        @("pwd = 'my secret'", 'pwd = [redacted]'),
        @('api_key="abc def"', 'api_key=[redacted]'),
        @('client_secret: s3cr3t', 'client_secret: [redacted]'),
        @('Password: Hunter2', 'Password: [redacted]'),
        @('a password=p1 b token=t2', 'a password=[redacted] b token=[redacted]')
    )
    foreach ($c in $cases) { Assert-Equal ([CcDash.Analytics]::Redact($c[0])) $c[1] "Redact($($c[0] -replace "`n",'\n'))" }
}
Test-Case 'redact: JSON-style quoted keys are masked' {
    $r = [CcDash.Analytics]::Redact('{"password": "hunter2", "user": "bob"}')
    Assert-True ($r -notlike '*hunter2*') "secret leaked: $r"
    $r = [CcDash.Analytics]::Redact('{"api_key":"abcdef123456","x":1}')  # gitleaks:allow (fake test fixture)
    Assert-True ($r -notlike '*abcdef123456*') "secret leaked: $r"
}
Test-Case 'redact: normal text is unchanged, null and empty pass through' {
    foreach ($t in @('Hello world 123', 'Fix the token limit in config.json and read C:\work\alpha\a.txt', 'The password policy requires 12 characters',
            'max_tokens: 4096', 'https://example.com/a?b=c&d=e', 'sk-learn is a library', 'task-ant colony', 'git commit -m "fix: update docs"', 'AKIA short', 'eyJ.not.ajwt')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
    Assert-Equal ([CcDash.Analytics]::Redact('')) '' 'empty'
    Assert-True ([string]::IsNullOrEmpty([CcDash.Analytics]::Redact([NullString]::Value))) 'null'
    $once = [CcDash.Analytics]::Redact('password=hunter2 sk-ant-api03-AbCdEf1234567890xyz')
    Assert-Equal ([CcDash.Analytics]::Redact($once)) $once 'idempotent'
}



Test-Case 'redact: env-style keys, curl -u, sshpass and basic auth' {
    $cases = [ordered]@{
        'DB_PASSWORD=Sup3rS3cret!'                 = 'Sup3rS3cret!'
        'AWS_SECRET_ACCESS_KEY: abcdEFGH1234ijkl'  = 'abcdEFGH1234ijkl'  # gitleaks:allow (fake test fixture)
        'export GITHUB_TOKEN=abc123def456ghi'      = 'abc123def456ghi'  # gitleaks:allow (fake test fixture)
        'secret_key = "q1w2e3r4t5"'                = 'q1w2e3r4t5'
        'curl -u admin:pa55word https://x.local'   = 'pa55word'  # gitleaks:allow (fake test fixture)
        'curl --user=admin:pa55word2 http://h'     = 'pa55word2'  # gitleaks:allow (fake test fixture)
        'sshpass -p hunter22 ssh root@box'         = 'hunter22'
        'Authorization: Basic dXNlcjpwYXNzd29yZDEyMw==' = 'dXNlcjpwYXNzd29yZDEyMw=='
    }
    foreach ($k in $cases.Keys) {
        $r = [CcDash.Analytics]::Redact($k)
        Assert-True (-not $r.Contains($cases[$k])) "masked in: $k -> $r"
        Assert-True ($r.Contains('[redacted]')) "marker in: $k"
    }
    foreach ($t in @('Use the basic configuration for now', 'input_tokens: 1200', 'cache_read_input_tokens=5', 'tokens: 500')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
}

Test-Case 'ingest: nested workflow subagent files belong to the parent session' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Uuid 'p1' -Ts $T0 -Content 'main prompt'))
    $wf = Join-Path $e.ClaudeDir 'projects\C--work-alpha\S1\subagents\workflows\wf_abc\agent-y.jsonl'
    Add-Lines $wf @((New-AssistantLine -Sid 'AGENTSID' -Ts ($T0 + 1000) -MsgId 'wf1' -Side))
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    Assert-Equal $s.Steps['wf1:req_wf1'].Sid 'S1' 'workflow agent step sid is the parent'
    Assert-Equal $s.Steps['wf1:req_wf1'].Agent $true 'workflow agent flagged'
    Assert-True (-not $s.Sessions.ContainsKey('wf_abc')) 'no session named after the workflow folder'
}

Test-Case 'ingest: compaction summary user lines are not prompts' {
    $e = New-TestEnv
    $line = New-UserLine -Uuid 'cs1' -Ts $T0 -Content 'This session is being continued from a previous conversation...'
    $o = $line | ConvertFrom-Json -AsHashtable; $o['isCompactSummary'] = $true
    Add-Lines (Get-TranscriptPath $e 'S1') @((ConvertTo-JsonLine $o), (New-UserLine -Uuid 'p2' -Ts ($T0 + 1000) -Content 'real prompt'))
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $p = @(Get-Ev $s 'p')
    Assert-Equal $p.Count 1 'one prompt'
    Assert-Equal $p[0].Key 'p2' 'the real prompt'
}
Test-Case 'ingest: a prompt typed while Claude works counts, and messages from programs do not' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Uuid 'q-p' -Ts $T0 -Content 'start'),
        (New-QueuedLine -Uuid 'q-text' -Ts ($T0 + 1000)),
        (New-QueuedLine -Uuid 'q-blocks' -Ts ($T0 + 2000) -Prompt @((New-TextBlock 'look at this'), @{ type = 'image'; source = @{ type = 'base64'; data = 'AA==' } })),
        (New-QueuedLine -Uuid 'q-task' -Ts ($T0 + 3000) -Kind 'task-notification'),
        (New-QueuedLine -Uuid 'q-peer' -Ts ($T0 + 4000) -Kind 'peer'),
        (New-QueuedLine -Uuid 'q-mode' -Ts ($T0 + 5000) -Mode 'task-notification'),
        (New-QueuedLine -Uuid 'q-meta' -Ts ($T0 + 6000) -Meta),
        (New-QueuedLine -Uuid 'q-side' -Ts ($T0 + 7000) -Side),
        (New-QueuedLine -Uuid 'q-cmd' -Ts ($T0 + 8000) -Prompt '<command-name>/clear</command-name>')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-SetEqual ((Get-Ev $s 'p') | ForEach-Object Key) @('q-p', 'q-text', 'q-blocks') 'prompts'
    Assert-Equal $s.LastPrompt('S1') ($T0 + 2000) 'time of the last prompt'
}
Test-Case 'ingest: the length of a prompt is what a person wrote, and nothing for prompts of programs' {
    $e = New-TestEnv
    $origin = { param($Line, $Kind) $o = $Line | ConvertFrom-Json -AsHashtable; $o['origin'] = @{ kind = $Kind }; ConvertTo-JsonLine $o }
    $note = '<system-reminder>a note of the program</system-reminder>'
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Uuid 'l-text' -Ts $T0 -Content '12345678'),
        (New-UserLine -Uuid 'l-note' -Ts ($T0 + 1000) -Content "1234$note`n 56 $note"),
        (New-UserLine -Uuid 'l-open' -Ts ($T0 + 2000) -Content 'see <system-reminder> here'),
        (New-UserLine -Uuid 'l-blocks' -Ts ($T0 + 3000) -Content @((New-TextBlock 'look'), @{ type = 'image'; source = @{ type = 'base64'; data = 'AA==' } }, (New-TextBlock $note), (New-TextBlock 'here'))),
        (New-UserLine -Uuid 'l-editor' -Ts ($T0 + 3500) -Content @((New-TextBlock '<ide_opened_file>The user opened a file</ide_opened_file>'), (New-TextBlock '<system-reminder id="1">note</system-reminder>hi'))),
        (New-QueuedLine -Uuid 'l-queued' -Ts ($T0 + 4000) -Prompt 'more'),
        (New-UserLine -Uuid 'l-script' -Ts ($T0 + 5000) -Content 'do the job' -Entry 'sdk-cli'),
        (& $origin (New-UserLine -Uuid 'l-sdk' -Ts ($T0 + 6000) -Content 'typed' -Entry 'sdk-ts') 'human'),
        (& $origin (New-UserLine -Uuid 'l-peer' -Ts ($T0 + 7000) -Content 'from a program') 'peer'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $got = { param($Store) (Get-Ev $Store 'p' | Sort-Object Ts | ForEach-Object { "$($_.Key) $($_.Add) $($_.Del)" }) -join ', ' }
    $want = 'l-text 8 1, l-note 6 1, l-open 26 1, l-blocks 8 1, l-editor 2 1, l-queued 4 1, l-script 0 1, l-sdk 5 1, l-peer 0 1'
    Assert-Equal (& $got $s) $want 'lengths'
    Assert-Equal (& $got (New-LoadedStore $e)) $want 'saved'
    Assert-True (-not [IO.File]::ReadAllText((Join-Path $e.DataDir 'events.tsv')).Contains('do the job')) 'no text in the store'
}
Test-Case 'store: after an update, prompts get their length, and those of deleted transcripts stay without one' {
    $e = New-TestEnv; $gone = Get-TranscriptPath $e 'GONE'
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Uuid 'm-a' -Ts $T0 -Content '12345678'), (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'm1'))
    Add-Lines $gone @((New-UserLine -Sid 'GONE' -Uuid 'm-g' -Ts ($T0 + 2000) -Content '1234'), (New-AssistantLine -Sid 'GONE' -Ts ($T0 + 3000) -MsgId 'm2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    # The store as version 3 left it: the prompts have no length.
    $ev = Join-Path $e.DataDir 'events.tsv'; $st = Join-Path $e.DataDir 'state.json'
    [IO.File]::WriteAllText($ev, ([IO.File]::ReadAllText($ev) -replace "\tm-a\t8\t1\t", "`tm-a`t0`t0`t" -replace "\tm-g\t4\t1\t", "`tm-g`t0`t0`t"), $Utf8)
    [IO.File]::WriteAllText($st, [IO.File]::ReadAllText($st).Replace('"version":4', '"version":3'), $Utf8)
    [IO.File]::Delete($gone)
    $s2 = New-LoadedStore $e; Assert-Equal "$($s2.Events['m-a'].Del) $($s2.Events['m-g'].Del)" '0 0' 'fixture: no lengths'
    [void]$s2.Scan($null)
    foreach ($x in $s2, (New-LoadedStore $e)) {
        Assert-Equal "$($x.Events['m-a'].Add) $($x.Events['m-a'].Del), $($x.Events['m-g'].Add) $($x.Events['m-g'].Del)" '8 1, 0 0' 'the one that is still there'
        Assert-Equal $x.Events.Count 2 'none counted twice'
    }
    $an = [CcDash.Analytics]::new($s2)
    $p = { param($From, $To) $r = (ConvertTo-Plain ($an.Report($From, $To, 0, $null, 'all'))).periods[0]; "$($r.typedTokens)/$($r.typedMissing)" }
    Assert-Equal (& $p $T0 ($T0 + 9000)) '2/1' 'one is missing'
    Assert-Equal (& $p $T0 ($T0 + 1500)) '2/0' 'all measured'
    Assert-Equal (& $p ($T0 + 1500) ($T0 + 9000)) '/1' 'none measured: no number'
    Assert-Equal (& $p ($T0 + 5000) ($T0 + 9000)) '0/0' 'no prompts'
    $s2.Sessions['GONE'].Entry = 'sdk-cli'
    Assert-Equal (& $p $T0 ($T0 + 9000)) '2/0' 'nothing is missing from a prompt of a script'
}
Test-Case 'store: after an update, a prompt that is in two transcripts gets one length, in either order' {
    foreach ($first in 'A1', 'Z9') {
        $e = New-TestEnv; $second = $first -eq 'A1' ? 'Z9' : 'A1'
        foreach ($sid in $first, $second) {
            Add-Lines (Get-TranscriptPath $e $sid) @((New-UserLine -Sid $sid -Uuid 'two' -Ts $T0 -Content '12345678'), (New-AssistantLine -Sid $sid -Ts ($T0 + 1000) -MsgId "two-$sid"))
            [void](New-LoadedStore $e).Scan($null)
        }
        $ev = Join-Path $e.DataDir 'events.tsv'; $st = Join-Path $e.DataDir 'state.json'
        [IO.File]::WriteAllText($ev, ([IO.File]::ReadAllText($ev) -replace "	two	8	1	", "`ttwo`t0`t0`t"), $Utf8)
        [IO.File]::WriteAllText($st, [IO.File]::ReadAllText($st).Replace('"version":4', '"version":3'), $Utf8)
        $s = New-LoadedStore $e; Assert-Equal $s.Events['two'].Del 0 'fixture: no length'; $sid = $s.Events['two'].Sid
        [void]$s.Scan($null)
        foreach ($x in $s, (New-LoadedStore $e)) { Assert-Equal "$(@(Get-Ev $x 'p').Count) $($x.Events['two'].Add) $($x.Events['two'].Del) $($x.Events['two'].Sid)" "1 8 1 $sid" "$first first" }
    }
}
Test-Case 'ingest: edits of a subagent are counted from the call, and the changes panel agrees' {
    $e = New-TestEnv
    $sub = Get-SubagentPath $e 'S1' 'agent-a'
    $edit = { param($Id, $File, $Old, $New) New-ToolUse $Id 'Edit' @{ file_path = "C:\work\alpha\$File"; old_string = $Old; new_string = $New } }
    $write = { param($Id, $File, $Text) New-ToolUse $Id 'Write' @{ file_path = "C:\work\alpha\$File"; content = $Text } }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Uuid 'sm' -Ts $T0), (New-AssistantLine -Ts ($T0 + 100) -MsgId 'sm1'))
    Add-Lines $sub @(
        # Two calls in one turn.
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'sa1' -Side -Content @((& $edit 'c1' 'a.txt' "one`ntwo`nsame`nfour" "one`n2`nsame`n4`n5"), (& $write 'c2' 'new.txt' "x`ny`nz"))),
        (New-PlainResultLine -Uuid 'r1' -Ts ($T0 + 2000) -ToolId 'c1' -Text 'The file C:\work\alpha\a.txt has been updated successfully.'),
        (New-PlainResultLine -Uuid 'r2' -Ts ($T0 + 2100) -ToolId 'c2' -Text @((New-TextBlock 'File created successfully at: C:\work\alpha\new.txt'))),
        # Failed, refused, and a call of another tool.
        (New-AssistantLine -Ts ($T0 + 3000) -MsgId 'sa2' -Side -Content @((& $edit 'c3' 'bad.txt' 'a' 'b'), (& $write 'c4' 'no.txt' 'q'), (New-ToolUse 'c5' 'Bash'))),
        (New-PlainResultLine -Uuid 'r3' -Ts ($T0 + 4000) -ToolId 'c3' -Text 'The file C:\work\alpha\bad.txt has been updated' -Failed),
        (New-PlainResultLine -Uuid 'r4' -Ts ($T0 + 4100) -ToolId 'c4' -Text 'Permission to use Write was denied.'),
        (New-PlainResultLine -Uuid 'r5' -Ts ($T0 + 4200) -ToolId 'c5' -Text 'The file C:\work\alpha\c.txt has been updated')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-SetEqual ((Get-Ev $s 'e') | ForEach-Object { "$($_.Key) $($_.Add)/$($_.Del) $($_.Sid) $($_.Agent)" }) @('r1:e 3/2 S1 True', 'r2:e 3/0 S1 True') 'edits'
    # The dashboard starts between a call and its result.
    Add-Lines $sub @((New-AssistantLine -Ts ($T0 + 5000) -MsgId 'sa3' -Side -Content @((& $write 'c6' 'a.txt' "l1`nl2"))))
    [void]$s.Scan($null); $s.Flush()
    Add-Lines $sub @((New-PlainResultLine -Uuid 'r6' -Ts ($T0 + 6000) -ToolId 'c6' -Text 'The file C:\work\alpha\a.txt has been updated successfully.'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal "$($s.Events['r6:e'].Add)/$($s.Events['r6:e'].Del)" '2/0' 'a result whose call was read before the start'
    $an = [CcDash.Analytics]::new($s)
    $d = ConvertTo-Plain ($an.Session('S1')); $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal "$($d.filesEdited) $($d.linesAdded)/$($d.linesRemoved)" '2 8/2' 'details'
    Assert-Equal "$($r.fileTotal) $($r.add)/$($r.del)" '2 8/2' 'the panel agrees'
}
Test-Case 'ingest: a fork gets copies of subagent transcripts, and their steps stay with the session that made them' {
    foreach ($order in 'source first', 'fork first') {
        $e = New-TestEnv
        $lines = @((New-AssistantLine -Sid 'SRC' -Ts ($T0 + 1000) -MsgId 'fc1' -Side -Content @((New-ToolUse 'fct' 'Write' @{ file_path = 'C:\work\alpha\f.txt'; content = "a`nb" }))),
            (New-PlainResultLine -Sid 'SRC' -Uuid 'fcr' -Ts ($T0 + 2000) -ToolId 'fct' -Text 'File created successfully at: C:\work\alpha\f.txt'))
        $writeSrc = { Add-Lines (Get-TranscriptPath $e 'SRC') @((New-UserLine -Sid 'SRC' -Uuid 'fcp' -Ts $T0), (New-AssistantLine -Sid 'SRC' -Ts ($T0 + 500) -MsgId 'fcm')); Add-Lines (Get-SubagentPath $e 'SRC') $lines }
        $writeFork = { Add-Lines (Get-TranscriptPath $e 'FORK') @((New-UserLine -Sid 'FORK' -Uuid 'fkp' -Ts ($T0 + 9000)), (New-AssistantLine -Sid 'FORK' -Ts ($T0 + 9500) -MsgId 'fkm')); Add-Lines (Get-SubagentPath $e 'FORK') $lines }
        $s = New-LoadedStore $e
        if ($order -eq 'source first') { & $writeSrc; & $writeFork } else { & $writeFork; [void]$s.Scan($null); & $writeSrc }
        # The transcript of the source is the older file, also when it comes back from a backup.
        [IO.File]::SetCreationTimeUtc((Get-TranscriptPath $e 'SRC'), [DateTime]::UtcNow.AddHours(-2))
        [void]$s.Scan($null)
        foreach ($x in $s, (New-LoadedStore $e)) {
            Assert-Equal "$($x.Steps['fc1:req_fc1'].Sid) $($x.Events['fct'].Sid) $($x.Events['fcr:e'].Sid)" 'SRC SRC SRC' "$order"
            Assert-Equal "$($x.StepsOf('SRC').Steps.Count) $($x.StepsOf('FORK').Steps.Count)" '2 1' "steps of each session, $order"
        }
        $an = [CcDash.Analytics]::new($s)
        Assert-Equal "$((ConvertTo-Plain ($an.Diff('SRC'))).fileTotal) $((ConvertTo-Plain ($an.Diff('FORK'))).fileTotal)" '1 0' "the changes panel, $order"
    }
}
Test-Case 'ingest: a copy of a line that is read before both transcripts it belongs to does not decide the owner' {
    # Another fork holds the line under the id of the newer session. Its file is read first.
    $e = New-TestEnv
    $line = { param($Sid, $Out) New-AssistantLine -Sid $Sid -Ts ($T0 + 1000) -MsgId 'cp1' -Usage (New-Usage -Out $Out) }
    $files = [ordered]@{ aaFORK = @((& $line 'zzNEW' 40), (New-AssistantLine -Sid 'aaFORK' -Ts ($T0 + 9000) -MsgId 'cp2')); mmOLD = @(& $line 'mmOLD' 60); zzNEW = @((& $line 'zzNEW' 40), (New-AssistantLine -Sid 'zzNEW' -Ts ($T0 + 5000) -MsgId 'cp3')) }
    $age = @{ mmOLD = -3; zzNEW = -2; aaFORK = -1 }
    foreach ($sid in $files.Keys) { $f = Get-TranscriptPath $e $sid; Add-Lines $f $files[$sid]; [IO.File]::SetCreationTimeUtc($f, [DateTime]::UtcNow.AddHours($age[$sid])) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal "$($s.Steps['cp1:req_cp1'].Sid) $($s.Steps['cp1:req_cp1'].Out)" 'mmOLD 60' 'the oldest transcript owns the step'
}
Test-Case 'ingest: a subagent folder that Claude Code moved aside belongs to its session' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'as1'))
    Add-Lines (Get-SubagentPath $e 'S1.superseded-123') @((New-AssistantLine -Sid 'AGENTSID' -Ts ($T0 + 1000) -MsgId 'as2' -Side))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Steps['as2:req_as2'].Sid 'S1' 'session'
    Assert-Equal $s.Sessions.Count 1 'no session of its own'
}
Test-Case 'ingest: a folder that was moved aside shows in the changes panel, and rows of an older version go to the session' {
    $e = New-TestEnv
    $write = { param($Id) New-ToolUse $Id 'Write' @{ file_path = "C:\work\alpha\$Id.txt"; content = "a`nb" } }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'ma1'))
    Add-Lines (Get-SubagentPath $e 'S1.superseded-123') @((New-AssistantLine -Sid 'AGENTSID' -Ts ($T0 + 1000) -MsgId 'ma2' -Side -Content @(& $write 'mat')),
        (New-PlainResultLine -Sid 'AGENTSID' -Uuid 'mar' -Ts ($T0 + 2000) -ToolId 'mat' -Text 'File created successfully at: C:\work\alpha\mat.txt'))
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1')); Assert-Equal "$($r.fileTotal) $($r.add)/$($r.del)" '1 2/0' 'panel'
    # The store of version 1.4.0: the row has the name of the folder, and all transcripts are read again.
    foreach ($n in 'steps.tsv', 'events.tsv') { $f = Join-Path $e.DataDir $n; $rows = @([IO.File]::ReadAllLines($f) | ForEach-Object { if ($_ -match 'ma2|mat|mar') { $_ -creplace '\bS1\b', 'S1.superseded-123' } else { $_ } }); [IO.File]::WriteAllText($f, ($rows -join "`n") + "`n", $Utf8) }
    $f = Join-Path $e.DataDir 'state.json'; [IO.File]::WriteAllText($f, [IO.File]::ReadAllText($f).Replace('"version":4', '"version":2'), $Utf8)
    $s = New-LoadedStore $e; Assert-Equal $s.Steps['ma2:req_ma2'].Sid 'S1.superseded-123' 'fixture'
    [void]$s.Scan($null)
    Assert-Equal "$($s.Steps['ma2:req_ma2'].Sid) $($s.Events['mat'].Sid) $($s.Events['mar:e'].Sid)" 'S1 S1 S1' 'after the update'
}
Test-Case 'ingest: subagent lines that two sessions hold under their own ids stay with the older one, also when all is read again' {
    $e = New-TestEnv; $age = @{ zzOLD = -2; aaNEW = -1 }
    foreach ($sid in 'zzOLD', 'aaNEW') {
        $f = Get-TranscriptPath $e $sid
        Add-Lines $f @((New-AssistantLine -Sid $sid -Ts $T0 -MsgId "own$sid"), (New-AssistantLine -Sid $sid -Ts ($T0 + 500) -MsgId 'side' -Side))
        Add-Lines (Get-SubagentPath $e $sid) @((New-AssistantLine -Sid $sid -Ts ($T0 + 1000) -MsgId 'both' -Side))
        [IO.File]::SetCreationTimeUtc($f, [DateTime]::UtcNow.AddHours($age[$sid]))
    }
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    Assert-Equal "$($s.Steps['side:req_side'].Sid) $($s.Steps['both:req_both'].Sid)" 'zzOLD zzOLD' 'first read'
    $f = Join-Path $e.DataDir 'state.json'; [IO.File]::WriteAllText($f, [IO.File]::ReadAllText($f).Replace('"version":4', '"version":2'), $Utf8)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal "$($s.Steps['side:req_side'].Sid) $($s.Steps['both:req_both'].Sid)" 'zzOLD zzOLD' 'read again'
    # An id in other letter case is the same session.
    Add-Lines (Get-SubagentPath $e 'zzOLD') @((New-AssistantLine -Sid 'ZZold' -Ts ($T0 + 2000) -MsgId 'case' -Side))
    [void]$s.Scan($null); Assert-Equal "$($s.Steps['case:req_case'].Sid) $($s.Sessions.Count)" 'zzOLD 2' 'letter case'
}
Test-Case 'ingest: open edit calls keep no text, and results without a call do not read the transcript again and again' {
    $e = New-TestEnv; $sub = Get-SubagentPath $e 'S1' 'agent-a'
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'ot1'))
    Add-Lines $sub @((New-AssistantLine -Ts ($T0 + 1000) -MsgId 'ot2' -Side -Content @((New-ToolUse 'open' 'Write' @{ file_path = 'C:\work\alpha\f.txt'; content = 'made-up text' }))))
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    $calls = Get-PrivateField $s '_editCalls'; Assert-Equal $calls[$sub].Count 1 'one open call'
    $open = Get-PrivateField $calls[$sub] '_open'; Assert-Equal "$($open['open'].Add) $($open['open'].Hunks.Count)" '1 0' 'its count, not its text'
    # After a start, the file is looked through once, also when no call is found.
    $many = foreach ($i in 1..3000) { New-PlainResultLine -Uuid "no$i" -Ts ($T0 + 2000 + $i) -ToolId "none$i" -Text ('The file C:\work\alpha\f.txt has been updated. ' + 'x' * 400) }
    Add-Lines $sub (@($many) + (New-PlainResultLine -Uuid 'otr' -Ts ($T0 + 9000) -ToolId 'open' -Text 'File created successfully at: C:\work\alpha\f.txt'))
    $s = New-LoadedStore $e; $sw = [Diagnostics.Stopwatch]::StartNew(); [void]$s.Scan($null)
    Assert-True ($sw.Elapsed.TotalSeconds -lt 10) "one look back: $($sw.Elapsed.TotalSeconds) s"
    Assert-SetEqual ((Get-Ev $s 'e') | ForEach-Object Key) @('otr:e') 'the call from before the start is found'
}
Test-Case 'ingest: a line that two transcripts hold belongs to the older transcript, whatever is read first' {
    # A continued chat repeats the last messages of the old transcript under its own id, here from another folder and with
    # a later, more complete copy of the step.
    $write = { param($e, $Sid, [switch]$New)
        $f = Get-TranscriptPath $e $Sid
        $cwd = if ($New) { 'C:\work\beta' } else { 'C:\work\alpha' }
        $lines = @((New-UserLine -Sid $Sid -Uuid 'rp-p' -Ts $T0 -Cwd $cwd),
            (New-AssistantLine -Sid $Sid -Ts ($T0 + 1000) -MsgId 'rp-m' -Cwd $cwd -Content @((New-ToolUse 'rp-t')) -Usage (New-Usage -Out $(if ($New) { 60 } else { 40 }))))
        if ($New) { $lines += @((New-UserLine -Sid $Sid -Uuid 'rp-own' -Ts ($T0 + 5000) -Cwd $cwd), (New-AssistantLine -Sid $Sid -Ts ($T0 + 6000) -MsgId 'rp-own-m' -Cwd $cwd)) }
        Add-Lines $f $lines
        # The file of the old session is the older one.
        [IO.File]::SetCreationTimeUtc($f, [DateTime]::UtcNow.AddHours($(if ($New) { -1 } else { -2 })))
    }
    $sum = { param($s, $Old, $New)
        $step = $s.Steps['rp-m:req_rp-m']
        $counts = foreach ($sid in $Old, $New) { $own = $s.StepsOf($sid); "$(@(Get-Ev $s 'p' | Where-Object Sid -eq $sid).Count)/$(if ($own) { $own.Steps.Count } else { 0 })/$($s.LastPrompt($sid) - $T0)" }
        "$($s.Events['rp-p'].Sid -eq $Old) $($s.Events['rp-t'].Sid -eq $Old) $($step.Sid -eq $Old) $($step.Cwd) $($step.Out) | $($counts -join ' ') | $(@($s.StepList | ForEach-Object { $_.Key }) -join ',')"
    }
    $want = 'True True True C:\work\alpha 60 | 1/1/0 1/1/5000 | rp-m:req_rp-m,rp-own-m:req_rp-own-m'
    # In name order, Windows gives the new file first in one pair and the old file first in the other.
    foreach ($pair in @('zzOLD', 'aaNEW'), @('aaOLD', 'zzNEW')) {
        $old, $new = $pair
        # As it happens: the old transcript is read before the new one exists.
        $e = New-TestEnv
        & $write $e $old; $s = New-LoadedStore $e; [void]$s.Scan(); & $write $e $new -New; [void]$s.Scan()
        Assert-Equal (& $sum $s $old $new) $want "read as written ($old)"
        # A cold scan reads both in name order.
        $e = New-TestEnv
        & $write $e $old; & $write $e $new -New
        $s = New-LoadedStore $e; [void]$s.Scan()
        Assert-Equal (& $sum $s $old $new) $want "cold scan ($old)"
        Assert-Equal (& $sum (New-LoadedStore $e) $old $new) $want "and after a restart ($old)"
        # The new transcript is read first, and its rows are in use. Then the old one is found: what is kept follows.
        $e = New-TestEnv
        & $write $e $new -New; $s = New-LoadedStore $e; [void]$s.Scan()
        Assert-Equal "$($s.StepsOf($new).Steps.Count) $($s.LastPrompt($new) - $T0) $($s.StepList.Count) $($s.EventList.Count)" '2 5000 2 3' 'fixture: all rows belong to the new session'
        $changes = $s.Changes
        & $write $e $old; [void]$s.Scan()
        Assert-Equal (& $sum $s $old $new) $want "the old transcript found later ($old)"
        Assert-True ($s.Changes -gt $changes) 'and the page is told'
        $all = New-LoadedStore $e; $all.Shortcuts = $false
        Assert-Equal (& $sum $all $old $new) $want "the same when everything is counted again ($old)"
        Assert-Equal (@([IO.File]::ReadAllLines($s.EventsPath) | Where-Object { $_.Contains("`trp-p`t") })[-1].Split("`t")[1]) $old 'the last row of the event names the owner'
    }
}

Test-Case 'projects: a cd mid-session keeps the session in its first project' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'a1' -Cwd 'C:\work\alpha'),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'a2' -Cwd 'C:\work\alpha\sub')
    )
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    Assert-Equal $s.Sessions['S1'].Pcwd 'C:\work\alpha' 'pcwd is the first cwd'
    $an = [CcDash.Analytics]::new($s)
    $pj = ConvertTo-Plain ($an.Projects($T0 - 1000, $T0 + 10000))
    Assert-Equal @($pj.projects).Count 1 'one project'
    Assert-Equal $pj.projects[0].steps 2 'both steps'
    # Persisted and reloaded
    $s2 = New-LoadedStore $e
    Assert-Equal $s2.Sessions['S1'].Pcwd 'C:\work\alpha' 'pcwd survives reload'
}

Test-Case 'projects: a session moved to another folder follows its transcript folder' {
    $e = New-TestEnv
    # Started in alpha, moved to beta: Claude Code now files the transcript under C--work-beta.
    Add-Lines (Get-TranscriptPath $e 'SM' 'C--work-beta') @(
        (New-AssistantLine -Sid 'SM' -Ts $T0 -MsgId 'm1' -Cwd 'C:\work\alpha'),
        (New-AssistantLine -Sid 'SM' -Ts ($T0 + 1000) -MsgId 'm2' -Cwd 'C:\work\beta')
    )
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    Assert-Equal $s.Sessions['SM'].Pcwd 'C:\work\alpha' 'first cwd kept'
    Assert-Equal ($s.ProjCwd('SM', $null)) 'C:\work\beta' 'label follows the move'
    Assert-Equal ([CcDash.Store]::EncodeProjectDir('C:\work\my proj.v2')) 'C--work-my-proj-v2' 'project folder name'
}

Test-Case 'git: only folders inside a repo count; HEAD outside a repo is hidden' {
    $root = New-TempDir
    $plain = Join-Path $root 'plain'; $repo = Join-Path $root 'repo'; $sub = Join-Path $repo 'a\b'; $wt = Join-Path $root 'wt'
    foreach ($d in $plain, $sub, $wt, (Join-Path $repo '.git')) { [void][IO.Directory]::CreateDirectory($d) }
    [IO.File]::WriteAllText((Join-Path $wt '.git'), 'gitdir: elsewhere')
    $e = New-TestEnv
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal ($an.InGitRepo($plain)) $false 'plain folder'
    Assert-Equal ($an.InGitRepo($repo)) $true 'repo root'
    Assert-Equal ($an.InGitRepo($sub)) $true 'subfolder of a repo'
    Assert-Equal ($an.InGitRepo($wt)) $true 'worktree .git file'
    Assert-Equal ($an.InGitRepo('\\server\share')) $false 'UNC skipped'
    # Session detail: branch hidden outside a repo, "detached" for a bare HEAD inside one
    Add-Lines (Get-TranscriptPath $e 'G1') @((New-AssistantLine -Sid 'G1' -Ts $T0 -MsgId 'g1' -Cwd $plain -Branch 'HEAD'))
    Add-Lines (Get-TranscriptPath $e 'G2') @((New-AssistantLine -Sid 'G2' -Ts $T0 -MsgId 'g2' -Cwd $repo -Branch 'HEAD'))
    Add-Lines (Get-TranscriptPath $e 'G3') @((New-AssistantLine -Sid 'G3' -Ts $T0 -MsgId 'g3' -Cwd $sub -Branch 'main'))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an2 = [CcDash.Analytics]::new($s)
    $g1 = ConvertTo-Plain ($an2.Session('G1')); $g2 = ConvertTo-Plain ($an2.Session('G2')); $g3 = ConvertTo-Plain ($an2.Session('G3'))
    Assert-Equal $g1.git $false 'G1 no git'; Assert-Equal $g1.branch $null 'G1 no branch'
    Assert-Equal $g2.git $true 'G2 git'; Assert-Equal $g2.branch 'detached' 'G2 detached'
    Assert-Equal $g3.branch 'main' 'G3 branch'
    # The branch in HEAD wins over the logged gitBranch (that belongs to the start folder)
    $repo2 = Join-Path $root 'repo2'
    [void][IO.Directory]::CreateDirectory((Join-Path $repo2 '.git'))
    [IO.File]::WriteAllText((Join-Path $repo2 '.git\HEAD'), "ref: refs/heads/feature`n")
    Add-Lines (Get-TranscriptPath $e 'G4') @((New-AssistantLine -Sid 'G4' -Ts $T0 -MsgId 'g4' -Cwd $repo2 -Branch 'HEAD'))
    $s2 = New-LoadedStore $e; [void]$s2.Scan()
    Assert-Equal (ConvertTo-Plain ([CcDash.Analytics]::new($s2).Session('G4'))).branch 'feature' 'branch from HEAD file'
}

Test-Case 'diff: diffEnabled=false and UNC paths are skipped' {
    $c = [CcDash.Config]::FromJson('{"diffEnabled": false}')
    Assert-Equal $c.DiffEnabled $false 'config parsed'
    $e = New-TestEnv
    $s = New-LoadedStore $e
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.DiffForCwd('\\server\share\repo'))
    Assert-Equal $r.repo $false 'unc repo=false'
    Assert-True ($r.reason -like 'Network path*') "unc reason: $($r.reason)"
    # Off means off, also for the changes from the transcript and for a trusted folder.
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'off1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('+x'))) }))
    [void]$s.Scan()
    $e.Cfg.DiffEnabled = $false
    foreach ($trusted in $false, $true) {
        if ($trusted) { $e.Cfg.GitDiffFolders.Add('C:\work') }
        $r = ConvertTo-Plain ($an.Diff('S1'))
        Assert-True ($r.reason -like '*diffEnabled: false*') "off, trusted=$trusted : $($r.reason)"
        Assert-True ($null -eq $r.PSObject.Properties['files']) "no files, trusted=$trusted"
    }
}

Test-Case 'config: gitDiffFolders is empty by default, and covers a folder and the folders below it' {
    Assert-Equal ([CcDash.Config]::FromJson('{}').GitDiffFolders.Count) 0 'default'
    Assert-Equal ([CcDash.Config]::FromJson('{}').GitDiffAllowed('C:\work')) $false 'nothing is trusted by default'
    Assert-Equal @((Get-Content -Raw (Join-Path $RepoRoot 'config.json') | ConvertFrom-Json).gitDiffFolders).Count 0 'shared config'
    $c = [CcDash.Config]::FromJson('{"gitDiffFolders":["C:\\work\\alpha\\", "D:/repos", "relative", "", 5, null]}')
    Assert-Equal $c.GitDiffFolders.Count 2 'only full paths count'
    foreach ($yes in 'C:\work\alpha', 'c:\WORK\Alpha\', 'C:/work/alpha/sub', 'C:\work\beta\..\alpha\x', 'D:\repos\a\b') { Assert-Equal $c.GitDiffAllowed($yes) $true "covered: $yes" }
    foreach ($no in 'C:\work', 'C:\work\alphabet', 'C:\work\alpha\..\beta', 'D:\', 'alpha', '', $null) { Assert-Equal $c.GitDiffAllowed($no) $false "not covered: $no" }
    Assert-Equal ([CcDash.Config]::FromJson('{"gitDiffFolders":"C:\\work"}').GitDiffFolders.Count) 0 'not a list'
}

function Get-FailedEditLine([string]$Uuid, [long]$Ts, $Result) {
    New-UserLine -Uuid $Uuid -Ts $Ts -ToolUseResult $Result -Content @(@{ type = 'tool_result'; tool_use_id = 'toolu_x'; content = 'failed'; is_error = $true })
}
function Get-ChangedFile($Diff, [string]$Path) { @($Diff.files | Where-Object path -EQ $Path)[0] }

Test-Case 'changes: the files of a session come from its transcript, latest first, with the counts of the details' {
    $e = New-TestEnv
    $nb = '{"cells":[{"id":"c0","source":["keep"]},{"id":"c1","source":["import os\n","x = 1\n","print(x)"]}]}'
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'ch1'),
        (New-EditResultLine -Uuid 'ch-a' -Ts ($T0 + 1000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @(' far', ' near', '-old', '+new', ' after', ' far2'))) }),
        (New-EditResultLine -Uuid 'ch-n' -Ts ($T0 + 2000) -Result @{ notebook_path = 'D:\other\n.ipynb'; cell_id = 'c1'; edit_mode = 'replace'; new_source = "import os`nx = 2`nprint(x)"; original_file = $nb }),
        # A MultiEdit: two hunks.
        (New-EditResultLine -Uuid 'ch-m' -Ts ($T0 + 3000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-one', '+1')), (New-Patch @('+two'))) }),
        (New-EditResultLine -Uuid 'ch-w' -Ts ($T0 + 5000) -Result @{ type = 'create'; filePath = 'C:\work\alpha\b\new.txt'; content = "first`nsecond`n"; structuredPatch = @() }),
        # Not changes of this session: failed calls, and a line copied from another session.
        (Get-FailedEditLine 'ch-f1' ($T0 + 6000) 'Error: String to replace not found in file.'),
        (Get-FailedEditLine 'ch-f2' ($T0 + 6100) @{ filePath = 'C:\work\alpha\failed.txt'; structuredPatch = @((New-Patch @('+never'))) }),
        (New-EditResultLine -Sid 'OLD' -Uuid 'ch-o' -Ts ($T0 + 6200) -Result @{ filePath = 'C:\work\alpha\other.txt'; structuredPatch = @((New-Patch @('+theirs'))) })
    )
    Add-Lines (Get-SubagentPath $e 'S1') @((New-EditResultLine -Uuid 'ch-s' -Sid 'S1' -Side -Ts ($T0 + 7000) -Result @{ type = 'update'; filePath = 'C:\work\alpha\sub.txt'; structuredPatch = @((New-Patch @('-x', '+y'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal $r.source 'transcript' 'source'; Assert-Equal $r.reason $null 'no reason'
    Assert-Equal (@($r.files).path -join ' | ') 'sub.txt | b\new.txt | a.txt | D:\other\n.ipynb' 'order and paths'
    $r = ConvertTo-Plain ($an.Diff('S1', (@($r.files).id -join ',')))   # with all of them open
    $a = Get-ChangedFile $r 'a.txt'
    Assert-Equal @($a.hunks).Count 3 'a.txt hunks'; Assert-Equal $a.edits 2 'a.txt edits'
    Assert-Equal ($a.hunks[0].lines -join '|') ' near|-old|+new| after' 'one line of context'
    Assert-Equal ($a.hunks[2].lines -join '|') '+two' 'second hunk of the MultiEdit'
    Assert-Equal "$($a.add)/$($a.del)" '3/2' 'a.txt counts'; Assert-Equal $a.ts ($T0 + 3000) 'a.txt time'; Assert-Equal $a.tag $null 'an edit has no tag'
    $w = Get-ChangedFile $r 'b\new.txt'
    Assert-Equal ($w.hunks[0].lines -join '|') '+first|+second' 'a new file is all added lines'; Assert-Equal $w.tag 'new file' 'tag'
    Assert-Equal (Get-ChangedFile $r 'sub.txt').tag 'replaced' 'tag of a file that was there'
    $n = Get-ChangedFile $r 'D:\other\n.ipynb'
    Assert-Equal ($n.hunks[0].lines -join '|') ' import os|-x = 1|+x = 2| print(x)' 'equal lines of the cell are no change'
    $d = ConvertTo-Plain ($an.Session('S1'))
    Assert-Equal $r.fileTotal $d.filesEdited 'files as in the details'
    Assert-Equal $r.add $d.linesAdded 'added as in the details'; Assert-Equal $r.del $d.linesRemoved 'removed as in the details'
    Assert-Equal "$($r.add)/$($r.del)" '7/4' 'totals'; Assert-Equal @($r.files | Where-Object shortened).Count 0 'complete'
}
Test-Case 'changes: a session id with a path in it does not lead to other folders or to a share' {
    $e = New-TestEnv
    $sid = '..\C--work-beta\V1'; $share = '\\192.0.2.1\share'
    Add-Lines (Get-TranscriptPath $e 'evil') @((New-EditResultLine -Sid $sid -Uuid 'ev1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\own.txt'; structuredPatch = @((New-Patch @('+x'))) }))
    Add-Lines (Get-SubagentPath $e 'V1' 'agent-x' 'C--work-beta') @((New-EditResultLine -Sid 'V1' -Uuid 'ev2' -Side -Ts ($T0 + 1000) -Result @{ filePath = 'C:\work\beta\theirs.txt'; structuredPatch = @((New-Patch @('+y'))) }))
    Add-Lines (Get-TranscriptPath $e 'evil2') @((New-EditResultLine -Sid $share -Uuid 'ev3' -Ts $T0 -Cwd "$share\a~1" -Result @{ filePath = "$share\a~1\f.txt"; structuredPatch = @((New-Patch @('+z'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    # An edit that the store counts for another session is left out anyway. Without that entry, only the path decides.
    [void]$s.Events.Remove('ev2:e')
    Assert-Equal (@((ConvertTo-Plain ($an.Diff($sid))).files).path -join '|') 'own.txt' 'only its own transcript'
    $e.Cfg.GitDiffFolders.Add('C:\work')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = ConvertTo-Plain ($an.Diff($share))
    Assert-Equal @($r.files).Count 1 'the edit itself is listed'
    Assert-Equal $e.Cfg.GitDiffAllowed("$share\a~1") $false 'a share is no trusted folder'
    Assert-True ($sw.ElapsedMilliseconds -lt 2000) "no SMB attempt (took $($sw.ElapsedMilliseconds) ms)"
}
Test-Case 'changes: a line that cannot be read is skipped, and the rest is shown' {
    $e = New-TestEnv
    $bad = (New-EditResultLine -Uuid 'su1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\bad.txt'; structuredPatch = @((New-Patch @('+HALF'))) }).Replace('HALF', '\ud83d')
    Add-Lines (Get-TranscriptPath $e 'S1') @($bad, ($bad.Replace('su1', 'su2') -replace '.{20}$'),
        (New-EditResultLine -Uuid 'su3' -Ts ($T0 + 1000) -Result @{ filePath = 'C:\work\alpha\good.txt'; structuredPatch = @((New-Patch @('+x'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
    # Half a character pair costs only that character. A torn line cannot be read at all.
    Assert-Equal (@($r.files).path -join '|') 'good.txt|bad.txt' 'the good line, and the one with half a character pair'
    Assert-Equal (@($r.files)[1].hunks[0].lines -join '|') "+$([char]0xFFFD)" 'with a mark for the half'
    Assert-Equal @(Get-Ev $s 'e').Count 2 'the store counts the same'
}
Test-Case 'changes: each file names its folder as a project key, and secrets in paths are masked' {
    $e = New-TestEnv
    $paths = [ordered]@{
        'C:\work\alpha\..\Beta\up.txt' = 'c:\work\beta'; 'C:/work/Beta/./sub/s.txt' = 'c:\work\beta\sub'; '\\?\C:\work\beta\dev.txt' = 'c:\work\beta'; 'C:\top.txt' = 'c:\'
        'rel\r.txt' = 'c:\work\alpha\rel'; '\\host\share\d\..\..\..\u.txt' = '\\host\share'; '/c/work/x.txt' = $null; 'C:\work\token=hunter5\x.txt' = $null
        'C:/work/Beta/password=hunter8' = 'c:\work\beta'
        'C:\work\alpha\password=hunter6' = 'c:\work\alpha'; 'C:\work\alpha\password=hunter7' = 'c:\work\alpha'
    }
    $i = 0
    Add-Lines (Get-TranscriptPath $e 'S1') @(foreach ($p in $paths.Keys) { $i++; New-EditResultLine -Uuid "fo$i" -Ts ($T0 - $i * 1000) -Result @{ filePath = $p; structuredPatch = @((New-Patch @('+x'))) } })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $diff = [CcDash.Analytics]::new($s).Diff('S1')
    $files = @((ConvertTo-Plain $diff).files)
    Assert-Equal $files.Count $paths.Count 'all files'
    $i = 0
    foreach ($p in $paths.Keys) { Assert-Equal $files[$i].folder $paths[$p] "folder of $p"; $i++ }
    Assert-True ([CcDash.J]::ToJson($diff) -notmatch 'hunter') 'no secret in the answer'
    Assert-Equal $files[-1].path 'password=[redacted]' 'masked in the path'; Assert-Equal $files[-1].file 'C:\work\alpha\password=[redacted]' 'and in the full path'
    Assert-Equal @($files.id | Select-Object -Unique).Count $paths.Count 'files that look the same have ids of their own'
}
Test-Case 'changes: the page leaves out files of a hidden project, and counts only what it shows' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $code = [regex]::Match($js, '(?s)  function projectHidden\(key\).*?(?=  function showsReal\()').Value
    Assert-True ($code -like '*function maskChanges(d)*') 'the masking code was found'
    Assert-True ($js -match "path === '/api/diff'\) \{\s*if \(d\.source === 'transcript' && d\.files\) maskChanges\(d\);") 'every answer goes through it'
    $script = Join-Path (New-TempDir) 'mask.js'
    [IO.File]::WriteAllText($script, @"
function num(v) { return typeof v === 'number' && isFinite(v) ? v : 0; }
var privacy = {};
$code
function run(entry, total) {
  privacy = { R: entry };
  var d = { fileTotal: total, add: 100, del: 50, files: [
    { id: 'a', folder: 'c:\\work\\alpha', add: 1, del: 2 }, { id: 'b', folder: 'c:\\work\\beta', add: 4, del: 8 },
    { id: 'sub', folder: 'c:\\work\\beta\\sub', add: 16, del: 32 }, { id: 'near', folder: 'c:\\work\\beta2', add: 64, del: 128 }, { id: 'odd', folder: null, add: 1, del: 1 }] };
  maskChanges(d);
  return d.files.map(function (f) { return f.id; }).join(',') + ' ' + d.fileTotal + ' ' + d.add + '/' + d.del + ' ' + d.cut + ' ' + d.hidden;
}
var beta = { on: true, hideProject: true, projectKey: 'c:\\work\\beta' };
console.log(run(beta, 5));
console.log(run({ on: false, hideProject: true, projectKey: beta.projectKey }, 5));
console.log(run({ on: true, hideProject: false, projectKey: beta.projectKey }, 9));
console.log(run({ on: true, hideProject: true, projectKey: 'c:\\' }, 5));
"@, $Utf8)
    $out = @(node $script)
    Assert-Equal $LASTEXITCODE 0 'node ran'
    Assert-Equal $out[0] 'a,near 2 65/130 false true' 'files in the project and below it are left out, a neighbour is not'
    Assert-Equal $out[1] 'a,b,sub,near,odd 5 100/50 false false' 'incognito off'
    Assert-Equal $out[2] 'a,b,sub,near,odd 9 100/50 true false' 'project not hidden: the totals of the server stay'
    Assert-Equal $out[3] ' 0 0/0 false true' 'a drive as the project'
}
Test-Case 'changes: edits that a continued chat repeats are listed only for the session that made them' {
    $e = New-TestEnv
    $edit = { param($Sid, $Uuid, $Ts, $Name) New-EditResultLine -Sid $Sid -Uuid $Uuid -Ts $Ts -Result @{ filePath = "C:\work\alpha\$Name"; structuredPatch = @((New-Patch @('+x'))) } }
    Add-Lines (Get-TranscriptPath $e 'OE') @((& $edit 'OE' 'shared' $T0 'old.txt'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'NE') @((& $edit 'NE' 'shared' $T0 'old.txt'), (& $edit 'NE' 'fresh' ($T0 + 1000) 'new.txt'))
    [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    Assert-Equal (@((ConvertTo-Plain ($an.Diff('OE'))).files).path -join '|') 'old.txt' 'the owner'
    $r = ConvertTo-Plain ($an.Diff('NE'))
    Assert-Equal (@($r.files).path -join '|') 'new.txt' 'the continued chat'
    Assert-Equal $r.add (ConvertTo-Plain ($an.Session('NE'))).linesAdded 'as in the details'
}
Test-Case 'changes: secrets are masked, also in removed lines and over more lines, and no text goes into the store' {
    $e = New-TestEnv
    $begin = '-----BEGIN ' + 'PRIVATE KEY-----'; $end = '-----END ' + 'PRIVATE KEY-----'
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-EditResultLine -Uuid 'se1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.env'; structuredPatch = @((New-Patch @(' plain-context', '-DB_PASSWORD=hunter2', '+DB_PASSWORD=hunter3', '+plain-text'))) }),
        (New-EditResultLine -Uuid 'se2' -Ts ($T0 + 1000) -Result @{ type = 'create'; filePath = 'C:\work\alpha\k.pem'; content = "$begin`nmade-up-body-1`nmade-up-body-2`n$end`nafter`n" })
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
    Assert-Equal ((Get-ChangedFile $r 'a.env').hunks[0].lines -join '|') ' plain-context|-DB_PASSWORD=[redacted]|+DB_PASSWORD=[redacted]|+plain-text' 'values masked, signs kept'
    Assert-Equal ((Get-ChangedFile $r 'k.pem').hunks[0].lines -join '|') '+[redacted]|+after' 'the key is masked as a block'
    foreach ($f in [IO.Directory]::GetFiles($e.DataDir, '*', 'AllDirectories')) {
        Assert-True ([IO.File]::ReadAllText($f) -notmatch 'hunter|made-up-body|plain-') "no file text in $([IO.Path]::GetFileName($f))"
    }
}
Test-Case 'changes: a secret over more lines stays masked when old and new lines are mixed in it' {
    $e = New-TestEnv
    $old = "x = 1`npassword = `"OLDaaa1`nsame`nOLDaaa2`"`nend"; $new = "x = 1`npassword = `"NEWbbb1`nsame`nNEWbbb2`"`nend"
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'mx1'))
    Add-Lines (Get-SubagentPath $e 'S1') @((New-AssistantLine -Ts ($T0 + 1000) -MsgId 'mx2' -Side -Content @(
                (New-ToolUse 'mxt' 'Edit' @{ file_path = 'C:\work\alpha\a.txt'; old_string = $old; new_string = $new }),
                (New-ToolUse 'mxu' 'Edit' @{ file_path = 'C:\work\alpha\b.txt'; old_string = "a1`nsame`na2"; new_string = "b1`nsame`nb2" }))),
        (New-PlainResultLine -Uuid 'mxr' -Ts ($T0 + 2000) -ToolId 'mxt' -Text 'The file C:\work\alpha\a.txt has been updated successfully.'),
        (New-PlainResultLine -Uuid 'mxs' -Ts ($T0 + 1500) -ToolId 'mxu' -Text 'The file C:\work\alpha\b.txt has been updated successfully.'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
    $text = @($r.files[0].hunks | ForEach-Object { $_.lines }) -join "`n"
    Assert-True ($text -match '-password = .*redacted' -and $text -match '\+password = .*redacted') $text
    Assert-True ($text -notmatch 'aaa|bbb') "no part of a value: $text"
    Assert-Equal (@($r.files[1].hunks[0].lines) -join '|') '-a1|+b1| same|-a2|+b2' 'without a secret, the lines stay mixed'
}
Test-Case 'changes: the old and the new text are checked apart, so the end of an old value does not show a new one' {
    $key = '-----BEGIN ' + 'PRIVATE KEY-----'; $keyEnd = '-----END ' + 'PRIVATE KEY-----'
    $hunks = [ordered]@{
        'the value begins in a line that stays'  = @(' password = "first', '-OLDaaa1', '+NEWbbb1', ' same"', '-foo', '+bar')
        'one line of the value is new'           = @(' password = "first', '+NEWbbb1', ' same"', '-foo')
        'the line that ends the value changed'   = @(' password = "first', '-OLDaaa2"', '+NEWbbb2"', '-foo', '+bar')
        'the start and the end stay, not inside' = @(' x', ' password = "first', '-OLDaaa1', '+NEWbbb1', ' same', '-OLDaaa2"', '+NEWbbb2"', '-foo', '+bar', ' end')
        'the value ends below the hunk'          = @(' x', '-foo', '+bar', ' y', '-password = "OLDaaa1', '-OLDaaa2', '+password = "NEWbbb1', '+NEWbbb2', ' SAMccc')
        'only new lines, the end is below'       = @('-foo', ' x', '+password = "NEWbbb1', '+NEWbbb2', ' SAMccc')
        'no line break at the end of the file'   = @('-foo', ' password =', '-  OLDaaa1', '\ No newline at end of file', '+  NEWbbb1', '\ No newline at end of file')
        'a line that is secret in one text only' = @('-foo', ' x', '-password = "first', '+phrase = "first', ' SAMccc1', ' SAMccc2"', ' end')
        'a key block'                            = @(" $key", '-OLDaaa1', '+NEWbbb1', ' made-up-body', " $keyEnd", '-foo', '+bar')
    }
    foreach ($n in $hunks.Keys) {
        $e = New-TestEnv
        Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'sp1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch $hunks[$n])) }))
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        $text = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))).files[0].hunks | ForEach-Object { $_.lines }) -join "`n"
        Assert-True ($text -notmatch 'aaa|bbb|ccc' -and $text -match 'redacted') "${n}: $text"
        Assert-True ($text -match '(?m)^-foo$') "$n, the other change shows: $text"
    }
    # A value that took all changed lines: its first line shows, and only once.
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'sp3' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @(' x', ' password = "first', '-OLDaaa1', '+NEWbbb1', ' same"', ' end'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $hunks = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))).files[0].hunks)
    Assert-Equal (@($hunks | ForEach-Object { $_.lines }) -join '|') ' password = [redacted]' 'the change is in the value'
    # A secret in one line: the lines stay in their order, also with a line between them.
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'sp2' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-password = "OLDaaa1"', '+password = "NEWbbb1"', ' same', '-foo', '+bar'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $lines = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))).files[0].hunks[0].lines)
    Assert-Equal ($lines -join '|') '-password = [redacted]|+password = [redacted]| same|-foo|+bar' 'in their order'
}
Test-Case 'redact: a value in the line after a backtick' {
    $k = 'pass' + 'word'; $v = 'Zq9' * 3
    Assert-Equal ([CcDash.Analytics]::Redact("`$$k = ```n  '$v'`nsame")) "`$$k = ```n  [redacted]`nsame" 'the statement goes on in the next line'
    $text = [CcDash.Analytics]::Redact("$k = ```n$v`nmore $v`n```nsame")
    Assert-True (-not $text.Contains($v) -and $text.EndsWith("`nsame")) "a text between two backticks: $text"
}
Test-Case 'changes: long answers are shortened and say so, and the counts stay complete' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $lines = foreach ($i in 1..60) { New-EditResultLine -Uuid "lo$i" -Ts ($T0 + $i * 1000) -Result @{ type = 'create'; filePath = "C:\work\alpha\f$i.txt"; content = (1..100 | ForEach-Object { "line $_" }) -join "`n" } }
    Add-Lines $f $lines
    Add-Lines $f @((New-EditResultLine -Uuid 'lo-big' -Ts ($T0 + 100000) -Result @{ type = 'create'; filePath = 'C:\work\alpha\big.txt'; content = ('x' * 5000) + "`n" + ((1..4999 | ForEach-Object { "row $_" }) -join "`n") }))
    # Many small edits of one file: the latest ones stay.
    Add-Lines $f @(1..700 | ForEach-Object { New-EditResultLine -Uuid "sm$_" -Ts ($T0 + 200000 + $_) -Result @{ filePath = 'C:\work\alpha\small.txt'; structuredPatch = @((New-Patch @("+edit $_"))) } })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Diff('S1', (@((ConvertTo-Plain ($an.Diff('S1'))).files).id -join ',')))
    $none = @($r.files | Where-Object { -not @($_.hunks).Count })
    Assert-Equal $none.Count 34 'with all files open, those past the limit of the whole answer have no lines'
    Assert-Equal @($none | Where-Object { -not ($_.shortened -and $_.noRoom) }).Count 0 'and say so'
    Assert-Equal $r.fileTotal 62 'all files counted'; Assert-Equal @($r.files).Count 50 'file cap'
    Assert-Equal $r.add (6000 + 5000 + 700) 'all lines counted'
    $shown = 0; foreach ($x in $r.files) { foreach ($k in $x.hunks) { $shown += @($k.lines).Count } }
    Assert-Equal $shown 2000 'cap of the whole answer'
    $big = Get-ChangedFile $r 'big.txt'
    Assert-Equal @($big.hunks[0].lines).Count 300 'cap per file'; Assert-Equal $big.shortened $true 'big.txt says so'; Assert-Equal $big.add 5000 'big.txt count'
    Assert-True ($big.hunks[0].lines[0].Length -le 1001) 'long line cut'
    $small = Get-ChangedFile $r 'small.txt'
    Assert-Equal @($small.hunks).Count 300 'latest edits'; Assert-Equal $small.hunks[-1].lines[0] '+edit 700' 'the latest is last'; Assert-Equal $small.edits 700 'all edits counted'
    Assert-Equal (Get-ChangedFile $r 'f60.txt').shortened $false 'a file that fits is complete'
}
function Get-LineCount($File) { $n = 0; foreach ($k in $File.hunks) { $n += @($k.lines).Count }; $n }
function New-CreateLine([string]$Uuid, [long]$Ts, [string]$Name, [int]$Lines) {
    New-EditResultLine -Uuid $Uuid -Ts $Ts -Result @{ type = 'create'; filePath = "C:\work\alpha\$Name"; content = (1..$Lines | ForEach-Object { "row $_" }) -join "`n" }
}
Test-Case 'changes: only open files get lines and share the limit' {
    $e = New-TestEnv
    # f12 is the latest one. Each has more lines than one file may show.
    Add-Lines (Get-TranscriptPath $e 'S1') @(1..12 | ForEach-Object { New-CreateLine "op$_" ($T0 + $_ * 1000) "f$_.txt" 400 })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $counts = { param($r) (@($r.files) | Where-Object open | ForEach-Object { "$($_.path):$(Get-LineCount $_)" }) -join ' ' }
    $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal (& $counts $r) 'f12.txt:300 f11.txt:300 f10.txt:300' 'no list: the first files are open'
    $folded = @($r.files | Where-Object { -not $_.open })
    Assert-Equal $folded.Count 9 'the others are folded'
    Assert-Equal @($folded | Where-Object { @($_.hunks).Count -or $_.shortened -or $_.noRoom }).Count 0 'a folded file has no lines and no note'
    Assert-Equal "$($folded[-1].add)" '400' 'but its counts'
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    Assert-True ($js -match "var OPEN_FILES = $([CcDash.Analytics]::ChangesOpenFiles), WHOLE_FILES = $([CcDash.Analytics]::ChangesMaxWhole);") 'the page has the same numbers'
    $id = @{}; foreach ($f in $r.files) { $id[$f.path] = $f.id }

    $r = ConvertTo-Plain ($an.Diff('S1', "$($id['f1.txt']),$($id['f2.txt'])"))
    Assert-Equal (& $counts $r) 'f2.txt:300 f1.txt:300' 'files at the end of the list, when they are the open ones'
    $r = ConvertTo-Plain ($an.Diff('S1', ''))
    Assert-Equal (& $counts $r) '' 'an empty list: all folded'
    $r = ConvertTo-Plain ($an.Diff('S1', ((1..8 | ForEach-Object { $id["f$_.txt"] }) -join ',')))
    Assert-Equal (& $counts $r) 'f8.txt:300 f7.txt:300 f6.txt:300 f5.txt:300 f4.txt:300 f3.txt:300 f2.txt:200 f1.txt:0' 'the order of the list decides who gets the last lines'
    Assert-Equal (@($r.files | Where-Object noRoom).path -join ' ') 'f1.txt' 'the one with nothing says why'
    Assert-Equal $an.ChangesReads 1 'the transcript was read once for all of these'
}
# As if the list of changes was read 4.1 s ago: the next request then looks at the transcripts again.
function Set-ChangesOld($Analytics, [string]$Sid) {
    $list = Get-PrivateField (Get-PrivateField $Analytics '_changesCache')[$Sid] 'List'
    Set-PrivateField $list 'At' ((Get-PrivateField $list 'At') - 4100)
}
Test-Case 'changes: ids in a request are checked, and unknown ones do nothing' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-CreateLine 'id1' $T0 'a.txt' 3))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $good = (ConvertTo-Plain ($an.Diff('S1'))).files[0].id
    Assert-True ($good -cmatch '^[0-9A-F]{16}$') 'the form of an id'
    $other = '0123456789ABCDEF'
    $ids = { param($List, $Max = 50) ([CcDash.Analytics]::FileIds($List, $Max) | Sort-Object) -join ',' }
    Assert-True ($null -eq [CcDash.Analytics]::FileIds([NullString]::Value, 50)) 'no list'
    Assert-Equal (& $ids "$other,,$other,x,$($other.ToLower()),${other}0,..\$other,C:\work\alpha\a.txt,$other`n") $other 'only what looks like an id, once'
    Assert-Equal @([CcDash.Analytics]::FileIds(((1..6 | ForEach-Object { '{0:X16}' -f $_ }) -join ','), 5)).Count 0 'a list that is too long counts as empty'
    Assert-Equal @([CcDash.Analytics]::FileIds(((1..5 | ForEach-Object { '{0:X16}' -f $_ }) -join ','), 5)).Count 5 'one at the limit does not'
    foreach ($bad in $other, 'C:\work\alpha\a.txt', '..\..\a', ('A' * 100000)) {
        $r = ConvertTo-Plain ($an.Diff('S1', $bad, $bad))
        Assert-Equal "$(@($r.files).Count) $($r.files[0].open) $($r.files[0].all) $(Get-LineCount $r.files[0])" '1 False False 0' "ignored: $($bad.Substring(0, [Math]::Min(20, $bad.Length)))"
    }
    Assert-Equal $an.ChangesReads 1 'and no read for them'
    Assert-Equal (Get-LineCount (ConvertTo-Plain ($an.Diff('S1', "$other,$good"))).files[0]) 3 'the known one still counts'
}
Test-Case 'changes: a file shown whole has all its lines, outside the limits, up to a cap of its own' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $cap = [CcDash.Analytics]::ChangesMaxWholeLines
    Add-Lines $f @((New-CreateLine 'wh1' $T0 'huge.txt' ($cap + 500)))
    Add-Lines $f @(1..900 | ForEach-Object { New-EditResultLine -Uuid "wm$_" -Ts ($T0 + 1000 + $_) -Result @{ filePath = 'C:\work\alpha\many.txt'; structuredPatch = @((New-Patch @("+edit $_"))) } })
    # Enough other files to fill what the reader keeps, each with as much as one file can have. The older ones, which are not in
    # the list, lose their lines, and those in the list keep them.
    Add-Lines $f @(1..55 | ForEach-Object { New-CreateLine "wa$_" ($T0 - 10000 + $_) "a$_.txt" 700 })
    Add-Lines $f @(foreach ($n in 1..45) { foreach ($k in 0, 1) { New-CreateLine "wo$n-$k" ($T0 + 10000 + 2 * $n + $k) "o$n.txt" 599 } })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $id = @{}; foreach ($x in (ConvertTo-Plain ($an.Diff('S1'))).files) { $id[$x.path] = $x.id }
    $many = $id['many.txt']; $huge = $id['huge.txt']
    $r = ConvertTo-Plain ($an.Diff('S1', $many))
    $m = Get-ChangedFile $r 'many.txt'
    Assert-Equal "$(Get-LineCount $m) $($m.shortened) $($m.noRoom)" '300 True False' 'a file in the list always has its latest lines'

    $open = @((38..45 | ForEach-Object { $id["o$_.txt"] }) + $many + $huge) -join ','
    $r = ConvertTo-Plain ($an.Diff('S1', $open, "$many,$huge"))
    $m = Get-ChangedFile $r 'many.txt'; $h = Get-ChangedFile $r 'huge.txt'
    Assert-Equal "$(Get-LineCount $m) $($m.shortened) $($m.all)" '900 False True' 'all edits'
    Assert-Equal "$($m.hunks[0].lines[0]) $($m.hunks[-1].lines[0])" '+edit 1 +edit 900' 'oldest first'
    Assert-Equal "$(Get-LineCount $h) $($h.shortened) $($h.add)" "$cap True $($cap + 500)" 'the cap, and the file says so'
    Assert-Equal "$($h.cut) $($h.hunks[0].lines[0]) $($m.cut)" 'True +row 1 False' 'one edit larger than the cap: its first lines, and the file says that too'
    $rest = 0; foreach ($x in $r.files) { if (-not $x.all) { $rest += Get-LineCount $x } }
    Assert-Equal $rest 2000 'the other open files still have the whole limit'
    Assert-Equal $an.ChangesReads 2 'one more read, for both files'

    # A new edit of another file: the list is read again, the whole files are not. An edit of the file itself: both.
    [void]$an.Diff('S1', $many, "$many,$huge"); [void]$an.Diff('S1', $many, $many)
    Assert-Equal $an.ChangesReads 2 'cached'
    Add-Lines $f @((New-CreateLine 'wn1' ($T0 + 20000) 'next.txt' 2))
    Set-ChangesOld $an 'S1'
    $r = ConvertTo-Plain ($an.Diff('S1', $many, $many))
    Assert-Equal "$($r.files[0].path) $(Get-LineCount (Get-ChangedFile $r 'many.txt')) $($an.ChangesReads)" 'next.txt 900 3' 'another file changed'
    Add-Lines $f @((New-EditResultLine -Uuid 'wn2' -Ts ($T0 + 21000) -Result @{ filePath = 'C:\work\alpha\many.txt'; structuredPatch = @((New-Patch @('+edit 901'))) }))
    Set-ChangesOld $an 'S1'
    $r = ConvertTo-Plain ($an.Diff('S1', $many, $many))
    Assert-Equal "$($r.files[0].hunks[-1].lines[0]) $(Get-LineCount $r.files[0]) $($an.ChangesReads)" '+edit 901 901 5' 'the file itself changed'
    # Whole for one request changes nothing for the next one.
    $m = Get-ChangedFile (ConvertTo-Plain ($an.Diff('S1', $many))) 'many.txt'
    Assert-Equal "$($m.all) $($m.shortened)" 'False True' 'latest lines again'
    Assert-True ((Get-LineCount $m) -le 300) 'with the limit per file'
}
Test-Case 'changes: secrets are masked and long lines cut in a file shown whole' {
    $e = New-TestEnv
    $begin = '-----BEGIN ' + 'PRIVATE KEY-----'; $end = '-----END ' + 'PRIVATE KEY-----'
    $text = @('DB_PASSWORD=hunter2'; 1..700 | ForEach-Object { "row $_" }; 'x' * 5000; $begin; 1..50 | ForEach-Object { "made-up-body-$_" }; $end; 'DB_PASSWORD=hunter3'; 'after') -join "`n"
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'wk1' -Ts $T0 -Result @{ type = 'create'; filePath = 'C:\work\alpha\k.txt'; content = $text }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $id = (ConvertTo-Plain ($an.Diff('S1'))).files[0].id
    $diff = $an.Diff('S1', $id, $id)
    $lines = @((ConvertTo-Plain $diff).files[0].hunks[0].lines)
    Assert-Equal "$($lines[0]) $($lines[1])" '+DB_PASSWORD=[redacted] +row 1' 'the first line'
    Assert-Equal $lines[701].Length 1001 'long line cut'
    Assert-Equal ($lines[702..704] -join '|') '+[redacted]|+DB_PASSWORD=[redacted]|+after' 'the last lines'
    Assert-True ([CcDash.J]::ToJson($diff) -notmatch 'hunter|made-up-body') 'no secret in the answer'
}
Test-Case 'changes: a secret over the border of two checked parts stays masked' {
    $begin = '-----BEGIN ' + 'PRIVATE KEY-----'; $end = '-----END ' + 'PRIVATE KEY-----'
    $body = { param($n) 1..$n | ForEach-Object { "made-up-body-$_" } }
    $name = 'DB_PASS' + 'WORD'
    # A part has 600 lines. Each value starts before a border, and ends at it, after it, or some parts later.
    $cases = [ordered]@{
        'key, 40 lines'       = @($begin) + (& $body 40) + $end
        'key, 1900 lines'     = @($begin) + (& $body 1900) + $end
        'double quotes'       = @("$name = `"first made-up-body") + (& $body 40) + 'made-up-body last";'
        'double quotes, long' = @("$name = `"first made-up-body") + (& $body 1500) + 'say \"made-up-body\" last"'
        'single quotes'       = @("$name = 'first made-up-body") + (& $body 700) + "made-up-body last'"
        'escaped quotes'      = @("$name = \`"first made-up-body") + (& $body 700) + 'made-up-body last\"'
        'flag'                = @("tool --pass" + "word `"first made-up-body") + (& $body 40) + 'made-up-body last"'
        'value on next line'  = @("$name =", 'made-up-body')
    }
    foreach ($c in $cases.Keys) {
        foreach ($rows in 560, 580, 597, 598, 599, 600) {
            $e = New-TestEnv
            $text = @(1..$rows | ForEach-Object { "row $_" }) + $cases[$c] + 'after' + @(1..700 | ForEach-Object { "end $_" }) + "$name=made-up-body" + 'last'
            Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'bd1' -Ts $T0 -Result @{ type = 'create'; filePath = 'C:\work\alpha\k.txt'; content = $text -join "`n" }))
            $s = New-LoadedStore $e; [void]$s.Scan($null)
            $an = [CcDash.Analytics]::new($s)
            $id = (ConvertTo-Plain ($an.Diff('S1'))).files[0].id
            $row = (ConvertTo-Plain ($an.Diff('S1', $id, $id))).files[0]
            $lines = @($row.hunks[0].lines)
            Assert-True (($lines -join "`n") -notmatch 'made-up') "${c} after ${rows}: no part of it"
            Assert-Equal "$($row.notChecked) $($row.shortened) $($lines[$rows - 1])" "False False +row $rows" "${c} after ${rows}: the lines before"
            $at = [Array]::IndexOf([string[]]$lines, '+after')
            Assert-True ($at -gt $rows -and $at -le $rows + 2) "${c} after ${rows}: one or two lines for the value, not $($at - $rows)"
            Assert-Equal ($lines[$at..($at + 1)] + $lines[-3..-1] -join '|') "+after|+end 1|+end 700|+$name=[redacted]|+last" "${c} after ${rows}: the lines after"
        }
    }
    # A list or a statement that is open at the border: every line stays, and no value shows.
    $items = @(1..98 | ForEach-Object { '  "made-up-value",' })
    $open = [ordered]@{
        'list'      = @("$name = [") + $items + '  "made-up-value",' + '  "made-up-value",' + ']'
        'nested'    = @("$name = {") + '"a": [' + $items[1..97] + '],' + '"b": ["made-up-value"],' + '}'
        'statement' = @("$name = `"a`" +") + @(1..99 | ForEach-Object { '"made-up-value" +' }) + ' "made-up-value"' + ']'
    }
    foreach ($kind in $open.Keys) { foreach ($rows in 560, 580, 599) {
        $e = New-TestEnv
        $body2 = @($open[$kind])
        $text = @(1..$rows | ForEach-Object { "row $_" }) + $body2 + @(1..300 | ForEach-Object { "it's $_" })
        Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'bl1' -Ts $T0 -Result @{ type = 'create'; filePath = 'C:\work\alpha\k.txt'; content = $text -join "`n" }))
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        $an = [CcDash.Analytics]::new($s)
        $id = (ConvertTo-Plain ($an.Diff('S1'))).files[0].id
        $row = (ConvertTo-Plain ($an.Diff('S1', $id, $id))).files[0]
        $lines = @($row.hunks[0].lines)
        Assert-True (($lines -join "`n") -notmatch 'made-up') "$kind after ${rows}: no value"
        Assert-Equal "$($row.notChecked) $($lines.Count) $($lines[-300]) $($lines[-1])" "False $($text.Count) +it's 1 +it's 300" "$kind after ${rows}: every line is there"
    } }
    # The same as one check of the whole text, also for a key with no end and a quote that never closes.
    foreach ($open in @(@($begin) + (& $body 900)), @("$name = `"never closed") + (& $body 900)) {
        $e = New-TestEnv
        $text = @(1..590 | ForEach-Object { "row $_" }) + $open
        Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'bo1' -Ts $T0 -Result @{ type = 'create'; filePath = 'C:\work\alpha\k.txt'; content = $text -join "`n" }))
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        $an = [CcDash.Analytics]::new($s)
        $id = (ConvertTo-Plain ($an.Diff('S1'))).files[0].id
        $lines = @((ConvertTo-Plain ($an.Diff('S1', $id, $id))).files[0].hunks[0].lines) | ForEach-Object { $_.Substring(1) }
        Assert-Equal ($lines -join "`n") ([CcDash.Analytics]::Redact($text -join "`n")) 'no end'
    }
}
Test-Case 'changes: a file with very many keys is checked in parts, and one check that fails is not kept' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    # More keys than one check takes.
    $many = (1..15000 | ForEach-Object { 'a=1 b=2 c=3 d=4 e=5 f=6 g=7 h=8' }) -join "`n"
    Add-Lines $f @(
        (New-EditResultLine -Uuid 'mk1' -Ts $T0 -Result @{ type = 'create'; filePath = 'C:\work\alpha\keys.txt'; content = $many }),
        (New-CreateLine 'mk2' ($T0 + 1000) 'slow.txt' 1500))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $id = @{}; foreach ($x in (ConvertTo-Plain ($an.Diff('S1', ''))).files) { $id[$x.path] = $x.id }
    $k = Get-ChangedFile (ConvertTo-Plain ($an.Diff('S1', '', $id['keys.txt']))) 'keys.txt'
    Assert-Equal "$(Get-LineCount $k) $($k.shortened) $($k.notChecked)" '15000 False False' 'all lines'

    $real = [CcDash.Analytics]::RedactChange
    $hidden = '[hidden: text too large to check for secrets]'
    try {
        [CcDash.Analytics]::RedactChange = [Func[string, string]] { param($t) if ($t -match 'row (700|100)\n') { $hidden } else { [CcDash.Analytics]::Redact($t) } }
        $r = ConvertTo-Plain ($an.Diff('S1', $id['slow.txt'], $id['slow.txt'])); $x = $r.files[0]
        Assert-Equal "$($x.notChecked) $(Get-LineCount $x) $($x.hunks[-1].lines[-1])" "True 1  $hidden" 'nothing after a part that was not checked'
        Assert-True ($null -eq $r.version) 'the page must not keep it'
        [CcDash.Analytics]::RedactChange = [Func[string, string]] { param($t) if ($t -match 'row 700\n') { $hidden } else { [CcDash.Analytics]::Redact($t) } }
        $x = (ConvertTo-Plain ($an.Diff('S1', $id['slow.txt'], $id['slow.txt']))).files[0]
        Assert-Equal "$($x.notChecked) $(Get-LineCount $x) $($x.hunks[-1].lines[-1])" "True 601  $hidden" 'the parts before it are there'
        [CcDash.Analytics]::RedactChange = [Func[string, string]] { $hidden }
        $r = ConvertTo-Plain ($an.Diff('S1', $id['slow.txt']))
        Assert-Equal "$($r.files[0].notChecked) $(Get-LineCount $r.files[0]) $($null -eq $r.version)" 'True 1 True' 'also for the latest lines'
    }
    finally { [CcDash.Analytics]::RedactChange = $real }
    $r = ConvertTo-Plain ($an.Diff('S1', $id['slow.txt'], $id['slow.txt'])); $x = $r.files[0]
    Assert-Equal "$($x.notChecked) $(Get-LineCount $x) $([bool]$r.version)" 'False 1500 True' 'the next request has all of it'
    $x = (ConvertTo-Plain ($an.Diff('S1', $id['slow.txt']))).files[0]
    Assert-Equal "$($x.notChecked) $(Get-LineCount $x) $($x.cut)" 'False 300 True' 'and the latest lines'
}
Test-Case 'changes: an answer that the page has already is not sent again' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-CreateLine 'vs1' $T0 'a.txt' 3), (New-CreateLine 'vs2' ($T0 + 1000) 'b.txt' 3))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $none = [NullString]::Value
    $first = ConvertTo-Plain ($an.Diff('S1')); $a, $b = $first.files.id
    $r = ConvertTo-Plain ($an.Diff('S1', $none, $none, $first.version))
    Assert-Equal "$($r.unchanged) $($r.source) $($r.version -ceq $first.version) $($null -eq $r.PSObject.Properties['files'])" 'True transcript True True' 'the same request: no files'
    $two = ConvertTo-Plain ($an.Diff('S1', "$a,$b"))
    Assert-True ((ConvertTo-Plain ($an.Diff('S1', "$b,$a", $none, $two.version))).unchanged) 'the order of the ids does not count'
    # Another set, a whole file, and a version that is none: the whole answer.
    foreach ($x in @($a, $none, $two.version), @("$a,$b", $a, $two.version), @("$a,$b", $none, 'x'), @("$a,$b", $none, ''), @($none, $none, $two.version)) {
        $r = ConvertTo-Plain ($an.Diff('S1', $x[0], $x[1], $x[2]))
        Assert-Equal "$(@($r.files).Count) $($null -eq $r.PSObject.Properties['unchanged'])" '2 True' "not the same: $($x -join ' / ')"
    }
    $reads = $an.ChangesReads
    $whole = ConvertTo-Plain ($an.Diff('S1', $a, $a)); [void]$an.Diff('S1', $a, $a, $whole.version)
    Assert-Equal $an.ChangesReads $reads 'no read to find out'
    Set-ChangesOld $an 'S1'
    Assert-True ((ConvertTo-Plain ($an.Diff('S1', "$a,$b", $none, $two.version))).unchanged) 'a transcript that did not grow'
    Add-Lines $f @((New-CreateLine 'vs3' ($T0 + 2000) 'b.txt' 4))
    Set-ChangesOld $an 'S1'
    $r = ConvertTo-Plain ($an.Diff('S1', "$a,$b", $none, $two.version))
    Assert-Equal "$($r.files[0].edits) $($r.version -cne $two.version)" '2 True' 'a new edit'
}
Test-Case 'changes: the age of what is kept is counted on a clock that only goes forward' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-CreateLine 'mc1' $T0 'a.txt' 3))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $none = [NullString]::Value
    # The time is given, as for the feed: nothing here reads the system clock, so setting that back keeps no old list.
    $tick = 5000000L
    $first = ConvertTo-Plain ($an.Diff('S1', $none, $none, $none, $tick))
    Add-Lines $f @((New-CreateLine 'mc2' ($T0 + 1000) 'b.txt' 3))
    Assert-True ((ConvertTo-Plain ($an.Diff('S1', $none, $none, $first.version, $tick + 3999))).unchanged) 'just before 4 s: the list is kept'
    $r = ConvertTo-Plain ($an.Diff('S1', $none, $none, $first.version, $tick + 4000))
    Assert-Equal @($r.files).Count 2 'after 4 s the transcript is looked at again'
    $idle = [CcDash.Analytics]::ChangesIdleMs
    Assert-Equal $an.TrimChanges($tick + 4000 + $idle - 1) '1 0' 'kept for ten minutes after the last request'
    Assert-Equal $an.TrimChanges($tick + 4000 + $idle) '0 0' 'then dropped'
    $code = Get-Content -Raw (Join-Path $RepoRoot 'src\Analytics.cs')
    $from = $code.IndexOf('// ---------- /api/diff ----------'); $to = $code.IndexOf('static readonly Regex PlainSid')
    Assert-True ($from -gt 0 -and $to -gt $from) 'fixture: the code of the caches'
    Assert-True ($code.Substring($from, $to - $from) -notmatch '\bNow\(\)') 'the caches do not read the system clock'
}
Test-Case 'changes: long lines count too: a whole file and an answer have a limit of characters' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $text = { param($n) (1..$n | ForEach-Object { "$_ " + 'x' * 990 }) -join "`n" }
    Add-Lines $f @(foreach ($n in 1..4) { New-EditResultLine -Uuid "lc$n" -Ts ($T0 + $n) -Result @{ type = 'create'; filePath = "C:\work\alpha\w$n.txt"; content = & $text 2500 } })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $ids = (ConvertTo-Plain ($an.Diff('S1', ''))).files.id -join ','
    $r = ConvertTo-Plain ($an.Diff('S1', '', $ids))
    $size = { param($x) $c = 0; foreach ($k in $x.hunks) { foreach ($l in $k.lines) { $c += $l.Length } }; $c }
    $sizes = @($r.files | ForEach-Object { & $size $_ })
    Assert-True ($sizes[0] -le 2e6 -and $sizes[0] -gt 1.99e6 -and $sizes[1] -eq $sizes[0]) "the limit of one file: $sizes"
    Assert-True ($sizes[2] -gt 0.9e6 -and ($sizes | Measure-Object -Sum).Sum -le 5e6) "the limit of the answer: $sizes"
    Assert-Equal "$($r.files.shortened) $($r.files.cut)" 'True True True True True True True False' 'each says so'
    Assert-Equal "$(Get-LineCount $r.files[3])" '0' 'the last one has no room'
    # The latest lines of a file: what the reader keeps has a limit of characters.
    $x = (ConvertTo-Plain ($an.Diff('S1', $r.files[0].id))).files[0]
    Assert-Equal "$(Get-LineCount $x) $($x.shortened) $($x.cut) $($x.noRoom)" '201 True True False' '200,000 characters'
}
Test-Case 'changes: the caches drop what is not used, and requests at the same time read once' {
    $e = New-TestEnv
    foreach ($n in 1..8) {
        Add-Lines (Get-TranscriptPath $e "C$n") @(foreach ($k in 1..9) { New-EditResultLine -Sid "C$n" -Uuid "cc$n-$k" -Ts ($T0 + $k) -Result @{ type = 'create'; filePath = "C:\work\alpha\f$k.txt"; content = 'x' } })
    }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $ids = (ConvertTo-Plain ($an.Diff('C1', ''))).files.id
    $reads = { param([scriptblock]$Do) $before = $an.ChangesReads; & $Do; $an.ChangesReads - $before }
    # Three pages with other whole files of one session: each is read once.
    $sets = ($ids[0..4] -join ','), ($ids[4..8] -join ','), ($ids[2..6] -join ',')
    Assert-Equal (& $reads { foreach ($round in 1..3) { foreach ($x in $sets) { [void]$an.Diff('C1', '', $x) } } }) 2 'the third set is there already'
    # Six sessions stay. The least recently used one goes, not all.
    foreach ($n in 2..6) { [void]$an.Diff("C$n", '') }
    Assert-Equal (& $reads { [void]$an.Diff('C1', '') }) 0 'six fit'
    [void]$an.Diff('C7', '')
    Assert-Equal (& $reads { foreach ($n in 1, 3, 4, 5, 6, 7) { [void]$an.Diff("C$n", '') } }) 0 'all but the oldest are there'
    Assert-Equal (& $reads { [void]$an.Diff('C2', '') }) 1 'the oldest one went'
    # Not used for ten minutes: gone, with no request.
    [void]$an.Diff('C1', '', $sets[0])
    $now = [Environment]::TickCount64   # the clock of the caches
    Assert-Equal $an.TrimChanges($now + [CcDash.Analytics]::ChangesIdleMs - 60000) '6 5' 'not yet'
    Assert-Equal $an.TrimChanges($now + [CcDash.Analytics]::ChangesIdleMs + 60000) '0 0' 'all text is gone'

    $t = $an.FindChanges('C8'); $all = $ids[0..4] -join ','
    $start = [Threading.ManualResetEventSlim]::new($false)
    Assert-Equal (& $reads {
            $jobs = 1..6 | ForEach-Object { $ps = [PowerShell]::Create().AddScript({ param($an, $t, $all, $start) $start.Wait(); [void]$an.Changes($t, '', $all) }).AddArgument($an).AddArgument($t).AddArgument($all).AddArgument($start); @{ ps = $ps; wait = $ps.BeginInvoke() } }
            $start.Set()
            foreach ($j in $jobs) { [void]$j.ps.EndInvoke($j.wait); Assert-Equal $j.ps.Streams.Error.Count 0 'no error'; $j.ps.Dispose() }
        }) 2 'one read for the list and one for the whole files'
}
Test-Case 'changes: the page asks for the lines of open files, and shows loading, notes and whole files' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $dom = [regex]::Match($js, '(?s)  function h\(tag, props\).*?(?=  function setClass\()').Value -replace '(?s)  function s\(tag, attrs\).*?(?=  function applyProps\()'
    $poller = [regex]::Match($js, '(?s)  var pollers = \[\];.*?(?=  // ---------- view switching)').Value
    $panel = [regex]::Match($js, '(?s)  // ----- changes of a session:.*?(?=  function renderDiff\()').Value
    Assert-True ($dom -and $poller -and $panel -like '*function renderChanges(d, sid)*') 'the page code was found'
    $script = Join-Path (New-TempDir) 'panel.js'
    [IO.File]::WriteAllText($script, @"
var assert = require('assert');
// ----- a small page -----
function El(tag) { this.tagName = tag.toUpperCase(); this.kids = []; this.attrs = {}; this.on = {}; this.className = ''; this.scrollTop = 0; this.style = {}; }
El.prototype = {
  get firstChild() { return this.kids[0] || null; },
  get textContent() { return this.kids.map(function (k) { return typeof k === 'string' ? k : k.textContent; }).join(''); },
  set textContent(t) { this.kids = [t]; },
  get open() { return 'open' in this.attrs; },
  appendChild: function (c) { var me = this; if (c.tagName === '#FRAG') { c.kids.forEach(function (k) { k.parentNode = me; }); this.kids = this.kids.concat(c.kids); } else { if (c.parentNode) c.parentNode.removeChild(c); if (c instanceof El) c.parentNode = this; this.kids.push(c); } return c; },
  removeChild: function (c) { this.kids.splice(this.kids.indexOf(c), 1); c.parentNode = null; if (c instanceof El && c.contains(document.activeElement)) document.activeElement = null; },
  setAttribute: function (k, v) { this.attrs[k] = v; }, getAttribute: function (k) { return k in this.attrs ? this.attrs[k] : null; },
  hasAttribute: function (k) { return k in this.attrs; }, removeAttribute: function (k) { delete this.attrs[k]; },
  addEventListener: function (n, f) { this.on[n] = f; },
  contains: function (e) { return e === this || this.kids.some(function (k) { return k instanceof El && k.contains(e); }); },
  querySelectorAll: function (c) { var out = []; this.kids.forEach(function (k) { if (k instanceof El) { if ((' ' + k.className + ' ').indexOf(' ' + c.slice(1) + ' ') >= 0) out.push(k); out = out.concat(k.querySelectorAll(c)); } }); return out; },
  querySelector: function (c) { return this.querySelectorAll(c)[0] || null; },
  focus: function () { document.activeElement = this; },
  // As a browser does it: the handler first, then the fold.
  click: function () { this.focus(); this.on.click(); }
};
var els = {}, document = { activeElement: null, createElement: function (t) { return new El(t); }, createTextNode: function (t) { return t; }, createDocumentFragment: function () { return new El('#frag'); } };
function `$(id) { return els[id] || (els[id] = new El('div')); }
function num(v) { return typeof v === 'number' ? v : 0; }
function fmtInt(v) { return String(v); }
function dayKey() { return 'day'; }
function hhmm() { return '10:00'; }
function nowMs() { return 1; }
function shortPath(p) { return p; }
var authFailed = false, lastLive = null, sid = 'S 1';
function liveActive() { return true; }
function effectiveSid() { return sid; }
var row = null;
function findSession() { return row; }
function rowHidden() { return false; }
function setTimeout() { return 0; }   // no poll by itself: the test says when
function clearTimeout() { }
var asked = [];
function getJson(url) { return new Promise(function (ok, fail) { asked.push({ url: url, ok: ok, fail: fail }); }); }
function renderDiff(d, s) { renderChanges(d, s); }
$dom
$poller
$panel
// ----- a server with files a to e; "limit" is how many open files get lines -----
var names = ['a', 'b', 'c', 'd', 'e'], limit = 9, version = null, edits = 1;
function answer(url) {
  var q = {}; url.split('?')[1].split('&').forEach(function (p) { var i = p.indexOf('='); q[p.slice(0, i)] = p.slice(i + 1); });
  var open = 'open' in q ? q.open.split(',') : names.slice(0, 3), all = (q.all || '').split(','), left = limit;
  var now = version && version + '/' + url.split('&v=')[0];
  if (now && q.v === encodeURIComponent(now)) return { source: 'transcript', unchanged: true, version: now };
  return { source: 'transcript', version: now, fileTotal: names.length, add: 1, del: 0, files: names.map(function (n) {
    var whole = all.indexOf(n) >= 0, isOpen = whole || open.indexOf(n) >= 0, room = whole || (isOpen && left-- > 0);
    return { id: n, path: n + '.txt', file: n, add: 1, del: 0, edits: n === 'a' ? edits : 1, ts: 1, tag: null, open: isOpen, all: whole, noRoom: isOpen && !room, shortened: isOpen && !(whole && n !== 'e'),
      hunks: room ? [{ ts: 1, lines: whole ? ['+' + n + ' old', '+' + n + ' new'] : ['+' + n + ' new'] }] : [] };
  }) };
}
function tick() { return new Promise(function (ok) { setImmediate(ok); }); }
async function reply() { var r = asked.shift(); r.ok(answer(r.url)); await tick(); return r.url; }
function box(n) { return `$('diff-body').querySelectorAll('.ch-file').filter(function (b) { return b.firstChild.attrs['data-file'] === n; })[0]; }
function code(n) { return box(n).querySelector('.ch-code').textContent; }
function toggle(n) { var b = box(n); b.firstChild.click(); if (b.open) delete b.attrs.open; else b.attrs.open = ''; }
function openOnes() { return `$('diff-body').querySelectorAll('.ch-file').filter(function (b) { return b.open; }).map(function (b) { return b.firstChild.attrs['data-file']; }).join(''); }
var base = '/api/diff?sid=S%201';

(async function () {
  // The first request names no files. The answer opens the first three, and needs no second request.
  diffPoller.kick();
  assert.strictEqual(await reply(), base);
  assert.strictEqual(openOnes(), 'abc');
  assert.strictEqual(asked.length, 0, 'no request without a reason');
  assert.ok(/a new/.test(code('a')) && code('d') === '', 'a folded file has no lines on the page and no note');
  assert.strictEqual(diffUrl('S 1'), base + '&open=a,b,c');
  assert.strictEqual(diffUrl('other'), '/api/diff?sid=other', 'the files of one session are not named for another');

  // Open: at once a request, and "Loading" until it is there. Place and focus stay.
  `$('diff-body').scrollTop = 70;
  toggle('d');
  assert.strictEqual(code('d'), 'Loading…');
  assert.strictEqual(asked.length, 1);
  assert.strictEqual(await reply(), base + '&open=a,b,c,d');
  assert.ok(/d new/.test(code('d')));
  assert.ok(`$('diff-body').scrollTop === 70 && document.activeElement === box('d').firstChild, 'scroll place and focus');

  // Fold: the lines go at once, and the server hears of it.
  toggle('a');
  assert.strictEqual(code('a'), '');
  assert.strictEqual(await reply(), base + '&open=b,c,d');
  assert.ok(openOnes() === 'bcd' && code('a') === '');

  // An answer for an older set does not replace what is there: the new request follows by itself.
  diffPoller.kick();
  toggle('e');
  var before = box('b');
  assert.strictEqual(await reply(), base + '&open=b,c,d');
  assert.ok(box('b') === before && code('e') === 'Loading…', 'the old answer was not drawn');
  assert.strictEqual(await reply(), base + '&open=b,c,d,e');
  assert.ok(/e new/.test(code('e')));
  // Fold and open again before an answer: the lines come back, though the answer is the same as the last one drawn.
  toggle('e'); toggle('e');
  assert.strictEqual(code('e'), 'Loading…');
  await reply(); while (asked.length) await reply();
  assert.ok(/e new/.test(code('e')));
  // A poll with nothing new draws nothing.
  before = box('b'); diffPoller.kick(); await reply();
  assert.ok(box('b') === before && !asked.length);

  // All lines of one file. The focus stays on the button.
  assert.ok(/^Shortened: only the latest changes/.test(code('c')));
  var more = box('c').querySelector('.ch-more');
  assert.strictEqual(more.textContent, 'Show all lines');
  more.click(); more.click();
  assert.strictEqual(more.textContent, 'Loading…');
  assert.strictEqual(asked.length, 1, 'a second click does nothing');
  assert.strictEqual(await reply(), base + '&open=b,c,d,e&all=c');
  assert.ok(/^All changes of this file are shown\. Show fewer lines/.test(code('c')) && /c old/.test(code('c')));
  assert.strictEqual(document.activeElement, box('c').querySelector('.ch-more'));
  box('e').querySelector('.ch-more').click(); await reply();
  assert.ok(/^Shortened: only the latest 2 lines of this file/.test(code('e')), 'even all lines can be cut');
  // Back with the button, and back by folding.
  box('c').querySelector('.ch-more').click();
  assert.strictEqual(await reply(), base + '&open=b,c,d,e&all=e');
  assert.ok(!/c old/.test(code('c')));
  toggle('e'); await reply(); toggle('e');
  assert.strictEqual(await reply(), base + '&open=b,c,d,e');

  // No room: the note says what to do. Folding another file gives it the lines.
  limit = 3; diffPoller.kick(); await reply();
  assert.strictEqual(code('e'), 'Not shown: the open files are at the limit of lines. Fold another file, or use "Show all lines". Show all lines');
  assert.strictEqual(asked.length, 0, 'the same request again would not help');
  toggle('b'); await reply();
  assert.ok(/e new/.test(code('e')));
  assert.ok(/too many changes/.test(changeNote({ shortened: true, open: true, hunks: [] }).text), 'lines that the reader did not keep');

  // A file that is new at the top starts open, so its lines follow at once. One that left the list is not named any more.
  limit = 9; names = ['n', 'a', 'b', 'c', 'd']; diffPoller.kick();
  assert.strictEqual(await reply(), base + '&open=c,d,e');
  assert.strictEqual(code('n'), 'Loading…');
  assert.strictEqual(await reply(), base + '&open=n,c,d');
  assert.ok(/n new/.test(code('n')) && !asked.length);

  // Past the limit of whole files, the oldest choice goes back.
  'nabcdx'.split('').forEach(function (n) { showWhole(n, true); });
  assert.strictEqual(changeFolds.all.join(''), 'abcdx');

  // Another session starts afresh, and a late answer for the first one is dropped.
  asked = []; diffPoller.busy = false; diffPoller.again = false;
  diffPoller.kick(); sid = 'S2'; diffPoller.kick();
  before = box('n'); await reply();
  assert.strictEqual(box('n'), before);
  names = ['a', 'b', 'c', 'd'];
  assert.strictEqual(await reply(), '/api/diff?sid=S2');
  assert.ok(openOnes() === 'abc' && !changeFolds.all.length);

  // What the notes say.
  function note(f) { f.open = true; f.hunks = f.hunks || [{ lines: ['+x', '+y'] }]; return changeNote(f); }
  assert.ok(/only the first 2 lines of the latest change/.test(note({ all: true, shortened: true, cut: true }).text));
  assert.ok(/only the first 2 lines of the latest change/.test(note({ shortened: true, cut: true }).text));
  assert.ok(/^Not shown: the files with all lines/.test(note({ all: true, shortened: true, hunks: [] }).text));
  var part = note({ all: true, notChecked: true });
  assert.ok(/^A part of this file could not be checked/.test(part.text) && part.warn && !/All changes/.test(part.text));
  assert.strictEqual(note({ notChecked: true }).button, null);
  assert.strictEqual(note({}), null);

  // The page names the version that it shows. "Nothing new" draws nothing.
  base = '/api/diff?sid=S2'; version = 'v1';
  function held(u) { return u + '&v=' + encodeURIComponent('v1/' + u); }
  var abc = base + '&open=a,b,c';
  diffPoller.kick(); assert.strictEqual(await reply(), abc);
  before = box('b'); var boxB = before;
  diffPoller.kick(); assert.strictEqual(await reply(), held(abc));
  assert.ok(box('b') === before && /b new/.test(code('b')) && !asked.length);
  // Folded and opened again: the lines are gone, so it asks for all of it.
  toggle('b'); toggle('b');
  assert.strictEqual(await reply(), base + '&open=a,c'); assert.strictEqual(await reply(), abc);
  assert.ok(/b new/.test(code('b')) && !asked.length);
  // A new name in the heading: also all of it. And when it comes while the page waits, at once after the answer.
  row = { name: 'Tidy' }; diffPoller.kick(); assert.strictEqual(await reply(), abc);
  assert.ok(/Tidy/.test(`$('diff-meta').textContent));
  diffPoller.kick(); row = { name: 'Other' }; assert.strictEqual(await reply(), held(abc)); assert.strictEqual(await reply(), abc);
  assert.ok(/Other/.test(`$('diff-meta').textContent) && !asked.length);
  // Something else was drawn while the page waits, as after a change of the hidden projects.
  diffPoller.kick(); renderDiffMsg('Loading…', '', null);
  assert.strictEqual(await reply(), held(abc)); assert.strictEqual(await reply(), abc);
  assert.ok(/a new/.test(code('a')));
  // One file changed: only its block is new.
  before = box('a'); boxB = box('b'); edits = 2; version = 'v2';
  box('b').firstChild.focus(); diffPoller.kick(); await reply();
  assert.ok(box('a') !== before && box('b') === boxB && document.activeElement === boxB.firstChild);

  // A failed request: nothing stays at "Loading", and the other files go on.
  async function fail() { var r = asked.shift(); r.fail(new Error('HTTP 500')); await tick(); return r.url; }
  box('c').querySelector('.ch-more').click(); toggle('d');
  assert.strictEqual(await fail(), abc + '&all=c');
  await fail();
  assert.strictEqual(code('d'), 'Could not load the lines (HTTP 500). The page tries again.');
  more = box('c').querySelector('.ch-more');
  assert.ok(more.textContent === 'Show all lines' && !more.getAttribute('aria-busy') && /Could not load the lines \(HTTP 500\)\.$/.test(box('c').querySelector('.ch-short').textContent));
  assert.ok(!asked.length && !changeFolds.all.length, 'the choice is dropped');
  diffPoller.kick(); assert.strictEqual(await reply(), abc + ',d');
  assert.ok(/d new/.test(code('d')) && !/Could not/.test(code('c') + code('d')));
  // A file that is whole already stays so when a later request fails.
  box('c').querySelector('.ch-more').click(); await reply();
  diffPoller.kick(); await fail();
  assert.ok(changeFolds.all.join('') === 'c' && /c old/.test(code('c')) && !/Could not/.test(code('c')));
  console.log('ok');
})().catch(function (e) { console.log(e.stack); process.exit(1); });
"@, $Utf8)
    $out = @(node $script 2>&1)
    Assert-Equal "$($out[-1])" 'ok' "node: $($out -join ' ')"
}
Test-Case 'changes: a hidden file stays out when the request names it, open or whole' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-CreateLine 'hf1' $T0 'mine.txt' 3), (New-CreateLine 'hf2' ($T0 + 1000) '..\beta\hushed.txt' 400))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $ids = @((ConvertTo-Plain ($an.Diff('S1'))).files).id -join ','
    $diff = [CcDash.J]::ToJson($an.Diff('S1', $ids, $ids))
    Assert-True ($diff -like '*hushed.txt*row 400*') 'the server sends it'
    $mask = [regex]::Match((Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')), '(?s)  function privacyEntry\(root, sid\).*?(?=  /\*\* Shows a change at once)').Value
    $script = Join-Path (New-TempDir) 'hidden.js'
    [IO.File]::WriteAllText($script, @"
function num(v) { return typeof v === 'number' && isFinite(v) ? v : 0; }
var HIDDEN = '-', privacy = { R: { on: true, hideProject: true, projectKey: 'c:\\work\\beta', below: true } };
$mask
var d = applyPrivacy('/api/diff?sid=S1&open=$ids&all=$ids', $diff);
console.log(d.files.map(function (f) { return f.path; }).join() + ' ' + d.fileTotal + ' ' + d.add + ' ' + (JSON.stringify(d).indexOf('hushed') < 0));
"@, $Utf8)
    Assert-Equal "$(@(node $script 2>&1) -join ' ')" 'mine.txt 1 3 true' 'the page leaves it out'
}
Test-Case 'changes: no changes, an unknown session and a deleted transcript each give a clear answer' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'no1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
    Assert-Equal $r.reason $null 'no changes is no error'; Assert-Equal @($r.files).Count 0 'no files'; Assert-Equal $r.fileTotal 0 'zero'
    Assert-True ((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('nope'))).reason -like 'No transcript*') 'unknown session'
    [IO.File]::Delete($f)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
    Assert-True ($r.reason -like 'The transcript of this session is gone*') "deleted: $($r.reason)"; Assert-Equal $r.source 'transcript' 'source'
}
Test-Case 'changes: the server starts no Git process unless a folder is in gitDiffFolders' {
    $e = New-TestEnv; $repo = Join-Path $e.Root 'repo'; [void][IO.Directory]::CreateDirectory((Join-Path $repo '.git'))
    [IO.File]::WriteAllText((Join-Path $repo '.git\HEAD'), "ref: refs/heads/feature`n", $Utf8)
    Write-LiveSession $e "$PID.json" $PID 'S1' 'busy' '' $repo
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'ng1' -Cwd $repo),
        (New-EditResultLine -Uuid 'ng2' -Ts ($T0 + 1000) -Cwd $repo -Result @{ filePath = (Join-Path $repo 'a.txt'); structuredPatch = @((New-Patch @('+x'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $before = [CcDash.Analytics]::GitRuns
    $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal $r.source 'transcript' 'source'; Assert-Equal $r.files[0].path 'a.txt' 'change shown'
    $row = (ConvertTo-Plain $an.Live()).sessions | Where-Object sid -EQ 'S1'
    Assert-Equal $row.branch 'feature' 'the branch comes from the HEAD file'
    [void]$an.Session('S1'); [void]$an.Feed(80); [void]$an.Projects(0, $T0 + $MS_DAY); [void]$an.Report($T0 - 1000, $T0 + $MS_HOUR, 0, $null, 'all')
    Assert-True ((ConvertTo-Plain $an.DiffForCwd($repo)).reason -like '*gitDiffFolders*') 'the Git part refuses the folder itself too'
    Assert-Equal ([CcDash.Analytics]::GitRuns) $before 'no Git process'
    # The counter sees every Git start: Git starts in one place, and it counts there. The only other start is Explorer for the tools folder.
    $src = ([IO.Directory]::GetFiles((Join-Path $RepoRoot 'src'), '*.cs') | ForEach-Object { [IO.File]::ReadAllText($_) }) -join "`n"
    Assert-Equal ([regex]::Matches($src, 'Process\.Start\(|new Process\(|new ProcessStartInfo\(').Count) 4 'two starts, each with its start info'
    Assert-True ($src -match 'Interlocked\.Increment\(ref _gitRuns\);\s*using var p = Process\.Start\(psi\);') 'counted right before the start'
    Assert-True ($src -match '(?s)ShowFolder = dir =>\s*\{\s*var psi = new ProcessStartInfo\(Path\.Combine\([^;]*"explorer\.exe"\)\)[^;]*;\s*psi\.ArgumentList\.Add\(dir\);\s*using var p = Process\.Start\(psi\);') 'the other start is Explorer'
    # Control: with the folder in the list Git does run, so the count above means something.
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found; the control did not run' }
    $e.Cfg.GitDiffFolders.Add($repo)
    Assert-Equal (ConvertTo-Plain ($an.Diff('S1'))).source 'git' 'trusted: from Git'
    Assert-True ([CcDash.Analytics]::GitRuns -gt $before) 'the counter counts'
}

Test-Case 'scan: between full scans only the transcripts that grew lately are checked' {
    $e = New-TestEnv
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $f1 = Get-TranscriptPath $e 'S1'; $old = Get-TranscriptPath $e 'OLD'
    Add-Lines $f1 @((New-AssistantLine -Ts $T0 -MsgId 'h1'))
    Add-Lines $old @((New-AssistantLine -Ts $T0 -MsgId 'o1' -Sid 'OLD'))
    [IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddHours(-2))
    Assert-Equal ($s.ScanHot()) 0 'nothing is hot yet: a new transcript waits for the full scan'
    Assert-True ($s.Scan() -gt 0 -and $s.Steps.ContainsKey('h1:req_h1') -and $s.Steps.ContainsKey('o1:req_o1')) 'the full scan reads both'
    # S1 grew just now, so the hot scan follows it. OLD was read too, but its last change is hours old.
    Add-Lines $f1 @((New-AssistantLine -Ts ($T0 + 1000) -MsgId 'h2'))
    [IO.File]::AppendAllText($old, ((New-AssistantLine -Ts ($T0 + 1000) -MsgId 'o2' -Sid 'OLD') + "`n"))
    [IO.File]::SetLastWriteTimeUtc($old, [DateTime]::UtcNow.AddHours(-2))
    $f2 = Get-TranscriptPath $e 'S2'
    Add-Lines $f2 @((New-AssistantLine -Ts ($T0 + 2000) -MsgId 'n1' -Sid 'S2'))
    Assert-True ($s.ScanHot() -gt 0 -and $s.Steps.ContainsKey('h2:req_h2')) 'the hot scan reads the transcript that grew lately'
    Assert-True (-not $s.Steps.ContainsKey('n1:req_n1') -and -not $s.Steps.ContainsKey('o2:req_o2')) 'and leaves the others to the full scan'
    Assert-Equal ($s.ScanHot()) 0 'nothing new'
    [void]$s.Scan()
    Assert-True ($s.Steps.ContainsKey('n1:req_n1') -and $s.Steps.ContainsKey('o2:req_o2')) 'the full scan finds a new transcript and one that woke up'
    # A subagent of a session that works writes a transcript of its own: the hot scan looks for those too.
    Add-Lines (Get-SubagentPath $e 'S1') @((New-AssistantLine -Ts ($T0 + 2500) -MsgId 'a1' -Side))
    Assert-True ($s.ScanHot() -gt 0 -and $s.Steps.ContainsKey('a1:req_a1')) 'the new subagent transcript of a hot session'
    # A hot transcript that is deleted or rewritten shorter does no harm.
    [IO.File]::WriteAllText($f1, ((New-AssistantLine -Ts ($T0 + 3000) -MsgId 'h3') + "`n"))
    Remove-Item -LiteralPath $f2
    [void]$s.ScanHot()
    Assert-True ($s.Steps.ContainsKey('h3:req_h3')) 'rewritten shorter: read from the start'
    # The server: a full scan at the first request and every 10 s.
    Assert-True ([CcDash.Server]::FullScanDue($null, 0)) 'no full scan yet'
    Assert-True (-not [CcDash.Server]::FullScanDue(5000, 14999)) 'too early'
    Assert-True ([CcDash.Server]::FullScanDue(5000, 15000)) 'due'
}
Test-Case 'scan: no scan and no changes panel reads through a link to another folder' {
    foreach ($where in 'subagents', 'session') {
        $e = New-TestEnv
        # A folder outside the projects folder, with what looks like a subagent transcript.
        $far = Join-Path $e.Root 'elsewhere'
        Add-Lines (Join-Path $far 'subagents\agent-far.jsonl') @((New-AssistantLine -Ts ($T0 + 500) -MsgId 'far1' -Side),
            (New-EditResultLine -Uuid 'far-e' -Ts ($T0 + 600) -Side -Result @{ type = 'create'; filePath = 'C:\work\alpha\far.txt'; content = 'x' }))
        $f = Get-TranscriptPath $e 'S1'
        Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'lk1'), (New-EditResultLine -Uuid 'lk-e' -Ts ($T0 + 100) -Result @{ type = 'create'; filePath = 'C:\work\alpha\near.txt'; content = 'x' }))
        $s = New-LoadedStore $e; [void]$s.Scan()   # the transcript grew just now, so the scan in between follows it
        $own = Join-Path $e.ProjDir 'S1'
        if ($where -eq 'subagents') {
            [void][IO.Directory]::CreateDirectory($own)
            [void](New-Item -ItemType Junction -Path (Join-Path $own 'subagents') -Target (Join-Path $far 'subagents'))
        }
        else { [void](New-Item -ItemType Junction -Path $own -Target $far) }
        Assert-True (Test-Path -LiteralPath (Join-Path $own 'subagents\agent-far.jsonl')) "fixture: the link leads to the file ($where)"
        [void]$s.ScanHot()
        Assert-True (-not $s.Steps.ContainsKey('far1:req_far1')) "the scan in between ($where)"
        [void]$s.Scan()
        Assert-True (-not $s.Steps.ContainsKey('far1:req_far1')) "the full scan ($where)"
        $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))
        Assert-Equal (@($r.files).path -join ',') 'near.txt' "the changes panel ($where)"
    }
}
Test-Case 'store: sessions.json and state.json may wait for their write, the rows do not, and nothing counts twice' {
    $e = New-TestEnv
    $f = Get-TranscriptPath $e 'S1'
    $s = New-Store $e; $s.Load(); $s.SaveEveryMs = 600000
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'w1'))
    [void]$s.Scan()
    $first = Get-StateOffset $e $f
    Assert-Equal $first ([IO.FileInfo]::new($f).Length) 'the first write does not wait'
    Add-Lines $f @((New-AssistantLine -Ts ($T0 + 1000) -MsgId 'w2'))
    [void]$s.Scan()
    Assert-True ([IO.File]::ReadAllText((Join-Path $e.DataDir 'steps.tsv')).Contains('w2:req_w2')) 'the row is on the disk at once'
    Assert-Equal (Get-StateOffset $e $f) $first 'the offset waits'
    $rows = { param($name, $key) @([IO.File]::ReadAllLines((Join-Path $e.DataDir $name)) | Where-Object { $_.Contains($key) }).Count }
    Assert-Equal (& $rows 'steps.tsv' 'w2:req_w2') 1 'one row'
    # As after a crash: a new store reads the lines again from the old offset, and counts each step once.
    $s2 = New-LoadedStore $e; [void]$s2.Scan()
    Assert-Equal $s2.Steps.Count 2 'two steps, not three'
    Assert-Equal (@($s2.StepList | ForEach-Object { $_.Out }) -join ',') (@($s.StepList | ForEach-Object { $_.Out }) -join ',') 'the same counts'
    Assert-Equal (& $rows 'steps.tsv' 'w2:req_w2') 1 'and the file has no row twice'
    Assert-Equal (& $rows 'steps.tsv' 'w1:req_w1') 1 'nor the row from before'
    # A stop writes what waits.
    Add-Lines $f @((New-AssistantLine -Ts ($T0 + 2000) -MsgId 'w3'))
    [void]$s.Scan()
    $s.Flush()
    Assert-Equal (Get-StateOffset $e $f) ([IO.FileInfo]::new($f).Length) 'Flush writes the offset'
    # The session file waits too, and is written with the offsets. A new session does not wait.
    $title = { param($sid) (Get-Content -Raw (Join-Path $e.DataDir 'sessions.json') | ConvertFrom-Json).$sid.title }
    Add-Lines $f @((New-TitleLine 'S1' 'a later title'))
    [void]$s.Scan()
    Assert-True ((& $title 'S1') -ne 'a later title') 'the new title waits'
    $s.FlushIfDue()
    Assert-True ((& $title 'S1') -ne 'a later title') 'FlushIfDue writes nothing before the time'
    # A scan that reads nothing writes what waits, once the time has come: the full scan and the one in between.
    $s.SaveEveryMs = 0
    Assert-Equal ($s.ScanHot()) 0 'nothing new'
    Assert-Equal (& $title 'S1') 'a later title' 'the hot scan writes what waited'
    $s.SaveEveryMs = 600000
    Add-Lines $f @((New-TitleLine 'S1' 'the last title'))
    [void]$s.Scan(); $s.SaveEveryMs = 0; [void]$s.Scan()
    Assert-Equal (& $title 'S1') 'the last title' 'so does the full scan'
    $s.SaveEveryMs = 600000
    Add-Lines $f @((New-TitleLine 'S1' 'one more title'))
    [void]$s.Scan(); $s.SaveEveryMs = 0; $s.FlushIfDue()
    Assert-Equal (& $title 'S1') 'one more title' 'and FlushIfDue, with no scan at all'
    $s.SaveEveryMs = 600000
    $f9 = Get-TranscriptPath $e 'S9'
    Add-Lines $f9 @((New-AssistantLine -Ts ($T0 + 5000) -MsgId 'n9' -Sid 'S9'))
    [void]$s.Scan()
    Assert-True ($null -ne (Get-Content -Raw (Join-Path $e.DataDir 'sessions.json') | ConvertFrom-Json).S9) 'a new session is written at once'
    Assert-Equal (Get-StateOffset $e $f9) ([IO.FileInfo]::new($f9).Length) 'with its offset'
    Assert-True ([CcDash.Store]::SaveDue($null, 0, 30000)) 'no write yet'
    Assert-True (-not [CcDash.Store]::SaveDue(1000, 30999, 30000)) 'too early'
    Assert-True ([CcDash.Store]::SaveDue(1000, 31000, 30000)) 'due'
    Assert-True ([CcDash.Store]::SaveDue(1000, 1001, 0)) '0 = at every scan'
}
Test-Case 'store: the rows are flushed to the disk before the offsets that count on them are written' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $s = New-LoadedStore $e; $s.SaveEveryMs = 600000
    $s.DiskLog = [Collections.Generic.List[string]]::new()
    Add-Lines $f @((New-UserLine -Uuid 'fl-p' -Ts $T0), (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'fl1'))
    [void]$s.Scan()
    Assert-Equal ($s.DiskLog -join ', ') 'sync steps.tsv, sync events.tsv, sessions.json, state.json' 'the first save: rows, then sessions, then offsets'
    $s.DiskLog.Clear()
    Add-Lines $f @((New-AssistantLine -Ts ($T0 + 2000) -MsgId 'fl2'))
    [void]$s.Scan()
    Assert-True ([IO.File]::ReadAllText($s.StepsPath).Contains('fl2:req_fl2')) 'the row is in the file at once'
    Assert-Equal $s.DiskLog.Count 0 'no flush while the offsets wait: a row that is lost is read again from the old offset'
    $s.Flush()
    Assert-Equal ($s.DiskLog -join ', ') 'sync steps.tsv, sessions.json, state.json' 'only the row file that grew is flushed'
    $s.DiskLog.Clear(); $s.Flush()
    Assert-Equal $s.DiskLog.Count 0 'nothing waits'
    # The offsets say how long the row files were, so the next start can tell when rows are missing.
    $st = Get-Content -Raw $s.StatePath | ConvertFrom-Json
    Assert-Equal "$($st.rows.steps) $($st.rows.events)" "$([IO.FileInfo]::new($s.StepsPath).Length) $([IO.FileInfo]::new($s.EventsPath).Length)" 'the lengths'
    # Rows that another run left may not be on the disk: the first save of a start flushes both files.
    $s2 = New-LoadedStore $e; $s2.DiskLog = [Collections.Generic.List[string]]::new()
    Add-Lines $f @((New-TitleLine 'S1' 'a title'))
    [void]$s2.Scan()
    Assert-Equal ($s2.DiskLog -join ', ') 'sync steps.tsv, sync events.tsv, sessions.json, state.json' 'after a start'
}
Test-Case 'store: rows that could not be written are tried again when the save is due, with no scan' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'rt1' -Usage (New-Usage -Out 10)))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $updated = { @([IO.File]::ReadAllLines($s.StepsPath) | Where-Object { $_.EndsWith("`t99") }).Count }
    # Locked, as by a backup or a virus scan. The line is a later copy of the same step, so the session does not change
    # and nothing else waits for a save.
    $lock = [IO.File]::Open($s.StepsPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try { Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'rt1' -Usage (New-Usage -Out 99))); [void]$s.Scan() } finally { $lock.Dispose() }
    Assert-Equal "$(& $updated) $($s.Steps['rt1:req_rt1'].Out)" '0 99' 'fixture: the step is counted, and the append failed'
    Assert-True ((Get-StateOffset $e $f) -lt [IO.FileInfo]::new($f).Length) 'the offset was not written before the row'
    $s.SaveEveryMs = 600000; $s.FlushIfDue()
    Assert-Equal (& $updated) 0 'not before the save is due'
    $s.SaveEveryMs = 0; $s.FlushIfDue()
    Assert-Equal (& $updated) 1 'the row is written, once'
    Assert-Equal (Get-StateOffset $e $f) ([IO.FileInfo]::new($f).Length) 'and then the offset'
}
Test-Case 'server: background scan reads new lines without a page request' {
    $e = New-TestEnv
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $srv = [CcDash.Server]::new($s, $an)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'bg1'))
    Assert-True ($srv.BackgroundScan()) 'scan ran'
    Assert-True ($s.Steps.ContainsKey('bg1:req_bg1')) 'step ingested'
    $s2 = New-LoadedStore $e
    Assert-True ($s2.Steps.ContainsKey('bg1:req_bg1')) 'step persisted'
    # The next scan waits 2.5 s.
    Assert-True ([CcDash.Server]::ScanDue($null, 0)) 'no scan yet, also right after the computer started'
    Assert-True (-not [CcDash.Server]::ScanDue(10000, 12499)) 'too early'
    Assert-True ([CcDash.Server]::ScanDue(10000, 12500)) 'due'
    Assert-Equal ([CcDash.Config]::FromJson('{"backgroundScanMinutes": 0}').BackgroundScanMinutes) 0 '0 = off'
    Assert-Equal ([CcDash.Config]::FromJson('{"backgroundScanMinutes": -3}').BackgroundScanMinutes) 5 'negative keeps default'
}
Test-Case 'server: background scan learns from a plan reading without a page request' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts ($now - 2 * $MS_HOUR) -MsgId 'w1' -Usage (New-Usage -In 1000000 -Cw5 0 -Cw1h 0 -Cr 0 -Out 0)))
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $srv = [CcDash.Server]::new($s, [CcDash.Analytics]::new($s))
    Write-PlanLimits $e ($now - $MS_HOUR) $null @{ usedPct = 10; resetsAt = $now + 3 * $MS_DAY }
    Assert-True ($srv.BackgroundScan()) 'scan ran'
    $memPath = Join-Path $e.DataDir 'plan-memory.json'
    Assert-True (Test-Path $memPath) 'memory written without /api/live'
    $mem = Get-Content -Raw $memPath | ConvertFrom-Json
    Assert-Equal ([long]$mem.weekAnchor) ($now + 3 * $MS_DAY) 'week anchor'; Assert-Near $mem.weekBudgetUsd 40 'week budget = $4 / 10 %' 1e-6
}

# ---------------------------------------------------------------- the server over HTTP

# Waits for something that another thread does. The time is only a limit for a failure: a slow computer waits longer, and no more.
function Wait-Until([scriptblock]$Done, [string]$What, [int]$Seconds = 60) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not (& $Done)) { if ($sw.Elapsed.TotalSeconds -gt $Seconds) { Fail "waited $Seconds s: $What" }; Start-Sleep -Milliseconds 20 }
}
# Runs the real server class in this process, in plain HTTP on a free loopback port. That needs no URL reservation, so it works
# with and without administrator rights. The folders are temporary, the token is made up, and no folder window can open: a queue
# takes the place of Explorer. -Before runs with the store before the server starts. Always end it with Stop-WebServer.
function Start-WebServer($TestEnv, [scriptblock]$Before) {
    $e = $TestEnv
    $root = New-TempDir; $www = Join-Path $root 'www'
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'www') -Destination $www -Recurse
    [void][IO.Directory]::CreateDirectory((Join-Path $root 'tools')); [void][IO.Directory]::CreateDirectory($e.DataDir)
    $token = 'made-up-' * 5
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'token'), $token, $Utf8)
    $e.Cfg.WwwDir = $www; $e.Cfg.BackgroundScanMinutes = 0
    $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    for ($try = 1; ; $try++) {
        $e.Cfg.Port = Get-FreePort
        $srv = [CcDash.Server]::new($s, $an)
        # Another program can take the port in between.
        try { $srv.Start(); break } catch { if ($try -ge 5) { throw } }
    }
    # The server calls these on threads that cannot run PowerShell code, so both are methods of .NET objects.
    $shown = [Collections.Concurrent.ConcurrentQueue[string]]::new(); $clock = [IO.MemoryStream]::new()
    $web = @{ srv = $srv; store = $s; an = $an; port = $e.Cfg.Port; own = $srv.Origin; token = $token; tools = (Join-Path $root 'tools'); shown = $shown; clock = $clock; show = [CcDash.Server]::ShowFolder; http = $null; ps = $null; run = $null }
    [CcDash.Server]::ShowFolder = [Delegate]::CreateDelegate([Action[string]], $shown, 'Enqueue')
    $srv.OpenClock = [Delegate]::CreateDelegate([Func[long]], $clock, 'get_Position')
    $web.http = [Net.Http.HttpClient]::new([Net.Http.SocketsHttpHandler]@{ UseProxy = $false; AllowAutoRedirect = $false })
    if ($Before) { . $Before }
    $out = [Console]::Out
    try {
        [Console]::SetOut([IO.TextWriter]::Null)   # its two lines about the start
        $web.ps = [powershell]::Create().AddScript({ param($Srv) $Srv.Run() }).AddArgument($srv)
        $web.run = $web.ps.BeginInvoke()
        # The last thing that Run makes before it takes requests.
        Wait-Until { $web.run.IsCompleted -or (Get-PrivateField $srv '_trimTimer') } 'the server starts'
    }
    catch { Stop-WebServer $web; throw }
    finally { [Console]::SetOut($out) }
    $web
}
# Returns when Run has returned: the port is free then, and what waited is on the disk.
function Stop-WebServer($Web) {
    try {
        $Web.srv.Stop()
        if ($Web.run) {
            if (-not $Web.run.AsyncWaitHandle.WaitOne(60000)) { Fail 'the server does not stop' }
            [void]$Web.ps.EndInvoke($Web.run); $Web.ps.Dispose()
        }
    }
    finally { [CcDash.Server]::ShowFolder = $Web.show; if ($Web.http) { $Web.http.Dispose() } }
}
function Invoke-Web($Web, [string]$Path, [string]$Method = 'GET', [hashtable]$Headers = @{}, [string]$At = $Web.own, [switch]$SignedIn) {
    $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::new($Method), "$At$Path")
    foreach ($k in $Headers.Keys) { if ($k -eq 'Host') { $req.Headers.Host = $Headers[$k] } else { [void]$req.Headers.TryAddWithoutValidation($k, [string]$Headers[$k]) } }
    if ($SignedIn) { [void]$req.Headers.TryAddWithoutValidation('X-Dash-Token', $Web.token) }
    $res = $Web.http.Send($req)
    try { @{ code = [int]$res.StatusCode; text = $res.Content.ReadAsStringAsync().GetAwaiter().GetResult(); headers = $res.Headers; type = "$($res.Content.Headers.ContentType)" } }
    finally { $res.Dispose(); $req.Dispose() }
}
# Every file of the data folder with its content: any write shows.
function Get-FolderState([string]$Dir) { @(Get-ChildItem -LiteralPath $Dir -Recurse -File | Sort-Object FullName | ForEach-Object { "$($_.Name) $((Get-FileHash -LiteralPath $_.FullName).Hash)" }) -join "`n" }

Test-Case 'server: every /api route wants its method and the token, and does nothing without them' {
    # Path = method and a request that gets 200. The list must have every route that the code names, so a new one is tested too.
    $at = (Get-NowMs) - 60000
    $routes = [ordered]@{
        '/api/live' = 'GET', ''; '/api/feed' = 'GET', ''; '/api/session' = 'GET', '?sid=S1'; '/api/diff' = 'GET', '?sid=S1'; '/api/projects' = 'GET', ''
        '/api/report' = 'GET', "?from=$T0&to=$($T0 + $MS_DAY)"; '/api/config' = 'GET', ''; '/api/plan-reset' = 'POST', "?at=$at"; '/api/forget' = 'POST', '?sid=S1'
    }
    $named = [regex]::Matches((Get-Content -Raw (Join-Path $RepoRoot 'src\Server.cs')), '"(/api/[^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
    # The one route without the token has a test of its own.
    Assert-SetEqual $named (@($routes.Keys) + '/api/open-tools-folder') 'the routes in src\Server.cs'

    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'ap1'))
    $web = Start-WebServer $e
    try {
        $before = Get-FolderState $e.DataDir
        $bad = [ordered]@{ 'none' = @{}; 'empty' = @{ 'X-Dash-Token' = '' }; 'wrong' = @{ 'X-Dash-Token' = 'x' }; 'as long' = @{ 'X-Dash-Token' = 'made-up_' * 5 }
            'longer' = @{ 'X-Dash-Token' = $web.token + 'm' }; 'a cookie' = @{ Cookie = "X-Dash-Token=$($web.token)" }; 'own origin' = @{ Origin = $web.own }
        }
        foreach ($path in $routes.Keys) {
            $method, $query = $routes[$path]
            foreach ($k in $bad.Keys) {
                $r = Invoke-Web $web "$path$query" $method $bad[$k]
                Assert-Equal "$($r.code) $(($r.text | ConvertFrom-Json).error)" '401 unauthorized' "$path, token: $k"
            }
            foreach ($other in @('GET', 'POST', 'PUT', 'DELETE') -ne $method) { Assert-Equal (Invoke-Web $web "$path$query" $other -SignedIn).code 405 "$other $path" }
            Assert-Equal (Invoke-Web $web "$path$query" $method @{ Origin = 'http://example.com' } -SignedIn).code 403 "$path from another origin"
        }
        Assert-Equal (Invoke-Web $web '/api/none').code 401 'an unknown route says nothing without the token'
        # A handler that goes on after its answer needs a moment to do harm.
        Start-Sleep -Milliseconds 300
        Assert-Equal (Get-FolderState $e.DataDir) $before 'nothing was written'
        Assert-Equal "$($web.store.Steps.Count) $($web.an.FeedReads) $($web.an.ChangesReads) $($web.shown.Count)" '0 0 0 0' 'and nothing was read or shown'

        foreach ($path in $routes.Keys) {
            $method, $query = $routes[$path]
            $r = Invoke-Web $web "$path$query" $method -SignedIn
            Assert-Equal "$($r.code) $($r.type)" '200 application/json; charset=utf-8' "$path : $($r.text)"
            Assert-Equal "$($r.headers.CacheControl)" 'no-store' "$path is not kept"
        }
        Assert-True $web.store.Steps.ContainsKey('ap1:req_ap1') 'the transcript was read before the answer'
        Assert-Equal ((Get-Content -Raw (Join-Path $e.DataDir 'plan-resets.json') | ConvertFrom-Json).resets -join ',') "$at" 'the reset is saved'
        Assert-Equal (Invoke-Web $web '/api/session?sid=none' -SignedIn).code 404 'unknown session'
        Assert-Equal (Invoke-Web $web '/api/forget?sid=none' 'POST' -SignedIn).code 404 'nothing to forget'
        Assert-Equal (Invoke-Web $web '/api/none' -SignedIn).code 404 'unknown route'
        Assert-Equal (Invoke-Web $web '/api/plan-reset?at=5' 'POST' -SignedIn).code 400 'bad time'
    }
    finally { Stop-WebServer $web }
}
Test-Case 'server: only requests for localhost from the own page are answered, and the page files need no token' {
    $web = Start-WebServer (New-TestEnv)
    try {
        foreach ($path in '/', '/index.html', '/app.js', '/style.css', '/favicon.svg', '/favicon.ico', '/icon-192.png') {
            $r = Invoke-Web $web $path
            Assert-Equal "$($r.code) $($r.headers.CacheControl)" "200 $([CcDash.Server]::CacheControlFor($path))" $path
            Assert-True (($r.headers.GetValues('Content-Security-Policy') -join '') -like "default-src 'none'; script-src 'self';*") "$path has the policy"
            Assert-Equal (Invoke-Web $web $path 'POST').code 405 "POST $path"
        }
        foreach ($path in '/nothing', '/token', '/..%5Cdata%5Ctoken', '/%2e%2e/data/token') { Assert-True ((Invoke-Web $web $path).code -in 400, 403, 404) "not served: $path" }

        Assert-Equal (Invoke-Web $web '/api/config' -Headers @{ Origin = $web.own } -SignedIn).code 200 'the own origin'
        foreach ($origin in 'http://example.com', 'null', "https://localhost:$($web.port)", 'http://localhost', "http://127.0.0.1:$($web.port)") {
            foreach ($path in '/', '/api/config') { Assert-Equal (Invoke-Web $web $path -Headers @{ Origin = $origin } -SignedIn).code 403 "$path from $origin" }
        }
        # Windows refuses other host names itself. When it does send one here, as it does for the loopback addresses that are
        # held with HTTPS, the server refuses it.
        foreach ($name in "example.com:$($web.port)", "localhost.example.com:$($web.port)") { Assert-True ((Invoke-Web $web '/' -Headers @{ Host = $name }).code -in 400, 403) "host $name" }
        (Get-PrivateField $web.srv '_listener').Prefixes.Add("http://127.0.0.1:$($web.port)/")
        foreach ($path in '/', '/api/config') { Assert-Equal (Invoke-Web $web $path -At "http://127.0.0.1:$($web.port)" -SignedIn).code 403 "$path for 127.0.0.1" }
        Assert-Equal (Invoke-Web $web '/').code 200 'localhost still works'
        # With HTTPS on, a request in plain HTTP gets nothing.
        $web.store.Cfg.Https = $true
        foreach ($path in '/', '/api/config') { Assert-Equal (Invoke-Web $web $path -SignedIn).code 403 "$path in plain HTTP" }
    }
    finally { Stop-WebServer $web }
    $c = [Net.Sockets.TcpClient]::new()
    try { $open = $c.ConnectAsync([Net.IPAddress]::Loopback, $web.port).Wait(5000) } catch { $open = $false } finally { $c.Dispose() }
    Assert-True (-not $open) 'after Run, nothing listens on the port'
}
Test-Case 'server: the lists and the version of the page reach the live view, the feed and the changes' {
    $e = New-TestEnv; $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-StdStepLine -Sid S1 -Ts $now -MsgId ve1), (New-CreateLine 've2' $now 'a.txt' 3), (New-CreateLine 've3' ($now + 1) 'b.txt' 3))
    $web = Start-WebServer $e
    try {
        $get = { param($p) (Invoke-Web $web $p -SignedIn).text | ConvertFrom-Json }
        foreach ($path in '/api/live', '/api/feed') {
            # A version counts for some seconds only, so a very slow computer gets more than one try.
            $same = $false
            foreach ($try in 1..5) { $v = (& $get $path).version; $same = [bool]((& $get "${path}?v=$([uri]::EscapeDataString($v))").PSObject.Properties['unchanged']); if ($same) { break } }
            Assert-True $same "$path : the version of the page"
            Assert-True ($null -eq (& $get "${path}?v=x").PSObject.Properties['unchanged']) "$path : another version"
        }
        $first = & $get '/api/diff?sid=S1'; $a = $first.files[1].id
        Assert-Equal "$($first.files.path) $($first.files.open)" 'b.txt a.txt True True' 'no list: the first files are open'
        $r = & $get "/api/diff?sid=S1&open=$a&all=$a"
        Assert-Equal "$($r.files.open) / $($r.files.all)" 'False True / False True' 'one open file, shown whole'
        Assert-Equal "$((& $get "/api/diff?sid=S1&open=$a").files.all)" 'False False' 'open, but not whole'
        Assert-True (& $get "/api/diff?sid=S1&open=$a&all=$a&v=$($r.version)").unchanged 'the version of the page'
    }
    finally { Stop-WebServer $web }
}
Test-Case 'server: the open-folder route works without the token for the page alone, shows one folder, and has a limit' {
    $web = Start-WebServer (New-TestEnv)
    try {
        $good = @{ Origin = $web.own; 'X-Dash-Open' = '1' }; $path = '/api/open-tools-folder'
        $web.clock.Position = 1000
        foreach ($h in @{}, @{ 'X-Dash-Open' = '1' }, @{ Origin = $web.own }, @{ Origin = $web.own; 'X-Dash-Open' = 'true' }, @{ Origin = 'http://example.com'; 'X-Dash-Open' = '1' },
            @{ Origin = 'null'; 'X-Dash-Open' = '1' }, @{ Origin = "http://localhost:1$($web.port)"; 'X-Dash-Open' = '1' }) {
            Assert-Equal (Invoke-Web $web $path 'POST' $h).code 403 "refused: $($h.Keys -join ', ') $($h['Origin'])"
            Assert-Equal (Invoke-Web $web $path 'POST' $h -SignedIn).code 403 'also with the token'
        }
        Assert-Equal (Invoke-Web $web $path 'GET' $good).code 405 'GET'
        Assert-Equal $web.shown.Count 0 'no window'
        # Those did not use the limit. Nothing in the request chooses the folder.
        $post = { param([long]$At, [string]$Query = '') $web.clock.Position = $At; (Invoke-Web $web "$path$Query" 'POST' $good).code }
        Assert-Equal (& $post 1000 '?dir=C:%5Cwork&path=C:%5Cwork') 200 'the page'
        Assert-Equal ($web.shown -join '|') $web.tools 'the tools folder, and one window'
        Assert-Equal "$(& $post 1000) $(& $post 3999) $(& $post 4000) $(& $post 7000)" '429 429 200 429' '3 s, then a longer wait'
        Assert-Equal $web.shown.Count 2 'a refused request shows nothing'
        Remove-Item -LiteralPath $web.tools
        Assert-Equal (& $post 900000) 404 'no tools folder'
        Assert-Equal $web.shown.Count 2 'nothing to show'
    }
    finally { Stop-WebServer $web }
}
Test-Case 'server: a loop on the open-folder route gets two windows, then one in a minute, until some quiet minutes' {
    $limit = [CcDash.Server+OpenLimit]::new()
    $opened = { param([long]$From, [long]$To) @(for ($t = $From; $t -le $To; $t += 1000) { if ($limit.Take($t)) { $t / 1000 } }) -join ' ' }
    Assert-True $limit.Take(0) 'the first one, also right after the computer started'
    Assert-Equal (& $opened 1000 200000) '3 63 123 183' 'a request each second for 200 s'
    # Refused requests do not make the wait longer, and the slow pace stays while windows open.
    Assert-Equal (& $opened 201000 600000) '243 303 363 423 483 543' 'it does not get faster again'
    Assert-Equal "$($limit.Take(842999)) $($limit.Take(843000)) $($limit.Take(845999)) $($limit.Take(846000)) $($limit.Take(849000))" 'True False False False False' 'just before five quiet minutes: still one in a minute'
    $limit = [CcDash.Server+OpenLimit]::new(); [void]$limit.Take(0); [void]$limit.Take(3000)
    Assert-Equal "$($limit.Take(303000)) $($limit.Take(305999)) $($limit.Take(306000)) $($limit.Take(309000))" 'True False True False' 'after five quiet minutes it starts again'
}
Test-Case 'server: a timer and the stop write what waits, and a timer drops the old feed' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $title = { $p = Join-Path $e.DataDir 'sessions.json'; (Get-Content -Raw -LiteralPath $p | ConvertFrom-Json).S1.title }
    Add-Lines $f @((New-UserLine -Uuid 'ti0' -Ts $T0 -Content 'x'), (New-AssistantLine -Ts $T0 -MsgId 'ti1'))
    # No page asks and no scan runs here: only the timer of the server can write the title.
    $web = Start-WebServer $e -Before {
        Assert-Equal $s.SaveEveryMs 30000 'the server lets the files wait 30 s'
        $s.SaveEveryMs = 600000
        [void]$s.Scan(); Add-Lines $f @((New-TitleLine 'S1' 'for the timer')); [void]$s.Scan()
        Assert-True ((& $title) -ne 'for the timer') 'the title waits'
        $s.SaveEveryMs = 50
    }
    try {
        Wait-Until { (& $title) -eq 'for the timer' } 'the timer writes the title'
        # The feed: asked for long ago, and then the timer runs. A tick of 0 drops nothing, it only counts.
        [void]$web.an.Feed(80, $null, [Environment]::TickCount64 - [CcDash.Analytics]::FeedIdleMs - 1000, $T0)
        Assert-Equal $web.an.TrimFeed(0) 1 'the feed is in memory'
        Assert-True (Get-PrivateField $web.srv '_trimTimer').Change(0, 60000) 'the timer'
        Wait-Until { $web.an.TrimFeed(0) -eq 0 } 'the timer drops the feed'
        # Now only the stop can write.
        (Get-PrivateField $web.srv '_saveTimer').Dispose()
        $web.store.SaveEveryMs = 600000
        Add-Lines $f @((New-TitleLine 'S1' 'for the stop')); [void]$web.store.Scan()
        Assert-True ((& $title) -ne 'for the stop') 'the title waits'
    }
    finally { Stop-WebServer $web }
    Assert-Equal (& $title) 'for the stop' 'Run wrote it before it returned'
}
Test-Case 'server: Run returns at a stop, also when the listener does not end its wait for a request' {
    # With requests under way, http.sys sometimes leaves that wait open. Here the listener is not stopped at all.
    $web = Start-WebServer (New-TestEnv)
    try {
        (Get-PrivateField $web.srv '_stopSignal').SetResult()
        Assert-True $web.run.AsyncWaitHandle.WaitOne(20000) 'Run has returned'
    }
    finally { Stop-WebServer $web }
}
Test-Case 'server: SaveIfDue writes what waits, when its time has come' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $s = New-LoadedStore $e
    $title = { (Get-Content -Raw (Join-Path $e.DataDir 'sessions.json') | ConvertFrom-Json).S1.title }
    $srv = [CcDash.Server]::new($s, [CcDash.Analytics]::new($s)); $s.SaveEveryMs = 600000
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'sd1')); [void]$s.Scan()
    Add-Lines $f @((New-TitleLine 'S1' 'a title that waits')); [void]$s.Scan()
    Assert-True ($srv.SaveIfDue() -and (& $title) -ne 'a title that waits') 'not yet'
    $s.SaveEveryMs = 0
    Assert-True ($srv.SaveIfDue() -and (& $title) -eq 'a title that waits') 'written, with no scan'
}
Test-Case 'server: a request scans at most every 2.5 s, and looks at all transcripts only every 10 s' {
    $e = New-TestEnv; $s = New-LoadedStore $e; $srv = [CcDash.Server]::new($s, [CcDash.Analytics]::new($s))
    $later = [Environment]::TickCount64 + $MS_DAY
    # The state of the two clocks, then one pass. A time in the future is never due, on any computer.
    $pass = { param($Last, $LastFull) Set-PrivateField $srv '_lastScan' $Last; Set-PrivateField $srv '_lastFullScan' $LastFull; Assert-True $srv.BackgroundScan() 'it had the lock' }
    $has = { param([string]$Id) $s.Steps.ContainsKey("${Id}:req_$Id") }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'c1'))
    $t0 = [Environment]::TickCount64
    & $pass $null $null
    Assert-True (& $has 'c1') 'the first pass looks at all'
    foreach ($n in '_lastScan', '_lastFullScan') { $t = Get-PrivateField $srv $n; Assert-True ($t -ge $t0 -and $t -le [Environment]::TickCount64) "$n is on the clock that only goes forward: $t" }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'c2'))
    Add-Lines (Get-TranscriptPath $e 'S2') @((New-AssistantLine -Ts $T0 -MsgId 'c3' -Sid 'S2'))
    & $pass $later $null
    Assert-True (-not (& $has 'c2') -and -not (& $has 'c3')) 'too early for any scan'
    & $pass $null $later
    Assert-True ((& $has 'c2') -and -not (& $has 'c3')) 'in between: only the transcript that grew lately'
    & $pass $null $null
    Assert-True (& $has 'c3') 'a full scan finds the new one'
}
Test-Case 'diff: a Git diff that no page asks for goes out of memory' {
    # Not a repository, so this needs no git: the answer is kept in the same way.
    $e = New-TestEnv; $one = New-TempDir; $two = New-TempDir
    foreach ($d in $one, $two) { $e.Cfg.GitDiffFolders.Add($d) }
    $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s); $srv = [CcDash.Server]::new($s, $an)
    foreach ($d in $one, $two) { Assert-Equal (ConvertTo-Plain $an.DiffForCwd($d)).repo $false 'the answer' }
    $tick = [Environment]::TickCount64; $idle = [CcDash.Analytics]::ChangesIdleMs
    Assert-Equal $an.TrimDiffs(0) 2 'both are kept'
    Assert-True $srv.TrimFeed($tick + $idle - 300000) 'the timer of the server'
    Assert-Equal $an.TrimDiffs(0) 2 'not yet'
    Assert-True $srv.TrimFeed($tick + $idle) 'ten minutes later'
    Assert-Equal $an.TrimDiffs(0) 0 'nothing is left'
    [void]$an.DiffForCwd($one); Assert-Equal $an.TrimDiffs(0) 1 'the next request asks again'
}
Test-Case 'changes: the timer drops the text of a session that no page shows any more' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-CreateLine 'ct1' $T0 'a.txt' 3))
    $s = New-LoadedStore $e; [void]$s.Scan(); $an = [CcDash.Analytics]::new($s)
    Assert-True ($null -eq (Get-PrivateField $an '_cacheTimer')) 'no timer before the first request'
    [void]$an.Diff('S1')
    $timer = Get-PrivateField $an '_cacheTimer'
    # The timer looks at the clock itself, so the text is made older. A time of 0 drops nothing, it only counts.
    [void]$timer.Change(0, -1); Start-Sleep -Milliseconds 200
    Assert-Equal $an.TrimChanges(0) '1 0' 'used a moment ago: it stays'
    $entry = (Get-PrivateField $an '_changesCache')['S1']
    Set-PrivateField $entry 'Used' ((Get-PrivateField $entry 'Used') - [CcDash.Analytics]::ChangesIdleMs)
    Assert-True $timer.Change(0, -1) 'the timer'
    Wait-Until { $an.TrimChanges(0) -eq '0 0' } 'the timer drops the text'
}
Test-Case 'scan: a transcript that did not grow for 30 minutes leaves the scan in between' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    $s = New-LoadedStore $e
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'ho1')); [void]$s.Scan()
    # The scan reads the clock itself, so the time of the last growth is moved back.
    $hot = Get-PrivateField $s '_hot'; $limit = [CcDash.Store]::HotMinutes * $MS_MIN
    Assert-Equal "$($hot.Count) $limit" "1 $(30 * $MS_MIN)" 'one is followed, for 30 minutes'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'ho2'))
    $hot[$f] = [Environment]::TickCount64 - $limit + 5 * $MS_MIN
    Assert-True ($s.ScanHot() -gt 0 -and $s.Steps.ContainsKey('ho2:req_ho2')) 'after 25 minutes it is still followed'
    Assert-True ([Environment]::TickCount64 - $hot[$f] -lt 5 * $MS_MIN) 'and the time starts again'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'ho3'))
    $hot[$f] = [Environment]::TickCount64 - $limit - 1
    Assert-Equal "$($s.ScanHot()) $($hot.Count)" '0 0' 'after 30 minutes it is not'
    [void]$s.Scan()
    Assert-True ($s.Steps.ContainsKey('ho3:req_ho3') -and $hot.Count -eq 1) 'the full scan finds it, and it is followed again'
}

function New-TimedStep([long]$Ts, [long]$Cw5 = 0, [long]$Cw1h = 0, [long]$Cr = 100000, [long]$In = 10) {
    $s = New-StepObj -Cw5 $Cw5 -Cw1h $Cw1h -Cr $Cr -In $In -Out 50
    $s.Ts = $Ts; $s.Sid = 'S1'; $s.Key = "k$Ts"
    $s
}

Test-Case 'server: who may ask for the tools folder, which folder it is, and the button of the page' {
    $own = 'http://localhost:8790'
    Assert-True ([CcDash.Server]::OpenAllowed($own, $own, '1')) 'the page itself'
    Assert-True ([CcDash.Server]::OpenAllowed('HTTP://LOCALHOST:8790', $own, '1')) 'case of the origin'
    foreach ($bad in @($null, $own, '1'), @('', $own, '1'), @('http://localhost:8791', $own, '1'), @('https://localhost:8790', $own, '1'),
        @('http://example.com', $own, '1'), @('null', $own, '1'), @($own, $own, $null), @($own, $own, ''), @($own, $own, 'true')) {
        Assert-True (-not [CcDash.Server]::OpenAllowed($bad[0], $bad[1], $bad[2])) "refused: origin '$($bad[0])', header '$($bad[2])'"
    }
    $root = New-TempDir
    $www = Join-Path $root 'www'; $tools = Join-Path $root 'tools'
    New-Item -ItemType Directory $www | Out-Null
    Assert-True ($null -eq [CcDash.Server]::ToolsDirFor($www)) 'no tools folder'
    Assert-True ($null -eq [CcDash.Server]::ToolsDirFor('')) 'no page folder'
    New-Item -ItemType Directory $tools | Out-Null
    Assert-Equal ([CcDash.Server]::ToolsDirFor($www)) $tools 'next to the page folder'
    Assert-Equal ([CcDash.Server]::ToolsDirFor("$www\")) $tools 'with a backslash at the end'
    # The route itself has a test with real requests. There a stand-in takes the place of Explorer, so its call is checked here.
    $code = Get-Content -Raw (Join-Path $RepoRoot 'src\Server.cs')
    Assert-True ($code -match '(?s)ShowFolder = dir =>.*?"explorer\.exe"\)\) \{ UseShellExecute = false \};\s*psi\.ArgumentList\.Add\(dir\);') 'Explorer gets the folder as one argument, with no shell'

    # The page: the button of the "Not signed in" note sends the header and says what happened.
    $html = Get-Content -Raw (Join-Path $RepoRoot 'www\index.html')
    Assert-True ($html -match '(?s)id="auth"[^>]*hidden>.*?<button type="button" class="btn" id="auth-open">.*?id="auth-open-note" role="status"') 'the button is in the note'
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $fn = [regex]::Match($js, '(?s)  function openToolsFolder\(btn, note, send\).*?\n  \}').Value
    Assert-True ($fn -and $js -match "openToolsFolder\(\`$\('auth-open'\), \`$\('auth-open-note'\), function \(u, o\) \{ return fetch\(u, o\); \}\)") 'the page code was found'
    $script = Join-Path (New-TempDir) 'open.js'
    [IO.File]::WriteAllText($script, @"
$fn
function run(answer) {
  var btn = { disabled: false }, note = { textContent: 'old' }, seen = '';
  return openToolsFolder(btn, note, function (u, o) {
    seen = o.method + ' ' + u + ' ' + JSON.stringify(o.headers) + ' ' + btn.disabled;
    return answer === null ? Promise.reject(new Error('down')) : Promise.resolve(answer);
  }).then(function () { console.log(seen + ' -> ' + note.textContent + ' ' + btn.disabled); });
}
run({ ok: true, status: 200 }).then(function () { return run({ ok: false, status: 429 }); })
  .then(function () { return run({ ok: false, status: 403 }); }).then(function () { return run(null); });
"@, $Utf8)
    $out = @(node $script)
    Assert-Equal $LASTEXITCODE 0 'node ran'
    $sent = 'POST /api/open-tools-folder {"X-Dash-Open":"1"} true -> '
    Assert-Equal $out[0] ($sent + 'Opened in Explorer. false') 'opened'
    Assert-Equal $out[1] ($sent + 'It was opened a moment ago. Try again in a minute. false') 'too soon'
    Assert-Equal $out[2] ($sent + 'Could not open the folder. false') 'refused'
    Assert-Equal $out[3] ($sent + 'Could not open the folder: the dashboard does not answer. false') 'no answer'
}
Test-Case 'cache: hot, cooling and cold with a 5-minute TTL, and cold starts' {
    $e = New-TestEnv; $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    $list = [System.Collections.Generic.List[CcDash.Step]]::new()
    $list.Add((New-TimedStep $T0 -Cw5 5000))
    $list.Add((New-TimedStep ($T0 + 60000) -Cw5 200))
    $list.Add((New-TimedStep ($T0 + 11 * 60000) -Cw5 90000))   # 10 min gap > 5 min TTL, writes cache = cold start
    $last = $T0 + 11 * 60000
    $ci = $an.CacheState($list, $last + 60000)
    Assert-Equal $ci.State 'hot' '1 min after'
    Assert-Equal $ci.TtlMs 300000 'ttl 5 min'
    Assert-Equal $ci.ExpiresAt ($last + 300000) 'expiry'
    Assert-Equal $ci.ColdStarts 1 'one cold start'
    Assert-Near $ci.RecacheUsd (90000 * 5.0 / 1e6) 'recache = cache write value of that step (opus-5-5 cw5 $5/M)' 1e-9
    Assert-Equal ($an.CacheState($list, $last + 4 * 60000)).State 'cooling' '4 min after'
    Assert-Equal ($an.CacheState($list, $last + 6 * 60000)).State 'cold' '6 min after'
    $ctx = 90000 + 100000 + 10
    Assert-Equal $ci.Context $ctx 'context of last step'
    Assert-Near $ci.WarmNextUsd ($ctx * 0.20 / 1e6) 'warm = ctx x cache read price' 1e-9
    Assert-Near $ci.ColdNextUsd ($ctx * 5.0 / 1e6) 'cold = ctx x 5-min write price' 1e-9
    Assert-Equal ($an.CacheState($null, $last)).State 'none' 'no steps'
}

Test-Case 'cache: 1-hour TTL is kept by reads and switched by 5-minute writes' {
    $e = New-TestEnv; $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    $list = [System.Collections.Generic.List[CcDash.Step]]::new()
    $list.Add((New-TimedStep $T0 -Cw1h 5000))
    $list.Add((New-TimedStep ($T0 + 30 * 60000)))                 # read only, 30 min later: still inside 1 h, no cold start
    $ci = $an.CacheState($list, $T0 + 30 * 60000 + 45 * 60000)
    Assert-Equal $ci.TtlMs 3600000 'ttl 1 h kept by a read'
    Assert-Equal $ci.State 'hot' '45 min after, 15 min left'
    Assert-Equal ($an.CacheState($list, $T0 + 30 * 60000 + 52 * 60000)).State 'cooling' '8 min left'
    Assert-Equal $ci.ColdStarts 0 'no cold start inside 1 h'
    Assert-Near $ci.ColdNextUsd ($ci.Context * 8.0 / 1e6) 'cold = 1-h write price' 1e-9
    $list.Add((New-TimedStep ($T0 + 31 * 60000) -Cw5 10))
    Assert-Equal ($an.CacheState($list, $T0 + 32 * 60000)).TtlMs 300000 'a 5-min write switches the TTL'
}

Test-Case 'session: /api/session detail splits tokens and value by category' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Uuid 'p1' -Ts $T0 -Content 'go'),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'm1' -Usage (New-Usage -In 10 -Cw5 1000 -Cw1h 0 -Cr 0 -Out 100) -Content @((New-ToolUse 't1' 'Edit'))),
        (New-AssistantLine -Ts ($T0 + 2000) -MsgId 'm2' -Usage (New-Usage -In 20 -Cw5 0 -Cw1h 500 -Cr 1000 -Out 200)),
        (New-CompactLine -Uuid 'c1' -Ts ($T0 + 2500))
    )
    Add-Lines (Get-SubagentPath $e 'S1') @((New-AssistantLine -Sid 'AG' -Ts ($T0 + 3000) -MsgId 'a1' -Side -Model 'claude-haiku-4-5' -Usage (New-Usage -In 5 -Cw5 0 -Cw1h 0 -Cr 400 -Out 40)))
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $d = ConvertTo-Plain ($an.Session('S1'))
    Assert-Equal $d.steps 3 'steps incl. subagent'
    Assert-Equal $d.tokens.cacheRead 1400 'cr'; Assert-Equal $d.tokens.cacheWrite5m 1000 'cw5'; Assert-Equal $d.tokens.cacheWrite1h 500 'cw1h'
    Assert-Equal $d.tokens.input 35 'in'; Assert-Equal $d.tokens.output 340 'out'
    $vs = $d.value.cacheRead + $d.value.cacheWrite5m + $d.value.cacheWrite1h + $d.value.input + $d.value.output
    Assert-Near $vs $d.valueUsd 'value parts sum to total' 1e-3
    Assert-Near $d.value.cacheWrite1h (500 * 8.0 / 1e6) 'cw1h priced at 1-h rate' 1e-6
    Assert-Equal $d.main.steps 2 'main steps'; Assert-Equal $d.sub.steps 1 'sub steps'
    Assert-Equal @($d.models).Count 2 'two models'
    Assert-Equal @($d.contextSeries).Count 2 'context series is main thread only'
    Assert-Equal @($d.compactions).Count 1 'compaction'
    Assert-Equal $d.prompts 1 'prompts'; Assert-Equal $d.tools[0].tool 'Edit' 'tools'
    Assert-Near $d.cacheHitRate (1400.0 / (1400 + 1500 + 35)) 'hit rate' 1e-3
    Assert-True ($null -ne $d.cache.state) 'cache block'
    Assert-Equal $an.Session('nope') $null 'unknown sid'
}

Test-Case 'report: cache hit rate, cold starts and per-session rollup' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'r1' -Usage (New-Usage -In 0 -Cw5 1000 -Cw1h 0 -Cr 0 -Out 10)),
        (New-AssistantLine -Ts ($T0 + 20 * 60000) -MsgId 'r2' -Usage (New-Usage -In 0 -Cw5 2000 -Cw1h 0 -Cr 0 -Out 10))
    )
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Report($T0 - 1000, $T0 + 3600000, 0, $null, 'all'))
    Assert-Equal $r.periods[0].coldStarts 1 'one cold start (20 min gap)'
    Assert-Near $r.periods[0].recacheUsd (2000 * 5.0 / 1e6) 'recache value' 1e-6
    Assert-Equal $r.periods[0].cacheHitRate 0 'no reads'
    Assert-Equal @($r.sessionsAll).Count 1 'one session row'
    Assert-Equal $r.sessionsAll[0].coldStarts 1 'session cold starts'
    Assert-Equal @($r.sessionsAll[0].perPeriod).Count 1 'perPeriod length = periods'
}

Test-Case 'report: the cold starts of the rows add up to the total, for every scope and project filter' {
    $e = New-TestEnv
    $line = { param([string]$Sid, [int]$Min, [string]$Id, [string]$Cwd, [switch]$Side) New-AssistantLine -Sid $Sid -Ts ($T0 + $Min * $MS_MIN) -MsgId $Id -Cwd $Cwd -Side:$Side -Usage (New-Usage -In 0 -Cw5 2000 -Cw1h 0 -Cr 0 -Out 10) }
    # S1 has a cold start in its main thread, and a subagent. S2 has two, in another project.
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $line S1 0 c1 'C:\work\alpha'), (& $line S1 20 c2 'C:\work\alpha'))
    Add-Lines (Get-SubagentPath $e 'S1') @((& $line S1 21 c3 'C:\work\alpha' -Side), (& $line S1 50 c4 'C:\work\alpha' -Side))
    Add-Lines (Get-TranscriptPath $e 'S2' 'C--work-beta') @((& $line S2 0 c5 'C:\work\beta'), (& $line S2 20 c6 'C:\work\beta'), (& $line S2 40 c7 'C:\work\beta'))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    foreach ($x in @('all', $null, 3), @('main', $null, 3), @('sub', $null, 0), @('all', 'C:\work\beta', 2), @('sub', 'C:\work\alpha', 0)) {
        $scope, $project, $want = $x
        $r = ConvertTo-Plain ($an.Report($T0 - 1000, $T0 + 2 * $MS_HOUR, 0, $(if ($project) { , (New-ProjectSet @($project)) } else { $null }), $scope))
        Assert-True (@($r.sessionsAll).Count -gt 0) "$scope $project : rows"
        Assert-Equal $r.periods[0].coldStarts $want "$scope $project : total"
        Assert-Equal ([int]($r.sessionsAll | Measure-Object coldStarts -Sum).Sum) $want "$scope $project : rows"
        Assert-Near ($r.sessionsAll | Measure-Object recacheUsd -Sum).Sum $r.periods[0].recacheUsd "$scope $project : cost" 1e-6
    }
}

Test-Case 'config: budgets accept numeric strings, bad values become null' {
    $c = [CcDash.Config]::FromJson('{"fiveHourBudgetUsd": "100", "weeklyBudgetUsd": "abc", "activeGapMinutes": 0}')
    Assert-Equal $c.FiveHourBudgetUsd 100 'string number'
    Assert-Equal $c.WeeklyBudgetUsd $null 'bad string'
    Assert-Equal $c.ActiveGapMinutes 5 'out-of-range gap keeps default'
}

# ---------------------------------------------------------------- 8. diff

function Invoke-Git([string]$Dir, [string[]]$GitArgs) {
    $out = & git -C $Dir @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $out" }
    $out
}
Test-Case 'diff: git repo returns repo=true and the changed lines (redacted)' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $repo = Join-Path (New-TempDir) 'repo'
    [void][IO.Directory]::CreateDirectory($repo)
    Invoke-Git $repo @('init', '-q')
    Invoke-Git $repo @('config', 'user.email', 'test@example.invalid')
    Invoke-Git $repo @('config', 'user.name', 'tester')
    Invoke-Git $repo @('config', 'commit.gpgsign', 'false')
    Invoke-Git $repo @('config', 'core.autocrlf', 'false')
    [IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "old`nkeep`n", $Utf8)
    Invoke-Git $repo @('add', '-A')
    Invoke-Git $repo @('commit', '-q', '-m', 'init')
    [IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "new`nkeep`nextra`npassword=hunter2`n", $Utf8)
    [IO.File]::WriteAllText((Join-Path $repo 'b.txt'), "untracked`n", $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S-D') @((New-AssistantLine -Sid S-D -Ts $T0 -MsgId 'd1' -Cwd $repo))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $e.Cfg.GitDiffFolders.Add($repo)
    $r = ConvertTo-Plain ($an.Diff('S-D'))
    Assert-Equal $r.source 'git' 'source'
    Assert-Equal $r.repo $true 'repo'
    Assert-Equal $r.cwd $repo 'cwd'
    Assert-True (-not [string]::IsNullOrWhiteSpace($r.branch)) 'branch'
    $lines = @($r.lines)
    Assert-True ($lines -contains '-old') 'has -old'
    Assert-True ($lines -contains '+new') 'has +new'
    Assert-True ($lines -contains '+extra') 'has +extra'
    Assert-True ($r.stat -like '*a.txt*') 'stat names the file'
    Assert-True (@($r.untracked) -contains 'b.txt') 'untracked file listed'
    Assert-True (-not ($lines -join "`n").Contains('hunter2')) 'secret in the diff is redacted'
    Assert-True (($lines -join "`n").Contains('+password=[redacted]')) 'redaction marker present'
    Assert-Equal $r.truncated $false 'not truncated'
    # found through a live session as well
    $e2 = New-TestEnv
    Write-LiveSession $e2 "$PID.json" $PID 'LIVE-D' 'busy' '' $repo
    $e2.Cfg.GitDiffFolders.Add($repo)
    $r2 = ConvertTo-Plain ([CcDash.Analytics]::new((New-LoadedStore $e2)).Diff('LIVE-D'))
    Assert-Equal $r2.repo $true 'repo via live session'
}
Test-Case 'incognito: report rows and feed items name their project, the folder of the session and the file of a tool' {
    $e = New-TestEnv
    $t = (Get-NowMs) - 5 * $MS_MIN
    Add-Lines (Get-TranscriptPath $e 'IA') @((New-UserLine -Sid IA -Uuid iau -Ts $t), (New-StdStepLine -Sid IA -Ts ($t + 1000) -MsgId iam))
    # Started in alpha, now in a folder of beta. The transcript is still in the folder of alpha.
    Add-Lines (Get-TranscriptPath $e 'IM') @((New-StdStepLine -Sid IM -Ts ($t + 2000) -MsgId im1), (New-StdStepLine -Sid IM -Ts ($t + 3000) -MsgId im2 -Cwd 'C:\work\Beta\sub'),
        (New-AssistantLine -Sid IM -Ts ($t + 4000) -MsgId im3 -Cwd 'C:\work\Beta\sub' -Content @((New-ToolUse 'it1' 'Edit' @{ file_path = 'C:/work/Gamma/x.txt' }), (New-ToolUse 'it2' 'Grep' @{ path = 'C:\work\Gamma'; pattern = 'x' }),
                (New-ToolUse 'it3' 'Read' @{ file_path = '..\y.txt' }), (New-ToolUse 'it4' 'Read' @{ file_path = '/c/z.txt' }), (New-ToolUse 'it5' 'Bash' @{ command = 'ls' }))))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $rows = @((ConvertTo-Plain ($an.Report($t - $MS_HOUR, $t + $MS_HOUR, 0, $null, 'all'))).sessionsAll)
    Assert-Equal $rows.Count 2 'rows'
    $feed = @((ConvertTo-Plain ($an.Feed(80))).items)
    foreach ($list in $rows, $feed) {
        foreach ($x in $list) { Assert-Equal $x.projectKey 'c:\work\alpha' 'project'; Assert-Equal $x.cwdKey $(if ($x.sid -eq 'IM') { 'c:\work\beta\sub' } else { 'c:\work\alpha' }) 'folder' }
    }
    $tools = @($feed | Where-Object kind -EQ 'tool')
    Assert-Equal (($tools | ForEach-Object { "$($_.hasPath) $($_.pathKey)" }) -join '|') 'True c:\work\gamma\x.txt|True c:\work\gamma|True c:\work\beta\y.txt|True |False ' 'files and folders of the tools'
}
Test-Case 'incognito: a Git diff names its folder and the top folder of its repository' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $repo = Join-Path (New-TempDir) 'Repo'
    $sub = Join-Path $repo 'Sub\deep'
    [void][IO.Directory]::CreateDirectory($sub)
    Invoke-Git $repo @('init', '-q')
    [IO.File]::WriteAllText((Join-Path $sub 'a.txt'), 'x', $Utf8)
    $e.Cfg.GitDiffFolders.Add($repo)
    Add-Lines (Get-TranscriptPath $e 'GT') @((New-AssistantLine -Sid GT -Ts $T0 -MsgId g1 -Cwd $repo))
    Add-Lines (Get-TranscriptPath $e 'GS') @((New-AssistantLine -Sid GS -Ts $T0 -MsgId g2 -Cwd $sub))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $top = ConvertTo-Plain ($an.Diff('GT')); $deep = ConvertTo-Plain ($an.Diff('GS'))
    $key = [CcDash.Store]::ProjectKey($repo)
    Assert-Equal $top.repo $true 'a repository'
    Assert-Equal $top.folder $key 'folder'; Assert-Equal $top.repoFolder $key 'top folder'
    Assert-Equal $deep.folder ([CcDash.Store]::ProjectKey($sub)) 'folder below'; Assert-Equal $deep.repoFolder $key 'top folder from below'
}
Test-Case 'incognito: a session says when its project folder is a drive root or the home folder' {
    foreach ($c in @('C:\', $true), @('c:/', $true), @('D:\', $true), @('\\server\share', $true), @('C:\Homes\ann', $true), @('c:/homes/ANN/', $true), @('C:\Homes', $true),
        @('C:\Homes\ann\work', $false), @('C:\Homes\anna', $false), @('C:\Homes\an', $false), @('C:\work', $false), @('\\server\share\work', $false), @('', $false)) {
        Assert-Equal ([CcDash.Store]::IsBroadFolder($c[0], 'C:\Homes\ann')) $c[1] "folder '$($c[0])'"
    }
    Assert-True (-not [CcDash.Store]::IsBroadFolder('C:\work', '')) 'no home folder known'
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'BR') @((New-StdStepLine -Sid BR -Ts $T0 -MsgId br1 -Cwd 'C:\'))
    Add-Lines (Get-TranscriptPath $e 'BW') @((New-StdStepLine -Sid BW -Ts $T0 -MsgId bw1 -Cwd 'C:\work\alpha'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    Assert-Equal (ConvertTo-Plain ($an.Session('BR'))).broadFolder $true 'drive root'
    Assert-Equal (ConvertTo-Plain ($an.Session('BW'))).broadFolder $false 'normal folder'
}
Test-Case 'incognito: the page shows nothing of a hidden project, also for its other sessions' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    # Everything of the hidden project has "hushed" in it. HA is the incognito session, HB and HC (in a subfolder) are not.
    # OK works next door, and also on a file of the hidden project.
    $e = New-TestEnv
    $t = [Math]::Max((Get-NowMs) - 2 * $MS_MIN, [DateTimeOffset]::new([DateTime]::Today).ToUnixTimeMilliseconds())
    $i = 0
    foreach ($x in @('HA', 'C:\work\hushed'), @('HB', 'C:\work\hushed'), @('HC', 'C:\work\hushed\hushed-sub'), @('OK', 'C:\work\hush')) {
        $sid, $cwd = $x; $i++
        $word = if ($sid -eq 'OK') { 'plain' } else { 'hushed' }
        $files = @("$cwd\$word-$sid.txt"); if ($sid -eq 'OK') { $files += 'C:\work\hushed\hushed-other.txt' }
        $dir = $cwd -replace '[^A-Za-z0-9]', '-'
        $n = 0
        Add-Lines (Get-TranscriptPath $e $sid $dir) @((New-TitleLine $sid "$word title $sid"), (New-UserLine -Sid $sid -Uuid "u$sid" -Ts ($t + $i) -Cwd $cwd -Content "$word prompt $sid"),
            (New-StdStepLine -Sid $sid -Ts ($t + 10 + $i) -MsgId "m$sid" -Cwd $cwd -Tools @((New-TextBlock "$word reply $sid"); New-ToolUse "x$sid" "mcp__srv__${word}_look" @{ }; foreach ($f in $files) { New-ToolUse "t$sid$($f.Length)" 'Edit' @{ file_path = $f } }))
            foreach ($f in $files) { $n++; New-EditResultLine -Sid $sid -Uuid "e$sid$n" -Ts ($t + 20 + $i) -Cwd $cwd -Result @{ filePath = $f; structuredPatch = @((New-Patch @('+x'))) } })
    }
    Write-LiveSession $e "$PID.json" $PID 'HB' 'busy' 'hushed live name' 'C:\work\hushed'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $from = $t - $MS_HOUR; $to = $t + $MS_HOUR
    $answers = [ordered]@{
        '/api/live' = $an.Live(); '/api/feed' = $an.Feed(80); '/api/projects?from=1' = $an.Projects($from, $to)
        '/api/report?from=1' = $an.Report($from, $to, $t + 12, (New-ProjectSet @('c:\work\hushed', 'c:\work\hushed\hushed-sub', 'c:\work\hush')), 'all')
        '/api/session?sid=HB' = $an.Session('HB'); '/api/session?sid=HC' = $an.Session('HC'); '/api/session?sid=OK' = $an.Session('OK')
    }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $mask = [regex]::Match($js, '(?s)  function privacyEntry\(root, sid\).*?(?=  /\*\* Shows a change at once)').Value
    $shortPath = [regex]::Match($js, '(?s)  function shortPath\(p\).*?\n  \}').Value
    $hiddenDiff = [regex]::Match($js, '(?s)  function hiddenDiff\(sid\).*?(?=  function sessionWho\()').Value
    $toolsTable = [regex]::Match($js, '(?s)  function toolsTable\(.*?(?=  function footnotes\()').Value
    $cacheCounts = [regex]::Match($js, '(?s)  function cacheNow\(c\).*?(?=  function ttlLabel\()').Value
    Assert-True ($mask -like '*function applyPrivacy(url, d)*' -and $hiddenDiff -and $toolsTable -and $cacheCounts) 'the page code was found'
    Assert-True ($js -match 'return applyPrivacy\(url, d\);') 'every answer goes through it'
    Assert-True ($js -match "var copy = \`$\('report'\)\.cloneNode\(true\);") 'the export takes what the masked page shows'
    $dir = New-TempDir
    [IO.File]::WriteAllText((Join-Path $dir 'answers.json'), ('{' + (($answers.Keys | ForEach-Object { (ConvertTo-Json $_) + ':' + [CcDash.J]::ToJson($answers[$_]) }) -join ',') + '}'), $Utf8)
    $script = Join-Path $dir 'mask.js'
    [IO.File]::WriteAllText($script, @"
var assert = require('assert');
var text = require('fs').readFileSync(require('path').join(__dirname, 'answers.json'), 'utf8');
function num(v) { return typeof v === 'number' && isFinite(v) ? v : 0; }
function savePrivacy() { }
var HIDDEN = '-', privacy = {}, cards = [], message = '';
function findSession(sid) { return cards.filter(function (x) { return x.sid === sid; })[0] || null; }
function renderDiffMsg(m) { message = m; }
$shortPath
$mask
$hiddenDiff
var HOUR = 3600000;
function nowMs() { return $t; }
$cacheCounts
var SHOW_ROWS = 10;
function h(tag, props) { return { tag: tag, props: props, kids: Array.prototype.slice.call(arguments, 2) }; }
function fmtInt(v) { return String(v); }
function fmtPct(v) { return String(v); }
function collapsible(x) { return x; }
$toolsTable
function answers(entry, times) {
  privacy = entry ? { HA: entry } : {};
  var all = JSON.parse(text);
  Object.keys(all).forEach(function (url) { for (var i = 0; i < times; i++) applyPrivacy(url, all[url]); });
  return all;
}
// The keys stay in the data of the page, but nothing shows them.
function shown(d) { return JSON.stringify(d, function (k, v) { return k === 'projectKey' || k === 'cwdKey' ? undefined : v; }); }
function sids(list) { return list.map(function (x) { return x.sid; }).filter(function (x, i, a) { return a.indexOf(x) === i; }).sort().join(); }
var on = { on: true, hideProject: true, projectKey: 'c:\\work\\hushed', below: true };

[1, 2].forEach(function (times) {
  var all = answers(on, times);
  Object.keys(all).forEach(function (url) { assert.ok(shown(all[url]).indexOf('hushed') < 0, url + ' names the hidden project'); });
  var report = all['/api/report?from=1'], live = all['/api/live'];
  assert.strictEqual(sids(report.sessionsAll), 'HA,OK');
  assert.strictEqual(report.projectsAll.length, 1);
  assert.strictEqual(report.sessionsTotal, 4);
  assert.ok(report.toolsHidden && !report.toolsAll.length && report.periods.every(function (p) { return !p.tools.length; }));
  assert.ok(/^Left out/.test(toolsTable(report, report.periods, true).props.text));
  assert.strictEqual(all['/api/projects?from=1'].projects.length, 1);
  assert.strictEqual(sids(all['/api/feed'].items), 'OK');
  assert.strictEqual(all['/api/feed'].items.filter(function (x) { return x.kind === 'tool'; }).length, 2);
  assert.strictEqual(live.touched.map(function (f) { return f.name; }).join(), 'plain-OK.txt');
  assert.strictEqual(sids(live.sessions), 'HA,HB,HC,OK');
  assert.strictEqual(cacheCounts(live.sessions).next.name, 'Private session');
  assert.strictEqual(all['/api/session?sid=OK'].name, 'plain title OK');
  cards = live.sessions;
  assert.ok(hiddenDiff('HA') && message === 'Hidden: this session is incognito.');
  assert.ok(hiddenDiff('HB') && message === 'Hidden: an incognito session uses this project.');
  assert.ok(hiddenDiff('HC'), 'the session in a subfolder');
  assert.ok(!hiddenDiff('OK'), 'the project next door');
});

// Off, or without the project: the other sessions stay as they are.
assert.strictEqual(shown(answers({ on: false, hideProject: true, projectKey: on.projectKey }, 1)), shown(JSON.parse(text)));
var own = answers({ on: true, hideProject: false, projectKey: on.projectKey }, 1);
assert.strictEqual(sids(own['/api/report?from=1'].sessionsAll), 'HA,HB,HC,OK');
// With the real amount in the reports, the hidden project and its subfolder are one row under the user's name for it.
var named = answers({ on: true, hideProject: true, projectKey: on.projectKey, below: true, name: 'Side work', reportCost: true }, 1)['/api/report?from=1'], real = JSON.parse(text)['/api/report?from=1'];
var total = function (list) { return list.reduce(function (a, p) { return a + p.valueUsd; }, 0).toFixed(4); };
assert.ok(shown(named).indexOf('hushed') < 0 && JSON.stringify(named.projectsAll).indexOf('hushed') < 0);
assert.deepStrictEqual(named.projectsAll.map(function (p) { return p.sessions + (p.project === 'Side work' ? ' named' : ''); }), ['3 named', '1']);
assert.strictEqual(total(named.projectsAll), total(real.projectsAll));
assert.strictEqual(named.periods.map(function (p) { return total(p.projects); }).join(), real.periods.map(function (p) { return total(p.projects); }).join());
assert.ok(!named.projectsLeftOut && sids(named.sessionsAll) === 'HA,OK');
assert.strictEqual(named.sessionsAll.filter(function (x) { return x.sid === 'HA'; })[0].project, 'Side work');
assert.strictEqual(sids(own['/api/feed'].items), 'HB,HC,OK');

// The tools of an incognito session are in the counts too, so the table is out also when no project is hidden.
var ownReport = own['/api/report?from=1'];
assert.ok(ownReport.toolsHidden && !ownReport.toolsAll.length && ownReport.periods.every(function (p) { return !p.tools.length; }));
assert.ok(/^Left out/.test(toolsTable(ownReport, ownReport.periods, true).props.text));
var off = answers({ on: false }, 1)['/api/report?from=1'];
assert.ok(JSON.stringify(toolsTable(off, [], false)).indexOf('hushed_look') > 0, 'the tools show when no session is incognito');

// An entry of an earlier version covers only the folder itself. Its files are in the folders below too.
var old = { on: true, hideProject: true, projectKey: on.projectKey }, before = answers(old, 2);
assert.strictEqual(sids(before['/api/report?from=1'].sessionsAll), 'HA,HC,OK');
assert.ok(before['/api/session?sid=HB'].incognito.byProject && !before['/api/session?sid=HC'].incognito);
assert.ok(fileHidden({ folder: 'c:\\work\\hushed\\src' }) && !fileHidden({ folder: 'c:\\work\\hush' }));

// The box: on by default, but not for a drive root or the home folder, and not without a folder.
var usual = { projectKey: 'c:\\work\\hush', broadFolder: false }, broad = { projectKey: 'c:\\', broadFolder: true };
assert.ok(hidesProject({}, usual) && hidesProject(old, usual) && !hidesProject({ hideProject: false }, usual));
assert.ok(!hidesProject({}, broad) && !hidesProject(old, broad) && hidesProject({ hideProject: true, below: true }, broad));
assert.ok(!hidesProject({}, { projectKey: '' }) && hidesProject(on, { projectKey: null }));

// The folder that the form names: as on the cards, in the spelling of the session's folder when the page has it.
assert.strictEqual(folderText('c:\\users\\someone\\code\\app', 'C:\\Users\\Someone\\Code\\App'), '~\\Code\\App');
assert.strictEqual(folderText('c:\\users\\someone\\code\\app', 'C:/Users/Someone/Code/App/src'), '~\\Code\\App');
assert.strictEqual(folderText('c:\\users\\someone\\code', 'D:\\Work\\Other'), '~\\code');
assert.strictEqual(folderText('c:\\users\\someone\\code', ''), '~\\code');
assert.strictEqual(folderText('d:\\', 'D:\\Work'), 'D:\\');
assert.strictEqual(folderText('', 'D:\\Work'), '');

// Undo from another session: every entry that covers it, and no other. The incognito sessions stay incognito.
privacy = { a: { on: true, hideProject: true, projectKey: 'c:\\work\\hushed', below: true }, b: { on: true, hideProject: true, projectKey: 'c:\\work', below: true },
  c: { on: true, hideProject: true, projectKey: 'c:\\work\\hushed\\hushed-sub' }, d: { on: true, hideProject: true, projectKey: 'c:\\work\\hushed' },
  e: { on: true, hideProject: true, projectKey: 'd:\\far', below: true }, f: { on: true, hideProject: true, projectKey: 'c:\\other', below: true } };
var hc = JSON.parse(text)['/api/session?sid=HC'];
hc.cwdKey = 'd:\\far\\x';
applyPrivacy('/api/session', hc);
assert.ok(hc.incognito.byProject && hiddenBy(hc).length === 4);
showProjectAgain(hc);
assert.strictEqual(Object.keys(privacy).filter(function (k) { return privacy[k].hideProject; }).join(), 'd,f');
assert.ok(Object.keys(privacy).every(function (k) { return privacy[k].on; }) && !rowHidden(hc) && !hiddenBy(hc).length);

// A row with no project is hidden while a project is.
privacy = { HA: on };
var odd = function () { return [{ sid: 'odd', project: '(unknown)', projectKey: '' }]; };
assert.strictEqual(applyPrivacy('/api/report', { sessionsAll: odd(), projectsAll: odd() }).sessionsAll.length, 0);
assert.strictEqual(applyPrivacy('/api/projects', { projects: odd() }).projects.length, 0);
assert.strictEqual(applyPrivacy('/api/feed', { items: odd() }).items.length, 0);
assert.strictEqual(applyPrivacy('/api/live', { sessions: odd() }).sessions[0].project, 'Private');
var kin = { sid: 'k', projectKey: 'c:\\work\\hushed', name: 'hushed' };
assert.strictEqual(applyPrivacy('/api/live', { sessions: [{ sid: 'f', projectKey: 'c:\\work\\hush', forkOf: kin }] }).sessions[0].forkOf, null);
var links = applyPrivacy('/api/session', { sid: 'f', projectKey: 'c:\\work\\hush', links: { parent: kin, children: [kin] } }).links;
assert.ok(links.parent === null && links.children.length === 0);

// Git: the whole repository counts.
function git(folder, repoFolder) {
  var d = applyPrivacy('/api/diff', { source: 'git', repo: true, folder: folder, repoFolder: repoFolder, branch: 'b', stat: 's', lines: ['+x'], untracked: ['u'] });
  return d.repo ? d.lines.length === 1 : !(d.lines.length || d.untracked.length || d.stat || d.branch) && (/hidden project$/.test(d.reason) ? 'hidden' : d.reason);
}
assert.strictEqual(git('c:\\work\\hushed', 'c:\\work\\hushed'), 'hidden');
assert.strictEqual(git('c:\\work\\hushed\\sub', 'c:\\work\\hushed\\sub'), 'hidden');
assert.strictEqual(git('c:\\work\\hush', 'c:\\work'), 'hidden');
assert.strictEqual(git('c:\\work\\hush', null), 'Hidden while a project is hidden');
assert.strictEqual(git(null, null), 'Hidden while a project is hidden');
assert.strictEqual(git('c:\\work\\hushed', null), 'hidden');
assert.strictEqual(git('c:\\work\\hush', 'c:\\work\\hush'), true);
privacy = {};
assert.strictEqual(git('c:\\work\\hushed', null), true);
console.log('ok');
"@, $Utf8)
    $out = @(node $script 2>&1)
    Assert-Equal "$($out[-1])" 'ok' "node: $($out -join ' ')"
}
Test-Case 'diff: non-repo, unknown session and missing directory return repo=false' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $parent = New-TempDir
    $e.Cfg.GitDiffFolders.Add($parent)
    $plain = Join-Path $parent 'plain'
    [void][IO.Directory]::CreateDirectory($plain)
    $old = $env:GIT_CEILING_DIRECTORIES
    $env:GIT_CEILING_DIRECTORIES = $parent
    try {
        Add-Lines (Get-TranscriptPath $e 'S-N') @((New-AssistantLine -Sid S-N -Ts $T0 -MsgId 'n1' -Cwd $plain))
        Add-Lines (Get-TranscriptPath $e 'S-M') @((New-AssistantLine -Sid S-M -Ts $T0 -MsgId 'n2' -Cwd (Join-Path $parent 'missing')))
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        $an = [CcDash.Analytics]::new($s)
        Assert-Equal (ConvertTo-Plain ($an.Diff('S-N'))).repo $false 'non-repo'
        Assert-Equal (ConvertTo-Plain ($an.Diff('S-M'))).repo $false 'missing dir'
        Assert-Equal (ConvertTo-Plain ($an.Diff('nope'))).repo $false 'unknown sid'
        Assert-Equal (ConvertTo-Plain ($an.Diff([NullString]::Value))).repo $false 'null sid'
    }
    finally { $env:GIT_CEILING_DIRECTORIES = $old }
}

Test-Case 'redact: camelCase and glued keys, escaped JSON, mysql, SecureString, Stripe' {
    $cases = [ordered]@{
        'PGPASSWORD=pgS3cretVal'                         = 'pgS3cretVal'
        'adminPassword=adm1nPw'                          = 'adm1nPw'
        'dbPassword = "dbPw123"'                         = 'dbPw123'
        'accessToken: "acc3ssTok"'                       = 'acc3ssTok'
        'apiToken=ap1Tok'                                = 'ap1Tok'
        '{"refreshToken":"r3fresh"}'                     = 'r3fresh'
        '{\"password\": \"esc4ped\"}'                    = 'esc4ped'
        'mysql -u root -phunt3r2abc mydb'                = 'hunt3r2abc'
        '$p = ConvertTo-SecureString "pl4inPw" -AsPlainText -Force' = 'pl4inPw'
        'key sk_live_51Habcdefghijklmnop end'            = 'sk_live_51Habcdefghijklmnop'  # gitleaks:allow (fake test fixture)
        'x-api-key: k3yValue1'                           = 'k3yValue1'
    }
    foreach ($k in $cases.Keys) {
        $r = [CcDash.Analytics]::Redact($k)
        Assert-True (-not $r.Contains($cases[$k])) "masked in: $k -> $r"
        Assert-True ($r.Contains('[redacted]')) "marker in: $k"
    }
    foreach ($t in @('tokenizer: bpe', 'outputTokens: 5', 'totalTokens=12', 'mysql -p mydb', 'secretary = Ann')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
}
Test-Case 'redact: long underscore chains stay fast (no backtracking blow-up)' {
    $text = ('a_' * 20000) + '=x'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void][CcDash.Analytics]::Redact($text)
    $sw.Stop()
    Assert-True ($sw.ElapsedMilliseconds -lt 1000) "took $($sw.ElapsedMilliseconds) ms"
}
# The samples are built from pieces, so that no secret scanner takes them for real ones.
Test-Case 'redact: a secret key inside the value of another key is masked' {
    $v = 'Zq9' * 3; $pw = 'PASS' + 'WORD'; $tok = 'tok' + 'en'; $auth = 'Author' + 'ization'; $bearer = 'Bea' + 'rer'
    $cases = @(
        @(('$env:DB_' + $pw + "='$v'"), ('$env:DB_' + $pw + '=[redacted]')),
        @("env: DB_$pw=$v", "env: DB_$pw=[redacted]"),
        @("a: b: c: $tok=$v", "a: b: c: $tok=[redacted]"),
        @("{`"env`":{`"DB_$pw`":`"$v`",`"x`":1}}", "{`"env`":{`"DB_$pw`":[redacted],`"x`":1}}"),
        @("https://example.com/a?x=1&access_$tok=$v", "https://example.com/a?x=1&access_$tok=[redacted]"),
        @("${auth}: $bearer $v", "${auth}: $bearer [redacted]"),
        @("curl -H '${auth}: Basic $v' https://example.com", "curl -H '${auth}: Basic [redacted]' https://example.com"),
        @("tool --$($pw.ToLower()) $v run", "tool --$($pw.ToLower()) [redacted] run"),
        @("tool --db_$($pw.ToLower())=$v run", "tool --db_$($pw.ToLower())=[redacted] run"),
        @("$($pw.ToLower()) := `"$v`"", "$($pw.ToLower()) := [redacted]")
    )
    foreach ($c in $cases) {
        $r = [CcDash.Analytics]::Redact($c[0])
        Assert-Equal $r $c[1] 'masked'
        Assert-Equal ([CcDash.Analytics]::Redact($r)) $r 'idempotent'
    }
    foreach ($t in @('$env:PATH = ''C:\tools''', 'env: NODE_ENV=production', 'a: b: tokenizer=bpe', '{"env":{"max_tokens":4096}}', 'https://example.com/a?page=2&max_tokens=5',
            "${auth}: see the docs", "${auth}: $bearer tokens are sent", ("${auth}: $bearer " + '$value'), 'tool --path x run', 'tool --max_tokens=5 run', 'count := 5')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
}
Test-Case 'redact: PGP private key blocks are masked, public ones are not' {
    $body = "`nmade-up-body`n"
    $private = '-----BEGIN PGP ' + 'PRIVATE KEY BLOCK-----' + $body + '-----END PGP ' + 'PRIVATE KEY BLOCK-----'
    Assert-Equal ([CcDash.Analytics]::Redact("before $private after")) 'before [redacted] after' 'private'
    $public = $private.Replace('PRIVATE', 'PUBLIC')
    Assert-Equal ([CcDash.Analytics]::Redact($public)) $public 'public'
}
Test-Case 'redact: passphrases, encryption keys and cookies are masked, session ids are not' {
    $v = 'Zq9' * 3
    foreach ($k in @('passphrase: ', 'SSH_PASSPHRASE=', 'ENCRYPTION_KEY=', 'encryptionKey = ', 'encryption key: ', 'SESSION_COOKIE=', 'authCookie: ', 'sessionToken: ', 'tool --passphrase ')) {
        Assert-Equal ([CcDash.Analytics]::Redact($k + $v)) ($k + '[redacted]') "masked: $k"
    }
    Assert-Equal ([CcDash.Analytics]::Redact("curl -H 'Cookie: a=$v; b=$v' https://example.com")) "curl -H 'Cookie: [redacted]' https://example.com" 'the whole cookie list'
    foreach ($t in @("sessionId: $v", "session_id=$v", "sid=$v", 'cookieBanner: on', 'cookies: 5', 'Cookie settings are saved', 'passphrases: 3', 'The encryption key is stored elsewhere')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
}
Test-Case 'redact: a token as the user of a URL is masked, a normal user is not' {
    $long = 'Ab1' * 8; $short = 'gl' + 'pat-' + 'Ab1'
    foreach ($u in $long, $short) {
        Assert-Equal ([CcDash.Analytics]::Redact("git clone https://$u@example.com/x.git")) 'git clone https://[redacted]@example.com/x.git' 'user only'
        Assert-Equal ([CcDash.Analytics]::Redact("https://${u}:x@example.com/x.git")) 'https://[redacted]:[redacted]@example.com/x.git' 'user and password'
    }
    foreach ($t in @('ssh://git@example.com/x', 'https://some-user@example.com/x', 'https://a-long-host-name.example.com:8080/@scope/name', 'https://example.com/?mail=a.long.address.name@example.com')) {
        Assert-Equal ([CcDash.Analytics]::Redact($t)) $t "unchanged: $t"
    }
}
Test-Case 'redact: a long line with thousands of pairs is fast, and one with too many keys is hidden' {
    $tok = 'tok' + 'en'; $v = 'Zq9' * 3
    $pairs = 'a=b&' * 50000
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = [CcDash.Analytics]::Redact($pairs + "$tok=$v")
    $sw.Stop()
    Assert-True ($r -ceq ($pairs + "$tok=[redacted]")) 'the pairs stay, the secret at the end is masked'
    Assert-True ($sw.ElapsedMilliseconds -lt 2000) "took $($sw.ElapsedMilliseconds) ms"
    $r = [CcDash.Analytics]::Redact(('a=' * ([CcDash.Analytics]::RedactMaxKeys + 1)) + "b $tok=$v")
    Assert-True ($r.StartsWith('[hidden: ') -and -not $r.Contains($v)) 'nothing is shown above the limit'
}
# Each case: the text, and what is left of it. The second list stays as it is.
function Assert-Masked($Cases, $Same) {
    foreach ($c in $Cases) { Assert-Equal ([CcDash.Analytics]::Redact($c[0])) $c[1] 'masked' }
    foreach ($s in $Same) { Assert-Equal ([CcDash.Analytics]::Redact($s)) $s "unchanged: $s" }
}
Test-Case 'redact: a key can start with an underscore or a digit' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'
    Assert-Masked @(
        @("//registry.example.com/:_auth$($tok.Replace('t', 'T'))=$v", "//registry.example.com/:_auth$($tok.Replace('t', 'T'))=[redacted]"),
        @("_$pw=$v", "_$pw=[redacted]"),
        @("__$tok = '$v'", "__$tok = [redacted]"),
        @("2FA_SEC$('RET')=$v", "2FA_SEC$('RET')=[redacted]"),
        @("{`"_$pw`":`"$v`"}", "{`"_$pw`":[redacted]}")
    ) @('12:30:45', '_max_tokens=5', '__name__ = "main"', '_tokenizer: bpe', '3: three', 'C:\work\alpha\a.txt:12: x = 1', '@@ -1,2 +3,4 @@', '2024-01-02T10:20:30Z', '{"1":"one","_id":7}')
}
Test-Case 'redact: the value after a type is masked' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Masked @(
        @("${pw}: str = `"$v`"", "${pw}: str = $m"),
        @("${pw}: str = $v", "${pw}: str = $m"),
        @("${pw}: str=`"$v x`"", "${pw}: str=$m"),
        @("const ${tok}: string = '$v';", "const ${tok}: string = $m;"),
        @("let ${tok}: string | null = '$v';", "let ${tok}: string | null = $m;"),
        @("${tok}: Optional[str] = '$v'", "${tok}: Optional[str] = $m"),
        @("${tok}: Dict[str, str] = '$v'", "${tok}: $m"),
        @("const ${tok}: &'static str = `"$v`";", "const ${tok}: $m;"),
        @("def f(${pw}: str = '$v', user: str = 'ann')", "def f(${pw}: str = $m, user: str = 'ann')")
    ) @("def f(${pw}: str, user: str = 'ann')", 'name: str = "ann"', 'const count: number = 5;', 'max_tokens: int = 4096', 'tokenizer: str = "bpe"')
}
Test-Case 'redact: comparisons and lambdas are not assignments' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'
    Assert-Masked @(
        @("'$pw' => '$v'", "'$pw' => [redacted]"),
        @(":$tok => `"$v`",", ":$tok => [redacted],"),
        @("if ($tok === '$v')", "if ($tok === [redacted])"),
        @("if ($tok === other) $pw = $v", "if ($tok === other) $pw = [redacted]")
    ) @("if ($tok === expected) {", "if ($tok == expected) {", "if ($tok !== expected) {", "if ($pw != other) {", "list.map($tok => $tok.Length)", "$tok => { use(it); }",
        'if (count == 3)', '$h = @{ Name = ''x''; Count = 3 }', "'name' => 'ann'")
}
Test-Case 'redact: a value that ends in "=" before a closing quote does not start a second value' {
    $v = 'Zq9' * 3; $w = 'Xw7' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'; $ak = 'Account' + 'Key'; $m = '[redacted]'
    Assert-Masked @(
        @("conn = `"Server=localhost;$ak=$v==`"`n$pw = `"$w`"", "conn = `"Server=localhost;$ak=$m`"`n$pw = $m"),
        @("connect(`"Server=localhost;$ak=$v==`", $pw=`"$w`")", "connect(`"Server=localhost;$ak=$m`", $pw=$m)"),
        @("connect('Server=localhost;$ak=$v=', $pw='$w')", "connect('Server=localhost;$ak=$m', $pw=$m)"),
        @("`"${tok}: $v=`", $pw=`"$w`"", "`"${tok}: $m`", $pw=$m"),
        @("${pw}: str=`"$v`nnext `"line`"", "${pw}: str=$m")
    ) @("title = `"a=b==`"`nname = `"ann`"", 'name: str="ann"')
}
Test-Case 'redact: a value that starts with "=" and a literal after a comparison are masked' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Masked @(
        @("$tok==$v", "$tok==$m"),
        @("$pw===$v end", "$pw===$m end"),
        @("$tok=='$v'", "$tok==$m"),
        @("[ `"`$API_$($tok.ToUpper())`" == $v ]", "[ `"`$API_$($tok.ToUpper())`" == $m ]"),
        @("if [[ `$$pw == $('abcde' * 4) ]]; then", "if [[ `$$pw == $m ]]; then"),
        @("$tok => $v,", "$tok => $m,"),
        @("$tok=>$v", "$tok=>$m"),
        @("$tok == $('ab1' * 300) end", "$tok == $m end")
    ) @("$tok == other.$tok", "if ($tok == getValue(1)) {", "if ($tok == null) {", "[ `"`$$pw`" == `$expected1 ]", "$tok => $tok.Length", "$tok => https://example.com/docs/page1",
        'count==3', 'if (a==b) {')
}
Test-Case 'redact: a secret flag inside a quoted command is masked' {
    $v = 'Zq9' * 3; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Masked @(
        @("bash -c `"tool --db_$pw $v run`"", "bash -c `"tool --db_$pw $m run`""),
        @("sh -c 'tool --db_$pw $v run'", "sh -c 'tool --db_$pw $m run'"),
        @("pwsh -Command `"Set-It -Db$($pw.Replace('p', 'P')) $v -Force`"", "pwsh -Command `"Set-It -Db$($pw.Replace('p', 'P')) $m -Force`""),
        @("pwsh -Command 'Set-It -Db$($pw.Replace('p', 'P')) `"$v x`" -Force'", "pwsh -Command 'Set-It -Db$($pw.Replace('p', 'P')) $m -Force'")
    ) @('bash -c "tool --max_tokens 5 run"', "sh -c 'tool --out_file a.txt'", 'git commit -m "a - b"')
}
Test-Case 'redact: the quoted argument of a call after a secret key is masked' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Masked @(
        @("$pw = Wrap(`"$v`")", "$pw = Wrap($m)"),
        @("${tok}: wrap.text('$v x'),", "${tok}: wrap.text($m),")
    ) @('name = Wrap("ann")')
}
Test-Case 'redact: long lines of typed values, comparisons and flags stay fast' {
    $tok = 'tok' + 'en'; $pw = 'pass' + 'word'
    foreach ($part in "${pw}: str=`"", "${pw}: str='a' ", "$tok=>", "$tok == a1", "$tok==", "$pw = f(`"", ' -a "', ' --a_b "c" ') {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $text = [CcDash.Analytics]::Redact($part * 20000)
        $sw.Stop()
        Assert-True ($sw.ElapsedMilliseconds -lt 2000) "$part took $($sw.ElapsedMilliseconds) ms"
        # A pattern that runs out of its time gives up early, and the page then hides the whole text.
        Assert-True (-not $text.Contains('[hidden:')) "$part was not checked in time"
    }
}
Test-Case 'redact: a passphrase of several words and an open quote are masked to the end of the line' {
    $v = 'Zq9' * 3; $tok = 'tok' + 'en'; $pw = 'pass' + 'word'; $phrase = 'pass' + 'phrase'; $words = 'correct', 'horse', 'battery' -join ' '
    Assert-Masked @(
        @("${phrase}: $words`nnext line", "${phrase}: [redacted]`nnext line"),
        @("SSH_$($phrase.ToUpper())=$words", "SSH_$($phrase.ToUpper())=[redacted]"),
        @("-${phrase}: $words", "-${phrase}: [redacted]"),
        @("{`"$phrase`":`"$words`",`"x`":1}", "{`"$phrase`":[redacted],`"x`":1}"),
        @("tool --$phrase=$v run", "tool --$phrase=[redacted] run"),
        @("$pw = `"$v and more`nnext line", "$pw = [redacted]`nnext line"),
        @("$tok='$v and more`nnext line", "$tok=[redacted]`nnext line"),
        @("{\`"$tok\`": \`"$v and more", "{\`"$tok\`": [redacted]"),
        @("tool --$pw `"$v and more", "tool --$pw [redacted]")
    ) @("passphrases: one two three", 'title: "an open quote', "note = 'an open quote", 'The passphrase is stored elsewhere')
}
Test-Case 'redact: a cookie list with a quoted value and other Authorization headers are masked' {
    $v = 'Zq9' * 3; $auth = 'Author' + 'ization'; $m = '[redacted]'
    Assert-Masked @(
        @("Cookie: a=`"$v`"; b=$v", "Cookie: $m"),
        @("Cookie: a=1; b=`"$v`"; c=$v`nHost: example.com", "Cookie: $m`nHost: example.com"),
        @("curl -H 'Cookie: a=`"$v`"; b=$v' https://example.com", "curl -H 'Cookie: $m' https://example.com"),
        @("curl -H `"Cookie: a=\`"$v\`"; b=$v`" https://example.com", "curl -H `"Cookie: $m`" https://example.com"),
        @("curl -H `"Cookie: a=$v`" -H `"X: y`" https://example.com", "curl -H `"Cookie: $m`" -H `"X: y`" https://example.com"),
        @("${auth}: $v", "${auth}: $m"),
        @("${auth}: $('abcde' * 5)", "${auth}: $m"),
        @("curl -H '${auth}: $v' https://example.com", "curl -H '${auth}: $m' https://example.com"),
        @("{`"$auth`":`"$v`",`"x`":1}", "{`"$auth`":`"$m`",`"x`":1}"),
        @("${auth}: ApiKey $v", "${auth}: ApiKey $m"),
        @("${auth}: Custom $v", "${auth}: Custom $m"),
        @("${auth}: Digest username=`"ann`", realm=`"r`", response=`"$v`"", "${auth}: Digest $m"),
        @("curl -H '${auth}: Digest username=`"ann`", response=`"$v`"' https://example.com", "curl -H '${auth}: Digest $m' https://example.com")
    ) @("${auth}: see the docs", "${auth}: required", "${auth}: https://example.com/docs/page1", "$auth = getHeader(request1)", "${auth}: Digest is an old scheme",
        "${auth}: string = null", 'Cookie settings: a="b"; c=d')
}
Test-Case 'redact: a flag with an underscore takes the next word' {
    $v = 'Zq9' * 3; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Masked @(
        @("tool --db_$pw $v run", "tool --db_$pw $m run"),
        @("tool --db_$pw '$v x' run", "tool --db_$pw $m run"),
        @("tool --aws_secret_access_$('key') $v", "tool --aws_secret_access_$('key') $m"),
        @("Set-It -Db$($pw.Replace('p', 'P')) $v -Force", "Set-It -Db$($pw.Replace('p', 'P')) $m -Force")
    ) @('tool --max_tokens 5 run', 'tool --out_file a.txt', "tool --${pw}_file C:\work\a.txt", "tool --ask_$pw --verbose", 'git log --name_only x', 'tool --tokenizer_name bpe')
}
Test-Case 'redact: the host stays when the user of a URL is named like a secret' {
    $v = 'Zq9' * 3; $user = 'x-access-' + 'token'
    Assert-Masked @(
        @("git clone https://${user}:$v@example.com/x.git", "git clone https://${user}:[redacted]@example.com/x.git"),
        @("https://${user}:$v@example.com", "https://${user}:[redacted]@example.com"),
        @("https://${user}:a@$v@example.com/x", "https://${user}:[redacted]@example.com/x"),
        @("${user}: [redacted]@$v", "${user}: [redacted]")
    ) @('https://example.com:8080/x', 'https://example.com/a?b=c', 'C:\work\alpha\a.txt')
}
Test-Case 'redact: long lines of quotes, flags and headers stay fast' {
    $pw = 'pass' + 'word'; $auth = 'Author' + 'ization'
    foreach ($part in "$pw='", "$pw=\`"", "$pw=`"\`"", 'Cookie: a="', 'Cookie: a="b";', "${auth}: ab ", "${auth}: a b=`"", ' --a_b c', '_', '1:', "${pw}: a | b", "${pw}: a, b") {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $text = [CcDash.Analytics]::Redact($part * 20000)
        $sw.Stop()
        Assert-True ($sw.ElapsedMilliseconds -lt 2000) "$part took $($sw.ElapsedMilliseconds) ms"
        # A pattern that runs out of its time gives up early, and the page then hides the whole text.
        Assert-True (-not $text.Contains('[hidden:')) "$part was not checked in time"
    }
}
# Each text holds the probe: it must be gone, a mark must be there, and a second pass must change nothing.
function Assert-Gone($Texts, [string]$Probe) {
    foreach ($t in $Texts) {
        $r = [CcDash.Analytics]::Redact($t)
        $show = $t -replace "`n", '\n'
        Assert-True (-not $r.Contains($Probe)) "masked in: $show -> $($r -replace "`n", '\n')"
        Assert-True ($r.Contains('[redacted]')) "marker in: $show"
        Assert-Equal ([CcDash.Analytics]::Redact($r)) $r "a second pass: $show"
    }
}
Test-Case 'redact: a plain text for a secure string is masked in every order of the arguments' {
    $v = 'Qz7' * 4; $cap = 'Pass' + 'word'; $cts = 'ConvertTo-' + 'SecureString'; $K = 'DB_' + $cap.ToUpper(); $m = '[redacted]'
    Assert-Gone @(
        "New-LocalUser x -$cap ($cts `"$v`" -AsPlainText -Force)",
        "Set-Thing -Admin$cap ($cts `"$v`" -AsPlainText -Force)",
        "New-ADUser x -Account$cap ($cts '$v' -AsPlainText -Force) -Enabled `$true",
        "`$$K = $cts -AsPlainText -Force `"$v`"",
        "`$x = $cts -AsPlainText -Force `"$v`"",
        "`"$v`" | $cts -AsPlainText -Force",
        "`$s = $cts -AsPlainText -Force -String `"$v`"",
        "`$s = $cts -AsPlainText `"$v`" -Force",
        "`$s = $cts $v -AsPlainText -Force",
        "`$s = $cts `"$v`" -AsPlainText -Force",
        "Set-Thing -$cap (Get-Value `"$v`") -Force"
    ) $v
    Assert-Masked @(
        , @("`$s = $cts -AsPlainText -Force -String `"$v`"; next", "`$s = $cts -AsPlainText -Force -String $m; next")
    ) @("`$s = $cts `$plain -AsPlainText -Force", "`$s = Read-Host -AsSecureString")
}
Test-Case 'redact: the value of a secret key is masked when it is an expression' {
    $v = 'Qz7' * 4; $p1 = 'ab1' * 3; $pw = 'pass' + 'word'; $K = 'DB_' + $pw.ToUpper(); $tok = 'tok' + 'en'; $m = '[redacted]'
    $texts = @(
        "$K = os.getenv(`"NAME`", `"$v`")",
        "$K = process.env.NAME || `"$v`"",
        "$K = cfg.value ?? `"$v`"",
        "$K = cfg.value or `"$v`"",
        "${K}: [`"$v`"]",
        "$K = [`n    `"$v`",`n]",
        "${K}: SecretStr = SecretStr(`"$v`")",
        "${pw}: str = Field(`"$v`")",
        "${pw}: str = Field(default=`"$v`", description=`"text`")",
        "$K = `"`"`"$v`"`"`"",
        "$K = '''$v'''",
        "$K = `"$p1`" + `"$v`"",
        "$K = `"$p1`" +`n    `"$v`"",
        "$K = x if y else `"$v`"",
        "$K = {$v}"
    )
    foreach ($pre in 'b', 'f', 'r', 'u', 'rb', '@', '$', '$@') { $texts += "$K = $pre`"$v`""; $texts += "$K = $pre'$v'" }
    Assert-Gone $texts $v
    Assert-Masked @(
        @("$K = os.getenv(`"NAME`", `"$v`")", "$K = os.getenv($m, $m)"),
        @("${pw}: str = `"$v`"", "${pw}: str = $m"),
        @("$tok = `"$v`".strip() # note", "$tok = $m.strip() # note"),
        @("$K=$v && echo `"done`"", "$K=$m && echo `"done`""),
        @("tool --$pw=$v -e `"select 1`"", "tool --$pw=$m -e `"select 1`"")
    ) @("name = os.getenv(`"NAME`", `"x`")", 'title = "a" + "b"')
}
Test-Case 'redact: a key in Markdown, in an index, in a table row or as an argument is masked' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $cap = 'Pass' + 'word'; $K = 'DB_' + $pw.ToUpper(); $tok = 'tok' + 'en'; $m = '[redacted]'
    Assert-Gone @(
        "os.environ[`"$K`"] = `"$v`"",
        "headers[`"x-api-$('key')`"] = `"$v`"",
        "`$h['$pw'] = '$v'",
        "**$cap**: $v",
        "``$K``: $v",
        "**${cap}:** $v",
        "- **${cap}:** ``$v``",
        "| $pw | $v |",
        "| ``$K`` | ``$v`` | note |",
        "$K += `"$v`"",
        "$K ?= $v",
        "${K}?: string = `"$v`"",
        "const $K string = `"$v`"",
        "char $K[] = `"$v`";",
        "define('$K', '$v');",
        "setenv(`"$($tok.ToUpper())`", `"$v`")",
        "os.environ.setdefault(`"$K`", `"$v`")",
        "if ($pw != `"$v`") {",
        "$pw ||= `"$v`"",
        "$pw ??= `"$v`"",
        ('{\"content\":\"{\\\"' + $pw + '\\\": \\\"' + $v + '\\\"}\"}'),
        ("$('com.example.' * 6)$pw = `"$v`""),
        ("$('SERVICE_' * 9)$K=$v")
    ) $v
    Assert-Masked @(
        @("**$cap**: $v", "**$cap**: $m"),
        @("| $pw | $v | note |", "| $pw | $m | note |"),
        @("define('$K', '$v');", "define('$K', $m);")
    ) @('| name | ann |', "| $tok count | 5 |", '**Name**: ann', 'x["name"] = "ann"', "define('NAME', 'ann');", 'count += 1', "if ($pw != other) {")
}
Test-Case 'redact: the lines below a YAML key named like a secret, and block texts, are masked' {
    $v = 'Qz7' * 4; $w = 'Yk8' * 4; $pw = 'pass' + 'word'; $K = 'DB_' + $pw.ToUpper(); $tok = 'tok' + 'en'; $sec = 'sec' + 'ret'; $m = '[redacted]'
    Assert-Gone @(
        "${sec}:`n  ${pw}: $v",
        "${pw}:`n${tok}: $v",
        "${K}: |`n  $v`n  $v",
        "${K}: >-`n  $v",
        "${sec}:`n  value: $v`n  user: ann",
        "${pw}:`n  - $v`n  - $v",
        "${pw}:`n    $v",
        "${pw}:`n$v",
        "$K=`n$v",
        "$K = \`n    `"$v`"",
        "$K =`n    `"$v`""
    ) $v
    Assert-Masked @(
        @("${sec}:`n  value: $v`n  user: ann`nnext: 1", "${sec}:`n  value: $m`n  user: $m`nnext: 1"),
        @("${K}: |`n  $v`n  $w`nnext: 1", "${K}: |`n  $m`n  $m`nnext: 1"),
        @("$K=`nNEXTVAR=hello", "$K=`nNEXTVAR=hello"),
        @("${sec}KeyRef:`n  name: my-name`n  key: k", "${sec}KeyRef:`n  name: my-name`n  key: k"),
        @("if ${pw}:`n    return True", "if ${pw}:`n    return True"),
        @("${pw}:`n  child: x", "${pw}:`n  child: $m")
    ) @("name:`n  first: ann`n  last: lee", "text: |`n  one`n  two")
}
Test-Case 'redact: a quote that does not close on its line does not show a later value' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $tok = 'tok' + 'en'
    Assert-Gone @(
        "$pw = `"ab\`"`n$tok = `"$v`"",
        "$pw = `"abc`nother = 1`n$tok = `"$v`"",
        "$pw = 'it`nother = 1`n$tok = '$v'",
        "$pw = `"abc`nname = `"ann`"`n$tok = `"$v`""
    ) $v
}
Test-Case 'redact: URL passwords with an empty user, a slash or an at sign are masked' {
    $v = 'Qz7' * 4; $p1 = 'ab1' * 3; $m = '[redacted]'
    Assert-Gone @(
        "REDIS_URL=redis://:$v@host:6379/0",
        "postgres://user:ab/$v@host/db",
        "postgres://app:$p1@$v@db.example.com/x",
        "jdbc:oracle:thin:scott/$v@dbhost:1521/x"
    ) $v
    Assert-Masked @(
        @("redis://:$v@host:6379/0", "redis://:$m@host:6379/0"),
        @("postgres://app:$p1@$v@db.example.com/x", "postgres://app:$m@db.example.com/x"),
        @("https://ann:$v@example.com/x?mail=a@example.com", "https://ann:$m@example.com/x?mail=a@example.com")
    ) @('https://example.com:8080/@scope/name', 'http://localhost:3000/a@b', 'ssh://git@example.com/x', 'https://example.com/x: see a@example.com')
}
Test-Case 'redact: unquoted values with separators, and doubled or escaped quotes, are masked' {
    $v = 'Yk8' * 4; $p1 = 'ab1' * 3; $pw = 'pass' + 'word'; $K = 'DB_' + $pw.ToUpper(); $m = '[redacted]'
    $texts = @("${pw}: $p1 $v", "$K = '$p1''$v'", "$K = '$p1\'$v'", "$K = @`"$p1`"`"$v`"")
    foreach ($sep in ',', ';', "'", '"', '\') { $texts += "$K=$p1$sep$v" }
    foreach ($sep in ',', ';', '\') { $texts += "$K=$sep$v" }
    Assert-Gone $texts $v
    Assert-Masked @(
        @("Server=localhost;$pw=$p1;$v;Database=db", "Server=localhost;$pw=$m;Database=db"),
        @("curl -H `"x-api-$('key'): $v`" -d `"data`" https://example.com", "curl -H `"x-api-$('key'): $m`" -d `"data`" https://example.com"),
        @("f($pw=$v, name='ann')", "f($pw=$m, name='ann')"),
        @("{`"$pw`": $v, `"name`": `"ann`"}", "{`"$pw`": $m, `"name`": `"ann`"}")
    ) @('name=a,b;c', "title = 'it''s'")
}
Test-Case 'redact: short key names for passwords, signatures and credentials are masked' {
    $v = 'Qz7' * 4; $m = '[redacted]'
    Assert-Gone @(
        "DB_PASS=$v", "SMTP_PASS=$v", "pass: `"$v`"", "_auth=$v", "{`"auths`":{`"example.com`":{`"auth`": `"$v`"}}}", "SIGNING_KEY=$v", "APP_KEY=$v",
        "credentials=$v", "https://acct.blob.example.net/c/f.txt?sv=2022&sp=r&sig=$v", "tool --db-pass $v", "keytool -storepass $v -list"
    ) $v
    Assert-Masked @(, @("DB_PASS=$v", "DB_PASS=$m")) @('pass: 12', 'fail: 0, pass: 3', 'auth: true', 'bypass=on', 'compass: north', 'passes=3', 'credentials: include', 'signature: none',
        'author: ann', 'keys: 5', 'tool --bypass list')
}
Test-Case 'redact: passwords in command lines are masked' {
    $v = 'Qz7' * 4; $p1 = 'ab1' * 3; $pw = 'pass' + 'word'; $m = '[redacted]'
    Assert-Gone @(
        "mysql -P3306 -u root -p$v mydb",
        "mariadb -u root -p$v mydb",
        "mysqlimport -u root -p$v mydb f.txt",
        "curl -ubob:$v https://example.com",
        "curl -u `"bob:$p1 $v`" https://example.com",
        "docker login -u bob -p $v registry.example.com",
        "psexec \\host -u bob -p $v cmd",
        "curl -b 'session=$v' https://example.com",
        "curl --cookie `"a=1; b=$v`" https://example.com",
        "[`"tool`",`"--$pw`",`"$v`"]",
        "args:`n  - --$pw`n  - $v",
        "tool --db_$pw -$v run",
        "cmdkey /add:host /user:bob /pass:$v",
        "schtasks /create /tn x /tr y /ru bob /rp $v",
        "net user bob $v /add",
        "net use Z: \\srv\share $v /user:bob",
        "New-Object PSCredential(`"bob`", `"$v`")",
        "7z a -p$v out.7z dir",
        "openssl rsa -in a -passin pass:$v",
        "ALTER USER app WITH $($pw.ToUpper()) '$v';",
        "CREATE USER app IDENTIFIED BY '$v';",
        "client.set$($pw.Replace('p', 'P'))(`"$v`")",
        "builder.$pw(`"$v`").build()",
        "kubectl create secret generic x --from-literal=db_pass=$v",
        "kubectl create secret generic x --from-literal=other=$v",
        "pscp -pw $v a.txt host:"
    ) $v
    Assert-Masked @(
        @("mysql -P3306 -u root -p$v mydb", "mysql -P3306 -u root -p$m mydb"),
        @("net user bob $v /add", "net user bob $m /add"),
        @("curl -u `"bob:$p1 $v`" https://example.com", "curl -u `"bob:$m`" https://example.com")
    ) @('mysql -h db -port 3306', 'mysql -h db -prompt x', 'mysql -h db -P 3306 -u root -p', 'docker run -u 1000:1001 img', 'net user bob /delete', 'net use Z: \\srv\share /persistent:no',
        'curl -b cookies.txt https://example.com', 'git checkout -b a=b', '7z a out.7z dir -r')
}
Test-Case 'redact: a name and its value in separate places are masked' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $K = 'DB_' + $pw.ToUpper(); $m = '[redacted]'
    Assert-Gone @(
        "<$pw>$v</$pw>",
        "<add key=`"$pw`" value=`"$v`"/>",
        "<property name=`"$K`" value=`"$v`" />",
        "{`"name`":`"$K`",`"value`":`"$v`"}",
        "{`"name`": `"$K`", `"value`": `"$v`"}",
        "- name: $K`n  value: $v",
        "- name: $K`n  value: `"$v`"",
        "ENV $K $v",
        "setx $K $v",
        "setx $K `"$v`" /M",
        "machine example.com login bob $pw $v",
        "machine example.com`n  login bob`n  $pw $v"
    ) $v
    Assert-Masked @(
        @("<$pw>$v</$pw>", "<$pw>$m</$pw>"),
        @("- name: $K`n  value: $v`n- name: OTHER`n  value: x", "- name: $K`n  value: $m`n- name: OTHER`n  value: x"),
        @("ENV $K $v`nRUN make", "ENV $K $m`nRUN make")
    ) @('<name>ann</name>', '<add key="name" value="ann"/>', '{"name":"NAME","value":"ann"}', "- name: NAME`n  value: ann", 'ENV NAME ann', 'setx NAME ann', "List<$('Tok' + 'en')> items")
}
Test-Case 'redact: more token shapes, key bodies with no opening marker and cut keys are masked' {
    $a = 'aB3dE6gH9jK2mN5pQ8sT1vW4yZ7cF0hJ3lO6rU9x'; $m = '[redacted]'
    $shapes = @(
        ('h' + 'f_' + $a.Substring(0, 34)), ('S' + 'G.' + $a.Substring(0, 22) + '.' + $a), ('xa' + 'pp-1-A0' + '-12345-' + $a), ('py' + 'pi-' + $a + $a),
        ('do' + 'p_v1_' + $a), ('sh' + 'pat_' + $a.Substring(0, 32)), ('ya' + '29.' + $a), ('gs' + 'k_' + $a), ('wh' + 'sec_' + $a)
    )
    # No value in the message: a secret scanner would take it for a real one.
    foreach ($t in $shapes) { Assert-True ([CcDash.Analytics]::Redact("use $t here") -ceq "use $m here") "shape $($t.Substring(0, 4))" }
    $hook = 'curl https://hooks.' + 'sla' + 'ck' + '.com/' + 'serv' + 'ices' + '/T00000000/B00000000/' + $a.Substring(0, 24)
    Assert-True (-not [CcDash.Analytics]::Redact($hook).Contains($a.Substring(0, 24))) 'chat webhook'
    $b1 = 'Ab1+' * 16; $b2 = 'Cd2/' * 16; $b3 = ('Ef3' * 10) + '=='
    $end = '-----END ' + 'RSA ' + 'PRIVATE KEY-----'; $begin = '-----BEGIN ' + 'RSA ' + 'PRIVATE KEY-----'
    $r = [CcDash.Analytics]::Redact("context`n$b1`n$b2`n$b3`n$end`nafter")
    Assert-Equal $r "context`n$m`nafter" 'body lines before a closing marker'
    $r = [CcDash.Analytics]::Redact("context line`n $b1`n`f$b2`nafter line")
    Assert-True (-not ($r.Contains($b1) -or $r.Contains($b2))) 'body lines with no marker'
    Assert-True ($r.StartsWith('context line') -and $r.EndsWith('after line')) 'the lines around them stay'
    $r = [CcDash.Analytics]::Redact("PuTTY-User-Key-File-3: ssh-ed25519`nPrivate-Lines: 1`n$($b3)`nPrivate-MAC: 00ff")
    Assert-True (-not $r.Contains($b3)) 'PuTTY key body'
    Assert-Equal ([CcDash.Analytics]::Redact("The line $begin starts a key.`nThis text is not a key body.")) "The line $m`nThis text is not a key body." 'an opening marker in a sentence takes its line only'
    Assert-Equal ([CcDash.Analytics]::Redact("$begin`n$b1`n$b2")) $m 'a key with no end is masked to its last body line'
    Assert-Equal ([CcDash.Analytics]::Redact("a`n$b1`nb")) "a`n$b1`nb" 'one such line alone stays'
}
Test-Case 'redact: words after a secret word in a sentence or in code stay' {
    $pw = 'pass' + 'word'; $tok = 'tok' + 'en'; $sec = 'sec' + 'ret'; $m = '[redacted]'
    Assert-Masked @(
        @("function f(${pw}: string, $tok = `"abc`") {", "function f(${pw}: string, $tok = $m) {"),
        @("It works without the ${tok}: see the notes below", "It works without the ${tok}: $m the notes below"),
        @("$tok = function (r) {`n  return 'a';`n}", "$tok = $m (r) {`n  return 'a';`n}")
    ) @("var sig = a + 'b' + c", "fetch(url, { credentials: 'omit', cache: 'no-store' })", "open http://localhost/#t=<$tok>``. Then go on", "var x_$tok = (function () {`n  var a = f('');`n})","the change-$pw form is broken", "function f(${pw}: string) {", "$tok = getToken()", "$tok = self.get_$tok()", "git commit -m `"add refresh-$tok handling`"",
        "this is non-$sec data only", "${pw}: str", "${tok}: Optional[str] = None", "$pw = null", "interface A { ${pw}: string; name: string }")
}
Test-Case 'redact: a value after a cast, an index, a comparison or in brackets is masked' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $tok = 'tok' + 'en'; $K = 'DB_' + 'PASS' + 'WORD'
    Assert-Gone @(
        "jwt$('Sec' + 'ret') := []byte(`"$v`")", "`$$pw = [string]`"$v`"", "$pw = (string) `"$v`"",
        "$K=($v", "$K=(ab)$v", "$K=[ab]$v", "$K=$v(", "$K=$v()x", "$pw={$('x' * 600)$v}", "--$pw (ab)$v",
        "var $pw = config[`"Password`"] ?? `"$v`";", "$tok = cfg[`"$tok`"] or `"$v`"", "$pw = os.environ.get(KEY, `"$v`")",
        "const $tok = env.MODE === `"production`" ? `"$v`" : `"x`";", "const $tok = env.X`n  ?? `"$v`";",
        "  ${pw}: env.$K ||`n    '$v',", "  ${pw}: env.X || 'ab, $v'", "--$tok = `"$v`""
    ) $v
    # A long list: up to the last line that a diff or a part of the changes panel can have.
    $r = [CcDash.Analytics]::Redact("API_$($tok.ToUpper()) = [`n" + ("    `"$v`",`n" * 600) + "]`nlast")
    Assert-True (-not $r.Contains($v) -and $r.EndsWith("]`nlast") -and $r.Split("`n").Count -eq 603) 'a long list'
}
Test-Case 'redact: a value in the line below its key is masked, also after words like private and try' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $tok = 'tok' + 'en'; $K = 'DB_' + 'PASS' + 'WORD'
    Assert-Gone @(
        "private static final String $K =`n    `"$v`";", "try this ${pw}:`n$v", "if you need the ${pw}:`n$v",
        "const $tok =`n  `"$v==`";", "const $tok =`n  `"ab:$v`";", "$pw =`n$v==`n"
    ) $v
    # A changed statement over more lines: the removed line, and the added one.
    Assert-Gone @(" const $tok = env.X ||`n`v  `"old`"`n`f  `"$v`"", " const $tok = a +`n`v  `"o1`" +`n`v  `"o2`"`n`f  `"n1`" +`n`f  `"$v`"") $v
    Assert-Masked @() @("if ${pw}:`n    return x", "for x in ${tok}:`n    print(x)", "$K=`nOTHER=`nLAST=1", "{`"$pw`":`n`"name`": 1}")
}
Test-Case 'redact: key lines in quotes or comments, and more commands with a password, are masked' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $m = '[redacted]'; $b1 = 'Ab1+' * 16
    $begin = '-----BEGIN ' + 'PRIVATE KEY-----'; $end = '-----END ' + 'PRIVATE KEY-----'
    foreach ($t in "# $begin`n# $b1`n# $b1`nthe text after", "x =`n  `"$begin\n`" +`n  `"$b1\n`" +`n  `"Ab1=\n`"`nthe text after", "a`n# $b1`n# $end`nafter", "a`n  `"$b1\n`" +`n  `"$end`"`nafter") {
        $r = [CcDash.Analytics]::Redact($t)
        Assert-True (-not $r.Contains('Ab1') -and $r.EndsWith('after')) ($r -replace "`n", '\n')
    }
    Assert-Gone @(
        "bash -c `"curl -u \`"admin:$v\`" https://example.com`"", "curl --proxy-user admin:$v https://example.com", "postgres://admin:12#$v@db.example.com/x",
        "variable `"db_$pw`" {`n  type = string`n  default = `"$v`"`n}", "aws configure set aws_$('sec' + 'ret')_access_key $v", "dotnet user-secrets set `"Db:$pw`" `"$v`"",
        "echo `"$v`" | docker login -u me --password-stdin", "echo $v | docker login -u me --password-stdin", "redis-cli -a $v ping", "REDISCLI_AUTH=$v"
    ) $v
    Assert-Masked @(, @("`v`$s = ConvertTo-$('Secure' + 'String') ```n`f    -String `"$v`" -AsPlainText", "`v`$s = ConvertTo-$('Secure' + 'String') ```n`f    -String $m -AsPlainText")) @(
        'echo $CI_KEY | docker login -u me --password-stdin', 'aws configure set region eu-north-1', "variable `"region`" {`n  default = `"eu`"`n}")
}
Test-Case 'redact: a domain user, a cast with escaped quotes and a value that starts with a bracket are masked' {
    $v = 'Qz7' * 4; $pw = 'pass' + 'word'; $K = 'PASS' + 'WORD'
    Assert-Gone @(
        "curl --ntlm -u CORP\svc:$v https://example.com", "curl -u `"CORP\svc:$v`" x", "curl --user='CORP\svc:$v' x", "{`"command`":`"curl -u CORP\\svc:$v https://example.com`"}",
        "{`"new_string`":`"var $('sec' + 'ret') = []byte(\`"$v\`")`"}", "{`"a`":`"$pw = [string](\`"$v\`")`"}",
        "$K=($v cmd", "${pw}: ($v # x", "Server=x;${pw}=($v;Database=y", "Server=x;${pw}={$v;Database=y", "$pw = (NAME or `"$v`")",
        "$pw=abc()-$v", "pub ${pw}: &'static str = `"$v`";"
    ) $v
    foreach ($sign in '[', '(') { Assert-True (-not [CcDash.Analytics]::Redact("{`"a`":`"$pw=$v$sign`"}").Contains($v)) "a value that ends in $sign" }
    # A key with no end: the short last line is a part of it, also when it starts with a sign.
    $b1 = 'Ab1+' * 16
    foreach ($last in '/Ab1xYz=', '+Ab1xYz=') {
        $r = [CcDash.Analytics]::Redact("-----BEGIN $('PRIVATE' + ' KEY')-----`n$b1`n$last`nthe text after")
        Assert-True (-not $r.Contains('Ab1') -and $r.EndsWith('the text after')) "the last line $($last[0])"
    }
}
Test-Case 'redact: long lines of the new shapes stay fast' {
    $pw = 'pass' + 'word'; $cts = 'ConvertTo-' + 'SecureString'; $b = 'Ab1+' * 16
    $parts = @("$pw = f(`"a`", ", "$pw = a or ", "$pw = [", "${pw}:`n  a: b`n", "${pw}: |`n", "**$pw**: ", "| $pw | a ", "x[`"$pw`"] = ", "'a', ", '"a","b",', "<$pw>", '<a>', "name: $pw value: ",
        "$pw = '\'", "$pw = `"\`"", "$pw = `"`"`"", "$pw=a,b;c\d", "$cts -a ", ' -u a:b', ' -u "a:', 'mysql -p', 'curl -b a ', "$pw 'a' ", "set_$pw(", '://a:b/c', '://:', ' ', "`t", ('x' + ' ' * 200), 'echo ', "$pw=(", "$pw=(a", "$pw=[{", ' -u a -p b', "env[`"$pw`"] ?? ", "$pw = (x", "$pw === ", "# $b`n", "variable `"$pw`" { ", "config set $pw ", '"a" | docker login ', "$b`n", "$b ", 'a.b.c_d-', "$pw !=", "if ${pw}:`n  ",
        '-----BEGIN ' + 'PRIVATE KEY-----', '-----END ' + 'PRIVATE KEY-----', '(', '[', '{', '"', "'", '`', '\', '=', ':', ', ', "`n")
    foreach ($part in $parts) {
        $text = $part * [int][Math]::Ceiling(200000 / $part.Length)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $r = [CcDash.Analytics]::Redact($text)
        $sw.Stop()
        Assert-True (-not $r.StartsWith('[hidden:')) "$($part -replace "`n", '\n') was not checked"
        Assert-True ($sw.ElapsedMilliseconds -lt 2000) "$($part -replace "`n", '\n') took $($sw.ElapsedMilliseconds) ms"
    }
}
Test-Case 'changes: a flag at the start of a changed line is masked, and a token cut at the line limit is not shown' {
    $e = New-TestEnv
    $v = 'Qz7' * 4; $flag = '-Db' + 'Pass' + 'word'; $key = 'pass' + 'word'; $m = '[redacted]'
    # The line is cut inside the token: what is left of it is too short for its pattern.
    $tok = 'np' + 'm_' + ('B7' * 30)
    $long = '+"' + $key + '":"' + ('a' * 3955) + '" x ' + $tok
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-EditResultLine -Uuid 'fl1' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\run.ps1'; structuredPatch = @((New-Patch @("-$flag $v", "+$flag $v", ' context', $long))) })
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $lines = @((Get-ChangedFile (ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S1'))) 'run.ps1').hunks[0].lines)
    Assert-Equal ($lines[0..2] -join '|') "-$flag $m|+$flag $m| context" 'the flag at column 0'
    Assert-Equal $lines[3] "+`"$key`":$m x " 'the cut token is gone'
}
Test-Case 'diff: a value in the line after its key is masked in the Git diff, and the signs stay' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $v = 'Qz7' * 4; $w = 'Yk8' * 4; $K = 'DB_' + 'PASS' + 'WORD'; $flag = '-Db' + 'Pass' + 'word'
    $repo = Join-Path (New-TempDir) 'repo'
    [void][IO.Directory]::CreateDirectory($repo)
    Invoke-Git $repo @('init', '-q')
    Invoke-Git $repo @('config', 'user.email', 'test@example.invalid')
    Invoke-Git $repo @('config', 'user.name', 'tester')
    Invoke-Git $repo @('config', 'commit.gpgsign', 'false')
    Invoke-Git $repo @('config', 'core.autocrlf', 'false')
    [IO.File]::WriteAllText((Join-Path $repo 'a.py'), "first`n$K =`n    `"$w`"`nlast`n", $Utf8)
    Invoke-Git $repo @('add', '-A')
    Invoke-Git $repo @('commit', '-q', '-m', 'init')
    [IO.File]::WriteAllText((Join-Path $repo 'a.py'), "first`n$K =`n    `"$v`"`n$flag $v`n-- a comment`nlast`n", $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S-D') @((New-AssistantLine -Sid S-D -Ts $T0 -MsgId 'd1' -Cwd $repo))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $e.Cfg.GitDiffFolders.Add($repo)
    $lines = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S-D'))).lines)
    $text = $lines -join "`n"
    Assert-True (-not ($text.Contains($v) -or $text.Contains($w))) 'no value in the diff'
    Assert-True ($lines -contains '-    [redacted]' -and $lines -contains '+    [redacted]') 'the value lines keep their signs'
    Assert-True ($lines -contains "+$flag [redacted]") 'a flag at the start of an added line'
    Assert-True ($lines -contains '+-- a comment') 'an added line that starts with dashes'
    Assert-True ($lines -contains '--- a/a.py' -and $lines -contains '+++ b/a.py') 'the header lines stay'
    Assert-True (-not ($text.Contains("`v") -or $text.Contains("`f"))) 'no stand-in is left'
}
Test-Case 'diff: in the Git diff the old and the new text are checked apart' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $repo = Join-Path (New-TempDir) 'repo'
    [void][IO.Directory]::CreateDirectory($repo)
    Invoke-Git $repo @('init', '-q')
    Invoke-Git $repo @('config', 'user.email', 'test@example.invalid')
    Invoke-Git $repo @('config', 'user.name', 'tester')
    Invoke-Git $repo @('config', 'commit.gpgsign', 'false')
    Invoke-Git $repo @('config', 'core.autocrlf', 'false')
    $files = [ordered]@{
        'a.txt' = "x`npassword = `"{0}1`nsame`n{0}2`"`nend`n"
        'b.txt' = "x`npassword = `"first`n{0}1`nsame`"`nend`n"
        'c.txt' = "x`npassword = `"first`n{0}2`"`nplain {1}`nend`n"
        'd.txt' = "x`npassword =`n  {0}1"
        'e.txt' = "x`npassword = `"{0}1`nSAMccc1`nSAMccc2`"`nend`n"
        'f.txt' = "x`n"
        'g.txt' = "x`n"
    }
    foreach ($n in $files.Keys) { [IO.File]::WriteAllText((Join-Path $repo $n), ($files[$n] -f 'OLDaaa', 'foo'), $Utf8) }
    Invoke-Git $repo @('add', '-A')
    Invoke-Git $repo @('commit', '-q', '-m', 'init')
    # Only new lines, and a quote that is still open at the end of the first file.
    $files['f.txt'] += "password = `"{0}1`n"; $files['g.txt'] += "password = `"{0}1`n{0}2`"`n"
    foreach ($n in $files.Keys) { [IO.File]::WriteAllText((Join-Path $repo $n), ($files[$n] -f 'NEWbbb', 'bar'), $Utf8) }
    Add-Lines (Get-TranscriptPath $e 'S-D') @((New-AssistantLine -Sid S-D -Ts $T0 -MsgId 'd1' -Cwd $repo))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $e.Cfg.GitDiffFolders.Add($repo)
    $lines = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S-D'))).lines)
    $text = $lines -join "`n"
    Assert-True ($text -notmatch 'aaa|bbb|ccc') "no part of a value: $text"
    Assert-True ($lines -contains '-plain foo' -and $lines -contains '+plain bar') "the other lines stay: $text"
    foreach ($n in $files.Keys) { Assert-True ($lines -contains "+++ b/$n") "the header of $n stays: $text" }
}
Test-Case 'live: a secret in a session title is masked in every answer' {
    $e = New-TestEnv
    $now = Get-NowMs
    $v = 'Qz7' * 4; $w = 'Yk8' * 4; $key = 'pass' + 'word'
    Add-Lines (Get-TranscriptPath $e 'TT') @((New-StdStepLine -Sid TT -Ts ($now - 2000) -MsgId tt1), (New-TitleLine 'TT' "deploy with $key=$v"))
    Add-Lines (Get-TranscriptPath $e 'TL') @((New-StdStepLine -Sid TL -Ts ($now - 1000) -MsgId tl1), (New-TitleLine 'TL' 'plain title'))
    Write-LiveSession $e "$PID.json" $PID 'TL' 'busy' "run with $key=$w"
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    Assert-Equal $s.Sessions['TT'].Name "deploy with $key=[redacted]" 'the name of the session'
    Assert-Equal $s.Sessions['TT'].Title "deploy with $key=$v" 'the title itself stays as it is, for the match of a fork'
    $answers = [ordered]@{
        live = $an.Live(); feed = $an.Feed(80); session = $an.Session('TT'); liveSession = $an.Session('TL'); report = $an.Report($now - $MS_HOUR, $now + $MS_HOUR, 0, $null, 'all')
    }
    foreach ($k in $answers.Keys) {
        $json = [CcDash.J]::ToJson($answers[$k])
        Assert-True (-not ($json.Contains($v) -or $json.Contains($w))) "no secret in $k"
    }
    Assert-True ([CcDash.J]::ToJson($answers.live).Contains("run with $key=[redacted]")) 'the name from the live session file is shown, masked'
    Assert-True ([CcDash.J]::ToJson($answers.report).Contains("deploy with $key=[redacted]")) 'the title is shown, masked'
}
Test-Case 'live: secrets in the names of edited files are masked' {
    $e = New-TestEnv
    $now = Get-NowMs
    $key = 'pass' + 'word='; $v = 'Zq9' * 3
    Add-Lines (Get-TranscriptPath $e 'TR') @((New-StdStepLine -Sid TR -Ts $now -MsgId trm),
        (New-EditResultLine -Sid TR -Uuid tr1 -Ts $now -Result @{ filePath = "C:/work/alpha/$key$v"; structuredPatch = @((New-Patch @('+x'))) }),
        (New-EditResultLine -Sid TR -Uuid tr2 -Ts $now -Result @{ filePath = 'C:\work\alpha\plain.txt'; structuredPatch = @((New-Patch @('+x'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $live = [CcDash.Analytics]::new($s).Live()
    $files = @((ConvertTo-Plain $live).touched)
    Assert-SetEqual @($files.name) @("${key}[redacted]", 'plain.txt') 'names'
    Assert-SetEqual @($files.file) @("C:\work\alpha\${key}[redacted]", 'C:\work\alpha\plain.txt') 'paths'
    Assert-True (-not [CcDash.J]::ToJson($live).Contains($v)) 'no secret in the answer'
}
Test-Case 'diff: a filter from the repo config does not run' {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Skip-Test 'git not found' }
    $e = New-TestEnv
    $tmp = New-TempDir
    $repo = Join-Path $tmp 'repo'
    $e.Cfg.GitDiffFolders.Add($repo)
    [void][IO.Directory]::CreateDirectory($repo)
    Invoke-Git $repo @('init', '-q')
    Invoke-Git $repo @('config', 'user.email', 'test@example.invalid')
    Invoke-Git $repo @('config', 'user.name', 'tester')
    Invoke-Git $repo @('config', 'commit.gpgsign', 'false')
    Invoke-Git $repo @('config', 'core.autocrlf', 'false')
    [IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "one`n", $Utf8)
    Invoke-Git $repo @('add', '-A')
    Invoke-Git $repo @('commit', '-q', '-m', 'init')
    $marker = Join-Path $tmp 'filter-ran'
    [IO.File]::WriteAllText((Join-Path $repo '.gitattributes'), "*.txt filter=probe`n", $Utf8)
    Invoke-Git $repo @('config', 'filter.probe.clean', "touch '$($marker -replace '\\','/')'; cat")
    [IO.File]::WriteAllText((Join-Path $repo 'a.txt'), "two`n", $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S-FL') @((New-AssistantLine -Sid S-FL -Ts $T0 -MsgId 'fl1' -Cwd $repo))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S-FL'))
    Assert-Equal $r.repo $true 'repo'
    Assert-True (-not (Test-Path $marker)) 'the dashboard diff ran the clean filter'
    # Control: plain git does run it, so the check above means something.
    & git -C $repo diff 2>&1 | Out-Null
    if (-not (Test-Path $marker)) { Skip-Test 'this git does not run the probe filter; check not meaningful' }
}
Test-Case 'git: filters with odd names, and filters of a submodule, do not run either' {
    foreach ($name in 'a=b', 'a b', 'sub', '') {
        $e = New-TestEnv; $tmp = New-TempDir; $repo = Join-Path $tmp 'repo'; $marker = Join-Path $tmp 'filter-ran'
        $e.Cfg.GitDiffFolders.Add($repo)
        $work = if ($name -eq 'sub') { Join-Path $repo 'sub' } else { $repo }
        foreach ($d in @($repo, $work | Select-Object -Unique)) {
            [void][IO.Directory]::CreateDirectory($d)
            Invoke-Git $d @('init', '-q')
            foreach ($kv in @('user.email', 'test@example.invalid'), @('user.name', 'tester'), @('commit.gpgsign', 'false'), @('core.autocrlf', 'false')) { Invoke-Git $d (@('config') + $kv) }
        }
        [IO.File]::WriteAllText((Join-Path $work 'a.txt'), "one`n", $Utf8)
        Invoke-Git $work @('add', 'a.txt'); Invoke-Git $work @('commit', '-q', '-m', 'init')
        if ($name -eq 'sub') { Invoke-Git $repo @('-c', 'advice.addEmbeddedRepo=false', 'add', 'sub'); Invoke-Git $repo @('commit', '-q', '-m', 'init') }
        # An attribute value cannot hold a space, but a driver with one must not break the list either.
        [IO.File]::WriteAllText((Join-Path $work '.gitattributes'), "*.txt filter=$($name -replace ' b')`n", $Utf8)
        $cmd = "touch '$($marker -replace '\\','/')'; cat"
        [IO.File]::AppendAllText((Join-Path $work '.git\config'), "[filter `"$name`"]`n`tclean = `"$cmd`"`n", $Utf8)
        [IO.File]::WriteAllText((Join-Path $work 'a.txt'), "two`n", $Utf8)
        Add-Lines (Get-TranscriptPath $e 'S-OF') @((New-AssistantLine -Sid S-OF -Ts $T0 -MsgId 'of1' -Cwd $repo))
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Diff('S-OF'))
        Assert-True (-not (Test-Path $marker)) "the dashboard diff ran the filter '$name'"
        if ($name -eq 'a=b') { Assert-True ($r.reason -like 'Diff skipped*') "reason: $($r.reason)" }
        if ($name -eq 'a b') { Assert-True (($r.lines -join '|') -like '*+two*') 'the diff still works' }
        # Control: plain git does run it (a driver name with a space cannot be reached from .gitattributes).
        if ($name -ne 'a b') { & git -C $repo diff 2>&1 | Out-Null; Assert-True (Test-Path $marker) "control: plain git runs '$name'" }
        if ($name -eq '') { Assert-True (($r.lines -join '|') -like '*+two*') "an empty name: the diff still works ($($r.reason))" }
    }
}
Test-Case 'git: a filter name that is not UTF-8 stops the diff' {
    $e = New-TestEnv; $repo = Join-Path (New-TempDir) 'repo'; [void][IO.Directory]::CreateDirectory($repo); Invoke-Git $repo @('init', '-q')
    $e.Cfg.GitDiffFolders.Add($repo)
    $latin = [Text.Encoding]::Latin1
    [IO.File]::AppendAllText((Join-Path $repo '.git\config'), "[filter `"x$([char]0xFF)`"]`n`tclean = cat`n", $latin)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new((New-LoadedStore $e)).DiffForCwd($repo))
    Assert-True ($r.reason -like 'Diff skipped*') "reason: $($r.reason)"
}
Test-Case 'project: a label never holds the full path' {
    $e = New-TestEnv; $i = 0
    foreach ($c in 'Q:\foo', 'R:\x\foo', '\\192.0.2.1\share\foo', '\\192.0.2.1\share') { $i++; Add-Lines (Get-TranscriptPath $e "S-L$i") @((New-AssistantLine -Sid "S-L$i" -Ts $T0 -MsgId "l$i" -Cwd $c)) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.ProjectLabel('Q:\foo') 'foo (Q:)' 'top of a drive'
    Assert-Equal $s.ProjectLabel('R:\x\foo') 'x\foo' 'parent'
    foreach ($c in '\\192.0.2.1\share\foo', '\\192.0.2.1\share') { Assert-True ($s.ProjectLabel($c) -notlike '*192*') $s.ProjectLabel($c) }
    Assert-Equal ([CcDash.Store]::ProjectName('D:\')) 'D:' 'drive'
}
Test-Case 'git: the branch of a worktree comes from its own HEAD, and a repo kept on a share is not opened' {
    $root = New-TempDir; $repo = Join-Path $root 'repo'; $wt = Join-Path $root 'wt'
    [void][IO.Directory]::CreateDirectory($repo); Invoke-Git $repo @('init', '-q', '-b', 'main')
    Invoke-Git $repo @('-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'commit.gpgsign=false', 'commit', '-q', '--allow-empty', '-m', 'init')
    Invoke-Git $repo @('worktree', 'add', '-q', '-b', 'side', $wt)
    $e = New-TestEnv; $e.Cfg.GitDiffFolders.Add($root)
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-Equal $an.GitInfo($wt).Item2 'side' 'worktree branch'
    $share = Join-Path $root 'share'; [void][IO.Directory]::CreateDirectory($share)
    [IO.File]::WriteAllText((Join-Path $share '.git'), "gitdir: \\192.0.2.1\share\repo\.git`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($share)).reason 'Network path: diff skipped' 'share'
    $hop = Join-Path $root 'hop'; [void][IO.Directory]::CreateDirectory((Join-Path $hop 'g'))
    [IO.File]::WriteAllText((Join-Path $hop '.git'), "gitdir: ./g`n", $Utf8)
    [IO.File]::WriteAllText((Join-Path $hop 'g\commondir'), "\\192.0.2.1\share\repo\.git`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($hop)).reason 'Network path: diff skipped' 'share behind commondir'
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($wt)).repo $true 'a normal worktree still works'
    # Git walks up past a .git that it does not accept, so a parent counts too.
    $up = Join-Path $root 'up'; [void][IO.Directory]::CreateDirectory((Join-Path $up 'sub\.git'))
    [IO.File]::WriteAllText((Join-Path $up '.git'), "gitdir: \\192.0.2.1\share\repo\.git`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd((Join-Path $up 'sub'))).reason 'Network path: diff skipped' 'share in a parent'
    foreach ($form in '\??\UNC\192.0.2.1\share\x', '/\192.0.2.1\share\x', '\\?\UNC\192.0.2.1\share\x', '\\.\UNC\192.0.2.1\share') {
        Assert-True ([CcDash.Analytics]::IsNetworkPath($form)) "network: $form"
        [IO.File]::WriteAllText((Join-Path $share '.git'), "gitdir: $form`n", $Utf8)
        Assert-Equal (ConvertTo-Plain $an.DiffForCwd($share)).reason 'Network path: diff skipped' "gitdir: $form"
    }
    Assert-True (-not [CcDash.Analytics]::IsNetworkPath('relative\path')) 'relative'
    # The repo's own config: an include, a value that names a share, and alternates.
    $cfgFile = Join-Path $repo '.git\config'; $plain = [IO.File]::ReadAllText($cfgFile)
    foreach ($add in "[core][include]`n`tpath = ../x", "[core]`n`texcludesFile = `"`"//192.0.2.1/share/x", "[core]`n`texcludesFile = `"/`"/192.0.2.1/share/x", "[core]`n`texcludesFile = \`n//192.0.2.1/share/x", "[include]`n`tpath = ../x", "[includeIf `"gitdir:/`"]`n`tpath = x", "[core]`n`texcludesFile = //192.0.2.1/share/x", "[core]`n`tworktree = `"\\\\192.0.2.1\\share`"") {
        [IO.File]::WriteAllText($cfgFile, "$plain`n$add`n", $Utf8)
        Assert-True ((ConvertTo-Plain $an.DiffForCwd($repo)).reason -like 'Diff skipped: this repository''s Git config*') "config: $add"
    }
    [IO.File]::WriteAllText($cfgFile, "$plain`n[remote `"origin`"]`n`turl = https://example.com/x.git`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($repo)).repo $true 'a normal remote is fine'
    $alt = Join-Path $repo '.git\objects\info\alternates'; $store = Join-Path $root 'store'; [void][IO.Directory]::CreateDirectory((Join-Path $store 'info'))
    [IO.File]::WriteAllText($alt, "$($store -replace '\\', '/')`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($repo)).repo $true 'a local alternate is fine'
    [IO.File]::WriteAllText((Join-Path $store 'info\alternates'), "//192.0.2.1/share/objects`n", $Utf8)
    Assert-Equal (ConvertTo-Plain $an.DiffForCwd($repo)).reason 'Network path: diff skipped' 'a share behind a local alternate'
    foreach ($entry in '//192.0.2.1/share/objects', '"\057\057192.0.2.1/share/objects"') {
        [IO.File]::WriteAllText($alt, "$entry`n", $Utf8)
        Assert-Equal (ConvertTo-Plain $an.DiffForCwd($repo)).reason 'Network path: diff skipped' "alternates: $entry"
    }
}
Test-Case 'git: network paths are skipped, also through a .git file' {
    Assert-True ([CcDash.Analytics]::IsNetworkPath('\\server\share\x')) 'UNC'
    Assert-True ([CcDash.Analytics]::IsNetworkPath('//server/share/x')) 'UNC with slashes'
    Assert-True (-not [CcDash.Analytics]::IsNetworkPath($env:TEMP)) 'local temp folder'
    $root = New-TempDir
    $wt = Join-Path $root 'wt'
    [void][IO.Directory]::CreateDirectory($wt)
    [IO.File]::WriteAllText((Join-Path $wt '.git'), "gitdir: \\192.0.2.1\share\repo\.git`n", $Utf8)
    $an = [CcDash.Analytics]::new((New-LoadedStore (New-TestEnv)))
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $gi = $an.GitInfo($wt)
    $sw.Stop()
    Assert-Equal $gi.Item1 $true 'still a repo'
    Assert-Equal $gi.Item2 $null 'no branch read from the share'
    Assert-True ($sw.ElapsedMilliseconds -lt 2000) "no SMB attempt (took $($sw.ElapsedMilliseconds) ms)"
}
Test-Case 'store: a damaged sessions.json or state.json does not stop start-up' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S-DM') @((New-AssistantLine -Sid 'S-DM' -Ts $T0 -MsgId 'dm1' -Cwd 'C:\work\alpha'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $steps = $s.Steps.Count
    $sp = Join-Path $e.Cfg.DataDir 'sessions.json'
    $st = Join-Path $e.Cfg.DataDir 'state.json'
    Assert-True (Test-Path $sp) 'sessions.json written'
    [IO.File]::WriteAllText($sp, '{not json', $Utf8)
    $s2 = New-Store $e; $s2.Load(); [void]$s2.Scan($null)
    Assert-True (Test-Path "$sp.bad") 'bad file kept'
    Assert-Equal $s2.Sessions['S-DM'].Cwd 'C:\work\alpha' 'session meta read again'
    Assert-Equal $s2.Steps.Count $steps 'no double count'
    [IO.File]::WriteAllText($st, '[1,2', $Utf8)
    $s3 = New-Store $e; $s3.Load(); [void]$s3.Scan($null)
    Assert-Equal $s3.Steps.Count $steps 'state.json damaged: no double count'
}
Test-Case 'store: offsets that do not belong to the files next to them are dropped, and all transcripts are read again' {
    $new = {
        $e = New-TestEnv
        Add-Lines (Get-TranscriptPath $e 'S1') @((New-TitleLine 'S1' 'a title'), (New-UserLine -Uuid 'ob-p' -Ts $T0), (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'ob1'), (New-AssistantLine -Ts ($T0 + 2000) -MsgId 'ob2'))
        $s = New-LoadedStore $e; [void]$s.Scan()
        $e
    }
    $sum = { param($s) "$($s.Sessions.Count) '$(if ($s.Sessions.ContainsKey('S1')) { $s.Sessions['S1'].Title })' $($s.Steps.Count) $($s.Events.Count)" }
    $rows = { param($e, $name) @([IO.File]::ReadAllLines((Join-Path $e.DataDir $name))).Count }
    $whole = "1 'a title' 2 1"
    $e = & $new
    Assert-Equal (& $sum (New-LoadedStore $e)) $whole 'fixture'

    # sessions.json is damaged, and the dashboard is killed before the scan of that start ends.
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'sessions.json'), '{"S1": {bad', $Utf8)
    [void](New-LoadedStore $e)
    Assert-True (-not (Test-Path (Join-Path $e.DataDir 'sessions.json')) -and (Test-Path (Join-Path $e.DataDir 'state.json'))) 'fixture: the bad file is set aside, the offsets are still there'
    $s = New-LoadedStore $e; $s.SaveEveryMs = 600000
    $changes = $s.Changes
    [void]$s.Scan()
    Assert-Equal (& $sum $s) $whole 'the next start reads the session again'
    Assert-True ($s.Changes -gt $changes) 'and the page is told'
    Assert-Equal (& $sum (New-LoadedStore $e)) $whole 'saved at once, with no wait'
    Assert-Equal "$(& $rows $e 'steps.tsv') $(& $rows $e 'events.tsv')" '2 1' 'no row twice'

    # A row file is gone, and the offsets stay. What was kept in memory follows the new read.
    foreach ($name in 'steps.tsv', 'events.tsv') {
        $e = & $new
        Remove-Item -LiteralPath (Join-Path $e.DataDir $name)
        $s = New-LoadedStore $e
        Assert-Equal "$($null -eq $s.StepsOf('S1')) $($s.LastPrompt('S1') -gt 0)" "$($name -eq 'steps.tsv') $($name -ne 'events.tsv')" "fixture: the rows of $name are missing"
        $changes = $s.Changes
        [void]$s.Scan()
        Assert-Equal (& $sum $s) $whole "$name is made again"
        Assert-Equal "$($s.StepsOf('S1').Steps.Count) $($s.LastPrompt('S1')) $($s.Changes -gt $changes)" "2 $T0 True" "what is kept is right ($name)"
        Assert-Equal "$(& $rows $e 'steps.tsv') $(& $rows $e 'events.tsv')" '2 1' "no row twice ($name)"
    }

    # The last rows did not reach the disk before a power cut: the file is shorter than the offsets count on.
    $e = & $new
    $steps = Join-Path $e.DataDir 'steps.tsv'
    [IO.File]::WriteAllText($steps, ([IO.File]::ReadAllLines($steps)[0] + "`n"), $Utf8)
    Assert-Equal (New-LoadedStore $e).Steps.Count 1 'fixture: one row is lost'
    $s = New-LoadedStore $e; [void]$s.Scan()
    Assert-Equal (& $sum $s) $whole 'the lost row is read again'

    # A rebuild that could not delete every file.
    $e = & $new
    foreach ($name in 'steps.tsv', 'events.tsv', 'sessions.json') { Remove-Item -LiteralPath (Join-Path $e.DataDir $name) }
    $s = New-LoadedStore $e; [void]$s.Scan()
    Assert-Equal (& $sum $s) $whole 'half a rebuild reads everything again'
    $list = [regex]::Match((Get-Content -Raw (Join-Path $RepoRoot 'Start-Dashboard.ps1')), "foreach \(\`$f in ('[^)]*)\)").Groups[1].Value
    Assert-True ($list.StartsWith("'state.json', ")) "and -Rebuild deletes the offsets first: $list"

    # Files that belong together are not read again. A row that only a new read could bring back shows it.
    $forget = { param($e) $p = Join-Path $e.DataDir 'steps.tsv'; [IO.File]::WriteAllLines($p, [string[]]@([IO.File]::ReadAllLines($p) | ForEach-Object { if ($_.Contains('ob2:req_ob2')) { '#' * $_.Length } else { $_ } }), $Utf8) }
    $e = & $new
    & $forget $e
    $s = New-LoadedStore $e; [void]$s.Scan()
    Assert-Equal $s.Steps.Count 1 'a usual start reads nothing again'
    # Load makes steps.tsv shorter when it holds many rows twice. The offsets must not take that for lost rows.
    $e = & $new
    $steps = Join-Path $e.DataDir 'steps.tsv'
    $s = New-LoadedStore $e
    [IO.File]::AppendAllText($steps, ([IO.File]::ReadAllText($steps) * 60), $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts ($T0 + 3000) -MsgId 'ob3'))
    [void]$s.Scan()
    $long = [IO.FileInfo]::new($steps).Length
    Assert-Equal (Get-Content -Raw (Join-Path $e.DataDir 'state.json') | ConvertFrom-Json).rows.steps $long 'fixture: the offsets count on the long file'
    [void](New-LoadedStore $e)
    Assert-True ([IO.FileInfo]::new($steps).Length -lt $long) 'fixture: the start made the file shorter'
    & $forget $e
    $s = New-LoadedStore $e; [void]$s.Scan()
    Assert-Equal "$($s.Steps.Count) $($s.Steps.ContainsKey('ob2:req_ob2'))" '2 False' 'and the start after it reads nothing again'
}
Test-Case 'store: the first start after an update reads all transcripts once, and deleted ones keep their counts' {
    $e = New-TestEnv
    $gone = Get-TranscriptPath $e 'GONE'
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'up1'),
        (New-EditResultLine -Uuid 'up-p' -Ts ($T0 + 1000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-a', '+b'))) }),
        (New-EditResultLine -Uuid 'up-n' -Ts ($T0 + 2000) -Result @{ notebook_path = 'C:\work\alpha\n.ipynb'; edit_mode = 'insert'; new_source = "x`ny" }))
    Add-Lines $gone @((New-AssistantLine -Sid 'GONE' -Ts $T0 -MsgId 'up2'), (New-EditResultLine -Sid 'GONE' -Uuid 'up-g' -Ts ($T0 + 1000) -Result @{ filePath = 'C:\work\alpha\g.txt'; structuredPatch = @((New-Patch @('+g'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $steps = $s.Steps.Count; $events = $s.Events.Count
    $ev = Join-Path $e.DataDir 'events.tsv'; $st = Join-Path $e.DataDir 'state.json'
    # The file keeps its length: a row file shorter than the offsets count on is read as lost rows.
    $forget = { [IO.File]::WriteAllLines($ev, [string[]]@([IO.File]::ReadAllLines($ev) | ForEach-Object { if ($_ -like '*up-n:e*') { '#' * $_.Length } else { $_ } }), $Utf8) }
    # The store as the older version left it: no notebook edit, but its line counts as read.
    & $forget
    $state = [IO.File]::ReadAllText($st); Assert-True $state.Contains('"version":4') 'version now'
    [IO.File]::WriteAllText($st, $state.Replace('"version":4', '"version":1'), $Utf8)
    [IO.File]::Delete($gone)
    $s2 = New-LoadedStore $e
    Assert-True (-not $s2.Events.ContainsKey('up-n:e')) 'not counted before'
    [void]$s2.Scan($null)
    Assert-Equal $s2.Events['up-n:e'].Add 2 'the notebook edit is counted now'
    Assert-Equal $s2.Events.Count $events 'no event lost or counted twice'; Assert-Equal $s2.Steps.Count $steps 'no step lost or counted twice'
    $an = [CcDash.Analytics]::new($s2)
    Assert-Equal (ConvertTo-Plain ($an.Session('GONE'))).linesAdded 1 'the deleted transcript keeps its counts'
    $d = ConvertTo-Plain ($an.Session('S1')); $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal "$($d.filesEdited) $($d.linesAdded)/$($d.linesRemoved)" "$($r.fileTotal) $($r.add)/$($r.del)" 'the details and the panel agree'
    # Only once: with the new version saved, lines behind the offsets are not read again.
    Assert-True ([IO.File]::ReadAllText($st).Contains('"version":4')) 'new version saved'
    & $forget
    $s3 = New-LoadedStore $e; [void]$s3.Scan($null)
    Assert-True (-not $s3.Events.ContainsKey('up-n:e')) 'no second pass'
}
Test-Case 'projects: moved, then cd into a subfolder, still follows the transcript folder' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'SM2' 'C--work-beta') @(
        (New-AssistantLine -Sid 'SM2' -Ts $T0 -MsgId 'n1' -Cwd 'C:\work\alpha'),
        (New-AssistantLine -Sid 'SM2' -Ts ($T0 + 1000) -MsgId 'n2' -Cwd 'C:\work\beta'),
        (New-AssistantLine -Sid 'SM2' -Ts ($T0 + 2000) -MsgId 'n3' -Cwd 'C:\work\beta\src')
    )
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    Assert-Equal ($s.ProjCwd('SM2', $null)) 'C:\work\beta' 'label is the moved-to folder'
}
Test-Case 'statusline: an older reading does not replace a newer one' {
    $dir = New-TempDir
    $script = Join-Path $RepoRoot 'tools\statusline.ps1'
    $reset = [DateTimeOffset]::UtcNow.AddHours(3).ToUnixTimeSeconds()
    $hi = @{ rate_limits = @{ five_hour = @{ used_percentage = 40; resets_at = $reset } } } | ConvertTo-Json -Compress -Depth 5
    $lo = @{ rate_limits = @{ five_hour = @{ used_percentage = 25; resets_at = $reset }; seven_day = @{ used_percentage = 10; resets_at = $reset + 86400 } } } | ConvertTo-Json -Compress -Depth 5
    $hi | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $lo | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $rec = Get-Content -Raw (Join-Path $dir 'ratelimits.json') | ConvertFrom-Json
    Assert-Equal ([double]$rec.fiveHour.usedPct) 40 'higher % for the same window kept'
    Assert-Equal ([double]$rec.sevenDay.usedPct) 10 'new weekly window added'
    Assert-Equal @(Get-ChildItem $dir -Filter '*.tmp').Count 0 'no temp files left'
    # Each new reading is kept in the history; a repeated one is not.
    $lo | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $hist = @(Get-Content (Join-Path $dir 'ratelimits-history.jsonl'))
    Assert-Equal $hist.Count 2 'two new readings'
    Assert-Equal ([double]($hist[0] | ConvertFrom-Json).fiveHour.usedPct) 40 'first reading'
    Assert-Equal $hist[1] (Get-Content -Raw (Join-Path $dir 'ratelimits.json')).Trim() 'the last line is the current reading'
}

Test-Case 'statusline: each window keeps the time of its own reading' {
    $dir = New-TempDir
    $script = Join-Path $RepoRoot 'tools\statusline.ps1'
    $reset = [DateTimeOffset]::UtcNow.AddHours(3).ToUnixTimeSeconds()
    # An older file without window times: the kept window takes the reading's time.
    [IO.File]::WriteAllText((Join-Path $dir 'ratelimits.json'), ('{"capturedAt":1000,"sevenDay":{"usedPct":70,"resetsAt":' + (($reset + 86400) * 1000) + '}}'), $Utf8)
    $j = @{ rate_limits = @{ five_hour = @{ used_percentage = 5; resets_at = $reset }; seven_day = @{ used_percentage = 3; resets_at = $reset + 86400 } } } | ConvertTo-Json -Compress -Depth 5
    $j | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $rec = Get-Content -Raw (Join-Path $dir 'ratelimits.json') | ConvertFrom-Json
    Assert-Equal ([double]$rec.sevenDay.usedPct) 70 'the higher weekly % is kept'
    Assert-Equal ([long]$rec.sevenDay.capturedAt) 1000 'with the time it was reported'
    Assert-Equal ([long]$rec.fiveHour.capturedAt) ([long]$rec.capturedAt) 'the new window has the new time'
    $j2 = @{ rate_limits = @{ five_hour = @{ used_percentage = 8; resets_at = $reset }; seven_day = @{ used_percentage = 4; resets_at = $reset + 86400 } } } | ConvertTo-Json -Compress -Depth 5
    $j2 | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $rec2 = Get-Content -Raw (Join-Path $dir 'ratelimits.json') | ConvertFrom-Json
    Assert-Equal ([long]$rec2.sevenDay.capturedAt) 1000 'still the old time on the next write'
}

Test-Case 'statusline: the reading history drops its older half past 4 MB' {
    $dir = New-TempDir
    $script = Join-Path $RepoRoot 'tools\statusline.ps1'
    $path = Join-Path $dir 'ratelimits-history.jsonl'
    $old = '{"capturedAt":1,"sevenDay":{"usedPct":1,"resetsAt":2}}' + (' ' * 40)
    [IO.File]::WriteAllLines($path, [string[]](@($old) * 50000))   # about 4.5 MB
    $json = @{ rate_limits = @{ seven_day = @{ used_percentage = 12; resets_at = [DateTimeOffset]::UtcNow.AddDays(3).ToUnixTimeSeconds() } } } | ConvertTo-Json -Compress -Depth 5
    $json | pwsh -NoProfile -File $script -DataDir $dir | Out-Null
    $lines = [IO.File]::ReadAllLines($path)
    Assert-True ((Get-Item $path).Length -lt 3MB) "trimmed: $((Get-Item $path).Length) bytes"
    Assert-Equal ([double]($lines[-1] | ConvertFrom-Json).sevenDay.usedPct) 12 'the new reading is kept'
    Assert-Equal @(Get-ChildItem $dir -Filter '*.tmp').Count 0 'no temp files left'
}

# ---------------------------------------------------------------- scheduled plan reading

# Helper processes run in a console with no window: with Windows Terminal as the default terminal, a new console
# (Start-Process or WMI) opens a window even when asked to hide it. Returns the conhost process; its pwsh is a child.
$Conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$PwshExe = (Get-Process -Id $PID).Path   # WMI searches no PATH and cannot start Store app aliases
function Start-Headless([string[]]$PwshArgs) {
    Start-Process $Conhost -ArgumentList (@('--headless', "`"$PwshExe`"") + $PwshArgs) -WindowStyle Hidden -PassThru
}
function Stop-Tree([int]$Id) { & taskkill.exe /T /F /PID $Id 2>&1 | Out-Null }

Test-Case 'helpers: the programs above a process, and where the search stops' {
    $table = [Collections.Generic.Dictionary[int, CcDash.ProcInfo]]::new()
    $add = { param($Id, $Parent, $Start) $table[$Id] = [CcDash.ProcInfo]@{ Pid = $Id; Parent = $Parent; Name = "p$Id"; Start = $Start } }
    & $add 10 1 100; & $add 11 10 200; & $add 12 11 300
    Assert-Equal (([CcDash.ProcessTree]::Above(12, 300, $table)).Pid -join ',') '11,10' 'nearest first'
    & $add 11 10 350
    Assert-Equal ([CcDash.ProcessTree]::Above(12, 300, $table)).Count 0 'a parent that started later has the number of the real one'
    & $add 11 10 200; & $add 10 12 100
    Assert-Equal ([CcDash.ProcessTree]::Above(12, 300, $table)).Count 2 'a circle ends'
    Assert-Equal ([CcDash.ProcessTree]::Above(99, 300, $table)).Count 0 'an unknown process'
    Assert-Equal ([CcDash.ProcessTree]::Read())[$PID].Name (Get-Process -Id $PID).ProcessName 'the real list has this process'
    Assert-True ([CcDash.ProcessTree]::StartsOwnSessions('Claude') -and [CcDash.ProcessTree]::StartsOwnSessions('Code')) 'the app and an editor'
    Assert-True (-not [CcDash.ProcessTree]::StartsOwnSessions('node') -and -not [CcDash.ProcessTree]::StartsOwnSessions('pwsh')) 'a script runner'
}
Test-Case 'helpers: a session that another one started is counted on its card, running and ended' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($x in 'MAIN', 'HELP') { Add-Lines (Get-TranscriptPath $e $x) @((New-UserLine -Sid $x -Uuid "u$x" -Ts ($now - $MS_MIN)), (New-StdStepLine -Sid $x -Ts ($now - $MS_MIN + 1000) -MsgId "m$x")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $live = { param($Pins = @()) ConvertTo-Plain $an.Live([string[]]$Pins) }
    $sids = { param($R) @($R.sessions | ForEach-Object sid) }
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        $value = (@((& $live).sessions) | Where-Object sid -eq 'MAIN').valueUsd
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        # One with no transcript.
        Write-LiveSession $e 'bare.json' $runner.Id 'BARE' 'idle' 'play-2b' -NameSource 'derived'
        $r = & $live
        Assert-SetEqual (& $sids $r) @('MAIN') 'one card'
        $h = $r.sessions[0].helpers
        Assert-Equal "$($h.live) $($h.working) $($h.ended)" '2 1 0' 'its helpers'
        Assert-SetEqual @($h.list | ForEach-Object name) @('play-1a', 'play-2b') 'their names'
        Assert-Near $r.sessions[0].valueUsd (2 * $value) 'the value includes the helper' 1e-6
        Assert-Equal $r.sessions[0].forks 0 'a helper is no fork'
        Assert-PanelIsCard $an $r.sessions[0]
        Assert-Equal "$($r.counts.working) $($r.counts.idle)" '0 1' 'the counts are about cards'
        $links = (ConvertTo-Plain $an.Session('MAIN')).links
        Assert-SetEqual @($links.children | ForEach-Object { "$($_.kind) $($_.name)" }) @('helper play-1a', 'helper play-2b') 'the session panel lists them'
        $parent = (ConvertTo-Plain $an.Session('HELP')).links.parent
        Assert-Equal "$($parent.kind) $($parent.name)" 'helper Main' 'and the other way'

        # Own card: it waits, it is pinned, the user named it, or it runs in the background service.
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'waiting' 'play-1a' -NameSource 'derived'
        Assert-SetEqual (& $sids (& $live)) @('MAIN', 'HELP') 'waits for the user'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        Assert-SetEqual (& $sids (& $live @('HELP'))) @('MAIN', 'HELP') 'pinned'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'Mine' -NameSource 'user'
        Assert-SetEqual (& $sids (& $live)) @('MAIN', 'HELP') 'named by the user'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -Kind 'bg'
        Assert-SetEqual (& $sids (& $live)) @('MAIN', 'HELP') 'a background session'
        Assert-Equal $s.Sessions['HELP'].HelperOf $null 'not kept as a helper'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        Assert-SetEqual (& $sids (& $live)) @('MAIN') 'a helper again'
        # The session that started it ends first.
        Write-LiveSession $e 'main.json' (Get-DeadPid) 'MAIN' 'idle' 'Main'
        Assert-SetEqual (& $sids (& $live)) @('MAIN', 'HELP', 'BARE') 'own cards while they run without it'
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        [void](& $live)
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
    $r = & $live
    Assert-SetEqual (& $sids $r) @('MAIN') 'ended: still on that card'
    Assert-Equal "$($r.sessions[0].helpers.live) $($r.sessions[0].helpers.ended)" '0 1' 'the one with a transcript'
    Assert-Near $r.sessions[0].valueUsd (2 * $value) 'the value stays' 1e-6
    Assert-PanelIsCard $an $r.sessions[0]
    # After a restart of the dashboard.
    [void]$s.Scan($null); $s.Flush()
    $an = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-SetEqual (& $sids (& $live)) @('MAIN') 'after a restart'
    Assert-SetEqual (& $sids (& $live @('HELP'))) @('MAIN', 'HELP') 'pinned after it ended'
}
Test-Case 'helpers: running forks of one session keep their own cards, whatever started them' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'MF') @((New-UserLine -Sid MF -Uuid mfu -Ts ($now - $MS_HOUR)), (New-StdStepLine -Sid MF -Ts ($now - 1000) -MsgId mfm))
    foreach ($f in 'FA', 'FB', 'FC') { Add-Lines (Get-TranscriptPath $e $f) @((New-UserLine -Sid MF -Uuid mfu -Ts ($now - $MS_HOUR)), (New-UserLine -Sid $f -Uuid "u$f" -Ts ($now - 3000)), (New-TitleLine $f "Ideas $f (fork)")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    foreach ($f in 'FA', 'FB', 'FC') { $s.Sessions[$f].ForkOf = 'MF' }
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'mf.json' $PID 'MF' 'idle' 'Ideas'
        # From the same app as the main session, and from a program of the main session.
        Write-LiveSession $e 'fa.json' $PID 'FA' 'busy' 'Game one'; Write-LiveSession $e 'fb.json' $PID 'FB' 'idle' 'Game two'
        Write-LiveSession $e 'fc.json' $runner.Id 'FC' 'busy' 'Game three'
        $r = ConvertTo-Plain ([CcDash.Analytics]::new($s)).Live()
        Assert-SetEqual @($r.sessions | ForEach-Object sid) @('MF', 'FA', 'FB', 'FC') 'four cards'
        Assert-Equal @($r.sessions | Where-Object { $_.helpers }).Count 0 'no helpers'
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
}
Test-Case 'helpers: a session in an app that the session opened is not its helper, and what an excluded one started keeps its card' {
    $e = New-TestEnv
    # A copy of cmd.exe with the name of the app.
    $app = Join-Path (New-TempDir) 'claude.exe'
    [IO.File]::Copy((Join-Path $env:SystemRoot 'System32\cmd.exe'), $app)
    $runner = Start-Process $Conhost -ArgumentList "--headless `"$app`" /c ping.exe -n 60 127.0.0.1" -WindowStyle Hidden -PassThru
    try {
        $opened = $inner = $null
        for ($i = 0; $i -lt 100 -and -not $inner; $i++) {
            Start-Sleep -Milliseconds 100
            $opened = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($runner.Id) AND Name = 'claude.exe'"
            if ($opened) { $inner = Get-CimInstance Win32_Process -Filter "ParentProcessId = $($opened.ProcessId) AND Name = 'PING.EXE'" }
        }
        Assert-True ($null -ne $inner) 'the program in the app runs'
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        Write-LiveSession $e 'inner.json' $inner.ProcessId 'INNER' 'busy' 'inner'
        $an = [CcDash.Analytics]::new((New-LoadedStore $e))
        Assert-Equal @((ConvertTo-Plain $an.Live()).sessions).Count 2 'two cards'
        # The app itself has a session: then that one started the inner one, and it is a helper of the main session.
        Write-LiveSession $e 'app.json' $opened.ProcessId 'APP' 'busy' 'app'
        $r = ConvertTo-Plain $an.Live()
        Assert-Equal @($r.sessions).Count 1 'a helper of a helper goes to the first session'
        Assert-Equal $r.sessions[0].helpers.live 2 'both'
        # The excluded one is on the card. The normal one that it started is not: its use would not show anywhere.
        $list = Join-Path $e.Root 'excluded.txt'; [IO.File]::WriteAllText($list, "APP`n", $Utf8)
        $s = New-LoadedStore $e; $s.Cfg.ExcludedSessionsPath = $list
        Assert-SetEqual @((ConvertTo-Plain ([CcDash.Analytics]::new($s)).Live()).sessions | ForEach-Object { "$($_.sid) $($_.helpers ? $_.helpers.live : 0)" }) @('MAIN 1', 'INNER 0') 'what an excluded one started keeps its card'
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
}
Test-Case 'helpers: a link is kept until the user opens the session, and old sessions between two do not break it' {
    $e = New-TestEnv
    $now = Get-NowMs
    $add = { param($Sid, $Ts) Add-Lines (Get-TranscriptPath $e $Sid) @((New-UserLine -Sid $Sid -Uuid "u$Sid" -Ts $Ts), (New-StdStepLine -Sid $Sid -Ts ($Ts + 1000) -MsgId "m$Sid")) }
    & $add 'MAIN' ($now - $MS_MIN); & $add 'H1' ($now - 9 * $MS_DAY); & $add 'H2' ($now - 8 * $MS_DAY); & $add 'H3' ($now - $MS_HOUR)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void]$s.SetHelperOf('H1', 'MAIN'); [void]$s.SetHelperOf('H2', 'H1'); [void]$s.SetHelperOf('H3', 'H2')
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain $an.Live([string[]]@('MAIN'))
    Assert-Equal @($r.sessions).Count 1 'one card'; Assert-Equal $r.sessions[0].helpers.ended 3 'all three'; Assert-Equal $r.sessions[0].steps 4 'all steps'
    # A circle in the links: nothing disappears.
    [void]$s.SetHelperOf('MAIN', 'H3')
    Assert-Equal @((ConvertTo-Plain $an.Live()).sessions).Count 2 'the two recent ones'
    [void]$s.SetHelperOf('MAIN', $null)
    # The dashboard starts again while the helper runs, and what started it is gone.
    $idFile = Join-Path $e.Root 'id.txt'
    $between = Start-Headless '-NoProfile', '-Command', "`"(Start-Process ping.exe '-n 60 127.0.0.1' -NoNewWindow -PassThru).Id | Set-Content '$idFile'`""
    for ($i = 0; $i -lt 200 -and -not ((Test-Path $idFile) -and (Get-Content $idFile)); $i++) { Start-Sleep -Milliseconds 100 }
    $orphan = [int](Get-Content $idFile)
    try {
        for ($i = 0; $i -lt 100 -and (Get-CimInstance Win32_Process -Filter "ParentProcessId = $($between.Id) AND Name = 'pwsh.exe'"); $i++) { Start-Sleep -Milliseconds 100 }
        Write-LiveSession $e 'h3.json' $orphan 'H3' 'busy' 'play'
        $an = [CcDash.Analytics]::new($s); [void]$an.ReadLiveSessions()
        Assert-Equal $s.Sessions['H3'].HelperOf 'H2' 'kept'
        # In two programs at once, one of them opened by the user: one steady answer.
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        Write-LiveSession $e 'h3b.json' $PID 'H3' 'idle' 'Mine' -NameSource 'user'
        Assert-Equal @($an.ReadLiveSessions() | Where-Object Owner).Count 0 'no helper'
        $changes = $s.Changes; [void]$an.ReadLiveSessions(); [void]$an.ReadLiveSessions()
        Assert-Equal $s.Changes $changes 'no change at each read'
        Assert-Equal $s.Sessions['H3'].HelperOf $null 'the user has it open'
    }
    finally { Stop-Tree $orphan; Stop-Tree $between.Id }
}
Test-Case 'helpers: the server records them with no page open, also before the transcript is read' {
    $e = New-TestEnv
    $s = New-LoadedStore $e
    $srv = [CcDash.Server]::new($s, [CcDash.Analytics]::new($s))
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'; Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play'
        $srv.NoteHelpers()
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
    Add-Lines (Get-TranscriptPath $e 'HELP') @((New-StdStepLine -Sid HELP -Ts (Get-NowMs) -MsgId mh)); [void]$s.Scan($null)
    $srv.NoteHelpers()
    Assert-Equal $s.Sessions['HELP'].HelperOf 'MAIN' 'recorded after it ended'
}
Test-Case 'helpers: what the card says, and nothing of an incognito helper' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $mask = [regex]::Match($js, '(?s)  function privacyEntry\(root, sid\).*?(?=  /\*\* Shows a change at once)').Value
    $text = [regex]::Match($js, '(?s)  function helpersText\(hp\).*?(?=\r?\n  function updateCard)').Value
    $script = Join-Path (New-TempDir) 'helpers.js'
    [IO.File]::WriteAllText($script, @"
function num(v) { return typeof v === 'number' && isFinite(v) ? v : 0; }
function isNum(v) { return typeof v === 'number'; }
function fmtInt(v) { return String(v); }
function groupLabel(g) { return g; }
var HIDDEN = '-', privacy = {};
$mask
$text
[[3, 3, 0], [1, 1, 0], [3, 1, 2], [2, 0, 0], [0, 0, 1], [0, 0, 0]].forEach(function (x) { console.log(helpersText({ live: x[0], working: x[1], ended: x[2] })); });
console.log(helpersText(null) + '|' + helpersTitle({ live: 3, list: [{ name: 'a', group: 'idle' }] }).split('\n').slice(1).join('/'));
console.log([0, 1, 2].map(function (n) { return helpersTitle({ live: 2, apart: n }).slice(32); }).join('|'));
function row() { return { sessions: [{ sid: 'M', root: 'M', valueUsd: 5, valueMix: { output: 5 }, projectKey: 'c:\\work\\a', helpers: { live: 1, list: [{ name: 'secret plan' }], keys: [{ root: 'H', projectKey: 'c:\\work\\b' }] } }] }; }
[{}, { H: { on: true } }, { X: { on: true, hideProject: true, projectKey: 'c:\\work\\b' } }, { M: { on: true, real: { cost: true } } }, { M: { on: true } }, { M: { on: true, cost: '1' } }].forEach(function (p) {
  privacy = p; var x = applyPrivacy('/api/live', row()).sessions[0]; console.log(x.valueUsd + ' ' + x.helpers.list.length + (x.valueMix ? ' split' : ''));
});
privacy = { H0: { on: true } };
console.log(applyPrivacy('/api/session', { root: 'M', sid: 'M', projectKey: 'k', links: { children: [{ sid: 'H', root: 'H0', kind: 'helper', projectKey: 'k' }, { sid: 'I', kind: 'helper', projectKey: 'k' }] } }).links.children.length);
"@, $Utf8)
    $out = @(node $script 2>&1) -join "`n"
    Assert-Equal $out (@('3 helpers working', '1 helper working', '3 helpers, 1 working, 2 ended', '2 helpers idle', '1 ended helper', '', '|a (idle)/and 2 more', 'Value and steps include them.|Value and steps include them, but not the 1 on the list of excluded sessions.|Value and steps do not include them: they are on the list of excluded sessions.', '5 1 split', '- 0', '- 0', '5 0 split', '- 0', '1 0', '1') -join "`n") 'texts and masking'
}

. (Join-Path $RepoRoot 'tools\lib\Plan-Reading.ps1')

# UsageCommand: a stand-in for /usage. 'exit' (no output) by default, so no test runs the real claude.
function Invoke-PlanReading([string]$DataDir, [string]$UsageCommand = 'exit', [int]$Timeout = 20) {
    $script = Join-Path $RepoRoot 'tools\Update-PlanReading.ps1'
    (pwsh -NoProfile -File $script -DataDir $DataDir -WorkingDirectory (New-TempDir) -UsageCommand $UsageCommand -TimeoutSeconds $Timeout | Out-String).Trim()
}
# A stand-in command that prints these lines.
function Get-UsageCommand([string[]]$Lines) {
    $f = Join-Path (New-TempDir) 'usage.txt'; [IO.File]::WriteAllText($f, ($Lines -join "`n"), $Utf8)
    "Get-Content -Raw -LiteralPath '$f'"
}
# "Mar 3, 9:30pm (UTC)", as /usage prints a reset time.
function Get-ResetText([DateTime]$Utc) { $Utc.ToString("MMM d, h:mm'xx'", [Globalization.CultureInfo]::InvariantCulture).Replace('xx', $(if ($Utc.Hour -ge 12) { 'pm' } else { 'am' })) + ' (UTC)' }
function ConvertTo-Ms([DateTime]$Utc) { [DateTimeOffset]::new($Utc).ToUnixTimeMilliseconds() }
# Full minutes from now, as the text has no seconds.
function Get-UtcMinute([double]$HoursFromNow) { $n = [DateTime]::UtcNow; $n.AddTicks(-($n.Ticks % [TimeSpan]::TicksPerMinute)).AddHours($HoursFromNow) }
function Get-Reading([string]$DataDir) { Get-Content -Raw (Join-Path $DataDir 'ratelimits.json') | ConvertFrom-Json }
function Get-PlanJobState([string]$DataDir) { Get-Content -Raw (Join-Path $DataDir 'plan-reading.json') | ConvertFrom-Json }
function New-PlanWindow([double]$Pct, [long]$ResetsAt, [long]$At = 1000) { [ordered]@{ usedPct = $Pct; resetsAt = $ResetsAt; capturedAt = $At } }

Test-Case 'usage text: the three kinds of lines are read, with odd spacing and colour codes' {
    $now = [DateTime]::new(2027, 3, 1, 12, 0, 0, [DateTimeKind]::Utc)
    $u = ConvertFrom-UsageText (@(
            'You are using a made-up plan', ''
            'Current session: 12% used · 1h 5m of 5h · resets Mar 1, 3:55pm (UTC)'
            "  `e[1mCurrent  week ( all models ) :  34.5 %  used · day 2 of 7 ·  resets   Mar 6,  9 am  ( Europe/Oslo ) `e[0m"
            'Current week (Fable): 45% used · resets Mar 6, 9am (Europe/Oslo)'
            'Current week (Other model): 7.5% used'
            'Current week (Zoned): 5% used · resets Mar 6, 9am (No/Such_Zone)'
            'Last 24h: 99% used') -join "`r`n") $now
    Assert-Equal @($u.unreadable).Count 0 "all read: $($u.unreadable -join ', ')"
    Assert-Near $u.fiveHour.usedPct 12 'session %'; Assert-Equal $u.fiveHour.resetsAt (Get-Ms 2027 3 1 15 55) 'session reset'
    Assert-Near $u.sevenDay.usedPct 34.5 'week %'; Assert-Equal $u.sevenDay.resetsAt (Get-Ms 2027 3 6 8) 'week reset in its time zone'
    Assert-Equal @($u.models).Count 3 'only the model lines'
    Assert-Equal $u.models[0].name 'Fable' 'name'; Assert-Near $u.models[0].usedPct 45 'model %'; Assert-Equal $u.models[0].resetsAt (Get-Ms 2027 3 6 8) 'model reset'
    Assert-Equal $u.models[1].resetsAt 0 'no reset text: unknown'; Assert-Equal $u.models[2].resetsAt 0 'unknown time zone: not guessed'
}

Test-Case 'usage text: a missing or changed line is named and gives no value; a window that has not started is no error' {
    $now = [DateTime]::new(2027, 3, 1, 12, 0, 0, [DateTimeKind]::Utc)
    $week = 'Current week (all models): 34% used · resets Mar 6, 9am (UTC)'
    $session = 'Current session: 12% used · resets 3pm (UTC)'
    $u = ConvertFrom-UsageText $week $now
    Assert-Equal ($u.unreadable -join ',') 'Current session' 'session line missing'; Assert-Near $u.sevenDay.usedPct 34 'the week is still read'
    $u = ConvertFrom-UsageText '' $now
    Assert-Equal ($u.unreadable -join ',') 'Current session,Current week (all models)' 'no text'
    foreach ($bad in 'Current session: 88% left · resets 3pm (UTC)', 'Current session: 12% used · renews 3pm (UTC)', 'Current session: 12% used · resets soon',
        'Current session: 12% used · resets Mar 4, 9am (UTC)', 'Current session: 12% used · resets 3pm (No/Such_Zone)', 'Current session: 12% used') {
        $u = ConvertFrom-UsageText "$bad`n$week" $now
        Assert-Equal ($u.unreadable -join ',') 'Current session' "not read: $bad"; Assert-Equal $u.fiveHour $null "no value: $bad"
    }
    $u = ConvertFrom-UsageText "$session`n$week`nCurrent week (Fable): a lot" $now
    Assert-Equal ($u.unreadable -join ',') 'Current week (Fable)' 'a changed model line is named'
    $u = ConvertFrom-UsageText "Current session: 0% used`n$week" $now
    Assert-Equal @($u.unreadable).Count 0 '0 % and no reset time: no open window'; Assert-Equal $u.fiveHour $null 'and no value'
}

Test-Case 'usage text: reset times at a year change, and times with no date' {
    $dec = [DateTime]::new(2026, 12, 30, 12, 0, 0, [DateTimeKind]::Utc); $jan = [DateTime]::new(2027, 1, 1, 0, 5, 0, [DateTimeKind]::Utc)
    Assert-Equal (ConvertFrom-ResetText 'Jan 2, 9am' 'UTC' $dec) (Get-Ms 2027 1 2 9) 'next year'
    Assert-Equal (ConvertFrom-ResetText 'Dec 31, 9:30pm' 'UTC' $dec) (Get-Ms 2026 12 31 21 30) 'this year'
    Assert-Equal (ConvertFrom-ResetText 'Dec 31, 11:59pm' 'UTC' $jan) (Get-Ms 2026 12 31 23 59) 'just past, last year'
    # Oslo is in the new year one hour before UTC.
    Assert-Equal (ConvertFrom-ResetText 'Jan 1, 2am' 'Europe/Oslo' ([DateTime]::new(2026, 12, 31, 23, 30, 0, [DateTimeKind]::Utc))) (Get-Ms 2027 1 1 1) 'the year of the time zone'
    Assert-Equal (ConvertFrom-ResetText '3am' 'UTC' $dec) (Get-Ms 2026 12 31 3) 'time only: tomorrow'
    Assert-Equal (ConvertFrom-ResetText '12am' 'UTC' $jan) (Get-Ms 2027 1 1) 'time only: a few minutes ago stays today'
    Assert-Equal (ConvertFrom-ResetText 'in 2 hours' 'UTC' $dec) 0 'another form'
    # Claude Code writes the year when the reset is in another one.
    Assert-Equal (ConvertFrom-ResetText 'Jan 5, 2027, 9am' 'UTC' $dec) (Get-Ms 2027 1 5 9) 'with a year'
    Assert-Equal (ConvertFrom-ResetText 'Jan 5,  2027, 9:30 pm' 'Europe/Oslo' $dec) (Get-Ms 2027 1 5 20 30) 'with a year, minutes and a time zone'
    Assert-Equal (ConvertFrom-ResetText 'Jan 5, 2029, 9am' 'UTC' $dec) (Get-Ms 2029 1 5 9) 'the year in the text counts, not the nearest one'
    $u = ConvertFrom-UsageText "Current session: 5% used · resets Dec 30, 3pm (UTC)`nCurrent week (all models): 3% used · day 1 of 7 · resets Jan 5, 2027, 9am (UTC)`nCurrent week (Fable): 1% used · resets Jan 5, 2027, 9am (UTC)" $dec
    Assert-Equal "$($u.unreadable -join ',')|$($u.sevenDay.usedPct)|$($u.sevenDay.resetsAt)|$($u.models[0].resetsAt)" "|3|$(Get-Ms 2027 1 5 9)|$(Get-Ms 2027 1 5 9)" 'the lines of a week that ends next year'
}

Test-Case 'reading rule: /usage renews an agreeing %, takes a higher or lower one, and keeps the exact reset time' {
    $end = 1900000000123L; $text = 1900000000000L   # the exact time and the one from the text
    $m = Merge-UsageWindow (New-PlanWindow 40.4 $end) @{ usedPct = 40; resetsAt = $text } $null 5000
    Assert-Near $m.window.usedPct 40.4 'agrees: the exact % stays'; Assert-Equal $m.window.capturedAt 5000 'with a new time'
    Assert-Equal $m.changed $false 'no change'; Assert-Equal $m.window.resetsAt $end 'exact reset time'
    $m = Merge-UsageWindow (New-PlanWindow 40.4 $end) @{ usedPct = 42; resetsAt = $text } $null 5000
    Assert-Near $m.window.usedPct 42 'higher'; Assert-Equal $m.changed $true 'changed'; Assert-Equal $m.before $null 'no fall'; Assert-Equal $m.window.resetsAt $end 'still the exact time'
    $m = Merge-UsageWindow (New-PlanWindow 40.4 $end 1000) @{ usedPct = 3; resetsAt = $text } $null 5000
    Assert-Near $m.window.usedPct 3 'lower: a limit reset'; Assert-Near $m.before.usedPct 40.4 'the reading before it is kept'; Assert-Equal $m.before.capturedAt 1000 'with its time'
    $m2 = Merge-UsageWindow $m.window @{ usedPct = 1; resetsAt = $text } $m.before 6000
    Assert-Near $m2.before.usedPct 40.4 'a second fall keeps the highest'
    $m2 = Merge-UsageWindow $m.window @{ usedPct = 41; resetsAt = $text } $m.before 6000
    Assert-Equal $m2.before $null 'over once /usage passes it'
    $m2 = Merge-UsageWindow $m.window @{ usedPct = 0; resetsAt = $text + 7 * $MS_DAY } $m.before 6000
    Assert-Equal $m2.before $null 'over in a new window'; Assert-Equal $m2.window.resetsAt ($text + 7 * $MS_DAY) 'the later window wins'
    $m = Merge-UsageWindow (New-PlanWindow 40.4 $end) @{ usedPct = 90; resetsAt = $text - 7 * $MS_DAY } $null 5000
    Assert-Near $m.window.usedPct 40.4 'an earlier window changes nothing'
    $m = Merge-UsageWindow (New-PlanWindow 40.4 $end) $null $null 5000
    Assert-Equal $m.window.capturedAt 1000 'a line that was not read changes nothing'
}

Test-Case 'reading rule: a second fall after a recorded reset has a reading before it of its own' {
    $end = 1900000000123L; $fresh = @{ usedPct = 2; resetsAt = $end }
    $first = New-PlanWindow 60 $end 1000; $stored = New-PlanWindow 40 $end 4000
    # 60 % to 5 %, a reset recorded at 2000, up to 40 %, then down to 2 %.
    $file = Join-Path (New-TempDir) 'plan-resets.json'
    [IO.File]::WriteAllText($file, '{"resets":[2000]}', $Utf8)
    $m = Merge-UsageWindow $stored $fresh $first 5000 @(Get-RecordedReset $file)
    Assert-Near $m.window.usedPct 2 'the new %'; Assert-Near $m.before.usedPct 40 'the reading before the second fall'; Assert-Equal $m.before.capturedAt 4000 'with its time'
    # It goes through the file, and an idle session that still repeats the 60 % is refused.
    $before = ConvertTo-StoredWindow ($m.before | ConvertTo-Json | ConvertFrom-Json -AsHashtable | ForEach-Object { @{ capturedAt = 5000; w = $_ } }) 'w'
    Assert-Near (Select-StatusLineWindow $m.window (New-PlanWindow 60 $end 6000) $before).usedPct 2 'an old reading from before the first fall'
    Assert-Near (Select-StatusLineWindow $m.window (New-PlanWindow 61 $end 6000) $before).usedPct 61 'above both: new'
    foreach ($resets in @(), @(500), @(4500)) {
        Assert-Near (Merge-UsageWindow $stored $fresh $first 5000 $resets).before.usedPct 60 "no reset between the two readings ($resets): the first one stays"
    }
    Assert-Near (Merge-UsageWindow (New-PlanWindow 70 $end 4000) $fresh $first 5000).before.usedPct 70 'the use passed the first reading before it fell again'
    Assert-Equal @(Get-RecordedReset "$file.missing").Count 0 'no file, no resets'
}

Test-Case 'reading rule: the status line only raises a %, and cannot bring back one from before a fall' {
    $end = 1900000000123L; $text = 1900000000000L
    $new = New-PlanWindow 40.4 $end 5000
    Assert-Near (Select-StatusLineWindow (New-PlanWindow 40 $text) $new $null).usedPct 40.4 'a more exact, higher % replaces a rounded one'
    Assert-Near (Select-StatusLineWindow (New-PlanWindow 41 $text) $new $null).usedPct 41 'a lower % does not'
    $before = New-PlanWindow 60 $end
    Assert-Near (Select-StatusLineWindow (New-PlanWindow 3 $end) $new $before).usedPct 3 'after a fall: could be an old reading'
    Assert-Near (Select-StatusLineWindow (New-PlanWindow 3 $end) (New-PlanWindow 61 $end) $before).usedPct 61 'above the % before the fall: new'
    Assert-Near (Select-StatusLineWindow (New-PlanWindow 3 $end) (New-PlanWindow 2 ($end + 5 * $MS_HOUR)) $before).usedPct 2 'a later window: new'
}

Test-Case 'plan reading: all limits come from one /usage run, in the format other tools read' {
    $data = New-TempDir
    $five = Get-UtcMinute 3; $week = Get-UtcMinute 50
    $cmd = Get-UsageCommand "Current session: 12% used · 2h of 5h · resets $(Get-ResetText $five)", "Current week (all models): 34% used · day 5 of 7 · resets $(Get-ResetText $week)",
        "Current week (Fable): 45% used · resets $(Get-ResetText $week)", 'Current week (Other model): 7.5% used'
    $out = Invoke-PlanReading $data $cmd
    Assert-Equal $out 'updated: 5-hour 12%; week 34%; per model: Fable 45%, Other model 7.5%' 'output'
    $r = Get-Reading $data
    Assert-Equal (@($r.PSObject.Properties.Name) -join ',') 'capturedAt,fiveHour,sevenDay' 'fields'
    Assert-Equal (@($r.fiveHour.PSObject.Properties.Name) -join ',') 'usedPct,resetsAt,capturedAt' 'window fields'
    Assert-Near $r.fiveHour.usedPct 12 'five %'; Assert-Equal $r.fiveHour.resetsAt (ConvertTo-Ms $five) 'five reset in Unix ms'
    Assert-Near $r.sevenDay.usedPct 34 'week %'; Assert-Equal $r.sevenDay.resetsAt (ConvertTo-Ms $week) 'week reset'
    $m = Get-Content -Raw (Join-Path $data 'ratelimits-models.json') | ConvertFrom-Json
    Assert-Equal @($m.windows).Count 2 'model windows'; Assert-Equal $m.windows[0].resetsAt (ConvertTo-Ms $week) 'model reset'
    Assert-True ((Get-Content -Raw (Join-Path $data 'plan-reading.log')) -like '*updated*') 'result logged'
    # The same again: only the time is new, and the history has no second line.
    $out = Invoke-PlanReading $data $cmd
    Assert-True ($out -like 'unchanged: *') "output: $out"
    Assert-True ((Get-Reading $data).capturedAt -gt $r.capturedAt) 'time renewed'
    Assert-Equal @(Get-Content (Join-Path $data 'ratelimits-history.jsonl')).Count 1 'one line in the history'
    Assert-Equal @(Get-ChildItem $data -Filter '*.tmp').Count 0 'no temp files left'
}

Test-Case 'plan reading: a % that fell is stored, and a status line that repeats the old one does not bring it back' {
    $data = New-TempDir
    $week = Get-UtcMinute 50; $weekMs = ConvertTo-Ms $week
    $line = @{ rate_limits = @{ seven_day = @{ used_percentage = 60.4; resets_at = $weekMs / 1000 } } } | ConvertTo-Json -Compress -Depth 5
    $status = Join-Path $RepoRoot 'tools\statusline.ps1'
    $line | pwsh -NoProfile -File $status -DataDir $data | Out-Null
    $cmd = { param($Pct) Get-UsageCommand 'Current session: 0% used', "Current week (all models): $Pct% used · resets $(Get-ResetText $week)" }
    Assert-True ((Invoke-PlanReading $data (& $cmd 60)) -like 'unchanged: *') 'agrees'
    Assert-Near (Get-Reading $data).sevenDay.usedPct 60.4 'the decimals stay'
    Assert-True ((Invoke-PlanReading $data (& $cmd 5)) -like 'updated: *') 'fell'
    Assert-Near (Get-Reading $data).sevenDay.usedPct 5 'lower % stored'
    $m = Get-Content -Raw (Join-Path $data 'ratelimits-models.json') | ConvertFrom-Json
    Assert-Near $m.before.sevenDay.usedPct 60.4 'the reading before the fall, for the reset note'
    $line | pwsh -NoProfile -File $status -DataDir $data | Out-Null
    Assert-Near (Get-Reading $data).sevenDay.usedPct 5 'the repeated old % is refused'
    $hist = @(Get-Content (Join-Path $data 'ratelimits-history.jsonl') | ConvertFrom-Json)
    Assert-Equal (@($hist | ForEach-Object { ([double]$_.sevenDay.usedPct).ToString([cultureinfo]::InvariantCulture) }) -join ',') '60.4,5' 'history: both readings, once'
}

Test-Case 'plan reading: text that cannot be read changes nothing, and runs in a row are counted' {
    $data = New-TempDir
    $week = Get-UtcMinute 50
    $good = "Current session: 12% used · resets $(Get-ResetText (Get-UtcMinute 3))", "Current week (all models): 34% used · resets $(Get-ResetText $week)", "Current week (Fable): 45% used · resets $(Get-ResetText $week)"
    [void](Invoke-PlanReading $data (Get-UsageCommand $good))
    $files = 'ratelimits.json', 'ratelimits-models.json', 'ratelimits-history.jsonl'
    $snap = { ($files | ForEach-Object { Get-Content -Raw (Join-Path $data $_) }) -join '|' }
    $old = & $snap
    $out = Invoke-PlanReading $data (Get-UsageCommand 'Session limit: 13 percent', 'Weekly limit: 35 percent')
    Assert-Equal $out 'unreadable: cannot read Current session, Current week (all models)' 'changed text'
    $s1 = Get-PlanJobState $data
    Assert-Equal $s1.lastResult 'unreadable' 'result'; Assert-Equal ([int]$s1.unreadableCount) 1 'count 1'
    $out = Invoke-PlanReading $data "[Console]::Error.WriteLine('unknown option: made-up'); exit 1"
    Assert-True ($out -like 'unreadable: *(no output: unknown option: made-up)') "an old version without the options: $out"
    $s2 = Get-PlanJobState $data
    Assert-Equal ([int]$s2.unreadableCount) 2 'count 2'; Assert-Equal ([long]$s2.unreadableSince) ([long]$s1.unreadableSince) 'the first time stays'
    Assert-Equal (& $snap) $old 'no stored value changed'
    # One line missing: the others are used, and the run still counts.
    $out = Invoke-PlanReading $data (Get-UsageCommand "Current week (all models): 36% used · resets $(Get-ResetText $week)")
    Assert-Equal $out 'unreadable: cannot read Current session; week 36%' 'the missing line is named'
    $r = Get-Reading $data
    Assert-Near $r.sevenDay.usedPct 36 'week updated'; Assert-Near $r.fiveHour.usedPct 12 '5-hour window kept'
    Assert-Equal @((Get-Content -Raw (Join-Path $data 'ratelimits-models.json') | ConvertFrom-Json).windows).Count 1 'model windows kept'
    [void](Invoke-PlanReading $data (Get-UsageCommand $good))
    $s3 = Get-PlanJobState $data
    Assert-Equal ([int]$s3.unreadableCount) 0 'cleared by a good run'; Assert-Equal ([long]$s3.unreadableSince) 0 'time cleared'
}

Test-Case 'plan reading: a command that hangs is stopped' {
    $data = New-TempDir
    $pidFile = Join-Path $data 'pid.txt'
    $out = Invoke-PlanReading $data "Set-Content -LiteralPath '$pidFile' -Value `$PID; Start-Sleep 60" 5
    Assert-True ($out -like 'unreadable: *no answer in 5s*') "output: $out"
    Assert-True ($null -eq (Get-Process -Id ([int](Get-Content $pidFile)) -ErrorAction SilentlyContinue)) 'stopped'
}

# The default command, with a stand-in claude first on PATH.
Test-Case 'plan reading: it starts claude once, only for /usage, in the folder the dashboard hides' {
    $data = New-TempDir; $bin = New-TempDir; $wd = Join-Path (New-TempDir) '.plan-reading'
    [IO.File]::WriteAllText((Join-Path $bin 'claude.cmd'), "@echo %*>>`"$bin\args.txt`"`r`n@cd>`"$bin\cwd.txt`"`r`n@echo Current session: 0%% used`r`n", $Utf8)
    $psi = [Diagnostics.ProcessStartInfo]::new('pwsh')
    foreach ($a in '-NoProfile', '-File', (Join-Path $RepoRoot 'tools\Update-PlanReading.ps1'), '-DataDir', $data, '-WorkingDirectory', $wd) { $psi.ArgumentList.Add($a) }
    $psi.Environment['PATH'] = "$bin;$env:PATH"   # for the child only
    $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi); $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    Assert-Equal (@(Get-Content (Join-Path $bin 'args.txt')).Trim() -join '|') '--safe-mode --no-session-persistence -p /usage' "one start, no prompt, no model. Output: $out"
    Assert-Equal (Get-Content (Join-Path $bin 'cwd.txt')).Trim() $wd 'working folder'
    $src = Get-Content -Raw (Join-Path $RepoRoot 'tools\Update-PlanReading.ps1')
    Assert-True ($src -notmatch '(?i)haiku|--model|Start-Process|conhost') 'nothing left of the hidden session'
    # Both sides use the same folder by default.
    Assert-True ($src -match "\`$WorkingDirectory = \(Join-Path \(Split-Path -Parent \`$PSScriptRoot\) '\.plan-reading'\)") 'default folder of the script'
    Assert-True ((Get-Content -Raw (Join-Path $RepoRoot 'Start-Dashboard.ps1')) -match "planReadingDir = Join-Path \`$root '\.plan-reading'") 'folder the dashboard hides'
}

Test-Case 'plan reading: a run that starts while another is going is skipped' {
    $data = New-TempDir
    $marker = Join-Path $data 'ran.txt'
    $lock = [IO.File]::Open((Join-Path $data 'plan-reading.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $out = Invoke-PlanReading $data "Set-Content -LiteralPath '$marker' -Value x"
        Assert-True ($out -like '*skipped*another*') "output: $out"
        Assert-True (-not (Test-Path $marker)) 'command not started'
    }
    finally { $lock.Dispose() }
    [void](Invoke-PlanReading $data "Set-Content -LiteralPath '$marker' -Value x")
    Assert-True (Test-Path $marker) 'runs again once the lock is free'
}

Test-Case 'ingest: transcripts from the plan reading folder are hidden' {
    $e = New-TestEnv
    $wd = Join-Path $e.Root 'dash\.plan-reading'
    $cfg = [CcDash.Config]::FromJson((@{ claudeDir = $e.ClaudeDir; dataDir = $e.DataDir; pricingPath = $PricingPath; planReadingDir = $wd } | ConvertTo-Json -Compress))
    Assert-Equal $cfg.PlanReadingDir $wd 'config key'
    $e.Cfg = $cfg
    $hidden = [CcDash.Store]::EncodeProjectDir($wd)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Sid 'S1' -Ts $T0 -MsgId 'm1' -Usage (New-Usage -In 10 -Cw5 0 -Cw1h 0 -Cr 0 -Out 1)))
    Add-Lines (Get-TranscriptPath $e 'PR' $hidden) @((New-AssistantLine -Sid 'PR' -Ts $T0 -MsgId 'm2' -Usage (New-Usage -In 10 -Cw5 0 -Cw1h 0 -Cr 0 -Out 1)))
    Add-Lines (Get-TranscriptPath $e 'NX' ([CcDash.Store]::EncodeProjectDir($wd + '-x'))) @((New-AssistantLine -Sid 'NX' -Ts $T0 -MsgId 'm3' -Usage (New-Usage -In 10 -Cw5 0 -Cw1h 0 -Cr 0 -Out 1)))
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    Assert-Equal $s.Steps.Count 2 'the normal session and the .plan-reading-x neighbour'
    Assert-True (-not $s.Sessions.ContainsKey('PR')) 'plan reading session not stored'
    Assert-True ($s.Sessions.ContainsKey('NX')) 'neighbour folder with the same prefix is kept'
    # Same folder name in another case: Windows paths are case-insensitive.
    $e2 = New-TestEnv
    $e2.Cfg = [CcDash.Config]::FromJson((@{ claudeDir = $e2.ClaudeDir; dataDir = $e2.DataDir; pricingPath = $PricingPath; planReadingDir = $wd.ToUpperInvariant() } | ConvertTo-Json -Compress))
    Add-Lines (Get-TranscriptPath $e2 'PR' $hidden) @((New-AssistantLine -Sid 'PR' -Ts $T0 -MsgId 'm2' -Usage (New-Usage -In 10 -Cw5 0 -Cw1h 0 -Cr 0 -Out 1)))
    $s2 = New-Store $e2; $s2.Load(); [void]$s2.Scan()
    Assert-Equal $s2.Steps.Count 0 'case-insensitive match'
}

Test-Case 'live: a running plan reading session is not listed' {
    $e = New-TestEnv
    $wd = Join-Path $e.Root 'dash\.plan-reading'
    $e.Cfg = [CcDash.Config]::FromJson((@{ claudeDir = $e.ClaudeDir; dataDir = $e.DataDir; pricingPath = $PricingPath; planReadingDir = $wd } | ConvertTo-Json -Compress))
    Write-LiveSession $e 'a.json' $PID 'S1' 'busy'
    Write-LiveSession $e 'b.json' $PID 'PR' 'busy' -Cwd ($wd.ToUpperInvariant() + '\')
    Write-LiveSession $e 'c.json' $PID 'NX' 'busy' -Cwd ($wd + '-x')
    $s = New-LoadedStore $e
    $ids = @([CcDash.Analytics]::new($s).ReadLiveSessions() | ForEach-Object Sid)
    Assert-SetEqual $ids @('S1', 'NX') 'the plan reading session is hidden, a neighbour folder is not'
}

Test-Case 'live: sessions in the plugins\data folder of the Claude Code folder are not listed' {
    $e = New-TestEnv
    $pd = Join-Path $e.ClaudeDir 'plugins\data'
    Write-LiveSession $e 'a.json' $PID 'S1' 'busy'
    Write-LiveSession $e 'b.json' $PID 'P1' 'busy' -Cwd $pd
    Write-LiveSession $e 'c.json' $PID 'P2' 'busy' -Cwd ($pd.ToUpperInvariant().Replace('\', '/') + '/made-up/run')
    Write-LiveSession $e 'd.json' $PID 'P3' 'busy' -Cwd ($pd + '\')
    Write-LiveSession $e 'e.json' $PID 'N1' 'busy' -Cwd ($pd + '-old')
    Write-LiveSession $e 'f.json' $PID 'N2' 'busy' -Cwd (Join-Path $e.ClaudeDir 'plugins')
    Write-LiveSession $e 'g.json' $PID 'N3' 'busy' -Cwd 'C:\work\plugins\data'
    $ids = @([CcDash.Analytics]::new((New-LoadedStore $e)).ReadLiveSessions() | ForEach-Object Sid)
    Assert-SetEqual $ids @('S1', 'N1', 'N2', 'N3') 'the folder and what is below it are hidden, others are not'
    # A Claude folder written with forward slashes and one at the end.
    $e.Cfg.ClaudeDir = $e.ClaudeDir.Replace('\', '/') + '/'
    $ids = @([CcDash.Analytics]::new((New-LoadedStore $e)).ReadLiveSessions() | ForEach-Object Sid)
    Assert-SetEqual $ids @('S1', 'N1', 'N2', 'N3') 'the spelling of the Claude folder does not matter'
}

Test-Case 'live: plugin runs in plugins\data do not show as ended either, and the reports keep them' {
    $e = New-TestEnv; $now = Get-NowMs
    $pd = Join-Path $e.ClaudeDir 'plugins\data\made-up'
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-StdStepLine -Sid S1 -Ts ($now - $MS_HOUR) -MsgId 'pe0'))
    # More runs than the list has places, all later than the normal session. One of them is still running.
    $max = [CcDash.Analytics]::RecentEndedMax
    foreach ($i in 0..$max) { Add-Lines (Get-TranscriptPath $e "PL$i" 'plugin-data') @((New-StdStepLine -Sid "PL$i" -Ts ($now - 1000 - $i) -MsgId "pe-$i" -Cwd $pd)) }
    Write-LiveSession $e 'p.json' $PID 'PL0' 'busy' -Cwd $pd
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    Assert-SetEqual @((ConvertTo-Plain $an.Live()).sessions | ForEach-Object sid) @('S1') 'only the normal session'
    $p = ConvertTo-Plain ($an.Projects($now - $MS_DAY, $now + $MS_HOUR))
    Assert-Equal @($p.projects).Count 2 'the reports have both projects'
}

Test-Case 'live: plan reading job shows as unreadable after two unreadable runs in a row' {
    $e = New-TestEnv
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $since = (Get-NowMs) - 2 * $MS_HOUR
    $state = Join-Path $e.DataDir 'plan-reading.json'
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    [IO.File]::WriteAllText($state, (@{ lastRunEnd = 1; lastResult = 'unreadable'; unreadableCount = 1; unreadableSince = $since } | ConvertTo-Json -Compress), $Utf8)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-Equal $r.planJob.unreadable $false 'one run is not enough'
    [IO.File]::WriteAllText($state, (@{ lastRunEnd = 1; lastResult = 'unreadable'; unreadableCount = 2; unreadableSince = $since } | ConvertTo-Json -Compress), $Utf8)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-Equal $r.planJob.unreadable $true 'unreadable'; Assert-Equal ([long]$r.planJob.since) $since 'since'; Assert-Equal ([int]$r.planJob.runs) 2 'runs'
    # The state file of an older version: its session is gone, so its warning is too.
    [IO.File]::WriteAllText($state, (@{ lastRunEnd = 1; lastResult = 'stuck'; stuckCount = 5; stuckSince = $since } | ConvertTo-Json -Compress), $Utf8)
    Assert-Equal (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).planJob.unreadable $false 'old state: no warning'
    Remove-Item $state
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-Equal $r.planJob.unreadable $false 'no job state: no warning'
}

# ---------------------------------------------------------------- browser choice

. (Join-Path $RepoRoot 'tools\lib\Browser.ps1')

Test-Case 'browser: empty or default means the system default browser' {
    Assert-Equal (Resolve-Browser '') $null 'empty'
    Assert-Equal (Resolve-Browser 'default') $null 'default'
    Assert-Equal (Resolve-Browser 'Default') $null 'case'
}

Test-Case 'browser: a full path to an existing exe is used as is; a missing one fails' {
    $dir = New-TempDir
    $exe = Join-Path $dir 'my browser.exe'; [IO.File]::WriteAllText($exe, '')
    Assert-Equal (Resolve-Browser $exe) $exe 'existing path'
    $err = $null
    try { [void](Resolve-Browser (Join-Path $dir 'missing.exe')) } catch { $err = $_.Exception.Message }
    Assert-True ($err -like '*not found*') "missing path: $err"
}

Test-Case 'browser: a name is found through App Paths, with friendly aliases' {
    $dir = New-TempDir
    $exe = Join-Path $dir 'msedge.exe'; [IO.File]::WriteAllText($exe, '')
    $fox = Join-Path $dir 'waterfox.exe'; [IO.File]::WriteAllText($fox, '')
    $key = 'HKCU:\Software\CcDashTest-' + [guid]::NewGuid().ToString('N')
    try {
        foreach ($p in $exe, $fox) {
            $k = New-Item -Force -Path (Join-Path $key ('App Paths\' + (Split-Path -Leaf $p)))
            Set-ItemProperty -Path $k.PSPath -Name '(default)' -Value $p
        }
        $roots = @(Join-Path $key 'App Paths')
        Assert-Equal (Resolve-Browser 'edge' -AppPathsRoots $roots) $exe 'alias edge -> msedge.exe'
        Assert-Equal (Resolve-Browser 'msedge' -AppPathsRoots $roots) $exe 'exe name'
        Assert-Equal (Resolve-Browser 'Waterfox' -AppPathsRoots $roots) $fox 'any name, case-insensitive'
        $err = $null
        try { [void](Resolve-Browser 'nosuchbrowser' -AppPathsRoots $roots) } catch { $err = $_.Exception.Message }
        Assert-True ($err -like '*nosuchbrowser*full path*') "unknown name: $err"
    }
    finally { Remove-Item -Recurse -Force $key -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- feed

Test-Case 'feed: items, redaction, ordering, truncation, eligibility' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 10 * $MS_MIN
    $long = 'word ' * 300
    Add-Lines (Get-TranscriptPath $e 'S-F') @(
        (New-UserLine -Sid S-F -Uuid f1 -Ts $t -Content 'deploy it with password=hunter2 please'),
        (New-AssistantLine -Sid S-F -Ts ($t + 1000) -MsgId f_a -Content @((New-TextBlock 'Working on it. token: abc123'))),
        (New-AssistantLine -Sid S-F -Ts ($t + 2000) -MsgId f_b -Content @((New-ToolUse 'ft1' 'Bash' @{ command = 'curl https://x.invalid --data api_key=SECRETVALUE' }))),
        (New-AssistantLine -Sid S-F -Ts ($t + 3000) -MsgId f_c -Content @((New-ToolUse 'ft2' 'Edit' @{ file_path = 'C:\work\alpha\a.txt' }))),
        (New-AssistantLine -Sid S-F -Ts ($t + 4000) -MsgId f_d -Content @((New-ToolUse 'ft3' 'WebFetch' @{ url = 'https://example.com/path?q=1' }))),
        (New-CompactLine -Sid S-F -Uuid fc -Ts ($t + 5000)),
        (New-AssistantLine -Sid S-F -Ts ($t + 6000) -MsgId f_e -Side -Content @((New-TextBlock 'SIDECHAIN TEXT'))),
        (New-UserLine -Sid S-F -Uuid fm -Ts ($t + 7000) -Content 'meta prompt' -Meta),
        (New-EditResultLine -Sid S-F -Uuid fr -Ts ($t + 8000) -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('+x'))) }),
        (New-UserLine -Sid S-F -Uuid f2 -Ts ($t + 9000) -Content $long)
    )
    Add-Lines (Get-TranscriptPath $e 'S-OLD') @((New-UserLine -Sid S-OLD -Uuid fo -Ts ($now - 2 * $MS_HOUR) -Content 'stale session prompt'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Feed(80))
    $items = @($r.items)
    Assert-Equal (($items | ForEach-Object kind) -join ',') 'prompt,text,tool,tool,tool,compact,prompt' 'kinds in time order'
    Assert-Equal (($items.ts | Sort-Object) -join ',') ($items.ts -join ',') 'ascending ts'
    Assert-True ($items[0].text -notlike '*hunter2*') 'prompt secret masked'
    Assert-True ($items[0].text.Contains('password=[redacted]')) 'prompt marker'
    Assert-Equal $items[1].text 'Working on it. token: [redacted]' 'assistant text masked'
    Assert-Equal $items[2].tool 'Bash' 'tool name'
    Assert-True ($items[2].text -notlike '*SECRETVALUE*') 'command secret masked'
    Assert-Equal $items[3].text 'a.txt' 'file tool shows the file name'
    Assert-Equal $items[4].text 'example.com' 'url tool shows the host'
    Assert-Equal $items[5].text 'Context compacted' 'compact text'
    Assert-Equal $items[6].text.Length 400 'long prompt truncated to 400'
    Assert-True ($items[6].text.EndsWith([string][char]0x2026)) 'ellipsis'
    Assert-True (-not (($items | ForEach-Object text) -contains 'SIDECHAIN TEXT')) 'sidechain skipped'
    Assert-True (-not (($items | ForEach-Object text) -contains 'stale session prompt')) 'stale session not listed'
    Assert-Equal @($items | Where-Object { $_.sid -ne 'S-F' }).Count 0 'all items belong to S-F'
    $r3 = ConvertTo-Plain ($an.Feed(3))
    Assert-Equal @($r3.items).Count 3 'max items'
    Assert-Equal @($r3.items)[2].kind 'prompt' 'max keeps the newest'
}
Test-Case 'feed: a prompt typed while Claude works is shown, and a message from a program is not' {
    $e = New-TestEnv
    $t = (Get-NowMs) - 5 * $MS_MIN
    Add-Lines (Get-TranscriptPath $e 'S-F') @(
        (New-UserLine -Sid S-F -Uuid f1 -Ts $t -Content 'first'),
        (New-QueuedLine -Sid S-F -Uuid f2 -Ts ($t + 1000) -Prompt 'second, password=hunter2'),
        (New-QueuedLine -Sid S-F -Uuid f3 -Ts ($t + 2000) -Kind 'peer')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $items = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Feed(80))).items)
    Assert-Equal (($items | ForEach-Object { "$($_.kind):$($_.text)" }) -join '|') 'prompt:first|prompt:second, password=[redacted]' 'items'
}
Test-Case 'feed: feedShowText=false hides all text' {
    $e = New-TestEnv -FeedShowText $false
    $t = (Get-NowMs) - 5 * $MS_MIN
    Add-Lines (Get-TranscriptPath $e 'S-F') @(
        (New-UserLine -Sid S-F -Uuid f1 -Ts $t -Content 'secret plans'),
        (New-AssistantLine -Sid S-F -Ts ($t + 1000) -MsgId f_a -Content @((New-TextBlock 'answer'), (New-ToolUse 'ft1' 'Bash' @{ command = 'ls' }))),
        (New-CompactLine -Sid S-F -Uuid fc -Ts ($t + 2000))
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $items = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Feed(80))).items)
    Assert-Equal $items.Count 4 'items'
    foreach ($i in $items | Where-Object kind -ne 'compact') { Assert-Equal $i.text $null "text hidden for $($i.kind)" }
}
Test-Case 'feed: a line with half a character pair costs only that character, not the feed' {
    $e = New-TestEnv; $now = Get-NowMs
    $half = '\ud83d'; $mark = [char]0xFFFD
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Sid S1 -Uuid hf1 -Ts ($now - 9000) -Content 'before'),
        (New-UserLine -Sid S1 -Uuid hf2 -Ts ($now - 8000) -Content 'cut HALF here').Replace('HALF', $half),
        (New-AssistantLine -Sid S1 -Ts ($now - 7000) -MsgId hfm -Content @((New-TextBlock 'answer HALF'), (New-ToolUse 'hft' 'Bash' @{ command = 'echo HALF' }))).Replace('HALF', $half),
        (New-UserLine -Sid S1 -Uuid hf3 -Ts ($now - 6000) -Content 'after'))
    Add-Lines (Get-TranscriptPath $e 'S2') @((New-UserLine -Sid S2 -Uuid hf4 -Ts ($now - 5000) -Content 'another session'))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Feed(80, $null))
    Assert-Equal (@($r.items.text) -join '|') "before|cut $mark here|answer $mark|echo $mark|after|another session" 'every line is there, with a mark for the half'
    Assert-True ((ConvertTo-Plain ($an.Feed(80, $r.version))).unchanged) 'and the next request works too'
    Assert-Equal (Get-Ev $s 'p').Count 4 'every prompt is counted'
}

Test-Case 'live: nothing new gives a short answer, and each input gives the whole one' {
    $e = New-TestEnv
    $e.Cfg.ExcludedSessionsPath = Join-Path $e.Root 'excluded.txt'
    $now = Get-NowMs
    $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-StdStepLine -Sid S1 -Ts ($now - 2 * $MS_HOUR) -MsgId 'uv1'))
    Write-LiveSession $e "$PID.json" $PID 'S1' 'busy' 'Tidy'
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $pins = [string[]]@()
    $ask = { param($Version, $Tick = 1000) ConvertTo-Plain ($an.Live($pins, $Version, $Tick)) }
    # Asks with the last version. "Changed" is the whole answer, with another version. Then the new one must hold, so that the next check means something.
    $state = @{ v = $null }
    $changed = {
        param([string]$What)
        $r = & $ask $state.v
        Assert-True ($null -eq $r.PSObject.Properties['unchanged'] -and $r.version -cne $state.v -and $null -ne $r.sessions) "the whole answer: $What"
        # A new plan reading also teaches the memory something: that is one more change.
        $settled = & $ask $r.version
        if ($null -eq $settled.PSObject.Properties['unchanged']) { $r = $settled }
        $state.v = $r.version
        Assert-Equal (& $ask $state.v).unchanged $true "then nothing new: $What"
        $r
    }
    [void](& $changed 'no version')
    $same = & $ask $state.v
    Assert-Equal (($same.PSObject.Properties.Name | Sort-Object) -join ',') 'now,unchanged,version' 'no data in the short answer'
    Assert-Equal $same.version $state.v 'the version stays'
    [void]$s.Scan(); [void]$s.ScanHot()
    Assert-Equal (& $ask $state.v).unchanged $true 'a scan that read nothing'
    foreach ($bad in 'x', '-', '', ($state.v + '0'), ($state.v -replace '-.*$', ''), ($state.v -replace '-.*$', '-'), ($state.v -replace '-.*$', '--1')) {
        Assert-True ($null -ne (& $ask $bad).sessions) "a version that is none: $bad"
    }

    # The store.
    Add-Lines $f @((New-StdStepLine -Sid S1 -Ts ($now - $MS_HOUR) -MsgId 'uv2')); [void]$s.ScanHot()
    Assert-Equal (& $changed 'a new step').sessions[0].steps 2 'two steps'
    $line = New-AssistantLine -Ts ($now - $MS_HOUR) -MsgId 'uv2' -Usage (New-Usage -In 10000 -Cw5 60000 -Cw1h 40000 -Cr 1000000 -Out 60000)
    Add-Lines $f @($line); [void]$s.ScanHot()
    Assert-Equal (& $changed 'more output in a step that is there').sessions[0].valueMix.output 2.2 'the higher count'
    Add-Lines $f @((New-TitleLine 'S1' 'A title')); [void]$s.ScanHot(); [void](& $changed 'a title')

    # The session files, and whether the process runs.
    Write-LiveSession $e "$PID.json" $PID 'S1' 'waiting' 'Tidy'
    Assert-Equal (& $changed 'a status').counts.waiting 1 'waits for input'
    Write-LiveSession $e 'other.json' $PID 'S2' 'idle' 'Second'
    Assert-Equal @((& $changed 'a new session file').sessions).Count 2 'two sessions'
    Write-LiveSession $e 'other.json' (Get-DeadPid) 'S2' 'idle' 'Second'
    Assert-Equal @((& $changed 'a process that ended').sessions).Count 1 'one session'
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        # Named by the user, so it is not a helper of the session of this process.
        Write-LiveSession $e 'other.json' $runner.Id 'S2' 'idle' 'Second' -NameSource 'user'
        Assert-Equal @((& $changed 'a running process').sessions).Count 2 'two again'
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
    Assert-Equal @((& $changed 'the process ended and left its file').sessions).Count 1 'no file changed, still seen'

    # The page's pins.
    $pins = [string[]]@('S1'); [void](& $changed 'a pin')
    $pins = [string[]]@('S1', 'S9'); [void](& $changed 'another pin')
    $pins = [string[]]@(); [void](& $changed 'no pin')

    # A reset with no reading yet: the plan memory has nothing to learn from it, so only the list of resets is new.
    Assert-True ($an.ChangePlanReset($now - 20 * $MS_MIN, $false)) 'recorded with no reading'
    Assert-Equal @((& $changed 'a reset with no reading').windows.planResets).Count 1 'in the list'
    Assert-True ($an.ChangePlanReset($now - 20 * $MS_MIN, $true)) 'removed with no reading'
    [void](& $changed 'and removed')
    # The files in the data folder. The test sets the times, because two writes can be close together.
    $at = [DateTime]::UtcNow.AddMinutes(-5)
    $touch = { param($Name) $at = $at.AddSeconds(1); [IO.File]::SetLastWriteTimeUtc((Join-Path $e.DataDir $Name), $at) }
    Write-PlanLimits $e ($now - $MS_MIN) @{ usedPct = 20; resetsAt = $now + $MS_HOUR } @{ usedPct = 10; resetsAt = $now + 3 * $MS_DAY }; . $touch 'ratelimits.json'
    Assert-Equal (& $changed 'a first plan reading').windows.weekly.planPct 10 'the reading'
    Write-PlanLimits $e ($now - 1000) @{ usedPct = 21; resetsAt = $now + $MS_HOUR } @{ usedPct = 11; resetsAt = $now + 3 * $MS_DAY }; . $touch 'ratelimits.json'
    Assert-Equal (& $changed 'a new plan reading').windows.weekly.planPct 11 'the new reading'
    Write-ModelLimits $e ($now - 1000) @(@{ name = 'Fable'; usedPct = 7; resetsAt = $now + 3 * $MS_DAY }); . $touch 'ratelimits-models.json'
    Assert-Equal (& $changed 'a model reading').windows.models[0].planPct 7 'the model reading'
    $reset = $now - 30 * $MS_MIN
    Assert-True ($an.ChangePlanReset($reset, $false)) 'recorded'
    Assert-Equal (& $changed 'a recorded reset').windows.weekly.resetAt $reset 'the reset'
    Assert-True ($an.ChangePlanReset($reset, $true)) 'removed'
    Assert-Equal (& $changed 'a removed reset').windows.weekly.resetAt 0 'no reset'
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-reading.json'), ('{"unreadableCount":3,"unreadableSince":' + ($now - $MS_HOUR) + '}'))
    Assert-Equal (& $changed 'the state of the plan reading job').planJob.unreadable $true 'unreadable'
    [IO.File]::WriteAllText($e.Cfg.ExcludedSessionsPath, "S1`n")
    Assert-Equal (& $changed 'an excluded session').sessions[0].excluded $true 'excluded'
    Remove-Item -LiteralPath (Join-Path $e.DataDir 'ratelimits.json')
    Assert-Equal (& $changed 'the reading is gone').windows.weekly.source 'estimate' 'an estimate again'

    # Another start of the dashboard: the config and the prices can be other ones.
    Assert-True ($null -ne (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live($pins, $state.v, 1000))).sessions) 'a version from before a restart'
}
Test-Case 'live: an unchanged answer stands for 10 seconds at most' {
    $e = New-TestEnv
    $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    $first = ConvertTo-Plain ($an.Live($null, $null, 5000))
    $isShort = { param($Answer) $null -ne (ConvertTo-Plain $Answer).PSObject.Properties['unchanged'] }
    Assert-True (& $isShort ($an.Live($null, $first.version, 5000))) 'at once'
    Assert-True (& $isShort ($an.Live($null, $first.version, 14999))) 'just before'
    Assert-True (-not (& $isShort ($an.Live($null, $first.version, 15000)))) '10 s'
    Assert-True (-not (& $isShort ($an.Live($null, $first.version, 4999)))) 'a time that is not over yet'
    # Short answers in between do not make it longer.
    $second = ConvertTo-Plain ($an.Live($null, $first.version, 15000))
    Assert-True ($second.version -cne $first.version -and (& $isShort ($an.Live($null, $second.version, 24999)))) 'counts from the new answer'
    $feed = ConvertTo-Plain ($an.Feed(80, $null, 5000))
    Assert-True (& $isShort ($an.Feed(80, $feed.version, 14999))) 'the feed: just before'
    Assert-True (-not (& $isShort ($an.Feed(80, $feed.version, 15000)))) 'the feed: 10 s'
    Assert-Equal ([CcDash.Analytics]::UnchangedMs) 10000 'the limit'
    # The clock of a request is one that a change of the system time does not move.
    foreach ($what in 'Live', 'Feed') {
        $before = [Environment]::TickCount64
        $version = (ConvertTo-Plain $(if ($what -eq 'Live') { $an.Live($null) } else { $an.Feed() })).version
        $after = [Environment]::TickCount64
        $tick = [long]($version -split '-')[-1]
        Assert-True ($tick -ge $before -and $tick -le $after) "$what`: $before <= $tick <= $after"
    }
}
Test-Case 'feed: nothing new gives a short answer and reads no transcript, and each input gives the whole one' {
    $e = New-TestEnv
    $now = Get-NowMs; $t = $now - 10 * $MS_MIN
    $f = Get-TranscriptPath $e 'S1'; $g = Get-TranscriptPath $e 'S2'
    Add-Lines $f @((New-UserLine -Sid S1 -Uuid fv1 -Ts ($t + 1) -Content 'first'))
    Add-Lines $g @((New-UserLine -Sid S2 -Uuid fv2 -Ts ($t + 2) -Content 'second'))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $ask = { param($Version, $Max = 80) ConvertTo-Plain ($an.Feed($Max, $Version, 1000)) }
    $texts = { param($Answer) @($Answer.items | ForEach-Object text) -join ',' }
    $r = & $ask ''
    Assert-Equal "$(& $texts $r) $($an.FeedReads)" 'first,second 2' 'both are read'
    $same = & $ask $r.version
    Assert-Equal (($same.PSObject.Properties.Name | Sort-Object) -join ',') 'now,unchanged,version' 'no items in the short answer'
    Assert-Equal "$($same.unchanged) $($same.version -ceq $r.version) $($an.FeedReads)" 'True True 2' 'nothing new, nothing read'
    Assert-Equal "$(& $texts (& $ask 'x')) $($an.FeedReads)" 'first,second 2' 'another page: the whole answer, from memory'
    Assert-Equal (& $texts (& $ask $r.version 1)) 'second' 'another number of items'

    # A transcript that grew: only that one is read again. The store does not need to know it yet.
    Add-Lines $f @((New-UserLine -Sid S1 -Uuid fv3 -Ts ($t + 3) -Content 'third'))
    $r = & $ask $r.version
    Assert-Equal "$(& $texts $r) $($an.FeedReads)" 'first,second,third 3' 'a new line'
    # The same length, another time.
    [IO.File]::WriteAllText($f, [IO.File]::ReadAllText($f).Replace('third', 'THIRD')); [IO.File]::SetLastWriteTimeUtc($f, [DateTime]::UtcNow.AddSeconds(5))
    $r = & $ask $r.version
    Assert-Equal "$(& $texts $r) $($an.FeedReads)" 'first,second,THIRD 4' 'rewritten with the same length'
    # The name of the session, from its title and from the session file.
    Add-Lines $g @((New-TitleLine 'S2' 'Titled')); [void]$s.Scan()
    $r = & $ask $r.version
    Assert-Equal $r.items[1].session 'Titled' 'a title'
    Write-LiveSession $e "$PID.json" $PID 'S2' 'busy' 'Live name'
    $r = & $ask $r.version
    Assert-Equal $r.items[1].session 'Live name' 'the name in the session file'
    # A session that is not active any more, and one that is gone.
    $s.Sessions['S1'].Last = $now - $MS_HOUR
    $r = & $ask $r.version
    Assert-Equal (& $texts $r) 'second' 'S1 is not active'
    $s.Sessions['S1'].Last = $now
    $r = & $ask $r.version
    Assert-Equal (& $texts $r) 'first,second,THIRD' 'and active again'
    Remove-Item -LiteralPath $f
    $r = & $ask $r.version
    Assert-Equal (& $texts $r) 'second' 'the transcript is gone'
    # The setting that hides text.
    $e.Cfg.FeedShowText = $false
    $r = & $ask $r.version
    Assert-Equal "$(@($r.items).Count) $($null -eq $r.items[0].text)" '1 True' 'no text'
    Assert-True ($null -ne (ConvertTo-Plain ([CcDash.Analytics]::new($s).Feed(80, $r.version, 1000))).items) 'a version from before a restart'
}
Test-Case 'feed: an item leaves the 2-hour window with no change of the file' {
    $e = New-TestEnv
    $now = Get-NowMs; $edge = $now - 2 * $MS_HOUR + 1500
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Sid S1 -Uuid fw1 -Ts $edge -Content 'old'), (New-UserLine -Sid S1 -Uuid fw2 -Ts ($edge + $MS_HOUR + 50 * $MS_MIN) -Content 'new'))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Feed(80, $null, 1000, $now))
    Assert-Equal (@($r.items.text) -join ',') 'old,new' 'both in the window'
    Assert-True ((ConvertTo-Plain ($an.Feed(80, $r.version, 1000, $now + 1500))).unchanged) 'just before'
    $r = ConvertTo-Plain ($an.Feed(80, $r.version, 1000, $now + 1501))
    Assert-Equal "$(@($r.items.text) -join ',') $($an.FeedReads)" 'new 1' 'the old one left, and nothing was read'
}
Test-Case 'feed: a text or a folder that could not be checked is read again after 10 seconds' {
    # Too many keys to check gives the same answer as a check that ran out of time.
    $many = 'a=' * ([CcDash.Analytics]::RedactMaxKeys + 1)
    $now = Get-NowMs
    $lines = [ordered]@{
        text = New-UserLine -Sid S1 -Uuid fu1 -Ts ($now - 1000) -Content $many
        folder = New-StdStepLine -Sid S1 -Ts ($now - 1000) -MsgId fu2 -Tools @(New-ToolUse 'tu1' 'Read' @{ file_path = "C:\work\$many\x.txt" })
        # These two were checked: a secret in the name does not go away with another try.
        secret = New-StdStepLine -Sid S1 -Ts ($now - 1000) -MsgId fu3 -Tools @(New-ToolUse 'tu2' 'Read' @{ file_path = 'C:\work\password=example\x.txt' })
        plain = New-StdStepLine -Sid S1 -Ts ($now - 1000) -MsgId fu4 -Tools @(New-ToolUse 'tu3' 'Read' @{ file_path = 'C:\work\beta\x.txt' })
    }
    foreach ($what in $lines.Keys) {
        $e = New-TestEnv
        Add-Lines (Get-TranscriptPath $e 'S1') @($lines[$what])
        $s = New-LoadedStore $e; [void]$s.Scan()
        $an = [CcDash.Analytics]::new($s)
        $r = ConvertTo-Plain ($an.Feed(80, $null, 5000, $now))
        $x = @($r.items)[0]
        if ($what -eq 'text') { Assert-True ($x.text.StartsWith('[hidden: ')) 'the text is hidden' }
        else { Assert-Equal "$($x.text) $($x.hasPath) $($x.pathKey)" "x.txt True $(if ($what -eq 'plain') { 'c:\work\beta\x.txt' })" "$what`: the folder" }
        [void]$an.Feed(80, $null, 14999, $now)
        Assert-Equal $an.FeedReads 1 "$what`: just before"
        [void]$an.Feed(80, $null, 15000, $now)
        Assert-Equal $an.FeedReads $(if ($what -in 'text', 'folder') { 2 } else { 1 }) "$what`: 10 s"
    }
}
Test-Case 'feed: only the sessions of the last feed stay in memory, and nothing when no page asks' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($sid in 'S1', 'S2') { Add-Lines (Get-TranscriptPath $e $sid) @((New-UserLine -Sid $sid -Uuid "fm$sid" -Ts ($now - 1000) -Content $sid)) }
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $feed = { param([long]$Tick) $r = ConvertTo-Plain ($an.Feed(80, $null, $Tick, $now)); "$((@($r.items.text) | Sort-Object) -join ',') $($an.FeedReads)" }
    Assert-Equal (& $feed 1000) 'S1,S2 2' 'both are read'
    Assert-Equal (& $feed 1000) 'S1,S2 2' 'from memory'
    $s.Sessions['S1'].Last = $now - $MS_HOUR
    Assert-Equal (& $feed 1000) 'S2 2' 'S1 is not active'
    $s.Sessions['S1'].Last = $now
    Assert-Equal (& $feed 2000) 'S1,S2 3' 'S1 was not kept, S2 was'

    $idle = [CcDash.Analytics]::FeedIdleMs
    Assert-Equal $idle 600000 'the limit'
    Assert-Equal $an.TrimFeed(2000 + $idle - 1) 2 'just before'
    # A short answer is a request too.
    $v = (ConvertTo-Plain ($an.Feed(80, $null, 3000, $now))).version
    Assert-True ((ConvertTo-Plain ($an.Feed(80, $v, 4000, $now))).unchanged) 'a short answer'
    Assert-Equal $an.TrimFeed(4000 + $idle - 1) 2 'counts from the last request'
    # The server does it on a timer, under the store lock.
    $srv = [CcDash.Server]::new($s, $an)
    Assert-True ($srv.TrimFeed(4000 + $idle)) 'it had the lock'
    Assert-Equal $an.TrimFeed(4000) 0 'nothing is left'
    Assert-Equal (& $feed 5000000) 'S1,S2 5' 'the next request reads again'
    $gate = [CcDash.Server].GetField('_gate', [Reflection.BindingFlags]'NonPublic,Instance').GetValue($srv)
    $job = [powershell]::Create().AddScript({ param($Gate, $Held, $Done) [Threading.Monitor]::Enter($Gate); [void]$Held.Set(); [void]$Done.WaitOne(10000); [Threading.Monitor]::Exit($Gate) })
    $held = [Threading.ManualResetEvent]::new($false); $done = [Threading.ManualResetEvent]::new($false)
    $run = $job.AddArgument($gate).AddArgument($held).AddArgument($done).BeginInvoke()
    try { Assert-True ($held.WaitOne(10000)) 'the lock is taken'; Assert-True (-not $srv.TrimFeed(5000000 + $idle)) 'not while a request has the lock' }
    finally { [void]$done.Set(); [void]$job.EndInvoke($run); $job.Dispose() }
    Assert-Equal $an.TrimFeed(5000000) 2 'and nothing was dropped'
    # That the timer runs is tested with a server that runs. Here only how often.
    $code = Get-Content -Raw (Join-Path $RepoRoot 'src\Server.cs')
    Assert-True ($code -match '(?m)^            _trimTimer = new Timer\(_ => TrimFeed\(Environment\.TickCount64\), null, 60_000, 60_000\);') 'the timer has no condition'
}
Test-Case 'live: midnight, and a name that a scan finds without new rows, give the whole answer' {
    $e = New-TestEnv
    $e.Cfg.ExcludedSessionsPath = Join-Path $e.Root 'excluded.txt'
    $e.Cfg.FeedShowText = $false   # no name from the first scan
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Sid S1 -Uuid mn1 -Ts ($now - 5000) -Content 'Count the files'), (New-StdStepLine -Sid S1 -Ts ($now - 1000) -MsgId mn2))
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    $midnight = [DateTimeOffset]::new([DateTime]::Today.AddDays(1)).ToUnixTimeMilliseconds()
    $v = (ConvertTo-Plain ($an.Live($null, $null, 1000, $midnight - 2000))).version
    Assert-True ((ConvertTo-Plain ($an.Live($null, $v, 1000, $midnight - 1))).unchanged) 'the same day'
    Assert-True ($null -ne (ConvertTo-Plain ($an.Live($null, $v, 1000, $midnight))).sessions) 'the next day'

    # The list of excluded sessions counts at once. The name comes with the next full scan, which reads no new row.
    [IO.File]::WriteAllText($e.Cfg.ExcludedSessionsPath, "S1`n")
    $r = ConvertTo-Plain ($an.Live($null, $null, 1000, $now))
    Assert-Equal "$($r.sessions[0].excluded) $($r.sessions[0].name)" 'True (untitled)' 'no name yet'
    $e.Cfg.FeedShowText = $true
    Assert-Equal $s.Scan() 0 'no new rows'
    $r = ConvertTo-Plain ($an.Live($null, $r.version, 1000, $now))
    Assert-Equal @($r.sessions)[0].name 'Count the files' 'the name'
    Assert-Equal $s.Scan() 0 'again'
    Assert-True ((ConvertTo-Plain ($an.Live($null, $r.version, 1000, $now))).unchanged) 'and then nothing is new'
}
Test-Case 'live: the page counts the cache states with the clock of its rows' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $code = [regex]::Match($js, '(?s)  /\*\* Cache state recomputed.*?(?=  function ttlLabel\()').Value
    Assert-True ($code -like '*function cacheNow(c)*function cacheCounts(sessions)*') 'the page code was found'
    Assert-Equal ([regex]::Matches($js, '= cacheCounts\((?:lastLive\.sessions|live)\);').Count) 2 'the top line and the panel'
    $script = Join-Path (New-TempDir) 'counts.js'
    [IO.File]::WriteAllText($script, @"
var assert = require('assert');
var HOUR = 3600000, clock = 0;
function num(v) { return typeof v === 'number' ? v : 0; }
function nowMs() { return clock; }
$code
function row(name, ttl, at, live) { return { name: name, project: 'folder', live: live !== false, cache: { state: 'hot', ttlMs: ttl, expiresAt: at } }; }
var list = [row('A', HOUR, HOUR), row('(untitled)', 300000, 300000), row('ended', 300000, 1000, false),
  { name: 'new', live: true, cache: { state: 'none' } }, { name: 'old server', live: true }];
function at(ms) { clock = ms; var r = cacheCounts(list); return [r.live, r.hot, r.cooling, r.cold, r.next ? r.next.name + ' ' + r.next.rem : '-'].join(' '); }
assert.strictEqual(at(0), '4 2 0 0 folder 300000');
assert.strictEqual(at(179999), '4 2 0 0 folder 120001');
assert.strictEqual(at(180000), '4 1 1 0 folder 120000');
assert.strictEqual(at(300000), '4 1 0 1 A 3300000');
assert.strictEqual(at(3000000), '4 0 1 1 A 600000');
assert.strictEqual(at(HOUR), '4 0 0 2 -');
assert.strictEqual(cacheCounts(undefined).live, 0);
"@, $Utf8)
    $out = & node $script 2>&1
    Assert-Equal $LASTEXITCODE 0 "node: $out"
}
Test-Case 'live: what is kept between requests gives the same answer as counting everything again' {
    # Two stores read the same transcripts. One keeps lists and totals between requests, the other counts from all rows each time.
    # After each change both make the whole answer, and the two texts must be the same.
    $e = New-TestEnv
    $e.Cfg.ExcludedSessionsPath = Join-Path $e.Root 'excluded.txt'
    $data2 = Join-Path $e.Root 'data2'
    $cfg2 = [CcDash.Config]::FromJson((@{ claudeDir = $e.ClaudeDir; dataDir = $data2; pricingPath = $PricingPath } | ConvertTo-Json -Compress))
    $cfg2.ExcludedSessionsPath = $e.Cfg.ExcludedSessionsPath
    $e2 = [pscustomobject]@{ DataDir = $data2; Cfg = $cfg2 }
    $real = Get-NowMs
    $rnd = [Random]::new(7)
    $models = 'claude-opus-5-5', 'claude-fable-5-1', 'claude-haiku-4-5'
    $n = @{ id = 0 }
    $step = {
        param([string]$Sid, [long]$Ts, [string]$Id = '', [long]$Out = 0)
        $n.id++
        if (-not $Id) { $Id = "q$($n.id)" }
        if (-not $Out) { $Out = $rnd.Next(1, 4000) }
        $use = New-Usage -In $rnd.Next(5000) -Cw5 ($rnd.Next(2) * $rnd.Next(9000)) -Cw1h ($rnd.Next(2) * $rnd.Next(9000)) -Cr $rnd.Next(300000) -Out $Out -Speed ('standard', 'fast')[$rnd.Next(5) -eq 0]
        New-AssistantLine -Sid $Sid -Ts $Ts -MsgId $Id -Model $models[$rnd.Next(3)] -Cwd "C:\work\p$($rnd.Next(4))\app" -Side:($rnd.Next(4) -eq 0) -Usage $use -Content @((New-ToolUse "tu$($n.id)" 'Bash'))
    }
    $path = { param([string]$Sid) Get-TranscriptPath $e $Sid }

    # 40 sessions over the 30 days before now, and one that works now.
    foreach ($i in 1..40) {
        $at = $real - $rnd.NextInt64($MS_HOUR, 30 * $MS_DAY)
        $lines = foreach ($k in 1..$rnd.Next(3, 15)) { & $step "S$i" ($at + $k * $rnd.Next(1000, 900000)) }
        Add-Lines (& $path "S$i") (@(New-UserLine -Sid "S$i" -Uuid "su$i" -Ts $at) + @($lines))
    }
    Add-Lines (& $path 'W') @((New-TitleLine 'W' 'Work'), (New-UserLine -Sid W -Uuid wu1 -Ts ($real - $MS_HOUR)), (& $step 'W' ($real - $MS_HOUR + 1000) 'w1' 500))
    Write-LiveSession $e "$PID.json" $PID 'W' 'busy' 'Work'
    $fast = New-LoadedStore $e
    $slow = New-LoadedStore $e2; $slow.Shortcuts = $false
    $anFast = [CcDash.Analytics]::new($fast); $anSlow = [CcDash.Analytics]::new($slow)
    $state = @{ now = $real; pins = [string[]]@(); last = '' }
    $text = { param($An) [CcDash.J]::ToJson($An.Live($state.pins, '', 1000, $state.now)) -replace '"version":"[^"]*",', '' -replace '"serverStart":\d+,', '' }
    # Returns the answer. It must differ from the one before in more than the time, or the change was no test of anything.
    $check = {
        param([string]$What, [switch]$ByChance)
        foreach ($s in $fast, $slow) { [void]$s.Scan(); [void]$s.ScanHot() }
        $a = & $text $anFast; $b = & $text $anSlow
        if ($a -cne $b) {
            $at = 0; while ($at -lt $a.Length -and $at -lt $b.Length -and $a[$at] -ceq $b[$at]) { $at++ }
            $from = [Math]::Max(0, $at - 100)
            throw "$What`: kept: ...$($a.Substring($from, [Math]::Min(160, $a.Length - $from)))  counted again: ...$($b.Substring($from, [Math]::Min(160, $b.Length - $from)))"
        }
        # The order too: steps of the same time have one, and sums and the cache state follow it.
        Assert-True (($fast.StepList.Key -join ',') -ceq ($slow.StepList.Key -join ',')) "$What`: the order of the steps"
        Assert-True (($fast.EventList.Key -join ',') -ceq ($slow.EventList.Key -join ',')) "$What`: the order of the events"
        Assert-True (($fast.StepsOf('W').Steps.Key -join ',') -ceq ($slow.StepsOf('W').Steps.Key -join ',')) "$What`: the order in a session"
        $shown = $a -replace '"now":\d+,', ''
        if (-not $ByChance) { Assert-True ($shown -cne $state.last) "$What changed something" }
        $state.last = $shown
        $a | ConvertFrom-Json -Depth 30
    }
    $card = { param($Answer, [string]$Sid) $Answer.sessions | Where-Object sid -eq $Sid }
    $r = & $check 'the start'
    Assert-True (@($r.sessions).Count -gt 5) 'there are cards'

    # Steps.
    Add-Lines (& $path 'W') @((& $step 'W' ($real - 60000) 'w2' 100))
    $r = & $check 'a new step'; $before = (& $card $r 'W').raw
    Add-Lines (& $path 'W') @((& $step 'W' ($real - 60000) 'w2' 5000))
    $r = & $check 'a step again with more output'; Assert-True ((& $card $r 'W').raw -ne $before) 'counted'
    Add-Lines (& $path 'S1') @((& $step 'S1' ($real - 50000) 'w2' 6000))
    [void](& $check 'the same step from the transcript of another session, with more output')
    foreach ($k in 1..3) { Add-Lines (& $path 'W') @((& $step 'W' ($real - 40000) "same$k")); [void](& $check "steps of the same time, $k") }
    Add-Lines (& $path 'W') @((& $step 'W' ($real - 20 * $MS_DAY) 'old1'))
    [void](& $check 'an old step that comes late')
    Add-Lines (& $path 'W') @((& $step 'W' ($real - 45000) 'late1'), (& $step 'W' ($real - 40000) 'late2'))
    [void](& $check 'steps between others')
    Add-Lines (& $path 'OLD') @(foreach ($k in 1..600) { & $step 'OLD' ($real - 25 * $MS_DAY + (600 - $k) * 1000) })
    $state.pins = [string[]]@('OLD')
    $r = & $check 'a whole old transcript, newest line first'; Assert-Equal (& $card $r 'OLD').steps 600 'all its steps'
    Add-Lines (& $path 'NEW') @((New-UserLine -Sid NEW -Uuid nu1 -Ts ($real - 30000)), (& $step 'NEW' ($real - 29000)))
    [void](& $check 'a new session')

    Add-Lines (& $path 'W') @((& $step 'W' ($real - 40000) 'same4')); [void](& $check 'a step of the same time as older ones, when there are later ones')
    # The folder of one step alone can change the label of another project.
    Add-Lines (& $path 'L') @((New-StdStepLine -Sid L -Ts ($real - 28000) -MsgId l1 -Cwd 'C:\work\solo'))
    $r = & $check 'another project'; Assert-Equal (& $card $r 'L').project 'solo' 'its folder'
    Add-Lines (& $path 'W') @((New-StdStepLine -Sid W -Ts ($real - 50000) -MsgId l2 -Cwd 'C:\other\solo'))
    $r = & $check 'a step in a folder of the same name'; Assert-Equal (& $card $r 'L').project 'work\solo' 'now with the folder above'

    # Events of each kind, now and late.
    $f = @{ filePath = 'C:\work\p1\app\a.txt'; structuredPatch = @((New-Patch @('-a', '+b', '+c'))) }
    foreach ($at in ($real - 20000), ($real - 2 * $MS_HOUR), ($real - 9 * $MS_DAY)) {
        Add-Lines (& $path 'W') @((New-UserLine -Sid W -Uuid "p$at" -Ts $at), (New-CompactLine -Sid W -Uuid "c$at" -Ts $at), (New-EditResultLine -Sid W -Uuid "e$at" -Ts $at -Result $f), (& $step 'W' $at))
        $r = & $check 'a prompt, a compaction, an edit and a tool call'
        Assert-Equal (& $card $r 'W').lastPrompt ($real - 20000) 'the latest prompt, not the last one that came'
    }

    # Forks and continued chats.
    Add-Lines (& $path 'F') @((New-UserLine -Sid W -Uuid wu1 -Ts ($real - $MS_HOUR)), (New-TitleLine 'F' 'Work (fork)'), (New-UserLine -Sid F -Uuid fu1 -Ts ($real - 1000)), (& $step 'F' ($real - 900)))
    $r = & $check 'a fork'; Assert-Equal (& $card $r 'W').forks 1 'in the card of the main session'
    Add-Lines (& $path 'F') @((& $step 'F' ($real - 800))); [void](& $check 'a step in the fork')
    Add-Lines (& $path 'O') @((New-UserLine -Sid O -Uuid ou1 -Ts ($real - 3 * $MS_HOUR)), (& $step 'O' ($real - 3 * $MS_HOUR + 1000)))
    [void](& $check 'a chat')
    Add-Lines (& $path 'N') @((New-UserLine -Sid N -Uuid ou1 -Ts ($real - 3 * $MS_HOUR)), (New-UserLine -Sid N -Uuid nn1 -Ts ($real - 700)), (& $step 'N' ($real - 600)))
    $r = & $check 'goes on in another transcript'; Assert-Equal (& $card $r 'N').parts 2 'one card'
    # The other way round: lines of a transcript in use are found later in an older transcript. The rows go to that one.
    Add-Lines (& $path 'N') @((New-UserLine -Sid N -Uuid mv1 -Ts ($real - 550)), (New-StdStepLine -Sid N -Ts ($real - 540) -MsgId mv2 -Cwd 'C:\work\p1\app'))
    [void](& $check 'a prompt and a step'); $had = $fast.StepsOf('N').Steps.Count
    Add-Lines (& $path 'M') @((New-UserLine -Sid M -Uuid mv1 -Ts ($real - 550)), (New-StdStepLine -Sid M -Ts ($real - 540) -MsgId mv2 -Cwd 'C:\work\moved\app'))
    [IO.File]::SetCreationTimeUtc((& $path 'M'), [DateTime]::UtcNow.AddDays(-2))
    [void](& $check 'the same lines in an older transcript that is found later')
    Assert-Equal "$($fast.StepsOf('N').Steps.Count) $($fast.StepsOf('M').Steps.Count) $($fast.Events['mv1'].Sid) $($fast.Steps['mv2:req_mv2'].Cwd)" "$($had - 1) 1 M C:\work\moved\app" 'they belong to the older transcript'

    # Excluded sessions, pins, a session that ends.
    [IO.File]::WriteAllText($e.Cfg.ExcludedSessionsPath, "W`nS2`n")
    $r = & $check 'excluded'; Assert-Equal (& $card $r 'W').excluded $true 'W is out'
    Add-Lines (& $path 'W') @((& $step 'W' ($real - 500))); [void](& $check 'a step in an excluded session')
    [IO.File]::WriteAllText($e.Cfg.ExcludedSessionsPath, "S2`n"); [void](& $check 'one is in again')
    $state.pins = [string[]]@('S3', 'S4', 'O'); [void](& $check 'pins')
    Remove-Item -LiteralPath (Join-Path $e.ClaudeDir "sessions\$PID.json")
    $r = & $check 'the session ended'; Assert-Equal (& $card $r 'W').live $false 'ended'

    # Plan readings and resets. The times of the files are set, because two writes can be close together.
    $stamp = @{ at = [DateTime]::UtcNow.AddDays(-1) }
    $reading = {
        param([long]$At, [double]$Five, [double]$Week)
        $stamp.at = $stamp.at.AddMinutes(1)
        foreach ($x in $e, $e2) {
            Write-PlanLimits $x $At @{ usedPct = $Five; resetsAt = $real + 2 * $MS_HOUR } @{ usedPct = $Week; resetsAt = $real + 3 * $MS_DAY }
            Write-ModelLimits $x $At @(@{ name = 'Fable'; usedPct = $Week; resetsAt = $real + 3 * $MS_DAY })
            foreach ($file in 'ratelimits.json', 'ratelimits-models.json') { [IO.File]::SetLastWriteTimeUtc((Join-Path $x.DataDir $file), $stamp.at) }
        }
    }
    & $reading ($real - 10 * $MS_MIN) 20 30
    $r = & $check 'a plan reading'; Assert-Equal $r.windows.weekly.source 'plan' 'the plan'
    & $reading ($real - 5 * $MS_MIN) 25 31; [void](& $check 'a new plan reading')
    foreach ($an in $anFast, $anSlow) { Assert-True ($an.ChangePlanReset($real - 30 * $MS_MIN, $false)) 'recorded' }
    $r = & $check 'a reset'; Assert-Equal $r.windows.weekly.resetAt ($real - 30 * $MS_MIN) 'counts from it'
    foreach ($an in $anFast, $anSlow) { Assert-True ($an.ChangePlanReset($real - 30 * $MS_MIN, $true)) 'removed' }
    [void](& $check 'no reset')

    # Only the time moves: rates, the state of the cache, midnight, the windows, the 7-day line.
    # The first steps change the time a cache has left. What the longer ones change depends on the time of the day.
    foreach ($ms in 30000, (4 * $MS_MIN), (50 * $MS_MIN), (3 * $MS_HOUR), (24 * $MS_HOUR), (3 * $MS_DAY), (4 * $MS_DAY)) { $state.now += $ms; $r = & $check "$ms ms later" -ByChance:($ms -gt $MS_HOUR) }
    Assert-True ($null -eq (& $card $r 'W') -and $null -ne (& $card $r 'S3')) 'past the 7-day line, except the pins'
    Add-Lines (& $path 'W') @((& $step 'W' ($state.now - 1000))); $r = & $check 'it goes on'; Assert-True ($null -ne (& $card $r 'W')) 'listed again'

    # The stored rows are read again, with one that is different.
    foreach ($s in $fast, $slow) {
        $s.Flush()
        $rows = [IO.File]::ReadAllText($s.EventsPath)
        $row = @($rows -split "`n" | Where-Object { $_.Contains("p$($real - 20000)`t") })[0]
        [IO.File]::WriteAllText($s.EventsPath, $rows.Replace($row, $row.Replace([string]($real - 20000), [string]($real - 10000))).Replace("p$($real - 10000)`t", "p$($real - 20000)`t"), $Utf8)
        $s.Load()
    }
    $r = & $check 'a load'; Assert-Equal (& $card $r 'W').lastPrompt ($real - 10000) 'the row from the file'

    # Many small changes by chance.
    foreach ($round in 1..40) {
        $sid = "S$($rnd.Next(1, 45))"
        $lines = foreach ($k in 1..$rnd.Next(1, 5)) {
            $at = $state.now - $(if ($rnd.Next(2)) { $rnd.Next(1, 100000) } else { $rnd.NextInt64(1, 40 * $MS_DAY) })
            if ($rnd.Next(4) -eq 0) { New-UserLine -Sid $sid -Uuid "r$round-$k" -Ts $at } elseif ($rnd.Next(3) -eq 0) { & $step $sid $at "q$($rnd.Next(1, $n.id))" $rnd.Next(4000, 9000) } else { & $step $sid $at }
        }
        Add-Lines (& $path $sid) @($lines)
        $state.now += $rnd.Next(1, 3 * $MS_HOUR)
        [void](& $check "round $round" -ByChance)
    }
}
Test-Case 'live: a request does not count old sessions again, only those with a new or changed step' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($sid in 'A', 'B') { Add-Lines (Get-TranscriptPath $e $sid) @((New-StdStepLine -Sid $sid -Ts ($now - $MS_HOUR) -MsgId "k$sid")) }
    $s = New-LoadedStore $e; [void]$s.Scan()
    $an = [CcDash.Analytics]::new($s)
    [void]$an.Live()
    $field = [CcDash.SessionSteps].GetField('Totals', [Reflection.BindingFlags]'NonPublic,Instance')
    $a = $field.GetValue($s.StepsOf('A')); $b = $field.GetValue($s.StepsOf('B')); $list = $s.StepList
    Assert-True ($null -ne $a -and $null -ne $b) 'both are kept'
    Add-Lines (Get-TranscriptPath $e 'A') @((New-StdStepLine -Sid A -Ts $now -MsgId kA2)); [void]$s.ScanHot()
    [void]$an.Live()
    Assert-True (-not [object]::ReferenceEquals($a, $field.GetValue($s.StepsOf('A')))) 'A is counted again'
    Assert-True ([object]::ReferenceEquals($b, $field.GetValue($s.StepsOf('B')))) 'B is not'
    Assert-True ([object]::ReferenceEquals($list, $s.StepList)) 'no new sort of all steps'
}

Test-Case 'live: the page keeps its data when nothing is new, and masks it again' {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $mask = [regex]::Match($js, '(?s)  function privacyEntry\(root, sid\).*?(?=  // ---------- fetch ----------)').Value
    $url = [regex]::Match($js, '(?s)  function liveUrl\(\).*?(?=  function detailUrl)').Value
    $poller = [regex]::Match($js, '(?s)  var pollers = \[\];.*?(?=  // ---------- view switching)').Value
    $live = [regex]::Match($js, '(?s)  // The live and feed answers that the page holds:.*?(?=  /\*\* Quiet status text)').Value
    $feed = [regex]::Match($js, '(?s)  // ----- feed -----.*?(?=  // ----- heat -----)').Value
    Assert-True ($mask -like '*function privacyChanged()*' -and $url -and $poller -and $live -like '*livePoller = makePoller*' -and $feed -like '*function renderFeed(d)*') 'the page code was found'
    $script = Join-Path (New-TempDir) 'held.js'
    [IO.File]::WriteAllText($script, @"
var assert = require('assert');
var HIDDEN = '-', privacy = {}, prefs = {}, pins = [], authFailed = false, lastLive = null, detailData = null, lastReport = null, reportInit = false;
var selectedProjects = [], sess = {}, serverStart = 0, clockOffset = 0, lastOkAt = 0, offline = null, lastDiffSig = '';
var none = { kick: function () { } }, diffPoller = none, detailPoller = none;
function num(v) { return typeof v === 'number' ? v : 0; }
function isNum(v) { return typeof v === 'number'; }
function shortPath(p) { return p; }
function savePrivacy() { }
function saveSess() { }
function renderDiffMsg() { }
function updatePresetLabels() { }
function setOffline(v) { offline = v; }
function liveActive() { return true; }
function setTimeout() { return 0; }   // no poll by itself: the test says when
function clearTimeout() { }
var day = 'd1';
function nowMs() { return 0; }
function dayKey() { return day; }
function hhmm() { return '10:00'; }
function fmtShortDT() { return '1 Dec'; }
// ----- the page: what the live view was drawn from, and how often the feed was built -----
var drawn = [], built = 0, feedEl = { scrollHeight: 0, scrollTop: 0, clientHeight: 0, firstChild: null, kids: [], appendChild: function (f) { this.kids = f.kids; this.firstChild = f.kids[0]; } }, other = {};
function `$(id) { return id === 'feed' ? feedEl : other; }
function clear(e) { built++; return e; }
function setText() { }
function h(tag, props) { return { props: props, kids: Array.prototype.slice.call(arguments, 2) }; }
var document = { createDocumentFragment: function () { return { kids: [], appendChild: function (k) { this.kids.push(k); } }; } };
function renderLive(d) { drawn.push(JSON.parse(JSON.stringify(d))); }
function names() { return drawn[drawn.length - 1].sessions.map(function (x) { return x.name; }).join(); }
function feedTexts() { return feedEl.kids.map(function (k) { return k.kids[3] ? k.kids[3].props.text : 'empty'; }).join(); }
// ----- the server -----
var asked = [];
function getJson(url) { return new Promise(function (ok, fail) { asked.push({ url: url, ok: ok, fail: fail }); }).then(function (d) { return applyPrivacy(url, d); }); }
$url
$mask
$poller
$live
$feed
var version = 'a-1';
function answer(url) {
  var v = /[?&]v=([^&]*)/.exec(url);
  if (v && decodeURIComponent(v[1]) === version) return { unchanged: true, version: version, now: Date.now() + 5000 };
  var row = { sid: 'S1', root: 'S1', projectKey: 'c:\\work\\a', cwdKey: 'c:\\work\\a' };
  return url.indexOf('/api/feed') === 0 ? { version: version, windowMinutes: 120, items: [Object.assign({ ts: 1, kind: 'text', session: 'Plain', text: 'words' }, row)] }
    : { version: version, now: Date.now(), serverStart: 1, sessions: [Object.assign({ name: 'Plain', valueUsd: 5 }, row)], touched: [] };
}
async function reply() { var r = asked.shift(); r.ok(answer(r.url)); await new Promise(function (ok) { setImmediate(ok); }); return r.url; }

(async function () {
  // No data yet: no version. Then the version of what the page holds.
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live');
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live?v=a-1');
  assert.ok(drawn.length === 2 && names() === 'Plain' && lastLive.sessions.length === 1, 'drawn again from the same data, so the times go on');
  assert.ok(clockOffset > 4000 && offline === false && lastOkAt > 0 && !asked.length, 'a short answer is an answer');
  // Other pins: the whole answer, and its version goes with these pins.
  pins = ['p 1', 'p2'];
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live?pins=p%201,p2');
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live?pins=p%201,p2&v=a-1');
  pins = [];
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live');
  // Something new: the old version is named, and the whole answer comes.
  version = 'b-2'; livePoller.kick(); assert.strictEqual(await reply(), '/api/live?v=a-1');
  livePoller.kick(); assert.strictEqual(await reply(), '/api/live?v=b-2');
  // Other data on the page than the version is for.
  lastLive = answer('/api/live'); livePoller.kick(); assert.strictEqual(await reply(), '/api/live');
  // A failed request changes nothing.
  livePoller.kick(); asked.shift().fail(new Error('HTTP 500')); await new Promise(function (ok) { setImmediate(ok); });
  assert.strictEqual(offline, true); livePoller.kick(); assert.strictEqual(await reply(), '/api/live?v=b-2');
  assert.strictEqual(offline, false);
  // A server older than the page sends no version.
  version = undefined; livePoller.kick(); await reply(); livePoller.kick(); assert.strictEqual(await reply(), '/api/live');
  version = 'b-2'; livePoller.kick(); await reply();

  // The feed: the same, and nothing new builds nothing.
  feedPoller.kick(); assert.strictEqual(await reply(), '/api/feed');
  assert.ok(built === 1 && feedTexts() === 'words');
  feedPoller.kick(); assert.strictEqual(await reply(), '/api/feed?v=b-2');
  assert.ok(built === 1 && lastFeed.items.length === 1);
  day = 'd2'; feedPoller.kick(); assert.strictEqual(await reply(), '/api/feed?v=b-2');
  assert.strictEqual(built, 2, 'a new day changes the times');

  // Incognito on: at once, and both ask for all of it.
  privacy = { S1: { on: true } }; privacyChanged();
  assert.ok(names() === 'Private session' && feedTexts() === 'empty', 'masked at once');
  assert.deepStrictEqual(asked.map(function (r) { return r.url; }), ['/api/live', '/api/feed']);
  await reply(); await reply();
  assert.ok(names() === 'Private session' && feedTexts() === 'empty');
  livePoller.kick(); feedPoller.kick(); assert.strictEqual(await reply(), '/api/live?v=b-2'); await reply();
  assert.ok(names() === 'Private session' && drawn[drawn.length - 1].sessions[0].valueUsd === '-' && feedTexts() === 'empty', 'masked after a short answer too');
  // Off again: the page has only the masked values, so they come from the server.
  privacy = {}; privacyChanged(); await reply(); await reply();
  assert.ok(names() === 'Plain' && feedTexts() === 'words');

  // A change while the page waits for a short answer: masked at once, still masked after it, and the whole answer follows.
  livePoller.kick(); feedPoller.kick();
  privacy = { S1: { on: true } }; privacyChanged();
  assert.strictEqual(await reply(), '/api/live?v=b-2'); assert.strictEqual(names(), 'Private session');
  assert.strictEqual(await reply(), '/api/feed?v=b-2'); assert.strictEqual(feedTexts(), 'empty');
  assert.strictEqual(await reply(), '/api/live'); assert.strictEqual(await reply(), '/api/feed');
  assert.ok(names() === 'Private session' && feedTexts() === 'empty' && !asked.length);
  // Settings that changed without a request of their own: a short answer still masks what the page holds.
  privacy = {}; privacyChanged(); await reply(); await reply();
  assert.strictEqual(names(), 'Plain');
  privacy = { S1: { on: true } };
  livePoller.kick(); feedPoller.kick(); assert.strictEqual(await reply(), '/api/live?v=b-2'); assert.strictEqual(await reply(), '/api/feed?v=b-2');
  assert.ok(names() === 'Private session' && feedTexts() === 'empty');
  console.log('ok');
})().catch(function (e) { console.log(e.stack); process.exit(1); });
"@, $Utf8)
    $out = @(node $script 2>&1)
    Assert-Equal "$($out[-1])" 'ok' "node: $($out -join ' ')"
}

Test-Case 'startup task: -Stop stops the process that runs the dashboard script, and only that one' {
    # A stand-in for Start-Dashboard.ps1 in a temp folder, so the real dashboard is never touched.
    $dir = New-TempDir
    $fake = Join-Path $dir 'Start-Dashboard.ps1'
    Set-Content -LiteralPath $fake -Value 'Start-Sleep 60'
    # As the scheduled task runs it: conhost --headless, then pwsh -File. Both have the script in their command line.
    $runner = Start-Headless '-NoProfile', '-File', "`"$fake`""
    # Only mentions the path: must survive.
    $other = Start-Headless '-NoProfile', '-Command', "`"Start-Sleep 60; '$fake'`""
    try {
        Start-Sleep -Milliseconds 800
        $script = Join-Path $RepoRoot 'tools\Register-StartupTask.ps1'
        $out = (pwsh -NoProfile -File $script -Stop -TaskName "ccdash-test-$([guid]::NewGuid().ToString('N'))" -DashboardScript $fake *>&1 | Out-String).Trim()
        Assert-True ($out -like '*Stopped the dashboard (2 process*') "conhost and pwsh: $out"
        Assert-True $runner.HasExited 'the process running the script is stopped'
        Assert-True (-not $other.HasExited) 'a process that only mentions the path keeps running'
        $out2 = (pwsh -NoProfile -File $script -Stop -TaskName 'ccdash-test-none' -DashboardScript $fake *>&1 | Out-String).Trim()
        Assert-True ($out2 -like '*not running*') "second stop: $out2"
    }
    finally {
        foreach ($p in $runner, $other) { Stop-Tree $p.Id }
    }
}

# Gives a group rights on a file or folder, as a folder on another drive has them.
function Add-Access([string]$Path, [string]$Sid, [string]$Rights, [switch]$Deny) {
    $item = Get-Item -LiteralPath $Path; $acl = Get-Acl -LiteralPath $Path
    $flags = if ($item.PSIsContainer) { 'ContainerInherit, ObjectInherit' } else { 'None' }
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($Sid), $Rights, $flags, 'None', $(if ($Deny) { 'Deny' } else { 'Allow' })))
    [IO.FileSystemAclExtensions]::SetAccessControl($item, $acl)
}
# A copy of the dashboard, so config.local.json, data and the instance lock of this folder are never used. With a free
# port of its own, never the default one: a copy must not share a port with a dashboard that is set up on this computer.
function New-AppCopy([hashtable]$Config = @{}) {
    $app = New-TempDir
    if (-not $Config.ContainsKey('port')) { $Config = $Config.Clone(); $Config['port'] = Get-FreePort }
    foreach ($x in 'Setup.ps1', 'Start-Dashboard.ps1', 'config.json', 'pricing.json', 'src', 'tools', 'www') { Copy-Item (Join-Path $RepoRoot $x) $app -Recurse }
    [IO.File]::WriteAllText((Join-Path $app 'config.local.json'), ($Config | ConvertTo-Json), $Utf8)
    $app
}
function Test-Elevated { [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
# The code of setup that asks "am I administrator?" gets the answer no in this copy. So a test of the way without those rights
# also runs with them, as on GitHub. Without them the copy stays as it is, and the real question is asked.
function Set-NotElevated([string]$App) {
    if (-not (Test-Elevated)) { return }
    $f = Join-Path $App 'Setup.ps1'; $text = [IO.File]::ReadAllText($f)
    $rx = '\[Security\.Principal\.WindowsPrincipal\]::new\(\[Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\)\.IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)'
    $new = [regex]::Replace($text, $rx, '$$false')
    # Never run a copy that could still find the rights.
    if ($new -ceq $text -or $new -match 'IsInRole|BuiltInRole') { Fail 'Setup.ps1 asks for administrator rights in a way that this stand-in does not know' }
    [IO.File]::WriteAllText($f, $new, $Utf8)
}
# A dashboard that the logon task of this copy started: it runs until the register script stops it. done.txt gets each call.
function Set-RunningStandIn([string]$App) {
    $done = Join-Path $App 'done.txt'; $runs = Join-Path $App 'runs.txt'; $script = Join-Path $App 'Start-Dashboard.ps1'
    [IO.File]::WriteAllText($runs, '')
    [IO.File]::WriteAllText((Join-Path $App 'tools\Register-StartupTask.ps1'), "[IO.File]::AppendAllText('$done', `"task `$args;`"); if (`$args -contains '-Stop') { Remove-Item -LiteralPath '$runs' } else { [IO.File]::WriteAllText('$runs', '') }", $Utf8)
    [IO.File]::AppendAllText((Join-Path $App 'tools\lib\Instance.ps1'), @"

function Test-InstanceRunning { Test-Path -LiteralPath '$runs' }
function Get-ScheduledTask([string]`$TaskName) { if (`$TaskName -eq 'ccdash-test-none') { @{ Actions = @(@{ Arguments = '-File "$script"' }) } } }
function Invoke-WebRequest { @{ Content = [IO.File]::ReadAllText('$(Join-Path $App 'www\index.html')') } }
function Get-CimInstance { [pscustomobject]@{ Name = 'pwsh.exe'; CommandLine = 'pwsh -File "$script"' } }
"@, $Utf8)
}
# The environment is for the child only: tests run side by side.
function Start-AppScript([string]$App, [string]$ClaudeDir, [string[]]$Arguments) {
    $psi = [Diagnostics.ProcessStartInfo]::new('pwsh'); $psi.WorkingDirectory = $App
    foreach ($x in @('-NoProfile', '-File') + $Arguments) { $psi.ArgumentList.Add($x) }
    $psi.Environment['CLAUDE_CONFIG_DIR'] = $ClaudeDir
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi); $p.StandardInput.Close()
    $p
}
function Invoke-Setup([string]$App, [string]$ClaudeDir, [string[]]$Arguments) {
    $p = Start-AppScript $App $ClaudeDir (@((Join-Path $App 'Setup.ps1'), '-TaskName', 'ccdash-test-none') + $Arguments)
    $err = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    # The error view wraps long messages at any space.
    @{ code = $p.ExitCode; text = ($out + $err.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' }
}

Test-Case 'setup: the status line is added with no copy of the settings left behind, once, and uninstall takes only it away' {
    $app = New-AppCopy; $dir = New-TempDir; $f = Join-Path $dir 'settings.json'
    $orig = '{"model":null,"zeta":1,"since":"2026-01-02T03:04:05Z","permissions":{"allow":["Bash(a && b)"]},"deep":{"a":{"b":{"c":[1.50,null]}}}}'
    [IO.File]::WriteAllText($f, $orig, $Utf8)
    Add-Access $f 'S-1-5-32-546' 'Write' -Deny
    $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-Equal $r.code 0 "exit: $($r.text)"
    Assert-Equal ((Get-ChildItem $dir).Name -join ',') 'settings.json' 'no backup or other file: it would hold the keys too'
    Assert-Equal @((Get-Acl -LiteralPath $f).Access | Where-Object AccessControlType -EQ 'Deny').Count 1 'the permissions of the file stay'
    Assert-True (Test-Path (Join-Path $app 'data')) 'data folder made: the status line needs it'
    $new = [IO.File]::ReadAllText($f)
    $cmd = ($new | ConvertFrom-Json).statusLine.command
    Assert-Equal $cmd "pwsh -NoProfile -File `"$((Join-Path $app 'tools\statusline.ps1').Replace('\', '/'))`"" 'command'
    $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-True ($r.text -like '*set already*') "second run: $($r.text)"
    Assert-Equal ([IO.File]::ReadAllText($f)) $new 'second run changes nothing'
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 "uninstall: $($r.text)"
    $left = [Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($f)).ToJsonString([Text.Json.JsonSerializerOptions]@{ Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping })
    Assert-Equal $left $orig 'all other settings are the same, in the same order'
    Assert-Equal ((Get-ChildItem $dir).Name -join ',') 'settings.json' 'still one file'
    # A backup from an older version is named, never deleted.
    [IO.File]::WriteAllText("$f.bak-20260102-030405-678", '{}', $Utf8); [IO.File]::WriteAllText("$f.bak-mine", '{}', $Utf8)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OPTION 1 backup(s) of settings.json*Remove-Item*') $r.text
    Assert-Equal @(Get-ChildItem $dir).Count 3 'nothing deleted'
}
Test-Case 'setup: another status line and a settings file with comments are left alone; one from a deleted folder is replaced' {
    $app = New-AppCopy; $dir = New-TempDir; $f = Join-Path $dir 'settings.json'
    foreach ($text in '{"statusLine":{"type":"command","command":"my-line"}}', "{ // note`n}") {
        [IO.File]::WriteAllText($f, $text, $Utf8)
        [void](Invoke-Setup $app $dir @('-StatusLine')); [void](Invoke-Setup $app $dir @('-Uninstall'))
        Assert-Equal ([IO.File]::ReadAllText($f)) $text 'unchanged'
    }
    Assert-Equal @(Get-ChildItem $dir).Count 1 'no other file'
    [IO.File]::WriteAllText($f, '{"statusLine":{"type":"command","command":"pwsh -NoProfile -File \"C:/no-such-folder/tools/statusline.ps1\""}}', $Utf8)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*status line points to a folder that is gone*') $r.text
    [void](Invoke-Setup $app $dir @('-StatusLine'))
    Assert-True ((Get-Content -Raw $f | ConvertFrom-Json).statusLine.command -notlike '*no-such-folder*') 'replaced'
    # A command of the user's own with the same file name is not ours, also when the path has a variable or the file is gone.
    foreach ($own in '$HOME/.claude/statusline.ps1', '%USERPROFILE%\\.claude\\statusline.ps1', 'C:/no-such-folder/statusline.ps1') {
        $text = '{"statusLine":{"type":"command","command":"pwsh -File \"' + $own + '\""}}'
        [IO.File]::WriteAllText($f, $text, $Utf8)
        $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*another status line*') "$own : $($r.text)"
        [void](Invoke-Setup $app $dir @('-StatusLine')); [void](Invoke-Setup $app $dir @('-Uninstall'))
        Assert-Equal ([IO.File]::ReadAllText($f)) $text "left alone: $own"
    }
    # A damaged config of the dashboard is named, and check and uninstall still work.
    [IO.File]::WriteAllText((Join-Path $app 'config.local.json'), '{ "port": 1', $Utf8)
    $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-True ($r.code -eq 1 -and $r.text -like '*config.local.json is not valid JSON*') $r.text
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-True ($r.code -eq 0 -and $r.text -like '*not valid JSON*Done.*') $r.text
}
Test-Case 'setup: no settings file yet, no choice without a console, claudeDir from the config, and -Check changes nothing' {
    $app = New-AppCopy; $dir = New-TempDir; $f = Join-Path $dir 'settings.json'
    $r = Invoke-Setup $app $dir @(); Assert-Equal $r.code 1 'nothing chosen'; Assert-True ($r.text -like '*Nothing chosen*') $r.text
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*status line is not set*') $r.text
    Assert-Equal @(Get-ChildItem $dir).Count 0 'still empty'
    $r = Invoke-Setup $app (Join-Path $dir 'none') @('-Check'); Assert-Equal $r.code 1 'no Claude folder: exit 1'
    # claudeDir in the config wins over the environment, as in Start-Dashboard.ps1.
    $app2 = New-AppCopy @{ claudeDir = $dir }
    $r = Invoke-Setup $app2 (Join-Path $dir 'none') @('-StatusLine'); Assert-Equal $r.code 0 $r.text
    Assert-True ((Get-Content -Raw $f | ConvertFrom-Json).statusLine.command -like '*statusline.ps1*') 'file made there'
}
Test-Case 'setup: the check needs Git only for the folders in gitDiffFolders' {
    $dir = New-TempDir; $old = $env:Path
    # No git (and no claude) on this path.
    try {
        $env:Path = "$PSHOME;$env:SystemRoot\System32"
        if (Get-Command git -ErrorAction SilentlyContinue) { Skip-Test 'git is in a system folder' }
        $r = Invoke-Setup (New-AppCopy) $dir @('-Check'); Assert-True ($r.text -like '*OPTION git is not on PATH: nothing needs it now*') $r.text
        $r = Invoke-Setup (New-AppCopy @{ gitDiffFolders = @('C:\work\alpha') }) $dir @('-Check'); Assert-True ($r.text -like '*OPTION git is not on PATH: the Git diff of the folders in gitDiffFolders needs it*') $r.text
    }
    finally { $env:Path = $old }
}
Test-Case 'setup: another program on the port is refused, and never taken for the dashboard' {
    $dir = New-TempDir; $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
    try {
        $app = New-AppCopy @{ port = $l.LocalEndpoint.Port }
        $r = Invoke-Setup $app $dir @('-Check'); Assert-Equal $r.code 1 'check fails'; Assert-True ($r.text -like '*Another program uses port*') $r.text
        $r = Invoke-Setup $app $dir @('-StartAtLogon', '-NoBrowser'); Assert-Equal $r.code 1 'refused'; Assert-True ($r.text -like '*Another program uses port*') $r.text
        Assert-True ($null -eq (Get-ScheduledTask 'ccdash-test-none' -ErrorAction SilentlyContinue)) 'no task made'
    }
    finally { $l.Stop() }
}
Test-Case 'start: a taken port, a config that is not valid JSON and a folder without transcripts are each named' {
    $dir = New-TempDir; $app = New-AppCopy; $f = Join-Path $app 'config.local.json'; $good = [IO.File]::ReadAllText($f)
    $start = {
        $p = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser')
        try { $err = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEndAsync(); if (-not $p.WaitForExit(60000)) { Fail 'it runs on' } }
        finally { Stop-Tree $p.Id }
        @{ code = $p.ExitCode; text = ($out.Result + $err.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' }
    }
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
    try {
        [IO.File]::WriteAllText($f, "{ `"port`": $($l.LocalEndpoint.Port) }", $Utf8)
        $r = & $start; Assert-Equal $r.code 1 'port taken'
        Assert-True ($r.text -like "*cannot listen on http://localhost:$($l.LocalEndpoint.Port)*-Port <number>*") $r.text
        Assert-True ($r.text -like '*That folder does not exist*claudeDir*') "no transcripts: $($r.text)"
        $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OPTION Claude Code folder*no sessions yet*CLAUDE_CONFIG_DIR*pwsh -File .\Setup.ps1 -Port *') $r.text
    }
    finally { $l.Stop() }
    [IO.File]::WriteAllText($f, ($good.TrimEnd() -replace '\}$'), $Utf8)
    $r = & $start; Assert-True ($r.code -eq 1 -and $r.text -like '*config.local.json is not valid JSON, so the dashboard does not start*') $r.text
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.code -eq 1 -and $r.text -like '*MISSING*config.local.json is not valid JSON*') $r.text
    [IO.File]::WriteAllText($f, $good, $Utf8); [IO.File]::WriteAllText((Join-Path $app 'config.json'), '{ "port": 1', $Utf8)
    $r = & $start; Assert-True ($r.code -eq 1 -and $r.text -like '*\config.json is not valid JSON, so the dashboard does not start*') $r.text
    Copy-Item (Join-Path $RepoRoot 'config.json') $app
    [IO.File]::WriteAllText($f, '{ "claudeDir": "C:\\no-such-folder-of-anyone" }', $Utf8)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.code -eq 1 -and $r.text -like '*MISSING Claude Code folder*"claudeDir" in the config*') $r.text
}
Test-Case 'setup: a dashboard started by hand with a relative path is seen, and it does not print its token' {
    $dir = New-TempDir; $app = New-AppCopy @{ port = (Get-FreePort) }
    # A data folder that someone made before, with its own rules for others, and one open file in it.
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1'); $data = Join-Path $app 'data'; [void][IO.Directory]::CreateDirectory($data)
    $acl = [Security.AccessControl.DirectorySecurity]::new(); $acl.SetAccessRuleProtection($true, $false)
    foreach ($s in [Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-11') { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($s), $(if ($s -eq 'S-1-5-11') { 'Read' } else { 'FullControl' }), 'ContainerInherit, ObjectInherit', 'None', 'Allow')) }
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($data), $acl)
    [IO.File]::WriteAllText((Join-Path $data 'state.json'), '{}'); Add-Access (Join-Path $data 'state.json') 'S-1-5-32-545' 'Read'
    Assert-True (-not (Test-PrivateFolder $data)) 'open before the start'
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OPTION Other accounts have access to the data folder*') $r.text
    $p = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser'); $out = $p.StandardOutput.ReadToEndAsync()
    try {
        for ($n = 0; $n -lt 20; $n++) { $r = Invoke-Setup $app $dir @('-Check'); if ($r.text -like '*OK The dashboard runs: http*') { break } }
        Assert-Equal $r.code 0 'nothing missing'; Assert-True ($r.text -like '*OK The dashboard runs: http*') $r.text
        Assert-True ((Test-PrivateFolder $data) -and $r.text -like '*OK The data folder is private*') "the start closed the data folder: $($r.text)"
        # The check asks the dashboard itself, also when a proxy is set (here one that does not answer).
        $keep = @{}; foreach ($k in 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY') { $keep[$k] = [Environment]::GetEnvironmentVariable($k) }
        try {
            $env:HTTP_PROXY = $env:HTTPS_PROXY = "http://127.0.0.1:$(Get-FreePort)"; $env:NO_PROXY = $null
            $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OK The dashboard runs: http*') "with a proxy: $($r.text)"
        }
        finally { foreach ($k in $keep.Keys) { Set-Item -LiteralPath "Env:$k" -Value $keep[$k] } }
        $r = Invoke-Setup $app $dir @('-StartAtLogon', '-NoBrowser'); Assert-Equal $r.code 1 'refused'; Assert-True ($r.text -like '*started by hand*') $r.text
        $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-True ($r.text -like '*started by hand still runs*') $r.text
    }
    finally { Stop-Tree $p.Id }
    $token = [IO.File]::ReadAllText((Join-Path $app 'data\token')).Trim()
    Assert-True ($out.Result -like '*Dashboard on http*' -and -not $out.Result.Contains($token)) 'started, no token in the output'
}
Test-Case 'setup: -Port is saved next to the other settings, and a bad or taken port changes nothing' {
    $dir = New-TempDir; $app = New-AppCopy @{ weeklyBudgetUsd = 12.5 }; $f = Join-Path $app 'config.local.json'
    $port = Get-FreePort
    $r = Invoke-Setup $app $dir @('-Port', "$port"); Assert-Equal $r.code 0 $r.text
    $c = Get-Content -Raw $f | ConvertFrom-Json; Assert-Equal $c.port $port 'saved'; Assert-Equal $c.weeklyBudgetUsd 12.5 'the rest stays'
    Assert-Equal @(Get-ChildItem $dir).Count 0 'Claude settings not touched'
    $before = [IO.File]::ReadAllText($f)
    Assert-Equal (Invoke-Setup $app $dir @('-Port', '80')).code 1 'out of range'
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start()
    try { $r = Invoke-Setup $app $dir @('-Port', "$($l.LocalEndpoint.Port)"); Assert-Equal $r.code 1 'taken'; Assert-True ($r.text -like '*Another program uses port*for example -Port*') $r.text }
    finally { $l.Stop() }
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'unchanged'
}
Test-Case 'setup: the questions ask for the port again until it is a free number, and save it' {
    $dir = New-TempDir; $app = New-AppCopy; $f = Join-Path $app 'config.local.json'; $log = Join-Path $dir 'log.txt'
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0); $l.Start(); $port = Get-FreePort
    # A hidden console of its own, because Setup.ps1 asks nothing when its input is redirected. The answers come from a stand-in Read-Host.
    $run = Join-Path $dir 'run.ps1'
    [IO.File]::WriteAllText($run, @"
`$env:CLAUDE_CONFIG_DIR = '$dir'
`$global:a = [Collections.Queue]@('abc', '80', '$($l.LocalEndpoint.Port)', '$port', 'n', 'n', 'n', 'n', 'n')
function global:claude { }
function global:Read-Host { param([string]`$Prompt) `$global:a.Dequeue() }
& '$(Join-Path $app 'Setup.ps1')' -NoBrowser -TaskName ccdash-test-none *> '$log'
"left `$(`$global:a.Count)" >> '$log'
"@, $Utf8)
    try {
        $psi = [Diagnostics.ProcessStartInfo]::new('pwsh', "-NoProfile -File `"$run`""); $psi.UseShellExecute = $true; $psi.WindowStyle = 'Hidden'
        $p = [Diagnostics.Process]::Start($psi)
        if (-not $p.WaitForExit(60000)) { $p.Kill($true); throw 'still waiting for an answer' }
    }
    finally { $l.Stop() }
    $text = [IO.File]::ReadAllText($log)
    Assert-Equal ([regex]::Matches($text, 'Type a number').Count) 2 $text
    Assert-True ($text -like "*Another program uses port*Saved port $port*left 0*") $text
    Assert-Equal (Get-Content -Raw $f | ConvertFrom-Json).port $port 'saved'
}
# Runs setup with its questions, in a hidden console. $Answers: a part of the question = the answer; any other question gets
# 'n'. Windows is never asked for administrator rights: the stand-in for Start-Process says no, as a user can. The scripts
# that register the tasks are stand-ins too: they write a line, and the dashboard then counts as running. No firewall rule
# is there, and none can be made. -Running: the logon task runs the dashboard already.
function Invoke-SetupQuestions([string]$App, [string]$ClaudeDir, [hashtable]$Answers, [switch]$NoClaude, [switch]$Running) {
    $work = New-TempDir; $log = Join-Path $work 'log.txt'; $run = Join-Path $work 'run.ps1'; $done = Join-Path $App 'done.txt'
    [IO.File]::WriteAllText((Join-Path $App 'tools\Register-StartupTask.ps1'), "[IO.File]::AppendAllText('$done', `"start `$args;`")", $Utf8)
    [IO.File]::WriteAllText((Join-Path $App 'tools\Register-PlanReadingTask.ps1'), "[IO.File]::AppendAllText('$done', `"plan;`")", $Utf8)
    [IO.File]::AppendAllText((Join-Path $App 'tools\lib\Instance.ps1'), "`nfunction Test-InstanceRunning { Test-Path -LiteralPath '$done' }`n")
    if ($Running) { Set-RunningStandIn $App }
    $list = ($Answers.Keys | ForEach-Object { "'$_' = '$($Answers[$_])'" }) -join '; '
    [IO.File]::WriteAllText($run, @"
`$env:CLAUDE_CONFIG_DIR = '$ClaudeDir'
`$global:answers = @{ $list }
function global:Read-Host { param([string]`$Prompt) Write-Host "asked: `$Prompt"; foreach (`$k in `$global:answers.Keys) { if (`$Prompt.Contains(`$k)) { return `$global:answers[`$k] } }; 'n' }
function global:Start-Process { Write-Host 'asked for rights'; throw 'The operation was canceled by the user.' }
function global:Invoke-WebRequest { @{ Content = [IO.File]::ReadAllText('$(Join-Path $App 'www\index.html')') } }
$(if ($NoClaude) { "`$env:Path = '$PSHOME;$env:SystemRoot\System32'" } else { 'function global:claude { }' })
function global:New-Object { if (`$args -contains 'HNetCfg.FwPolicy2') { [pscustomobject]@{ Rules = @() } } else { Microsoft.PowerShell.Utility\New-Object @args } }
function global:New-NetFirewallRule { Write-Host 'made a rule' }
function global:Remove-NetFirewallRule { Write-Host 'made a rule' }
& '$(Join-Path $App 'Setup.ps1')' -NoBrowser -TaskName ccdash-test-none *> '$log'
exit `$LASTEXITCODE
"@, $Utf8)
    $psi = [Diagnostics.ProcessStartInfo]::new('pwsh', "-NoProfile -File `"$run`""); $psi.UseShellExecute = $true; $psi.WindowStyle = 'Hidden'
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit(60000)) { $p.Kill($true); throw 'setup did not end' }
    @{ code = $p.ExitCode; text = [IO.File]::ReadAllText($log) -replace '\x1b\[[0-9;]*m' -replace '\s+', ' '; done = $(if (Test-Path -LiteralPath $done) { [IO.File]::ReadAllText($done) } else { '' }) }
}
Test-Case 'setup: when HTTPS is refused after the questions, the other answers still count' {
    # The HTTPS check refuses: other accounts can change the folder, and the user keeps it so.
    $dir = New-TempDir; $app = New-AppCopy; $port = Get-FreePort
    Add-Access $app 'S-1-5-11' 'Modify'
    $yes = @{ 'Port for' = "$port"; 'every logon' = 'y'; 'status line' = 'y'; 'every hour' = 'y'; 'over HTTPS' = 'y' }
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 1 "exit code: $($r.text)"
    Assert-True ($r.text -like '*-Https was not started*HTTPS was not set up*pwsh -File .\Setup.ps1 -Https*' -and $r.text -notlike '*asked for rights*') $r.text
    Assert-True ($r.done -like 'start *-Start*;plan;') "both tasks: $($r.done)"
    Assert-True ((Get-Content -Raw (Join-Path $dir 'settings.json') | ConvertFrom-Json).statusLine.command -like '*statusline.ps1*') 'status line'
    $c = Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json
    Assert-Equal $c.port $port 'the port is saved'; Assert-True ($c.PSObject.Properties.Name -notcontains 'https') 'no HTTPS'
    # The switch still stops at once, on the folder too: without the file, no dashboard counts as running.
    $done = Join-Path $app 'done.txt'; Remove-Item -LiteralPath $done
    # The other step is one that needs no claude command, with a Claude folder that has no settings yet.
    $clean = New-TempDir
    $r = Invoke-Setup $app $clean @('-Https', '-StatusLine'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*-Https was not started*Other accounts on this computer can change the files*' -and $r.text -notlike '*went on*') $r.text
    Assert-True (-not (Test-Path -LiteralPath $done) -and -not (Test-Path -LiteralPath (Join-Path $clean 'settings.json'))) 'no other step was done'
    # The logon task is there, and the dashboard was started by hand: only HTTPS needs a restart, so only HTTPS is left out.
    $port = Get-FreePort; $dir = New-TempDir; $app = New-AppCopy @{ port = $port }; $done = Join-Path $app 'done.txt'
    [IO.File]::WriteAllText($done, '')
    $action = "-File `"$(Join-Path $app 'Start-Dashboard.ps1')`""
    [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Instance.ps1'), "`nfunction Get-ScheduledTask([string]`$TaskName) { if (`$TaskName -eq 'ccdash-test-none') { @{ Actions = @(@{ Arguments = '$action' }) } } }`n")
    $yes['Port for'] = "$port"
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 1 "exit code: $($r.text)"
    Assert-True ($r.text -like '*starts at every logon already*started by hand*HTTPS was not set up*went on with your other answers*' -and $r.text -notlike '*asked for rights*') $r.text
    Assert-Equal $r.done 'plan;' 'the plan reading task, and no second start'
    Assert-True ((Get-Content -Raw (Join-Path $dir 'settings.json') | ConvertFrom-Json).statusLine.command -like '*statusline.ps1*') 'status line'
    Assert-True ((Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json).PSObject.Properties.Name -notcontains 'https') 'no HTTPS'
    # With a switch, it stops at once.
    foreach ($switch in '-Https', '-StartAtLogon') {
        $r = Invoke-Setup $app $clean @($switch, '-StatusLine'); Assert-Equal $r.code 1 "$switch $($r.text)"
        Assert-True ($r.text -like '*started by hand*' -and $r.text -notlike '*went on*') "$switch $($r.text)"
        Assert-True ([IO.File]::ReadAllText($done) -eq 'plan;' -and -not (Test-Path -LiteralPath (Join-Path $clean 'settings.json'))) "$switch does no other step"
    }
}
Test-Case 'setup: a declined administrator prompt after the questions leaves only HTTPS out, and keeps the port of a dashboard with HTTPS' {
    $yes = @{ 'every logon' = 'y'; 'status line' = 'y'; 'every hour' = 'y'; 'over HTTPS' = 'y'; 'Windows Firewall rule' = 'y' }
    $dir = New-TempDir; $app = New-AppCopy; Set-NotElevated $app; $port = Get-FreePort; $yes['Port for'] = "$port"
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 1 "exit code: $($r.text)"
    Assert-True ($r.text -like '*asked for rights*stays on plain HTTP*To do it later, run: pwsh -File .\Setup.ps1 -Https*') $r.text
    Assert-True ($r.text -like "*The firewall rule was not made*-LocalPort $port *" -and $r.text -notlike '*made a rule*') "the firewall rule: $($r.text)"
    Assert-True ($r.done -like 'start *-Start*;plan;' -and (Test-Path (Join-Path $dir 'settings.json'))) "the rest: $($r.done)"
    # HTTPS is on: the new port has no certificate, so the old port stays in the config.
    $old = Get-FreePort; $dir = New-TempDir; $app = New-AppCopy @{ port = $old; https = $true; httpsThumbprint = ('AB' * 20) }; $f = Join-Path $app 'config.local.json'; Set-NotElevated $app
    $before = [IO.File]::ReadAllText($f); $new = Get-FreePort; $yes['Port for'] = "$new"
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 1 "exit code: $($r.text)"
    Assert-True ($r.text -like "*asked for rights*so the port was not changed*The dashboard runs: https://localhost:$old/*To do it later, run: pwsh -File .\Setup.ps1 -Https -Port $new*") $r.text
    # The firewall rule is asked for last, so it is for the port that the dashboard has in the end.
    Assert-True ($r.text -like "*The firewall rule was not made*-LocalPort $old *" -and $r.text -notlike "*-LocalPort $new *") "the firewall rule: $($r.text)"
    Assert-True ($r.done -like 'start *-Start*;plan;' -and (Test-Path (Join-Path $dir 'settings.json'))) "the rest: $($r.done)"
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
}
Test-Case 'setup: a part that cannot be done is not asked about, and the other answers still count' {
    $yes = @{ 'Port for' = ''; 'every logon' = 'y'; 'status line' = 'y'; 'every hour' = 'y' }
    # Three parts that cannot be done: no claude command, a dashboard that was started by hand, and settings.json with a comment.
    $dir = New-TempDir; $app = New-AppCopy; $settings = Join-Path $dir 'settings.json'; $done = Join-Path $app 'done.txt'
    [IO.File]::WriteAllText($settings, "{ // mine`n}", $Utf8); [IO.File]::WriteAllText($done, '')
    $port = Get-FreePort; $yes['Port for'] = "$port"
    $r = Invoke-SetupQuestions $app $dir $yes -NoClaude
    Assert-Equal $r.code 0 "what was not asked is not a failure: $($r.text)"
    Assert-True ($r.text -like '*Not asked: the start at logon.*started by hand*Not asked: the status line.*not plain JSON*Not asked: the hourly plan reading.*claude command*') $r.text
    Assert-True ($r.text -notlike '*asked: Start the*' -and $r.text -notlike '*asked: Record your*' -and $r.text -notlike '*asked: Read your*') "no such questions: $($r.text)"
    Assert-Equal (Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json).port $port 'the port is saved'
    Assert-Equal $r.done '' 'no task'; Assert-Equal ([IO.File]::ReadAllText($settings)) "{ // mine`n}" 'settings.json is unchanged'
    # The settings of the dashboard have a comment: no port and no HTTPS can be saved, and the rest is done.
    $dir = New-TempDir; $app = New-AppCopy; $f = Join-Path $app 'config.local.json'; $text = "{ // mine`n `"port`": $(Get-FreePort) }"
    [IO.File]::WriteAllText($f, $text, $Utf8)
    $yes['over HTTPS'] = 'y'
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 0 $r.text
    Assert-True ($r.text -like '*Not asked: the port and HTTPS.*config.local.json is not plain JSON*' -and $r.text -notlike '*asked: Port for*' -and $r.text -notlike '*asked: Serve the*') $r.text
    Assert-True ($r.done -like 'start *-Start*;plan;' -and (Test-Path -LiteralPath (Join-Path $dir 'settings.json'))) "the rest: $($r.done)"
    Assert-Equal ([IO.File]::ReadAllText($f)) $text 'config.local.json is unchanged'
    # The task is there, the dashboard was started by hand, and the port changes: the port is saved, and only the restart is left to the user.
    $dir = New-TempDir; $app = New-AppCopy; [IO.File]::WriteAllText((Join-Path $app 'done.txt'), ''); $yes.Remove('over HTTPS')
    $action = "-File `"$(Join-Path $app 'Start-Dashboard.ps1')`""; $yes['Port for'] = "$port"
    [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Instance.ps1'), "`nfunction Get-ScheduledTask([string]`$TaskName) { if (`$TaskName -eq 'ccdash-test-none') { @{ Actions = @(@{ Arguments = '$action' }) } } }`n")
    $r = Invoke-SetupQuestions $app $dir $yes
    Assert-Equal $r.code 1 $r.text; Assert-Equal $r.done 'plan;' $r.text
    Assert-True ($r.text -like '*started by hand*Saved port*still runs on the old port*Not done: the start of the dashboard*') $r.text
    Assert-Equal (Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json).port $port 'the port is saved'
}
Test-Case 'setup: with switches, a start or a browser that fails does not stop the other steps, and the exit code is 1' {
    # The scripts that register the tasks are stand-ins. The browser does not exist, so nothing opens.
    $new = { param([string]$Start, [hashtable]$Config)
        $app = New-AppCopy $Config; $done = Join-Path $app 'done.txt'
        [IO.File]::WriteAllText((Join-Path $app 'tools\Register-StartupTask.ps1'), "[IO.File]::AppendAllText('$done', 'start;')`n$Start", $Utf8)
        [IO.File]::WriteAllText((Join-Path $app 'tools\Register-PlanReadingTask.ps1'), "[IO.File]::AppendAllText('$done', 'plan;')", $Utf8)
        [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Instance.ps1'), "`nfunction Test-InstanceRunning { Test-Path -LiteralPath '$done' }`nfunction claude { }`nfunction Invoke-WebRequest { @{ Content = [IO.File]::ReadAllText('$(Join-Path $app 'www\index.html')') } }`n")
        $app }
    $all = '-StartAtLogon', '-StatusLine', '-PlanReading'
    foreach ($bad in 'exit 1', "throw 'made-up reason'") {
        $app = & $new $bad @{}; $dir = New-TempDir
        $r = Invoke-Setup $app $dir $all
        Assert-Equal $r.code 1 "$bad : $($r.text)"
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $app 'done.txt'))) 'start;plan;' "$bad : the plan reading task is made"
        Assert-True (Test-Path -LiteralPath (Join-Path $dir 'settings.json')) "$bad : the status line"
        Assert-True ($r.text -like '*Not done: the start of the dashboard.*' -and $r.text -notlike '*does not answer*') $r.text
    }
    Assert-True ($r.text -like '*made-up reason*') "the reason shows: $($r.text)"
    $app = & $new '' @{ browser = 'no-such-browser' }
    $r = Invoke-Setup $app (New-TempDir) $all
    Assert-Equal $r.code 1 $r.text
    Assert-Equal ([IO.File]::ReadAllText((Join-Path $app 'done.txt'))) 'start;plan;' 'the plan reading task is made'
    Assert-True ($r.text -like "*The dashboard runs: http*no-such-browser*not found*Not done: opening the browser.*") $r.text
}
Test-Case 'setup: a port that is not a usable number is named with its file and value, and -Port repairs it' {
    foreach ($bad in 'auto', 70000, 0, 8787.5) {
        $app = New-AppCopy @{ port = $bad }; $dir = New-TempDir; $want = "*`"port`" in *config.local.json must be a whole number from 1 to 65535, not '$bad'*"
        $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.code -eq 1 -and $r.text -like "*MISSING $($want.Substring(1))") "check: $($r.text)"
        $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-True ($r.code -eq 1 -and $r.text -like $want) "setup: $($r.text)"
        Assert-Equal @(Get-ChildItem $dir).Count 0 'nothing was changed'
    }
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-True ($r.code -eq 0 -and $r.text -like $want -and $r.text -like '*Done.*') "uninstall goes on: $($r.text)"
    # The other scripts say the same.
    $flat = { param($Out) ($Out | Out-String) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' }
    $out = & $flat (pwsh -NoProfile -File (Join-Path $app 'tools\Register-StartupTask.ps1') -Restart -TaskName ccdash-test-none *>&1)
    Assert-True ($LASTEXITCODE -eq 1 -and $out -like $want) "restart: $out"
    $data = Join-Path $app 'data'; [void][IO.Directory]::CreateDirectory($data); [IO.File]::WriteAllText((Join-Path $data 'token'), 'made-up')
    $out = & $flat (pwsh -NoProfile -File (Join-Path $app 'tools\Open-Dashboard.ps1') -Browser default *>&1)
    Assert-True ($LASTEXITCODE -eq 1 -and $out -like $want) "open: $out"
    $out = & $flat (pwsh -NoProfile -File (Join-Path $app 'Start-Dashboard.ps1') -NoBrowser *>&1)
    Assert-True ($LASTEXITCODE -eq 1 -and $out -like $want) "start: $out"
    $port = Get-FreePort
    $r = Invoke-Setup $app $dir @('-Port', "$port"); Assert-Equal $r.code 0 $r.text
    Assert-Equal (Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json).port $port 'repaired'
    # Not set, or a number in quotes: as the dashboard itself takes it.
    . (Join-Path $RepoRoot 'tools\lib\Config.ps1')
    foreach ($x in @($null, 8787), @('', 8787), @('8790', 8790), @(1, 1), @(65535, 65535)) { Assert-Equal (Get-ConfigPort @{ port = $x[0] } $app) $x[1] "port '$($x[0])'" }
}
Test-Case 'setup: a ~ in claudeDir is the home folder, for setup and for the dashboard' {
    . (Join-Path $RepoRoot 'tools\lib\Config.ps1')
    $name = "no-such-folder-$([guid]::NewGuid().ToString('N'))"; $root = 'C:\made-up\dash'
    foreach ($x in "~/$name", "~\$name") { Assert-Equal (Resolve-ClaudeDir $x $root) (Join-Path $HOME $name) $x }
    Assert-Equal (Resolve-ClaudeDir '~' $root) ([IO.Path]::GetFullPath($HOME)) 'the home folder itself'
    Assert-Equal (Resolve-ClaudeDir '~other\x' $root) "$root\~other\x" 'only a ~ on its own'
    Assert-Equal (Resolve-ClaudeDir 'C:/work/claude' $root) 'C:\work\claude' 'a full path stays'
    $r = Invoke-Setup (New-AppCopy @{ claudeDir = "~/$name" }) (New-TempDir) @('-Check')
    Assert-True $r.text.Contains("MISSING Claude Code folder: $(Join-Path $HOME $name).") $r.text
    # The dashboard side: the test 'open: ... another port' starts one with such a folder.
}
# One statement of a script, found by a text that only it has. It runs here without the rest of the script.
function Get-ScriptPart([string]$File, [string]$Type, [string]$Text) {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $File), [ref]$null, [ref]$null)
    $found = @($ast.FindAll({ param($n) $n.GetType().Name -eq $Type -and $n.Parent.Parent -is [Management.Automation.Language.ScriptBlockAst] -and $n.Extent.Text.Contains($Text) }, $false))
    Assert-Equal $found.Count 1 "$File has one $Type with $Text"
    [scriptblock]::Create($found[0].Extent.Text)
}
Test-Case 'config: setup leaves out the keys that start with _, as the other scripts do' {
    $root = New-TempDir; $Check = $false; $Uninstall = $false
    [IO.File]::WriteAllText((Join-Path $root 'config.json'), '{ "_comment": "a", "port": 1111, "browser": "edge" }', $Utf8)
    [IO.File]::WriteAllText((Join-Path $root 'config.local.json'), '{ "_note": "b", "port": 2222 }', $Utf8)
    $cfg = @{}
    . (Get-ScriptPart 'Setup.ps1' 'ForEachStatementAst' "'config.json', 'config.local.json'")
    Assert-SetEqual $cfg.Keys @('port', 'browser') "keys (root $root, $Check, $Uninstall)"; Assert-Equal $cfg.port 2222 'the local value wins'
}
Test-Case 'config: a weekly reset time with no offset is UTC' {
    $part = Get-ScriptPart 'Start-Dashboard.ps1' 'IfStatementAst' 'weeklyResetAnchorUtc -is'
    foreach ($x in @('2026-01-04T06:00:00', '2026-01-04T06:00:00Z'), @('2026-01-04T06:00:00Z', '2026-01-04T06:00:00Z'), @('2026-01-04T06:00:00+02:00', '2026-01-04T04:00:00Z'), @('', '')) {
        $cfg = "{ `"weeklyResetAnchorUtc`": `"$($x[0])`" }" | ConvertFrom-Json -AsHashtable
        . $part
        Assert-Equal $cfg.weeklyResetAnchorUtc $x[1] "'$($x[0])'"
    }
}
Test-Case 'start: -Rebuild deletes the store also in a folder with square brackets' {
    $part = Get-ScriptPart 'Start-Dashboard.ps1' 'IfStatementAst' "'steps.tsv', 'events.tsv'"
    $cfg = @{ dataDir = Join-Path (New-TempDir) 'dash [1]' }; [void][IO.Directory]::CreateDirectory($cfg.dataDir)
    foreach ($n in 'steps.tsv', 'state.json', 'ratelimits.json') { [IO.File]::WriteAllText((Join-Path $cfg.dataDir $n), 'x') }
    $Rebuild = $false; . $part
    Assert-Equal @([IO.Directory]::GetFiles($cfg.dataDir)).Count 3 "nothing without the switch ($Rebuild)"
    $Rebuild = $true; . $part
    Assert-SetEqual ([IO.Directory]::GetFiles($cfg.dataDir) | ForEach-Object { [IO.Path]::GetFileName($_) }) @('ratelimits.json') "only the store is gone ($Rebuild)"
}
Test-Case 'setup: -ProtectFolder removes the access of other accounts, also from single files, and keeps the rest' {
    $dir = New-TempDir; $app = New-AppCopy; $line = Join-Path $app 'tools\statusline.ps1'
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1')
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OK No other account can change the scripts*') "private: $($r.text)"
    # One file with rules of its own: the folder looks fine.
    Add-Access $line 'S-1-5-32-545' 'Modify'
    Assert-Equal (@(Get-OpenPath $app) -join ';') $line 'the file is found'
    Add-Access $app 'S-1-5-11' 'Modify'; Add-Access $app 'S-1-5-32-546' 'Write' -Deny
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OPTION Other accounts on this computer can change*-ProtectFolder*') "open: $($r.text)"
    $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-Equal $r.code 0 $r.text; Assert-True ($r.text -like '*WARNING: Other accounts*') "only a warning: $($r.text)"
    Assert-True (@(Get-OpenPath $app).Count -gt 1) 'nothing changed without the switch'
    $r = Invoke-Setup $app $dir @('-ProtectFolder'); Assert-Equal $r.code 0 $r.text; Assert-True ($r.text -notlike '*WARNING: Other accounts on*') $r.text
    Assert-Equal @(Get-OpenPath $app).Count 0 'closed'
    $rules = (Get-Acl -LiteralPath $app).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    Assert-Equal @($rules | Where-Object AccessControlType -EQ 'Deny').Count 1 'the deny rule stays'
    [IO.File]::AppendAllText($line, "# still mine`n"); [IO.File]::WriteAllText((Join-Path $app 'new.txt'), 'x')
    Assert-Equal @(Get-OpenPath $app).Count 0 'a new file is closed too'
    $r = Invoke-Setup $app $dir @('-ProtectFolder'); Assert-True ($r.code -eq 0 -and $r.text -like '*can change the scripts already*') "again: $($r.text)"
}
Test-Case 'setup: files in .plan-reading are checked, and a file that only a group could use stays usable' {
    $app = New-AppCopy; . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1')
    $deep = Join-Path $app '.plan-reading\.claude'; [void][IO.Directory]::CreateDirectory($deep)
    $planted = Join-Path $deep 'settings.json'; [IO.File]::WriteAllText($planted, '{}'); Add-Access $planted 'S-1-5-32-545' 'Modify'
    Assert-Equal (@(Get-OpenPath $app) -join ';') $planted 'found'
    # No rules from the folder, and access only through a group that others are in too.
    $f = Join-Path $app 'src\Load-Core.ps1'; $sid = [Security.Principal.SecurityIdentifier]
    $acl = [Security.AccessControl.FileSecurity]::new(); $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid::new('S-1-5-11'), 'FullControl', 'Allow'))
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($f), $acl)
    Protect-Folder $app
    Assert-Equal @(Get-OpenPath $app).Count 0 'closed'
    [IO.File]::AppendAllText($f, "# still mine`n"); Assert-True ([IO.File]::ReadAllText($f) -like '*still mine*') 'usable'
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Assert-True ($me -in (Get-Acl -LiteralPath $f).GetAccessRules($true, $true, $sid).IdentityReference.Value) 'a rule for this user'
}
Test-Case 'setup: links are followed for the check, and what they lead to is never changed' {
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1')
    $app = New-AppCopy; $out = New-TempDir; $of = Join-Path $out 'o.txt'; [IO.File]::WriteAllText($of, 'x')
    $before = (Get-Acl -LiteralPath $out).Sddl; $beforeFile = (Get-Acl -LiteralPath $of).Sddl
    [void](New-Item -ItemType Junction -Path (Join-Path $app 'src\link') -Target $out)
    Add-Access $app 'S-1-5-11' 'Modify'; Protect-Folder $app
    Assert-Equal (Get-Acl -LiteralPath $out).Sddl $before 'target folder'; Assert-Equal (Get-Acl -LiteralPath $of).Sddl $beforeFile 'file in it'
    Add-Access $out 'S-1-5-11' 'Modify'; $before = (Get-Acl -LiteralPath $out).Sddl
    Assert-Equal (@(Get-OpenPath $app) -join ';') $out 'an open target is found'
    $msg = ''; try { Protect-Folder $app } catch { $msg = $_.Exception.Message }
    Assert-True ($msg -like '*behind a link*') "message: $msg"; Assert-Equal (Get-Acl -LiteralPath $out).Sddl $before 'still not changed'
    # The dashboard folder itself behind a junction.
    $top = New-TempDir; $app2 = Join-Path $top 'app'; Move-Item (New-AppCopy) $app2; $via = Join-Path (New-TempDir) 'dash'
    [void](New-Item -ItemType Junction -Path $via -Target $app2); Add-Access $top 'S-1-5-11' 'Modify'
    Assert-Equal (Get-OpenParent $via) $top 'parent of the target'
    Assert-True (@(Get-OpenPath $via).Count -gt 0) 'open through the link'
    Protect-Folder $via; Assert-Equal @(Get-OpenPath $app2).Count 0 'target closed'
}
Test-Case 'setup: permissions that cannot be read or changed give a clear message' {
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1')
    Assert-Equal (Get-OtherWriter (Join-Path (New-TempDir) 'gone') 2) '?' 'not readable'
    $dir = New-TempDir; $app = New-AppCopy; Add-Access $app 'S-1-5-11' 'Modify'
    # OWNER RIGHTS without the right to change permissions: as in a folder that an administrator made.
    $acl = [Security.AccessControl.DirectorySecurity]::new(); $acl.SetAccessRuleProtection($true, $false)
    foreach ($s in 'S-1-3-4', 'S-1-5-11') { $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($s), 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow')) }
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($app), $acl)
    $r = Invoke-Setup $app $dir @('-ProtectFolder'); Assert-Equal $r.code 1 $r.text; Assert-True ($r.text -like '*elevated PowerShell*icacls*') $r.text
}
Test-Case 'setup: a parent folder that others can rename is named' {
    $dir = New-TempDir; $top = New-TempDir; $app = Join-Path $top 'app'; Move-Item (New-AppCopy) $app
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1')
    Assert-True ($null -eq (Get-OpenParent $app)) "private parents: $(Get-OpenParent $app)"
    Add-Access $top 'S-1-5-11' 'Modify'
    Assert-Equal (Get-OpenParent $app) $top 'parent'
    $r = Invoke-Setup $app $dir @('-ProtectFolder'); Assert-Equal $r.code 0 $r.text; Assert-True ($r.text -like '*can rename the folder*') $r.text
    Assert-Equal @(Get-OpenPath $app).Count 0 'the folder itself is closed'
}
Test-Case 'setup: the questions offer to protect an open folder, and Enter means yes' {
    $dir = New-TempDir; $app = New-AppCopy; $log = Join-Path $dir 'log.txt'; $run = Join-Path $dir 'run.ps1'
    . (Join-Path $RepoRoot 'tools\lib\Folder-Access.ps1'); Add-Access $app 'S-1-5-11' 'Modify'
    [IO.File]::WriteAllText($run, @"
`$env:CLAUDE_CONFIG_DIR = '$dir'
`$global:a = [Collections.Queue]@('', '$(Get-FreePort)', 'n', 'n', 'n', 'n', 'n')
function global:claude { }
function global:Read-Host { param([string]`$Prompt) `$global:a.Dequeue() }
& '$(Join-Path $app 'Setup.ps1')' -NoBrowser -TaskName ccdash-test-none *> '$log'
"left `$(`$global:a.Count)" >> '$log'
"@, $Utf8)
    $psi = [Diagnostics.ProcessStartInfo]::new('pwsh', "-NoProfile -File `"$run`""); $psi.UseShellExecute = $true; $psi.WindowStyle = 'Hidden'
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit(60000)) { $p.Kill($true); throw 'still waiting for an answer' }
    $text = [IO.File]::ReadAllText($log)
    Assert-True ($text -like '*Only you, SYSTEM*left 0*') $text
    Assert-Equal @(Get-OpenPath $app).Count 0 'closed'
}
Test-Case 'setup: task names are per user, an older task keeps its name, and a changed task is noticed' {
    . (Join-Path $RepoRoot 'tools\lib\Instance.ps1')
    $script = 'C:\made-up\dash\Start-Dashboard.ps1'; $me = [Environment]::UserName
    # A stand-in for the task list, so the tasks of this computer do not count.
    $script:fakeTask = $null; $script:owner = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    function Get-ScheduledTask { $script:fakeTask }
    Assert-Equal (Get-DashboardTaskName $script) "Coding Buddy Dashboard ($me)" 'new name'
    Assert-Equal (Get-DashboardTaskName $script ' - plan reading') "Coding Buddy Dashboard ($me) - plan reading" 'plan reading'
    $script:fakeTask = [pscustomobject]@{ Actions = @([pscustomobject]@{ Arguments = '--headless "x" -File "C:\MADE-UP\dash\Start-Dashboard.ps1" -NoBrowser' }); Principal = [pscustomobject]@{ UserId = $script:owner } }
    Assert-Equal (Get-DashboardTaskName $script) 'Coding Buddy Dashboard' 'the task of an older version'
    Assert-Equal (Get-DashboardTaskName 'C:\other\Start-Dashboard.ps1') 'Coding Buddy Dashboard' 'also from another folder: setup then names that folder, and adds no second task'
    Assert-Equal (Get-DashboardTaskName 'C:\made-up\dash\tools\Update-PlanReading.ps1') "Coding Buddy Dashboard ($me)" 'a task for another script does not count'
    $script:fakeTask.Principal.UserId = 'S-1-5-18'
    Assert-Equal (Get-DashboardTaskName $script) "Coding Buddy Dashboard ($me)" 'a task of another account does not count'
    $pwsh = (Get-Process -Id $PID).Path; $sid = [Security.Principal.WindowsIdentity]::GetCurrent()
    $new = { param([hashtable]$Change)
        $t = @{ exe = (Join-Path $env:SystemRoot 'System32\conhost.exe'); arg = "--headless `"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`" -NoBrowser"; user = $sid.Name; level = 'Limited' }
        foreach ($k in $Change.Keys) { $t[$k] = $Change[$k] }
        [pscustomobject]@{ Actions = @([pscustomobject]@{ Execute = $t.exe; Arguments = $t.arg }); Principal = [pscustomobject]@{ UserId = $t.user; RunLevel = $t.level } } }
    Assert-True ($null -eq (Get-TaskProblem (& $new @{}) $script)) "sound: $(Get-TaskProblem (& $new @{}) $script)"
    Assert-True ($null -eq (Get-TaskProblem (& $new @{ user = $sid.User.Value }) $script)) 'the user as a SID'
    foreach ($bad in @{ exe = 'C:\made-up\conhost.exe' }, @{ arg = "--headless `"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`" -NoBrowser; calc" }, @{ arg = "--headless `"C:\made-up\pwsh.exe`" -NoProfile -WindowStyle Hidden -File `"$script`"" }, @{ user = 'S-1-5-18' }, @{ level = 'Highest' }) {
        Assert-True ([bool](Get-TaskProblem (& $new $bad) $script)) "noticed: $($bad.Keys)"
    }
    $r = Invoke-Setup (New-AppCopy @{ port = (Get-FreePort) }) (New-TempDir) @('-Check')
    Assert-True ($r.text -match 'firewall rule') "the check names the firewall rule: $($r.text)"
}
# Makes a copy of the dashboard use stand-ins for the scheduled tasks and the processes of this computer. Every task name
# has a task that runs $Script (none when empty). One process runs the dashboard of the copy. Returns the log of what was done.
function Set-TaskStandIn([string]$App, [string]$Script) {
    $lib = Join-Path $App 'tools\lib\Instance.ps1'; $log = Join-Path $App 'tasks.txt'; $mark = '# --- stand-in ---'
    $text = ([IO.File]::ReadAllText($lib) -split [regex]::Escape($mark))[0] + "$mark`n"
    $text += "function Get-ScheduledTask { if ('$Script') { [pscustomobject]@{ Actions = @([pscustomobject]@{ Arguments = '--headless `"pwsh.exe`" -NoProfile -WindowStyle Hidden -File `"$Script`"' }) } } }`n"
    foreach ($verb in 'Stop', 'Start', 'Unregister', 'Register') { $text += "function $verb-ScheduledTask { [IO.File]::AppendAllText('$log', '$verb;') }`n" }
    # Every command of the module that the scripts use: one that is missing here loads the module, and its commands then
    # take the place of these. The task would be made on this computer.
    foreach ($kind in 'Action', 'SettingsSet', 'Principal') { $text += "function New-ScheduledTask$kind { [pscustomobject]@{ } }`n" }
    $text += "function New-ScheduledTaskTrigger { [pscustomobject]@{ Delay = '' } }`n"
    $text += "function Get-CimInstance { [pscustomobject]@{ ProcessId = 0; Name = 'pwsh.exe'; CommandLine = 'pwsh -File `"$(Join-Path $App 'Start-Dashboard.ps1')`"' } }`n"
    $text += "function Stop-Process { [IO.File]::AppendAllText('$log', 'kill;') }`nfunction Wait-Process { }`n"
    [IO.File]::WriteAllText($lib, $text, $Utf8); [IO.File]::WriteAllText($log, '')
    $log
}
function Invoke-TaskScript([string]$App, [string]$Name, [string[]]$Arguments) {
    $out = (pwsh -NoProfile -File (Join-Path $App "tools\$Name.ps1") -TaskName ccdash-test-none @Arguments *>&1 | Out-String) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' '
    @{ code = $LASTEXITCODE; text = $out }
}
Test-Case 'setup: -Restart without a logon task does not stop a dashboard that was started by hand' {
    $app = New-AppCopy; $log = Set-TaskStandIn $app ''
    $r = Invoke-TaskScript $app 'Register-StartupTask' @('-Restart')
    Assert-True ($r.code -eq 1 -and $r.text -like '*No task named*Nothing was stopped*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($log)) '' 'nothing was stopped'
    $log = Set-TaskStandIn $app (Join-Path $app 'Start-Dashboard.ps1')
    $r = Invoke-TaskScript $app 'Register-StartupTask' @('-Restart'); Assert-Equal $r.code 0 $r.text
    Assert-Equal ([IO.File]::ReadAllText($log)) 'Stop;kill;Start;' 'with the task: stop, then start'
}
Test-Case 'setup: the register scripts leave the task of a dashboard in another folder alone' {
    $app = New-AppCopy; $other = New-TempDir; [void][IO.Directory]::CreateDirectory((Join-Path $other 'tools'))
    foreach ($x in @('Register-StartupTask', 'Start-Dashboard.ps1', @('-Unregister', '-Start', '-Restart', '')), @('Register-PlanReadingTask', 'tools\Update-PlanReading.ps1', @('-Unregister', '-Start', ''))) {
        $theirs = Join-Path $other $x[1]; [IO.File]::WriteAllText($theirs, '')
        $log = Set-TaskStandIn $app $theirs
        foreach ($switch in $x[2]) {
            $r = Invoke-TaskScript $app $x[0] @($switch | Where-Object { $_ })
            Assert-True ($r.code -eq 1 -and $r.text -like '*belongs to a dashboard in another folder*Nothing was changed*-TaskName*' -and $r.text.Contains($theirs)) "$($x[0]) $switch : $($r.text)"
            Assert-Equal ([IO.File]::ReadAllText($log)) '' "$($x[0]) $switch does nothing"
        }
        # The task of this folder, and one whose folder is gone, are replaced and removed as before.
        foreach ($mine in (Join-Path $app $x[1]), "C:\no-such-folder\$($x[1])") {
            $log = Set-TaskStandIn $app $mine
            $r = Invoke-TaskScript $app $x[0] @('-Unregister'); Assert-Equal $r.code 0 $r.text
            Assert-True ([IO.File]::ReadAllText($log) -like 'Stop;*Unregister;') "$mine : $([IO.File]::ReadAllText($log))"
            $log = Set-TaskStandIn $app $mine
            $r = Invoke-TaskScript $app $x[0] @(); Assert-Equal $r.code 0 $r.text
            Assert-True ([IO.File]::ReadAllText($log) -like '*Unregister;Register;') "$mine : $([IO.File]::ReadAllText($log))"
        }
    }
    # The task runs a folder that is gone: a restart would stop the dashboard and start nothing.
    $log = Set-TaskStandIn $app 'C:\no-such-folder\Start-Dashboard.ps1'
    $r = Invoke-TaskScript $app 'Register-StartupTask' @('-Restart')
    Assert-True ($r.code -eq 1 -and $r.text -like '*folder that is gone*Nothing was stopped*-Start*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($log)) '' 'nothing was stopped'
    # -Stop is for the dashboard of this folder: it stops that one, and not the task of the other.
    $log = Set-TaskStandIn $app (Join-Path $other 'Start-Dashboard.ps1')
    $r = Invoke-TaskScript $app 'Register-StartupTask' @('-Stop'); Assert-Equal $r.code 0 $r.text
    Assert-Equal ([IO.File]::ReadAllText($log)) 'kill;' 'only the process of this folder'
}
Test-Case 'setup: the firewall rule is for one port, and the rules for other ports stay' {
    $ruleName = 'Coding Buddy Dashboard - block inbound'
    . (Get-ScriptPart 'Setup.ps1' 'FunctionDefinitionAst' 'function Get-FirewallCommand')
    $text = Get-FirewallCommand 8791
    Assert-True (-not $text.Contains('"')) "no double quotes: the text goes on a command line ($ruleName)"
    # The text itself, with stand-ins for the firewall commands.
    $script:rules = @(
        @{ DisplayName = $ruleName; Port = '8787' }, @{ DisplayName = $ruleName; Port = '8791' }, @{ DisplayName = $ruleName; Port = '8791', '8792' }
        @{ DisplayName = "$ruleName (port 8787)"; Port = '8787' }, @{ DisplayName = "$ruleName (port 8791)"; Port = '8791' }) | ForEach-Object { [pscustomobject]$_ }
    $script:gone = @(); $script:made = @()
    function Get-NetFirewallRule([string[]]$DisplayName) { $script:rules | Where-Object DisplayName -In $DisplayName }
    function Get-NetFirewallPortFilter($AssociatedNetFirewallRule) { [pscustomobject]@{ LocalPort = $AssociatedNetFirewallRule.Port } }
    function Remove-NetFirewallRule { param([Parameter(ValueFromPipeline)]$Rule) process { $script:gone += "$($Rule.DisplayName): $($Rule.Port)" } }
    function New-NetFirewallRule($DisplayName, $Direction, $Protocol, $LocalPort, $Action) { $script:made += "$DisplayName $Direction $Protocol $LocalPort $Action" }
    & ([scriptblock]::Create($text))
    Assert-SetEqual $script:gone @("${ruleName}: 8791", "$ruleName (port 8791): 8791") 'only rules for this port alone are replaced'
    Assert-SetEqual $script:made @("$ruleName (port 8791) Inbound TCP 8791 Block") 'the new rule has the port in its name'
    # The state counts a rule under either name.
    . (Get-ScriptPart 'Setup.ps1' 'FunctionDefinitionAst' 'function Get-FirewallState')
    $script:list = @(); Set-Item function:New-Object { [pscustomobject]@{ Rules = $script:list } }
    $rule = { param($Name, $Ports, $On = $true) [pscustomobject]@{ Name = $Name; LocalPorts = $Ports; Enabled = $On; Direction = 1; Action = 0; Protocol = 6 } }
    foreach ($x in @('none', @()), @('ok', @(& $rule $ruleName '8791')), @('ok', @((& $rule "$ruleName (port 8787)" '8787'), (& $rule "$ruleName (port 8791)" '8791'))),
        @('port', @(& $rule "$ruleName (port 8787)" '8787')), @('port', @(& $rule $ruleName '8791' $false)), @('none', @(& $rule 'Another rule' '8791'))) {
        $activePort = 8791; $script:list = $x[1]
        Assert-Equal (Get-FirewallState) $x[0] "state on port $activePort with: $(@($x[1] | ForEach-Object Name) -join ', ')"
    }
    $app = New-AppCopy; Set-NotElevated $app   # with the rights, setup would make the rule
    $r = Invoke-Setup $app (New-TempDir) @('-Firewall')
    Assert-Equal $r.code 1 "a rule that was not made: $($r.text)"
    Assert-True ($r.text -like '*The firewall rule was not made*as administrator*New-NetFirewallRule*Not done: the firewall rule.*') $r.text
}
Test-Case 'egress: the static check passes on this repository, scans a folder with square brackets, and fails when it finds no files' {
    $run = { param([string]$Root) $out = (pwsh -NoProfile -File (Join-Path $Root 'tools\dev\Test-NoEgress.ps1') -StaticOnly *>&1 | Out-String) -replace '\x1b\[[0-9;]*m'; @{ code = $LASTEXITCODE; text = $out } }
    $r = & $run $RepoRoot
    Assert-Equal $r.code 0 $r.text
    Assert-True ($r.text -like '*No external URLs found*No outbound network APIs found*' -and $r.text -notlike '*Runtime check*') $r.text
    $top = Join-Path (New-TempDir) 'dash [1]'
    foreach ($d in 'src', 'www', 'tools\dev') { [void][IO.Directory]::CreateDirectory((Join-Path $top $d)) }
    [IO.File]::Copy((Join-Path $RepoRoot 'tools\dev\Test-NoEgress.ps1'), (Join-Path $top 'tools\dev\Test-NoEgress.ps1'))
    $r = & $run $top
    Assert-True ($r.code -eq 1 -and $r.text -like '*No source files*' -and $r.text -notlike '*No external URLs found*') "nothing scanned is not clean: $($r.text)"
    # Only a line that is a comment as a whole is left out.
    $bad = 'https' + '://example.com/a'
    [IO.File]::WriteAllText((Join-Path $top 'src\A.cs'), "// $bad`nvar a = 1;`n", $Utf8); [IO.File]::WriteAllText((Join-Path $top 'www\a.js'), "  // $bad`n", $Utf8)
    [IO.File]::WriteAllText((Join-Path $top 'Setup.ps1'), "# $bad`n", $Utf8)
    $r = & $run $top; Assert-Equal $r.code 0 "comments: $($r.text)"
    foreach ($x in @('src\A.cs', "var a = `"$bad`"; // x"), @('www\a.js', "var a = '$bad';"), @('Setup.ps1', "irm $bad # x"), @('www\a.html', "// $bad"), @('www\a.css', "#a { background: url($bad) }")) {
        $f = Join-Path $top $x[0]; $old = if (Test-Path -LiteralPath $f) { [IO.File]::ReadAllText($f) } else { '' }
        [IO.File]::WriteAllText($f, $x[1], $Utf8)
        $r = & $run $top; Assert-True ($r.code -eq 1 -and $r.text -like '*example.com*') "$($x[0]): $($r.text)"
        [IO.File]::WriteAllText($f, $old, $Utf8)
    }
    [IO.File]::WriteAllText((Join-Path $top 'src\A.cs'), "var c = new HttpClient();", $Utf8)
    $r = & $run $top; Assert-True ($r.code -eq 1 -and $r.text -like '*HttpClient*' -and $r.text -notlike '*No outbound network APIs*') $r.text
}
Test-Case 'open: from Explorer the sign-in script goes on in PowerShell 7, and the launcher keeps the window on an error' {
    # No dashboard runs for this copy, so nothing opens: -ResolveOnly ends well, and a plain run fails with a message.
    $app = New-AppCopy; $tools = Join-Path $app 'tools'
    function Invoke-Quiet([string]$Exe, [string[]]$List, [string]$SearchPath) {
        $psi = [Diagnostics.ProcessStartInfo]::new($Exe); $psi.WorkingDirectory = $app
        if ($SearchPath) { $psi.Environment['PATH'] = $SearchPath }
        foreach ($x in $List) { $psi.ArgumentList.Add($x) }
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi); $p.StandardInput.Close()
        $err = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEnd()
        if (-not $p.WaitForExit(60000)) { $p.Kill($true); throw "$Exe did not end" }
        @{ code = $p.ExitCode; text = ($out + $err.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' }
    }
    $want = (& pwsh -NoProfile -File (Join-Path $tools 'Open-Dashboard.ps1') -ResolveOnly | Out-String).Trim()
    Assert-True ($want.Length -gt 0) 'the control: PowerShell 7 names a browser'
    # The launcher that a double-click runs.
    $cmd = Join-Path $tools 'Sign-In.cmd'
    Assert-True ([IO.File]::ReadAllText($cmd) -notmatch '(?<!\r)\n') 'the launcher has CRLF line ends'
    $r = Invoke-Quiet 'cmd.exe' @('/d', '/c', $cmd, '-ResolveOnly')
    Assert-Equal $r.code 0 "launcher: $($r.text)"; Assert-Equal $r.text.Trim() $want 'the launcher passes its arguments on'
    $r = Invoke-Quiet 'cmd.exe' @('/d', '/c', $cmd)
    Assert-Equal $r.code 1 "the launcher keeps the exit code: $($r.text)"
    # "Press any key" is in the language of Windows.
    $wait = (Invoke-Quiet 'cmd.exe' @('/d', '/c', 'pause')).text.Trim()
    Assert-True ($wait.Length -gt 0 -and $r.text -like '*No access token*' -and $r.text.Contains($wait)) "the message shows, and it waits: $($r.text)"
    # Without PowerShell 7: a search path with only the programs of Windows.
    $system = [Environment]::SystemDirectory
    $r = Invoke-Quiet (Join-Path $system 'cmd.exe') @('/d', '/c', $cmd) $system
    Assert-Equal $r.code 1 "no pwsh: $($r.text)"
    Assert-True ($r.text -like '*needs PowerShell 7*winget install*' -and $r.text.Contains($wait)) "no pwsh: the launcher says so and waits: $($r.text)"
    # "Run with PowerShell" in Explorer: Windows PowerShell 5.
    $ps5 = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps5)) { Skip-Test 'Windows PowerShell 5 not found' }
    $script = Join-Path $tools 'Open-Dashboard.ps1'
    $r = Invoke-Quiet $ps5 @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-ResolveOnly')
    Assert-Equal $r.code 0 "Windows PowerShell 5: $($r.text)"; Assert-Equal $r.text.Trim() $want 'it went on in PowerShell 7, with its arguments'
    $r = Invoke-Quiet $ps5 @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script)
    Assert-Equal $r.code 1 "the exit code comes back: $($r.text)"
    Assert-True ($r.text -like '*No access token*') "the message shows: $($r.text)"
    $r = Invoke-Quiet $ps5 @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script) $system
    Assert-Equal $r.code 1 "no pwsh, Windows PowerShell 5: $($r.text)"
    Assert-True ($r.text -like '*needs PowerShell 7*winget install*') "no pwsh: the script says so: $($r.text)"
    Assert-True ((Get-Content -Raw (Join-Path $RepoRoot 'tools\Open-Dashboard.ps1')) -match "(?s)if \(\`$code -ne 0\) \{ try \{ \[void\]\(Read-Host 'Press Enter to close'\) \}") 'and the window stays open'
}
Test-Case 'open: the sign-in link is not opened when no dashboard runs' {
    $app = New-AppCopy; $data = Join-Path $app 'data'; [void][IO.Directory]::CreateDirectory($data)
    [IO.File]::WriteAllText((Join-Path $data 'token'), 'made-up', $Utf8)
    $out = & pwsh -NoProfile -File (Join-Path $app 'tools\Open-Dashboard.ps1') -Browser "$env:SystemRoot\System32\where.exe" 2>&1 | Out-String
    Assert-True ($LASTEXITCODE -ne 0) 'exit code'
    Assert-True ($out -match 'does not run' -and $out -notmatch 'made-up|Opened') $out
    # Still reading transcripts: the lock is held, but the port is not ours yet.
    . (Join-Path $app 'tools\lib\Instance.ps1')
    $m = [Threading.Mutex]::new($false, (Get-InstanceMutexName $data))
    try {
        $out = & pwsh -NoProfile -File (Join-Path $app 'tools\Open-Dashboard.ps1') -Browser "$env:SystemRoot\System32\where.exe" 2>&1 | Out-String
        Assert-True ($out -match 'does not run' -and $out -notmatch 'made-up|Opened') $out
        $port = (Get-Content -Raw (Join-Path $app 'config.local.json') | ConvertFrom-Json).port
        Assert-True ($port -ne 8787) 'a copy never uses the default port'
        Assert-True (Test-InstanceRunning $data) 'lock'; Assert-True (-not (Test-InstanceRunning $data $port)) 'port signal'
    }
    finally { $m.Dispose() }
}
Test-Case 'open: a dashboard that was started on another port is found, and a config that is not valid JSON is named' {
    $folder = "no-such-folder-$([guid]::NewGuid().ToString('N'))"
    $app = New-AppCopy @{ claudeDir = "~/$folder" }; $dir = New-TempDir; $data = Join-Path $app 'data'; $f = Join-Path $app 'config.local.json'
    $saved = (Get-Content -Raw $f | ConvertFrom-Json).port; $port = Get-FreePort; while ($port -eq $saved) { $port = Get-FreePort }
    # Opens nothing: a stand-in writes the address, without the token.
    [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Browser.ps1'), "`nfunction Open-Url([string]`$Url) { Write-Host ('address ' + (`$Url -replace '#.*')) }`n")
    $open = { $out = (pwsh -NoProfile -File (Join-Path $app 'tools\Open-Dashboard.ps1') -Browser default *>&1 | Out-String) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' '; @{ code = $LASTEXITCODE; text = $out } }
    $p = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser', '-Port', "$port"); $log = $p.StandardOutput.ReadToEndAsync()
    try {
        for ($n = 0; $n -lt 60; $n++) { $r = & $open; if ($r.code -eq 0) { break }; Start-Sleep -Milliseconds 500 }
        Assert-True ($r.code -eq 0 -and $r.text -like "*address http://localhost:$port/ *") $r.text
    }
    finally { Stop-Tree $p.Id }
    Assert-True $log.Result.Contains("Reading transcripts from $(Join-Path $HOME $folder)\projects") "the ~ in claudeDir is the home folder: $($log.Result)"
    # The killed dashboard left its port in the data folder. Nothing owns that port now, so it does not count.
    $p.WaitForExit(10000) | Out-Null
    $r = & $open; Assert-True ($r.code -eq 1 -and $r.text -like "*does not run on port $saved*" -and $r.text -notlike '*address*') $r.text
    [IO.File]::WriteAllText($f, '{ "port": 1', $Utf8)
    $r = & $open; Assert-True ($r.code -eq 1 -and $r.text -like '*config.local.json is not valid JSON*') $r.text
    Assert-True (Test-Path -LiteralPath (Join-Path $data 'token')) 'the control: the token was there'
}
Test-Case 'sign-in: the launcher does not run a program from the current folder' {
    $app = New-AppCopy; $here = New-TempDir; $cmd = Join-Path $app 'tools\Sign-In.cmd'
    foreach ($n in 'pwsh.cmd', 'where.cmd') { [IO.File]::WriteAllText((Join-Path $here $n), "@echo planted`r`n@exit /b 0`r`n") }
    $run = { param([string]$Line, [string]$SearchPath)
        $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path ([Environment]::SystemDirectory) 'cmd.exe'), "/d /s /c `"$Line`""); $psi.WorkingDirectory = $here
        [void]$psi.Environment.Remove('NoDefaultCurrentDirectoryInExePath')   # some programs set it for what they start
        if ($SearchPath) { $psi.Environment['PATH'] = $SearchPath }
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi); $p.StandardInput.Close(); $err = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEnd()
        if (-not $p.WaitForExit(60000)) { $p.Kill($true); throw 'the launcher did not end' }
        @{ code = $p.ExitCode; text = $out + $err.Result } }
    Assert-True ((& $run 'pwsh').text -like '*planted*') 'the control: cmd runs a program from the current folder'
    $r = & $run "`"$cmd`" -ResolveOnly"; Assert-True ($r.code -eq 0 -and $r.text -notlike '*planted*' -and $r.text.Trim()) "it runs the real one: $($r.text)"
    $r = & $run "`"$cmd`""; Assert-True ($r.code -eq 1 -and $r.text -like '*No access token*') "exit code and message: $($r.text)"
    $r = & $run "`"$cmd`"" ([Environment]::SystemDirectory); Assert-True ($r.code -eq 1 -and $r.text -like '*needs PowerShell 7*' -and $r.text -notlike '*planted*') "a planted pwsh does not count as installed: $($r.text)"
    # In a command window, the setting ends with the launcher.
    $r = & $run "call `"$cmd`" -ResolveOnly >nul & set NoDefault"; Assert-True ($r.text -notlike '*InExePath=1*') "not left behind: $($r.text)"
}
# A certificate in memory only: no store of the computer is touched.
function New-TestCert {
    param([string]$Subject = 'CN=Coding Buddy Dashboard localhost', [string[]]$Dns = @('localhost'), [string[]]$Usage = @('1.3.6.1.5.5.7.3.1'), [bool]$Ca = $false, [int]$Days = 1825)
    $x509 = 'Security.Cryptography.X509Certificates'
    $rsa = [Security.Cryptography.RSA]::Create(2048)
    $req = [Security.Cryptography.X509Certificates.CertificateRequest]::new($Subject, $rsa, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $names = New-Object "$x509.SubjectAlternativeNameBuilder"
    foreach ($d in $Dns) { $names.AddDnsName($d) }
    $req.CertificateExtensions.Add($names.Build())
    $oids = [Security.Cryptography.OidCollection]::new()
    foreach ($u in $Usage) { [void]$oids.Add([Security.Cryptography.Oid]::new($u)) }
    $req.CertificateExtensions.Add((New-Object "$x509.X509EnhancedKeyUsageExtension" $oids, $false))
    $req.CertificateExtensions.Add((New-Object "$x509.X509BasicConstraintsExtension" $Ca, $false, 0, $true))
    $now = [DateTimeOffset]::Now
    $req.CreateSelfSigned($now.AddDays(-1), $now.AddDays($Days))
}
# One binding and one reservation, as netsh prints them.
function Get-BindingText([int]$Port, [string]$Hash, [string]$AppId = '{b7c1d7f4-5a0e-4b0f-9d53-6c1a2e8f4a31}') {
    "    IP:port                      : 0.0.0.0:$Port`n    Certificate Hash             : $($Hash.ToLowerInvariant())`n    Application ID               : $AppId`n    Certificate Store Name       : MY`n`n"
}
function Get-ReservationText([string]$Url, [string]$Sid) {
    "    Reserved URL            : $Url`n        User: EXAMPLE-PC\someone`n            Listen: Yes`n            Delegate: No`n            SDDL: D:(A;;GX;;;$Sid)`n`n"
}
# Makes a copy of the dashboard read stand-in lists instead of the bindings, reservations and certificate stores of
# this computer. Its tools\lib\Https.ps1 gets two functions at the end, which replace the real ones.
function Set-HttpsStandIn([string]$App, [string]$Bindings, [string]$Reservations, [object[]]$Certs = @()) {
    $dir = Join-Path $App 'stand-in'; $https = Join-Path $App 'tools\lib\Https.ps1'; $mark = '# --- stand-in ---'
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse }
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir 'sslcert.txt'), "`nSSL Certificate bindings:`n-------------------------`n`n$Bindings", $Utf8)
    [IO.File]::WriteAllText((Join-Path $dir 'urlacl.txt'), "`nURL Reservations:`n-----------------`n`n$(Get-ReservationText 'http://+:80/Temporary_Listen_Addresses/' 'WD')$Reservations", $Utf8)
    foreach ($c in $Certs) { [IO.File]::WriteAllBytes((Join-Path $dir "$($c.Thumbprint).cer"), $c.RawData) }
    $text = [IO.File]::ReadAllText($https)
    if (-not $text.Contains($mark)) {
        [IO.File]::WriteAllText($https, $text + @"

$mark
function Show-DashHttp([string[]]`$What) { `$global:LASTEXITCODE = 0; [IO.File]::ReadAllText('$dir\' + `$What[0] + '.txt') }
function Get-HttpsStoreCert { Get-ChildItem -LiteralPath '$dir' -Filter *.cer | ForEach-Object { [Security.Cryptography.X509Certificates.X509Certificate2]::new(`$_.FullName) } }
"@, $Utf8)
    }
}
Test-Case 'setup: the firewall rule is made once, for the port of the dashboard, and only with the rights for it' {
    # The functions of setup, with stand-ins for the firewall, the question for rights and the rights themselves.
    $rx = '\[Security\.Principal\.WindowsPrincipal\]::new\(\[Security\.Principal\.WindowsIdentity\]::GetCurrent\(\)\)\.IsInRole\(\[Security\.Principal\.WindowsBuiltInRole\]::Administrator\)'
    $text = @('Get-FirewallState', 'Get-FirewallCommand', 'Set-FirewallRule' | ForEach-Object { (Get-ScriptPart 'Setup.ps1' 'FunctionDefinitionAst' "function $_").ToString() }) -join "`n"
    $text = [regex]::Replace($text, $rx, '(Test-Admin)').Replace('[Console]::IsInputRedirected', '$redirected')
    # Never run it with a way to the real firewall.
    if ($text -match 'IsInRole|\[Console\]|netsh|\\(New|Remove|Set)-NetFirewallRule|CimInstance') { Fail 'setup changes the firewall in a way that these stand-ins do not know' }
    . ([scriptblock]::Create($text))
    $fw = @{ rules = @(); log = [Collections.Generic.List[string]]::new(); admin = $false; accept = $false }
    function Test-Admin { $fw.admin }
    ${function:New-Object} = { param([string]$ComObject) if ($ComObject -ne 'HNetCfg.FwPolicy2' -or $null -eq $fw.rules) { throw 'not there' }; [pscustomobject]@{ Rules = $fw.rules } }
    function Add-NotDone([string]$Part, [string]$Text) { $fw.log.Add("not done $Part"); Write-Warning $Text }
    function Get-NetFirewallRule([string[]]$DisplayName) { $fw.rules | Where-Object Name -In $DisplayName }
    function Get-NetFirewallPortFilter($AssociatedNetFirewallRule) { [pscustomobject]@{ LocalPort = $AssociatedNetFirewallRule.LocalPorts -split ',' } }
    function Remove-NetFirewallRule { param([Parameter(ValueFromPipeline)]$Rule) process { $fw.log.Add('remove'); $fw.rules = @($fw.rules | Where-Object { $_ -ne $Rule }) } }
    function New-NetFirewallRule([string]$DisplayName, [string]$Direction, [string]$Protocol, [string]$LocalPort, [string]$Action) {
        $fw.log.Add('new')
        $fw.rules += [pscustomobject]@{ Name = $DisplayName; Enabled = $true; Direction = $(if ($Direction -eq 'Inbound') { 1 } else { 2 }); Action = $(if ($Action -eq 'Block') { 0 } else { 1 }); Protocol = $(if ($Protocol -eq 'TCP') { 6 } else { 17 }); LocalPorts = $LocalPort }
    }
    ${function:Start-Process} = {
        param([string]$FilePath, [string]$Verb, [string]$WindowStyle, [switch]$Wait, [string[]]$ArgumentList)
        $fw.log.Add("ask $Verb"); if (-not $fw.accept) { throw 'The operation was canceled by the user.' }
        $command = $ArgumentList[-1]
        if ($ArgumentList -contains '-EncodedCommand') { $command = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($command)) }
        & ([scriptblock]::Create($command))
    }
    $ruleName = 'a made-up rule'
    # The functions read these two from here.
    Set-Variable activePort 8790; Set-Variable redirected $false
    $rule = { param([hashtable]$Other = @{}) $r = @{ Name = $ruleName; Enabled = $true; Direction = 1; Action = 0; Protocol = 6; LocalPorts = '8790' }; foreach ($k in $Other.Keys) { $r[$k] = $Other[$k] }; [pscustomobject]$r }
    $run = { param($Rules, [bool]$Admin, [bool]$Accept) $fw.rules = @($Rules); $fw.admin = $Admin; $fw.accept = $Accept; $fw.log.Clear(); (Set-FirewallRule 3>&1 6>&1 | Out-String -Width 1000) -replace '\s+', ' ' }

    $fw.rules = @(& $rule @{ Name = 'another rule' }); Assert-Equal (Get-FirewallState) 'none' 'a rule of another program does not count'
    foreach ($good in @{}, @{ LocalPorts = '80,8790' }) { $fw.rules = @(& $rule $good); Assert-Equal (Get-FirewallState) 'ok' "good: $($good.Values)" }
    foreach ($bad in @{ Enabled = $false }, @{ Direction = 2 }, @{ Action = 1 }, @{ Protocol = 17 }, @{ LocalPorts = '8791' }, @{ LocalPorts = '87901' }) {
        $fw.rules = @(& $rule $bad); Assert-Equal (Get-FirewallState) 'port' "does not close the port: $($bad.Keys) $($bad.Values)"
    }
    $fw.rules = $null; Assert-Equal (Get-FirewallState) 'unknown' 'the rules cannot be read'

    $out = & $run (& $rule) $true $true
    Assert-True ($fw.log.Count -eq 0 -and $out -like '*closes port 8790*already*') "a good rule is not made again: $($fw.log) $out"
    # With the rights: made here. A rule for this port that does not work goes; one for another port or of another program stays.
    $out = & $run @((& $rule @{ LocalPorts = '8787' }), (& $rule @{ Enabled = $false }), (& $rule @{ Name = 'another rule' })) $true $false
    Assert-Equal "$($fw.log)" 'remove new' 'no question for rights'
    Assert-Equal "$(($fw.rules | ForEach-Object { "$($_.Name):$($_.LocalPorts)" }) -join ', ') $(Get-FirewallState)" "${ruleName}:8787, another rule:8790, $ruleName (port 8790):8790 ok" 'one rule for the port of now'
    Assert-True ($out -like '*closes port 8790*' -and $out -notlike '*was not made*') $out
    # Without them: Windows asks once.
    $out = & $run @() $false $true
    Assert-Equal "$($fw.log) $(Get-FirewallState)" 'ask RunAs new ok' 'the user says yes'
    $out = & $run @() $false $false
    Assert-Equal "$($fw.log) $($fw.rules.Count)" 'ask RunAs not done the firewall rule 0' 'the user says no'
    Assert-True ($out -like '*No administrator rights*The firewall rule was not made*-LocalPort 8790 *' -and $out -notlike '*closes port*') "the command to run by hand: $out"
    # Nobody is there to answer.
    Set-Variable redirected $true
    $out = & $run @() $false $true
    Assert-True ("$($fw.log)" -eq 'not done the firewall rule' -and $out -like '*was not made*-LocalPort 8790 *') "no question: $($fw.log) $out"
}
Test-Case 'setup: a dashboard that setup stopped for HTTPS runs again when the administrator prompt is declined' {
    $answer = @{ 'over HTTPS' = 'y' }
    $check = {
        param([string]$App, $R, [string]$Calls, [string]$What)
        $done = [IO.File]::ReadAllText((Join-Path $App 'done.txt'))
        Assert-Equal ($done -replace ' -TaskName ccdash-test-none') $Calls "$What : $($R.text)"
        Assert-True (Test-Path -LiteralPath (Join-Path $App 'runs.txt')) "$What : it runs at the end"
        Assert-True ($R.text -notlike '*made a rule*') $What
    }
    foreach ($case in 'plain', 'repair', 'moved') {
        $port = Get-FreePort; $app = New-AppCopy $(if ($case -eq 'plain') { @{ port = $port } } else { @{ port = $port; https = $true; httpsThumbprint = ('AB' * 20) } }); $f = Join-Path $app 'config.local.json'
        Set-NotElevated $app; Set-HttpsStandIn $app '' ''
        $before = [IO.File]::ReadAllText($f)
        $answer['Port for'] = "$(if ($case -eq 'moved') { Get-FreePort } else { $port })"
        $r = Invoke-SetupQuestions $app (New-TempDir) $answer -Running
        Assert-Equal $r.code 1 "$case : $($r.text)"
        Assert-True ($r.text -like '*starts at every logon already*asked for rights*The dashboard runs: http*') "$case : $($r.text)"
        & $check $app $r 'task -Stop;task -Start;' $case
        Assert-Equal ([IO.File]::ReadAllText($f)) $before "$case : the config is unchanged"
    }
    # With the switch and nobody to ask, setup prints the command. What it stopped runs again, and no browser opens for it.
    foreach ($case in 'repair', 'moved') {
        $app = New-AppCopy @{ port = (Get-FreePort); https = $true; httpsThumbprint = ('AB' * 20) }; $f = Join-Path $app 'config.local.json'
        Set-NotElevated $app; Set-HttpsStandIn $app '' ''; Set-RunningStandIn $app
        $before = [IO.File]::ReadAllText($f)
        $r = Invoke-Setup $app (New-TempDir) (@('-Https') + $(if ($case -eq 'moved') { '-Port', "$(Get-FreePort)" }))
        Assert-Equal $r.code 1 "switch, $case : $($r.text)"
        & $check $app $r 'task -Stop;task -Start;' "switch, $case"
        Assert-True ($r.text -like '*Not done: HTTPS.*') "switch, $case : $($r.text)"
        Assert-Equal ([IO.File]::ReadAllText($f)) $before "switch, $case : the config is unchanged"
    }
}
Test-Case 'https: the removal as administrator takes away the parts of this account, and nothing of another program or account' {
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    # The code that the elevated command runs for a removal, on a computer that is only a table here: stand-ins take the place
    # of netsh and of the certificate stores.
    $ast = [Management.Automation.Language.Parser]::ParseInput($script:HttpsElevatedBody, [ref]$null, [ref]$null)
    $parts = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) +
    @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$remove' }, $true))
    Assert-Equal "$($parts[0..2].Name)" 'Remove-DashCert Remove-DashHttps Remove-DashElsewhere' 'the functions'
    Assert-Equal $parts.Count 4 'and the removal'
    $code = ($parts | ForEach-Object { $_.Extent.Text }) -join "`n"
    if ($code -match 'netsh\.exe|X509Store|\[IO\.|certutil|\\(Get|Remove)-') { Fail 'the removal uses something that these stand-ins do not know' }
    $me = 'S-1-5-21-1111111111-2222222222-3333333333-1001'; $other = 'S-1-5-21-1111111111-2222222222-3333333333-1002'; $program = '{11111111-2222-3333-4444-555555555555}'
    $own = 'AB' * 20; $second = 'CD' * 20; $foreign = 'EF' * 20; $loose = '12' * 20
    $script = [scriptblock]::Create(@"
param(`$pc, `$port, `$oldPort, `$oldThumb, `$all)
`$ErrorActionPreference = 'Stop'; `$remove = `$true; `$sid = '$me'; `$subject = '$script:HttpsSubject'; `$appId = '$script:HttpsAppId'
$script:HttpsShared
"@ + @'

function Show-DashHttp([string[]]$What) {
    $global:LASTEXITCODE = [int]$pc.fails; if ($pc.fails) { return "The parameter is incorrect.`n" }
    $table = if ($What[0] -eq 'sslcert') { $pc.bound } else { $pc.reserved }
    $key = if ($What.Count -gt 1) { $What[1] -replace '^(ipport=0\.0\.0\.0:|url=)' }
    $hit = @($table.Keys | Where-Object { -not $key -or "$_" -eq $key })
    # A whole list can be empty. One entry that is not there is an error.
    if ($key -and -not $hit.Count) { $global:LASTEXITCODE = 1; return "The system cannot find the file specified.`n" }
    "`nA title:`n--------`n`n" + (($hit | ForEach-Object { if ($What[0] -eq 'sslcert') { Get-BindingText $_ @($table["$_"]) } else { Get-ReservationText $_ $table[$_] } }) -join '')
}
$netsh = {
    if ("$($args[0..1])" -ne 'http delete') { throw "netsh $args" }
    $table = if ($args[2] -eq 'sslcert') { $pc.bound } else { $pc.reserved }
    $key = $args[3] -replace '^(ipport=0\.0\.0\.0:|url=)'
    if (-not $table.Contains($key)) { throw "nothing to delete: $args" }
    $table.Remove($key)
}
function Get-Item([string]$LiteralPath) { if ($pc.certs.Contains($LiteralPath)) { [pscustomobject]@{ Subject = $pc.certs[$LiteralPath] } } }
function Get-ChildItem([string]$LiteralPath) { $pc.certs.Keys | Where-Object { $_.StartsWith("$LiteralPath\") } | ForEach-Object { [pscustomobject]@{ Subject = $pc.certs[$_]; Thumbprint = ($_ -split '\\')[-1] } } }
function Remove-Item([string]$LiteralPath, [switch]$DeleteKey) { if ($DeleteKey -ne $LiteralPath.Contains('\My\')) { throw "the key of $LiteralPath" }; $pc.certs.Remove($LiteralPath) }

'@.Replace('Get-BindingText $_ @($table["$_"])', 'Get-BindingText $_ $table[$_][0] $table[$_][1]') + $code)
    # A computer: bindings (port = certificate, program), reservations (port = account, or one account for each address), certificates.
    $make = {
        param([hashtable]$Bound = @{}, [hashtable]$Reserved = @{}, [string[]]$Certs = @())
        $pc = @{ bound = [ordered]@{}; reserved = [ordered]@{}; certs = [ordered]@{}; fails = $false }
        foreach ($p in $Bound.Keys) { $pc.bound["$p"] = @($Bound[$p]) + $(if (@($Bound[$p]).Count -eq 1) { $script:HttpsAppId }) }
        foreach ($p in $Reserved.Keys) { $i = 0; foreach ($u in Get-DashUrl $p) { $who = @($Reserved[$p])[$i % @($Reserved[$p]).Count]; if ($who) { $pc.reserved[$u] = $who }; $i++ } }
        foreach ($c in $Certs) { foreach ($store in 'My', 'Root') { $pc.certs["Cert:\LocalMachine\$store\$c"] = if ($c -eq $foreign) { 'CN=another program' } else { $script:HttpsSubject } } }
        $pc
    }
    $run = { param($Pc, [int]$OldPort = 0, [bool]$All = $false, [string]$Thumb = $own) & $script $Pc 8790 $OldPort $Thumb $All | Out-Null }
    # What is left: ports with a binding, addresses by port, certificates in both stores.
    $left = {
        param($Pc)
        $n = @($Pc.reserved.Keys | ForEach-Object { ([uri]$_).Port } | Group-Object | Sort-Object Name | ForEach-Object { "$($_.Name)x$($_.Count)" })
        $c = @($Pc.certs.Keys | ForEach-Object { ($_ -split '\\')[-1].Substring(0, 2) } | Group-Object | Sort-Object Name | ForEach-Object { "$($_.Name)x$($_.Count)" })
        "bound: $(@($Pc.bound.Keys | Sort-Object) -join ' ') | reserved: $($n -join ' ') | certificates: $($c -join ' ')"
    }

    $pc = & $make @{ 8790 = $own } @{ 8790 = $me } @($own, $foreign); & $run $pc
    Assert-Equal (& $left $pc) 'bound:  | reserved:  | certificates: EFx2' 'all own parts go, the certificate of another program stays'
    # Another program has the port now: its binding stays. The certificate that it bound stays too.
    $pc = & $make @{ 8790 = $foreign, $program } @{ 8790 = $me } @($own, $foreign); & $run $pc
    Assert-Equal (& $left $pc) 'bound: 8790 | reserved:  | certificates: EFx2' 'the binding of another program stays'
    $pc = & $make @{ 8790 = $own, $program } @{ 8790 = $me } @($own); & $run $pc
    Assert-Equal (& $left $pc) 'bound: 8790 | reserved:  | certificates: ABx2' 'also when it uses our certificate'
    # One address is reserved for another account: the port is that account's. Only our own reservations go.
    $pc = & $make @{ 8790 = $own } @{ 8790 = $me, $other, $null } @($own); & $run $pc
    Assert-Equal (& $left $pc) 'bound: 8790 | reserved: 8790x1 | certificates: ABx2' 'the port of another account'
    # Other ports: 8791 has the saved certificate, 8792 another one of the dashboard, 8793 is another account's. One is loose.
    $more = { & $make @{ 8791 = $own; 8792 = $second; 8793 = $foreign; 8794 = $foreign, $program } @{ 8790 = $me; 8791 = $me; 8792 = $me; 8793 = $other; 8794 = $me } @($own, $second, $foreign, $loose) }
    $pc = & $more; & $run $pc
    Assert-Equal (& $left $pc) 'bound: 8792 8793 8794 | reserved: 8792x3 8793x3 8794x3 | certificates: CDx2 EFx2' 'only the port with the saved certificate, and the loose certificate'
    $pc = & $more; & $run $pc -All $true
    Assert-Equal (& $left $pc) 'bound: 8793 8794 | reserved: 8793x3 8794x3 | certificates: EFx2' 'with all: every port of this account'
    # The old port of a change.
    $pc = & $make @{ 8791 = $second } @{ 8791 = $me } @($second); & $run $pc 8791
    Assert-Equal (& $left $pc) 'bound:  | reserved:  | certificates: ' 'the old port'
    # A copied or changed config can name a certificate that is not the dashboard's.
    $pc = & $make @{} @{ 8790 = $me } @($foreign); & $run $pc -Thumb $foreign
    Assert-Equal (& $left $pc) 'bound:  | reserved:  | certificates: EFx2' 'a certificate with another name stays'
    # netsh does not answer: every certificate could be in use.
    $pc = & $make @{ 8790 = $own } @{ 8790 = $me } @($own, $loose); $pc.fails = $true; & $run $pc
    Assert-Equal (& $left $pc) 'bound: 8790 | reserved: 8790x3 | certificates: 12x2 ABx2' 'nothing goes without the lists'
}
Test-Case 'https: the elevated command is exactly the checked values plus fixed text, and bad input is refused' {
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $sid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'; $thumb = 'ab' * 20
    $fixed = ($script:HttpsShared + "`n" + $script:HttpsElevatedBody) -replace "`r`n", "`n"
    $names = "`$subject = 'CN=Coding Buddy Dashboard localhost'`n`$appId = '{b7c1d7f4-5a0e-4b0f-9d53-6c1a2e8f4a31}'`n"
    $text = Get-HttpsElevatedCommand -Port 8790 -Sid $sid -OldPort 8787 -OldThumbprint $thumb
    Assert-Equal $text ("`$port = 8790`n`$sid = '$sid'`n`$oldPort = 8787`n`$oldThumb = '$($thumb.ToUpperInvariant())'`n`$remove = `$false`n`$all = `$false`n" + $names + $fixed) 'install, after a port change'
    $remove = Get-HttpsElevatedCommand -Port '8787' -Sid 'S-1-12-1-1-2-3-4' -Remove
    Assert-Equal $remove ("`$port = 8787`n`$sid = 'S-1-12-1-1-2-3-4'`n`$oldPort = 0`n`$oldThumb = ''`n`$remove = `$true`n`$all = `$false`n" + $names + $fixed) 'remove'
    $sweep = Get-HttpsElevatedCommand -Port 8787 -Sid $sid -Remove -All
    Assert-Equal $sweep ("`$port = 8787`n`$sid = '$sid'`n`$oldPort = 0`n`$oldThumb = ''`n`$remove = `$true`n`$all = `$true`n" + $names + $fixed) 'remove, with the parts on other ports'
    # The fixed text: valid PowerShell, no file of the dashboard folder, the key never leaves the computer.
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$errors)
    Assert-Equal @($errors).Count 0 "parse errors: $(@($errors) -join '; ')"
    Assert-True (-not $fixed.Contains($RepoRoot) -and $fixed -notmatch '(?i)PSScriptRoot|-File\b|Import-Module|Invoke-Expression|Export-|SkipCertificate|ServerCertificateValidation') 'runs nothing from a folder, and weakens no check'
    Assert-True ($fixed -match "-DnsName 'localhost' " -and $fixed -match 'KeyExportPolicy NonExportable' -and $fixed.Contains('Cert:\LocalMachine\My')) 'the certificate'
    Assert-True ($fixed.Contains('2.5.29.37={text}1.3.6.1.5.5.7.3.1') -and $fixed.Contains('2.5.29.19={critical}{hex}3000')) 'for servers only, and not a certificate authority'
    # The order closes the gap in which another account could take the address: reserve (a reservation of ours stays),
    # make sure nothing listens, bind the certificate, and remove the parts of an old port last.
    $at = { param([string]$s) $i = $fixed.IndexOf($s); Assert-True ($i -ge 0) "the text has: $s"; $i }
    $reserve = & $at 'http add urlacl "url=$u"'; $listen = & $at 'GetActiveTcpListeners()'; $hold = & $at '$probe.Start()'
    $key = & $at '$cert = New-SelfSignedCertificate'; $bind = & $at '"certhash=$($cert.Thumbprint)"'
    Assert-True ($reserve -lt $listen -and $listen -lt $hold -and $hold -lt $key -and $key -lt $bind) 'reserve, check, hold the address, make the key, bind'
    Assert-True ($fixed.LastIndexOf('if ($oldPort) { Remove-DashHttps $oldPort $oldThumb }') -gt $bind) 'the old port keeps its parts until the new one works'
    Assert-True ((& $at 'if ((Get-DashReservation $u $sid) -ne ''ours'') {') -lt $reserve) 'a reservation of ours is kept, not made again'
    Assert-True ((& $at 'Get-DashOtherReservation $port') -lt $reserve) 'other reservations for the port are refused first'
    # All three addresses: the name and the two loopback addresses, which every account may listen on without a reservation.
    Assert-True ($fixed.Contains('function Get-DashUrl([int]$Port) { "https://localhost:$Port/"; "https://127.0.0.1:$Port/"; "https://[::1]:$Port/" }')) 'the three addresses'
    Assert-Equal ([regex]::Matches($fixed, 'http add urlacl').Count) 1 'one place reserves, in a loop over the three'
    Assert-True ((& $at 'foreach ($u in $urls) {') -lt $reserve -and (& $at 'is reserved for another account. Nothing was changed.') -lt $reserve) 'an address of another account is refused before anything is made'
    $undo = & $at 'foreach ($u in $made) { & $netsh http delete urlacl "url=$u" | Out-Null }'
    Assert-True ($undo -gt $bind -and (& $at '$made += $u') -lt $reserve) 'a failure takes away the reservations that this run made'
    # What a removal takes away, and what it leaves, has a test of its own.
    Assert-Equal ([regex]::Matches($fixed, 'http delete sslcert').Count) 2 'bindings are deleted only there and where a new one replaces ours'
    Assert-True ($fixed.LastIndexOf('Remove-DashElsewhere') -gt $bind) 'other ports are cleaned only when the new parts work'
    Assert-Equal ([regex]::Matches($fixed, 'Remove-Item').Count) 2 'only Remove-DashCert removes certificates, with and without the key'
    Assert-True ($fixed.Contains("`$exe = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'") -and $fixed -notmatch '(?m)&\s*netsh|^\s*netsh') 'netsh is called by its full path'
    # For one command line: the same commands without comments and indentation.
    $compact = Get-HttpsElevatedCommand -Port 8790 -Sid $sid -OldPort 8787 -OldThumbprint $thumb -Compact
    [void][Management.Automation.Language.Parser]::ParseInput($compact, [ref]$null, [ref]$errors)
    Assert-Equal @($errors).Count 0 "compact parse errors: $(@($errors) -join '; ')"
    Assert-True ($compact.StartsWith("`$port = 8790`n`$sid = '$sid'`n") -and $compact -notmatch '(?m)^\s*#' -and $compact -notmatch '(?m)^\s+\S') 'compact: values first, no comment lines, no indentation'
    $strip = { param([string]$t) (($t -split "`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^#' }) -join "`n" }
    Assert-Equal $compact (& $strip $text) 'compact is the full text, line for line'
    Assert-True ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($compact)).Length -lt 31000) 'fits in one command line (Windows allows 32767 characters)'
    $refused = { param([hashtable]$a) try { [void](Get-HttpsElevatedCommand @a); $false } catch { $true } }
    foreach ($bad in '80', '70000', 'abc', '8787.5', ' 8787', "8787`n", '8787; calc', '-8787', '08787x') {
        Assert-True (& $refused @{ Port = $bad; Sid = $sid }) "port refused: $bad"
        Assert-True (& $refused @{ Port = 8787; Sid = $sid; OldPort = $bad }) "old port refused: $bad"
    }
    foreach ($bad in 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-21-1-2-3', 'Everyone', "$sid'; calc; '", "$sid`n", " $sid", 'S-1-5-21-1-2-3-x') {
        Assert-True (& $refused @{ Port = 8787; Sid = $bad }) "SID refused: $bad"
    }
    foreach ($bad in 'xyz', ('g' * 40), ('a' * 39), ('a' * 41), (('a' * 39) + "'"), (('a' * 40) + "`n")) {
        Assert-True (& $refused @{ Port = 8787; Sid = $sid; OldThumbprint = $bad }) "thumbprint refused: $bad"
    }
}
Test-Case 'https: a certificate that any port still uses is not removed' {
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $theirs = 'AB' * 20; $ours = 'CD' * 20
    # The saved thumbprint came from a copied config: port 8787 of another account still has that certificate.
    $text = Get-BindingText 8787 $theirs
    Assert-SetEqual @(Select-DashUnbound @($ours, $theirs, '', 'xyz', $ours) $text) @($ours) 'the bound one stays, and only thumbprints count'
    Assert-SetEqual @(Select-DashUnbound @($theirs.ToLowerInvariant()) $text) @() 'upper and lower case are the same'
    Assert-SetEqual @(Select-DashUnbound @($theirs) (Get-BindingText 8788 $theirs '{11111111-2222-3333-4444-555555555555}')) @() 'a binding of another program counts too'
    Assert-SetEqual @(Select-DashUnbound @($ours, $theirs) "The system cannot find the file specified.`n") @($ours, $theirs) 'no binding at all'
    # The function of the elevated text itself, with stand-ins for the certificate stores.
    $ast = [Management.Automation.Language.Parser]::ParseInput($script:HttpsElevatedBody, [ref]$null, [ref]$null)
    $def = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-DashCert' }, $true).Extent.Text
    $code = "param(`$text, `$subject, `$exit = 0)`n" + $script:HttpsShared + "`n" + $def + @'

function Show-DashHttp { $global:LASTEXITCODE = $exit; $text }
function Get-Item([string]$LiteralPath) { [pscustomobject]@{ Subject = $subject } }
function Remove-Item([string]$LiteralPath, [switch]$DeleteKey) { "$LiteralPath key=$DeleteKey" }
'@
    $gone = @(& ([scriptblock]::Create($code + "`nRemove-DashCert @('$ours', '$theirs') ''")) $text $script:HttpsSubject)
    Assert-SetEqual $gone @("Cert:\LocalMachine\My\$ours key=True", "Cert:\LocalMachine\Root\$ours key=False") 'only our own old certificate goes'
    Assert-Equal @(& ([scriptblock]::Create($code + "`nRemove-DashCert @('$ours') '$ours'")) $text $script:HttpsSubject).Count 0 'the new certificate is kept'
    # The list was not read: its text names no certificate, and every one of them can still be bound.
    Assert-Equal @(& ([scriptblock]::Create($code + "`nRemove-DashCert @('$ours', '$theirs') ''")) "The parameter is incorrect.`n" $script:HttpsSubject 1).Count 0 'nothing goes when netsh failed'
}
Test-Case 'https: the binding, the reservation and the state are read from stand-in inputs' {
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $sid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'; $thumb = 'AB' * 20; $app = $script:HttpsAppId
    # As netsh prints them. The labels differ with the language of Windows; the values do not.
    $bindings = @"

SSL Certificate bindings:
-------------------------

    IP:port                      : 0.0.0.0:8787
    Certificate Hash             : $($thumb.ToLowerInvariant())
    Application ID               : $app
    Certificate Store Name       : MY

    IP:port                      : 0.0.0.0:8788
    Certificate Hash             : $('cd' * 20)
    Application ID               : {11111111-2222-3333-4444-555555555555}
    Certificate Store Name       : MY

"@
    Assert-Equal (Find-DashBinding $bindings 8787 $app) $thumb 'our binding, hash in upper case'
    Assert-Equal (Find-DashBinding $bindings 8788 $app) 'other' 'a binding of another program'
    Assert-True ($null -eq (Find-DashBinding $bindings 8789 $app)) 'no binding'
    Assert-True ($null -eq (Find-DashBinding $bindings 878 $app)) 'a port that only starts the same'
    Assert-True ($null -eq (Find-DashBinding "The system cannot find the file specified.`n" 8787 $app)) 'the answer of netsh when there is none'
    Assert-SetEqual @(Find-DashBindingAll $bindings $app) @("8787 $thumb") 'every binding of the dashboard, and none of another program'
    Assert-Equal @(Find-DashBindingAll "The system cannot find the file specified.`n" $app).Count 0 'none'
    $reservations = @"

URL Reservations:
-----------------

    Reserved URL            : https://localhost:8787/
        User: EXAMPLE-PC\someone
            Listen: Yes
            Delegate: No
            SDDL: D:(A;;GX;;;$sid)

    Reserved URL            : https://localhost:8788/
        User: \Everyone
            Listen: Yes
            Delegate: No
            SDDL: D:(A;;GX;;;WD)

    Reserved URL            : https://localhost:8789/
        User: EXAMPLE-PC\someone
            Listen: Yes
            Delegate: No
            SDDL: D:(A;;GX;;;$sid)(A;;GX;;;BU)

"@
    Assert-Equal (Find-DashReservation $reservations 'https://localhost:8787/' $sid) 'ours' 'reserved for this account alone'
    Assert-Equal (Find-DashReservation $reservations 'https://localhost:8787/' 'S-1-5-21-1111111111-2222222222-3333333333-1002') 'other' 'reserved for another account'
    Assert-Equal (Find-DashReservation $reservations 'https://localhost:8788/' $sid) 'other' 'reserved for everyone'
    Assert-Equal (Find-DashReservation $reservations 'https://localhost:8789/' $sid) 'other' 'this account and a group'
    Assert-True ($null -eq (Find-DashReservation $reservations 'https://localhost:8790/' $sid)) 'no reservation'
    Assert-True ($null -eq (Find-DashReservation $reservations 'https://localhost:878/' $sid)) 'a port that only starts the same'
    # The three addresses of a port: the name and the two loopback addresses.
    Assert-Equal (@(Get-DashUrl 8787) -join ' ') 'https://localhost:8787/ https://127.0.0.1:8787/ https://[::1]:8787/' 'the addresses'
    $other = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
    $entry = { param([string]$Url, [string]$For) "    Reserved URL            : $Url`n        User: EXAMPLE-PC\someone`n            Listen: Yes`n            Delegate: No`n            SDDL: D:(A;;GX;;;$For)`n`n" }
    $three = "`nURL Reservations:`n-----------------`n`n" + (& $entry 'https://localhost:8791/' $sid) + (& $entry 'https://127.0.0.1:8791/' $sid) + (& $entry 'https://[::1]:8791/' $sid) +
        (& $entry 'https://localhost:8792/' $sid) + (& $entry 'https://localhost:8793/' $sid) + (& $entry 'https://[::1]:8793/' $other) + (& $entry 'https://127.0.0.1:18791/' $other)
    $read = { param([int]$Port, [string]$As) Resolve-DashReserved @(Get-DashUrl $Port | ForEach-Object { "$(Find-DashReservation $three $_ $As)" }) }
    foreach ($u in Get-DashUrl 8791) { Assert-Equal (Find-DashReservation $three $u $sid) 'ours' "ours: $u"; Assert-Equal (Find-DashReservation $three $u $other) 'other' "another account sees it as taken: $u" }
    Assert-Equal (& $read 8791 $sid) 'ours' 'all three are ours'
    Assert-Equal (& $read 8792 $sid) 'part' 'only the name, as version 1.1.0 reserved it'
    Assert-Equal (& $read 8793 $sid) 'other' 'one address is another account''s: the port is not ours'
    Assert-Equal (& $read 8791 $other) 'other' 'the port of another account'
    Assert-True ($null -eq (& $read 8794 $sid)) 'no reservation at all'
    Assert-True ($null -eq (Find-DashReservation $three 'https://127.0.0.1:8791' $sid) -and $null -eq (Find-DashReservation $three 'https://127.0.0.1:1879/' $sid)) 'only the whole address counts'
    Assert-Equal @(Find-DashOtherReservation $three 8791).Count 0 'our own three addresses are not "another reservation"'
    Assert-SetEqual @(Find-DashOtherReservation ($three + (& $entry 'https://127.0.0.1:8791/sub/' $sid) + (& $entry 'http://127.0.0.1:8791/' $sid) + (& $entry 'https://127.0.0.2:8791/' $sid) + (& $entry 'https://[::]:8791/' $sid)) 8791) @(
        'https://127.0.0.1:8791/sub/', 'http://127.0.0.1:8791/', 'https://127.0.0.2:8791/', 'https://[::]:8791/') 'every other one on the port still is: a subpath, plain http, other addresses'
    # http.sys also takes an IP address after the port. Such an address is never one of the three.
    $bound = (& $entry 'https://localhost:8791:127.0.0.1/' $sid) + (& $entry 'https://+:8791:[::1]/sub/' $sid) + (& $entry 'https://[::1]:8791:[::1]/' $sid) + (& $entry 'https://localhost:18791:127.0.0.1/' $sid) + (& $entry 'https://[2001:db8::8791]:80/' $sid)
    Assert-SetEqual @(Find-DashOtherReservation ($three + $bound) 8791) @('https://localhost:8791:127.0.0.1/', 'https://+:8791:[::1]/sub/', 'https://[::1]:8791:[::1]/') 'host, port and IP address: found for the right port'
    Assert-SetEqual @(Find-DashOtherReservation (& $entry 'https://localhost:8791:127.0.0.1/' $sid) 8791) @('https://localhost:8791:127.0.0.1/') 'also when it is the only one in the list'
    # What is left: what the step as administrator can remove, and what it leaves alone.
    $remains = { param([string[]]$States, $Bound, [bool]$Cert, [bool]$Kept) $r = Resolve-HttpsRemains 8791 $thumb $States $Bound $Cert $Kept; "remove: $($r.Removable -join '; ') | stays: $($r.Stays -join '; ')" }
    $b = "the certificate binding of port 8791 (certificate $thumb)"; $c = "the certificate $thumb in the computer's certificate stores"
    Assert-Equal (& $remains @('', '', '') $null $false $false) 'remove:  | stays: ' 'nothing there'
    Assert-Equal (& $remains @('ours', '', 'ours') $null $false $false) 'remove: the reservation for your account of https://localhost:8791/, https://[::1]:8791/ | stays: ' 'only reservations'
    Assert-Equal (& $remains @('', '', '') $thumb $true $false) "remove: $b; $c | stays: " 'binding and certificate'
    Assert-Equal (& $remains @('', 'other', '') $thumb $true $true) "remove:  | stays: $b; $c" 'an address of another account: both stay, and are named'
    Assert-Equal (& $remains @('ours', 'other', '') $thumb $true $true) "remove: the reservation for your account of https://localhost:8791/ | stays: $b; $c" 'but a reservation of ours there goes'
    Assert-Equal (& $remains @('other', 'other', 'other') $null $true $false) "remove: $c | stays: " 'a certificate that no port uses goes'
    Assert-Equal (Test-HttpsCertKept $thumb (Get-BindingText 8787 $thumb) @{ 8787 = 'other' }) $true 'in use on a port of another account'
    Assert-Equal (Test-HttpsCertKept $thumb (Get-BindingText 8787 $thumb) @{ 8787 = 'ours' }) $false 'in use on a port of ours: it goes with the binding'
    Assert-Equal (Test-HttpsCertKept $thumb (Get-BindingText 8787 $thumb '{11111111-2222-3333-4444-555555555555}') @{}) $true 'in use by another program'
    Assert-Equal (Test-HttpsCertKept $thumb (Get-BindingText 8787 ('CD' * 20)) @{}) $false 'not in use'
    # Parts that the config does not name: bindings of the dashboard on ports that are not another account's.
    $two = $bindings + "`n    IP:port                      : 0.0.0.0:8795`n    Certificate Hash             : $('ef' * 20)`n    Application ID               : $app`n`n" +
        "    IP:port                      : 0.0.0.0:8796`n    Certificate Hash             : $('12' * 20)`n    Application ID               : $app`n`n"
    $owner = @{ 8787 = 'ours'; 8795 = 'part'; 8796 = 'other' }
    $left = @(Get-HttpsLeftover -Port 8787 -Named $true -Text $two -Reserved $owner)
    Assert-Equal (($left | ForEach-Object { "$($_.Port) $($_.Thumbprint)" }) -join ',') "8795 $('EF' * 20)" 'not the port that the config names, not the port of another account, not another program'
    Assert-SetEqual @(Get-HttpsLeftover -Port 8787 -Named $false -Text $two -Reserved $owner | ForEach-Object Port) @(8787, 8795) 'a config that names no HTTPS: the saved port counts too'
    Assert-Equal @(Get-HttpsLeftover -Port 8787 -Named $false -Text $two -Reserved @{ 8787 = 'other'; 8795 = 'other'; 8796 = 'other' }).Count 0 'the parts of another account are never ours'
    Assert-SetEqual @(Get-HttpsLeftover -Port 8787 -Named $true -Text $two -Reserved @{} | ForEach-Object Port) @(8795, 8796) 'a binding with no reservation has no other owner'
    # Every other reservation for the port lets the account that it names listen behind the certificate.
    Assert-Equal @(Find-DashOtherReservation $reservations 8787).Count 0 'only our own address: nothing else'
    $wide = @"

URL Reservations:
-----------------

    Reserved URL            : http://+:80/Temporary_Listen_Addresses/
        User: \Everyone
            SDDL: D:(A;;GX;;;WD)

    Reserved URL            : https://+:8787/
        User: BUILTIN\Users
            SDDL: D:(A;;GX;;;BU)

    Reserved URL            : https://*:8787/
            SDDL: D:(A;;GX;;;BU)

    Reserved URL            : http://localhost:8787/
            SDDL: D:(A;;GX;;;WD)

    Reserved URL            : HTTPS://LOCALHOST:8787/sub/
            SDDL: D:(A;;GX;;;WD)

    Reserved URL            : https://localhost:8787/
            SDDL: D:(A;;GX;;;$sid)

    Reserved URL            : https://[2001:db8::1]:8788/
            SDDL: D:(A;;GX;;;WD)

    Reserved URL            : https://+:18787/
            SDDL: D:(A;;GX;;;WD)

"@
    Assert-SetEqual @(Find-DashOtherReservation $wide 8787) @('https://+:8787/', 'https://*:8787/', 'http://localhost:8787/', 'HTTPS://LOCALHOST:8787/sub/') 'wildcard hosts, plain http and a subpath'
    Assert-SetEqual @(Find-DashOtherReservation $wide 8788) @('https://[2001:db8::1]:8788/') 'an IPv6 host that is not the loopback address'
    Assert-Equal @(Find-DashOtherReservation $wide 8789).Count 0 'a port with none'
    Assert-SetEqual @(Find-DashOtherReservation "`nURL Reservations:`n-----------------`n" 8787) @('?') 'a list with no address at all was not read'
    Assert-SetEqual @(Find-DashBoundHash $bindings) @($thumb, ('CD' * 20)) 'all bound certificates'
    # Certificates of this feature that no port uses.
    $c1 = New-TestCert; $c2 = New-TestCert; $c3 = New-TestCert -Subject 'CN=localhost'
    Assert-SetEqual @(Select-HttpsStray @($c1.Thumbprint) @($c1, $c2, $c3) @($c2)) @($c2.Thumbprint) 'bound ones and those of other programs do not count'
    Assert-Equal @(Select-HttpsStray @() @() @()).Count 0 'empty stores'
    # The setting: only a JSON true or false.
    Assert-Equal (Get-HttpsSetting @{}) $false 'absent is off'; Assert-Equal (Get-HttpsSetting @{ https = $true }) $true 'on'; Assert-Equal (Get-HttpsSetting @{ https = $false }) $false 'off'
    foreach ($bad in 'true', 'false', 1, 0) {
        $msg = ''; try { [void](Get-HttpsSetting @{ https = $bad }) } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -like '*must be true or false*') "refused: $bad"
    }

    $good = New-TestCert
    Assert-True ($null -eq (Get-HttpsCertProblem $good)) "a certificate as setup makes it: $(Get-HttpsCertProblem $good)"
    $state = { param([hashtable]$Change)
        $a = @{ Thumbprint = $thumb; Bound = $thumb; Reserved = 'ours'; Cert = $good; Trusted = $true }
        foreach ($k in $Change.Keys) { $a[$k] = $Change[$k] }
        Resolve-HttpsState @a }
    Assert-Equal (& $state @{}) 'ok' 'all parts there'
    Assert-Equal (& $state @{ Bound = $thumb.ToLowerInvariant() }) 'ok' 'upper and lower case are the same hash'
    Assert-Equal (& $state @{ Bound = $null }) 'no-binding' 'no binding'
    Assert-Equal (& $state @{ Bound = 'other' }) 'other-binding' 'the binding of another program'
    Assert-Equal (& $state @{ Bound = 'CD' * 20 }) 'other-binding' 'another certificate on the port'
    Assert-Equal (& $state @{ Thumbprint = '' }) 'other-binding' 'no saved thumbprint'
    Assert-Equal (& $state @{ Cert = $null }) 'no-certificate' 'certificate gone'
    foreach ($bad in @{ Subject = 'CN=localhost' }, @{ Dns = 'localhost', 'example.com' }, @{ Dns = 'example.com' }, @{ Usage = '1.3.6.1.5.5.7.3.1', '1.3.6.1.5.5.7.3.2' }, @{ Ca = $true }) {
        Assert-Equal (& $state @{ Cert = (New-TestCert @bad) }) 'bad-certificate' "not as setup makes it: $($bad.Keys)"
    }
    Assert-Equal (& $state @{ Trusted = $false }) 'not-trusted' 'not in the trusted roots'
    Assert-Equal (& $state @{ Reserved = $null }) 'no-reservation' 'no reservation'
    Assert-Equal (& $state @{ Reserved = 'other' }) 'no-reservation' 'reserved for others too'
    Assert-Equal (& $state @{ Reserved = 'part' }) 'part-reservation' 'a setup of version 1.1.0: the loopback addresses are not reserved'
    Assert-Equal (& $state @{ Others = @('https://+:8787/') }) 'other-reservation' 'a wildcard reservation for the port'
    Assert-Equal (& $state @{ Others = @('?') }) 'other-reservation' 'the reservations could not be read'
    Assert-Equal (& $state @{ Others = @() }) 'ok' 'no other reservation'
    Assert-Equal (& $state @{ Cert = (New-TestCert -Days 20) }) 'expiring' '30 days ahead'
    Assert-Equal (& $state @{ Cert = (New-TestCert -Days 40) }) 'ok' 'more than 30 days left'
    Assert-Equal (& $state @{ Now = [datetime]::Now.AddYears(6) }) 'expired' 'too old'

    # The lines of Setup.ps1 -Check.
    $day = [datetime]::new(2031, 12, 22)
    $line = Get-HttpsCheckLine 'ok' 8787 $day; Assert-Equal $line.Level 'OK' 'ok'; Assert-Equal $line.Text 'HTTPS is on: the certificate for localhost is valid until 2031-12-22' 'ok text'
    $line = Get-HttpsCheckLine 'expiring' 8787 $day; Assert-Equal $line.Level 'OPTION' 'expiring'; Assert-True ($line.Text -like '*expires on 2031-12-22*-Https makes a new one*') $line.Text
    $line = Get-HttpsCheckLine 'expired' 8787 $day; Assert-Equal $line.Level 'MISSING' 'expired'; Assert-True ($line.Text -like '*expired on 2031-12-22*-Https makes a new one*') $line.Text
    foreach ($s in 'no-binding', 'other-binding', 'no-certificate', 'bad-certificate', 'not-trusted', 'no-reservation', 'part-reservation') {
        $line = Get-HttpsCheckLine $s 8787 $null
        Assert-True ($line.Level -eq 'MISSING' -and $line.Text -like 'HTTPS is on, but *The dashboard does not start. -Https repairs it.' -and $line.Text -notlike '*not known*') "$s : $($line.Text)"
    }
    $line = Get-HttpsCheckLine 'part-reservation' 8787 $day
    Assert-Equal $line.Text 'HTTPS is on, but not all of the addresses https://localhost:8787/, https://127.0.0.1:8787/ and https://[::1]:8787/ are reserved for your account, so another account could listen on the others (version 1.1.0 reserved only the first). The dashboard does not start. -Https repairs it.' 'the line for a setup of version 1.1.0'
    Assert-True ((Get-HttpsStateText 'no-reservation' 8787 $null) -like '*https://localhost:8787/, https://127.0.0.1:8787/ and https://`[::1`]:8787/ are not reserved*') 'all three are named'
    $line = Get-HttpsCheckLine 'other-reservation' 8787 $day 'https://+:8787/'
    Assert-True ($line.Level -eq 'MISSING' -and $line.Text -like '*another address reservation (https://+:8787/)*netsh http show urlacl*does not start*' -and $line.Text -notlike '*-Https repairs*') $line.Text
    Assert-True ((Get-HttpsCheckLine 'other-reservation' 8787 $day '?').Text -like '*could not be read*') 'a list that was not read'
    # The real questions to Windows need no rights. A port that nothing uses has no binding of the dashboard.
    $free = Get-FreePort
    Assert-True (@(Get-DashOtherReservation $free) -notcontains '?') 'the list of reservations can be read'
    Assert-Equal @(Get-DashOtherReservation $free).Count 0 'and has nothing for a free port'
    Assert-Equal (Get-HttpsState $free $thumb).State 'no-binding' 'a free port'
    Assert-True (Test-HttpsRemoved $free $thumb) 'nothing of this feature is there'
    foreach ($u in Get-DashUrl $free) { Assert-True ($null -eq (Get-DashReservation $u $sid)) "not reserved: $u" }
    Assert-True ($null -eq (Get-DashReserved $free $sid)) 'so the port has no owner'
    Assert-Equal @(Get-HttpsLeftover $free $false | Where-Object Port -EQ $free).Count 0 'and no binding of the dashboard'
}
Test-Case 'https: the address, the origin check and the config follow the setting' {
    Assert-Equal ([CcDash.Config]::FromJson('{"https": true}').Https) $true 'on'
    foreach ($off in '{}', '{"https": false}') { Assert-Equal ([CcDash.Config]::FromJson($off).Https) $false "off: $off" }
    # Not a boolean: refused, as the scripts refuse it. Else a script could check HTTPS and the server give plain HTTP.
    foreach ($bad in '{"https": "true"}', '{"https": "false"}', '{"https": 1}', '{"https": null}') {
        $msg = ''; try { [void][CcDash.Config]::FromJson($bad) } catch { $msg = $_.Exception.Message }
        Assert-True ($msg -like '*https must be true or false*') "refused: $bad ($msg)"
    }
    $e = New-TestEnv; $e.Cfg.Port = 8790
    $s = New-Store $e; $s.Load(); [void]$s.Scan()
    $srv = [CcDash.Server]::new($s, [CcDash.Analytics]::new($s))
    Assert-Equal $srv.BaseUrl 'http://localhost:8790/' 'plain HTTP by default'
    $e.Cfg.Https = $true
    Assert-Equal $srv.BaseUrl 'https://localhost:8790/' 'address'; Assert-Equal $srv.Origin 'https://localhost:8790' 'origin'
    Assert-True ($srv.Url -like 'https://localhost:8790/#t=*') 'sign-in link'
    foreach ($ok in '', 'https://localhost:8790', 'HTTPS://LOCALHOST:8790') { Assert-True ([CcDash.Server]::OriginOk($ok, $srv.Origin)) "allowed: '$ok'" }
    foreach ($bad in 'http://localhost:8790', 'https://localhost:8791', 'https://localhost', 'https://example.com', 'null', 'https://localhost:8790/') {
        Assert-True (-not [CcDash.Server]::OriginOk($bad, $srv.Origin)) "refused: $bad"
    }
    # With HTTPS the server also holds the two loopback addresses, so no other program has them. It serves the name only.
    Assert-Equal ([CcDash.Server]::LoopbackPrefixes(8790) -join ' ') 'https://127.0.0.1:8790/ https://[::1]:8790/' 'the addresses that are held'
    foreach ($ok in 'localhost:8790', 'LOCALHOST:8790') { Assert-True ([CcDash.Server]::HostOk($ok, 8790)) "host allowed: $ok" }
    foreach ($bad in '127.0.0.1:8790', '[::1]:8790', 'localhost', 'localhost:8791', 'example.com:8790', '', $null) {
        Assert-True (-not [CcDash.Server]::HostOk($bad, 8790)) "host refused (403): $bad"
    }
    $code = Get-Content -Raw (Join-Path $RepoRoot 'src\Server.cs')
    Assert-True ($code -match '(?s)_listener\.Start\(\);.{0,600}if \(_cfg\.Https\).{0,200}LoopbackPrefixes\(_cfg\.Port\)') 'held after the start, with HTTPS only'
    # The scripts build the same address.
    $open = Get-Content -Raw (Join-Path $RepoRoot 'tools\Open-Dashboard.ps1')
    Assert-True ($open -match '\$\{scheme\}://localhost:\$port/#t=\$token' -and $open -notmatch '"http://localhost') 'Open-Dashboard.ps1 follows the setting'
    Assert-True ($open -match '\$cfg\.https -is \[bool\]' -and $open -notmatch '\$cfg\.https -eq') 'and takes only a JSON true: "true" -eq $true is true in PowerShell'
    Assert-True ((Get-Content -Raw (Join-Path $RepoRoot 'tools\dev\Start-Demo.ps1')) -notmatch '(?i)https') 'the demo stays on plain HTTP'
}
Test-Case 'https: the dashboard does not start without the certificate binding, and names the repair command' {
    $dir = New-TempDir; $port = Get-FreePort
    $app = New-AppCopy @{ port = $port; https = $true; httpsThumbprint = ('AB' * 20) }
    $p = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser')
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(90000)) { Stop-Tree $p.Id; Fail 'the dashboard started' }
    $text = ($out.Result + $err.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' '
    Assert-True ($p.ExitCode -ne 0) "exit code: $text"
    Assert-True ($text -like "*HTTPS is on in config.local.json, but port $port has no certificate binding*does not start*Setup.ps1*-Https*") $text
    Assert-True ($text -notlike '*Dashboard on*') 'it never listened'
    Assert-True (-not (Test-Path (Join-Path $app 'data\token'))) 'no access token was made'
    # Another port than the saved one, and a setting that is not a boolean.
    $run = { param([string[]]$More)
        $q = Start-AppScript $app $dir (@('.\Start-Dashboard.ps1', '-NoBrowser') + $More)
        $o = $q.StandardOutput.ReadToEndAsync(); $e = $q.StandardError.ReadToEndAsync()
        if (-not $q.WaitForExit(90000)) { Stop-Tree $q.Id; Fail 'the dashboard started' }
        @{ code = $q.ExitCode; text = ($o.Result + $e.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' } }
    $port2 = Get-FreePort
    $r = & $run @('-Port', "$port2")
    Assert-True ($r.code -ne 0 -and $r.text -like "*port $port2 has no certificate binding*Setup.ps1*-Https -Port $port2*") "the repair command names the port: $($r.text)"
    [IO.File]::WriteAllText((Join-Path $app 'config.local.json'), "{ `"port`": $port, `"https`": `"true`" }", $Utf8)
    $r = & $run @()
    Assert-True ($r.code -ne 0 -and $r.text -like '*"https" in the config must be true or false*' -and $r.text -notlike '*Dashboard on*') "a string is refused: $($r.text)"
}
Test-Case 'https: without administrator rights setup prints the command and changes nothing, and uninstall cleans the config' {
    $dir = New-TempDir; $port = Get-FreePort; $app = New-AppCopy @{ port = $port }; $f = Join-Path $app 'config.local.json'; Set-NotElevated $app
    $token = Join-Path $app 'data\token'; [void][IO.Directory]::CreateDirectory((Split-Path $token)); [IO.File]::WriteAllText($token, 'made-up', $Utf8)
    $before = [IO.File]::ReadAllText($f)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*OPTION The dashboard uses plain HTTP*-Https*') $r.text
    $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*opened as administrator*`$port = $port `$sid = 'S-1-*New-SelfSignedCertificate*HTTPS was not set up*Setup.ps1 -Https again*") $r.text
    Assert-True ($r.text -like "*`$remove = `$false `$all = `$false *https://127.0.0.1:`$Port/*") "the printed command leaves other ports alone, and its text has the loopback addresses: $($r.text)"
    # A config that names no HTTPS: uninstall removes no HTTPS part and asks for no rights. What it finds, it only reports.
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
    Assert-True ($r.text -like '*Done.*' -and $r.text -notlike '*opened as administrator*' -and $r.text -notlike '*New-SelfSignedCertificate*' -and $r.text -notlike '*Removed the HTTPS certificate*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
    # The switch for those parts is explicit, and works only with -Uninstall or -Https. The test with stand-in lists covers -Uninstall.
    $r = Invoke-Setup $app $dir @('-RemoveHttpsLeftovers'); Assert-True ($r.code -eq 1 -and $r.text -like '*-RemoveHttpsLeftovers works only with -Uninstall or -Https*') $r.text
    $r = Invoke-Setup $app $dir @('-Https', '-RemoveHttpsLeftovers'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*`$remove = `$false `$all = `$true *HTTPS was not set up*") $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
    Assert-True (Test-Path $token) 'the access token stays: nothing was switched'
    # HTTPS on in the config, and no part of it on the computer.
    $on = @{ port = $port; https = $true; httpsThumbprint = ('AB' * 20); weeklyBudgetUsd = 12.5 } | ConvertTo-Json
    [IO.File]::WriteAllText($f, $on, $Utf8)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*MISSING HTTPS is on, but port $port has no certificate binding*-Https repairs it*") $r.text
    # A new port needs the certificate there first.
    $port2 = Get-FreePort
    $r = Invoke-Setup $app $dir @('-Port', "$port2"); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*`$port = $port2 *`$oldPort = $port *so the port was not changed*Setup.ps1 -Https -Port $port2 again*") $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $on 'the port is not saved'
    # A repair that fails does not say "stays on plain HTTP": the config still has HTTPS on.
    $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*HTTPS was not repaired*still on in the config*does not start*Setup.ps1 -Https again*' -and $r.text -notlike '*stays on plain HTTP*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $on 'the config is unchanged'
    Assert-True (Test-Path $token) 'no new certificate, so the access token stays'
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
    Assert-True ($r.text -like "*Removed the HTTPS certificate*reservations of https://localhost:$port/, https://127.0.0.1:$port/ and https://``[::1``]:$port/*plain HTTP again*") $r.text
    $c = Get-Content -Raw $f | ConvertFrom-Json
    Assert-SetEqual $c.PSObject.Properties.Name @('port', 'weeklyBudgetUsd') 'only the HTTPS keys are gone'
    # -Https with a new port, from plain HTTP: the port is saved, and the hint keeps -Https.
    $port3 = Get-FreePort
    $r = Invoke-Setup $app $dir @('-Https', '-Port', "$port3"); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*`$port = $port3 *`$oldPort = 0 *HTTPS was not set up*stays on plain HTTP*Setup.ps1 -Https -Port $port3 again*") $r.text
    $c = Get-Content -Raw $f | ConvertFrom-Json
    Assert-Equal $c.port $port3 'the port is saved'; Assert-True ($c.PSObject.Properties.Name -notcontains 'https') 'HTTPS is not on'
    # A value that is not true or false is refused; the check goes on and says so.
    [IO.File]::WriteAllText($f, "{ `"port`": $port3, `"https`": `"true`" }", $Utf8)
    $r = Invoke-Setup $app $dir @('-Https'); Assert-True ($r.code -eq 1 -and $r.text -like '*"https" in the config must be true or false*') $r.text
    $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.text -like '*WARNING: "https" in the config must be true or false*MISSING HTTPS is on, but*') $r.text
    [IO.File]::WriteAllText($f, "{ `"port`": $port3 }", $Utf8)
    # The text that runs as administrator comes from a file in this folder: not while another account can change it.
    Add-Access $app 'S-1-5-11' 'Modify'
    $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*-Https was not started*tools\lib\Https.ps1*-ProtectFolder first*does not undo a change*read the command*' -and $r.text -notlike '*New-SelfSignedCertificate*') $r.text
    $r = Invoke-Setup $app $dir @('-Https', '-ProtectFolder'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*Only you, SYSTEM*New-SelfSignedCertificate*HTTPS was not set up*') "with the folder closed first, setup goes on: $($r.text)"
}
Test-Case 'https: check and uninstall name every part that is there, from stand-in lists' {
    $port, $moved, $left, $theirs = Get-FreePort 4
    $dir = New-TempDir; $app = New-AppCopy @{ port = $port }; $f = Join-Path $app 'config.local.json'; Set-NotElevated $app
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $other = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $cert = New-TestCert; $cert2 = New-TestCert; $saved = $cert.Thumbprint; $second = $cert2.Thumbprint
    $all = { param([int]$P, [string]$Sid) (Get-DashUrl $P | ForEach-Object { Get-ReservationText $_ $Sid }) -join '' }
    $has = { param($R, [string[]]$Parts) foreach ($x in $Parts) { Assert-True $R.text.Contains($x) "has '$x': $($R.text)" } }
    $not = { param($R, [string[]]$Parts) foreach ($x in $Parts) { Assert-True (-not $R.text.Contains($x)) "does not have '$x': $($R.text)" } }
    $quiet = { param($R) Assert-True ($R.text -notmatch "\b$theirs\b") "nothing about the port of another account: $($R.text)" }
    $wide = "`$remove = `$true `$all = `$true"; $narrow = "`$remove = `$true `$all = `$false"; $full = 'That command is a full uninstall'

    # Nothing there.
    Set-HttpsStandIn $app '' ''
    $r = Invoke-Setup $app $dir @('-Check'); & $has $r 'OPTION The dashboard uses plain HTTP'; & $not $r 'Reserved for your account', 'HTTPS parts', $full
    $r = Invoke-Setup $app $dir @('-Uninstall', '-RemoveHttpsLeftovers'); & $has $r 'No HTTPS parts of the dashboard are left'; & $not $r $wide, 'Not removed'

    # A setup that was stopped after the reservations: nothing is bound, and the config names no HTTPS.
    $before = [IO.File]::ReadAllText($f)
    Set-HttpsStandIn $app '' (& $all $port $me)
    $r = Invoke-Setup $app $dir @('-Check')
    & $has $r "OPTION Reserved for your account, but port $port has no certificate of the dashboard: https://localhost:$port/, https://127.0.0.1:$port/, https://[::1]:$port/.", '-Uninstall -RemoveHttpsLeftovers', $full, 'OPTION The dashboard uses plain HTTP'
    $r = Invoke-Setup $app $dir @('-Uninstall')
    & $has $r "Not removed, because the config of this folder does not name it: the reservation for your account of https://localhost:$port/, https://127.0.0.1:$port/, https://[::1]:$port/.", $full, 'on all ports'
    & $not $r $wide, $narrow
    $r = Invoke-Setup $app $dir @('-Uninstall', '-RemoveHttpsLeftovers'); Assert-Equal $r.code 1 $r.text
    & $has $r 'HTTPS parts are still on this computer: the reservation for your account', $wide, 'Setup.ps1 -Uninstall -RemoveHttpsLeftovers again'
    & $not $r 'No HTTPS parts of the dashboard are left', 'stays on HTTPS'
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
    # The same reservations for another account are not ours to report.
    Set-HttpsStandIn $app '' (& $all $port $other)
    $r = Invoke-Setup $app $dir @('-Check'); & $not $r 'Reserved for your account'
    $r = Invoke-Setup $app $dir @('-Uninstall'); & $not $r 'Not removed'

    # All parts there, but not in the config; and one certificate that no port uses.
    Set-HttpsStandIn $app (Get-BindingText $port $saved) (& $all $port $me) @($cert, $cert2)
    $r = Invoke-Setup $app $dir @('-Check')
    & $has $r "OPTION Port $port has the dashboard's HTTPS certificate, but HTTPS is not on in the config of this folder", $full, "OPTION 1 certificate(s) 'CN=Coding Buddy Dashboard localhost' that no port uses"
    $r = Invoke-Setup $app $dir @('-Uninstall'); & $has $r "a certificate binding of the dashboard on port $port, with its reservations, and 1 certificate(s)"; & $not $r $wide, $narrow, 'the reservation for your account'
    Set-HttpsStandIn $app (Get-BindingText $port $saved) (& $all $port $other) @($cert)
    $r = Invoke-Setup $app $dir @('-Check'); & $has $r "OPTION Port $port has the HTTPS certificate of a dashboard of another account"

    # The config names the saved certificate. It is bound to another port (the port was changed by hand), another port
    # has another certificate of the dashboard (a leftover), and a third belongs to another account.
    $on = @{ port = $port; https = $true; httpsThumbprint = $saved } | ConvertTo-Json
    [IO.File]::WriteAllText($f, $on, $Utf8)
    Set-HttpsStandIn $app ((Get-BindingText $moved $saved) + (Get-BindingText $left $second) + (Get-BindingText $theirs ('EF' * 20))) ((& $all $moved $me) + (& $all $left $me) + (& $all $theirs $other)) @($cert, $cert2)
    $r = Invoke-Setup $app $dir @('-Check'); Assert-Equal $r.code 1 'not complete'
    & $has $r "MISSING HTTPS is on, but port $port has no certificate binding", "OPTION Port $moved still has the saved HTTPS certificate", "OPTION Port $left has HTTPS parts of the dashboard that the config of this folder does not name"; & $quiet $r
    $r = Invoke-Setup $app $dir @('-Uninstall')
    & $has $r $narrow, "on port $moved, with its certificate and reservations", 'stays on HTTPS', "Not removed, because the config of this folder does not name it: a certificate binding of the dashboard on port $left"; & $not $r 'Removed the HTTPS certificate'; & $quiet $r
    Assert-Equal ([IO.File]::ReadAllText($f)) $on 'the config still names the parts'
    $r = Invoke-Setup $app $dir @('-Uninstall', '-RemoveHttpsLeftovers'); & $has $r $wide, "on port $moved, $left, with its certificate and reservations"; & $not $r 'Not removed'; & $quiet $r

    # One of the three addresses is another account's: the binding and the certificate stay, and uninstall says so.
    Set-HttpsStandIn $app (Get-BindingText $port $saved) (Get-ReservationText "https://127.0.0.1:$port/" $other) @($cert)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
    & $has $r "Not removed: the certificate binding of port $port (certificate $saved), and the certificate $saved in the computer's certificate stores."; & $not $r 'Removed the HTTPS certificate', $narrow
    $c = Get-Content -Raw $f | ConvertFrom-Json; Assert-Equal $c.https $false 'plain HTTP'; Assert-Equal $c.httpsThumbprint $saved 'the thumbprint stays, for a later uninstall'
    # That reservation is gone: the same command now removes the parts, and then cleans the config.
    Set-HttpsStandIn $app (Get-BindingText $port $saved) '' @($cert)
    $r = Invoke-Setup $app $dir @('-Uninstall'); & $has $r $narrow, "HTTPS parts are still on this computer: the certificate binding of port $port"; & $not $r 'stays on HTTPS'
    Set-HttpsStandIn $app '' ''
    $r = Invoke-Setup $app $dir @('-Uninstall'); & $has $r 'Removed the HTTPS certificate'
    Assert-SetEqual (Get-Content -Raw $f | ConvertFrom-Json).PSObject.Properties.Name @('port') 'nothing of HTTPS in the config'
}
Test-Case 'setup: uninstall removes the HTTPS parts also when settings.json or config.local.json has comments' {
    # Nothing of HTTPS is on the computer (stand-in lists), so uninstall only cleans the config and never asks for rights.
    $app = New-AppCopy; $dir = New-TempDir; $f = Join-Path $app 'config.local.json'; $settings = Join-Path $dir 'settings.json'
    Set-HttpsStandIn $app '' ''
    $port = Get-FreePort; $thumb = 'AB' * 20; $on = @{ port = $port; https = $true; httpsThumbprint = $thumb } | ConvertTo-Json
    $ours = "{ // mine`n `"statusLine`": { `"type`": `"command`", `"command`": `"pwsh -NoProfile -File \`"$((Join-Path $app 'tools\statusline.ps1').Replace('\', '/'))\`"`" },`n}"
    [IO.File]::WriteAllText($f, $on, $Utf8); [IO.File]::WriteAllText($settings, $ours, $Utf8)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*not plain JSON*Delete the "statusLine" entry by hand*Removed the HTTPS certificate*Not done: the status line entry.*') $r.text
    Assert-SetEqual (Get-Content -Raw $f | ConvertFrom-Json).PSObject.Properties.Name @('port') 'HTTPS is off in the config'
    Assert-Equal ([IO.File]::ReadAllText($settings)) $ours 'settings.json is unchanged'
    # Comments, and no entry of ours: nothing is left to do.
    foreach ($text in "{ // mine`n}", "{ `"statusLine`": { `"command`": `"my-line`" }, }") {
        [IO.File]::WriteAllText($settings, $text, $Utf8)
        $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-True ($r.code -eq 0 -and $r.text -like '*Done.*') "$text : $($r.text)"
    }
    # A file that is no JSON at all can hold the entry.
    [IO.File]::WriteAllText($settings, '{ "statusLine": ', $Utf8)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-True ($r.code -eq 1 -and $r.text -like '*Not done: the status line entry.*') $r.text
    Remove-Item -LiteralPath $settings
    # A comment in config.local.json: only the value of "https" changes, so the dashboard starts again and the comment stays.
    [IO.File]::WriteAllText($f, "{ // mine`n  `"port`": $port,`n  `"https`": true,`n  `"httpsThumbprint`": `"$thumb`",`n}", $Utf8)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
    Assert-True ($r.text -like '*Removed the HTTPS certificate*' -and $r.text -notlike '*were not removed*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) "{ // mine`n  `"port`": $port,`n  `"https`": false,`n  `"httpsThumbprint`": `"$thumb`",`n}" 'one value changed'
    # Not clear which text is the setting: the file stays, and the message says what to delete.
    $text = "{ // `"https`": true was my idea`n  `"port`": $port, `"https`": true }"
    [IO.File]::WriteAllText($f, $text, $Utf8)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*HTTPS parts are removed*config.local.json*Delete "https" and "httpsThumbprint" from it by hand*Not done: the HTTPS setting in config.local.json.*' -and $r.text -notlike '*were not removed*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $text 'unchanged'
}
Test-Case 'setup: uninstall goes on when a task cannot be removed' {
    $app = New-AppCopy; $dir = New-TempDir; $settings = Join-Path $dir 'settings.json'
    $r = Invoke-Setup $app $dir @('-StatusLine'); Assert-Equal $r.code 0 $r.text
    [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Instance.ps1'), "`nfunction Get-ScheduledTask { @{ Actions = @(@{ Arguments = '-File `"$(Join-Path $app 'Start-Dashboard.ps1')`" -File `"$(Join-Path $app 'tools\Update-PlanReading.ps1')`"' }) } }`n")
    foreach ($n in 'Register-StartupTask', 'Register-PlanReadingTask') { [IO.File]::WriteAllText((Join-Path $app "tools\$n.ps1"), "throw 'made-up reason $n'", $Utf8) }
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*made-up reason Register-PlanReadingTask*made-up reason Register-StartupTask*Removed the status line entry*Not done: the task *plan reading*the task *') $r.text
    Assert-Equal ([IO.File]::ReadAllText($settings).Trim()) '{}' 'the status line entry is gone'
}
Test-Case 'setup: uninstall with a port that is not a usable number removes only the parts of the saved certificate' {
    # Another copy of the dashboard under this account uses the default port. The config of this folder has a damaged port.
    $dir = New-TempDir; $app = New-AppCopy; $f = Join-Path $app 'config.local.json'; Set-NotElevated $app
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; $port = Get-FreePort
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $mine = 'AB' * 20; $theirs = 'CD' * 20
    $all = { param([int]$P) (Get-DashUrl $P | ForEach-Object { Get-ReservationText $_ $me }) -join '' }
    [IO.File]::WriteAllText($f, (@{ port = 'auto'; https = $true; httpsThumbprint = $mine } | ConvertTo-Json), $Utf8)
    $before = [IO.File]::ReadAllText($f)
    # The saved certificate is bound nowhere: no way to tell which port was meant.
    Set-HttpsStandIn $app (Get-BindingText 8787 $theirs) (& $all 8787)
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*"port" in *Not done: the HTTPS parts.*' -and $r.text -notlike '*$remove = $true*' -and $r.text -notlike '*Removed the HTTPS*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config still names the parts'
    # It is bound to a port: that one is meant.
    Set-HttpsStandIn $app ((Get-BindingText 8787 $theirs) + (Get-BindingText $port $mine)) ((& $all 8787) + (& $all $port))
    $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like "*`$port = $port *`$remove = `$true*" -and $r.text -notlike '*$port = 8787 *') $r.text
}
Test-Case 'setup: with switches, HTTPS that is on and cannot be repaired does not stop the other steps' {
    $port, $new = Get-FreePort 2; $thumb = 'AB' * 20
    foreach ($extra in @(), @('-Port', "$new")) {
        $app = New-AppCopy @{ port = $port; https = $true; httpsThumbprint = $thumb }; $dir = New-TempDir; $f = Join-Path $app 'config.local.json'
        Set-NotElevated $app; Set-HttpsStandIn $app '' ''; $before = [IO.File]::ReadAllText($f)
        $r = Invoke-Setup $app $dir (@('-Https', '-StatusLine') + $extra); Assert-Equal $r.code 1 "$extra $($r.text)"
        Assert-True ($r.text -like '*$sid = *Added the status line*Not done: HTTPS.*') "$extra $($r.text)"
        Assert-True (Test-Path -LiteralPath (Join-Path $dir 'settings.json')) 'the status line is set'
        Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
    }
}
Test-Case 'setup: HTTPS parts on another port that stay are named, and the exit code is 1' {
    $port, $old = Get-FreePort 2; $cert = New-TestCert; $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $all = { param([int]$P) (Get-DashUrl $P | ForEach-Object { Get-ReservationText $_ $me }) -join '' }
    foreach ($x in @($cert.Thumbprint, @('-Https')), @(('CD' * 20), @('-Https', '-RemoveHttpsLeftovers'))) {
        $app = New-AppCopy @{ port = $port; https = $true; httpsThumbprint = $cert.Thumbprint }; Set-NotElevated $app
        Set-HttpsStandIn $app ((Get-BindingText $port $cert.Thumbprint) + (Get-BindingText $old $x[0])) ((& $all $port) + (& $all $old)) @($cert)
        [IO.File]::AppendAllText((Join-Path $app 'tools\lib\Https.ps1'), "`nfunction Get-HttpsState { @{ State = 'ok' } }`n", $Utf8)
        $r = Invoke-Setup $app (New-TempDir) $x[1]; Assert-Equal $r.code 1 $r.text
        Assert-True ($r.text -like "*on port $old*`$sid = *Not done: the HTTPS parts on other ports.*") $r.text
    }
}
Test-Case 'https: a port that cannot be used is refused before the step as administrator, with the reason' {
    # Refused before anything is asked of Windows. Without the rights in any case, so a broken check changes nothing either.
    $dir = New-TempDir; $port = Get-FreePort; $app = New-AppCopy @{ port = $port }; Set-NotElevated $app; $f = Join-Path $app 'config.local.json'
    $before = [IO.File]::ReadAllText($f); $other = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
    foreach ($x in @((Get-ReservationText "https://localhost:$port/" $other), '', 'is reserved for another account'),
        @((Get-ReservationText "https://+:$port/" $other), '', "has another address reservation: https://+:$port/"),
        @('', (Get-BindingText $port ('CD' * 20) '{11111111-2222-3333-4444-555555555555}'), 'has a certificate binding of another program')) {
        Set-HttpsStandIn $app $x[1] $x[0]
        $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 1 $r.text
        Assert-True ($r.text.Contains($x[2]) -and $r.text -like '*Choose another port*' -and $r.text -notlike '*New-SelfSignedCertificate*' -and $r.text -notlike '*opened as administrator*') $r.text
        Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
    }
}
Test-Case 'startup task: with HTTPS not complete, -Restart and -Start start nothing and say what to do' {
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $port = Get-FreePort; $cert = New-TestCert; $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $app = New-AppCopy @{ port = $port; https = $true; httpsThumbprint = $cert.Thumbprint }; $f = Join-Path $app 'config.local.json'
    $task = "ccdash-test-$([guid]::NewGuid().ToString('N'))"
    $run = { param([string]$Switch)
        $out = (pwsh -NoProfile -File (Join-Path $app 'tools\Register-StartupTask.ps1') $Switch -TaskName $task *>&1 | Out-String) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' '
        @{ code = $LASTEXITCODE; text = $out } }
    try {
        # As version 1.1.0 left it: only the name is reserved.
        Set-HttpsStandIn $app (Get-BindingText $port $cert.Thumbprint) (Get-ReservationText "https://localhost:$port/" $me) @($cert)
        $check = (Invoke-Setup $app (New-TempDir) @('-Check')).text
        foreach ($switch in '-Restart', '-Start') {
            $r = & $run $switch; Assert-Equal $r.code 1 "$switch : $($r.text)"
            Assert-True ($r.text -like '*HTTPS is on, but not all of the addresses*To repair it, run: pwsh -File .\Setup.ps1 -Https *' -and $r.text -notlike '*Started the task*' -and $r.text -notlike '*Registered*') "$switch : $($r.text)"
            Assert-True $check.Contains(($r.text -split ' To repair it')[0].Trim()) "the same text as -Check: $($r.text)"
        }
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue)) 'no task was made'
        Assert-True (-not (Test-Path (Join-Path $app 'data'))) 'and no dashboard ran'
        $r = & $run '-Stop'; Assert-True ($r.code -eq 0 -and $r.text -like '*was not running*') "-Stop does not look at HTTPS: $($r.text)"
        # Setup stops there too, and does not wait for a dashboard that cannot come.
        $r = Invoke-Setup $app (New-TempDir) @('-StartAtLogon', '-NoBrowser'); Assert-Equal $r.code 1 $r.text
        Assert-True ($r.text -like '*not all of the addresses*To repair it*' -and $r.text -notlike '*does not answer*') $r.text
        # Another reservation: -Https would refuse, so it is not named as the repair.
        Set-HttpsStandIn $app (Get-BindingText $port $cert.Thumbprint) (((Get-DashUrl $port | ForEach-Object { Get-ReservationText $_ $me }) -join '') + (Get-ReservationText "https://+:$port/" 'WD')) @($cert)
        $r = & $run '-Restart'; Assert-True ($r.code -eq 1 -and $r.text -like '*another address reservation*Choose another port*' -and $r.text -notlike '*To repair it*') $r.text
        # Complete parts, and HTTPS off: it goes on, to the message about the task that is not there.
        Set-HttpsStandIn $app (Get-BindingText $port $cert.Thumbprint) ((Get-DashUrl $port | ForEach-Object { Get-ReservationText $_ $me }) -join '') @($cert)
        $r = & $run '-Restart'; Assert-True ($r.text -like '*No task named*') "complete: $($r.text)"
        [IO.File]::WriteAllText($f, "{ `"port`": $port }", $Utf8); Set-HttpsStandIn $app '' ''
        $r = & $run '-Restart'; Assert-True ($r.text -like '*No task named*') "HTTPS off: $($r.text)"
        # A value that the dashboard refuses.
        [IO.File]::WriteAllText($f, "{ `"port`": $port, `"https`": `"true`" }", $Utf8)
        $r = & $run '-Restart'; Assert-True ($r.code -eq 1 -and $r.text -like '*must be true or false*') $r.text
    }
    finally {
        foreach ($n in $task, 'ccdash-test-none') { Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue }
    }
}
Test-Case 'https: the folder check also holds when the test process has administrator rights' {
    # Refused before anything is asked of Windows, so this changes nothing on any computer.
    $dir = New-TempDir; $app = New-AppCopy @{ port = (Get-FreePort) }; $f = Join-Path $app 'config.local.json'
    $before = [IO.File]::ReadAllText($f)
    Add-Access $app 'S-1-5-11' 'Modify'
    $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 1 $r.text
    Assert-True ($r.text -like '*-Https was not started*-ProtectFolder first*') $r.text
    Assert-Equal ([IO.File]::ReadAllText($f)) $before 'the config is unchanged'
}
Test-Case 'https: end to end with administrator rights: setup, the dashboard over HTTPS, and uninstall' {
    # The one test that changes the computer: a trusted root certificate, a certificate binding and an address
    # reservation, which a killed run leaves behind. So it runs only when it is asked for (CONTRIBUTING.md).
    if ($env:CBD_TEST_HTTPS -ne '1') { Skip-Test 'changes the computer: set CBD_TEST_HTTPS=1 in an elevated PowerShell to run it' }
    if (-not (Test-Elevated)) { Skip-Test 'needs administrator rights' }
    . (Join-Path $RepoRoot 'tools\lib\Https.ps1')
    $dir = New-TempDir; $port = Get-FreePort; $port2 = Get-FreePort; $app = New-AppCopy @{ port = $port }; $f = Join-Path $app 'config.local.json'
    if ($port2 -eq $port) { $port2 = Get-FreePort }
    $port1 = $port; $port3 = Get-FreePort
    while ($port3 -in $port1, $port2) { $port3 = Get-FreePort }
    $netsh = Join-Path ([Environment]::SystemDirectory) 'netsh.exe'
    $start = {
        $q = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser')
        $o = $q.StandardOutput.ReadToEndAsync(); $e = $q.StandardError.ReadToEndAsync()
        if (-not $q.WaitForExit(90000)) { Stop-Tree $q.Id; Fail 'the dashboard started' }
        @{ code = $q.ExitCode; text = ($o.Result + $e.Result) -replace '\x1b\[[0-9;]*m' -replace '[\s|]+', ' ' } }
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $index = [IO.File]::ReadAllText((Join-Path $app 'www\index.html'))
    $token = Join-Path $app 'data\token'; [void][IO.Directory]::CreateDirectory((Split-Path $token)); [IO.File]::WriteAllText($token, 'made-up', $Utf8)
    $thumb = ''; $p = $null
    try {
        $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 0 $r.text
        Assert-True ($r.text -like "*HTTPS is on: the dashboard's address is https://localhost:$port/ now*") $r.text
        $c = Get-Content -Raw $f | ConvertFrom-Json
        Assert-Equal $c.https $true 'saved'; $thumb = "$($c.httpsThumbprint)"
        Assert-True ($thumb -match '\A[0-9A-F]{40}\z') 'the thumbprint is saved'
        Assert-True (-not (Test-Path $token)) 'the switch removes the old access token'
        Assert-Equal (Get-HttpsState $port $thumb).State 'ok' 'certificate, trust, binding and reservation'
        $cert = Get-HttpsCert 'My' $thumb
        Assert-True ($cert.NotAfter -gt [datetime]::Now.AddYears(4) -and $cert.NotAfter -lt [datetime]::Now.AddYears(6)) "about five years: $($cert.NotAfter)"
        $r = Invoke-Setup $app $dir @('-Https'); Assert-True ($r.code -eq 0 -and $r.text -like '*HTTPS is set up already*') $r.text
        Assert-Equal "$((Get-Content -Raw $f | ConvertFrom-Json).httpsThumbprint)" $thumb 'a second run keeps the certificate'
        foreach ($u in Get-DashUrl $port) { Assert-Equal (Get-DashReservation $u $sid) 'ours' "reserved for this account: $u" }
        Assert-Equal @(Get-DashOtherReservation $port).Count 0 'and they do not count as other reservations'

        # As version 1.1.0 left it: only the name is reserved. The check names it, the dashboard does not start, -Https repairs it.
        foreach ($u in @(Get-DashUrl $port)[1, 2]) { & $netsh http delete urlacl "url=$u" | Out-Null }
        Assert-Equal (Get-HttpsState $port $thumb).State 'part-reservation' 'only one of the three addresses is reserved'
        $r = Invoke-Setup $app $dir @('-Check'); Assert-True ($r.code -eq 1 -and $r.text -like '*MISSING HTTPS is on, but not all of the addresses*-Https repairs it*') $r.text
        $r = & $start; Assert-True ($r.code -ne 0 -and $r.text -like '*not all of the addresses*does not start*To repair it, run:*Setup.ps1*-Https*' -and $r.text -notlike '*Dashboard on*') $r.text
        $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 0 $r.text
        $thumb = "$((Get-Content -Raw $f | ConvertFrom-Json).httpsThumbprint)"
        Assert-Equal (Get-HttpsState $port $thumb).State 'ok' 'repaired'
        foreach ($u in Get-DashUrl $port) { Assert-Equal (Get-DashReservation $u $sid) 'ours' "reserved again: $u" }

        # A second copy of the dashboard on the same port, whose config names no HTTPS: its uninstall only reports.
        $app2 = New-AppCopy @{ port = $port }
        $r = Invoke-Setup $app2 $dir @('-Check'); Assert-True ($r.text -like "*Port $port has the dashboard's HTTPS certificate, but HTTPS is not on in the config of this folder*-Uninstall -RemoveHttpsLeftovers*") $r.text
        $r = Invoke-Setup $app2 $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
        Assert-True ($r.text -like "*Not removed, because the config of this folder does not name it: a certificate binding of the dashboard on port *$port*-Uninstall -RemoveHttpsLeftovers*" -and $r.text -notlike '*Removed the HTTPS certificate*') $r.text
        Assert-Equal (Get-HttpsState $port $thumb).State 'ok' 'the parts of the first copy are all there'

        # A new port: the parts move, with a new certificate and so a new access token.
        $first = $thumb; $old = $port
        [IO.File]::WriteAllText($token, 'made-up', $Utf8)
        $r = Invoke-Setup $app $dir @('-Port', "$port2"); Assert-Equal $r.code 0 $r.text
        $c = Get-Content -Raw $f | ConvertFrom-Json
        Assert-Equal $c.port $port2 'the new port is saved'; $thumb = "$($c.httpsThumbprint)"; $port = $port2
        Assert-True ($thumb -match '\A[0-9A-F]{40}\z' -and $thumb -ne $first) 'a new certificate'
        Assert-Equal (Get-HttpsState $port $thumb).State 'ok' 'all parts on the new port'
        Assert-True (Test-HttpsRemoved $old $first) 'nothing is left on the old port'
        foreach ($u in Get-DashUrl $old) { Assert-True ($null -eq (Get-DashReservation $u $sid)) "no reservation on the old port: $u" }
        foreach ($u in Get-DashUrl $port) { Assert-Equal (Get-DashReservation $u $sid) 'ours' "reserved on the new port: $u" }
        Assert-True (-not (Test-Path $token)) 'a new certificate removes the old access token'
        Assert-Equal @(Get-HttpsStrayCert | Where-Object { $_ -in $first, $thumb }).Count 0 'no certificate without a port'

        # A port that was changed by hand in the config: the old port keeps its parts, and only the saved certificate
        # names it. -Https makes the parts for the new port and removes those.
        $c = Get-Content -Raw $f | ConvertFrom-Json; $c.port = $port3; [IO.File]::WriteAllText($f, ($c | ConvertTo-Json), $Utf8)
        $r = Invoke-Setup $app $dir @('-Check')
        Assert-True ($r.text -like "*MISSING HTTPS is on, but port $port3 has no certificate binding*Port $port2 still has the saved HTTPS certificate*") $r.text
        $r = Invoke-Setup $app $dir @('-Https'); Assert-Equal $r.code 0 $r.text
        $second = $thumb; $thumb = "$((Get-Content -Raw $f | ConvertFrom-Json).httpsThumbprint)"; $port = $port3
        Assert-True ($thumb -match '\A[0-9A-F]{40}\z' -and $thumb -ne $second) 'a new certificate for the new port'
        Assert-Equal (Get-HttpsState $port $thumb).State 'ok' 'all parts on the port of the config'
        Assert-True (Test-HttpsRemoved $port2 $second) 'nothing is left on the port that the config named before'
        foreach ($u in Get-DashUrl $port2) { Assert-True ($null -eq (Get-DashReservation $u $sid)) "no reservation there: $u" }

        $p = Start-AppScript $app $dir @('.\Start-Dashboard.ps1', '-NoBrowser'); $out = $p.StandardOutput.ReadToEndAsync()
        for ($n = 0; $n -lt 30; $n++) { $r = Invoke-Setup $app $dir @('-Check'); if ($r.text -like '*OK The dashboard runs: https*') { break } }
        Assert-True ($r.text -like "*OK The dashboard runs: https://localhost:$port/*OK HTTPS is on: the certificate for localhost is valid until*") $r.text
        # The usual certificate check of Windows, with nothing turned off.
        Assert-Equal (Invoke-WebRequest "https://localhost:$port/" -TimeoutSec 10).Content $index 'the page over HTTPS'
        $plain = try { (Invoke-WebRequest "http://localhost:$port/" -TimeoutSec 10).Content } catch { '' }
        Assert-True ($plain -cne $index) 'plain HTTP on the port is not the dashboard'
        # The loopback addresses are held, and never served: the certificate is not for them, and the host check of the
        # dashboard answers 403. No answer, or a 400 of http.sys, means that the dashboard does not hold the address.
        # Only a computer without IPv6 may give no answer for [::1].
        foreach ($u in @(Get-DashUrl $port)[1, 2]) {
            $ip = try { Invoke-WebRequest $u -TimeoutSec 10 -SkipCertificateCheck -SkipHttpErrorCheck } catch { $null }
            if (-not $ip -and $u -like '*::1*' -and -not [Net.Sockets.Socket]::OSSupportsIPv6) { continue }
            Assert-True ($null -ne $ip) "the dashboard answers on $u"
            Assert-Equal "$([int]$ip.StatusCode) $($ip.Content)" '403 Forbidden' "the refusal of the dashboard: $u"
        }
        Stop-Tree $p.Id; $p.WaitForExit(10000) | Out-Null; $p = $null
        Assert-True ($out.Result -like "*Dashboard on https://localhost:$port/*") 'the dashboard names its address'

        # Only on GitHub's throwaway runner: the explicit switch removes the parts that a config does not name, on every
        # port. On a developer's computer that would also remove the HTTPS of the dashboard that is set up there.
        if ($env:GITHUB_ACTIONS -eq 'true') {
            $r = Invoke-Setup $app2 $dir @('-Uninstall', '-RemoveHttpsLeftovers'); Assert-Equal $r.code 0 $r.text
            Assert-True ($r.text -like '*No HTTPS parts of the dashboard are left*') $r.text
            Assert-True ($null -eq (Get-HttpsBoundThumbprint $port)) 'the binding that no config of that copy named is gone'
        }
        $r = Invoke-Setup $app $dir @('-Uninstall'); Assert-Equal $r.code 0 $r.text
        Assert-True ($r.text -like '*Removed the HTTPS certificate*') $r.text
        Assert-True (Test-HttpsRemoved $port $thumb) 'no binding, reservation or certificate is left'
        foreach ($x in $port1, $port2, $port3) { foreach ($u in Get-DashUrl $x) { Assert-True ($null -eq (Get-DashReservation $u $sid)) "uninstall leaves no reservation: $u" } }
        Assert-Equal @(Get-HttpsLeftover 0 $false | Where-Object Port -In $port1, $port2, $port3).Count 0 'and no binding'
        Assert-True ($null -eq (Get-HttpsCert 'My' $thumb) -and $null -eq (Get-HttpsCert 'Root' $thumb)) 'both stores'
        Assert-SetEqual (Get-Content -Raw $f | ConvertFrom-Json).PSObject.Properties.Name @('port') 'the config is back on plain HTTP'
    }
    finally {
        if ($p) { Stop-Tree $p.Id }
        # Also when an assertion failed half way: remove what is there on the three ports, found by the port and the saved
        # or bound certificate.
        foreach ($x in $port1, $port2, $port3) {
            try {
                $t = if ($thumb) { $thumb } else { "$(Get-HttpsBoundThumbprint $x)" }
                & ([scriptblock]::Create((Get-HttpsElevatedCommand -Port $x -Sid $sid -OldThumbprint $t -Remove)))
            }
            catch { Write-Host "        cleanup: $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
}
Test-Case 'test files: a run deletes the folders of stopped runs, and leaves those in use alone' {
    $base = New-TempDir
    $used = New-RunDir $base; $stopped = New-RunDir $base
    try {
        foreach ($r in $used, $stopped) { [IO.File]::WriteAllText((Join-Path $r.dir 'a.txt'), 'x') }
        $stopped.lock.Dispose()   # what Windows does when the process ends
        $new, $old, $other = 'ccdash-test-new', 'ccdash-test-old', 'my-folder' | ForEach-Object { [IO.Directory]::CreateDirectory((Join-Path $base $_)) }
        $old.CreationTimeUtc = $other.CreationTimeUtc = [DateTime]::UtcNow.AddHours(-2)
        Remove-StaleRunDir $base
        Assert-SetEqual ([IO.DirectoryInfo]::new($base).GetDirectories().Name) @((Split-Path $used.dir -Leaf), $new.Name, $other.Name) 'left'
        Assert-True ([IO.File]::Exists((Join-Path $used.dir 'a.txt'))) 'the folder in use is complete'
    }
    finally { $used.lock.Dispose(); $stopped.lock.Dispose() }
}
Test-Case 'demo: a folder that is not a demo folder is refused and left alone' {
    $dir = Join-Path (New-TempDir) 'work[1]'; [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir 'mine.txt'), 'x')
    $out = (pwsh -NoProfile -File (Join-Path $RepoRoot 'tools\dev\Start-Demo.ps1') -Root $dir -Port (Get-FreePort) -NoBrowser *>&1 | Out-String)
    Assert-True ($out -like '*not a demo folder*') $out
    Assert-Equal ([IO.Directory]::GetFileSystemEntries($dir).Count) 1 'nothing added or removed'
}
Test-Case 'demo: no two edits of a session are the same' {
    # Only the parts of the script that make a session: no server, no Git.
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'tools\dev\Start-Demo.ps1'), [ref]$null, [ref]$null)
    $need = '$rnd', '$utf8', '$projects', '$changes', '$tweaks', '$tools', '$prompts', '$replies'
    $parts = $ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -or ($_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -in $need)
    } | ForEach-Object { $_.Extent.Text }
    $dir = New-TempDir
    $code = "Set-StrictMode -Off; `$Seed = 7; `$claude = '$($dir.Replace("'", "''"))'`n" + ($parts -join "`n") + @'

foreach ($p in $projects) { $p.dir = 'C:\work\' + $p.name; [void](Write-Session ('demo-' + $p.name) $p 1800000000000 200 'claude-opus-5-5' '') }
'@
    & ([scriptblock]::Create($code))
    $made = @(Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.jsonl')
    Assert-Equal $made.Count 4 'one transcript for each project'
    foreach ($f in $made) {
        $edits = @(Get-Content -LiteralPath $f.FullName | Where-Object { $_ -like '*"toolUseResult"*' } | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable -Depth 30 } |
                ForEach-Object { $_['toolUseResult'] | ConvertTo-Json -Compress -Depth 10 })
        Assert-True ($edits.Count -gt 10) "$($f.Name) has edits: $($edits.Count)"
        Assert-Equal @($edits | Select-Object -Unique).Count $edits.Count "$($f.Name): all differ"
    }
}

Test-Case 'icons: Build-Icons writes a valid ICO and PNG, and index.html links them' {
    $out = New-TempDir
    & (Join-Path $RepoRoot 'tools\dev\Build-Icons.ps1') -OutDir $out | Out-Null
    $ico = [IO.File]::ReadAllBytes((Join-Path $out 'favicon.ico'))
    Assert-Equal ([BitConverter]::ToUInt16($ico, 2)) 1 'ICO type'
    Assert-Equal ([BitConverter]::ToUInt16($ico, 4)) 3 'ICO entry count'
    $sizes = foreach ($i in 0..2) { $ico[6 + 16 * $i] }
    Assert-SetEqual $sizes @(16, 32, 48) 'ICO sizes'
    $off = [BitConverter]::ToUInt32($ico, 6 + 12)
    Assert-Equal ([Text.Encoding]::ASCII.GetString($ico, $off + 1, 3)) 'PNG' 'first entry is PNG data'
    $png = [IO.File]::ReadAllBytes((Join-Path $out 'icon-192.png'))
    Assert-Equal ([Text.Encoding]::ASCII.GetString($png, 1, 3)) 'PNG' 'PNG signature'
    Assert-Equal ([BitConverter]::ToUInt32(($png[19..16]), 0)) 192 'PNG width'
    foreach ($x in '/', '/app.js', '/api/live') { Assert-Equal ([CcDash.Server]::CacheControlFor($x)) 'no-store' "$x is no-store" }
    $html = Get-Content (Join-Path $RepoRoot 'www\index.html') -Raw
    foreach ($f in 'favicon.ico', 'favicon.svg', 'icon-192.png') {
        Assert-True ($html -match [regex]::Escape("href=`"/$f`"")) "index.html links $f"
        Assert-True (Test-Path (Join-Path $RepoRoot "www\$f")) "www\$f exists"
        Assert-Equal ([CcDash.Server]::CacheControlFor("/$f")) 'max-age=86400' "$f may be cached"
    }
}

# ---------------------------------------------------------------- reports and plan gauges: more cases

Test-Case 'report: a day in the daily rows is a local day, in summer and in winter' {
    # In the last year: a report ends now at the latest. A quarter of an hour after and before midnight, on the clock of this computer.
    $y = (Get-Date).Year - 1
    $days = @([datetime]::new($y, 1, 15), [datetime]::new($y, 7, 15))
    if (-not @($days | Where-Object { [TimeZoneInfo]::Local.GetUtcOffset($_) -ne [TimeSpan]::Zero }).Count) { Skip-Test 'the clock of this computer is UTC: local days and UTC days are the same' }
    $e = New-TestEnv; $i = 0
    $ms = { param([datetime]$Local) [DateTimeOffset]::new([datetime]::SpecifyKind($Local, 'Local')).ToUnixTimeMilliseconds() }
    Add-Lines (Get-TranscriptPath $e 'S1') @(foreach ($d in $days) { foreach ($min in 15, (23 * 60 + 45)) { $i++; New-StdStepLine -Sid S1 -Ts (& $ms $d.AddMinutes($min)) -MsgId "dl$i" } })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report((& $ms $days[0].AddDays(-2)), (& $ms $days[1].AddDays(2)), 0, $null, 'all'))
    Assert-Equal (@($r.periods[0].daily | ForEach-Object { "$($_.day)=$($_.raw)" }) -join ' ') "$y-01-15=2320000 $y-07-15=2320000" 'both steps of a day are on that day'
}
Test-Case 'report: the daily rows keep each token category in its own column' {
    $fx = Get-ReportFixture
    $p = (Invoke-Report $fx $fx.From $fx.Now).periods[0]
    foreach ($k in 'vCacheRead', 'vCacheWrite', 'vUncachedInput', 'vOutput', 'cacheRead', 'cacheWrite', 'uncachedInput', 'output') {
        Assert-Near ($p.daily | Measure-Object $k -Sum).Sum $p.$k "the days add up to the period: $k" 1e-3
    }
}
Test-Case 'report: a fork adds its own active time and its prompts to the row of its main session' {
    $e = New-TestEnv -ActiveGap 30
    $at = { param([int]$Min) $T0 + $Min * $MS_MIN }
    Add-Lines (Get-TranscriptPath $e 'P5') @((New-UserLine -Sid P5 -Uuid p5u -Ts $T0), (New-StdStepLine -Sid P5 -Ts (& $at 1) -MsgId p5a), (New-StdStepLine -Sid P5 -Ts (& $at 21) -MsgId p5b))
    Add-Lines (Get-TranscriptPath $e 'F5') @((New-UserLine -Sid P5 -Uuid p5u -Ts $T0), (New-UserLine -Sid F5 -Uuid f5u -Ts (& $at 10) -Content 'the other way'),
        (New-StdStepLine -Sid F5 -Ts (& $at 11) -MsgId f5a), (New-StdStepLine -Sid F5 -Ts (& $at 31) -MsgId f5b))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, 0, $null, 'all'))
    Assert-Equal @($r.sessionsAll).Count 1 'fixture: one row for both'; Assert-Equal $r.periods[0].prompts 2 'fixture: two prompts'
    Assert-Near $r.periods[0].activeHours 0.67 'parallel sessions count separately: 20 + 20 min' 0.0051
    Assert-Equal $r.sessionsAll[0].prompts 2 'the row has the prompts of both'
}
Test-Case 'report: a session that goes on over the split has its value and its cold start on the right side' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'sp1' -Usage (New-Usage -In 0 -Cw5 100000 -Cw1h 0 -Cr 0 -Out 0)),
        (New-AssistantLine -Ts ($T0 + 20 * $MS_MIN) -MsgId 'sp2' -Usage (New-Usage -In 0 -Cw5 200000 -Cw1h 0 -Cr 0 -Out 0)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, $T0 + 10 * $MS_MIN, $null, 'all'))
    Assert-Near $r.sessionsAll[0].perPeriod[0] 0.5 'value of the row before' 1e-6; Assert-Near $r.sessionsAll[0].perPeriod[1] 1 'and after' 1e-6
    Assert-Equal "$($r.periods[0].coldStarts) $($r.periods[1].coldStarts)" '0 1' 'the cold start counts when it happened'
    Assert-Near $r.periods[1].recacheUsd 1 'with its cost' 1e-6
}
Test-Case 'report: the rates per active hour and per calendar hour' {
    $e = New-TestEnv -ActiveGap 30
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-StdStepLine -Sid S1 -Ts $T0 -MsgId rt1), (New-StdStepLine -Sid S1 -Ts ($T0 + 30 * $MS_MIN) -MsgId rt2))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    # Two steps of $1.86, 1,160,000 raw and 515,000 weighted, in half an active hour and two calendar hours.
    $p = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, 0, $null, 'all'))).periods[0]
    Assert-Near $p.valuePerActiveHour 7.44 'value per active hour' 1e-6; Assert-Near $p.valuePerCalendarHour 1.86 'value per calendar hour' 1e-6
    Assert-Equal $p.weightedPerActiveHour 2060000 'weighted per active hour'; Assert-Equal $p.weightedPerCalendarHour 515000 'weighted per calendar hour'
    Assert-Equal $p.rawPerActiveHour 4640000 'raw per active hour'
}
Test-Case 'report: a read keeps the 1-hour cache, so a step 40 minutes later is no cold start' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'tl1' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 5000 -Cr 0 -Out 10)),
        (New-AssistantLine -Ts ($T0 + 10 * $MS_MIN) -MsgId 'tl2' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 0 -Cr 5000 -Out 10)),
        (New-AssistantLine -Ts ($T0 + 50 * $MS_MIN) -MsgId 'tl3' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 1000 -Cr 5000 -Out 10)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, 0, $null, 'all'))
    Assert-Equal "$($r.periods[0].coldStarts) $($r.sessionsAll[0].coldStarts)" '0 0' 'total and row'
}
Test-Case 'report: the prompts of a session row follow the scope' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-UserLine -Sid S1 -Uuid q1 -Ts $T0), (New-StdStepLine -Sid S1 -Ts ($T0 + 1000) -MsgId q1a))
    Add-Lines (Get-SubagentPath $e 'S1') @((New-StdStepLine -Sid S1 -Ts ($T0 + 2000) -MsgId q1b -Side))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, 0, $null, 'sub'))
    Assert-Equal $r.sessionsAll[0].prompts $r.periods[0].prompts 'row prompts = period prompts'
}
Test-Case 'report: the prompts of a session row follow the project filter, also for a fork in another project' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'P6') @((New-UserLine -Sid P6 -Uuid p6u -Ts $T0), (New-StdStepLine -Sid P6 -Ts ($T0 + 1000) -MsgId p6a))
    Add-Lines (Get-TranscriptPath $e 'F6' 'C--work-beta') @((New-UserLine -Sid P6 -Uuid p6u -Ts $T0), (New-UserLine -Sid F6 -Uuid f6u -Ts ($T0 + 3000) -Cwd 'C:\work\beta' -Content 'two'), (New-StdStepLine -Sid F6 -Ts ($T0 + 5000) -MsgId f6a -Cwd 'C:\work\beta'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Report($T0 - $MS_HOUR, $T0 + $MS_HOUR, 0, (New-ProjectSet 'beta'), 'all'))
    Assert-Equal $r.sessionsAll[0].steps 1 'fixture: only the fork'
    Assert-Equal $r.sessionsAll[0].prompts $r.periods[0].prompts 'row prompts = period prompts'
}
Test-Case 'windows: after a known reset the next 5-hour window does not start before it' {
    $now = Get-NowMs; $hr = $now - ($now % $MS_HOUR)
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($hr - 20 * $MS_MIN) 'kr1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $reset = $hr - 40 * $MS_MIN   # in the same clock hour as the step
    $w = [CcDash.Analytics]::new($s).CurrentFiveHourWindow($now, $reset)
    Assert-Equal $w.Item1 $reset 'start: the reset, not the full hour before it'; Assert-Equal $w.Item2 ($reset + 5 * $MS_HOUR) 'end'
}
Test-Case 'plan reset: with two resets in a window, it counts from the later one' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 2 * $MS_HOUR) 'tr1'), (New-InputStep ($now - 30 * $MS_MIN) 'tr2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 10 * $MS_MIN) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } @{ usedPct = 10; resetsAt = $now + $MS_DAY }
    $a = [CcDash.Analytics]::new($s)
    Assert-True $a.ChangePlanReset($now - 3 * $MS_HOUR, $false) 'first'; Assert-True $a.ChangePlanReset($now - $MS_HOUR, $false) 'second'
    $r = ConvertTo-Plain $a.Live()
    foreach ($g in $r.windows.fiveHour, $r.windows.weekly) {
        Assert-Equal $g.resetAt ($now - $MS_HOUR) 'the later reset'; Assert-Near $g.valueUsd 4 'value since it'; Assert-Near $g.budgetUsd 40 'budget: $4 / 10 %'
    }
}
Test-Case 'plan reset: it drops only the sample of the window that holds it, not those of later windows' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    $resets = @(($now - 30 * $MS_HOUR), ($now - 19 * $MS_HOUR), ($now - 8 * $MS_HOUR))
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'), (@{ version = 3; fableWeight = 2.5
                fiveSamples = @(@{ resetsAt = $resets[0]; budgetUsd = 40 }, @{ resetsAt = $resets[1]; budgetUsd = 200 }, @{ resetsAt = $resets[2]; budgetUsd = 60 })
            } | ConvertTo-Json -Compress -Depth 4), $Utf8)
    $a = [CcDash.Analytics]::new((New-LoadedStore $e))
    Assert-True $a.ChangePlanReset($now - 20 * $MS_HOUR, $false) 'recorded'
    Assert-Equal (@($a.Memory().FiveSamples | ForEach-Object { $_.Item2 }) -join ' ') '40 60' 'the windows before and after it stay'
}
Test-Case 'plan drop: the suggested time after a 5-hour fall uses the 5-hour budget and the weighted value' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs; $end = $now + $MS_HOUR
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'),
        ('{"version":3,"fableWeight":2.5,"weekBudgetUsd":1000,"fiveSamples":[{"resetsAt":' + ($now - 10 * $MS_HOUR) + ',"budgetUsd":100}]}'), $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 2 * $MS_HOUR) 'sg1' 'claude-fable-5-2'), (New-InputStep ($now - $MS_HOUR) 'sg2' 'claude-fable-5-2'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 10 * $MS_MIN) @{ usedPct = 19; resetsAt = $end } $null
    Write-ModelLimits $e ($now - 10 * $MS_MIN) @() @{ fiveHour = @{ usedPct = 60; resetsAt = $end; capturedAt = $now - 3 * $MS_HOUR } }
    $d = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.planDrop
    Assert-Equal $d.weekly $false 'fixture: the 5-hour window fell'
    Assert-Equal $d.suggestedAt ($now - $MS_HOUR - $MS_MIN) 'the last Fable step (2.5 x $8) makes the 19 % of $100'
}
Test-Case 'plan drop: a window that did not fall keeps its new reading, and a fall in a window that has ended gives no note' {
    $e = New-TestEnv
    $now = Get-NowMs
    $weekEnd = $now + 2 * $MS_DAY; $fiveEnd = $now + $MS_HOUR
    $s = New-LoadedStore $e
    Write-PlanLimits $e ($now - 10 * $MS_MIN) @{ usedPct = 45; resetsAt = $fiveEnd } @{ usedPct = 8; resetsAt = $weekEnd }
    Write-ModelLimits $e ($now - 10 * $MS_MIN) @() @{
        fiveHour = @{ usedPct = 30; resetsAt = $fiveEnd; capturedAt = $now - 2 * $MS_HOUR }; sevenDay = @{ usedPct = 70; resetsAt = $weekEnd; capturedAt = $now - 2 * $MS_HOUR }
    }
    $w = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows
    Assert-Equal $w.planDrop.weekly $true 'fixture: the week fell'
    Assert-Near $w.fiveHour.planPct 45 'the 5-hour window shows its new reading'
    # The same fall in a week that has ended since: there is nothing left to record.
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) $null @{ usedPct = 8; resetsAt = $now - $MS_HOUR }
    Write-ModelLimits $e ($now - 2 * $MS_HOUR) @() @{ sevenDay = @{ usedPct = 70; resetsAt = $now - $MS_HOUR; capturedAt = $now - 5 * $MS_HOUR } }
    Assert-Equal (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).windows.planDrop $null 'no note'
}
Test-Case 'plan memory: past 20 windows the oldest sample goes, and the new one stays' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $now = Get-NowMs
    $old = @(20..1 | ForEach-Object { @{ resetsAt = $now - $_ * 6 * $MS_HOUR; budgetUsd = 100 + $_ } })
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'), (@{ version = 3; fableWeight = 2.5; fiveSamples = $old } | ConvertTo-Json -Compress -Depth 4), $Utf8)
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-InputStep ($now - 3 * $MS_HOUR) 'tw1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Write-PlanLimits $e ($now - 2 * $MS_HOUR) @{ usedPct = 10; resetsAt = $now + $MS_HOUR } $null
    $a = [CcDash.Analytics]::new($s); $a.LearnFromReading()
    $b = @($a.Memory().FiveSamples | ForEach-Object { $_.Item2 })
    Assert-Equal "$($b.Count) $($b[0]) $($b[-1])" '20 119 40' 'count, oldest and newest'
}
Test-Case 'plan rate: a range that is taken out of the config drops the budgets learned over it' {
    $e = New-TestEnv
    [void][IO.Directory]::CreateDirectory($e.DataDir)
    $from = Get-Ms 2026 6 1 12
    [IO.File]::WriteAllText((Join-Path $e.DataDir 'plan-memory.json'), (@{ version = 3; fableWeight = 2.5; weekBudgetUsd = 900
                fiveSamples = @(@{ resetsAt = $from - $MS_HOUR; budgetUsd = 40 }, @{ resetsAt = $from + $MS_HOUR; budgetUsd = 100 })
                planRates = @(, @{ from = $from; to = $from + 7 * $MS_DAY; rate = 0.5 })
            } | ConvertTo-Json -Compress -Depth 4), $Utf8)
    $m = [CcDash.Analytics]::new((New-LoadedStore $e)).Memory()
    Assert-Equal $m.WeekBudgetUsd 0 'week budget dropped'
    Assert-Equal (@($m.FiveSamples | ForEach-Object { $_.Item2 }) -join ' ') '40' 'only the window from before the range stays'
}

# ---------------------------------------------------------------- counting and storage: more cases

Test-Case 'pricing: the value of a step follows a later copy with more output' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'pv' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 0 -Cr 0 -Out 100000)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Near $s.Value($s.Steps['pv:req_pv']) 2 'the first copy'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'pv' -Usage (New-Usage -In 0 -Cw5 0 -Cw1h 0 -Cr 0 -Out 1000000)))
    [void]$s.Scan($null)
    Assert-Near $s.Value($s.Steps['pv:req_pv']) 20 'the copy with more output, after the value was asked for once'
}
Test-Case 'pricing: the fast multiplier counts for every kind of token' {
    $st = New-Store (New-TestEnv)
    foreach ($kind in 'In', 'Cw5', 'Cw1h', 'Cr', 'Out') {
        $tokens = @{ $kind = 1000000 }
        Assert-Near ($st.Value((New-StepObj @tokens -Fast))) (2 * $st.Value((New-StepObj @tokens))) "fast $kind"
    }
}
Test-Case 'ingest: a later copy with more output replaces all token counts' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @(
        (New-AssistantLine -Ts $T0 -MsgId 'tk' -Usage (New-Usage -In 1 -Cw5 2 -Cw1h 3 -Cr 4 -Out 5)),
        (New-AssistantLine -Ts $T0 -MsgId 'tk' -Usage (New-Usage -In 10 -Cw5 20 -Cw1h 30 -Cr 40 -Out 50))
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $x = $s.Steps['tk:req_tk']
    Assert-Equal "$($x.In) $($x.Cw5) $($x.Cw1h) $($x.Cr) $($x.Out)" '10 20 30 40 50' 'all from the kept copy'
}
Test-Case 'ingest: user lines that a program wrote are not prompts' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-UserLine -Uuid 'pr-real' -Ts $T0 -Content 'please go on'),
        (New-UserLine -Uuid 'pr-task' -Ts ($T0 + 1000) -Content '<task-notification><status>completed</status></task-notification>'),
        (New-UserLine -Uuid 'pr-side' -Ts ($T0 + 2000) -Content '<side-sessions>one</side-sessions>')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-SetEqual ((Get-Ev $s 'p') | ForEach-Object Key) @('pr-real') 'prompts'
}
Test-Case 'ingest: subagent edits with repeated lines and Windows line ends are counted' {
    $e = New-TestEnv
    $file = 'C:\work\alpha\a.txt'; $done = "The file $file has been updated successfully."
    $calls = @(
        (New-ToolUse 'k-rep' 'Edit' @{ file_path = $file; old_string = "x`nx"; new_string = 'x' }),
        (New-ToolUse 'k-crlf' 'Edit' @{ file_path = $file; old_string = "a`r`nb`r`nc"; new_string = "a`nB`nc" })
    )
    $lines = @(New-AssistantLine -Ts $T0 -MsgId 'ke' -Side -Content $calls); $i = 0
    foreach ($id in 'k-rep', 'k-crlf') { $i++; $lines += New-PlainResultLine -Uuid $id -Ts ($T0 + $i * 1000) -ToolId $id -Text $done }
    Add-Lines (Get-SubagentPath $e 'S1') $lines
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $got = foreach ($id in 'k-rep', 'k-crlf') { if ($s.Events.ContainsKey("${id}:e")) { $x = $s.Events["${id}:e"]; "$id $($x.Add)/$($x.Del)" } else { "$id missing" } }
    Assert-Equal ($got -join ', ') 'k-rep 0/1, k-crlf 1/1' 'added/removed'
}
Test-Case 'ingest: an edit result without a patch is counted from its old and new text' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-EditResultLine -Uuid 'np' -Ts $T0 -Result @{ filePath = 'C:\work\alpha\a.txt'; oldString = "a`nb"; newString = "a`nc`nd" }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-True $s.Events.ContainsKey('np:e') 'the edit is counted'
    Assert-Equal "$($s.Events['np:e'].Add)/$($s.Events['np:e'].Del)" '2/1' 'added/removed'
}
Test-Case 'ingest: notebook edits: an inserted cell removes nothing, and a cell without an id is found by its position' {
    $e = New-TestEnv
    $nb = '{"cells":[{"source":["keep"]},{"source":["old\n","same"]}]}'
    $mk = { param($Uuid, $Ts, $Mode, $Text) New-EditResultLine -Uuid $Uuid -Ts $Ts -Result @{ notebook_path = 'C:\work\alpha\n.ipynb'; cell_id = 'cell-1'; edit_mode = $Mode; new_source = $Text; original_file = $nb } }
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $mk 'nb-ins' $T0 'insert' "n1`nn2"), (& $mk 'nb-rep' ($T0 + 1000) 'replace' "new`nsame"))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal "$($s.Events['nb-ins:e'].Add)/$($s.Events['nb-ins:e'].Del)" '2/0' 'insert'
    Assert-Equal "$($s.Events['nb-rep:e'].Add)/$($s.Events['nb-rep:e'].Del)" '1/1' 'replace of the second cell'
}
Test-Case 'projects: the first and the current folder go by the time of the lines, not by their order' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts ($T0 + 5000) -MsgId 'od2' -Cwd 'C:\work\beta'),
        (New-AssistantLine -Ts $T0 -MsgId 'od1' -Cwd 'C:\work\alpha')
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['S1'].Cwd 'C:\work\beta' 'current folder: the latest line'
    Assert-Equal $s.Sessions['S1'].Pcwd 'C:\work\alpha' 'project folder: the earliest line'
}
Test-Case 'projects: a sidechain line in the main transcript does not change the folder or the branch of the session' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts $T0 -MsgId 'sc1' -Cwd 'C:\work\alpha' -Branch 'main'),
        (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'sc2' -Cwd 'C:\work\tmp' -Branch 'side' -Side)
    )
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal "$($s.Sessions['S1'].Cwd) $($s.Sessions['S1'].Branch)" 'C:\work\alpha main' 'folder and branch'
}
Test-Case 'links: a fork is still a fork after a restart' {
    $e = New-TestEnv
    Add-Lines (Get-TranscriptPath $e 'SRC') @((New-UserLine -Sid 'SRC' -Uuid 'lb1' -Ts $T0), (New-AssistantLine -Sid 'SRC' -Ts ($T0 + 2 * $MS_HOUR) -MsgId 'lb2'))
    Add-Lines (Get-TranscriptPath $e 'FK') @((New-UserLine -Sid 'SRC' -Uuid 'lb1' -Ts $T0), (New-UserLine -Sid 'FK' -Uuid 'lb3' -Ts ($T0 + $MS_MIN)))
    $s = New-LoadedStore $e; [void]$s.Scan($null); [void]$s.Scan($null)
    foreach ($x in $s, (New-LoadedStore $e)) { $p = $x.ParentOf('FK'); Assert-Equal "$($p.Item1) $($p.Item2)" 'SRC fork' 'source and kind' }
}
Test-Case 'store: rows after a torn last row start on a line of their own' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-UserLine -Uuid 'tr-p1' -Ts $T0), (New-AssistantLine -Ts $T0 -MsgId 'tr1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    # A crash in the middle of an append.
    foreach ($p in $s.StepsPath, $s.EventsPath) { Add-Bytes $p $Utf8.GetBytes('17') }
    $s = New-LoadedStore $e
    Add-Lines $f @((New-UserLine -Uuid 'tr-p2' -Ts ($T0 + 1000)), (New-AssistantLine -Ts ($T0 + 1000) -MsgId 'tr2'))
    [void]$s.Scan($null)
    $s = New-LoadedStore $e
    Assert-Equal "$($s.Steps['tr2:req_tr2'].Ts - $T0) $($s.Events['tr-p2'].Ts - $T0)" '1000 1000' 'the rows after it are whole'
}
Test-Case 'store: two step rows that ran together are not read as one' {
    $e = New-TestEnv; $f = Get-TranscriptPath $e 'S1'
    Add-Lines $f @((New-AssistantLine -Ts $T0 -MsgId 'jo1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $row = [IO.File]::ReadAllLines($s.StepsPath)[0]
    Add-Lines $s.StepsPath @($row.Replace('jo1', 'jo2') + $row.Replace('jo1', 'jo3'))
    $s = New-LoadedStore $e
    Assert-SetEqual $s.Steps.Keys @('jo1:req_jo1') 'only the whole row'
}
Test-Case 'projects: where a session runs (Desktop or CLI) goes by the time of the lines' {
    $e = New-TestEnv
    $line = { param([string]$Id, [long]$Ts, [string]$Entry) $x = New-AssistantLine -Ts $Ts -MsgId $Id | ConvertFrom-Json -AsHashtable; $x.entrypoint = $Entry; $x | ConvertTo-Json -Depth 20 -Compress }
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $line en2 ($T0 + 1000) 'claude-desktop'), (& $line en1 $T0 'cli'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.Sessions['S1'].Entry 'claude-desktop' 'the latest line'
}

# ---------------------------------------------------------------- live view, links and changes: more cases

Test-Case 'links: copied history is still a continuation when the source stopped a few minutes after the start' {
    $e = New-TestEnv
    $now = Get-NowMs
    $old = $now - 2 * $MS_HOUR
    # The last answer of T6 came 5 minutes after M6 began: inside the 10 minutes that are allowed.
    Add-Lines (Get-TranscriptPath $e 'T6') @((New-UserLine -Sid T6 -Uuid t6u -Ts $old), (New-StdStepLine -Sid T6 -Ts ($now + 5 * $MS_MIN) -MsgId t6m))
    Add-Lines (Get-TranscriptPath $e 'M6') @((New-UserLine -Sid T6 -Uuid t6u -Ts $old), (New-UserLine -Sid M6 -Uuid m6u -Ts $now))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('M6').Item1 'T6' 'M6 from T6'; Assert-Equal $s.ParentOf('M6').Item2 'continuation' 'kind'
}
Test-Case 'links: a "(fork)" title points to the latest used session of that title that began before it' {
    $e = New-TestEnv
    $step = { param([string]$Sid, [long]$Hours) New-StdStepLine -Sid $Sid -Ts ($T0 + $Hours * $MS_HOUR) -MsgId "tf$Sid$Hours" }
    # A6 began first and was used last. B6 was used earlier. C6 began after the fork.
    Add-Lines (Get-TranscriptPath $e 'A6') @((New-TitleLine 'A6' 'Beta work'), (& $step A6 0), (& $step A6 2))
    Add-Lines (Get-TranscriptPath $e 'B6') @((New-TitleLine 'B6' 'Beta work'), (& $step B6 1))
    Add-Lines (Get-TranscriptPath $e 'F6') @((New-TitleLine 'F6' 'Beta work (fork)'), (& $step F6 3))
    Add-Lines (Get-TranscriptPath $e 'C6') @((New-TitleLine 'C6' 'Beta work'), (& $step C6 4))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('F6').Item1 'A6' 'the parent'; Assert-Equal $s.ParentOf('F6').Item2 'fork' 'kind'
}
Test-Case 'live: the heat chart ends with the current minute, with the rate and the time of the peak' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-AssistantLine -Ts ($now - 2 * $MS_MIN) -MsgId 'ht1' -Usage (New-Usage -Cr 7000 -Out 900)),
        (New-AssistantLine -Ts ($now - 50 * $MS_MIN) -MsgId 'ht2' -Usage (New-Usage -Cr 1000 -Out 300)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $h = (ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))).heat
    Assert-Equal @($h.outPerMin).Count 60 'one hour'
    Assert-Equal "$($h.outPerMin[57]) $($h.outPerMin[9])" '900 300' 'output, oldest minute first'
    Assert-Equal "$($h.crPerMin[57]) $($h.crPerMin[9])" '7000 1000' 'cache reads'
    Assert-Equal $h.current 300 'the rate of the last 3 minutes'
    Assert-Equal $h.peak 900 'peak'; Assert-Equal $h.peakTs ($now - 2 * $MS_MIN) 'time of the peak'
}
Test-Case 'live: the context and the cache of a card come from the main thread, not from a subagent' {
    $e = New-TestEnv
    $now = Get-NowMs
    $main = $now - 10 * $MS_MIN
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $main -MsgId 'cm1' -Usage (New-Usage -In 10 -Cw5 0 -Cw1h 5000 -Cr 100000)))
    Add-Lines (Get-SubagentPath $e 'S1') @((New-AssistantLine -Ts ($now - $MS_MIN) -MsgId 'ca1' -Side -Usage (New-Usage -In 10 -Cw5 200 -Cw1h 0 -Cr 3000)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $row = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))).sessions)[0]
    Assert-Equal $row.steps 2 'both count as steps'
    Assert-Equal $row.context 105010 'context of the main thread'
    Assert-Equal $row.cache.lastRequestTs $main 'last request of the main thread'
    Assert-Equal $row.cache.ttlMs $MS_HOUR 'its TTL'; Assert-Equal $row.cache.expiresAt ($main + $MS_HOUR) 'and its expiry'
}
Test-Case 'live: a step after the last status change is the last activity of a running card' {
    $e = New-TestEnv
    Write-LiveSession $e "$PID.json" $PID 'S1' 'busy' 'Tidy'
    $t = (Get-NowMs) + $MS_MIN
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-StdStepLine -Sid S1 -Ts $t -MsgId 'la1'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-Equal @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).sessions)[0].lastActivity $t 'time of the step'
}
Test-Case 'live: an older transcript that runs again keeps its own card, and its value is counted once' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 3 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'O9') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t), (New-StdStepLine -Sid O9 -Ts ($t + 1000) -MsgId o9m))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N9') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t), (New-UserLine -Sid N9 -Uuid n9u -Ts ($now - 60000)), (New-StdStepLine -Sid N9 -Ts ($now - 50000) -MsgId n9m))
    [void]$s.Scan($null)
    Assert-Equal $s.ParentOf('N9').Item2 'continuation' 'fixture: N9 continues O9'
    Write-LiveSession $e "$PID.json" $PID 'O9' 'idle'
    Write-LiveSession $e "$PID-n.json" $PID 'N9' 'idle'
    $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())).sessions)
    Assert-SetEqual @($rows | ForEach-Object sid) @('O9', 'N9') 'two cards'
    foreach ($x in $rows) { Assert-Near $x.valueUsd 1.86 "own value only: $($x.sid)" 1e-6; Assert-Equal $x.parts 1 "one transcript: $($x.sid)" }
}
Test-Case 'live: a file edited with another spelling of its path is one row' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'S1') @(
        (New-StdStepLine -Sid S1 -Ts $now -MsgId 'cs0'),
        (New-EditResultLine -Uuid 'cs1' -Ts $now -Result @{ filePath = 'C:\work\alpha\a.txt'; structuredPatch = @((New-Patch @('-x', '+y'))) }),
        (New-EditResultLine -Uuid 'cs2' -Ts $now -Result @{ filePath = 'c:\Work\Alpha\A.txt'; structuredPatch = @((New-Patch @('+z'))) }))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $f = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))).touched)
    Assert-Equal $f.Count 1 'one file'; Assert-Equal "$($f[0].add)/$($f[0].del)" '2/1' 'the counts of both edits'
}
Test-Case 'helpers: the output rate of a card includes its running helpers' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($x in 'MAIN', 'HELP') { Add-Lines (Get-TranscriptPath $e $x) @((New-StdStepLine -Sid $x -Ts ($now - $MS_MIN) -MsgId "or$x")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        $rows = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))).sessions)
        Assert-Equal "$($rows.Count) $($rows[0].helpers.live)" '1 1' 'fixture: one card with one helper'
        Assert-Equal $rows[0].outPerMin 20000 '50,000 of each in 5 minutes'
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
}
Test-Case 'helpers: an excluded helper that runs is in the card of a normal session, without its value' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($x in 'MAIN', 'HELP') { Add-Lines (Get-TranscriptPath $e $x) @((New-StdStepLine -Sid $x -Ts ($now - $MS_MIN) -MsgId "ap$x")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        $live = { @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))).sessions) }
        Set-ExcludedSessions $e @('HELP')
        $rows = & $live
        Assert-Equal (@($rows | ForEach-Object sid) -join ' ') 'MAIN' 'one card'
        Assert-Equal "$($rows[0].helpers.live) $($rows[0].helpers.working) $($rows[0].helpers.apart)" '1 1 1' 'the helper is on it'
        Assert-Near $rows[0].valueUsd 1.86 'own value only' 1e-6
        Assert-Equal "$($rows[0].steps) $($rows[0].outPerMin)" '1 10000' 'own steps and rate only'
        Assert-PanelIsCard ([CcDash.Analytics]::new($s)) $rows[0]
        # The other way round, the use of a normal session would be hidden in an excluded card.
        Set-ExcludedSessions $e @('MAIN', '')
        Assert-SetEqual @(& $live | ForEach-Object sid) @('MAIN', 'HELP') 'a normal helper of an excluded session keeps its card'
        Set-ExcludedSessions $e @('MAIN', 'HELP')
        $rows = & $live
        Assert-Equal "$($rows.Count) $($rows[0].helpers.apart)" '1 0' 'both excluded: one card'
        Assert-Near $rows[0].valueUsd 3.72 'with the value of both' 1e-6
        # What the excluded one started or was forked to, and has ended, is in the list of the excluded ones meanwhile.
        Set-ExcludedSessions $e @('HELP', 'DONE')
        Add-Lines (Get-TranscriptPath $e 'DONE') @((New-StdStepLine -Sid 'DONE' -Ts ($now - $MS_MIN) -MsgId 'apDONE'))
        [void]$s.Scan($null); [void]$s.SetHelperOf('DONE', 'HELP')
        $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now))
        Assert-SetEqual @($r.sessions | ForEach-Object { "$($_.sid) $($_.live)" }) @('MAIN True', 'DONE False') 'the ended one has a row'
        Assert-Equal "$($r.excludedSummary.count) $(@($r.sessions | Where-Object sid -EQ 'MAIN')[0].helpers.ended)" '1 0' 'counted there, not on the card'
        Assert-Near $r.excludedSummary.valueUsd 1.86 'with its value' 1e-6
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
}
Test-Case 'helpers: an ended excluded helper does not share the card of a normal session' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($x in 'MAIN', 'HELP') { Add-Lines (Get-TranscriptPath $e $x) @((New-StdStepLine -Sid $x -Ts ($now - $MS_MIN) -MsgId "ex$x")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void]$s.SetHelperOf('HELP', 'MAIN')
    $an = [CcDash.Analytics]::new($s)
    Assert-SetEqual @((ConvertTo-Plain $an.Live()).sessions | ForEach-Object sid) @('MAIN') 'fixture: it shares the card while it is not excluded'
    Set-ExcludedSessions $e @('HELP')
    $r = ConvertTo-Plain ([CcDash.Analytics]::new($s).Live())
    Assert-SetEqual @($r.sessions | ForEach-Object sid) @('MAIN', 'HELP') 'two cards'
    foreach ($x in $r.sessions) { Assert-Near $x.valueUsd 1.86 "own value only: $($x.sid)" 1e-6 }
    Assert-Equal $r.excludedSummary.count 1 'counted as excluded'
}
Test-Case 'helpers: the numbers of a card can include the excluded helpers, and the plan gauges do not change' {
    $e = New-TestEnv
    $now = Get-NowMs
    # MAIN started HELP (runs), DONE and NORM (ended). DONE started DEEP. ALONE is excluded, and nobody started it.
    foreach ($x in 'MAIN', 'HELP', 'DONE', 'DEEP', 'NORM', 'ALONE') { Add-Lines (Get-TranscriptPath $e $x) @((New-StdStepLine -Sid $x -Ts ($now - $MS_MIN) -MsgId "ie$x")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void]$s.SetHelperOf('DONE', 'MAIN'); [void]$s.SetHelperOf('DEEP', 'DONE'); [void]$s.SetHelperOf('NORM', 'MAIN')
    Set-ExcludedSessions $e @('HELP', 'DONE', 'DEEP', 'ALONE')
    $runner = Start-Headless '-NoProfile', '-Command', '"Start-Sleep 60"'
    try {
        Write-LiveSession $e 'main.json' $PID 'MAIN' 'idle' 'Main'
        Write-LiveSession $e 'help.json' $runner.Id 'HELP' 'busy' 'play-1a' -NameSource 'derived'
        $an = [CcDash.Analytics]::new($s); [string[]]$none = @()
        $off = ConvertTo-Plain $an.Live($none, '', 1000, $now, $false); $on = ConvertTo-Plain $an.Live($none, '', 1000, $now, $true)
        $main = { param($R) $R.sessions | Where-Object sid -EQ 'MAIN' }
        Assert-Near (& $main $off).valueUsd (2 * 1.86) 'off: its own and the normal helper' 1e-6
        Assert-Near (& $main $on).valueUsd (5 * 1.86) 'on: all that it started' 1e-6
        Assert-Equal "$((& $main $on).helpers.live) $((& $main $on).helpers.ended) $((& $main $on).helpers.apart)" '1 3 0' 'on: all are counted helpers'
        Assert-SetEqual @($on.sessions | ForEach-Object sid) @('MAIN', 'ALONE') 'on: no second card'
        Assert-Equal "$($off.excludedSummary.count) $($on.excludedSummary.count)" '2 1' 'the list keeps those that are on no card'
        Assert-Equal ($on.windows | ConvertTo-Json -Depth 9 -Compress) ($off.windows | ConvertTo-Json -Depth 9 -Compress) 'the gauges are the same'
        Assert-Near $on.windows.fiveHour.valueUsd (2 * 1.86) 'fixture: the gauge has only the normal ones' 1e-6
        Assert-True ($on.version -ne $off.version) 'an answer for the other choice is not "unchanged"'
        Assert-PanelIsCard $an (& $main $off); Assert-PanelIsCard $an (& $main $on) -WithExcluded
        foreach ($with in $false, $true) {
            $x = (ConvertTo-Plain $an.Session('MAIN', $none, $with)).excluded
            Assert-Equal "$($x.included) $($x.count) $($x.label)" "$with 3 Excluded" 'the panel says what it can include'
            Assert-Near $x.valueUsd (3 * 1.86) 'and its value' 1e-6
        }
        foreach ($sid in 'HELP', 'ALONE', 'NORM') { Assert-Equal (ConvertTo-Plain $an.Session($sid, $none, $false)).excluded $null "nothing to include: $sid" }
    }
    finally { Stop-Tree $runner.Id; $runner.WaitForExit() }
}
Test-Case 'helpers: a card gives the folders of the older transcripts of its helpers, so the page can hide their amount' {
    $e = New-TestEnv
    $now = Get-NowMs; $t = $now - 3 * $MS_HOUR
    Add-Lines (Get-TranscriptPath $e 'MAIN') @((New-StdStepLine -Sid 'MAIN' -Ts ($now - $MS_MIN) -MsgId 'okM'))
    Add-Lines (Get-TranscriptPath $e 'O9' 'C--work-beta') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t), (New-StdStepLine -Sid O9 -Ts ($t + 1000) -MsgId o9m -Cwd 'C:\work\beta'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Add-Lines (Get-TranscriptPath $e 'N9') @((New-UserLine -Sid O9 -Uuid o9u -Ts $t), (New-UserLine -Sid N9 -Uuid n9u -Ts ($now - 60000)), (New-StdStepLine -Sid N9 -Ts ($now - 50000) -MsgId n9m))
    [void]$s.Scan($null); [void]$s.SetHelperOf('N9', 'MAIN')
    Set-ExcludedSessions $e @('O9', 'N9')
    $an = [CcDash.Analytics]::new($s)
    $row = (ConvertTo-Plain $an.Live([string[]]@(), '', 1000, $now, $true)).sessions | Where-Object sid -EQ 'MAIN'
    Assert-Near $row.valueUsd (3 * 1.86) 'fixture: the amount has both transcripts' 1e-6
    Assert-True (@($row.helpers.keys | ForEach-Object projectKey) -contains 'c:\work\beta') 'the folder of the older one'
}
Test-Case 'helpers: a card that includes excluded sessions stays in the list past the limit' {
    $e = New-TestEnv
    $now = Get-NowMs
    foreach ($x in 'MAIN', 'EXC') { Add-Lines (Get-TranscriptPath $e $x) @((New-StdStepLine -Sid $x -Ts ($now - 10 * $MS_HOUR) -MsgId "pl$x")) }
    foreach ($i in 1..[CcDash.Analytics]::RecentEndedMax) { Add-Lines (Get-TranscriptPath $e "S$i") @((New-StdStepLine -Sid "S$i" -Ts ($now - $MS_HOUR) -MsgId "plS$i")) }
    $s = New-LoadedStore $e; [void]$s.Scan($null); [void]$s.SetHelperOf('EXC', 'MAIN')
    Set-ExcludedSessions $e @('EXC')
    $has = { param([bool]$With) @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Live([string[]]@(), '', 1000, $now, $With))).sessions | Where-Object sid -In 'MAIN', 'EXC' | ForEach-Object sid) -join ' ' }
    Assert-Equal "$(& $has $false)|$(& $has $true)" 'EXC|MAIN' 'one of the two shows it'
}
Test-Case 'feed: a relative path of a tool belongs to the folder of its line, not of the session' {
    $e = New-TestEnv
    $t = (Get-NowMs) - 10 * $MS_MIN
    $edit = { param([string]$Id, [string]$Cwd, [long]$Ts) New-AssistantLine -Ts $Ts -MsgId $Id -Cwd $Cwd -Content @((New-ToolUse "t$Id" 'Edit' @{ file_path = 'rel\x.txt' })) }
    # The session moves to another folder and back.
    Add-Lines (Get-TranscriptPath $e 'S1') @((& $edit rp1 'C:\work\alpha' $t), (& $edit rp2 'C:\work\beta' ($t + 1000)), (& $edit rp3 'C:\work\alpha' ($t + 2000)))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $items = @((ConvertTo-Plain ([CcDash.Analytics]::new($s).Feed(80))).items)
    Assert-Equal (@($items | ForEach-Object pathKey) -join ' | ') 'c:\work\alpha\rel\x.txt | c:\work\beta\rel\x.txt | c:\work\alpha\rel\x.txt' 'project keys'
}
Test-Case 'changes: edits of a chat and its subagent in one file are in time order, with the time of the last one' {
    $e = New-TestEnv
    $edit = { param([string]$Id, [long]$Ts, [string]$Name, [string]$Line, [switch]$Side) New-EditResultLine -Uuid $Id -Ts $Ts -Side:$Side -Result @{ filePath = "C:\work\alpha\$Name"; structuredPatch = @((New-Patch @($Line))) } }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'to0'), (& $edit to1 ($T0 + 5000) 'a.txt' '+last'))
    Add-Lines (Get-SubagentPath $e 'S1') @((& $edit to2 ($T0 + 1000) 'a.txt' '+first' -Side), (& $edit to3 ($T0 + 3000) 'b.txt' '+other' -Side))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $r = ConvertTo-Plain ($an.Diff('S1'))
    Assert-Equal (@($r.files).path -join ' | ') 'a.txt | b.txt' 'the file edited last comes first'
    Assert-Equal $r.files[0].ts ($T0 + 5000) 'time of the last edit'
    $a = Get-ChangedFile (ConvertTo-Plain ($an.Diff('S1', $r.files[0].id))) 'a.txt'
    Assert-Equal (@($a.hunks | ForEach-Object { $_.lines }) -join '|') '+first|+last' 'oldest edit first'
}
Test-Case 'changes: a new edit of a subagent shows while the transcript of the chat does not grow' {
    $e = New-TestEnv
    $sub = Get-SubagentPath $e 'S1'
    $edit = { param([string]$Id, [long]$Ts, [string]$Name) New-EditResultLine -Uuid $Id -Ts $Ts -Side -Result @{ filePath = "C:\work\alpha\$Name"; structuredPatch = @((New-Patch @('+x'))) } }
    Add-Lines (Get-TranscriptPath $e 'S1') @((New-AssistantLine -Ts $T0 -MsgId 'sg0'))
    Add-Lines $sub @((& $edit sg1 ($T0 + 1000) 'a.txt'))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $none = [NullString]::Value
    $tick = 5000000L
    $first = ConvertTo-Plain ($an.Diff('S1', $none, $none, $none, $tick))
    Assert-Equal @($first.files).Count 1 'one file'
    Add-Lines $sub @((& $edit sg2 ($T0 + 2000) 'b.txt'))
    $r = ConvertTo-Plain ($an.Diff('S1', $none, $none, $first.version, $tick + 4000))
    Assert-True ($null -eq $r.PSObject.Properties['unchanged']) 'the answer is not "unchanged"'
    Assert-Equal (@($r.files).path -join ' | ') 'b.txt | a.txt' 'the new edit too'
}
Test-Case 'cache: a step after the TTL that writes no cache is no cold start' {
    $e = New-TestEnv; $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    $list = [System.Collections.Generic.List[CcDash.Step]]::new()
    $list.Add((New-TimedStep $T0 -Cw5 5000))
    $list.Add((New-TimedStep ($T0 + 10 * $MS_MIN)))
    $ci = $an.CacheState($list, $T0 + 11 * $MS_MIN)
    Assert-Equal $ci.ColdStarts 0 'cold starts'; Assert-Near $ci.RecacheUsd 0 'value'
}
Test-Case 'session: the active time leaves out pauses longer than activeGapMinutes' {
    $e = New-TestEnv -ActiveGap 5
    $i = 0
    Add-Lines (Get-TranscriptPath $e 'S1') @(foreach ($min in 0, 2, 7, 60, 61) { $i++; New-AssistantLine -Ts ($T0 + $min * $MS_MIN) -MsgId "ac$i" })
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $d = ConvertTo-Plain ([CcDash.Analytics]::new($s).Session('S1'))
    # 2 + 5 (a gap of exactly 5 minutes counts) + 1.
    Assert-Equal $d.activeMs (8 * $MS_MIN) 'active time'
}
Test-Case 'redact: the password that schtasks gets for another computer is masked' {
    $v = 'Qz7' * 4; $m = '[redacted]'
    Assert-Masked @(
        @("schtasks /run /s pc1 /u bob /p $v /tn x", "schtasks /run /s pc1 /u bob /p $m /tn x"),
        @("schtasks.exe /query /s pc1 /u bob /p $v", "schtasks.exe /query /s pc1 /u bob /p $m")
    ) @('schtasks /query /tn x', 'mkdir /p out')
}

# ---------------------------------------------------------------- the page: the whole script in Node

# Invoke-Page runs the whole page script in Node with a small stand-in for the browser. The test code goes in the place of the last
# lines of app.js (the call of init), so it can use everything that is in the script.
$PageStandIn = @'
process.env.TZ = 'Europe/Oslo';
var assert = require('assert');
var clock = new Date(2026, 2, 10, 12, 0).getTime(), errors = [];   // a Tuesday
Date.now = function () { return clock; };
console.error = function () { errors.push(Array.prototype.map.call(arguments, function (a) { return a && a.stack || a; }).join(' ')); };
// ----- elements -----
function TextNode(t) { this.textContent = t; }
function El(tag) {
  var me = this;
  this.tagName = tag.toUpperCase(); this.childNodes = []; this.attrs = {}; this.on = {}; this.parentNode = null; this.value = '';
  this.scrollTop = 0; this.scrollHeight = 0; this.clientHeight = 0;
  this.style = { setProperty: function (k, v) { this[k] = v; }, removeProperty: function (k) { delete this[k]; } };
  function names() { return me.className.split(' ').filter(Boolean); }
  this.classList = {
    contains: function (c) { return names().indexOf(c) >= 0; },
    toggle: function (c, on) { if (on === undefined) on = !this.contains(c); me.className = names().filter(function (x) { return x !== c; }).concat(on ? c : []).join(' '); return on; },
    add: function (c) { this.toggle(c, true); }, remove: function (c) { this.toggle(c, false); }
  };
}
El.prototype = {
  get className() { return this.attrs['class'] || ''; }, set className(c) { this.attrs['class'] = c; },
  get title() { return this.attrs.title || ''; }, set title(t) { this.attrs.title = t; },
  get hidden() { return 'hidden' in this.attrs; }, set hidden(v) { if (v) this.attrs.hidden = ''; else delete this.attrs.hidden; },
  get firstChild() { return this.childNodes[0] || null; }, get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; },
  get textContent() { return this.childNodes.map(function (k) { return k.textContent; }).join(''); },
  set textContent(t) { this.childNodes = t === '' ? [] : [new TextNode(t)]; },
  get tBodies() { return this.childNodes.filter(function (k) { return k.tagName === 'TBODY'; }); },
  get rows() { return byTag(this, 'TR'); },
  get innerHTML() {
    return this.childNodes.map(function (k) {
      return k instanceof El ? '<' + k.tagName + Object.keys(k.attrs).map(function (a) { return ' ' + a + '="' + k.attrs[a] + '"'; }).join('') + '>' + k.innerHTML + '</' + k.tagName + '>' : k.textContent;
    }).join('');
  },
  insertBefore: function (c, ref) {
    var me = this;
    if (c.tagName === '#FRAG') { c.childNodes.slice().forEach(function (k) { me.insertBefore(k, ref); }); return c; }
    if (c.parentNode) c.parentNode.removeChild(c);
    this.childNodes.splice(ref ? this.childNodes.indexOf(ref) : this.childNodes.length, 0, c); c.parentNode = this;
    return c;
  },
  appendChild: function (c) { return this.insertBefore(c, null); },
  removeChild: function (c) { this.childNodes.splice(this.childNodes.indexOf(c), 1); c.parentNode = null; return c; },
  remove: function () { if (this.parentNode) this.parentNode.removeChild(this); },
  cloneNode: function () {
    var c = new El(this.tagName);
    Object.keys(this.attrs).forEach(function (k) { c.attrs[k] = this.attrs[k]; }, this);
    this.childNodes.forEach(function (k) { c.appendChild(k instanceof El ? k.cloneNode() : new TextNode(k.textContent)); });
    return c;
  },
  setAttribute: function (k, v) { this.attrs[k] = String(v); }, getAttribute: function (k) { return k in this.attrs ? this.attrs[k] : null; },
  hasAttribute: function (k) { return k in this.attrs; }, removeAttribute: function (k) { delete this.attrs[k]; },
  addEventListener: function (n, f) { this.on[n] = f; },
  contains: function (e) { return e === this || this.childNodes.some(function (k) { return k instanceof El && k.contains(e); }); },
  // Only ".name": the page finds nothing with other selectors here.
  querySelectorAll: function (q) {
    var m = /^\.([\w-]+)$/.exec(q), out = [];
    if (m) this.childNodes.forEach(function (k) { if (k instanceof El) { if (k.classList.contains(m[1])) out.push(k); out = out.concat(k.querySelectorAll(q)); } });
    return out;
  },
  querySelector: function (q) { return this.querySelectorAll(q)[0] || null; },
  closest: function () { return null; },
  focus: function () { }, click: function () { if (this.on.click) this.on.click({ target: this }); }
};
function byTag(e, tag) { return e.childNodes.reduce(function (out, k) { return k instanceof El ? out.concat(k.tagName === tag ? k : [], byTag(k, tag)) : out; }, []); }
/** The texts of the cells of each row that starts with this text. */
function rowsOf(e, first) {
  return byTag(e, 'TR').map(function (r) { return r.childNodes.map(function (c) { return c.textContent; }); }).filter(function (r) { return r[0] === first; });
}
// ----- the browser -----
var byId = {}, document = {
  hidden: false, readyState: 'complete', activeElement: null, body: new El('body'),
  getElementById: function (id) { return byId[id] || (byId[id] = new El('div')); },
  createElement: function (t) { return new El(t); }, createElementNS: function (n, t) { return new El(t); },
  createTextNode: function (t) { return new TextNode(t); }, createDocumentFragment: function () { return new El('#frag'); },
  querySelector: function () { return null; }, querySelectorAll: function () { return []; }, addEventListener: function () { }
};
function storage() { var kept = {}; return { getItem: function (k) { return k in kept ? kept[k] : null; }, setItem: function (k, v) { kept[k] = v; } }; }
var window = { localStorage: storage(), sessionStorage: storage(), addEventListener: function () { } };
var location = { hash: '', pathname: '/' }, history = { replaceState: function () { } };
var saved = null, Blob = function (parts) { this.text = parts.join(''); }, URL = { createObjectURL: function (b) { saved = b.text; return 'blob:x'; }, revokeObjectURL: function () { } };
// No timer runs by itself: later(ms) runs those that wait this long.
var timers = [];
function setTimeout(f, ms) { var t = { f: f, ms: ms }; timers.push(t); return t; }
function clearTimeout(t) { timers = timers.filter(function (x) { return x !== t; }); }
function setInterval() { return 0; }
async function settle() { for (var i = 0; i < 8; i++) await new Promise(function (ok) { setImmediate(ok); }); }
async function later(ms) { var due = timers.filter(function (t) { return t.ms === ms; }); due.forEach(clearTimeout); due.forEach(function (t) { t.f(); }); await settle(); }
// The server: the test answers each request.
var asked = [];
function fetch(url) { return new Promise(function (ok, fail) { asked.push({ url: url, ok: ok, fail: fail }); }); }
async function answer(r, d, status) {
  asked = asked.filter(function (x) { return x !== r; });
  r.ok({ status: status || 200, ok: !status || status < 400, json: function () { return Promise.resolve(d); }, text: function () { return Promise.resolve(d); } });
  await settle(); return r.url;
}
function reply(d, status) { return answer(asked[0], d, status); }
'@
function Invoke-Page([string]$Test) {
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Skip-Test 'node not found' }
    $js = Get-Content -Raw (Join-Path $RepoRoot 'www\app.js')
    $end = $js.LastIndexOf("  if (document.readyState === 'loading')")
    Assert-True ($end -gt 0) 'the end of the page code was found'
    $script = Join-Path (New-TempDir) 'page.js'
    [IO.File]::WriteAllText($script, $PageStandIn + "`n" + $js.Substring(0, $end) + "`n(async function () {`n" + $Test +
        "`nassert.strictEqual(errors.join('; '), '');`nconsole.log('ok');`n})().catch(function (e) { console.log(e.stack); process.exit(1); });`n})();`n", $Utf8)
    $out = @(node $script 2>&1)
    Assert-Equal "$($out[-1])" 'ok' "node: $($out -join ' ')"
}

# ---------------------------------------------------------------- forgotten sessions

# A project whose name, files, title, branch and tools all have "secret" in them, and another session with none of it.
function Write-SecretFixture($TestEnv, [long]$At) {
    $cwd = 'C:\work\secretproj'; $p = 'C--work-secretproj'
    Add-Lines (Get-TranscriptPath $TestEnv 'SX' $p) @(
        (New-UserLine -Sid SX -Uuid sxu -Ts $At -Content 'the secret plan' -Cwd $cwd -Branch 'secret-branch'),
        (New-TitleLine 'SX' 'Secret title'),
        (New-AssistantLine -Sid SX -Ts ($At + 1000) -MsgId sxm -Cwd $cwd -Branch 'secret-branch' -Content @((New-ToolUse 'sxt1' 'mcp__secretsrv__secret_tool'), (New-ToolUse 'sxt2' 'Edit' @{ file_path = "$cwd\secret1.txt" })) -Usage (New-Usage -Out 7)),
        (New-EditResultLine -Sid SX -Uuid sxe1 -Ts ($At + 2000) -Cwd $cwd -Result @{ filePath = "$cwd\secret1.txt"; structuredPatch = @((New-Patch @('+a', '+b'))) }),
        (New-EditResultLine -Sid SX -Uuid sxe2 -Ts ($At + 3000) -Cwd $cwd -Result @{ filePath = "$cwd\Secret1.txt"; structuredPatch = @((New-Patch @('+c'))) }),
        (New-EditResultLine -Sid SX -Uuid sxe3 -Ts ($At + 4000) -Cwd $cwd -Result @{ filePath = "$cwd\secret2.txt"; structuredPatch = @((New-Patch @('+d'))) })
    )
    Add-Lines (Get-SubagentPath $TestEnv 'SX' 'agent-x' $p) @((New-AssistantLine -Sid SX -Ts ($At + 5000) -MsgId sxs -Cwd "$cwd\sub" -Side -Usage (New-Usage -Out 9)))
    # A folder that Claude Code moved aside, and a transcript with another name than the session.
    Add-Lines (Get-SubagentPath $TestEnv 'SX.superseded-1' 'agent-y' $p) @((New-AssistantLine -Sid SX -Ts ($At + 6000) -MsgId sxa -Cwd $cwd -Side -Usage (New-Usage -Out 2)))
    Add-Lines (Get-TranscriptPath $TestEnv 'OTHERNAME' $p) @((New-AssistantLine -Sid SX -Ts ($At + 7000) -MsgId sxo -Cwd $cwd -Branch 'secret-branch' -Usage (New-Usage -Out 3)))
    Add-Lines (Get-TranscriptPath $TestEnv 'OK') @((New-TitleLine 'OK' 'Plain title'), (New-StdStepLine -Sid OK -Ts $At -MsgId okm))
}
function Assert-NoTrace($TestEnv, [string]$What, [string]$Word = 'secret') {
    foreach ($f in Get-ChildItem -LiteralPath $TestEnv.DataDir -Recurse -File) {
        Assert-True ((Get-Content -Raw -LiteralPath $f.FullName) -notmatch $Word) "$What : $($f.Name) still has it"
        Assert-True ($f.Name -notmatch $Word) "$What : a file name"
    }
}
function Get-Sums($Store) { "$($Store.Steps.Count) $(($Store.Steps.Values | Measure-Object Out -Sum).Sum) $($Store.Events.Count) $(($Store.Events.Values | Measure-Object Add -Sum).Sum) $(@($Store.Events.Values | Where-Object { [string]$_.K -ceq 'e' } | ForEach-Object File | Select-Object -Unique).Count)" }

Test-Case 'forget: no data file has a word of the session, and the counts stay' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    $sums = Get-Sums $s
    # A damaged file that was set aside has the titles too.
    Copy-Item -LiteralPath (Join-Path $e.DataDir 'sessions.json') -Destination (Join-Path $e.DataDir 'sessions.json.bad')
    $an = [CcDash.Analytics]::new($s)
    Assert-Equal ($an.ForgetCard('SX', $null, (Get-NowMs)) -join ',') 'SX' 'what was forgotten'
    Assert-NoTrace $e 'after it'
    # Tokens and lines as before; the two spellings of one file count as one.
    Assert-Equal ($sums -replace '\d+$', '2') (Get-Sums $s) 'counts'
    Assert-Equal $s.Sessions['OK'].Title 'Plain title' 'another session is not touched'
    Assert-True ((Get-Content -Raw (Join-Path $e.DataDir 'steps.tsv')) -match 'alpha') 'nor its rows'
    $d = ConvertTo-Plain $an.Session('SX')
    Assert-Equal "$($d.name)|$($d.project)|$($d.forgotten)|$($d.filesEdited)" 'Forgotten session|Forgotten sessions|True|2' 'details'
    Assert-Equal (ConvertTo-Plain $an.Diff('SX')).reason 'This session was forgotten' 'changes panel'

    [void]$s.Scan($null); $s.Flush(); Assert-NoTrace $e 'after a scan'
    $s2 = New-LoadedStore $e
    $lines = Get-StateOffset $e (Get-TranscriptPath $e 'SX' 'C--work-secretproj')
    Assert-Equal $lines ([IO.FileInfo]::new((Get-TranscriptPath $e 'SX' 'C--work-secretproj')).Length) 'the place in the transcript is kept'
    Assert-Equal $s2.Scan($null) 0 'after a restart, no new rows'
    $s2.Flush(); Assert-NoTrace $e 'after a restart'
    Assert-Equal (Get-Sums $s2) (Get-Sums $s) 'counts after a restart'
}
Test-Case 'forget: the text stays out when all transcripts are read again, also after a crash or with one damaged list' {
    foreach ($case in 'sessions gone', 'all rows gone', 'list damaged', 'list gone, then sessions gone', 'crash') {
        $e = New-TestEnv
        Write-SecretFixture $e $T0
        $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
        $old = Join-Path $e.Root 'old'; Copy-Item -LiteralPath $e.DataDir -Destination $old -Recurse
        [void][CcDash.Analytics]::new($s).ForgetCard('SX', $null, (Get-NowMs))
        $sums = Get-Sums $s
        $in = { param($n) Join-Path $e.DataDir $n }
        switch ($case) {
            'sessions gone' { Remove-Item -LiteralPath (& $in 'sessions.json') }
            'all rows gone' { 'sessions.json', 'state.json', 'steps.tsv', 'events.tsv' | ForEach-Object { Remove-Item -LiteralPath (& $in $_) } }
            'list damaged' { [IO.File]::WriteAllText((& $in 'forgotten.json'), '{"sess') }
            'list gone, then sessions gone' {
                Remove-Item -LiteralPath (& $in 'forgotten.json')
                [void](New-LoadedStore $e)
                Remove-Item -LiteralPath (& $in 'sessions.json')
            }
            # The list was written, the rest not. A damaged copy is still there.
            'crash' {
                Copy-Item -LiteralPath (Join-Path $old 'sessions.json') -Destination (& $in 'sessions.json.bad')
                'sessions.json', 'state.json', 'steps.tsv', 'events.tsv' | ForEach-Object { Copy-Item -LiteralPath (Join-Path $old $_) -Destination (& $in $_) -Force }
            }
        }
        $s2 = New-LoadedStore $e; [void]$s2.Scan($null); $s2.Flush()
        Assert-NoTrace $e $case
        Assert-Equal (Get-Sums $s2) $sums "$case : counts"
        Assert-Equal $s2.Sessions['OK'].Title 'Plain title' "$case : the other session"
    }
}
Test-Case 'forget: a session that is used again is a normal one, without its old text' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void][CcDash.Analytics]::new($s).ForgetCard('SX', $null, ($T0 + $MS_HOUR))
    $cwd = 'C:\work\secretproj'
    Add-Lines (Get-TranscriptPath $e 'SX' 'C--work-secretproj') @(
        (New-UserLine -Sid SX -Uuid sxu2 -Ts ($T0 + 2 * $MS_HOUR) -Cwd $cwd -Branch 'new-branch'), (New-TitleLine 'SX' 'New title'),
        (New-EditResultLine -Sid SX -Uuid sxe4 -Ts ($T0 + 2 * $MS_HOUR - 1) -Cwd $cwd -Result @{ filePath = "$cwd\new.txt"; structuredPatch = @((New-Patch @('+e'))) }))
    Assert-Equal $s.Scan($null) 2 'only the new lines are read'
    foreach ($x in $s, (New-LoadedStore $e)) {
        $m = $x.Sessions['SX']
        Assert-Equal "$($m.Title)|$($m.Branch)|$($m.Cwd)|$($m.IsForgotten)" "New title|new-branch|$cwd|False" 'the new text'
        Assert-Equal $x.ProjCwd('SX', $null) $cwd 'its project'
        $files = @(Get-Ev $x 'e' | ForEach-Object File)
        Assert-Equal @($files | Where-Object { $_ -like '*secret?.txt' }).Count 0 'old file names stay out'
        Assert-True ($files -contains "$cwd\new.txt") 'the new file has its name'
        $s.Flush()
    }
    $an = [CcDash.Analytics]::new($s)
    Assert-Equal (@((ConvertTo-Plain ($an.Diff('SX'))).files).path -join '|') 'new.txt' 'the changes panel has only the new edit'
    # By age later: what is new since then goes too.
    $e.Cfg.ForgetAfterDays = 1
    $an.ForgetOld($T0 + 9 * $MS_DAY)
    $m = $s.Sessions['SX']
    Assert-Equal "$($m.IsForgotten)|$($m.Title)|$([bool]$m.File)" 'True||False' 'forgotten by age'
    Assert-NoTrace $e 'the old and the new text' 'secret|new.(title|branch|txt)'
}
Test-Case 'forget: an old title stays out when a session that is used again is read from its start' {
    foreach ($title in '', 'New title') {
        $e = New-TestEnv
        Write-SecretFixture $e $T0
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        [void][CcDash.Analytics]::new($s).ForgetCard('SX', $null, ($T0 + $MS_HOUR))
        # It goes on in a folder that is not the one of its transcript.
        $file = Get-TranscriptPath $e 'SX' 'C--work-secretproj'
        Add-Lines $file @((New-UserLine -Sid SX -Uuid sxu2 -Ts ($T0 + 2 * $MS_HOUR) -Cwd 'C:\elsewhere' -Branch 'main'))
        if ($title) { Add-Lines $file @((New-TitleLine 'SX' $title)) }
        [void]$s.Scan($null); $s.Flush()
        Assert-Equal $s.ProjCwd('SX', $null) 'C:\elsewhere' 'new use is not under the forgotten sessions'
        Remove-Item -LiteralPath (Join-Path $e.DataDir 'state.json')
        $s2 = New-LoadedStore $e; [void]$s2.Scan($null); $s2.Flush()
        Assert-Equal "$($s2.Sessions['SX'].Title)" $title 'title after the new read'
        Assert-NoTrace $e 'the old text' 'secret.(title|branch)|secret\d'
    }
}
Test-Case 'forget: a session that lost its entry can be forgotten too' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    Remove-Item -LiteralPath (Join-Path $e.DataDir 'sessions.json')
    Remove-Item -LiteralPath (Join-Path $e.ClaudeDir 'projects\C--work-secretproj') -Recurse
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    Assert-True (-not $s.Sessions.ContainsKey('SX')) 'fixture: only rows are left'
    Assert-Equal ([CcDash.Analytics]::new($s).ForgetCard('SX', $null, (Get-NowMs)) -join ',') 'SX' 'forgotten'
    Assert-NoTrace $e 'after it'
}
Test-Case 'forget: refused while the file of a running session cannot be read' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $dir = Join-Path $e.ClaudeDir 'sessions'; [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir "$PID.json"), '{"pid"')
    $msg = ''; try { [void]$an.ForgetCard('SX', $null, (Get-NowMs)) } catch { $msg = "$_" }
    Assert-True ($msg -like '*running sessions cannot be read*') $msg
    # A file that a dead process left does not count.
    Rename-Item -LiteralPath (Join-Path $dir "$PID.json") '2147483646.json'
    Assert-Equal ($an.ForgetCard('SX', $null, (Get-NowMs)) -join ',') 'SX' 'forgotten'
}
Test-Case 'forget: a second try after a failed save writes the files, also rows that were replaced' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    $rows = Join-Path $e.DataDir 'events.tsv'
    # An older row of an edit that now counts for OK.
    [IO.File]::WriteAllText($rows, "$T0`tSX`te`tmoved:e`t1`t0`t0`tC:\work\secretproj\moved.txt`n$T0`tOK`te`tmoved:e`t1`t0`t0`tC:\work\alpha\moved.txt`n" + [IO.File]::ReadAllText($rows))
    $s = New-LoadedStore $e; $an = [CcDash.Analytics]::new($s)
    $held = [IO.File]::Open($rows, 'Open', 'Read', 'Read')
    try {
        foreach ($try in 1, 2) { $failed = $false; try { [void]$an.ForgetCard('SX', $null, (Get-NowMs)) } catch { $failed = $true }; Assert-True $failed "try $try does not say that it is done" }
    }
    finally { $held.Dispose() }
    Assert-Equal ($an.ForgetCard('SX', $null, (Get-NowMs)) -join ',') 'SX' 'the third try'
    Assert-NoTrace $e 'after it'
}
Test-Case 'forget: an old copy that cannot be deleted is an error, and goes with a later save' {
    $e = New-TestEnv
    Write-SecretFixture $e $T0
    $s = New-LoadedStore $e; [void]$s.Scan($null); $s.Flush()
    $bad = Join-Path $e.DataDir 'sessions.json.bad'
    Copy-Item -LiteralPath (Join-Path $e.DataDir 'sessions.json') -Destination $bad
    $an = [CcDash.Analytics]::new($s)
    $held = [IO.File]::Open($bad, 'Open', 'Read', 'Read')
    try {
        foreach ($try in 1, 2) {
            $msg = ''; try { [void]$an.ForgetCard('SX', $null, (Get-NowMs)) } catch { $msg = "$_" }
            Assert-True ($msg -like '*cannot be deleted now*') "try $try : $msg"
        }
    }
    finally { $held.Dispose() }
    [void]$s.Scan($null)
    Assert-NoTrace $e 'after the next scan'
}
Test-Case 'forget: by age removes the text of old sessions, also pinned ones, keeps the counts, and is off by default' {
    $e = New-TestEnv
    $now = Get-NowMs
    Write-SecretFixture $e ($now - 40 * $MS_DAY)
    Add-Lines (Get-TranscriptPath $e 'NEW') @((New-TitleLine 'NEW' 'Recent'), (New-StdStepLine -Sid NEW -Ts ($now - 20 * $MS_DAY) -MsgId newm))
    Add-Lines (Get-TranscriptPath $e 'RUN') @((New-TitleLine 'RUN' 'Open'), (New-StdStepLine -Sid RUN -Ts ($now - 40 * $MS_DAY) -MsgId runm))
    Write-LiveSession $e "$PID.json" $PID 'RUN' 'idle'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $an = [CcDash.Analytics]::new($s)
    $an.ForgetOld($now)
    Assert-Equal $s.Sessions['SX'].Title 'Secret title' 'off by default'
    $e.Cfg.ForgetAfterDays = 30
    # Links are found by title and in the transcript: not before all are checked.
    $keep = [CcDash.Store]::LinkBudgetMs; [CcDash.Store]::LinkBudgetMs = 0
    try {
        $late = New-Store $e; [void]$late.Scan($null)
        Assert-True $late.LinksPending 'fixture: links are left to check'
        [CcDash.Analytics]::new($late).ForgetOld($now)
        Assert-Equal $late.Sessions['SX'].Title 'Secret title' 'waits for the links'
    }
    finally { [CcDash.Store]::LinkBudgetMs = $keep }
    $before = "$($s.Steps.Count) $(($s.Steps.Values | Measure-Object Raw -Sum).Sum)"
    $an.ForgetOld($now)
    Assert-Equal "$($s.Steps.Count) $(($s.Steps.Values | Measure-Object Raw -Sum).Sum)" $before 'steps and tokens stay'
    Assert-Equal "$($s.Sessions['SX'].Name)|$($s.Sessions['SX'].Branch)" 'Forgotten session|' 'the old one'
    Assert-Equal "$($s.Sessions['NEW'].Title)|$($s.Sessions['RUN'].Title)" 'Recent|Open' 'not the recent one, and not one that is open'
    Assert-NoTrace $e 'all of it'
    Assert-True (@(Get-Ev $s 't' | ForEach-Object File) -ccontains 'Edit') 'own tools keep their name'
    $row = @((ConvertTo-Plain $an.Live([string[]]@('SX'))).sessions) | Where-Object sid -EQ 'SX'
    Assert-Equal @($row).Where({ $_ }).Count 0 'a pinned one has no card'
    Assert-Equal (ConvertTo-Plain $an.Session('SX')).forgotten $true 'nothing is left to forget'
}
Test-Case 'forget: by age leaves a session whose transcript or live file cannot be read' {
    $e = New-TestEnv
    $now = Get-NowMs
    Write-SecretFixture $e ($now - 40 * $MS_DAY)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $e.Cfg.ForgetAfterDays = 30
    $an = [CcDash.Analytics]::new($s)
    # New use that the scan cannot read.
    $file = Get-TranscriptPath $e 'SX' 'C--work-secretproj'
    Add-Lines $file @((New-StdStepLine -Sid SX -Ts ($now - $MS_HOUR) -MsgId late -Cwd 'C:\work\secretproj'))
    $held = [IO.File]::Open($file, 'Open', 'Read', 'None')
    try { [void]$s.Scan($null); $an.ForgetOld($now) } finally { $held.Dispose() }
    Assert-Equal $s.Sessions['SX'].Title 'Secret title' 'transcript locked'
    [void]$s.Scan($null); $an.ForgetOld($now)
    Assert-Equal $s.Sessions['SX'].Title 'Secret title' 'used an hour ago, with old lines too'
    $dir = Join-Path $e.ClaudeDir 'sessions'; [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText((Join-Path $dir "$PID.json"), '{"pid"')
    $msg = ''; try { $an.ForgetOld($now + 60 * $MS_DAY) } catch { $msg = "$_" }
    Assert-True ($msg -like '*running sessions cannot be read*') $msg
    Assert-Equal $s.Sessions['SX'].Title 'Secret title' 'live file unreadable'
    Remove-Item -LiteralPath (Join-Path $dir "$PID.json")
    Rename-Item -LiteralPath (Join-Path $e.ClaudeDir 'projects') 'moved'
    [void]$s.Scan($null); $an.ForgetOld($now + 60 * $MS_DAY)
    Assert-Equal $s.Sessions['SX'].Title 'Secret title' 'no transcripts folder'
}
Test-Case 'forget: a chat that goes on after it was forgotten is still linked to it' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 40 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'OA') @((New-TitleLine 'OA' 'Main'), (New-UserLine -Sid OA -Uuid oau -Ts $t), (New-UserLine -Sid OA -Uuid end -Ts ($t + 1000)), (New-StdStepLine -Sid OA -Ts ($t + 2000) -MsgId oam))
    [IO.File]::SetCreationTimeUtc((Get-TranscriptPath $e 'OA'), [DateTimeOffset]::FromUnixTimeMilliseconds($t).UtcDateTime)
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $e.Cfg.ForgetAfterDays = 30
    [CcDash.Analytics]::new($s).ForgetOld($now)
    Assert-True $s.Sessions['OA'].IsForgotten 'fixture: forgotten'
    # The new transcript repeats the end of the old one, under its own id.
    Add-Lines (Get-TranscriptPath $e 'NA') @((New-TitleLine 'NA' 'Main'), (New-UserLine -Sid NA -Uuid end -Ts ($t + 1000)), (New-StdStepLine -Sid NA -Ts $now -MsgId nam))
    [void]$s.Scan($null)
    Assert-Equal "$($s.ParentOf('NA').Item2) $($s.RootOf('NA'))" 'continuation OA' 'so an incognito setting still counts'
    Assert-True ($null -eq $s.Sessions['OA'].File) 'the path is not kept'
}
Test-Case 'forget: by age, a chat that goes on keeps the name and project of its newer part in reports' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 40 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'OA') @((New-TitleLine 'OA' 'Main'), (New-UserLine -Sid OA -Uuid oau -Ts $t), (New-StdStepLine -Sid OA -Ts ($t + 1000) -MsgId oam))
    Add-Lines (Get-TranscriptPath $e 'NA') @((New-TitleLine 'NA' 'Main'), (New-UserLine -Sid OA -Uuid oau -Ts $t), (New-UserLine -Sid NA -Uuid nau -Ts ($now - $MS_DAY)), (New-StdStepLine -Sid NA -Ts ($now - $MS_DAY) -MsgId nam))
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    $project = $s.ProjectLabel($s.ProjCwd('NA', $null))
    $e.Cfg.ForgetAfterDays = 30
    $an = [CcDash.Analytics]::new($s); $an.ForgetOld($now)
    Assert-Equal "$($s.Sessions['OA'].IsForgotten) $($s.Sessions['NA'].IsForgotten) $($s.RootOf('NA'))" 'True False OA' 'fixture: only the old part'
    $row = @((ConvertTo-Plain ($an.Report(($now - 60 * $MS_DAY), $now, 0, $null, 'all'))).sessionsAll)
    Assert-Equal "$($row.Count) $($row[0].sid) $($row[0].root) $($row[0].name) $($row[0].project) $($row[0].parts)" "1 NA OA Main $project 2" 'one row for the chat'
}
Test-Case 'forget: a card goes with its older parts, forks and helpers, but not with pinned or running ones' {
    $e = New-TestEnv
    $now = Get-NowMs
    $t = $now - 20 * $MS_DAY
    Add-Lines (Get-TranscriptPath $e 'OA') @((New-TitleLine 'OA' 'Main'), (New-UserLine -Sid OA -Uuid oau -Ts $t), (New-StdStepLine -Sid OA -Ts ($t + 1000) -MsgId oam))
    Add-Lines (Get-TranscriptPath $e 'NA') @((New-TitleLine 'NA' 'Main'), (New-UserLine -Sid OA -Uuid oau -Ts $t), (New-UserLine -Sid NA -Uuid nau -Ts ($now - $MS_DAY)), (New-StdStepLine -Sid NA -Ts ($now - $MS_DAY) -MsgId nam))
    foreach ($id in 'F1', 'F2', 'F3') { Add-Lines (Get-TranscriptPath $e $id) @((New-TitleLine $id 'Main (fork)'), (New-StdStepLine -Sid $id -Ts ($now - $MS_HOUR) -MsgId "m$id")) }
    foreach ($id in 'H1', 'ELSE') { Add-Lines (Get-TranscriptPath $e $id) @((New-TitleLine $id "Name of $id"), (New-StdStepLine -Sid $id -Ts ($now - $MS_HOUR) -MsgId "m$id")) }
    Write-LiveSession $e "$PID.json" $PID 'F3' 'idle'
    $s = New-LoadedStore $e; [void]$s.Scan($null)
    [void]$s.SetHelperOf('H1', 'NA')
    $an = [CcDash.Analytics]::new($s)
    $up = $s.ParentOf('F2').Item1
    Assert-True ($up -in 'OA', 'NA') 'F2 is found by title'
    Assert-Equal $an.ForgetCard('F3', $null, $now).Count 0 'a running session is refused'
    Assert-Equal $an.ForgetCard('none', $null, $now) $null 'an unknown one too'
    Assert-SetEqual $an.ForgetCard('NA', [string[]]@('F2', 'NA'), $now) @('NA', 'OA', 'F1', 'H1') 'the whole card'
    foreach ($x in $s, (New-LoadedStore $e)) {
        foreach ($id in 'F1', 'F2', 'F3') { Assert-Equal "$($x.ParentOf($id).Item1) $($x.ParentOf($id).Item2)" "$up fork" "$id keeps its link without the title" }
    }
    $rows = @((ConvertTo-Plain $an.Live([string[]]@('NA', 'OA', 'F2'))).sessions)
    Assert-SetEqual @($rows | ForEach-Object sid) @('F2', 'F3', 'ELSE') 'cards'
    # The links are also there when sessions.json is lost.
    Remove-Item -LiteralPath (Join-Path $e.DataDir 'sessions.json')
    $x = New-LoadedStore $e; [void]$x.Scan($null)
    Assert-Equal "$($x.ParentOf('NA').Item1) $($x.ParentOf('NA').Item2)|$($x.Sessions['H1'].HelperOf)" 'OA continuation|NA' 'links after a full read'
    Assert-Equal "$($x.ParentOf('F2').Item1) $($x.ParentOf('F2').Item2)" "$up fork" 'also of a fork that stayed'
}
Test-Case 'forget: another continuation with a card of its own stays, and so does what it goes on from' {
    foreach ($how in 'pinned', 'running') {
        $e = New-TestEnv
        $now = Get-NowMs; $t = $now - 2 * $MS_DAY
        Add-Lines (Get-TranscriptPath $e 'A') @((New-UserLine -Sid A -Uuid au -Ts $t), (New-StdStepLine -Sid A -Ts ($t + 1000) -MsgId am))
        # B and C both go on from A. C is the newest.
        foreach ($x in @('B', 1), @('C', 2)) {
            $at = $t + $x[1] * $MS_HOUR
            Add-Lines (Get-TranscriptPath $e $x[0]) @((New-UserLine -Sid A -Uuid au -Ts $t), (New-UserLine -Sid $x[0] -Uuid "u$($x[0])" -Ts $at), (New-StdStepLine -Sid $x[0] -Ts $at -MsgId "m$($x[0])"))
        }
        if ($how -eq 'running') { Write-LiveSession $e "$PID.json" $PID 'C' 'idle' }
        $s = New-LoadedStore $e; [void]$s.Scan($null)
        foreach ($id in 'B', 'C') { Assert-Equal "$($s.ParentOf($id).Item1) $($s.ParentOf($id).Item2)" 'A continuation' "fixture: $id" }
        [string[]]$pins = @(if ($how -eq 'pinned') { 'C' })
        $an = [CcDash.Analytics]::new($s); $why = ''
        Assert-Equal $an.ForgetCard('A', $pins, $now, [ref]$why).Count 0 "$how : not through its older part"
        Assert-Equal $why $how 'the reason'
        Assert-Equal ($an.ForgetCard('B', $pins, $now) -join ',') 'B' $how
    }
}
Test-Case 'server: forgets a card, by age too, and still answers when the list cannot be written' {
    $e = New-TestEnv
    Write-SecretFixture $e ((Get-NowMs) - 40 * $MS_DAY)
    foreach ($id in 'P1', 'P2', 'RUN') { Add-Lines (Get-TranscriptPath $e $id) @((New-TitleLine $id "Name of $id"), (New-StdStepLine -Sid $id -Ts ((Get-NowMs) - $MS_HOUR) -MsgId "m$id")) }
    Add-Lines (Get-TranscriptPath $e 'F') @((New-TitleLine 'F' 'Name of P1 (fork)'), (New-StdStepLine -Sid F -Ts ((Get-NowMs) - $MS_HOUR) -MsgId mf))
    Write-LiveSession $e "$PID.json" $PID 'RUN' 'idle'
    $e.Cfg.ForgetAfterDays = 30
    # A folder in its place: the list cannot be written.
    $list = Join-Path $e.DataDir 'forgotten.json'; [void][IO.Directory]::CreateDirectory($list)
    $web = Start-WebServer $e
    try {
        Assert-Equal (Invoke-Web $web '/api/live' -SignedIn).code 200 'answers without the list'
        Assert-Equal $web.store.Sessions['SX'].Title 'Secret title' 'nothing is half done'
        [IO.Directory]::Delete($list)
        $r = Invoke-Web $web '/api/forget?sid=RUN' 'POST' -SignedIn
        Assert-Equal $r.code 409 'a running one is refused'
        $r = Invoke-Web $web '/api/forget?sid=P1&pins=P2,F' 'POST' -SignedIn
        Assert-Equal "$($r.code) $(($r.text | ConvertFrom-Json).sessions -join ',')" '200 P1' 'the pinned fork stays'
        Assert-NoTrace $e 'the card' 'Name of P1"'
        $until = [DateTime]::UtcNow.AddSeconds(25)
        while (-not $web.store.Sessions['SX'].IsForgotten -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500; [void](Invoke-Web $web '/api/live' -SignedIn) }
        Assert-NoTrace $e 'by age, at a later full scan' 'secret.(title|branch)|secret\d'
    }
    finally { Stop-WebServer $web }
}

Test-Case 'page: forget asks first, then drops the pin, the folder and the details' {
    Invoke-Page @'
var said = '', yes = false;
window.confirm = function (t) { said = t; return yes; };
window.alert = function (t) { said = t; };
pins = ['S1', 'P2'];
privacy = { S1: { on: true, name: 'x', projectKey: 'c:\\work\\alpha' }, S2: { on: true, hideProject: true, below: true, projectKey: 'c:\\work\\beta' } };
var removed = 0; fitSessions = function () { };
cards.set('S1', { el: { remove: function () { removed++; }, classList: new El('div').classList }, main: new El('button') });
buildDetail(); detailSid = 'S1'; $('detail').hidden = false;
renderDetail({ sid: 'S1', live: true }); assert.strictEqual(D.btnForget.disabled, true);
renderDetail({ sid: 'S1', forgotten: true }); assert.strictEqual(D.btnForget.disabled, true);
renderDetail({ sid: 'S1', projectKey: 'c:\\work\\alpha' }); assert.strictEqual(D.btnForget.disabled, false);
selectedProjects = ['c:\\work\\alpha', 'c:\\work\\old', 'c:\\work\\gamma'];
D.btnForget.click(); await settle();
assert.strictEqual(asked.length, 0); assert(/cannot undo/.test(said));
yes = true;
D.btnForget.click(); await settle();
var r = asked.filter(function (x) { return x.url.indexOf('/api/forget') === 0; })[0];
assert.strictEqual(r.url, '/api/forget?sid=S1&pins=P2');
await answer(r, { error: 'running' }, 409);
assert(/is running/.test(said));
renderDetail({ sid: 'S1', forgotten: true, projectKey: 'c:\\work\\alpha', keys: [{ root: 'S1', projectKey: 'c:\\work\\old' }] }); assert.strictEqual(D.btnForget.disabled, false); assert.strictEqual(pins.join(), 'S1,P2'); assert.strictEqual($('detail').hidden, false);
D.btnForget.click(); await settle();
await answer(asked.filter(function (x) { return x.url.indexOf('/api/forget') === 0; })[0], { ok: true, sessions: ['S1', 'S2'] });
assert.strictEqual(pins.join(), 'P2'); assert.strictEqual($('detail').hidden, true);
var kept = window.localStorage.getItem('ccdash_incognito');
assert(kept.indexOf('alpha') < 0 && kept.indexOf('beta') > 0, kept);
assert.strictEqual(selectedProjects.join(), 'c:\\work\\gamma');
assert(window.sessionStorage.getItem(SESSION_KEY).indexOf('alpha') < 0);
assert.strictEqual($('forget-status').textContent, 'The session was forgotten.', said);
assert.strictEqual(removed + ' ' + cards.has('S1'), '1 false');
'@
}

Test-Case 'page: the sessions panel is always whole card columns wide' {
    Invoke-Page @'
var edge = 50, width = 1000, space = 0, shown = true, wide = true;
var W = function (n) { return n * 392 - 8 + edge; };
// The default share, at window widths from 1100 px up.
assert.strictEqual([1070, 1250, 1890, 2530, 3410].map(function (s) { return cardColumns(SESSIONS_SHARE * s, s, edge); }).join(' '), '1 2 3 4 5');
for (var s = 1070; s < 5000; s += 7) {
  for (var share = 0; share <= 1; share += 0.05) {
    var n = cardColumns(share * s, s, edge);
    assert(n >= 1 && s - W(n) >= RIGHT_MIN, 'space for the right column: ' + share + ' of ' + s);
  }
}
// The panels on the page: the size of the sessions panel follows its CSS variable.
var live = $('view-live'), handle = $('split-col');
document.querySelector = function (sel) {
  if (sel.charAt(0) === '#') return null;   // no session card
  var w = parseFloat(live.style['--w-sessions']) || width;
  if (sel === '.sessions-scroll') return { clientWidth: w - (edge - 17) };
  var box = sel === '.sessions-panel' ? { left: 10, right: 10 + w, width: w } : { left: 20 + w, right: 10 + space, width: space - w - 10 };
  if (!wide) box = { left: 10, right: 10 + space, width: space };   // one below the other
  if (!shown) box = { left: 0, right: 0, width: 0 };
  return { getBoundingClientRect: function () { return box; } };
};
var cols = function () { return handle.attrs['aria-valuetext'] + ' ' + live.style['--w-sessions']; };
space = 2530; fitSessions();
assert.strictEqual(cols(), '4 card columns ' + W(4) + 'px');
assert(!prefs.layout || prefs.layout.col === undefined, 'the default is not saved');
stepSessions(-1); assert.strictEqual(cols(), '3 card columns ' + W(3) + 'px');
stepSessions(1); stepSessions(1); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px');
stepSessions(1); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px', 'no more space');
for (var i = 0; i < 9; i++) stepSessions(-1);
assert.strictEqual(cols(), '1 card column ' + W(1) + 'px');
// A drag to a place between two columns.
setSplit('col', (W(3) + 150) / space); assert.strictEqual(cols(), '3 card columns ' + W(3) + 'px');
setSplit('col', (W(3) + 250) / space); assert.strictEqual(cols(), '4 card columns ' + W(4) + 'px');
// Another window size and back gives the same columns.
space = 3410; fitSessions(); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px');
space = 2530; fitSessions(); assert.strictEqual(cols(), '4 card columns ' + W(4) + 'px');
setSplit('col', null); assert.strictEqual(cols(), '4 card columns ' + W(4) + 'px');
// A share that an older version saved.
prefs.layout = { col: 0.8 }; fitSessions(); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px');
// A narrow window and the report view change nothing.
wide = false; space = 900; fitSessions(); stepSessions(-1); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px', 'narrow');
wide = true; shown = false; fitSessions(); stepSessions(-1); assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px', 'hidden');
assert.strictEqual(prefs.layout.col, 0.8);
// Closing the detail panel gives its space back.
shown = true; space = 2530; prefs.layout = {}; fitSessions(); space = 3410; $('detail').hidden = false; closeDetail();
assert.strictEqual(cols(), '5 card columns ' + W(5) + 'px', 'detail closed');
'@
    $css = Get-Content -Raw (Join-Path $RepoRoot 'www\style.css')
    Assert-True ($css.Contains('minmax(min(100%, 384px), 384px)')) 'CARD_W is the card width in style.css'
    Assert-True ($css.Contains('.session-list { gap: 8px; column-gap: 8px; }')) 'CARD_GAP is the gap in style.css'
}
Test-Case 'page: numbers, money, times and changes are written with the right size and unit' {
    Invoke-Page @'
function all(f, list) { return list.map(function (x) { return f(x); }).join(' | '); }
var S = 1000, M = 60 * S, H = 60 * M;
assert.strictEqual(all(fmtC, [0, 950, 1234, 78000, 999400, 999950, 1.5e6, 2e9, -1234]), '0 | 950 | 1.23k | 78k | 999k | 1M | 1.5M | 2B | -1.23k');
assert.strictEqual(all(fmtN, [1234, 999999, 1000000]), '1,234 | 999,999 | 1M');
assert.strictEqual(all(fmtUsd, [0, 0.0004, 0.045, 0.1, 12.34, 999.996, 1234.4, 2.5e6, -3, '–']), '$0 | <$0.001 | $0.045 | $0.10 | $12.34 | $1,000 | $1,234 | $2.5M | -$3.00 | –');
assert.strictEqual(all(fmtDur, [59 * S, 5 * M, 125 * M, 25 * H, 51 * H]), '0m | 5m | 2h 5m | 1d 1h | 2d 3h');
assert.strictEqual(all(fmtMS, [0, 59001, 65 * S, 3661 * S]), '0:00 | 1:00 | 1:05 | 1:01:01');
assert.strictEqual(all(leftText, [120000, 120001, 59 * M]), '2:00 | 3 min | 59 min');
assert.strictEqual(all(function (d) { return ago(clock - d); }, [44 * S, 5 * M, 185 * M, 23 * H, 47 * H]), 'just now | 5m ago | 3h 5m ago | 23h 0m ago | 1d ago');
assert.strictEqual(all(fmtRate, [0.875, null]), '87.5% | –');
assert.strictEqual([change(50, 75), change(200, 100), change(200, 199), change(0, 5), change(0, 0)].join(' | '), '+50% | −50% | −0.5% | new | –');
assert.strictEqual([ppChange(0.5, 0.625), ppChange(0.5, 0.25), ppChange(0.5, 0.5)].join(' | '), '+12.5 pt | −25.0 pt | 0.0 pt');
// Dates: the text, and the value of a date field, which must give the same time back.
var t = new Date(2026, 0, 5, 7, 8).getTime();
assert.strictEqual([dayKey(t), fmtDateTime(t), fmtWhen(t), fmtWhen(clock)].join(' | '), '2026-01-05 | 5 Jan 2026 07:08 | 5 Jan 07:08 | 12:00');
assert.strictEqual(toLocalInput(t), '2026-01-05T07:08');
assert.strictEqual(fromLocalInput(toLocalInput(t)), t);
assert.strictEqual(toLocalInput(0) + fromLocalInput(''), '0');
'@
}
Test-Case 'page: a plan gauge says what is read and what is estimated, and compares with an even pace' {
    Invoke-Page @'
function five(more) {
  return gaugeModel(Object.assign({ active: true, start: clock - HOUR, end: clock + 4 * HOUR, source: 'plan', pct: 30, planPct: 30, capturedAt: clock, valueUsd: 3, planValueUsd: 3, budgetUsd: 10 }, more), 'fiveHourBudgetUsd', true, true);
}
var m = five();
assert.strictEqual([m.pct, m.val, m.tick, m.tone, m.foot].join(' | '), '30% | $3.00 / $10.00 | 20 |  | resets in 4h 0m, above even pace');
assert.ok(/, below even pace$/.test(five({ pct: 15 }).foot));
assert.strictEqual(five({ source: 'estimate' }).pct, '~30%');
assert.ok(/, estimate$/.test(five({ source: 'estimate' }).foot));
assert.strictEqual(five({ resetAfterReading: true, resetAt: clock, pct: 5 }).pct, '~5.0%');
assert.strictEqual(five({ pct: 100, capped: true, sinceUsd: 2 }).pct, '100%+');
assert.strictEqual([74, 75, 89, 90].map(function (p) { return five({ pct: p }).tone; }).join(), ',warn,warn,danger');
// The plan counts the use at another rate (promotion, Fable): the budget next to the value is at list prices too.
m = five({ planValueUsd: 1.5, rate: 0.5, rateUntil: clock + HOUR, budgetUsd: 180, listBudgetUsd: 360, rated: true });
assert.strictEqual(m.val, '$3.00 / ~$360');
assert.ok(/Weighted value \$1\.50 of a \$180\.00 budget\./.test(m.title) && / ~\$360 is about what the whole window is worth/.test(m.title), m.title);
assert.strictEqual(five({ planValueUsd: 7.5, hasFable: true, budgetUsd: 1000, listBudgetUsd: 400 }).val, '$3.00 / ~$400', 'Fable, no promotion');
assert.ok(/with the same share of Fable as so far/.test(five({ planValueUsd: 7.5, hasFable: true, budgetUsd: 1000, listBudgetUsd: 400 }).title));
m = five({ valueUsd: 0, planValueUsd: 0, rate: 0.5, rateUntil: clock + HOUR, budgetUsd: 180, listBudgetUsd: 360 });
assert.ok(m.val === '$0 / ~$360' && /Weighted value \$0 of a \$180\.00 budget\./.test(m.title), 'no use yet: ' + m.title);
assert.strictEqual(five({ listBudgetUsd: 10 }).val, '$3.00 / $10.00', 'nothing to convert');
assert.strictEqual(five({ planValueUsd: 1.5, rate: 0.5, budgetUsd: null }).val, '$3.00', 'no budget');
// A per-model gauge.
function fable(more) {
  return modelGaugeModel(Object.assign({ name: 'Fable', current: true, resetKnown: true, start: clock - DAY, end: clock + 6 * DAY, planPct: 20, capturedAt: clock, valueUsd: 80, sinceUsd: 0 }, more));
}
assert.strictEqual(fable({ listBudgetUsd: 400.12 }).val, '$80.00 / ~$400');
assert.ok(/ ~\$400 is about what the whole limit is worth/.test(fable({ listBudgetUsd: 400.12 }).title));
assert.strictEqual(fable({ listBudgetUsd: null }).val, '$80.00');
// The time of a limit reset: the nearest day in the range, never a time after the range.
function at(d, hh, mm) { return new Date(2026, 2, d, hh, mm).getTime(); }
assert.strictEqual(parseTimeIn('11:00', at(8, 10, 0), at(10, 9, 0), at(9, 12, 0)), at(9, 11, 0));
assert.strictEqual(parseTimeIn('9:30', at(8, 10, 0), at(10, 9, 0), at(10, 8, 0)), at(9, 9, 30));
assert.strictEqual(parseTimeIn('9:30', at(9, 10, 0), at(10, 9, 0), at(10, 8, 0)), null);
assert.strictEqual(parseTimeIn('24:00', at(8, 10, 0), at(10, 9, 0), at(9, 12, 0)), null);
'@
}
Test-Case 'page: no amount and no hidden project is left in a report, in the details or in the choice of projects' {
    Invoke-Page @'
var HUSH = 'c:\\work\\hush', FINE = 'c:\\work\\fine';
// A hides its project. B is incognito too, shows its real name and project, and works in the folder that A hides.
privacy = { A: { on: true, hideProject: true, projectKey: HUSH, below: true }, B: { on: true, real: { name: true, project: true } } };
var r = applyPrivacy('/api/report', { projectsFilter: [HUSH, FINE], sessionsAll: [{ sid: 'B', name: 'b', project: 'Hush', projectKey: HUSH, valueUsd: 7.77, recacheUsd: 7.77, perPeriod: [7.77, 7.77] }] });
assert.strictEqual(r.projectsFilter.join(), FINE);
assert.strictEqual(r.sessionsAll[0].project, 'Private');
// The row of a hidden project: its name, the parts added up, and no row when one of the entries hides the amount.
var rows = function (more) {
  privacy = Object.assign({ A: { on: true, hideProject: true, projectKey: HUSH, below: true, name: 'Mine', project: '', real: { cost: true } } }, more);
  return applyPrivacy('/api/report', { projectsAll: [{ project: 'Fine', projectKey: FINE, valueUsd: 5, sessions: 1 }, { project: 'Hush', projectKey: HUSH, valueUsd: 4, sessions: 2, steps: 3, raw: 9, valueMix: { input: 1, output: 3 } },
    { project: 'Hush sub', projectKey: HUSH + '\\sub', valueUsd: 2, sessions: 1, steps: 1, raw: 1, valueMix: { input: 2, output: 0 } }] });
};
var brief = function (d) { return d.projectsAll.map(function (p) { return p.project + ' ' + p.valueUsd; }).join() + (d.projectsLeftOut ? ' cut' : ''); };
assert.deepStrictEqual(rows().projectsAll[0], { project: 'Mine', projectKey: null, valueUsd: 6, sessions: 3, steps: 4, raw: 10, valueMix: { input: 3, output: 3 } });
assert.strictEqual(brief(rows()), 'Mine 6,Fine 5');
assert.strictEqual(brief(rows({ C: { on: true, hideProject: true, projectKey: HUSH + '\\sub', project: 'Deep', reportCost: true } })), 'Fine 5,Mine 4,Deep 2');
assert.strictEqual(brief(rows({ C: { on: true, hideProject: true, projectKey: HUSH, below: true, cost: '$5' } })), 'Fine 5 cut');
assert.strictEqual(brief(rows({ C: { on: true, projectKey: HUSH } })), 'Fine 5,Mine 2 cut', 'the total would give away the amount of the other chat');
assert.strictEqual(brief(rows({ C: { on: true, projectKey: HUSH, reportCost: true } })), 'Mine 6,Fine 5');
assert.strictEqual(brief(applyPrivacy('/api/report', rows())), 'Fine 5 cut', 'masked again: no row until the new report comes');
assert.strictEqual(brief(rows({ C: { on: true, hideProject: true, projectKey: FINE, real: { name: true, cost: true }, name: 'old text' } })), 'Mine 6,Private 5');
privacy = { A: { on: true, hideProject: true, projectKey: HUSH, below: true }, B: { on: true, real: { name: true, project: true } } };
assert.strictEqual(JSON.stringify(r).indexOf('7.77'), -1);
// The first part of the chat was forgotten by age, so the row is the newer part. The setting is under the first one's id.
r = applyPrivacy('/api/report', { sessionsAll: [{ sid: 'NEW', root: 'A', name: 'secret', project: 'Fine', projectKey: FINE, valueUsd: 1, perPeriod: [1] }] });
assert.strictEqual(JSON.stringify(r).indexOf('secret'), -1);
var part = function () { return { steps: 1, raw: 1, valueUsd: 7.77 }; };
var detail = function () {
  return { sid: 'B', root: 'B', name: 'b', project: 'Hush', projectKey: HUSH, cwd: 'C:\\work\\hush', valueUsd: 7.77, valuePerPrompt: 7.77, value: { input: 7.77 }, main: part(), sub: part(), models: [Object.assign({ model: 'm' }, part())],
    tools: [], cache: { state: 'hot', expiresAt: clock + HOUR, ttlMs: HOUR, context: 5, coldNextUsd: 7.77, warmNextUsd: 7.77, recacheUsd: 7.77 } };
};
assert.strictEqual(JSON.stringify(applyPrivacy('/api/session', detail())).indexOf('7.77'), -1);
assert.strictEqual(JSON.stringify(applyPrivacy('/api/live', { sessions: [detail()] }).sessions[0].cache).indexOf('7.77'), -1);

// The chosen projects go to the server and into the button: a hidden one is no longer among them.
selectedProjects = [HUSH, FINE];
privacyChanged();
assert.strictEqual(selectedProjects.join(), FINE);

// A change of the form while the chat is incognito: the page has no real project key then, and must keep the saved one.
buildDetail();
privacy = { A: { on: true, hideProject: true, projectKey: HUSH, below: true } };
detailSid = 'A';
renderDetail(applyPrivacy('/api/session', Object.assign(detail(), { sid: 'A', root: 'A' })));
showIncognitoForm(true);
D.incIn.name.value = ' Other work ';
saveIncognito(true);
assert.strictEqual(privacy.A.name, 'Other work');
renderDetail(applyPrivacy('/api/session', Object.assign(detail(), { sid: 'A', root: 'A', parts: 3, forks: 1, helpers: { live: 1, ended: 3, apart: 1 } })));
assert.ok(/Includes2 older transcripts, 1 ended fork, 3 helpers/.test(D.facts.textContent), D.facts.textContent);
// The amount includes the helpers: with an incognito one, or one in a hidden project, the panel hides what the card hides.
[{ root: 'A', projectKey: FINE }, { root: 'x', projectKey: HUSH }].forEach(function (k) {
  var d = applyPrivacy('/api/session', Object.assign(detail(), { projectKey: FINE, tools: [{ tool: 'mcp__hush', calls: 1 }], keys: [k], helpers: { live: 1, ended: 0, apart: 0, list: [{ name: 'secret' }], keys: [k] } }));
  d.cache = null;   // of this transcript only
  assert.ok(!d.incognito && !/7\.77|secret|mcp__hush/.test(JSON.stringify(d)), JSON.stringify(d));
  renderDetail(d);
  assert.ok(D.tools.textContent === 'Hidden.' && !/NaN/.test(D.body.textContent), D.body.textContent);
});
var open = applyPrivacy('/api/session', Object.assign(detail(), { projectKey: FINE, helpers: { live: 1, ended: 0, apart: 0, list: [], keys: [{ root: 'x', projectKey: FINE }] } }));
assert.strictEqual(open.valueUsd, 7.77, 'nothing to hide');
// An older transcript in a hidden project: the amount shows, as on the card, but not the tools.
open = applyPrivacy('/api/session', Object.assign(detail(), { projectKey: FINE, tools: [{ tool: 'hush', calls: 1 }], keys: [{ root: 'x', projectKey: HUSH }] }));
assert.ok(open.valueUsd === 7.77 && open.toolsHidden && !open.tools.length);
assert.ok(privacy.A.hideProject && projectHidden(HUSH + '\\sub'), 'the project stays hidden');
'@
}
Test-Case 'page: pins, the list of excluded sessions and the session of the changes panel' {
    Invoke-Page @'
function row(sid, more) { return Object.assign({ sid: sid, root: sid, name: 'n' + sid, projectKey: 'c:\\work\\a', live: false, valueUsd: 1, lastActivity: clock }, more); }
function sids(id) { return $(id).childNodes.map(function (e) { return e.getAttribute('data-sid'); }).join(); }
// Running helpers are at the end of the numbers. Ended ones have no line of their own: they are in the title of the amount.
var c = createCard('H');
updateCard(c, row('H', { helpers: { live: 2, working: 1, ended: 3 } }));
assert.ok(!c.helpers.hidden && c.helpers.textContent === '2 helpers' && c.helpers.parentNode.className === 's-stats');
assert.ok(/^2 helpers, 1 working, 3 ended\. /.test(c.helpers.title));
updateCard(c, row('H', { helpers: { live: 0, ended: 3 } }));
assert.ok(c.helpers.hidden && /3 ended helpers\. /.test(c.val.title));
updateCard(c, row('H'));
assert.ok(c.helpers.hidden && !/helper/.test(c.val.title));
// The pin is on an older transcript of this chat. Unpin takes that one away.
var x = row('N', { pins: ['O'] });
pins = ['O', 'Z'];
renderSessions([row('L', { live: true, group: 'idle' }), x, row('E')], {});
assert.strictEqual(sids('sessions-live') + ' ' + sids('sessions-recent'), 'L,N E');
toggleSessionPin(x);
assert.strictEqual(pins.join() + ' ' + window.localStorage.getItem('ccdash_pins'), 'Z ["Z"]');
renderSessions([row('L', { live: true, group: 'idle' }), x, row('E')], {});
assert.strictEqual(sids('sessions-live') + ' ' + sids('sessions-recent'), 'L N,E');
assert.strictEqual($('sessions-meta').textContent, '1 live, 2 ended');

// The sum of the excluded sessions shows no amount that incognito hides, also when that session is past the listed ones.
var out = row('X', { excluded: true });
renderSessions([out], { count: 1, valueUsd: 1, label: 'Bots' });
assert.strictEqual($('excluded-head').textContent, 'Bots in the last 7 days: 1, $1.00');
renderSessions([row('X', { excluded: true, valueUsd: HIDDEN })], { count: 1, valueUsd: 1, label: 'Bots' });
assert.strictEqual($('excluded-head').textContent, 'Bots in the last 7 days: 1');
privacy = { Q: { on: true } };
renderSessions([out], { count: 2, valueUsd: 9, label: 'Bots' });
assert.strictEqual($('excluded-head').textContent, 'Bots in the last 7 days: 2 (latest 1 listed)');

// The changes panel: a working session first, and an incognito one only when there is no other.
function pick(list) { sess.sid = null; autoSid = null; sessionsCache = list; return effectiveSid(); }
var secret = row('S', { live: true, group: 'working', incognito: {} }), idle = row('I', { live: true, group: 'idle' }), busy = row('W', { live: true, group: 'working' });
assert.strictEqual([pick([secret, idle, busy]), pick([secret, idle]), pick([secret])].join(), 'W,I,S');
sessionsCache = [busy, idle]; sess.sid = 'I'; assert.strictEqual(effectiveSid(), 'I');
'@
}
# A report with a split on 9 March at 12:00, so that day is in both periods.
$ReportJs = @'
function at(d, hh) { return new Date(2026, 2, d, hh || 0).getTime(); }
function day(d, v) { return { day: d, vCacheRead: v[0], vCacheWrite: v[1], vUncachedInput: v[2], vOutput: v[3] }; }
function report(more) {
  var before = { label: 'Before', from: at(8), to: at(9, 12), calendarHours: 36, activeHours: 2, steps: 3, raw: 1000, cacheWrite: 100, weighted: 200, wCacheWrite: 50, valueUsd: 11, valuePerActiveHour: 5.5, cacheHitRate: 0.5, toolCalls: 60,
    daily: [day('2026-03-08', [1, 2, 3, 4]), day('2026-03-09', [1, 0, 0, 0])], models: [{ model: 'one', steps: 3, raw: 1000, valueUsd: 11 }], projects: [{ project: 'Alpha', projectKey: 'c:\\work\\alpha', valueUsd: 11 }] };
  var after = { label: 'After', from: at(9, 12), to: at(10), calendarHours: 12, activeHours: 1, steps: 2, raw: 500, cacheWrite: 100, weighted: 100, wCacheWrite: 10, valueUsd: 5.5, valuePerActiveHour: 5.5, cacheHitRate: 0.625, toolCalls: 40,
    daily: [day('2026-03-09', [0, 0, 0, 5.5])], models: [{ model: 'one', steps: 2, raw: 500, valueUsd: 5.5 }], projects: [{ project: 'Alpha', projectKey: 'c:\\work\\alpha', valueUsd: 5.5 }] };
  return Object.assign({ from: at(8), to: at(10), split: at(9, 12), scope: 'all', generatedAt: clock, projectsFilter: [], sessionsTotal: 1, periods: [before, after],
    projectsAll: [{ project: 'Alpha', projectKey: 'c:\\work\\alpha', sessions: 1, steps: 5, raw: 1500, valueUsd: 16.5 }], toolsAll: [{ tool: 'Edit', calls: 10, perPeriod: [8, 2] }],
    sessionsAll: [{ sid: 'S', name: 'Tidy', project: 'Alpha', projectKey: 'c:\\work\\alpha', first: at(8), last: at(9), steps: 5, raw: 1500, valueUsd: 16.5, perPeriod: [11, 5.5], recacheUsd: 0, prompts: 1, coldStarts: 0 }] }, more);
}
'@
Test-Case 'page: the figures of a report are from the right period, day and total' {
    Invoke-Page ($ReportJs + @'
renderReport(report());
var el = $('report');
assert.strictEqual(byTag(el, 'H1')[0].textContent, 'Token use before and after 9 Mar 2026, all projects');
// The tiles show After, with the change against Before.
assert.deepStrictEqual(el.querySelectorAll('.tile').map(function (t) { return t.textContent; }), ['$5.50Est. value, After−50% vs $11.00', '$5.50Value per active hour0.0% vs $5.50',
  '62.5%Cache hit rate+12.5 pt vs 50.0%', '1.0Active hours−50% vs 2.0']);
// A share counts in its own group: tokens of the raw tokens, weighted units of the weighted units.
assert.deepStrictEqual(rowsOf(el, 'Cache write').slice(0, 2), [['Cache write', '100', '10.0%', '100', '20.0%', '0.0%'], ['Cache write', '50', '25.0%', '10', '10.0%', '−80%']]);
// Total input is a part of the raw tokens. Your own messages are an estimate and have no share.
var more = function (a, b) { var r = report(); Object.assign(r.periods[0], a); Object.assign(r.periods[1], b); renderReport(r); return [rowsOf(el, 'Input, total')[0], rowsOf(el, 'Your messages, estimate')[0]]; };
assert.deepStrictEqual(more({ inputTotal: 900, prompts: 4, typedTokens: 200, typedMissing: 0 }, { inputTotal: 400, prompts: 1, typedTokens: 100, typedMissing: 0 }),
  [['Input, total', '900', '90.0%', '400', '80.0%', '−56%'], ['Your messages, estimate', '~200', '', '~100', '', '−50%']]);
// With prompts that have no length, the number is too low, so there is no change to show.
assert.deepStrictEqual(more({ prompts: 4, typedTokens: 200, typedMissing: 3 }, { prompts: 1, typedTokens: 0, typedMissing: 0 })[1], ['Your messages, estimate', 'over 200', '', '0', '', '–']);
assert.deepStrictEqual(more({ prompts: 4, typedTokens: null, typedMissing: 4 }, { prompts: 1, typedTokens: 5, typedMissing: 0 })[1].slice(0, 4), ['Your messages, estimate', '–', '', '~5']);
renderReport(report());
assert.deepStrictEqual(rowsOf(el, 'one')[0], ['one', '5', '1,500', '$11.00', '$5.50', '$16.50']);
assert.deepStrictEqual(rowsOf(el, 'Alpha')[0], ['Alpha', '1', '5', '1,500', '$11.00', '$5.50', '$16.50']);
// A hidden project with a subfolder: one row, and the periods find it.
privacy = { X: { on: true, hideProject: true, projectKey: 'c:\\work\\alpha', below: true, project: 'Side', real: { cost: true } } };
var two = report(), sub = function (v) { return { project: 'Sub', projectKey: 'c:\\work\\alpha\\sub', sessions: 1, steps: 1, raw: 100, valueUsd: v }; };
two.projectsAll.push(sub(3)); two.periods[0].projects.push(sub(2)); two.periods[1].projects.push(sub(1));
renderReport(applyPrivacy('/api/report', two));
assert.deepStrictEqual(rowsOf(el, 'Side')[0], ['Side', '2', '6', '1,600', '$13.00', '$6.50', '$19.50']);
assert.ok(!/alpha/i.test(el.textContent));
privacy = {}; renderReport(report());
// The list of tools is cut, so the share is of all calls.
assert.deepStrictEqual(rowsOf(el, 'Edit')[0], ['Edit', '8', '2', '−75%', '10', '10.0%']);
// The day of the split has the value of both periods, and the day after the range is not there.
assert.deepStrictEqual(byTag(el, 'TITLE').map(function (t) { return t.textContent; }), ['2026-03-08: $10.00 (cache read $1.00, cache write $2.00, uncached input $3.00, output $4.00)',
  '2026-03-09: $6.50 (cache read $1.00, cache write $0, uncached input $0, output $5.50)']);
'@)
}
Test-Case 'page: the simple part of a report has the main figures, and bars that can show the token types' {
    Invoke-Page ($ReportJs + @'
var el = $('report'), all = function (c) { return el.querySelectorAll(c); }, texts = function (c) { return all(c).map(function (e) { return e.textContent; }); };
var widths = function (e) { return e.childNodes.map(function (k) { return k.className + ' ' + k.style.width; }); };
var mix = function (a, b, c, d) { return { cacheRead: a, cacheWrite: b, input: c, output: d }; };
// One period.
var one = report({ split: 0 }), p = one.periods[0];
Object.assign(p, { valueUsd: 10, sessions: 1, activeHours: 12.4, prompts: 4, valuePerPrompt: 2.5, recacheUsd: 0.9 });
one.periods = [p];
p.models = [{ model: 'claude-opus-4-5-20251101', valueUsd: 4, valueMix: mix(1, 0, 0, 3) }, { model: 'claude-opus-4-5', valueUsd: 4, valueMix: mix(1, 0, 0, 3) }, { model: 'other-model', valueUsd: 2, valueMix: mix(2, 0, 0, 0) }];
one.projectsAll = [6, 5, 4, 3, 2, 1, 1, 1].map(function (v, i) { return { project: 'P' + i, projectKey: 'c:\\work\\p' + i, valueUsd: v, valueMix: mix(0, v, 0, 0) }; });
one.sessionsAll = [1, 2, 3, 4, 5, 6].map(function (i) { return { sid: 'S' + i, root: 'S' + i, name: 'N' + i, project: 'P0', projectKey: 'c:\\work\\p0', valueUsd: 7 - i, valueMix: mix(1, 0, 0, 6 - i), perPeriod: [7 - i] }; });
privacy = { S2: { on: true } };
one = applyPrivacy('/api/report', one); renderReport(one);
assert.strictEqual(texts('.r-amount')[0], '$10.00');
assert.strictEqual(texts('.r-lead').join('|'), 'worth of Claude at API prices, over 1 session and 12 active hours');
assert.deepStrictEqual(texts('.r-hl'), ['Busiest daySunday 8 Mar$10.00', 'Biggest projectP060% of the value', 'Average prompt$2.50over 4 prompts']);
var rows = all('.r-hrow').map(function (e) { return e.childNodes[0].textContent + ' ' + e.childNodes[1].textContent; });
assert.deepStrictEqual(rows, ['P0 $6.00', 'P1 $5.00', 'P2 $4.00', 'P3 $3.00', 'P4 $2.00', 'P5 $1.00', '2 other projects $2.00', 'Opus 4.5 $8.00', 'other-model $2.00',
  'N1P0 $6.00', 'Private sessionPrivate ' + HIDDEN, 'N3P0 $4.00', 'N4P0 $3.00', 'N5P0 $2.00']);
assert.deepStrictEqual(widths(all('.r-hfill')[7]), ['c-cr 25.000%', 'c-out 75.000%']);
assert.strictEqual(all('.r-hfill')[8].style.width, '25.00%');
// A hidden amount: no bar, and no parts that tell it.
var hid = all('.r-htrack')[10];
assert.ok(!hid.childNodes.length && !hid.getAttribute('title'));

// The button changes the colors of all bars, and the page remembers it.
var top = all('.r-top')[0], btn = all('.r-types')[0];
assert.ok(!top.classList.contains('types') && btn.getAttribute('aria-pressed') === 'false');
btn.click();
assert.ok(top.classList.contains('types') && btn.getAttribute('aria-pressed') === 'true' && prefs.types === true);
renderReport(one);
assert.ok(all('.r-top')[0].classList.contains('types'));
all('.r-types')[0].click();
assert.strictEqual(prefs.types, false);

// All the numbers: closed until the user opens it.
assert.strictEqual(all('.r-all')[0].open, false);
all('.r-all')[0].firstChild.click();
assert.strictEqual(prefs.allNumbers, true);
renderReport(one);
assert.strictEqual(all('.r-all')[0].open, true);

// With a split: the amount is the one after it, and the rows show both. The cost of cold starts only when it is a real part.
var two = report(); two.periods[1].recacheUsd = 2; renderReport(two);
assert.strictEqual(texts('.r-amount')[0], '$5.50');
assert.deepStrictEqual(texts('.r-lead').slice(1), ['Before the split: $11.00. Per active hour: $5.50 before, $5.50 after (0.0%).', 'About $2.00 of it went to rebuilding caches that ran out during breaks.']);
assert.deepStrictEqual(texts('.r-hval'), ['$11.00 → $5.50', '$11.00 → $5.50', '$11.00 → $5.50']);
// An older server sends no parts: the bar is whole.
assert.deepStrictEqual(widths(all('.r-hfill')[0]), ['whole 100%']);
// The cards are about the time after the split too.
two.periods[0].projects.push({ project: 'Beta', projectKey: 'c:\\work\\beta', valueUsd: 90 });
two.periods[1].projects = [{ project: 'Beta', projectKey: 'c:\\work\\beta', valueUsd: 1.1 }, { project: 'Alpha', projectKey: 'c:\\work\\alpha', valueUsd: 4.4 }];
two.periods[1].daily.push(day('2026-03-10', [0, 0, 0, 0.5]));
two.unknownModels = ['x']; renderReport(two);
assert.deepStrictEqual(texts('.r-hl'), ['Busiest dayMonday 9 Mar$5.50', 'Biggest projectAlpha80% of the value']);
assert.ok(/no price of their own/.test(texts('.r-lead').pop()));

// A print has everything. After it, the page is as it was.
prefs.types = prefs.allNumbers = false; renderReport(two);
reportForPrint(true);
assert.ok(all('.r-all')[0].open && all('.r-top')[0].classList.contains('types'));
reportForPrint(false);
assert.ok(!all('.r-all')[0].open && !all('.r-top')[0].classList.contains('types') && !prefs.types && !prefs.allNumbers);

// All sessions are in the full table. A click on a session at the top opens it.
renderReport(one);
var went = 0; all('.r-all')[0].querySelectorAll('.r-card').forEach(function (e) { e.scrollIntoView = function () { went++; }; });
all('.r-more')[0].click();
assert.ok(went === 1 && all('.r-all')[0].open && prefs.allNumbers === true);
var opened = []; openFromReport = function (sid) { opened.push(sid); };
all('.r-top')[0].querySelectorAll('.link-btn')[2].click();
assert.deepStrictEqual(opened, ['S3']);

// A project that is left out can be the biggest one, so the card does not name another.
one.projectsLeftOut = true;
renderReport(one);
assert.deepStrictEqual(texts('.r-hl').map(function (t) { return t.slice(0, 7); }), ['Busiest', 'Average']);
// A hidden session in a report with a split: no amounts, no bar.
two.sessionsAll[0].valueUsd = HIDDEN; renderReport(two);
assert.strictEqual(texts('.r-hval').pop(), HIDDEN);
assert.ok(!all('.r-htrack').pop().childNodes.length);
'@)
}
Test-Case 'page: a report asks for the range on the page, and an older answer does not replace a newer one' {
    Invoke-Page ($ReportJs + @'
function q(url) { var o = {}; url.split('?')[1].split('&').forEach(function (p) { o[p.split('=')[0]] = decodeURIComponent(p.split('=')[1]); }); return o; }
view = 'report'; reportInit = true;
$('r-scope').value = 'main'; selectedProjects = ['c:\\work\\a', 'c:\\work\\b'];
markPreset('30d'); runReport(); await settle();
assert.deepStrictEqual(q(asked[0].url), { from: String(clock - 30 * DAY), to: String(clock), split: '0', scope: 'main', projects: 'c:\\work\\a|c:\\work\\b' });
await reply(report());

// This week against last week: the start of the week comes from the server.
markPreset('wow'); runReport(); await settle();
var ws = at(6, 9);
assert.strictEqual(await reply({ now: clock, windows: { weekly: { start: ws } } }), '/api/live');
assert.deepStrictEqual([q(asked[0].url).from, q(asked[0].url).to, q(asked[0].url).split], [ws - 7 * DAY, clock, ws].map(String));
assert.strictEqual($('r-split').value, '2026-03-06T09:00');
await reply(report());

// Own range: a split outside it is left out, and the page says so.
markPreset('custom');
$('r-from').value = '2026-03-08T00:00'; $('r-to').value = '2026-03-10T00:00'; $('r-split').value = '2026-03-07T00:00';
runReport(); await settle();
assert.deepStrictEqual([q(asked[0].url).from, q(asked[0].url).to, q(asked[0].url).split], [String(at(8)), String(at(10)), '0']);
await reply(report());
assert.strictEqual($('r-status').textContent, 'Split ignored: outside range.');
$('r-to').value = '2026-03-08T00:00'; runReport(); await settle();
assert.ok(!asked.length && /From must be before To/.test($('r-status').textContent));

// Two runs: the answer of the first one comes last.
$('r-to').value = '2026-03-10T00:00'; runReport(); await settle(); runReport(); await settle();
var first = asked[0];
await answer(asked[1], report({ sessionsTotal: 22 })); await answer(first, report({ sessionsTotal: 11 }));
assert.strictEqual(lastReport.sessionsTotal, 22);
assert.ok(/ 22 sessions/.test($('report').textContent));

// From the details of a session: all of its steps, also those before it was resumed, and its own folder when two have the same name.
openInReport({ sid: 'S', project: 'a', projectKey: 'c:\\work\\a', firstStep: at(7, 8) + 30000, startedAt: at(9), lastActivity: at(9, 10) });
await reply({ projects: [{ project: 'a', projectKey: 'c:\\work\\a' }, { project: 'a', projectKey: 'd:\\a' }] });
assert.deepStrictEqual([q(asked[0].url).from, q(asked[0].url).to, q(asked[0].url).projects], [String(at(7, 8)), String(at(9, 10) + 120000), 'c:\\work\\a']);

// With the folders of all that the panel counts (an older transcript, a helper), and with every scope.
asked.length = 0; $('r-scope').value = 'main';
openInReport({ sid: 'S', project: 'a', projectKey: 'c:\\work\\a', keys: [{ root: 'O', projectKey: 'c:\\work\\old' }, { root: 'S', projectKey: 'c:\\work\\a' }, { root: 'H', projectKey: 'c:\\work\\hush' }], firstStep: at(7, 8), startedAt: at(9), lastActivity: at(9, 10) });
await reply({ projects: [{ project: 'other', projectKey: 'c:\\work\\other' }, { project: 'old', projectKey: 'c:\\work\\old' }, { project: 'a', projectKey: 'c:\\work\\a' }] });
var both = asked.filter(function (a) { return /^.api.report/.test(a.url); }).map(function (a) { return [q(a.url).projects, q(a.url).scope]; });
assert.deepStrictEqual(both, [['c:\\work\\old|c:\\work\\a', 'all']]);
// Forget takes all of them out of the filter again.
assert.deepStrictEqual(foldersOf({ projectKey: 'a', keys: [{ projectKey: 'b' }, { projectKey: null }] }), ['a', 'b']);
// Not the folder of an incognito helper. And when the chat's own project is hidden, not a report of only the others.
async function picked(d, list) {
  asked.length = 0; openInReport(Object.assign({ sid: 'S', project: 'a', firstStep: at(7, 8), startedAt: at(9), lastActivity: at(9, 10) }, d));
  await reply({ projects: list.map(function (k) { return { project: k, projectKey: k }; }) });
  return selectedProjects.join();
}
privacy.H = { on: true, real: {} };
assert.strictEqual(await picked({ projectKey: 'a', keys: [{ root: 'H', projectKey: 'b' }, { root: 'O', projectKey: 'c' }] }, ['a', 'b', 'c']), 'a,c');
delete privacy.H;
privacy.X = { on: true, real: {}, hideProject: true, projectKey: 'a' };
assert.strictEqual(await picked({ projectKey: 'a', keys: [{ root: 'O', projectKey: 'c' }] }, ['a', 'c']), '');
delete privacy.X;
// Moved, with no reply in the new folder yet.
assert.strictEqual(await picked({ projectKey: 'new', keys: [{ root: 'O', projectKey: 'c' }] }, ['a', 'c']), 'c');
'@)
}
Test-Case 'page: an exported report has the figures and no folder paths' {
    Invoke-Page ($ReportJs + @'
lastReport = report(); lastReport.sessionsAll.push(Object.assign({}, lastReport.sessionsAll[0], { sid: 'P', name: 'Text of a prompt', autoName: true })); renderReport(lastReport);
assert.ok($('report').innerHTML.indexOf('Text of a prompt') > 0, 'the page shows it');
assert.ok($('report').innerHTML.indexOf('c:\\work\\alpha') > 0, 'the page has the path as a tooltip');
exportHtml();
assert.strictEqual(await reply('.r-path { color: red }'), '/style.css');
assert.ok(saved.indexOf('Alpha') > 0 && saved.indexOf('$16.50') > 0 && saved.indexOf('.r-path { color: red }') > 0);
assert.strictEqual(saved.toLowerCase().indexOf('c:\\work'), -1);
assert.ok(/<details[^>]* open/i.test(saved) && saved.indexOf('Show types') < 0, 'all the numbers are open, and there is no button that does nothing');
assert.ok(/class="r-top types"/.test(saved) && $('report').innerHTML.indexOf('r-top types') < 0, 'the file shows the token types');
assert.ok(saved.indexOf('Tidy') > 0 && saved.indexOf('Text of a prompt') < 0, 'a title stays, a prompt does not');
assert.ok(saved.indexOf('r-twice') < 0 && $('report').innerHTML.indexOf('r-twice') > 0, 'a project that stands in for the name is there once');
assert.ok(/^Saved claude-usage-report-\d{8}-\d{4}\.html$/.test($('r-status').textContent));
assert.ok($('report').innerHTML.indexOf('c:\\work\\alpha') > 0, 'the page itself keeps it');
'@)
}
Test-Case 'page: an error keeps what is on the page, and the status line says how old it is' {
    Invoke-Page @'
buildDetail(); detailSid = 'S';
detailPoller.kick(); await reply({ error: 'x' }, 500);
assert.ok(!D.msg.hidden && /Could not load the session \(HTTP 500\)/.test(D.msg.textContent), 'nothing to show yet');
detailPoller.kick(); await reply({ sid: 'S', name: 'Tidy', valueUsd: 2 });
detailPoller.kick(); await reply({ error: 'x' }, 500);
assert.ok(D.msg.hidden && !D.body.hidden && detailData.name === 'Tidy', 'the details stay');
detailPoller.kick(); await reply({ error: 'unknown session' }, 404);
assert.ok(D.body.hidden && D.msg.textContent === 'This session is no longer in the store.');

function status(age, off) { lastOkAt = clock - age; offline = off; updateStatus(); return $('status').textContent + ' / ' + $('status').className; }
assert.strictEqual(status(1000, false), 'Updated just now / status');
assert.strictEqual(status(13000, false), 'Updated 13 s ago / status stale');
assert.strictEqual(status(600000, true), 'Offline, retrying. Updated 10m ago / status stale');
'@
}
Test-Case 'page: the session panel asks with the pins, and follows its chat to a newer transcript' {
    Invoke-Page @'
buildDetail(); detailSid = 'OLD'; pins = ['P,1'];
assert.strictEqual(detailUrl('a b'), '/api/session?sid=a%20b&pins=P%2C1');
// Not while the incognito form is open: it names the folder of the older one.
D.inc.hidden = false;
detailPoller.kick(); await reply({ sid: 'OLD', newest: 'NEW', name: 'Before', valueUsd: 2, parts: 2, firstStep: clock - 5 * HOUR, startedAt: clock - HOUR, lastActivity: clock, activeMs: 2 * HOUR });
assert.strictEqual(detailSid, 'OLD');
assert.ok(/Duration5h/.test(D.facts.textContent), D.facts.textContent);
D.inc.hidden = true; detailData = null;
detailPoller.kick(); await reply({ sid: 'OLD', newest: 'NEW', name: 'Before', valueUsd: 2 });
assert.ok(detailSid === 'NEW' && !detailData, 'the card is the newer one');
await reply({ sid: 'NEW', newest: 'NEW', name: 'After', valueUsd: 3 });
assert.strictEqual(detailData.name, 'After');
// A report row has the id of the oldest transcript.
var opened = []; openDetail = function (sid) { opened.push(sid); };
openFromReport('OLD'); await reply({ sid: 'OLD', newest: 'NEW' });
openFromReport('B'); await reply({ sid: 'B' });
assert.deepStrictEqual(opened, ['NEW', 'B']);
'@
}
Test-Case 'page: the session panel offers to include excluded sessions, and the cards follow' {
    Invoke-Page @'
buildDetail(); detailSid = 'S';
var kicks = []; livePoller.kick = function () { kicks.push(liveUrl()); }; detailPoller.kick = function () { kicks.push(detailUrl('S')); };
var d = function (on) { return { sid: 'S', name: 'Tidy', valueUsd: 2, parts: 2, helpers: on ? { live: 0, ended: 3, apart: 0, list: [], keys: [] } : null,
  excluded: { label: 'Elsewhere', included: on, count: 3, valueUsd: 5.5, keys: [{ root: 'X', projectKey: 'c:\\work\\x' }] } }; };
renderDetail(applyPrivacy('/api/session', d(false)));
assert.ok(/Not includedElsewhere: 3 sessions, \$5\.50 Include/.test(D.facts.textContent), D.facts.textContent);
D.btnExcluded.click();
assert.deepStrictEqual(kicks, ['/api/live?excluded=1', '/api/session?sid=S&excluded=1']);
assert.strictEqual(JSON.parse(window.localStorage.getItem(PREFS_KEY)).withExcluded, true);
renderDetail(applyPrivacy('/api/session', d(true)));
assert.ok(/Includes1 older transcript, 3 helpers \(Elsewhere: 3 sessions, \$5\.50\) Leave out/.test(D.facts.textContent), D.facts.textContent);
assert.ok(D.facts.textContent.indexOf('Not included') < 0);
pins = ['P'];
assert.strictEqual(liveUrl(), '/api/live?pins=P&excluded=1');
D.btnExcluded.click();
assert.strictEqual(liveUrl(), '/api/live?pins=P');
// Another tab changed it: this one follows, and does not write the old choice back.
kicks = []; window.localStorage.setItem(PREFS_KEY, JSON.stringify({ withExcluded: true, view: 'report' }));
otherTabChanged({ key: PREFS_KEY }); otherTabChanged({ key: PREFS_KEY });
assert.strictEqual(kicks.length, 2, 'asked once');
assert.ok(prefs.withExcluded === true && prefs.view !== 'report');
savePrefs(); assert.strictEqual(JSON.parse(window.localStorage.getItem(PREFS_KEY)).withExcluded, true);
// Forget keeps them, and says so.
var said = ''; window.confirm = function (x) { said = x; return false; };
forgetSession(d(true)); assert.ok(/on the list of excluded sessions stay/.test(said));
forgetSession({ sid: 'S' }); assert.ok(!/excluded sessions/.test(said));
// The amount of an incognito one does not show here either, nor does one next to a hidden amount.
privacy.X = { on: true, real: {} };
assert.strictEqual(applyPrivacy('/api/session', d(false)).excluded.valueUsd, HIDDEN);
delete privacy.X; privacy.S = { on: true, real: {} };
assert.strictEqual(applyPrivacy('/api/session', d(false)).excluded.valueUsd, HIDDEN);
delete privacy.S;
renderDetail(Object.assign(d(false), { excluded: null }));
assert.ok(D.facts.textContent.indexOf('Elsewhere') < 0);
'@
}
Test-Case 'server: the session panel gets the pins and the choice to include excluded sessions' {
    $e = New-TestEnv
    $now = Get-NowMs
    Add-Lines (Get-TranscriptPath $e 'MP') @((New-TitleLine 'MP' 'Main'), (New-UserLine -Sid MP -Uuid mpu -Ts ($now - $MS_HOUR)), (New-StdStepLine -Sid MP -Ts ($now - 60000) -MsgId mpm))
    Add-Lines (Get-TranscriptPath $e 'FP') @((New-UserLine -Sid MP -Uuid mpu -Ts ($now - $MS_HOUR)), (New-TitleLine 'FP' 'Main (fork)'), (New-StdStepLine -Sid FP -Ts ($now - 50000) -MsgId fpm))
    Add-Lines (Get-TranscriptPath $e 'XP') @((New-StdStepLine -Sid XP -Ts ($now - 40000) -MsgId xpm))
    Set-ExcludedSessions $e @('XP')
    $web = Start-WebServer $e
    try {
        [void]$web.store.Scan($null); [void]$web.store.SetHelperOf('XP', 'MP')
        $steps = { param($Query) ((Invoke-Web $web "/api/session?sid=MP$Query" -SignedIn).text | ConvertFrom-Json).steps }
        Assert-Equal "$(& $steps '') $(& $steps '&pins=FP')" '2 1' 'steps without and with the pin'
        $x = { param($Query) ((Invoke-Web $web "/api/session?sid=MP$Query" -SignedIn).text | ConvertFrom-Json).excluded.included }
        $n = { param($Query) @(((Invoke-Web $web "/api/live$Query" -SignedIn).text | ConvertFrom-Json).sessions | Where-Object sid -EQ 'MP')[0].steps }
        Assert-Equal "$(& $x '') $(& $x '&excluded=1') $(& $n '') $(& $n '?excluded=1')" 'False True 2 3' 'the choice to include excluded sessions'
    }
    finally { Stop-WebServer $web }
}
Test-Case 'page: a preset keeps its own dates when the answer for an earlier one comes late' {
    Invoke-Page @'
view = 'report'; reportInit = true; $('r-scope').value = 'all';
applyPreset('wow'); await settle(); applyPreset('30d'); await settle();
var from = $('r-from').value;
assert.strictEqual(from, toLocalInput(clock - 30 * DAY));
await reply({ now: clock, windows: { weekly: { start: clock - 4 * DAY } } });
assert.strictEqual([preset, $('r-from').value, $('r-split').value].join(), '30d,' + from + ',');
applyPreset('wow'); await settle();
await reply({ now: clock, windows: { weekly: { start: clock - 4 * DAY } } });
assert.strictEqual($('r-split').value, toLocalInput(clock - 4 * DAY));
// The same for a report that is under way.
runReport(); await settle(); applyPreset('30d'); await settle();
await reply({ now: clock, windows: { weekly: { start: clock - 4 * DAY } } });
assert.strictEqual([preset, $('r-from').value, $('r-split').value].join(), '30d,' + from + ',');
'@
}
Test-Case 'page: a session in the hour that comes twice is in its report, and the split line is in its own day' {
    Invoke-Page @'
var first = Date.UTC(2026, 9, 25, 1, 10), last = Date.UTC(2026, 9, 25, 1, 40);   // 02:10 to 02:40, the second time
clock = last + HOUR; view = 'report'; reportInit = true; $('r-scope').value = 'all';
openInReport({ sid: 'S', project: 'a', projectKey: 'k', firstStep: first, startedAt: first, lastActivity: last });
await reply({ projects: [] });
var m = /from=(\d+)&to=(\d+)/.exec(asked[0].url);
assert.ok(+m[1] <= first && +m[2] > last, 'the report covers the session');

// Where the line is, as a part of the chart of three days. 25 October has 25 hours, and 29 March has 23.
function t(mo, d, hh, mm) { return new Date(2026, mo, d, hh, mm).getTime(); }
function line(split, from) {
  var to = new Date(from).setHours(3 * 24, 0, 0, 0), svg = dailyChart({ from: from, to: to, split: split }, [{ daily: [] }, { daily: [] }], true, 364)[0];
  return svg.querySelectorAll('.split-line').map(function (l) { return ((l.attrs.x1 - 56) / 100).toFixed(2); }).join();
}
assert.strictEqual(line(t(9, 25, 23, 30), t(9, 24, 0, 0)), '1.98');
assert.strictEqual(line(t(2, 30, 0, 30), t(2, 28, 0, 0)), '2.02');
assert.strictEqual(line(t(2, 28, 12, 0), t(2, 28, 0, 0)), '0.50');
'@
}

Test-Case 'tests: a parallel run and the parts of a run have every test once' {
    # A few quick tests from another group.
    $me = Join-Path $RepoRoot 'tests\Run-Tests.ps1'; $two = 'links: a f*'
    $names = { param($Out) @($Out | ForEach-Object { "$_" } | Where-Object { $_ -match '^PASS  ' } | Sort-Object) -join '|' }
    $all = & $names (pwsh -NoProfile -File $me -Filter $two 2>&1)
    Assert-True (($all -split '\|').Count -ge 2) "fixture: some tests: $all"
    $out = pwsh -NoProfile -File $me -Filter $two -Parallel -Jobs 2 2>&1
    Assert-Equal $LASTEXITCODE 0 "exit code: $out"
    Assert-Equal (& $names $out) $all 'in two processes'
    $parts = foreach ($part in '1/2', '2/2') { $o = pwsh -NoProfile -File $me -Filter $two -Shard $part 2>&1; Assert-True ("$o" -match 'PASS') "part $part has tests"; $o }
    Assert-Equal (& $names $parts) $all 'in two parts'
}

# ---------------------------------------------------------------- summary and cleanup

if ($ClaimDir) { [IO.File]::WriteAllText((Join-Path $ClaimDir "$PID.total"), "$($script:Chosen)") }
}
finally {
    $env:TEMP, $env:TMP = $oldTemp
    $script:Run.lock.Dispose()
    try { Remove-Item -LiteralPath $script:Run.dir -Recurse -Force -ErrorAction Stop }
    catch { Write-Host "warning: could not delete $($script:Run.dir) : $($_.Exception.Message) The next run tries again." -ForegroundColor Yellow }
}
$pass = @($script:Results | Where-Object Status -eq 'PASS').Count
$fail = @($script:Results | Where-Object Status -eq 'FAIL').Count
$skip = @($script:Results | Where-Object Status -eq 'SKIP').Count
Write-Host ''
Write-Host "Summary: $pass passed, $fail failed, $skip skipped, $($script:Results.Count) total"
if ($fail -gt 0) {
    Write-Host 'Failed tests:' -ForegroundColor Red
    $script:Results | Where-Object Status -eq 'FAIL' | ForEach-Object { Write-Host "  - $($_.Name)" -ForegroundColor Red }
    exit 1
}
exit 0
