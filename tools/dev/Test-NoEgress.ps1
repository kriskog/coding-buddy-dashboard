#Requires -Version 7.2
<#
.SYNOPSIS
    Checks that the dashboard does not talk to anything off this machine.
.DESCRIPTION
    1. Static check: lists every URL in the scripts, src/ and www/ that is not localhost or an XML namespace.
    2. Runtime check: lists TCP connections and UDP endpoints owned by the running dashboard
       process and all its descendants (re-read on every pass, so short-lived git runs are seen
       if they are open during a pass) whose remote address is not loopback.
    Exit code 0 = clean, 1 = something to look at, 2 = static checks clean but the dashboard is not running.
.PARAMETER Watch
    Repeats the runtime check every second for the given number of seconds.
#>
[CmdletBinding()]
param([int]$Watch = 0)
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$problems = 0

Write-Host '== Static check: URLs in source' -ForegroundColor Cyan
$allowed = '^((https?|wss?)://(localhost|127\.0\.0\.1|\[::1\])([:/]|$)|http://www\.w3\.org/)'
$files = @(Get-ChildItem -Path (Join-Path $root 'src'), (Join-Path $root 'www'), (Join-Path $root 'tools') -Recurse -File -Include *.cs, *.js, *.html, *.css, *.svg, *.ps1) +
    @(Get-ChildItem -Path $root -File -Filter *.ps1)
$hits = $files | Select-String -Pattern '(?:https?|wss?)://[^\s"''<>)`]+' -AllMatches |
    ForEach-Object { foreach ($m in $_.Matches) { [pscustomobject]@{ File = $_.Path.Substring($root.Length + 1); Line = $_.LineNumber; Url = $m.Value } } } |
    Where-Object { $_.Url -notmatch $allowed -and $_.File -ne 'tools\dev\Test-NoEgress.ps1' }
if ($hits) { $hits | Format-Table -AutoSize; $problems++ } else { Write-Host 'No external URLs found.' -ForegroundColor Green }

Write-Host "`n== Static check: network APIs in the server code" -ForegroundColor Cyan
$api = Get-ChildItem -Path (Join-Path $root 'src') -File -Filter *.cs |
    Select-String -Pattern '\b(HttpClient|WebClient|WebRequest|TcpClient|UdpClient|Socket|Dns\.|SmtpClient|ClientWebSocket)\b' |
    ForEach-Object { [pscustomobject]@{ File = $_.Path.Substring($root.Length + 1); Line = $_.LineNumber; Text = $_.Line.Trim() } }
if ($api) { $api | Format-Table -AutoSize -Wrap; $problems++ } else { Write-Host 'No outbound network APIs found in src\*.cs.' -ForegroundColor Green }

Write-Host "`n== Runtime check: connections of the dashboard process tree" -ForegroundColor Cyan
$proc = Get-CimInstance Win32_Process -Filter "Name = 'pwsh.exe'" | Where-Object CommandLine -match 'Start-Dashboard\.ps1'
if (-not $proc) {
    Write-Host 'Dashboard is not running. Start it, then run this again for the runtime check.' -ForegroundColor Yellow
    exit $(if ($problems) { 1 } else { 2 })
}
else {
    $loop = '127.0.0.1', '::1', '0.0.0.0', '::', '*'
    $seen = [System.Collections.Generic.List[object]]::new()
    $deadline = (Get-Date).AddSeconds($Watch)
    do {
        # Rebuild the process tree on every pass.
        $all = Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId, Name
        $ids = [System.Collections.Generic.HashSet[int]]::new()
        foreach ($p in $proc) { [void]$ids.Add([int]$p.ProcessId) }
        do { $added = 0; foreach ($p in $all) { if ($ids.Contains([int]$p.ParentProcessId) -and $ids.Add([int]$p.ProcessId)) { $added++ } } } while ($added)

        Get-NetTCPConnection -ErrorAction SilentlyContinue |
            Where-Object { $ids.Contains([int]$_.OwningProcess) -and $_.RemoteAddress -notin $loop -and $_.State -ne 'Listen' } |
            ForEach-Object { $seen.Add([pscustomobject]@{ Proto = 'TCP'; Remote = "$($_.RemoteAddress):$($_.RemotePort)"; State = $_.State; PID = $_.OwningProcess }) }
        Get-NetUDPEndpoint -ErrorAction SilentlyContinue |
            Where-Object { $ids.Contains([int]$_.OwningProcess) -and $_.LocalAddress -notin $loop } |
            ForEach-Object { $seen.Add([pscustomobject]@{ Proto = 'UDP'; Remote = "(local $($_.LocalAddress):$($_.LocalPort))"; State = ''; PID = $_.OwningProcess }) }
        if ($Watch -gt 0) { Start-Sleep -Seconds 1 }
    } while ((Get-Date) -lt $deadline)

    if ($seen.Count) { $seen | Sort-Object Proto, Remote -Unique | Format-Table -AutoSize; $problems++ }
    else { Write-Host "No external connections from the dashboard process tree (root PID $($proc.ProcessId -join ', '))." -ForegroundColor Green }
    Write-Host 'Note: HTTP (or HTTPS) is served by http.sys (PID 4) for the Host name localhost only; requests from other hosts get 400/403.' -ForegroundColor DarkGray
}
exit [int]($problems -gt 0)
