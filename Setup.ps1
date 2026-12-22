#Requires -Version 7.2
<#
.SYNOPSIS
    Sets up the dashboard for the current user, checks the setup, or removes it.
.DESCRIPTION
    With no switches it asks about each optional part. With switches it asks nothing, so a script or an AI agent
    can run it. No admin rights are needed. It can be run again: parts that are set up already stay or are renewed.

    It changes only what you choose:
    - StartAtLogon: a scheduled task that starts the dashboard hidden at logon (and starts it now).
    - StatusLine: the "statusLine" entry in Claude Code's settings.json. The file is backed up first. A status line
      of your own is never replaced.
    - ProtectFolder: only you, SYSTEM and Administrators keep access to this folder, so no other account can change the
      scripts that run as you.
    - PlanReading: a scheduled task that gets a plan reading once an hour. It uses a little of your plan quota.
.PARAMETER StartAtLogon
    Registers the logon task and starts the dashboard.
.PARAMETER StatusLine
    Adds the status line that records the plan percentages.
.PARAMETER PlanReading
    Registers the hourly plan reading task. Prints one command that you must run once by hand (folder trust).
.PARAMETER ProtectFolder
    Removes the access of other accounts to this folder. To undo it: icacls <folder> /reset
.PARAMETER Port
    Port for the dashboard (1024 to 65535). Saved in config.local.json. Default: the one in the config, else 8787.
    A dashboard that the logon task started is restarted on the new port.
.PARAMETER NoBrowser
    Does not open the dashboard at the end.
.PARAMETER Check
    Changes nothing. Prints the state of each part. Exit code 1 when a requirement is missing.
.PARAMETER Uninstall
    Removes the scheduled tasks and the status line entry of this folder, and stops the dashboard.
    Keeps the folder and its data.
.PARAMETER TaskName
    Name of the logon task; the plan reading task gets the same name plus ' - plan reading'.
.EXAMPLE
    pwsh -File .\Setup.ps1
.EXAMPLE
    pwsh -File .\Setup.ps1 -StartAtLogon -StatusLine
.EXAMPLE
    pwsh -File .\Setup.ps1 -Check
