<#
.SYNOPSIS
  Registers/removes Claude Watchdog as a Windows Scheduled Task that starts
  hidden at logon and runs in -Continuous mode.

.EXAMPLE
  .\schedule-setup.ps1
  .\schedule-setup.ps1 -Remove
  .\schedule-setup.ps1 -RunNow
#>
param(
    [switch]$Remove,
    [switch]$RunNow,
    [string]$TaskName = 'ClaudeWatchdog'
)

$ErrorActionPreference = 'Continue'
$ToolPath = Split-Path -Parent $MyInvocation.MyCommand.Path
$Script   = Join-Path $ToolPath 'watchdog.ps1'

if ($Remove) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Scheduled task removed: $TaskName"
    return
}

if ($RunNow) {
    Start-ScheduledTask -TaskName $TaskName
    Write-Host "Started: $TaskName"
    return
}

if (-not (Test-Path $Script)) { Write-Host "watchdog.ps1 not found: $Script"; return }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Script`" -Start -Continuous" `
    -WorkingDirectory $ToolPath

$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME

$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal `
    -Description 'Claude Watchdog - keeps registered projects moving in the background' | Out-Null

Write-Host "Scheduled task created: $TaskName"
Write-Host "To start it right now: .\schedule-setup.ps1 -RunNow"
Write-Host "To stop it: drop a STOP.txt file in $ToolPath (or run with -Remove)"
