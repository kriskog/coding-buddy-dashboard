#Requires -Version 7.2
<#
.SYNOPSIS
    Sets up the dashboard for the current user, checks the setup, or removes it.
.DESCRIPTION
    With no switches it asks about each optional part. With switches it asks nothing, so a script or an AI agent
    can run it. Only -Firewall and -Https need administrator rights; all other parts need none. It can be run again:
    parts that are set up already stay or are renewed.
    What cannot be done is not asked about. When a step fails, the steps that do not need it are still done, a last line
    names what was not done, and the exit code is 1.

    It changes only what you choose:
    - StartAtLogon: a scheduled task that starts the dashboard hidden at logon (and starts it now).
    - StatusLine: the "statusLine" entry in Claude Code's settings.json. Only that entry is changed, and no copy of the file is made. A status line
      of your own is never replaced, and no other entry is changed.
    - ProtectFolder: only you, SYSTEM and Administrators keep access to this folder, so no other account can change the
      scripts that run as you.
    - Firewall: a Windows Firewall rule that blocks the dashboard's port for other computers (administrator rights).
    - PlanReading: a scheduled task that reads your plan percentages once an hour with Claude Code's /usage command.
      It sends no prompt to a model and uses no plan quota.
    - Https: a certificate for the name localhost, bound to the dashboard's port, so no other account on this computer
      can pose as the dashboard (administrator rights, once).
.PARAMETER StartAtLogon
    Registers the logon task and starts the dashboard.
.PARAMETER StatusLine
    Adds the status line that records the plan percentages.
.PARAMETER PlanReading
    Registers the hourly plan reading task.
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
    Keeps the folder and its data. Removes the HTTPS parts that the config of this folder names; other HTTPS parts
    of the dashboard on this computer are only reported (see -RemoveHttpsLeftovers).
    Every step that can be done is done. The exit code is 1 when something was not removed.
.PARAMETER RemoveHttpsLeftovers
    With -Uninstall or -Https: also removes the HTTPS parts of the dashboard that the config of this folder does not
    name: each certificate binding of the dashboard, on all ports, with its certificate and reservations. With
    -Uninstall, also reservations without a binding on the port of this folder, and certificates that no port uses.
    Another copy of the dashboard under your account loses its HTTPS with this. The parts of other accounts always stay.
.PARAMETER TaskName
    Name of the logon task; the plan reading task gets the same name plus ' - plan reading'. Default: 'Coding Buddy
    Dashboard (<your user name>)', because all users of a computer share one list of task names. Tasks that an older
    version made keep their names.
.PARAMETER Firewall
    Adds a Windows Firewall rule that closes the dashboard's port to other computers. The rule has the port in its name,
    and rules for other ports stay. Needs administrator rights: it
    asks for them, or prints the command when it cannot ask.
