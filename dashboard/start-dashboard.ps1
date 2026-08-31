<#
.SYNOPSIS
  Starts the Claude Watchdog control dashboard.

.DESCRIPTION
  Zero dependencies beyond Node.js. The server binds to 0.0.0.0, so it's also
  reachable from your phone on the same network. The access token lives in
  dashboard\settings.json and is generated on first run.

.EXAMPLE
  .\start-dashboard.ps1
  .\start-dashboard.ps1 -Hidden           # no window, runs in the background
  .\start-dashboard.ps1 -AtLogon          # start automatically every login
  .\start-dashboard.ps1 -RemoveAtLogon
#>
param(
    [switch]$Hidden,
    [switch]$AtLogon,
    [switch]$RemoveAtLogon
)

$ErrorActionPreference = 'Stop'
$DashboardPath = Split-Path -Parent $MyInvocation.MyCommand.Path
$Server = Join-Path $DashboardPath 'server.mjs'
$TaskName = 'ClaudeWatchdogDashboard'

function Get-NodePath {
    $k = Get-Command node -ErrorAction SilentlyContinue
    if ($k) { return $k.Source }
    foreach ($a in @("$env:ProgramFiles\nodejs\node.exe", "${env:ProgramFiles(x86)}\nodejs\node.exe")) {
        if (Test-Path $a) { return $a }
    }
    throw "Node.js not found. Install it from https://nodejs.org"
}

# MEASURED: even `Start-Process -WindowStyle Hidden` opens a console (just
# hides it) - a node.exe attached to that console got killed by
# STATUS_CONTROL_C_EXIT (0xC000013A) within a few minutes, both from a plain
# Start-Process and from a scheduled task (Interactive logon); the exact
# cause wasn't pinned down, but it never recurred once the console stopped
# being created at all. WScript.Shell.Run with window style 0 uses
# CREATE_NO_WINDOW - the target process gets NO console at all, so there's
# nothing for a console signal to target.
function New-HiddenLauncher {
    $node = Get-NodePath
    $vbs  = Join-Path $DashboardPath 'start-hidden.vbs'

    # VBS string literals escape " as "". Build the plain command line first
    # (each path in its own quotes), then escape it once.
    $commandLine = "`"$node`" `"$Server`""
    $vbsEscaped = $commandLine -replace '"', '""'
    $dirEscaped = $DashboardPath -replace '"', '""'

    $content = "Set sh = CreateObject(""WScript.Shell"")`r`n" +
              "sh.CurrentDirectory = ""$dirEscaped""`r`n" +
              "sh.Run ""$vbsEscaped"", 0, False`r`n"
    Set-Content -Path $vbs -Value $content -Encoding ASCII -NoNewline
    return $vbs
}

if ($RemoveAtLogon) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "The dashboard will no longer start automatically at logon." -ForegroundColor Yellow
    return
}

if ($AtLogon) {
    $vbs = New-HiddenLauncher
    # wscript.exe //B: a console-less launcher that exits itself in seconds -
    # since the node.exe it starts also has no console, nothing is left
    # behind in Task Manager except "Node.js JavaScript Runtime".
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B `"$vbs`"" -WorkingDirectory $DashboardPath
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description 'Claude Watchdog dashboard (web server)' -Force | Out-Null
    Start-ScheduledTask -TaskName $TaskName
    Write-Host "The dashboard will start automatically at logon, and has been started now." -ForegroundColor Green
    Write-Host "To see the address again: .\start-dashboard.ps1 -Hidden:`$false (or check dashboard\settings.json)" -ForegroundColor DarkGray
    return
}

$node = Get-NodePath

if ($Hidden) {
    $vbs = New-HiddenLauncher
    Start-Process -FilePath 'wscript.exe' -ArgumentList "//B `"$vbs`"" -WorkingDirectory $DashboardPath
    Write-Host "Dashboard started in the background." -ForegroundColor Green
    $settingsPath = Join-Path $DashboardPath 'settings.json'
    if (Test-Path $settingsPath) {
        $s = Get-Content $settingsPath -Raw | ConvertFrom-Json
        $ips = (Get-NetIPAddress -AddressFamily IPv4 |
                  Where-Object { $_.PrefixOrigin -ne 'WellKnown' -and $_.IPAddress -notlike '169.*' }).IPAddress
        Write-Host "  From this computer : http://localhost:$($s.port)/?t=$($s.token)"
        foreach ($ip in $ips) { Write-Host "  From your phone     : http://${ip}:$($s.port)/?t=$($s.token)" }
    }
    return
}

& $node $Server
