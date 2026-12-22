#Requires -Version 7.2
<#
.SYNOPSIS
    Starts the local Coding Buddy Dashboard.
.DESCRIPTION
    Reads Claude Code transcripts from the local Claude directory, keeps a derived
    store in ./data and serves the dashboard on http://localhost:<port>/.
    Nothing is sent off the machine: no telemetry, no CDN, no external fonts.
.PARAMETER Port
    Overrides the port from config.json.
.PARAMETER NoBrowser
    Does not open the browser.
.PARAMETER Rebuild
    Deletes the derived store in ./data and ingests all transcripts again.
#>
[CmdletBinding()]
param(
    [int]$Port,
    [switch]$NoBrowser,
    [switch]$Rebuild
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$cfgPath = Join-Path $root 'config.json'
$cfg = if (Test-Path $cfgPath) { Get-Content -Raw $cfgPath | ConvertFrom-Json -AsHashtable } else { @{} }
# Personal overrides (budgets, reset anchor) live in config.local.json, which git ignores.
$localPath = Join-Path $root 'config.local.json'
if (Test-Path $localPath) {
    $local = Get-Content -Raw $localPath | ConvertFrom-Json -AsHashtable
    foreach ($k in $local.Keys) { if ($k -notlike '_*') { $cfg[$k] = $local[$k] } }
}
if ($Port) { $cfg.port = $Port }
# ConvertFrom-Json turns ISO date strings into DateTime; keep the anchor as an exact UTC ISO string.
if ($cfg.weeklyResetAnchorUtc -is [datetime]) {
    $cfg.weeklyResetAnchorUtc = $cfg.weeklyResetAnchorUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
}
if (-not $cfg.claudeDir) { $cfg.claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' } }
if (-not $cfg.dataDir) { $cfg.dataDir = Join-Path $root 'data' }
# A relative dataDir is relative to the dashboard folder (the status line script does the same).
$cfg.dataDir = [IO.Path]::GetFullPath($cfg.dataDir, $root)
$cfg.wwwDir = Join-Path $root 'www'
$cfg.pricingPath = Join-Path $root 'pricing.json'
# The scheduled plan reading session runs here (tools\Update-PlanReading.ps1); the dashboard hides its sessions.
$cfg.planReadingDir = Join-Path $root '.plan-reading'
# Sessions to leave out of the plan gauges (README, Excluded sessions). Optional, and only read.
if ($cfg.excludedSessionsPath) {
    $cfg.excludedSessionsPath = [IO.Path]::GetFullPath(($cfg.excludedSessionsPath -replace '^~(?=[\\/])', $HOME.Replace('$', '$$')), $root)
}

New-Item -ItemType Directory -Force -Path $cfg.dataDir | Out-Null

# One dashboard per data directory: two writers would corrupt the store.
. (Join-Path $root 'tools\Instance.ps1')
$mutex = [Threading.Mutex]::new($false, (Get-InstanceMutexName $cfg.dataDir))
if (-not $mutex.WaitOne(0)) {
    throw "Another dashboard already uses $($cfg.dataDir). Stop it first, or set another dataDir in config.local.json."
}

# The store and the access token are private: only this user, SYSTEM and Administrators.
try {
    $acl = Get-Acl -Path $cfg.dataDir
    if (-not $acl.AreAccessRulesProtected) {
        $acl.SetAccessRuleProtection($true, $false)
        $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
        foreach ($id in @([Security.Principal.WindowsIdentity]::GetCurrent().User,
                [Security.Principal.SecurityIdentifier]'S-1-5-18', [Security.Principal.SecurityIdentifier]'S-1-5-32-544')) {
            $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($id, 'FullControl', $inherit, 'None', 'Allow'))
        }
        Set-Acl -Path $cfg.dataDir -AclObject $acl
    }
}
catch { Write-Warning "Could not restrict access to $($cfg.dataDir): $($_.Exception.Message)" }

if ($Rebuild) {
    foreach ($f in 'steps.tsv', 'events.tsv', 'sessions.json', 'state.json', 'sessions.json.tmp', 'state.json.tmp', 'steps.tsv.old', 'steps.tsv.new') {
        $p = Join-Path $cfg.dataDir $f
        if (Test-Path $p) { Remove-Item -LiteralPath $p }
    }
}

. (Join-Path $root 'src\Load-Core.ps1')

$config = [CcDash.Config]::FromJson(($cfg | ConvertTo-Json -Depth 5))
$pricing = [CcDash.Pricing]::Load($config.PricingPath)
$store = [CcDash.Store]::new($config, $pricing)
$store.Load()

Write-Host "Reading transcripts from $($config.ClaudeDir)\projects ..."
$sw = [Diagnostics.Stopwatch]::StartNew()
$added = $store.Scan()
Write-Host ("Store ready: {0:N0} steps, {1:N0} events, {2:N0} sessions ({3:N0} new records in {4:N1} s)" -f `
    $store.Steps.Count, $store.Events.Count, $store.Sessions.Count, $added, $sw.Elapsed.TotalSeconds)

$analytics = [CcDash.Analytics]::new($store)
$server = [CcDash.Server]::new($store, $analytics)
$server.Start()   # bind the port before the browser asks for it
$listening = [Threading.Mutex]::new($false, (Get-InstanceMutexName $cfg.dataDir $config.Port))   # tells the open and setup scripts that the port is ours
if (-not $NoBrowser -and $cfg.openBrowser -ne $false) {
    . (Join-Path $root 'tools\Browser.ps1')
    try { Open-Url -Url $server.Url -Browser ([string]$cfg.browser) }
    catch { Write-Warning "$($_.Exception.Message) Opening the default browser."; Start-Process $server.Url }
}
try { $server.Run() }
finally { $listening.Dispose(); $mutex.ReleaseMutex(); $mutex.Dispose() }
