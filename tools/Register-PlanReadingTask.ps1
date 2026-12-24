#Requires -Version 7.2
<#
.SYNOPSIS
    Registers (or removes) a scheduled task that runs tools\Update-PlanReading.ps1 on a fixed interval.
.DESCRIPTION
    The task runs as the current user, only while that user is logged on (it needs the Claude Code login).
    No admin rights are needed. Each run starts Claude Code for some seconds to read your plan percentages with its
    /usage command. It talks to Anthropic, but sends no prompt to a model and uses no plan quota.
    If the task exists already, it is replaced. A task with the same name that runs the script of another folder is left
    alone: the script then changes nothing and ends with an error.
.PARAMETER EveryMinutes
    Interval between runs. Default: 60.
.PARAMETER Unregister
    Removes the task.
.PARAMETER Start
    Runs the task at once after it is registered.
.PARAMETER TaskName
    Name of the task. Default: 'Coding Buddy Dashboard (<your user name>) - plan reading', or the name without the user
    name when an older version made the task under it.
.EXAMPLE
    pwsh -File .\tools\Register-PlanReadingTask.ps1 -Start
.EXAMPLE
    pwsh -File .\tools\Register-PlanReadingTask.ps1 -Unregister
#>
[CmdletBinding()]
param(
    [ValidateRange(15, 1440)][int]$EveryMinutes = 60,
    [switch]$Unregister,
    [switch]$Start,
    [string]$TaskName
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'tools\Update-PlanReading.ps1'
. (Join-Path $PSScriptRoot 'lib\Instance.ps1')
if (-not $TaskName) { $TaskName = Get-DashboardTaskName $script ' - plan reading' }

$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ((Get-TaskState $TaskName $script) -eq 'other') { throw (Get-OtherTaskText $TaskName) }
if ($Unregister) {
    if (-not $existing) { Write-Host "No task named '$TaskName'."; return }
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed the task '$TaskName'."
    return
}

if (-not (Test-Path -LiteralPath $script)) { throw "Update-PlanReading.ps1 not found in $root\tools." }
if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { Write-Warning 'The claude CLI is not on PATH. The task will find no new readings until it is.' }
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name

if ($existing) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}

# conhost --headless gives pwsh a console with no window, so nothing flashes or takes focus.
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
$action = New-ScheduledTaskAction -Execute $conhost -WorkingDirectory $root `
    -Argument "--headless `"$pwsh`" -NoProfile -WindowStyle Hidden -File `"$script`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).Date -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes)
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -StartWhenAvailable
$principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Limited
try {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -ErrorAction Stop `
        -Description 'Reads the Claude plan percentages for the local dashboard with the /usage command of Claude Code.' | Out-Null
}
catch { throw "Windows did not register the task '$TaskName': $($_.Exception.Message) Another user of this computer can have a task with this name. Give another name with -TaskName." }
Write-Host "Registered the task '$TaskName'. It runs every $EveryMinutes minutes while you are logged on."

if ($Start) {
    Start-ScheduledTask -TaskName $TaskName
    Write-Host 'Started the task.'
}
