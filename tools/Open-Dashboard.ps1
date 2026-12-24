<#
.SYNOPSIS
    Opens the running dashboard in a browser, signed in with the access token.
.DESCRIPTION
    From Explorer, double-click Sign-In.cmd in this folder: it runs this script and keeps the window open on an error.
    Use it when the dashboard runs from the logon task (no browser opens then), after a token rotation,
    or for another browser. The token goes into the URL fragment, which never reaches a server; the page keeps it
    in local storage and removes it from the address bar. The script does not print the token.
    It opens the port on which the dashboard runs, also when that is not the one in the config (Start-Dashboard.ps1 -Port).
.PARAMETER Browser
    edge, chrome, firefox, waterfox, 'default', or the full path to a browser's .exe.
    Default: "browser" from config.local.json / config.json, else the system default browser.
.PARAMETER ResolveOnly
    Prints which browser would open (path or 'default') and opens nothing.
.EXAMPLE
    pwsh -File .\tools\Open-Dashboard.ps1
.EXAMPLE
    pwsh -File .\tools\Open-Dashboard.ps1 -Browser waterfox
#>
[CmdletBinding()]
param([string]$Browser, [switch]$ResolveOnly)
# "Run with PowerShell" in Explorer starts Windows PowerShell 5. So there is no #Requires line here: the script goes on in
# PowerShell 7, and keeps the window open when that fails, or else the message is gone at once.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pwsh) {
        $pass = @(); if ($PSBoundParameters.ContainsKey('Browser')) { $pass += '-Browser', $Browser }; if ($ResolveOnly) { $pass += '-ResolveOnly' }
        & $pwsh.Source -NoProfile -File $PSCommandPath @pass
        $code = $LASTEXITCODE
    }
    else {
        Write-Host 'This needs PowerShell 7, and the pwsh command was not found. Install it with: winget install Microsoft.PowerShell'
        $code = 1
    }
    if ($code -ne 0) { try { [void](Read-Host 'Press Enter to close') } catch { Write-Verbose 'no console to wait on' } }
    exit $code
}
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\Browser.ps1')
. (Join-Path $PSScriptRoot 'lib\Instance.ps1')
. (Join-Path $PSScriptRoot 'lib\Config.ps1')

$cfg = @{}
foreach ($name in 'config.json', 'config.local.json') {
    $p = Join-Path $root $name
    if (Test-Path -LiteralPath $p) {
        try { $c = Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable } catch { throw "$p is not valid JSON: $($_.Exception.Message)" }
        foreach ($k in $c.Keys) { if ($k -notlike '_*') { $cfg[$k] = $c[$k] } }
    }
}
if (-not $PSBoundParameters.ContainsKey('Browser')) { $Browser = [string]$cfg.browser }

$exe = Resolve-Browser $Browser
if ($ResolveOnly) { if ($exe) { $exe } else { 'default' }; return }

$dataDir = if ($cfg.dataDir) { [IO.Path]::GetFullPath($cfg.dataDir, $root) } else { Join-Path $root 'data' }
$tokenPath = Join-Path $dataDir 'token'
if (-not (Test-Path -LiteralPath $tokenPath)) { throw "No access token in $dataDir. Start the dashboard first (Start-Dashboard.ps1)." }
$port = Get-RunningPort $dataDir
if (-not $port) { $port = Get-ConfigPort $cfg $root }
# The link holds the token, so never open it when another program can answer on the port.
if (-not (Test-InstanceRunning $dataDir $port)) { throw "The dashboard does not run on port $port. Start it first (Start-Dashboard.ps1 or the logon task). If it started just now, wait a moment and try again." }

$token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
$scheme = if ($cfg.https -is [bool] -and $cfg.https) { 'https' } else { 'http' }   # as Start-Dashboard.ps1 serves it: only a JSON true
Open-Url -Url "${scheme}://localhost:$port/#t=$token" -Browser $Browser
Write-Host "Opened the dashboard in $(if ($exe) { Split-Path -Leaf $exe } else { 'the default browser' })."
