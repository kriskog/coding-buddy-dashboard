#Requires -Version 7.2
<#
.SYNOPSIS
    Starts the local Coding Buddy Dashboard.
.DESCRIPTION
    Reads Claude Code transcripts from the local Claude directory, keeps a derived
    store in ./data and serves the dashboard on http://localhost:<port>/, or on https://localhost:<port>/
    after Setup.ps1 -Https.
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
    [ValidateRange(0, 65535)][int]$Port,
    [switch]$NoBrowser,
    [switch]$Rebuild
)
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot

$cfgPath = Join-Path $root 'config.json'
function Read-Config([string]$Path) {
    try { Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable }
    catch { throw "$Path is not valid JSON, so the dashboard does not start. Correct it: $($_.Exception.Message)" }
}
$cfg = if (Test-Path -LiteralPath $cfgPath) { Read-Config $cfgPath } else { @{} }
# Personal overrides (budgets, reset anchor) live in config.local.json, which git ignores.
$localPath = Join-Path $root 'config.local.json'
if (Test-Path -LiteralPath $localPath) {
    $local = Read-Config $localPath
    foreach ($k in $local.Keys) { if ($k -notlike '_*') { $cfg[$k] = $local[$k] } }
}
. (Join-Path $root 'tools\lib\Config.ps1')
$savedPort = "$($cfg.port)"
if ($Port) { $cfg.port = $Port }
$cfg.port = Get-ConfigPort $cfg $root
if (-not $savedPort) { $savedPort = '8787' }
# ConvertFrom-Json turns ISO date strings into DateTime; keep the anchor as an exact UTC ISO string.
# A value with no Z or offset is UTC, as the name of the key says.
if ($cfg.weeklyResetAnchorUtc -is [datetime]) {
    if ($cfg.weeklyResetAnchorUtc.Kind -eq 'Unspecified') { $cfg.weeklyResetAnchorUtc = [datetime]::SpecifyKind($cfg.weeklyResetAnchorUtc, 'Utc') }
    $cfg.weeklyResetAnchorUtc = $cfg.weeklyResetAnchorUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
}
$cfg.claudeDir = if ($cfg.claudeDir) { Resolve-ClaudeDir $cfg.claudeDir $root } elseif ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
if (-not $cfg.dataDir) { $cfg.dataDir = Join-Path $root 'data' }
# A relative dataDir is relative to the dashboard folder (the status line script does the same).
$cfg.dataDir = [IO.Path]::GetFullPath($cfg.dataDir, $root)
$cfg.wwwDir = Join-Path $root 'www'
$cfg.pricingPath = Join-Path $root 'pricing.json'
# The scheduled plan reading run works here (tools\Update-PlanReading.ps1); the dashboard hides everything from this folder.
$cfg.planReadingDir = Join-Path $root '.plan-reading'
# Sessions to leave out of the plan gauges (docs\plan-gauges.md, Excluded sessions). Optional, and only read.
if ($cfg.excludedSessionsPath) {
    $cfg.excludedSessionsPath = [IO.Path]::GetFullPath(($cfg.excludedSessionsPath -replace '^~(?=[\\/])', $HOME.Replace('$', '$$')), $root)
}