#>
[CmdletBinding()]
param(
    [switch]$StartAtLogon,
    [switch]$StatusLine,
    [switch]$PlanReading,
    [switch]$ProtectFolder,
    [ValidateRange(1024, 65535)][int]$Port,
    [switch]$NoBrowser,
    [switch]$Check,
    [switch]$Uninstall,
    [string]$TaskName = 'Coding Buddy Dashboard'
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$planTaskName = "$TaskName - plan reading"
$startScript = Join-Path $root 'Start-Dashboard.ps1'
$planScript = Join-Path $root 'tools\Update-PlanReading.ps1'
$statusScript = Join-Path $root 'tools\statusline.ps1'
$planDir = Join-Path $root '.plan-reading'
. (Join-Path $root 'tools\Instance.ps1')
. (Join-Path $root 'tools\Folder-Access.ps1')
function ConvertTo-Quoted([string]$s) { "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($s) + "'" }
$trustCommand = "Set-Location -LiteralPath $(ConvertTo-Quoted $planDir); claude --model haiku --no-chrome `"hi`""
$unblockCommand = "Get-ChildItem -LiteralPath $(ConvertTo-Quoted $root) -Recurse -File | Unblock-File"

$cfg = @{}
foreach ($name in 'config.json', 'config.local.json') {
    $p = Join-Path $root $name
    if (Test-Path -LiteralPath $p) {
        $c = Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable
        foreach ($k in $c.Keys) { $cfg[$k] = $c[$k] }
    }
}
$savedPort = if ($cfg.port) { [int]$cfg.port } else { 8787 }
$activePort = $savedPort   # -Port replaces it, in the setup part only
$url = "http://localhost:$activePort/"
$dataDir = if ($cfg.dataDir) { [IO.Path]::GetFullPath($cfg.dataDir, $root) } else { Join-Path $root 'data' }
# The same order as Start-Dashboard.ps1.
$claudeDir = if ($cfg.claudeDir) { $cfg.claudeDir } elseif ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$settingsPath = Join-Path $claudeDir 'settings.json'

# ---------- state ----------

# 'none', 'ours' (runs this folder's script), 'other' (same name, another folder) or 'stale' (that folder's script is gone:
# the dashboard was moved or deleted).
function Get-TaskState([string]$Name, [string]$Script) {
    $task = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if (-not $task) { return 'none' }
    $text = @($task.Actions | ForEach-Object { $_.Arguments }) -join ' '
    if ($text.Contains("`"$Script`"", [StringComparison]::OrdinalIgnoreCase)) { return 'ours' }
    Get-OtherState $text (Split-Path -Leaf $Script)
}
function Get-OtherState([string]$Text, [string]$Leaf) {
    $m = [regex]::Match($Text, '-File\s+"([^"]+)"')
    if ($m.Success -and (Split-Path -Leaf $m.Groups[1].Value) -eq $Leaf -and -not (Test-Path -LiteralPath $m.Groups[1].Value)) { 'stale' } else { 'other' }
}

# settings.json as a JSON tree, which keeps the key order and all values as they are. Null when there is no file.
function Read-Settings([string]$Path = $settingsPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if (-not $text.Trim()) { return $null }
    try { $node = [Text.Json.Nodes.JsonNode]::Parse($text) }
    catch { throw "$Path is not plain JSON (comments or an error in it), so it was not changed. Change it by hand (README, Setup)." }
    if ($node -isnot [Text.Json.Nodes.JsonObject]) { throw "$Path does not hold a JSON object, so it was not changed." }
    return , $node
}

function Write-Settings($Node) {
    if (Test-Path -LiteralPath $settingsPath) {
        $backup = "$settingsPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss-fff')"
        Copy-Item -LiteralPath $settingsPath -Destination $backup
        Write-Host "Backup: $backup (delete it when all works: it holds everything that settings.json holds, also keys in `"env`")"
    }
    else { [void][IO.Directory]::CreateDirectory($claudeDir) }
    Write-Json $settingsPath $Node
}
function Write-Json([string]$Path, $Node) {
    $opt = [Text.Json.JsonSerializerOptions]::new()
    $opt.WriteIndented = $true
    $opt.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    [IO.File]::WriteAllText($Path, $Node.ToJsonString($opt) + "`n")
}

# 'none', 'ours', 'other' or 'stale', as for the tasks.
function Get-StatusLineState($Node) {
    if ($null -eq $Node -or $null -eq $Node['statusLine']) { return 'none' }
    $cmd = $Node['statusLine']
    $text = if ($cmd -is [Text.Json.Nodes.JsonObject] -and $cmd['command']) { $cmd['command'].ToString() } else { '' }
    if ($text.Replace('/', '\').Contains($statusScript, [StringComparison]::OrdinalIgnoreCase)) { return 'ours' }
    Get-OtherState $text 'statusline.ps1'
}

# True when the logon task's stop can stop the running dashboard: it finds the process by the full script path.
function Test-Stoppable {
    $rx = '-File\s+"?' + [regex]::Escape($startScript) + '"?(\s|$)'
    [bool]@(Get-CimInstance Win32_Process -Property Name, CommandLine | Where-Object { $_.Name -eq 'pwsh.exe' -and $_.CommandLine -match $rx }).Count
}
# True when this dashboard answers on the port: it owns the port, and the page is this folder's page. Another program on
# the port must never count, because the browser would take the access token there.
function Test-Answering {
    if (-not (Test-InstanceRunning $dataDir $activePort)) { return $false }
    try { $page = (Invoke-WebRequest $url -TimeoutSec 5).Content } catch { return $false }
    $page -ceq [IO.File]::ReadAllText((Join-Path $root 'www\index.html'))
}
function Get-FreePort([int]$From) {
    $used = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue).LocalPort
    for ($p = $From; $p -le 65535; $p++) { if ($p -notin $used) { return $p } }
    return $From
}
function Test-PortInUse { [bool](Get-NetTCPConnection -LocalPort $activePort -State Listen -ErrorAction SilentlyContinue) }

# Files from a downloaded zip carry a mark that makes PowerShell refuse to run them.
function Get-BlockedFile {
    Get-ChildItem -LiteralPath $root, (Join-Path $root 'src'), (Join-Path $root 'tools') -File -Filter *.ps1 |
        Where-Object { Get-Item -LiteralPath $_.FullName -Stream Zone.Identifier -ErrorAction SilentlyContinue }
}

# What other accounts put in the scripts would run as this user.
function Test-OthersCanWrite { [bool]@(Get-OpenPath $root).Count }
$othersText = "Other accounts on this computer can change the files in $root, and the scripts run as you."
function Get-ParentText {
    $p = Get-OpenParent $root
    if ($p) { "Other accounts can rename the folder $p and put another one in its place, with their own scripts. A folder in your user profile does not have this problem."; return }
    $p = Get-OpenParent $root -Unknown
    if ($p) { "Could not check whether other accounts can rename the folder $p." }
}

# ---------- check ----------

if ($Check) {
    $script:missing = 0
    function Write-State([string]$State, [string]$Text) {
        if ($State -eq 'MISSING') { $script:missing++ }
        Write-Host ('{0,-8} {1}' -f $State, $Text)
    }
    if (Test-Path -LiteralPath $claudeDir) { Write-State 'OK' "Claude Code folder: $claudeDir" }
    else { Write-State 'MISSING' "Claude Code folder: $claudeDir. Install Claude Code and start one session first." }
    $blocked = @(Get-BlockedFile)
    if ($blocked.Count) { Write-State 'MISSING' "$($blocked.Count) scripts are blocked (downloaded files). Run: $unblockCommand" }
    if (Test-OthersCanWrite) { Write-State 'OPTION' "$othersText -ProtectFolder removes their access." }
    else { Write-State 'OK' 'No other account can change the scripts' }
    $parentText = Get-ParentText
    if ($parentText) { Write-State 'OPTION' $parentText }
    foreach ($t in @{ n = 'git'; why = 'the diff panel needs it' }, @{ n = 'claude'; why = 'the plan reading task needs it' }) {
        if (Get-Command $t.n -ErrorAction SilentlyContinue) { Write-State 'OK' "$($t.n) is on PATH" }
        else { Write-State 'OPTION' "$($t.n) is not on PATH: $($t.why)" }
    }
    if (Test-Answering) { Write-State 'OK' "The dashboard runs: $url" }
    elseif (Test-InstanceRunning $dataDir) { Write-State 'OPTION' "The dashboard runs, but does not answer on $url. It is still starting, or it uses another port or older files: restart it." }
    elseif (Test-PortInUse) { Write-State 'MISSING' "Another program uses port $activePort. Choose another one: Setup.ps1 -Port $(Get-FreePort ($activePort + 1)), with the parts you want." }
    else { Write-State 'OPTION' 'The dashboard does not run' }
    foreach ($t in @{ n = $TaskName; s = $startScript; o = 'StartAtLogon' }, @{ n = $planTaskName; s = $planScript; o = 'PlanReading' }) {
        switch (Get-TaskState $t.n $t.s) {
            'ours' { Write-State 'OK' "Task '$($t.n)' is registered" }
            'other' { Write-State 'OPTION' "Task '$($t.n)' belongs to a dashboard in another folder" }
            'stale' { Write-State 'OPTION' "Task '$($t.n)' points to a folder that is gone (-$($t.o) replaces it)" }
            'none' { Write-State 'OPTION' "Task '$($t.n)' is not registered (-$($t.o))" }
        }
    }
    try {
        switch (Get-StatusLineState (Read-Settings)) {
            'ours' { Write-State 'OK' 'The status line is set' }
            'other' { Write-State 'OPTION' 'settings.json has another status line, so no plan percentages are recorded from it' }
            'stale' { Write-State 'OPTION' 'The status line points to a folder that is gone (-StatusLine replaces it)' }
            'none' { Write-State 'OPTION' 'The status line is not set (-StatusLine)' }
        }
    }
    catch { Write-State 'OPTION' $_.Exception.Message }
    $reading = Join-Path $dataDir 'ratelimits.json'
    if (Test-Path -LiteralPath $reading) { Write-State 'OK' "Last plan reading: $((Get-Item -LiteralPath $reading).LastWriteTime.ToString('yyyy-MM-dd HH:mm'))" }
    else { Write-State 'OPTION' 'No plan reading yet: it comes with the first reply in a terminal session of Claude Code' }
    exit $(if ($script:missing) { 1 } else { 0 })
}

# ---------- uninstall ----------

if ($Uninstall) {
    switch (Get-TaskState $planTaskName $planScript) {
        { $_ -in 'ours', 'stale' } { & (Join-Path $root 'tools\Register-PlanReadingTask.ps1') -Unregister -TaskName $planTaskName }
        'other' { Write-Host "Kept the task '$planTaskName': it belongs to a dashboard in another folder." }
    }
    switch (Get-TaskState $TaskName $startScript) {
        { $_ -in 'ours', 'stale' } { & (Join-Path $root 'tools\Register-StartupTask.ps1') -Unregister -TaskName $TaskName }
        'other' { Write-Host "Kept the task '$TaskName': it belongs to a dashboard in another folder." }
    }
    $node = Read-Settings
    if ((Get-StatusLineState $node) -in 'ours', 'stale') {
        [void]$node.Remove('statusLine')
        Write-Settings $node
        Write-Host 'Removed the status line entry.'
    }
    if (Test-InstanceRunning $dataDir) { Write-Warning 'A dashboard that was started by hand still runs. Press Ctrl+C in its window.' }
    Write-Host "Done. The folder and its data are still there: $root. See README, Uninstall, for what is left."
    return
}

# ---------- setup ----------

if (-not (Test-Path -LiteralPath $claudeDir)) { throw "No Claude Code folder at $claudeDir. Install Claude Code and start one session first." }
if (@(Get-BlockedFile).Count) { throw "Windows blocks the scripts because they were downloaded. Run: $unblockCommand" }
if (-not $cfg.claudeDir -and $env:CLAUDE_CONFIG_DIR -and -not ([Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'User') -or [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'Machine'))) {
    Write-Warning 'CLAUDE_CONFIG_DIR is set only in this session, so the scheduled tasks do not see it. Set "claudeDir" in config.local.json too.'
}

if ($Port) {
    $activePort = $Port; $url = "http://localhost:$activePort/"
    # A saved port alone does nothing until a restart, so renew the logon task that runs it.
    if ((Get-TaskState $TaskName $startScript) -eq 'ours') { $StartAtLogon = $true }
}
$open = Test-OthersCanWrite
$asked = $false
if (-not ($StartAtLogon -or $StatusLine -or $PlanReading -or $ProtectFolder -or $Port)) {
    if ([Console]::IsInputRedirected) { throw 'Nothing chosen. Use one or more of -StartAtLogon, -StatusLine, -PlanReading, -ProtectFolder and -Port, or -Check.' }
    function Read-YesNo([string]$Question) { (Read-Host "$Question [y/N]").Trim() -in 'y', 'yes' }
    if ($open) {
        Write-Host $othersText
        $asked = $true
        $ProtectFolder = (Read-Host 'Remove their access to this folder? [Y/n]').Trim() -notin 'n', 'no'
    }
    $default = if ((Test-PortInUse) -and -not (Test-InstanceRunning $dataDir)) { Get-FreePort ($activePort + 1) } else { $activePort }
    while ($true) {
        $answer = (Read-Host "Port for the dashboard [$default]").Trim()
        $n = 0
        if (-not $answer) { $n = $default }
        elseif (-not [int]::TryParse($answer, [ref]$n) -or $n -lt 1024 -or $n -gt 65535) { Write-Host 'Type a number from 1024 to 65535.'; continue }
        $activePort = $n   # Test-PortInUse looks at this one
        if ($n -ne $savedPort -and (Test-PortInUse)) { Write-Host "Another program uses port $n. Port $(Get-FreePort ($n + 1)) is free."; continue }
        break
    }
    $url = "http://localhost:$activePort/"
    if ((Get-TaskState $TaskName $startScript) -eq 'ours') {
        Write-Host 'The dashboard starts at every logon already.'
        $StartAtLogon = $activePort -ne $savedPort   # as with -Port: restart it on the new port
    }
    else { $StartAtLogon = Read-YesNo 'Start the dashboard hidden at every logon?' }
    $StatusLine = Read-YesNo "Record your plan percentages with a Claude Code status line? (changes $settingsPath, with a backup)"
    $PlanReading = Read-YesNo 'Get a plan reading every hour in the background? (uses a little of your plan quota)'
}

# Everything that can refuse comes first, so a refusal leaves nothing half done.
if ($StartAtLogon) {
    if ((Get-TaskState $TaskName $startScript) -eq 'other') { throw "The task '$TaskName' belongs to a dashboard in another folder. Run that folder's Setup.ps1 -Uninstall first." }
    if ((Test-InstanceRunning $dataDir) -and -not (Test-Stoppable)) { throw 'The dashboard runs already, started by hand. Press Ctrl+C in its window, then run this again.' }
}
# A new port must be free. The saved one may be in use by this dashboard itself.
$portChanged = $activePort -ne $savedPort
if (($StartAtLogon -or $portChanged) -and (Test-PortInUse) -and ($portChanged -or -not (Test-Answering))) {
    throw "Another program uses port $activePort. Choose another one, for example -Port $(Get-FreePort ($activePort + 1))."
}
$localPath = Join-Path $root 'config.local.json'
$local = if ($portChanged) { Read-Settings $localPath } else { $null }
if ($PlanReading) {
    if ((Get-TaskState $planTaskName $planScript) -eq 'other') { throw "The task '$planTaskName' belongs to a dashboard in another folder. Run that folder's Setup.ps1 -Uninstall first." }
    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { throw 'The plan reading task needs the claude command on PATH.' }
}
$settings = if ($StatusLine) { Read-Settings } else { $null }
# Claude Code can run the status line through a Unix shell, which gives these characters a meaning inside quotes.
if ($StatusLine -and $root -match '[$`]') { throw "The status line does not work from a folder with `$ or `` in its path: $root. Move the folder first." }

# Before anything that runs the scripts.
if ($ProtectFolder) {
    if ($open) {
        try { Protect-Folder $root; Write-Host "Only you, SYSTEM and Administrators can use the files in $root now. To undo it: icacls `"$root`" /reset" }
        catch { if (-not $asked) { throw }; Write-Warning $_.Exception.Message }   # the other answers still count
    }
    else { Write-Host 'No other account can change the scripts already.' }
}
elseif ($open) { Write-Warning "$othersText Setup.ps1 -ProtectFolder removes their access." }
$parentText = Get-ParentText
if ($parentText) { Write-Warning $parentText }

if ($portChanged) {
    if ($null -eq $local) { $local = [Text.Json.Nodes.JsonObject]::new() }
    $local['port'] = [Text.Json.Nodes.JsonValue]::Create($activePort)
    Write-Json $localPath $local
    Write-Host "Saved port $activePort in config.local.json."
    if (-not $StartAtLogon -and (Test-InstanceRunning $dataDir)) { Write-Host 'The dashboard still runs on the old port. Press Ctrl+C in its window and start it again.' }
}

if ($StatusLine) {
    switch (Get-StatusLineState $settings) {
        'ours' { Write-Host 'The status line is set already.' }
        'other' { Write-Warning "$settingsPath has a status line of your own, so it was not changed. The dashboard then shows estimates only, or the plan reading task's weekly numbers." }
        { $_ -in 'none', 'stale' } {
            if ($null -eq $settings) { $settings = [Text.Json.Nodes.JsonObject]::new() }
            $entry = [Text.Json.Nodes.JsonObject]::new()
            $entry['type'] = [Text.Json.Nodes.JsonValue]::Create('command')
            $entry['command'] = [Text.Json.Nodes.JsonValue]::Create("pwsh -NoProfile -File `"$($statusScript.Replace('\', '/'))`"")
            $settings['statusLine'] = $entry
            Write-Settings $settings
            [void][IO.Directory]::CreateDirectory($dataDir)   # the status line records nothing while it is missing
            Write-Host 'Added the status line. The first reading comes with the first reply in a terminal session of Claude Code.'
        }
    }
}

if ($StartAtLogon) {
    & (Join-Path $root 'tools\Register-StartupTask.ps1') -Start -TaskName $TaskName
    # The first start compiles the core and reads all transcripts.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $up = $false
    while (-not $up -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $up = Test-Answering
    }
    if (-not $up) { throw "The dashboard does not answer on $url. Run Start-Dashboard.ps1 by hand to see the error." }
    Write-Host "The dashboard runs: $url"
    if (-not $NoBrowser) { & (Join-Path $root 'tools\Open-Dashboard.ps1') }
}
elseif (-not (Test-InstanceRunning $dataDir)) { Write-Host "Start the dashboard by hand with: pwsh -File `"$startScript`"" }

if ($PlanReading) {
    [void][IO.Directory]::CreateDirectory($planDir)
    & (Join-Path $root 'tools\Register-PlanReadingTask.ps1') -TaskName $planTaskName
    Write-Host ''
    Write-Host 'One step is left for you. Run this in a terminal, accept the folder trust question, then close the session:'
    Write-Host "  $trustCommand"
}
