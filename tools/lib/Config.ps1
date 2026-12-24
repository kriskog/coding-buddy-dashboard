#Requires -Version 7.2
# Shared by Start-Dashboard.ps1, Setup.ps1, Open-Dashboard.ps1 and Register-StartupTask.ps1: how they read a value of
# config.json and config.local.json, so all of them read it the same way. Root is the dashboard folder.

# The port: a whole number from 1 to 65535, with or without quotes, as the C# core takes it. 8787 when it is not set.
function Get-ConfigPort($Config, [string]$Root) {
    $value = $Config['port']
    if ("$value" -eq '') { return 8787 }
    $n = 0
    if ("$value" -match '\A[0-9]{1,5}\z' -and [int]::TryParse("$value", [ref]$n) -and $n -ge 1 -and $n -le 65535) { return $n }
    $path = Join-Path $Root 'config.local.json'
    $local = try { Get-Content -Raw -LiteralPath $path -ErrorAction Stop | ConvertFrom-Json -AsHashtable } catch { $null }
    if (-not $local -or -not $local.ContainsKey('port')) { $path = Join-Path $Root 'config.json' }
    throw "`"port`" in $path must be a whole number from 1 to 65535, not '$value'. Correct it there, or run Setup.ps1 -Port <number>."
}

# "claudeDir" as a full path. A ~ at the start is the home folder, and a relative path is relative to the dashboard folder.
function Resolve-ClaudeDir([string]$Path, [string]$Root) {
    if ($Path -match '\A~(?=[\\/]|\z)') { $Path = $HOME + $Path.Substring(1) }
    [IO.Path]::GetFullPath($Path, $Root)
}
