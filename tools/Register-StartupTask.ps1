#Requires -Version 7.2
<#
.SYNOPSIS
    Registers (or removes) a scheduled task that starts the dashboard hidden at logon.
.DESCRIPTION
    The task runs as the current user with limited rights, so no admin rights are needed.
    It starts Start-Dashboard.ps1 -NoBrowser 30 seconds after logon and has no time limit.
    If the task exists already, it is replaced. A task with the same name that runs the dashboard of another folder is
    left alone: the script then changes nothing and ends with an error (-Stop stops only the dashboard of this folder).
    With HTTPS on in the config, -Start and -Restart first check its parts. When the dashboard would not start, they
    change nothing, print the reason and the command that repairs it, and end with exit code 1.
.PARAMETER Unregister
    Stops the dashboard and removes the task.
.PARAMETER Start
    Starts the task at once after it is registered. A dashboard that runs already is stopped first.
.PARAMETER Stop
    Stops the running dashboard. Changes nothing else.
.PARAMETER Restart
    Stops the running dashboard and starts the task again (for example after git pull or a config change).
    Without the task, it stops nothing and ends with an error.
.PARAMETER TaskName
    Name of the task. Default: 'Coding Buddy Dashboard (<your user name>)', or the name without the user
    name when an older version made the task under it.
.PARAMETER DashboardScript
    The Start-Dashboard.ps1 whose processes -Stop and -Restart stop. Default: the one in this folder. For tests.
.EXAMPLE
    pwsh -File .\tools\Register-StartupTask.ps1 -Start
.EXAMPLE
    pwsh -File .\tools\Register-StartupTask.ps1 -Restart
.EXAMPLE
    pwsh -File .\tools\Register-StartupTask.ps1 -Unregister
#>
[CmdletBinding()]
param(
    [switch]$Unregister,
    [switch]$Start,
    [switch]$Stop,
    [switch]$Restart,
    [string]$TaskName,
    [string]$DashboardScript
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script = if ($DashboardScript) { [IO.Path]::GetFullPath($DashboardScript) } else { Join-Path $root 'Start-Dashboard.ps1' }
. (Join-Path $PSScriptRoot 'lib\Instance.ps1')
. (Join-Path $PSScriptRoot 'lib\Https.ps1')
. (Join-Path $PSScriptRoot 'lib\Config.ps1')
if (-not $TaskName) { $TaskName = Get-DashboardTaskName $script }
$taskState = Get-TaskState $TaskName $script

# Stop-ScheduledTask is not enough: the task runs conhost --headless, and the pwsh it starts survives the stop.
# A new start then exits at once, because the old one still holds the instance lock. So stop that pwsh itself:
# a pwsh, powershell or conhost process that runs this folder's Start-Dashboard.ps1 with -File. A command that only
# mentions the path (a search, an editor) does not match. Returns how many were stopped.
function Stop-Dashboard {
    if ($taskState -ne 'other') { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }
    $runs = '-File\s+"?' + [regex]::Escape($script) + '"?(\s|$)'
    $procs = @(Get-CimInstance Win32_Process -Property ProcessId, Name, CommandLine |
            Where-Object {
                $_.ProcessId -ne $PID -and $_.CommandLine -and $_.Name -in 'pwsh.exe', 'powershell.exe', 'conhost.exe' -and
                [regex]::IsMatch($_.CommandLine, $runs, 'IgnoreCase')
            })
    foreach ($p in $procs) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
        # The instance lock is free only when the process is gone.
        Wait-Process -Id $p.ProcessId -Timeout 10 -ErrorAction SilentlyContinue   # already gone: nothing to wait for
    }
    return $procs.Count
}

# The task runs in a hidden console, so nobody would see why the dashboard does not start.
if (($Start -or $Restart) -and -not ($Stop -or $Unregister)) {
    $cfg = @{}
    foreach ($name in 'config.json', 'config.local.json') {
        $p = Join-Path (Split-Path -Parent $script) $name
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try { $c = Get-Content -Raw -LiteralPath $p | ConvertFrom-Json -AsHashtable } catch { throw "$p is not valid JSON, so the dashboard cannot start: $($_.Exception.Message)" }
        foreach ($k in $c.Keys) { $cfg[$k] = $c[$k] }
    }
    $cfg['port'] = Get-ConfigPort $cfg (Split-Path -Parent $script)
    $problem = @(Get-HttpsStartProblem $cfg)
    if ($problem.Count) {
        $problem | ForEach-Object { Write-Host $_ }
        Write-Host 'Nothing was started or stopped.'
        exit 1
    }
}

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
# Everything that can refuse comes first, so a refusal stops and changes nothing.
if ($taskState -eq 'other' -and ($Restart -or -not $Stop)) { throw (Get-OtherTaskText $TaskName) }
if ($Restart -and -not $existing) { throw "No task named '$TaskName'. Nothing was stopped. Register the task first: pwsh -File .\tools\Register-StartupTask.ps1 -Start" }
if ($Restart -and $taskState -eq 'stale') { throw "The task '$TaskName' runs a dashboard in a folder that is gone. Nothing was stopped. Register the task again: pwsh -File .\tools\Register-StartupTask.ps1 -Start" }
if ($Stop -or $Restart) {
    $n = Stop-Dashboard
    Write-Host ($(if ($n) { "Stopped the dashboard ($n process(es))." } else { 'The dashboard was not running, or it was started by hand: then press Ctrl+C in its window.' }))
    if ($Restart) {
        Start-ScheduledTask -TaskName $TaskName
        Write-Host 'Started the task.'
    }
    return
}
if ($Unregister) {
    [void](Stop-Dashboard)
    if (-not $existing) { Write-Host "No task named '$TaskName'."; return }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Stopped the dashboard and removed the task '$TaskName'."
    return
}

if (-not (Test-Path -LiteralPath $script)) { throw "Start-Dashboard.ps1 not found in $root." }
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name

if ($Start) { [void](Stop-Dashboard) }   # else the new start would exit on the instance lock
if ($existing) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# conhost --headless gives pwsh a console with no window, so nothing flashes or takes focus.
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$action = New-ScheduledTaskAction -Execute $conhost -WorkingDirectory $root `
    -Argument "--headless `"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`" -NoBrowser"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $me
$trigger.Delay = 'PT30S'
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit 0 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited
try {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -ErrorAction Stop `
        -Description 'Starts the local Coding Buddy Dashboard at logon.' | Out-Null
}
catch { throw "Windows did not register the task '$TaskName': $($_.Exception.Message) Another user of this computer can have a task with this name. Give another name with -TaskName." }
Write-Host "Registered the task '$TaskName'. It starts the dashboard 30 s after each logon."

if ($Start) {
    Start-ScheduledTask -TaskName $TaskName
    Write-Host 'Started the task.'
}