.PARAMETER Https
    Serves the dashboard on https://localhost:<port>/ only. Makes a certificate for the name localhost in the computer's
    certificate store and trusted roots, binds it to the port, and reserves three addresses for your account (the
    name localhost and the loopback addresses 127.0.0.1 and [::1]). Needs
    administrator rights once: it asks for them, or prints the command when it cannot ask. The access token is
    replaced, so sign in again with tools\Open-Dashboard.ps1. -Uninstall removes it all.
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
    [switch]$Firewall,
    [switch]$Https,
    [switch]$RemoveHttpsLeftovers,
    [string]$TaskName
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$startScript = Join-Path $root 'Start-Dashboard.ps1'
$planScript = Join-Path $root 'tools\Update-PlanReading.ps1'
$statusScript = Join-Path $root 'tools\statusline.ps1'
. (Join-Path $root 'tools\lib\Instance.ps1')
. (Join-Path $root 'tools\lib\Folder-Access.ps1')
. (Join-Path $root 'tools\lib\Https.ps1')
. (Join-Path $root 'tools\lib\Config.ps1')
$planTaskName = if ($TaskName) { "$TaskName - plan reading" } else { Get-DashboardTaskName $planScript ' - plan reading' }
if (-not $TaskName) { $TaskName = Get-DashboardTaskName $startScript }
$ruleName = 'Coding Buddy Dashboard - block inbound'   # and the port; the rules of version 1.2.1 and older have no port in the name
function ConvertTo-Quoted([string]$s) { "'" + [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($s) + "'" }
$unblockCommand = "Get-ChildItem -LiteralPath $(ConvertTo-Quoted $root) -Recurse -File | Unblock-File"

$cfg = @{}; $configProblems = @()
foreach ($name in 'config.json', 'config.local.json') {
    $p = Join-Path $root $name
    if (Test-Path -LiteralPath $p) {
        try { $c = Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable }
        catch {
            if (-not ($Check -or $Uninstall)) { throw "$p is not valid JSON: $($_.Exception.Message)" }
            if ($Check) { $configProblems += "$p is not valid JSON, so the dashboard does not start. Correct it: $($_.Exception.Message) The lines below do not use its settings." }
            else { Write-Warning "$p is not valid JSON, so its settings are not used here." }
            continue
        }
        foreach ($k in $c.Keys) { if ($k -notlike '_*') { $cfg[$k] = $c[$k] } }
    }
}
$portProblem = ''
$savedPort = try { Get-ConfigPort $cfg $root } catch {
    if (-not ($Check -or $Uninstall -or $Port)) { throw }
    $portProblem = $_.Exception.Message
    if ($Port -and -not ($Check -or $Uninstall)) { 0 } else { 8787 }   # 0: -Port is a change then, and is saved
}
$activePort = $savedPort   # -Port replaces it, in the setup part only
# HTTPS (-Https): on only with true, and with the thumbprint of the certificate that setup made. A value that is not
# true or false is refused, as the dashboard refuses it. The check and the removal go on, and look as if it is on.
$httpsOn = try { Get-HttpsSetting $cfg } catch {
    if (-not ($Check -or $Uninstall)) { throw }
    Write-Warning $_.Exception.Message
    $true
}
$savedThumb = if ("$($cfg.httpsThumbprint)" -match '\A[0-9A-Fa-f]{40}\z') { "$($cfg.httpsThumbprint)".ToUpperInvariant() } else { '' }
$mySid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($RemoveHttpsLeftovers -and -not ($Uninstall -or $Https)) { throw '-RemoveHttpsLeftovers works only with -Uninstall or -Https.' }
# True when the config of this folder names HTTPS parts. Parts that it does not name can be another copy's, so they
# are removed only with -RemoveHttpsLeftovers.
$httpsNamed = $httpsOn -or $savedThumb -or $cfg.ContainsKey('https')
# The other ports with HTTPS parts of the dashboard under this account. Those with the saved certificate are named by
# the config (the port was changed by hand): the step as administrator removes them. The rest are leftovers.
function Get-HttpsMovedPort([int]$Current) { @(Get-HttpsLeftover $Current $true | Where-Object { $savedThumb -and $_.Thumbprint -eq $savedThumb } | ForEach-Object Port) }
function Get-HttpsLeftoverPort([int]$Current, [bool]$Named) { @(Get-HttpsLeftover $Current $Named | Where-Object { -not $savedThumb -or $_.Thumbprint -ne $savedThumb } | ForEach-Object Port) }
$leftoverCommand = "pwsh -File `"$(Join-Path $root 'Setup.ps1')`" -Uninstall -RemoveHttpsLeftovers"
$leftoverNote = 'That command is a full uninstall: it also stops the dashboard of this folder and removes its scheduled tasks and status line entry, and it removes the HTTPS parts of every copy of the dashboard under your account, on all ports.'
$localPath = Join-Path $root 'config.local.json'
function Get-Url { "$(if ($httpsOn) { 'https' } else { 'http' })://localhost:$activePort/" }
$url = Get-Url
$dataDir = if ($cfg.dataDir) { [IO.Path]::GetFullPath($cfg.dataDir, $root) } else { Join-Path $root 'data' }
# The same order as Start-Dashboard.ps1.
$claudeDir = if ($cfg.claudeDir) { Resolve-ClaudeDir $cfg.claudeDir $root } elseif ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$settingsPath = Join-Path $claudeDir 'settings.json'

# ---------- state ----------

# What could not be done, for the last line and the exit code.
$notDone = [Collections.Generic.List[string]]::new()
function Add-NotDone([string]$Part, [string]$Reason) {
    if ($Reason) { Write-Warning $Reason }
    if (-not $notDone.Contains($Part)) { $notDone.Add($Part) }
}

# settings.json as a JSON tree, which keeps the key order and all values as they are. Null when there is no file.
function Read-Settings([string]$Path = $settingsPath) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if (-not $text.Trim()) { return $null }
    try { $node = [Text.Json.Nodes.JsonNode]::Parse($text) }
    catch { throw "$Path is not plain JSON (comments or an error in it), so it was not changed. Change it by hand (docs\manual-setup.md)." }
    if ($node -isnot [Text.Json.Nodes.JsonObject]) { throw "$Path does not hold a JSON object, so it was not changed." }
    return , $node
}
# The same for a file with comments or trailing commas. Only to look at: such a file is never written from the tree,
# because the comments would be lost. Throws when the text is no JSON at all.
function ConvertFrom-LooseJson([string]$Text) {
    $opt = [Text.Json.JsonDocumentOptions]@{ CommentHandling = 'Skip'; AllowTrailingCommas = $true }
    return , [Text.Json.Nodes.JsonNode]::Parse($Text, $null, $opt)
}

# No backup copy is made: it would hold everything that settings.json holds, also keys in "env", and nobody deletes it.
# The write is safe without one: only "statusLine" may differ from the file as it is now, and the file is replaced in one step.
function Write-Settings($Node) {
    $now = Read-Settings
    $keys = @(if ($now) { $now.GetEnumerator().ForEach{ $_.Key } }) | Where-Object { $_ -ne 'statusLine' }
    $new = @($Node.GetEnumerator().ForEach{ $_.Key }) | Where-Object { $_ -ne 'statusLine' }
    $same = ($keys -join "`n") -ceq ($new -join "`n")
    $text = { param($n) if ($null -eq $n) { 'null' } else { $n.ToJsonString() } }   # a value can be null
    foreach ($k in $keys) { if ($same) { $same = (& $text $now[$k]) -ceq (& $text $Node[$k]) } }
    if (-not $same) { throw "$settingsPath changed while setup ran, so it was not changed. Run setup again." }
    [void][IO.Directory]::CreateDirectory($claudeDir)
    Write-Json $settingsPath $Node
}
# Backups from versions before 1.1.0.
function Get-OldBackup { @(Get-ChildItem -LiteralPath $claudeDir -File -Filter 'settings.json.bak-*' -ErrorAction SilentlyContinue | Where-Object Name -Match '^settings\.json\.bak-\d{8}-\d{6}-\d{3}$') }
function Get-OldBackupText {
    $n = (Get-OldBackup).Count
    if ($n) { "$n backup(s) of settings.json from an older version of this setup are in $claudeDir. They can hold keys. When your settings work, delete them: Get-ChildItem -LiteralPath $(ConvertTo-Quoted $claudeDir) -Filter 'settings.json.bak-*' | Remove-Item" }
}
function Write-Json([string]$Path, $Node) {
    $opt = [Text.Json.JsonSerializerOptions]::new()
    $opt.WriteIndented = $true
    $opt.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    Write-FileText $Path ($Node.ToJsonString($opt) + "`n")
}
function Write-FileText([string]$Path, [string]$Text) {
    # A new file next to it, then one step that puts it in place: a stop half way leaves the old file whole.
    $link = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($link -and $link.LinkTarget) { $Path = $link.ResolveLinkTarget($true).FullName }   # a linked file stays a link
    $tmp = "$Path.new-$PID"
    try {
        [IO.File]::WriteAllText($tmp, $Text)
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) }   # keeps the permissions of the file
        else { [IO.File]::Move($tmp, $Path) }
    }
    finally {
        # Never delete the only copy: when the step failed half way and the file is gone, the new one takes its place.
        if (Test-Path -LiteralPath $tmp) {
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $tmp -Force } else { [IO.File]::Move($tmp, $Path) }
        }
    }
}

