#Requires -Version 7.2
# Shared by Start-Dashboard.ps1, Setup.ps1 and Open-Dashboard.ps1: the lock that allows one dashboard per data directory.

# With a port: the name of the signal that the dashboard sets once it owns that port.
function Get-InstanceMutexName([string]$DataDir, [int]$Port) {
    $sha = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(([IO.Path]::GetFullPath($DataDir)).ToLowerInvariant()))
    'Local\CodingBuddyDashboard-' + [Convert]::ToHexString($sha).Substring(0, 16) + $(if ($Port) { "-$Port" })
}

# True while a dashboard runs on this data directory, however it was started. With a port: only when it owns that port,
# so no other program can be behind it.
function Test-InstanceRunning([string]$DataDir, [int]$Port) {
    $m = $null
    if (-not [Threading.Mutex]::TryOpenExisting((Get-InstanceMutexName $DataDir $Port), [ref]$m)) { return $false }
    $m.Dispose()
    return $true
}