# With HTTPS (Setup.ps1 -Https), the port must have the certificate that setup saved, and only this account may listen
# there. Otherwise no start: the browser could not tell the dashboard from another program on the port.
. (Join-Path $root 'tools\lib\Https.ps1')
$cfg.https = Get-HttpsSetting $cfg   # true or false; any other value is refused, here and in the C# core
if ($cfg.https) {
    $httpsPort = $cfg.port
    # The certificate belongs to the saved port: for another one, setup must move it.
    $repair = "pwsh -File `"$(Join-Path $root 'Setup.ps1')`" -Https$(if ("$httpsPort" -ne $savedPort) { " -Port $httpsPort" })"
    $https = Get-HttpsState $httpsPort ([string]$cfg.httpsThumbprint)
    $httpsText = Get-HttpsStateText $https.State $httpsPort $https.NotAfter $https.Detail
    if ($https.State -eq 'expired') { Write-Warning "The HTTPS certificate is too old: $httpsText. The browser refuses it. To make a new one, run: $repair" }
    elseif ($https.State -eq 'other-reservation') { throw "HTTPS is on in config.local.json, but $httpsText. The dashboard does not start. Choose another port (Setup.ps1 -Port <number>), or delete that reservation as administrator if you know what made it." }
    elseif ($https.State -notin 'ok', 'expiring') { throw "HTTPS is on in config.local.json, but $httpsText. The dashboard does not start. To repair it, run: $repair" }
}

New-Item -ItemType Directory -Force -Path $cfg.dataDir | Out-Null

# One dashboard per data directory: two writers would corrupt the store.
. (Join-Path $root 'tools\lib\Instance.ps1')
$mutex = [Threading.Mutex]::new($false, (Get-InstanceMutexName $cfg.dataDir))
if (-not $mutex.WaitOne(0)) {
    throw "Another dashboard already uses $($cfg.dataDir). Stop it first: press Ctrl+C in its window, or run tools\Register-StartupTask.ps1 -Stop when the logon task started it. Or set another dataDir in config.local.json."
}

# The store and the access token are private: only this user, SYSTEM and Administrators, whatever rules or owner the
# folder had. A token that another account put there, or could read, is not kept. No start when this fails: the token would be readable.
. (Join-Path $root 'tools\lib\Folder-Access.ps1')
$tokenPath = Join-Path $cfg.dataDir 'token'
if ((Test-Path -LiteralPath $tokenPath) -and (Get-Acl -LiteralPath $tokenPath).GetOwner([Security.Principal.SecurityIdentifier]).Value -notin @(Get-TrustedSid)) {
    Remove-Item -LiteralPath $tokenPath -Force
}
if (-not (Test-PrivateFolder $cfg.dataDir)) {
    try { Protect-Folder $cfg.dataDir -1 -All }
    catch { throw "The data folder $($cfg.dataDir) cannot be made private, so the dashboard does not start. $($_.Exception.Message)" }
    # Others could read the token while the folder was open: a new one is made. Sign in again with tools\Open-Dashboard.ps1.
    if (Test-Path -LiteralPath $tokenPath) { Remove-Item -LiteralPath $tokenPath -Force }
}

if ($Rebuild) {
    # state.json first: it says which lines are in the other files already. If a delete fails half way, it must not stay.
    foreach ($f in 'state.json', 'steps.tsv', 'events.tsv', 'sessions.json', 'sessions.json.tmp', 'state.json.tmp', 'steps.tsv.old', 'steps.tsv.new') {
        $p = Join-Path $cfg.dataDir $f
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p }
    }
}

. (Join-Path $root 'src\Load-Core.ps1')

$config = [CcDash.Config]::FromJson(($cfg | ConvertTo-Json -Depth 5))
$pricing = [CcDash.Pricing]::Load($config.PricingPath)
$store = [CcDash.Store]::new($config, $pricing)
$store.Load()

Write-Host "Reading transcripts from $($config.ClaudeDir)\projects ..."
if (-not (Test-Path -LiteralPath (Join-Path $config.ClaudeDir 'projects'))) {
    Write-Warning "That folder does not exist, so there is nothing to show yet. Start a Claude Code session, or correct `"claudeDir`" in config.local.json if Claude Code uses another folder."
}
$sw = [Diagnostics.Stopwatch]::StartNew()
$added = $store.Scan()
Write-Host ("Store ready: {0:N0} steps, {1:N0} events, {2:N0} sessions ({3:N0} new records in {4:N1} s)" -f `
    $store.Steps.Count, $store.Events.Count, $store.Sessions.Count, $added, $sw.Elapsed.TotalSeconds)

$analytics = [CcDash.Analytics]::new($store)
$server = [CcDash.Server]::new($store, $analytics)
try { $server.Start() }   # bind the port before the browser asks for it
catch {
    if (-not $cfg.https) { throw "The dashboard cannot listen on $($server.BaseUrl) ($($_.Exception.InnerException.Message ?? $_.Exception.Message)) When another program uses the port, choose another one: pwsh -File .\Setup.ps1 -Port <number>" }
    throw "Windows did not let the dashboard listen on $($server.BaseUrl) ($($_.Exception.Message)). To repair it, run: $repair"
}
$portPath = Join-Path $cfg.dataDir 'port'
[IO.File]::WriteAllText($portPath, "$($config.Port)")   # Open-Dashboard.ps1 reads it: -Port is not in the config
$listening = [Threading.Mutex]::new($false, (Get-InstanceMutexName $cfg.dataDir $config.Port))   # tells the open and setup scripts that the port is ours
if (-not $NoBrowser -and $cfg.openBrowser -ne $false) {
    . (Join-Path $root 'tools\lib\Browser.ps1')
    try { Open-Url -Url $server.Url -Browser ([string]$cfg.browser) }
    catch { Write-Warning "$($_.Exception.Message) Opening the default browser."; Start-Process $server.Url }
}
try { $server.Run() }
finally { Remove-Item -LiteralPath $portPath -Force -ErrorAction SilentlyContinue; $listening.Dispose(); $mutex.ReleaseMutex(); $mutex.Dispose() }