# 'none', 'ours', 'other' or 'stale', as for the tasks.
function Get-StatusLineState($Node) {
    if ($Node -isnot [Text.Json.Nodes.JsonObject] -or $null -eq $Node['statusLine']) { return 'none' }
    $cmd = $Node['statusLine']
    $text = if ($cmd -is [Text.Json.Nodes.JsonObject] -and $cmd['command']) { $cmd['command'].ToString() } else { '' }
    if ($text.Replace('/', '\').Contains($statusScript, [StringComparison]::OrdinalIgnoreCase)) { return 'ours' }
    Get-OtherState $text 'tools\statusline.ps1'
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
    try { $page = (Invoke-WebRequest $url -TimeoutSec 5 -NoProxy).Content } catch { return $false }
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
    Get-ChildItem -LiteralPath $root, (Join-Path $root 'src'), (Join-Path $root 'tools'), (Join-Path $root 'tools\lib'), (Join-Path $root 'tools\dev') -File -Filter *.ps1 -ErrorAction SilentlyContinue |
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

# 'ok', 'none', 'port' (the rules are for other ports, or turned off), or 'unknown' when the rules cannot be read.
# Through the firewall's COM interface: the firewall cmdlets need administrator rights to read.
function Get-FirewallState {
    try {
        $rules = @((New-Object -ComObject HNetCfg.FwPolicy2).Rules | Where-Object { $_.Name -eq $ruleName -or "$($_.Name)".StartsWith("$ruleName (port ") })
        if (-not $rules.Count) { return 'none' }
        # Direction 1 = in, action 0 = block, protocol 6 = TCP.
        $good = $rules | Where-Object { $_.Enabled -and $_.Direction -eq 1 -and $_.Action -eq 0 -and $_.Protocol -eq 6 -and ("$($_.LocalPorts)" -split ',') -contains "$activePort" }
        if ($good) { 'ok' } else { 'port' }
    }
    catch { 'unknown' }
}

# The text of the command that makes the rule for a port. It replaces a rule for the same port, and leaves the rules for
# other ports alone: they can belong to another copy or another account. No double quotes: it goes on a command line.
function Get-FirewallCommand([int]$ForPort) {
    $name = "$ruleName (port $ForPort)"
    "Get-NetFirewallRule -DisplayName '$ruleName', '$name' -ErrorAction SilentlyContinue | Where-Object { (@((Get-NetFirewallPortFilter -AssociatedNetFirewallRule `$_).LocalPort) -join ',') -eq '$ForPort' } | Remove-NetFirewallRule; " +
    "New-NetFirewallRule -DisplayName '$name' -Direction Inbound -Protocol TCP -LocalPort $ForPort -Action Block | Out-Null"
}

function Test-Admin { [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
# Runs a command text of tools\lib\Https.ps1 as administrator: here when this process has the rights, else in one elevated
# PowerShell that Windows asks the user for. The text goes inline, so the elevated part runs no file of this folder.
# When it cannot ask, it does nothing. The caller checks the result itself.
function Invoke-Elevated([string]$Text) {
    if (Test-Admin) { try { & ([scriptblock]::Create($Text)) | Out-Null } catch { Write-Warning $_.Exception.Message }; return }
    if ([Console]::IsInputRedirected) { return }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Text))
    try { Start-Process (Join-Path $PSHOME 'pwsh.exe') -Verb RunAs -WindowStyle Hidden -Wait -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded }
    catch { Write-Warning "No administrator rights: $($_.Exception.Message)" }
}
function Write-ElevatedCommand([string]$Text) {
    Write-Host 'Read this, then run it in a PowerShell window that you opened as administrator (all lines):'
    Write-Host ''; Write-Host $Text; Write-Host ''
}
# The text of the elevated command comes from tools\lib\Https.ps1 in this folder. When another account can change the files
# here, or put another folder in this place, it could change what runs as administrator. Text, or nothing.
function Get-FolderRisk {
    if (Test-OthersCanWrite) { return "$othersText Run Setup.ps1 -ProtectFolder first." }
    $p = Get-ParentText
    if ($p) { "$p Move the dashboard folder first." }
}
$riskNote = 'That does not undo a change that someone already made to the files: read the command that setup prints before you run it as administrator.'

$noClaudeText = if ($cfg.claudeDir) { 'The path comes from "claudeDir" in the config. Correct it there if Claude Code uses another folder.' }
elseif ($env:CLAUDE_CONFIG_DIR) { 'The path comes from the environment variable CLAUDE_CONFIG_DIR. Correct it if Claude Code uses another folder.' }
else { 'Install Claude Code and start one session first.' }

# ---------- check ----------

if ($Check) {
    $script:missing = 0
    function Write-State([string]$State, [string]$Text) {
        if ($State -eq 'MISSING') { $script:missing++ }
        Write-Host ('{0,-8} {1}' -f $State, $Text)
    }
    foreach ($p in $configProblems) { Write-State 'MISSING' $p }
    if (-not (Test-Path -LiteralPath $claudeDir)) { Write-State 'MISSING' "Claude Code folder: $claudeDir. $noClaudeText" }
    elseif (-not (Test-Path -LiteralPath (Join-Path $claudeDir 'projects'))) { Write-State 'OPTION' "Claude Code folder: $claudeDir. It has no sessions yet (no folder `"projects`"). $noClaudeText" }
    else { Write-State 'OK' "Claude Code folder: $claudeDir" }
    if ($portProblem) { Write-State 'MISSING' $portProblem }
    $blocked = @(Get-BlockedFile)
    if ($blocked.Count) { Write-State 'MISSING' "$($blocked.Count) scripts are blocked (downloaded files). Run: $unblockCommand" }
    if (Test-OthersCanWrite) { Write-State 'OPTION' "$othersText -ProtectFolder removes their access." }
    else { Write-State 'OK' 'No other account can change the scripts' }
    $parentText = Get-ParentText
    if ($parentText) { Write-State 'OPTION' $parentText }
    if (Test-Path -LiteralPath $dataDir) {
        if (Test-PrivateFolder $dataDir) { Write-State 'OK' 'The data folder is private' }
        else { Write-State 'OPTION' "Other accounts have access to the data folder $dataDir, which holds the access token. The dashboard closes it at its next start." }
    }
    $gitFolders = @($cfg.gitDiffFolders | Where-Object { $_ })
    $gitWhy = if ($gitFolders.Count) { 'the Git diff of the folders in gitDiffFolders needs it' } else { 'nothing needs it now. It is for updates, and for folders in gitDiffFolders' }
    foreach ($t in @{ n = 'git'; why = $gitWhy }, @{ n = 'claude'; why = 'the plan reading task needs it' }) {
        if (Get-Command $t.n -ErrorAction SilentlyContinue) {
            $old = $t.n -eq 'git' -and $gitFolders.Count -and "$(git --version)" -match '(\d+)\.(\d+)' -and [version]"$($Matches[1]).$($Matches[2])" -lt [version]'2.45'
            if ($old) { Write-State 'OPTION' "$(git --version) is old. The Git diff (gitDiffFolders) counts on protections in Git 2.45 and later: winget upgrade --id Git.Git -e" }
            else { Write-State 'OK' "$($t.n) is on PATH" }
        }
        else { Write-State 'OPTION' "$($t.n) is not on PATH: $($t.why)" }
    }
    if (Test-Answering) { Write-State 'OK' "The dashboard runs: $url" }
    elseif (Test-InstanceRunning $dataDir) { Write-State 'OPTION' "The dashboard runs, but does not answer on $url. It is still starting, or it uses another port or older files: restart it." }
    elseif (Test-PortInUse) { Write-State 'MISSING' "Another program uses port $activePort. Choose another one: pwsh -File .\Setup.ps1 -Port $(Get-FreePort ($activePort + 1))" }
    else { Write-State 'OPTION' 'The dashboard does not run' }
    foreach ($t in @{ n = $TaskName; s = $startScript; o = 'StartAtLogon' }, @{ n = $planTaskName; s = $planScript; o = 'PlanReading' }) {
        switch (Get-TaskState $t.n $t.s) {
            'ours' {
                $problem = Get-TaskProblem (Get-ScheduledTask -TaskName $t.n) $t.s
                if ($problem) { Write-State 'OPTION' "Task '$($t.n)' is not as setup makes it: $problem. -$($t.o) registers it again." }
                else { Write-State 'OK' "Task '$($t.n)' is registered" }
            }
            'other' { Write-State 'OPTION' "Task '$($t.n)' belongs to a dashboard in another folder" }
            'stale' { Write-State 'OPTION' "Task '$($t.n)' points to a folder that is gone (-$($t.o) replaces it)" }
            'none' { Write-State 'OPTION' "Task '$($t.n)' is not registered (-$($t.o))" }
        }
    }
    try {
        switch (Get-StatusLineState (Read-Settings)) {
            'ours' { Write-State 'OK' 'The status line is set' }
            'other' { Write-State 'OPTION' 'settings.json has another status line, so no plan percentages are recorded from it (-PlanReading gets them another way)' }
            'stale' { Write-State 'OPTION' 'The status line points to a folder that is gone (-StatusLine replaces it)' }
            'none' { Write-State 'OPTION' 'The status line is not set (-StatusLine)' }
        }
    }
    catch { Write-State 'OPTION' $_.Exception.Message }
    $backupText = Get-OldBackupText
    if ($backupText) { Write-State 'OPTION' $backupText }
    switch (Get-FirewallState) {
        'ok' { Write-State 'OK' "A firewall rule closes port $activePort to other computers" }
        'none' { Write-State 'OPTION' "No firewall rule closes port $activePort to other computers (-Firewall). Windows blocks most of this already; docs\privacy-and-security.md, Close the port to the network" }
        'port' { Write-State 'OPTION' "No firewall rule of the dashboard blocks port ${activePort}: the rule that is there is for another port, or turned off (-Firewall adds one for this port)" }
    }
    if ($httpsOn) {
        $httpsState = Get-HttpsState $activePort $savedThumb
        $line = Get-HttpsCheckLine $httpsState.State $activePort $httpsState.NotAfter $httpsState.Detail
        Write-State $line.Level $line.Text
    }
    # Not in the config, but on the computer: a setup that was not finished, or the dashboard of another copy or account.
    elseif (Get-HttpsBoundThumbprint $activePort) {
        if ((Get-DashReserved $activePort $mySid) -eq 'other') { Write-State 'OPTION' "Port $activePort has the HTTPS certificate of a dashboard of another account. Choose another port for this one (-Port)." }
        else { Write-State 'OPTION' "Port $activePort has the dashboard's HTTPS certificate, but HTTPS is not on in the config of this folder, so the dashboard uses plain HTTP. -Https turns it on. If no other copy of the dashboard uses the certificate, you can remove it with (administrator rights): $leftoverCommand. $leftoverNote" }
    }
    else {
        # Reserved, but nothing is bound: a setup that was stopped between the two steps.
        $own = @(Get-HttpsOwnUrl $activePort)
        if ($own.Count) { Write-State 'OPTION' "Reserved for your account, but port $activePort has no certificate of the dashboard: $($own -join ', '). A setup that was not finished leaves this. -Https finishes it. To remove the reservations instead (administrator rights): $leftoverCommand. $leftoverNote" }
        Write-State 'OPTION' 'The dashboard uses plain HTTP: while it does not run, another account on this computer can pose as it (-Https; docs\privacy-and-security.md, HTTPS)'
    }
    $moved = @(Get-HttpsMovedPort $activePort)
    if ($moved.Count) { Write-State 'OPTION' "Port $($moved -join ', ') still has the saved HTTPS certificate, with its binding and reservations: the port was changed without setup. -Https removes these parts (administrator rights)." }
    $rest = @(Get-HttpsLeftoverPort $activePort $true)
    if ($rest.Count) { Write-State 'OPTION' "Port $($rest -join ', ') has HTTPS parts of the dashboard that the config of this folder does not name: another copy of the dashboard under your account, or an older setup. If no copy uses them, -RemoveHttpsLeftovers removes them, on all ports (administrator rights): with -Https, which keeps HTTPS for this folder, or with -Uninstall, which is a full uninstall." }
    $stray = @(Get-HttpsStrayCert)
    if ($stray.Count) { Write-State 'OPTION' "$($stray.Count) certificate(s) '$script:HttpsSubject' that no port uses are in the computer's certificate stores. $(if ($httpsNamed) { '-Uninstall' } else { '-Uninstall -RemoveHttpsLeftovers' }) removes them, as part of a full uninstall (administrator rights)." }
    $reading = Join-Path $dataDir 'ratelimits.json'
    if (Test-Path -LiteralPath $reading) { Write-State 'OK' "Last plan reading: $((Get-Item -LiteralPath $reading).LastWriteTime.ToString('yyyy-MM-dd HH:mm'))" }
    else { Write-State 'OPTION' 'No plan reading yet: it comes with the first run of the plan reading task, or with the first reply in a terminal session of Claude Code' }
    exit $(if ($script:missing) { 1 } else { 0 })
}

# ---------- uninstall ----------

if ($Uninstall) {
    # Every step on its own: one that fails does not stop the next one.
    if ($portProblem) { Write-Warning $portProblem }
    foreach ($t in @{ n = $planTaskName; s = $planScript; r = 'Register-PlanReadingTask.ps1' }, @{ n = $TaskName; s = $startScript; r = 'Register-StartupTask.ps1' }) {
        try {
            switch (Get-TaskState $t.n $t.s) {
                { $_ -in 'ours', 'stale' } { & (Join-Path $root "tools\$($t.r)") -Unregister -TaskName $t.n }
                'other' { Write-Host "Kept the task '$($t.n)': it belongs to a dashboard in another folder." }
            }
        }
        catch { Add-NotDone "the task '$($t.n)'" "The task '$($t.n)' was not removed: $($_.Exception.Message)" }
    }
    try {
        $node = Read-Settings
        if ((Get-StatusLineState $node) -in 'ours', 'stale') {
            [void]$node.Remove('statusLine')
            Write-Settings $node
            Write-Host 'Removed the status line entry.'
        }
    }
    catch {
        $why = $_.Exception.Message
        # Not a failure when the file has no status line of this folder.
        $state = try { Get-StatusLineState (ConvertFrom-LooseJson ([IO.File]::ReadAllText($settingsPath))) } catch { 'unknown' }
        if ($state -notin 'none', 'other') { Add-NotDone 'the status line entry' "$why Delete the `"statusLine`" entry by hand, if its command runs tools\statusline.ps1." }
    }
    if (Test-InstanceRunning $dataDir) { Write-Warning 'A dashboard that was started by hand still runs. Press Ctrl+C in its window.' }
    # Turns HTTPS off in config.local.json when the parts are gone: without them the dashboard does not start.
    # KeepThumbprint: some parts stay, and a later uninstall must find them.
    function Clear-HttpsConfig([switch]$KeepThumbprint) {
        try {
            $local = Read-Settings $localPath
            if ($null -eq $local -or -not ($local.ContainsKey('https') -or $local.ContainsKey('httpsThumbprint'))) { return }
            if (-not $KeepThumbprint) { [void]$local.Remove('https'); [void]$local.Remove('httpsThumbprint') }
            elseif ($local.ContainsKey('https')) { $local['https'] = [Text.Json.Nodes.JsonValue]::Create($false) }
            Write-Json $localPath $local
        }
        catch {
            # With comments in the file, only the one value changes. When it is not clear which text that is, nothing does.
            $why = $_.Exception.Message
            $isOff = { param($Text) $n = ConvertFrom-LooseJson $Text; $n -is [Text.Json.Nodes.JsonObject] -and (-not $n.ContainsKey('https') -or ($null -ne $n['https'] -and $n['https'].ToJsonString() -eq 'false')) }
            try {
                $text = [IO.File]::ReadAllText($localPath)
                if (& $isOff $text) { return }
                $rx = [regex]'("https"\s*:\s*)true\b'
                $new = $rx.Replace($text, '${1}false')
                if ($rx.Matches($text).Count -eq 1 -and (& $isOff $new)) { Write-FileText $localPath $new; return }
            }
            catch { $why = $_.Exception.Message }
            Add-NotDone 'the HTTPS setting in config.local.json' "The HTTPS parts are removed, but the setting is not: $why $(if ($KeepThumbprint) { 'Set "https" to false in it by hand' } else { 'Delete "https" and "httpsThumbprint" from it by hand' }). Until then the dashboard does not start."
        }
    }
    # A port that cannot be read names nothing. The default in its place can be the port of another copy, so only the port
    # that has the saved certificate counts.
    $portUnknown = $false
    if ($portProblem -and $httpsNamed) {
        $bound = @(Get-HttpsMovedPort 0)
        if ($bound.Count) { $savedPort = $bound[0] } else { $portUnknown = $true }
    }
    # The HTTPS parts that the config of this folder names are removed: those of the saved port, the saved
    # certificate where it is bound, and certificates that no port uses. With -RemoveHttpsLeftovers, all parts of the
    # dashboard under this account. Without a name in the config and without the switch, nothing is removed: a part
    # that is found then can belong to another copy of the dashboard, so it is only reported.
    try {
        if ($portUnknown) {
            Add-NotDone 'the HTTPS parts' "The HTTPS parts were not removed. $portProblem Then run Setup.ps1 -Uninstall again."
        }
        elseif ($httpsNamed -or $RemoveHttpsLeftovers) {
            $remove = @{ Port = $savedPort; Sid = $mySid; OldThumbprint = $savedThumb; Remove = $true; All = [bool]$RemoveHttpsLeftovers }
            # What the step as administrator still has to remove, in words.
            $pending = {
                (Get-HttpsRemains $savedPort $savedThumb).Removable
                $n = @(Get-HttpsStrayCert | Where-Object { $_ -ne $savedThumb }).Count
                if ($n) { "$n certificate(s) '$script:HttpsSubject' that no port uses" }
                $ports = @(Get-HttpsMovedPort $savedPort) + @(if ($RemoveHttpsLeftovers) { Get-HttpsLeftoverPort $savedPort $true })
                if ($ports.Count) { "the certificate binding of the dashboard on port $($ports -join ', '), with its certificate and reservations" }
            }
            if (@(& $pending).Count) {
                $risk = Get-FolderRisk
                if ($risk) { Write-Warning "The HTTPS parts are not removed by setup itself: $risk $riskNote" }
                else { Invoke-Elevated (Get-HttpsElevatedCommand @remove -Compact) }
            }
            $saved = Get-HttpsRemains $savedPort $savedThumb
            $done = -not $saved.Removable.Count
            if ($done -and $httpsNamed -and $saved.Stays.Count) {
                # Plain HTTP, but the config still names the parts: a later uninstall must find them.
                Clear-HttpsConfig -KeepThumbprint
                Write-Warning "Not removed: $($saved.Stays -join ', and '). An address of the port is reserved for another account, or another program uses the certificate, so setup leaves this alone. If it is the dashboard of that account, there is nothing to do. If it is yours, run Setup.ps1 -Uninstall again when that reservation is gone (netsh http show urlacl): the config of this folder still names the parts. The dashboard uses plain HTTP now."
            }
            elseif ($done) {
                # Back to plain HTTP, as before -Https.
                Clear-HttpsConfig
                if ($httpsNamed) { Write-Host "Removed the HTTPS certificate, its binding to port $savedPort and the reservations of $(Get-HttpsUrlText $savedPort).$(if (-not $notDone.Contains('the HTTPS setting in config.local.json')) { ' The dashboard uses plain HTTP again.' })" }
            }
            $left = @(& $pending)
            if ($left.Count) {
                Add-NotDone 'the HTTPS parts' "HTTPS parts are still on this computer: $($left -join '; '). Removing them needs administrator rights."
                Write-ElevatedCommand (Get-HttpsElevatedCommand @remove)
                Write-Host "Then run Setup.ps1 -Uninstall$(if ($RemoveHttpsLeftovers) { ' -RemoveHttpsLeftovers' }) again.$(if (-not $done -and $httpsOn) { ' Until then the dashboard stays on HTTPS, and does not start without these parts.' })"
            }
            elseif ($RemoveHttpsLeftovers) { Write-Host 'No HTTPS parts of the dashboard are left that setup can find and remove under your account. Reservations without a certificate on other ports are not looked for: netsh http show urlacl lists them.' }
        }
        if (-not $RemoveHttpsLeftovers -and -not $portUnknown) {
            $ports = @(Get-HttpsLeftoverPort $savedPort $httpsNamed)
            $stray = if ($httpsNamed) { 0 } else { @(Get-HttpsStrayCert).Count }
            # Reservations without a binding: a setup that was stopped between the two steps.
            $own = if ($httpsNamed -or $savedPort -in $ports) { @() } else { @(Get-HttpsOwnUrl $savedPort) }
            $found = @(if ($ports.Count) { "a certificate binding of the dashboard on port $($ports -join ', '), with its reservations" }; if ($own.Count) { "the reservation for your account of $($own -join ', ')" }; if ($stray) { "$stray certificate(s) '$script:HttpsSubject' that no port uses" }) -join ', and '
            if ($found) {
                Write-Warning "Not removed, because the config of this folder does not name it: $found. Another copy of the dashboard under your account can use it. If none does, remove it with (administrator rights): $leftoverCommand. $leftoverNote"
            }
        }
    }
    catch { Add-NotDone 'the HTTPS parts' "The HTTPS parts were not removed: $($_.Exception.Message)" }
    $backupText = Get-OldBackupText
    if ($backupText) { Write-Warning $backupText }
    $stays = "The folder and its data are still there: $root. See docs\manual-setup.md, Uninstall, for what is left."
    if ($notDone.Count) {
        Write-Host $stays
        Write-Warning "Not done: $($notDone -join ', '). The messages above say why. All other steps are done."
        exit 1
    }
    Write-Host "Done. $stays"
    return
}

# ---------- setup ----------

if (-not (Test-Path -LiteralPath $claudeDir)) { throw "No Claude Code folder at $claudeDir. $noClaudeText" }
if (@(Get-BlockedFile).Count) { throw "Windows blocks the scripts because they were downloaded. Run: $unblockCommand" }
if (-not $cfg.claudeDir -and $env:CLAUDE_CONFIG_DIR -and -not ([Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'User') -or [Environment]::GetEnvironmentVariable('CLAUDE_CONFIG_DIR', 'Machine'))) {
    Write-Warning 'CLAUDE_CONFIG_DIR is set only in this session, so the scheduled tasks do not see it. Set "claudeDir" in config.local.json too.'
}

if ($Port) {
    $activePort = $Port; $url = Get-Url
    # A saved port alone does nothing until a restart, so renew the logon task that runs it.
    if ((Get-TaskState $TaskName $startScript) -eq 'ours') { $StartAtLogon = $true }
}
# Why a part cannot be done, or nothing. Asked before anything is changed.
$byHand = 'The dashboard runs already, started by hand. Press Ctrl+C in its window, then run this again.'
function Get-StartProblem {
    if ((Get-TaskState $TaskName $startScript) -eq 'other') { return "The task '$TaskName' belongs to a dashboard in another folder. Run that folder's Setup.ps1 -Uninstall first." }
    if ((Test-InstanceRunning $dataDir) -and -not (Test-Stoppable)) { return $byHand }
}
function Get-StatusLineProblem {
    try { [void](Read-Settings) } catch { return $_.Exception.Message }
    # Claude Code can run the status line through a Unix shell, which gives these characters a meaning inside quotes.
    if ($root -match '[$`]') { "The status line does not work from a folder with `$ or `` in its path: $root. Move the folder first." }
}
function Get-PlanProblem {
    if ((Get-TaskState $planTaskName $planScript) -eq 'other') { return "The task '$planTaskName' belongs to a dashboard in another folder. Run that folder's Setup.ps1 -Uninstall first." }
    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { 'The plan reading task needs the claude command on PATH.' }
}
$open = Test-OthersCanWrite
$asked = $false; $interactive = $false
if (-not ($StartAtLogon -or $StatusLine -or $PlanReading -or $ProtectFolder -or $Firewall -or $Https -or $Port)) {
    if ([Console]::IsInputRedirected) { throw 'Nothing chosen. Use one or more of -StartAtLogon, -StatusLine, -PlanReading, -ProtectFolder, -Firewall, -Https and -Port, or -Check.' }
    $interactive = $true
    function Read-YesNo([string]$Question) { (Read-Host "$Question [y/N]").Trim() -in 'y', 'yes' }
    if ($open) {
        Write-Host $othersText
        $asked = $true
        $ProtectFolder = (Read-Host 'Remove their access to this folder? [Y/n]').Trim() -notin 'n', 'no'
    }
    # What cannot be done is not asked about: a yes would only fail later.
    function Test-Askable([string]$What, [string]$Problem) {
        if ($Problem) { Write-Host "Not asked: $What. $Problem" }
        -not $Problem
    }
    $localProblem = try { [void](Read-Settings $localPath); '' } catch { $_.Exception.Message }
    $askLocal = Test-Askable 'the port and HTTPS' $localProblem
    $default = if ((Test-PortInUse) -and -not (Test-InstanceRunning $dataDir)) { Get-FreePort ($activePort + 1) } else { $activePort }
    while ($askLocal) {
        $answer = (Read-Host "Port for the dashboard [$default]").Trim()
        $n = 0
        if (-not $answer) { $n = $default }
        elseif (-not [int]::TryParse($answer, [ref]$n) -or $n -lt 1024 -or $n -gt 65535) { Write-Host 'Type a number from 1024 to 65535.'; continue }
        $activePort = $n   # Test-PortInUse looks at this one
        if ($n -ne $savedPort -and (Test-PortInUse)) { Write-Host "Another program uses port $n. Port $(Get-FreePort ($n + 1)) is free."; continue }
        break
    }
    $url = Get-Url
    if ((Get-TaskState $TaskName $startScript) -eq 'ours') {
        Write-Host 'The dashboard starts at every logon already.'
        $StartAtLogon = $activePort -ne $savedPort   # as with -Port: restart it on the new port
    }
    else { $StartAtLogon = (Test-Askable 'the start at logon' (Get-StartProblem)) -and (Read-YesNo 'Start the dashboard hidden at every logon?') }
    $StatusLine = (Test-Askable 'the status line' (Get-StatusLineProblem)) -and (Read-YesNo "Record your plan percentages with a Claude Code status line? (changes only the `"statusLine`" entry in $settingsPath)")
    $PlanReading = (Test-Askable 'the hourly plan reading' (Get-PlanProblem)) -and (Read-YesNo 'Read your plan percentages every hour in the background? (runs the /usage command of Claude Code; uses no plan quota)')
    if ((Get-FirewallState) -in 'none', 'port') { $Firewall = Read-YesNo "Close port $activePort to other computers with a Windows Firewall rule? (asks for administrator rights)" }
    if ($httpsOn -and $activePort -eq $savedPort -and (Get-HttpsState $activePort $savedThumb).State -eq 'ok') { Write-Host 'The dashboard uses HTTPS already.' }
    elseif ($askLocal) { $Https = Read-YesNo 'Serve the dashboard over HTTPS, so no other account on this computer can pose as it? (asks for administrator rights once)' }
}
$portChanged = $activePort -ne $savedPort
# With HTTPS on, the certificate binding and the reservations move with the port.
if ($httpsOn -and $portChanged) { $Https = $true }
# What -Https has to do: nothing ('ok'), take over parts that are complete already ('adopt': the printed command was
# run by hand), or the step as administrator ('make').
$httpsTodo = ''; $found = $null
if ($Https) {
    # Parts on other ports go away only in the step as administrator.
    $elsewhere = @(Get-HttpsMovedPort $activePort).Count -or ($RemoveHttpsLeftovers -and @(Get-HttpsLeftoverPort $activePort $true).Count)
    if ($httpsOn -and -not $portChanged -and -not $elsewhere -and (Get-HttpsState $activePort $savedThumb).State -eq 'ok') { $httpsTodo = 'ok' }
    else {
        $found = Get-HttpsBoundThumbprint $activePort
        $httpsTodo = if ($found -and -not $elsewhere -and (Get-HttpsState $activePort $found).State -eq 'ok') { 'adopt' } else { 'make' }
    }
}
$taskOurs = (Get-TaskState $TaskName $startScript) -eq 'ours'
$stopped = $false        # the dashboard was stopped for the step as administrator
$httpsRefused = $false   # the questions were answered, and HTTPS could not be done
$httpsLater = 'pwsh -File .\Setup.ps1 -Https'
$httpsBegan = $false     # the step as administrator was tried: from there on, setup does not stop for HTTPS
# HTTPS cannot be done. With -Https, setup stops while nothing is changed. Later, and after the questions, only HTTPS is
# left out: the other steps still count.
function Stop-Https([string]$Text) {
    if ($interactive) { Write-Warning $Text }
    elseif ($httpsBegan) { Add-NotDone 'HTTPS' $Text }
    else { throw $Text }
    $script:httpsTodo = ''; $script:httpsRefused = $true
    if (-not $httpsOn) { return }
    # HTTPS stays on as it was, so the port stays too: its certificate is bound to the old one.
    if ($portChanged) {
        $script:httpsLater += " -Port $activePort"
        $script:activePort = $savedPort; $script:portChanged = $false
        $script:url = Get-Url
    }
    # The task is there already: it only has to start what was stopped.
    if ($taskOurs) { $script:StartAtLogon = $stopped }
}
# A new certificate or address needs a restart, as a new port does.
$startAsked = [bool]$StartAtLogon   # not only for HTTPS
if ($httpsTodo -in 'adopt', 'make' -and $taskOurs) { $StartAtLogon = $true }

# Everything that can refuse comes first, so a refusal leaves nothing half done.
if ($StartAtLogon) {
    $problem = Get-StartProblem
    if ($problem) {
        if ($startAsked -and -not $interactive) { throw $problem }
        # Only HTTPS needs the restart: without it, the dashboard keeps running as it is. After the questions, the other answers still count.
        if ($startAsked) { Add-NotDone 'the start of the dashboard' $problem }
        else { Stop-Https $problem }
        $StartAtLogon = $false
    }
}
# The step as administrator binds the certificate only while nothing listens on the port: a program that is there
# already could be another account's. So the dashboard is stopped first, and that must be possible.
if ($httpsTodo -eq 'make') {
    $httpsProblem = Get-HttpsPortProblem $activePort $mySid
    if ($httpsProblem) { Stop-Https $httpsProblem }
    elseif ((Test-InstanceRunning $dataDir) -and -not ($taskOurs -and (Test-Stoppable))) { Stop-Https 'The dashboard runs, started by hand. -Https needs its port free: press Ctrl+C in its window, then run this again.' }
    elseif ((Test-PortInUse) -and -not (Test-InstanceRunning $dataDir $activePort)) { Stop-Https "Another program uses port $activePort, so HTTPS cannot be set up there. Stop it, or choose another port, for example -Port $(Get-FreePort ($activePort + 1))." }
}
# A new port must be free. The saved one may be in use by this dashboard itself.
if (($StartAtLogon -or $portChanged) -and (Test-PortInUse) -and ($portChanged -or -not (Test-Answering))) {
    $text = "Another program uses port $activePort. Choose another one, for example -Port $(Get-FreePort ($activePort + 1))."
    if ($portChanged -or -not $interactive) { throw $text }
    Add-NotDone 'the start of the dashboard' $text
    $StartAtLogon = $false
}
$local = if ($portChanged -or $Https) { Read-Settings $localPath } else { $null }
if ($PlanReading) { $problem = Get-PlanProblem; if ($problem) { throw $problem } }
if ($StatusLine) { $problem = Get-StatusLineProblem; if ($problem) { throw $problem } }
$settings = if ($StatusLine) { Read-Settings } else { $null }

# Before anything that runs the scripts.
if ($ProtectFolder) {
    if ($open) {
        try { Protect-Folder $root; Write-Host "Only you, SYSTEM and Administrators can use the files in $root now. To undo it: icacls `"$root`" /reset" }
        catch { if (-not $asked) { throw }; Add-NotDone 'the protection of the folder' $_.Exception.Message }   # the other answers still count
    }
    else { Write-Host 'No other account can change the scripts already.' }
}
elseif ($open) { Write-Warning "$othersText Setup.ps1 -ProtectFolder removes their access." }
$parentText = Get-ParentText
if ($parentText) { Write-Warning $parentText }
if ($httpsTodo -eq 'make') {
    $risk = Get-FolderRisk
    if ($risk) { Stop-Https "-Https was not started. The command that runs as administrator is made from tools\lib\Https.ps1 in this folder. $risk $riskNote" }
}

function Set-FirewallRule {
    if ((Get-FirewallState) -eq 'ok') { Write-Host "A firewall rule closes port $activePort to other computers already."; return }
    $make = Get-FirewallCommand $activePort
    if (Test-Admin) { try { & ([scriptblock]::Create($make)) } catch { Write-Warning $_.Exception.Message } }
    elseif (-not [Console]::IsInputRedirected) {
        # Windows asks the user for administrator rights; only this one command gets them.
        try { Start-Process (Join-Path $PSHOME 'pwsh.exe') -Verb RunAs -WindowStyle Hidden -Wait -ArgumentList '-NoProfile', '-Command', $make } catch { Write-Warning "No administrator rights: $($_.Exception.Message)" }
    }
    if ((Get-FirewallState) -eq 'ok') { Write-Host "A firewall rule closes port $activePort to other computers. To remove it (as administrator): Remove-NetFirewallRule -DisplayName '$ruleName (port $activePort)'" }
    else { Add-NotDone 'the firewall rule' "The firewall rule was not made. Run this in a PowerShell window that you opened as administrator: $make" }
}
# After the questions, HTTPS comes first: when it cannot be done, the port can stay the old one.
if ($Firewall -and -not $interactive) { Set-FirewallRule }

$newThumb = ''
$httpsSwitched = $false   # true when a new access token is needed
if ($httpsTodo -eq 'ok') { Write-Host "HTTPS is set up already for port $activePort." }
elseif ($httpsTodo) {
    $command = ''
    if ($httpsTodo -eq 'make') {
        $install = @{ Port = $activePort; Sid = $mySid; OldPort = $(if ($portChanged -and $httpsOn) { $savedPort } else { 0 }); OldThumbprint = $savedThumb; All = [bool]$RemoveHttpsLeftovers }
        $command = Get-HttpsElevatedCommand @install
        $httpsBegan = $true
        if (Test-InstanceRunning $dataDir) {
            & (Join-Path $root 'tools\Register-StartupTask.ps1') -Stop -TaskName $TaskName
            $stopped = $true
            # The stopped processes need a moment to end and to let go of the lock.
            for ($i = 0; $i -lt 50 -and (Test-InstanceRunning $dataDir); $i++) { Start-Sleep -Milliseconds 200 }
            if (Test-InstanceRunning $dataDir) { Stop-Https 'The dashboard could not be stopped, so -Https was not started. Stop it, then run this again.' }
        }
        if (-not $httpsRefused) {
            Invoke-Elevated (Get-HttpsElevatedCommand @install -Compact)
            $found = Get-HttpsBoundThumbprint $activePort
        }
    }
    if ($httpsRefused) { $found = $null }
    elseif ($found -and (Get-HttpsState $activePort $found).State -eq 'ok') {
        $newThumb = $found
        # The parts of this port can be complete although the step did not run. Then those on other ports are still there.
        $ports = if ($httpsTodo -eq 'make') { @(Get-HttpsMovedPort $activePort) + @(if ($RemoveHttpsLeftovers) { Get-HttpsLeftoverPort $activePort $true }) } else { @() }
        if (@($ports).Count) {
            Add-NotDone 'the HTTPS parts on other ports' "HTTPS works on port $activePort, but the dashboard's certificate binding and reservations on port $($ports -join ', ') are still there. Removing them needs administrator rights."
            Write-ElevatedCommand $command
        }
    }
    else {
        Write-ElevatedCommand $command
        $again = "Setup.ps1 -Https$(if ($portChanged) { " -Port $activePort" })"
        if ($httpsOn) {
            # The config stays as it is, with HTTPS on. The parts of the saved port were not removed: a dashboard that was
            # stopped starts again below.
            if ($portChanged) { Stop-Https "HTTPS is not ready for port $activePort, so the port was not changed. Run the command above as administrator, then run $again again." }
            else { Stop-Https "HTTPS was not repaired. It is still on in the config, so the dashboard does not start while a part is missing (Setup.ps1 -Check names it). Run the command above as administrator, then run $again again." }
        }
        else {
            $httpsRefused = $interactive
            if (-not $interactive) { Add-NotDone 'HTTPS' }
            Write-Warning "HTTPS was not set up, and the dashboard stays on plain HTTP. Run the command above as administrator, then run $again again."
        }
    }
}
if ($Firewall -and $interactive) { Set-FirewallRule }

if ($portChanged -or $newThumb) {
    if ($newThumb -and ($newThumb -ne $savedThumb -or -not $httpsOn)) {
        # A new access token with every new certificate, and at the switch from http://: the old token is in the
        # browser's storage for an address that another program could serve, or could have served during the change.
        # Before the config is saved: when this fails, the next run sees an unfinished setup and comes here again.
        $tokenPath = Join-Path $dataDir 'token'
        if (Test-Path -LiteralPath $tokenPath) { Remove-Item -LiteralPath $tokenPath -Force }
        $httpsSwitched = $true
    }
    if ($null -eq $local) { $local = [Text.Json.Nodes.JsonObject]::new() }
    if ($portChanged) { $local['port'] = [Text.Json.Nodes.JsonValue]::Create($activePort) }
    if ($newThumb) {
        $local['https'] = [Text.Json.Nodes.JsonValue]::Create($true)
        $local['httpsThumbprint'] = [Text.Json.Nodes.JsonValue]::Create($newThumb)
    }
    Write-Json $localPath $local
    if ($portChanged) { Write-Host "Saved port $activePort in config.local.json." }
    if ($newThumb -and -not $httpsOn) {
        $httpsOn = $true; $url = Get-Url
        Write-Host "HTTPS is on: the dashboard's address is $url now, and http:// bookmarks to it do not work any more. To undo it: Setup.ps1 -Uninstall"
        Write-Host 'Firefox and browsers built on it (Waterfox and others) read the certificate at start-up: close such a browser completely and start it again, or it shows a certificate warning. docs\privacy-and-security.md, HTTPS.'
    }
    elseif ($httpsSwitched) { Write-Host "Port $activePort has a new HTTPS certificate." }
    if (-not $StartAtLogon -and (Test-InstanceRunning $dataDir) -and ($portChanged -or $httpsSwitched)) {
        Write-Host "The dashboard still runs on the old $(if ($portChanged) { 'port' } else { 'address' }). Press Ctrl+C in its window and start it again."
    }
}

# From here on the steps do not need each other: one that fails does not stop the next one.
if ($StatusLine) {
    try {
        switch (Get-StatusLineState $settings) {
            'ours' { Write-Host 'The status line is set already.' }
            'other' { Write-Warning "$settingsPath has a status line of your own, so it was not changed. Without the plan reading task (-PlanReading), the dashboard then shows estimates only." }
            { $_ -in 'none', 'stale' } {
                if ($null -eq $settings) { $settings = [Text.Json.Nodes.JsonObject]::new() }
                $entry = [Text.Json.Nodes.JsonObject]::new()
                $entry['type'] = [Text.Json.Nodes.JsonValue]::Create('command')
                $entry['command'] = [Text.Json.Nodes.JsonValue]::Create("pwsh -NoProfile -File `"$($statusScript.Replace('\', '/'))`"")
                $settings['statusLine'] = $entry
                Write-Settings $settings
                [void][IO.Directory]::CreateDirectory($dataDir)   # the status line records nothing while it is missing
                $backupText = Get-OldBackupText
                if ($backupText) { Write-Warning $backupText }
                Write-Host 'Added the status line. The first reading comes with the first reply in a terminal session of Claude Code.'
            }
        }
    }
    catch { Add-NotDone 'the status line' $_.Exception.Message }
}

if ($StartAtLogon) {
    $started = $false; $why = ''
    try { & (Join-Path $root 'tools\Register-StartupTask.ps1') -Start -TaskName $TaskName; $started = $? } catch { $why = $_.Exception.Message }
    if (-not $started) {
        Add-NotDone 'the start of the dashboard' $why   # no reason here: HTTPS is not complete, and the script said what to do
        if ($interactive -and -not $why) { $httpsRefused = $true; $httpsLater += ' -StartAtLogon' }
    }
    # The first start compiles the core and reads all transcripts.
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    $up = $false
    while ($started -and -not $up -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 500
        $up = Test-Answering
    }
    if ($started -and -not $up) { Add-NotDone 'the start of the dashboard' "The dashboard does not answer on $url. Run Start-Dashboard.ps1 by hand to see the error." }
    if ($up) { Write-Host "The dashboard runs: $url" }
    # Not after a failed -Https: the dashboard only runs again as it was.
    if ($up -and -not $NoBrowser -and ($interactive -or -not $httpsRefused)) { try { & (Join-Path $root 'tools\Open-Dashboard.ps1') } catch { Add-NotDone 'opening the browser' $_.Exception.Message } }
}
elseif (-not (Test-InstanceRunning $dataDir)) { Write-Host "Start the dashboard by hand with: pwsh -File `"$startScript`"" }
if ($httpsSwitched -and ($NoBrowser -or -not $StartAtLogon)) {
    Write-Host "The new HTTPS certificate comes with a new access token. When the dashboard runs, sign in once with: pwsh -File `"$(Join-Path $root 'tools\Open-Dashboard.ps1')`""
}

if ($PlanReading) {
    try { & (Join-Path $root 'tools\Register-PlanReadingTask.ps1') -TaskName $planTaskName } catch { Add-NotDone 'the plan reading task' $_.Exception.Message }
}
if ($httpsRefused -and $interactive) {
    Write-Warning "HTTPS was not $(if ($httpsOn) { 'repaired or moved to another port' } else { 'set up' }). The messages above say why. Setup went on with your other answers. To do it later, run: $httpsLater"
}
if ($notDone.Count) { Write-Warning "Not done: $($notDone -join ', '). The messages above say why." }
if ($httpsRefused -or $notDone.Count) { exit 1 }
