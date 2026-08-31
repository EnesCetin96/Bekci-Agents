# Executor.ps1 - the `claude -p` call, session handling, handoff
Set-StrictMode -Version 2.0

function Get-ClaudePath {
    $k = Get-Command claude -ErrorAction SilentlyContinue
    if ($k) { return $k.Source }
    foreach ($a in @("$env:USERPROFILE\.local\bin\claude.exe", "$env:USERPROFILE\.local\bin\claude")) {
        if (Test-Path $a) { return $a }
    }
    return 'claude'
}

function New-SessionId { return [guid]::NewGuid().ToString() }

# ==================== Fallback route (OpenAI-compatible gateway) ====================
# When your Claude subscription's usage limit is hit, turns can be routed
# through a local OpenAI-compatible gateway (e.g. a self-hosted router in
# front of other models) instead of waiting. This is entirely optional -
# see README.md "Fallback route" for setup. Without it, the watchdog just
# waits for the limit to reset.

$script:FallbackRouteUrl = 'http://localhost:20128'
$script:FallbackRouteEnvFile = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'fallback-route.env'

function Get-FallbackRouteInfo {
    # Reads the gateway key from fallback-route.env; returns $null if the file
    # doesn't exist (i.e. the fallback route feature is simply unused).
    if (-not (Test-Path $script:FallbackRouteEnvFile)) { return $null }
    $key = ''
    foreach ($line in (Get-Content $script:FallbackRouteEnvFile)) {
        if ($line -match '^FALLBACK_ROUTE_KEY=(.+)$') { $key = $Matches[1].Trim() }
    }
    if (-not $key) { return $null }
    return [pscustomobject]@{ url = $script:FallbackRouteUrl; key = $key }
}

function Start-FallbackGateway {
    # If your gateway process isn't already running, start it here. This is a
    # no-op unless you customize it for your own gateway's start command.
    param([int]$WaitSeconds = 120)
    $port = ($script:FallbackRouteUrl -split ':')[-1]
    $listening = netstat -ano | Select-String ":$port\s.*LISTENING"
    if (-not $listening) { return $false }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        try {
            $c = Invoke-WebRequest -Uri "$($script:FallbackRouteUrl)/api/monitoring/health" `
                    -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop
            if ($c.StatusCode -eq 200) { return $true }
        } catch { }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Invoke-ClaudeTurn {
    <#
      Runs a single turn. Timeouts use a background job because there's no
      other reliable way to bound a native exe's runtime on PowerShell 5.1.
      The prompt is piped in from a file via stdin to sidestep Windows'
      argument-quoting problems.
    #>
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$SessionId,
        [switch]$Resume,
        [string]$Model = 'sonnet',
        [string]$Effort = 'medium',
        [string]$PermissionMode = 'acceptEdits',
        [string]$FallbackModel = '',
        [int]$TimeoutMinutes = 45,
        [double]$BudgetUsd = 0,
        [switch]$UseFallbackRoute
    )

    $root = Initialize-WatchdogRoot $ProjectPath
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $promptFile = Join-Path $root "log\$stamp-prompt.txt"
    $outputFile = Join-Path $root "log\$stamp-output.json"
    $errorFile  = Join-Path $root "log\$stamp-error.txt"

    Write-Utf8File -Path $promptFile -Content $Prompt

    $cliArgs = @('-p', '--output-format', 'json', '--model', $Model, '--effort', $Effort,
                 '--permission-mode', $PermissionMode, '--add-dir', $ProjectPath)
    if ($Resume) { $cliArgs += @('--resume', $SessionId) }
    else         { $cliArgs += @('--session-id', $SessionId) }
    # --fallback-model isn't passed when routing through the fallback gateway:
    # that flag names an Anthropic model and can't be resolved through a
    # third-party gateway.
    if ($FallbackModel -and -not $UseFallbackRoute) { $cliArgs += @('--fallback-model', $FallbackModel) }
    if ($BudgetUsd -gt 0) { $cliArgs += @('--max-budget-usd', ("{0}" -f $BudgetUsd)) }

    $exe = Get-ClaudePath

    # Fallback route: environment variables that redirect `claude` at the gateway.
    $fallbackUrl = ''; $fallbackKey = ''
    if ($UseFallbackRoute) {
        $fb = Get-FallbackRouteInfo
        if ($fb) { $fallbackUrl = $fb.url; $fallbackKey = $fb.key }
    }

    $job = Start-Job -ScriptBlock {
        param($exe, $cliArgs, $promptFile, $outputFile, $errorFile, $cwd, $fallbackUrl, $fallbackKey)
        $ErrorActionPreference = 'Continue'
        Set-Location $cwd
        if ($fallbackUrl -and $fallbackKey) {
            $env:ANTHROPIC_BASE_URL   = $fallbackUrl
            $env:ANTHROPIC_AUTH_TOKEN = $fallbackKey
        }
        Get-Content -Path $promptFile -Raw -Encoding UTF8 |
            & $exe @cliArgs 1> $outputFile 2> $errorFile
        return $LASTEXITCODE
    } -ArgumentList $exe, $cliArgs, $promptFile, $outputFile, $errorFile, $ProjectPath, $fallbackUrl, $fallbackKey

    $finished = Wait-Job -Job $job -Timeout ($TimeoutMinutes * 60)
    if (-not $finished) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{
            status = 'timeout'; text = ''; errorText = "Turn did not finish within $TimeoutMinutes min"
            cost = 0.0; sessionId = $SessionId; limitResetsAt = $null
            difficultyHint = 'high'; task = ''; taskStatus = ''; exitCode = -1
        }
    }

    $code = 0
    try { $code = [int](Receive-Job -Job $job -ErrorAction SilentlyContinue | Select-Object -Last 1) } catch { $code = 0 }
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    $rawOut = if (Test-Path $outputFile) { Get-Content -Path $outputFile -Raw } else { '' }
    $rawErr = if (Test-Path $errorFile)  { Get-Content -Path $errorFile  -Raw } else { '' }

    return (ConvertTo-WatchdogResult -RawOutput $rawOut -RawError $rawErr -ExitCode $code)
}

function Get-HandoffFile {
    param([string]$ProjectPath)
    Join-Path (Join-Path $ProjectPath '.watchdog') 'HANDOFF.md'
}

function Request-Handoff {
    <#
      When the chat gets too long: have the closing session write HANDOFF.md,
      then open a new session.
    #>
    param(
        [string]$ProjectPath, [string]$SessionId, [string]$Model, [string]$Effort,
        [string]$PermissionMode, [int]$TimeoutMinutes = 15
    )
    $handoffPath = Get-HandoffFile $ProjectPath
    $p = @"
This session is closing because it hit the context limit. DO NOT WRITE CODE
OR EDIT FILES. Your only job: fill in (overwrite if it exists) '$handoffPath'
with these headings:

# Handoff note ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))
## Where things stand
## Completed this session
## Work in progress (file + line + exactly what's left)
## Concrete next step
## Pitfalls / lessons learned (don't repeat these)
## Verification commands to run

Keep it short and itemized, use full file paths. When done, write only
'HANDOFF_WRITTEN'.
"@
    $null = Invoke-ClaudeTurn -ProjectPath $ProjectPath -Prompt $p -SessionId $SessionId -Resume `
        -Model 'sonnet' -Effort 'low' -PermissionMode $PermissionMode -TimeoutMinutes $TimeoutMinutes
    return (Test-Path $handoffPath)
}
