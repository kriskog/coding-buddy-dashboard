#Requires -Version 7.2
# Shared by Start-Dashboard.ps1, Setup.ps1, Open-Dashboard.ps1 and the register scripts: the lock that allows one
# dashboard per data directory, and the scheduled tasks.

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

# The port on which a dashboard runs on this data directory, also when it is not the one in the config (Start-Dashboard.ps1
# -Port), or nothing. The dashboard writes the port in its private data folder. The file alone proves nothing: a dashboard
# that was killed leaves it there. So the signal of that port must be there too.
function Get-RunningPort([string]$DataDir) {
    $path = Join-Path $DataDir 'port'
    $text = try { [IO.File]::ReadAllText($path).Trim() } catch { '' }
    if ($text -match '\A[0-9]{1,5}\z' -and [int]$text -and (Test-InstanceRunning $DataDir ([int]$text))) { [int]$text }
}

# All users of a computer share one list of task names, so the default name has the user's name in it. A task that
# an older version made for this script keeps its name. Kind: '' or ' - plan reading'.
function Get-DashboardTaskName([string]$Script, [string]$Kind = '') {
    $old = "Coding Buddy Dashboard$Kind"
    $task = Get-ScheduledTask -TaskName $old -ErrorAction SilentlyContinue
    # Also when it runs this script from another folder, or from one that is gone: setup then says so, and adds no second task.
    $leaf = [regex]::Escape((Split-Path -Leaf $Script))
    if ($task -and (Test-TaskMine $task) -and (@($task.Actions | ForEach-Object Arguments) -join ' ') -match "[\\/]$leaf`"") { return $old }
    "Coding Buddy Dashboard ($([Environment]::UserName))$Kind"
}

# True when the task runs as the current user.
function Test-TaskMine($Task) {
    $who = "$($Task.Principal.UserId)"
    if ($who -notmatch '^S-1-') { try { $who = [Security.Principal.NTAccount]::new($who).Translate([Security.Principal.SecurityIdentifier]).Value } catch { return $false } }
    $who -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

# 'none', 'ours' (runs this folder's script), 'other' (same name, another folder) or 'stale' (that folder's script is gone:
# the dashboard was moved or deleted).
function Get-TaskState([string]$Name, [string]$Script) {
    $task = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if (-not $task) { return 'none' }
    $text = @($task.Actions | ForEach-Object { $_.Arguments }) -join ' '
    if ($text.Contains("`"$Script`"", [StringComparison]::OrdinalIgnoreCase)) { return 'ours' }
    Get-OtherState $text ([IO.Path]::GetRelativePath((Split-Path -Parent (Split-Path -Parent $PSScriptRoot)), $Script))
}
# 'stale' only for a full, plain path to this script in a dashboard folder that is gone. A command of the user's own
# (a path with a variable, or another place) is 'other', and is never replaced or removed.
function Get-OtherState([string]$Text, [string]$Tail) {
    $m = [regex]::Match($Text, '-File\s+"([^"]+)"')
    $p = $m.Groups[1].Value.Replace('/', '\')
    if ($m.Success -and $p -notmatch '[$%~`]' -and [IO.Path]::IsPathFullyQualified($p) -and
        $p.EndsWith('\' + $Tail, [StringComparison]::OrdinalIgnoreCase) -and -not (Test-Path -LiteralPath $p)) { 'stale' } else { 'other' }
}
# Why the register scripts leave a task alone whose state is 'other'.
function Get-OtherTaskText([string]$Name) {
    $runs = @((Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue).Actions | ForEach-Object { $_.Arguments }) -join ' '
    $m = [regex]::Match($runs, '-File\s+"([^"]+)"')
    "The task '$Name' belongs to a dashboard in another folder: $(if ($m.Success) { $m.Groups[1].Value } else { $runs }). Nothing was changed. Use the scripts in that folder, or give another name with -TaskName."
}

# What is not as the register scripts make it, in a task that runs this script. Nothing when all is as it should be.
function Get-TaskProblem($Task, [string]$Script) {
    $a = @($Task.Actions)
    if ($a.Count -ne 1) { return 'it has more than one action' }
    if ($a[0].Execute -ne (Join-Path $env:SystemRoot 'System32\conhost.exe')) { return "it starts $($a[0].Execute)" }
    $m = [regex]::Match("$($a[0].Arguments)", '^--headless "([^"]+)" -NoProfile -WindowStyle Hidden -File "([^"]+)"( -NoBrowser)?$')
    if (-not $m.Success -or $m.Groups[2].Value -ne $Script) { return 'its command line was changed' }
    $pwsh = $m.Groups[1].Value
    if ((Split-Path -Leaf $pwsh) -ne 'pwsh.exe' -or -not (Test-Path -LiteralPath $pwsh)) { return "its PowerShell is gone ($pwsh)" }
    if (-not (Test-TaskMine $Task)) { return "it runs as $($Task.Principal.UserId)" }
    if ("$($Task.Principal.RunLevel)" -ne 'Limited') { return 'it runs with the highest privileges' }
}
