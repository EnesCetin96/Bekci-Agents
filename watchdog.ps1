<#
.SYNOPSIS
  Claude Watchdog - an autonomous supervisor that keeps large projects moving
  in the background and resumes exactly where it left off.

.EXAMPLE
  .\watchdog.ps1 -Add C:\path\to\your\project
  .\watchdog.ps1 -Start -Continuous
  .\watchdog.ps1 -Questions
#>
[CmdletBinding(DefaultParameterSetName = 'Start')]
param(
    [Parameter(ParameterSetName='Add', Mandatory)][string]$Add,
    [Parameter(ParameterSetName='Add')][string]$TaskFile,
    [Parameter(ParameterSetName='Add')][int]$Priority = 5,
    [Parameter(ParameterSetName='Add')][ValidateSet('haiku','sonnet','opus')][string]$MaxModel = 'opus',
    [Parameter(ParameterSetName='Add')][ValidateSet('haiku','sonnet','opus')][string]$MinModel = 'haiku',
    [Parameter(ParameterSetName='Add')][ValidateSet('auto','acceptEdits','bypassPermissions','dontAsk')][string]$PermissionMode = 'auto',

    [Parameter(ParameterSetName='Remove', Mandatory)][string]$Remove,
    [Parameter(ParameterSetName='Pause', Mandatory)][string]$Pause,
    [Parameter(ParameterSetName='Resume', Mandatory)][string]$Resume,

    [Parameter(ParameterSetName='List')][switch]$List,
    [Parameter(ParameterSetName='Questions')][switch]$Questions,
    [Parameter(ParameterSetName='Report')][switch]$Report,

    [Parameter(ParameterSetName='Start')][switch]$Start,
    [Parameter(ParameterSetName='Start')][switch]$Continuous,
    [Parameter(ParameterSetName='Start')][int]$Turns = 1,
    [Parameter(ParameterSetName='Start')][string]$Project,
    [Parameter(ParameterSetName='Start')][switch]$DryRun,
    [Parameter(ParameterSetName='Start')][double]$MaxHours = 0
)

# PowerShell 5.1 pitfall: 'Stop' kills the script the moment a native exe
# writes to stderr, even on success.
$ErrorActionPreference = 'Continue'

$ToolPath = Split-Path -Parent $MyInvocation.MyCommand.Path
foreach ($m in @('Common','Model','Signal','Task','Executor','Prompt')) {
    . (Join-Path $ToolPath "lib\$m.ps1")
}

$RegistryPath    = Join-Path $ToolPath 'projects.json'
$GlobalStatePath = Join-Path $ToolPath 'global-state.json'
$PendingPath     = Join-Path $ToolPath 'PENDING.md'
$script:AuthError = $false

# ============================ Registry ============================

function Get-Registry {
    $r = Read-JsonFile $RegistryPath $null
    if ($null -eq $r) {
        $r = [pscustomobject]@{
            version  = 1
            settings = [pscustomobject]@{
                maxTurnsPerSession  = 25
                maxCostPerTurn      = 8.0
                turnTimeoutMin      = 45
                cycleWaitSec        = 20
                maxStalledTurns     = 3
                defaultLimitWaitMin = 30
                fallbackModel       = 'sonnet'
                fallbackOnLimit     = $true   # route through the fallback gateway when the usage limit is hit
            }
            projects = @()
        }
    }
    # A single-project JSON file deserializes to one object instead of an
    # array; under StrictMode, .Count would then throw. Always normalize
    # to an array.
    if (-not $r.projects) { $r.projects = @() } else { $r.projects = @($r.projects) }
    return $r
}
function Save-Registry { param($R) Write-JsonFile $RegistryPath $R }

function Get-GlobalState {
    $g = Read-JsonFile $GlobalStatePath $null
    if ($null -eq $g) {
        $g = [pscustomobject]@{ limitResetsAt = $null; lastCycle = $null; totalCost = 0.0 }
    }
    return $g
}
function Save-GlobalState { param($G) Write-JsonFile $GlobalStatePath $G }

# ============================ Questions ============================

function Add-WatchdogQuestion {
    param([string]$ProjectPath, [string]$Task, [string]$Question, [string]$Reason)
    $path = Initialize-QuestionsFile $ProjectPath
    $no  = (@(Get-Questions $ProjectPath).Count) + 1
    $id  = 'Q-' + ('{0:0000}' -f $no)
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
    $block = @"

## $id | $stamp | task: $Task
**Question:** $Question
**Why it's needed:** $Reason
**ANSWER:** (write your answer here)
**STATUS:** waiting
"@
    Add-Content -Path $path -Value $block -Encoding UTF8
    return $id
}

# ============================ Commands ============================

function Invoke-Add {
    $full = (Resolve-Path -Path $Add -ErrorAction SilentlyContinue)
    if (-not $full) { Write-WatchdogLog $null "Path not found: $Add" 'ERROR'; return }
    $path = $full.Path
    $name = Split-Path -Leaf $path
    $r = Get-Registry
    $existing = @($r.projects | Where-Object { $_.path -eq $path })
    if ($existing.Count -gt 0) { Write-WatchdogLog $null "Already registered: $name" 'WARN'; return }

    $tf = Find-TaskFile -ProjectPath $path -Preferred $TaskFile
    if (-not $tf) {
        $tf = Join-Path $path 'TASKS.md'
        Write-WatchdogLog $null "No task file found, creating a placeholder: $tf" 'WARN'
        Write-WatchdogLog $null "The watchdog will skip this project until real tasks are written." 'WARN'
        Write-Utf8File -Path $tf -Content "# $name - Tasks`r`n`r`n- [ ] Write your first task here`r`n"
    }

    $r.projects += [pscustomobject]@{
        name           = $name
        path           = $path
        taskFile       = $tf
        priority       = $Priority
        active         = $true
        permissionMode = $PermissionMode
        minModel       = $MinModel
        maxModel       = $MaxModel
        fableEnabled   = $false
        addedAt        = (Get-Date).ToString('o')
    }
    Save-Registry $r
    $null = Initialize-WatchdogRoot $path
    $null = Initialize-QuestionsFile $path
    Write-WatchdogLog $path "Project registered: $name | tasks=$tf | permission=$PermissionMode | ceiling=$MaxModel" 'EVENT'
}

function Invoke-ListProjects {
    $r = Get-Registry
    if ($r.projects.Count -eq 0) { Write-Host 'No registered projects. Use -Add <path> to add one.'; return }
    foreach ($p in $r.projects) {
        $s  = Get-WatchdogState $p.path
        $sum = Get-TaskSummary $p.taskFile
        $pq = @(Get-PendingQuestions $p.path).Count
        $label = $s.status
        if (-not $p.active) { $label = 'PAUSED' }
        elseif (Test-DoneFlag $p.path) { $label = 'DONE' }
        Write-Host ("{0,-20} {1,-14} tasks {2}/{3} parked {4}  questions {5}  turn {6}  {7}/{8}  {9:N2} USD" -f `
            $p.name, $label, $sum.done, $sum.total, $sum.parked, $pq, $s.totalTurns, $s.lastModel, $s.lastEffort, $s.cost)
    }
}

function Invoke-ListQuestions {
    $r = Get-Registry
    $any = $false
    foreach ($p in $r.projects) {
        $pq = @(Get-PendingQuestions $p.path)
        if ($pq.Count -eq 0) { continue }
        $any = $true
        Write-Host ''
        Write-Host "=== $($p.name) - $($pq.Count) pending question(s) ===" -ForegroundColor Yellow
        Write-Host "Answer them in: $(Get-QuestionsFile $p.path)"
        foreach ($q in $pq) {
            Write-Host ''
            Write-Host "  [$($q.id)] task: $($q.task)"
            Write-Host "  Question: $($q.question)"
        }
    }
    if (-not $any) { Write-Host 'No pending questions - everything is moving on its own.' -ForegroundColor Green }
}

function Update-PendingReport {
    $r = Get-Registry
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Pending decisions')
    [void]$sb.AppendLine("_Updated: $(Get-Date -Format 'yyyy-MM-dd HH:mm')_")
    [void]$sb.AppendLine('')
    $total = 0
    foreach ($p in $r.projects) {
        $pq = @(Get-PendingQuestions $p.path)
        if ($pq.Count -eq 0) { continue }
        $total += $pq.Count
        [void]$sb.AppendLine("## $($p.name)")
        [void]$sb.AppendLine("File: ``$(Get-QuestionsFile $p.path)``")
        [void]$sb.AppendLine('')
        foreach ($q in $pq) {
            [void]$sb.AppendLine("- **$($q.id)** - $($q.question)")
            [void]$sb.AppendLine("  - Task: $($q.task)")
        }
        [void]$sb.AppendLine('')
    }
    if ($total -eq 0) { [void]$sb.AppendLine('No pending decisions.') }
    Write-Utf8File -Path $PendingPath -Content $sb.ToString()
}

function Invoke-Report {
    Invoke-ListProjects
    Write-Host ''
    Invoke-ListQuestions
    Update-PendingReport
    $g = Get-GlobalState
    Write-Host ''
    Write-Host ("Total cost: {0:N2} USD   Last cycle: {1}" -f $g.totalCost, $g.lastCycle)
    if ($g.limitResetsAt) { Write-Host "Usage limit resets: $($g.limitResetsAt)" -ForegroundColor Yellow }
}

function Set-ProjectActive {
    param([string]$Name, [bool]$Active)
    $r = Get-Registry
    $found = $false
    foreach ($p in $r.projects) {
        if ($p.name -eq $Name -or $p.path -eq $Name) { $p.active = $Active; $found = $true }
    }
    if ($found) { Save-Registry $r; Write-WatchdogLog $null "$Name -> active=$Active" 'EVENT' }
    else { Write-WatchdogLog $null "Project not found: $Name" 'ERROR' }
}

function Invoke-Remove {
    $r = Get-Registry
    $r.projects = @($r.projects | Where-Object { $_.name -ne $Remove -and $_.path -ne $Remove })
    Save-Registry $r
    Write-WatchdogLog $null "Removed from registry: $Remove" 'EVENT'
}

# ============================ Single project turn ============================

function Test-ApiReachable {
    # Cheap to check before spending a turn; expensive to abandon one halfway.
    # DNS first, then a TCP handshake on 443.
    param([int]$TimeoutSec = 6)
    try {
        $addrs = [System.Net.Dns]::GetHostAddresses('api.anthropic.com')
        if (-not $addrs) { return $false }
    } catch { return $false }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect('api.anthropic.com', 443, $null, $null)
        $opened = $iar.AsyncWaitHandle.WaitOne($TimeoutSec * 1000, $false)
        if ($opened) { $client.EndConnect($iar) }
        return $opened
    } catch { return $false }
    finally { if ($client) { $client.Close() } }
}

function Wait-NetworkConnection {
    # Polls until the network is back. Same pattern as the limit wait:
    # STOP.txt is checked every 30s so the wait can be interrupted.
    param([int]$MaxMinutes = 30)
    Write-WatchdogLog $null "No network/DNS access - waiting for connectivity (up to $MaxMinutes min)" 'WARN'
    $elapsed = 0
    while ($elapsed -lt ($MaxMinutes * 60)) {
        if (Test-Path (Join-Path $ToolPath 'STOP.txt')) {
            Write-WatchdogLog $null 'STOP.txt - network wait interrupted' 'EVENT'
            return $false
        }
        Start-Sleep -Seconds 30
        $elapsed += 30
        if (Test-ApiReachable) {
            Write-WatchdogLog $null ("Network is back (after {0:N0} min), resuming" -f ($elapsed/60)) 'EVENT'
            return $true
        }
    }
    Write-WatchdogLog $null "Network did not come back within $MaxMinutes min - stopping the loop" 'ERROR'
    return $false
}

function Invoke-ProjectTurn {
    param($Project, $Settings)

    $path = $Project.path
    $name = $Project.name

    if (Test-StopFlag -ProjectPath $path -ToolPath $ToolPath) {
        Write-WatchdogLog $path "$name - STOP.txt found, skipping" 'WARN'
        return 'stopped'
    }
    if (Test-DoneFlag $path) { return 'done' }

    $state = Get-WatchdogState $path

    if (-not (Test-WithinWorkWindow -Start $Project.workStartTime -End $Project.workEndTime)) {
        Write-WatchdogLog $path ("$name - outside the work window ({0} - {1}), skipping" -f `
            $Project.workStartTime, $Project.workEndTime) 'INFO'
        return 'windowClosed'
    }

    $cap = 0.0
    if ($Project.dailyCostCapUSD) { $cap = [double]$Project.dailyCostCapUSD }
    if ($cap -gt 0 -and [double]$state.dailyCost -ge $cap) {
        Write-WatchdogLog $path ("$name - daily cost cap reached ({0:N2}/{1:N2} USD), resuming tomorrow" -f `
            [double]$state.dailyCost, $cap) 'WARN'
        return 'dailyCap'
    }

    $tf = Find-TaskFile -ProjectPath $path -Preferred $Project.taskFile
    if (-not $tf) { Write-WatchdogLog $path "$name - no task file" 'ERROR'; return 'error' }

    # 1) Questions the user has answered -> unpark the task
    # (nothing is written to disk during a dry run - it only shows what would happen)
    $answers = @(Get-AnsweredQuestions $path)
    if (-not $DryRun) {
        foreach ($a in $answers) {
            if (Restore-ParkedTask -TaskFile $tf -TaskText $a.task) {
                Write-WatchdogLog $path "$name - $($a.id) answered, task unparked" 'EVENT'
            }
        }
    }

    # 2) Next task
    $next = Get-NextTask $tf
    $summary = Get-TaskSummary $tf
    if (-not $next -and $answers.Count -eq 0) {
        if ($summary.parked -gt 0) {
            Write-WatchdogLog $path "$name - no open tasks, $($summary.parked) waiting on an answer" 'EVENT'
            $state.status = 'questionWaiting'
            Save-WatchdogState -ProjectPath $path -State $state
            return 'questionWaiting'
        }
        Write-WatchdogLog $path "$name - all tasks done" 'EVENT'
        Write-Utf8File -Path (Join-Path (Initialize-WatchdogRoot $path) 'DONE.txt') `
            -Content "All tasks completed: $(Get-Date -Format 'yyyy-MM-dd HH:mm')"

        $state.status = 'done'
        Save-WatchdogState -ProjectPath $path -State $state
        return 'done'
    }

    # 2b) Placeholder task: skip without spending a turn
    if ($next -and (Test-PlaceholderTask $next.text) -and $summary.open -eq 1) {
        Write-WatchdogLog $path "$name - task file is still a placeholder ($tf). Write real tasks; skipping this project." 'WARN'
        $state.status = 'noTask'
        Save-WatchdogState -ProjectPath $path -State $state
        return 'noTask'
    }

    # 3) Model + effort choice
    $taskText = ''
    if ($next) { $taskText = $next.text }
    $difficulty = Get-TaskDifficulty -TaskText $taskText -Hint $state.difficultyHint
    $choice = Get-ModelChoice -Difficulty $difficulty -ErrorCount ([int]$state.errorCount) `
                              -StalledCount ([int]$state.stalledCount) -ProjectSettings $Project

    # Limit hit -> Fable bridge: while the account-wide limit is active (and
    # this project opted into it) turns run on Fable until the limit resets.
    if (($state.PSObject.Properties.Name -contains 'fableLimitUntil') -and $state.fableLimitUntil) {
        if ((Get-Date) -lt [datetime]$state.fableLimitUntil) {
            $choice = [pscustomobject]@{
                model = 'fable'; effort = $choice.effort; index = $choice.index
                escalation = $choice.escalation; difficulty = $choice.difficulty
                reason  = "limit active -> fable (until $($state.fableLimitUntil))"
            }
        } else {
            $state.fableLimitUntil = $null   # limit has reset, back to the normal ladder
        }
    }

    # Limit hit -> fallback gateway bridge: if the Fable bridge isn't
    # available/enabled either, turns run through the local gateway (model
    # left as "auto") until the limit resets. See README "Fallback route".
    $usingFallbackRoute = $false
    if (($state.PSObject.Properties.Name -contains 'fallbackLimitUntil') -and $state.fallbackLimitUntil -and $choice.model -ne 'fable') {
        if ((Get-Date) -lt [datetime]$state.fallbackLimitUntil) {
            if (Start-FallbackGateway) {
                $choice = [pscustomobject]@{
                    model = 'auto'; effort = $choice.effort; index = $choice.index
                    escalation = $choice.escalation; difficulty = $choice.difficulty
                    reason  = "limit active -> fallback route (until $($state.fallbackLimitUntil))"
                }
                $usingFallbackRoute = $true
            } else {
                Write-WatchdogLog $path "$name - fallback gateway unavailable, falling back to waiting out the limit" 'WARN'
                $g = Get-GlobalState
                $g.limitResetsAt = $state.fallbackLimitUntil
                Save-GlobalState $g
                $state.fallbackLimitUntil = $null
                $state.status = 'limitWaiting'
                Save-WatchdogState -ProjectPath $path -State $state
                return 'limit'
            }
        } else {
            $state.fallbackLimitUntil = $null   # limit has reset, back to the subscription
            Write-WatchdogLog $path "$name - limit reset, switching back from the fallback route" 'EVENT'
        }
    }

    # 4) Session rotation
    $newSession = $false
    $reason = ''
    if (-not $state.sessionId) { $newSession = $true; $reason = 'first session' }
    elseif ([int]$state.turn -ge [int]$Settings.maxTurnsPerSession) { $newSession = $true; $reason = "turn limit ($($state.turn))" }
    elseif ($state.status -eq 'contextExceeded') { $newSession = $true; $reason = 'context exceeded' }

    if ($newSession -and $state.sessionId -and -not $DryRun) {
        Write-WatchdogLog $path "$name - opening a new session ($reason), requesting a handoff note first" 'EVENT'
        $handoffOk = Request-Handoff -ProjectPath $path -SessionId $state.sessionId `
                    -Model 'sonnet' -Effort 'low' -PermissionMode $Project.permissionMode
        if (-not $handoffOk) { Write-WatchdogLog $path "$name - could not get a handoff note, continuing with PROGRESS.md" 'WARN' }
    }

    if ($DryRun) {
        $sessionLabel = 'resume'
        if ($newSession) { $sessionLabel = 'NEW' }
        Write-Host ("[DRY RUN] {0}: task='{1}' difficulty={2} model={3}/{4} session={5} reason={6}" -f `
            $name, $taskText, $difficulty, $choice.model, $choice.effort, $sessionLabel, $reason)
        return 'dryRun'
    }

    # 5) Prompt
    if ($newSession) {
        $state.sessionId    = New-SessionId
        $state.turn         = 0
        $state.sessionCount = [int]$state.sessionCount + 1
        $firstJob = $taskText
        if (-not $firstJob) { $firstJob = 'Apply any answered questions, then move to the next task.' }
        $questionNo = (@(Get-Questions $path).Count) + 1
        $prompt = New-OpeningPrompt -ToolPath $ToolPath -ProjectName $name -ProjectPath $path `
                    -TaskFile $tf -FirstTask $firstJob -Answers $answers -QuestionNo $questionNo
    } else {
        $warning = Get-StallWarning -StalledCount ([int]$state.stalledCount) `
                    -ErrorCount ([int]$state.errorCount) -Model $choice.model
        $prompt = New-ContinuePrompt -ToolPath $ToolPath -TaskFile $tf `
                    -PreviousSummary ([string]$state.lastTask) -Answers $answers -Warning $warning
    }

    Write-WatchdogLog $path ("$name - turn $([int]$state.turn + 1) | task='$taskText' | $($choice.model)/$($choice.effort) | $($choice.reason)") 'INFO'

    # Don't even start a turn without network: a half turn just corrupts the
    # counters and burns model escalation for nothing.
    if (-not (Test-ApiReachable)) {
        Write-WatchdogLog $path "$name - no network/DNS access: turn not spent" 'WARN'
        $state.status = 'networkWaiting'
        Save-WatchdogState -ProjectPath $path -State $state
        return 'network'
    }

    $signatureBefore = Get-RepoSignature $path

    $result = Invoke-ClaudeTurn -ProjectPath $path -Prompt $prompt -SessionId $state.sessionId `
                -Resume:(-not $newSession) -Model $choice.model -Effort $choice.effort `
                -PermissionMode $Project.permissionMode -FallbackModel ([string]$Settings.fallbackModel) `
                -TimeoutMinutes ([int]$Settings.turnTimeoutMin) -UseFallbackRoute:$usingFallbackRoute

    $state.turn       = [int]$state.turn + 1
    $state.totalTurns = [int]$state.totalTurns + 1
    $state.lastModel  = $choice.model
    $state.lastEffort = $choice.effort
    $state.cost       = [double]$state.cost + [double]$result.cost
    $state.dailyCost  = [double]$state.dailyCost + [double]$result.cost
    if ($result.difficultyHint) { $state.difficultyHint = $result.difficultyHint }
    if ($result.task) { $state.lastTask = $result.task } elseif ($taskText) { $state.lastTask = $taskText }

    $outcome = 'continue'

    if ($result.status -eq 'auth') {
        $state.status = 'authError'
        Write-WatchdogLog $path "$name - AUTHENTICATION ERROR. Run 'claude' in an interactive terminal to sign in (or set ANTHROPIC_API_KEY), then restart the watchdog." 'ERROR'
        Save-WatchdogState -ProjectPath $path -State $state
        return 'auth'
    }
    if ($result.status -eq 'limit') {
        $limitResetTime = if ($result.limitResetsAt) { $result.limitResetsAt }
                            else { (Get-Date).AddMinutes([int]$Settings.defaultLimitWaitMin) }
        $fableBridgeOn = ($Project.PSObject.Properties.Name -contains 'fableOnLimit') -and $Project.fableOnLimit
        $fallbackBridgeOff = ($Settings.PSObject.Properties.Name -contains 'fallbackOnLimit') -and (-not $Settings.fallbackOnLimit)
        if ($fableBridgeOn -and $choice.model -ne 'fable') {
            # The main models' limit is hit but the Fable quota is separate:
            # keep going on Fable until the limit resets instead of waiting.
            $state | Add-Member -NotePropertyName fableLimitUntil -NotePropertyValue $limitResetTime -Force
            Write-WatchdogLog $path "$name - USAGE LIMIT, but fableOnLimit is set: continuing on fable until $limitResetTime" 'WARN'
            $outcome = 'transient'
        } elseif (-not $usingFallbackRoute -and -not $fallbackBridgeOff -and (Get-FallbackRouteInfo)) {
            # Subscription limit hit: keep going through the local fallback
            # gateway until it resets, instead of waiting. If the gateway also
            # returns a limit, the next branch below falls through to waiting.
            $state | Add-Member -NotePropertyName fallbackLimitUntil -NotePropertyValue $limitResetTime -Force
            Write-WatchdogLog $path "$name - USAGE LIMIT: continuing through the fallback route until $limitResetTime" 'WARN'
            $outcome = 'transient'
        } else {
            # No bridge left (or it's disabled): nothing to do but wait.
            $state.status = 'limitWaiting'
            $g = Get-GlobalState
            $g.limitResetsAt = $limitResetTime
            Save-GlobalState $g
            Write-WatchdogLog $path "$name - USAGE LIMIT. Resets: $($g.limitResetsAt)" 'WARN'
            $outcome = 'limit'
        }
    }
    elseif ($result.status -eq 'context') {
        $state.status = 'contextExceeded'
        Write-WatchdogLog $path "$name - context is full, a new session will open next turn" 'WARN'
        $outcome = 'rotation'
    }
    elseif ($result.status -eq 'network') {
        # A network outage is not the task's fault: error/stall counters don't
        # move and the task isn't parked. Just wait it out.
        $state.status = 'networkWaiting'
        Write-WatchdogLog $path "$name - network/DNS outage (error count unchanged): $($result.errorText)" 'WARN'
        $outcome = 'network'
    }
    elseif ($result.status -eq 'overloaded') {
        $state.errorCount = [int]$state.errorCount + 1
        Write-WatchdogLog $path "$name - API overloaded, will retry next cycle" 'WARN'
        $outcome = 'transient'
    }
    elseif ($result.status -eq 'timeout') {
        $state.errorCount = [int]$state.errorCount + 1
        $state.status = 'contextExceeded'
        Write-WatchdogLog $path "$name - turn timed out, session will be renewed" 'WARN'
        $outcome = 'timeout'
    }
    elseif ($result.status -eq 'permission') {
        $state.errorCount = [int]$state.errorCount + 1
        Write-WatchdogLog $path "$name - a tool wasn't granted permission (permissionMode=$($Project.permissionMode))" 'WARN'
        $outcome = 'permission'
    }
    elseif ($result.status -eq 'error') {
        $state.errorCount = [int]$state.errorCount + 1
        $state.status = 'error'
        Write-WatchdogLog $path "$name - turn ended in an error (#$($state.errorCount)): $($result.errorText)" 'ERROR'
        $outcome = 'error'
    }
    else {
        $state.status = 'active'
        $signatureAfter = Get-RepoSignature $path
        if ($signatureAfter -eq $signatureBefore) {
            $state.stalledCount = [int]$state.stalledCount + 1
            Write-WatchdogLog $path "$name - turn finished but no file changed (stalled #$($state.stalledCount))" 'WARN'
            if ([int]$state.stalledCount -ge [int]$Settings.maxStalledTurns -and $next) {
                Set-TaskMark -TaskFile $tf -LineNo $next.lineNo -NewMark '~'
                $questionId = Add-WatchdogQuestion -ProjectPath $path -Task $next.text `
                    -Question "The watchdog made no progress on this task for $($state.stalledCount) turn(s) (model was escalated to $($choice.model)). Task parked - how should this proceed?" `
                    -Reason 'No automatic fix was found; this needs a scope or approach decision.'
                $state.stalledCount = 0
                $state.errorCount = 0
                Write-WatchdogLog $path "$name - task parked ($questionId), moving to the next task" 'EVENT'
            }
        } else {
            $state.stalledCount = 0
            $state.errorCount = 0
        }
        foreach ($a in $answers) { Set-QuestionApplied -ProjectPath $path -QuestionId $a.id }
        # A session reporting "done" refers to ONE task; only DONE.txt
        # decides the project itself is finished (much like `claude -p`
        # exiting 0 doesn't mean "the work is done").
        if (Test-DoneFlag $path) { $outcome = 'done' }
    }

    # Proactively renew the session if a single turn's cost crossed the threshold.
    if ([double]$Settings.maxCostPerTurn -gt 0 -and [double]$result.cost -gt [double]$Settings.maxCostPerTurn) {
        $state.status = 'contextExceeded'
        Write-WatchdogLog $path "$name - turn cost crossed the threshold ($($result.cost) USD), session will be renewed" 'WARN'
    }

    Save-WatchdogState -ProjectPath $path -State $state

    $g = Get-GlobalState
    $g.totalCost = [double]$g.totalCost + [double]$result.cost
    Save-GlobalState $g

    return $outcome
}

# ============================ Main loop ============================

function Wait-LimitReset {
    param($Settings)
    $g = Get-GlobalState
    if (-not $g.limitResetsAt) { return $false }
    $resetsAt = [datetime]$g.limitResetsAt
    if ($resetsAt -le (Get-Date)) {
        $g.limitResetsAt = $null; Save-GlobalState $g
        Write-WatchdogLog $null 'Usage limit reset, continuing' 'EVENT'
        return $false
    }
    $sec = Get-LimitWaitSeconds -LimitResetsAt $resetsAt -DefaultMinutes ([int]$Settings.defaultLimitWaitMin)
    Write-WatchdogLog $null ("Usage limit active. Waiting {0:N0} min (resets {1:HH:mm})" -f ($sec/60), $resetsAt) 'WARN'
    $elapsed = 0
    while ($elapsed -lt $sec) {
        if (Test-Path (Join-Path $ToolPath 'STOP.txt')) {
            Write-WatchdogLog $null 'STOP.txt - wait interrupted' 'EVENT'
            return $true
        }
        Start-Sleep -Seconds 30
        $elapsed += 30
    }
    $g = Get-GlobalState; $g.limitResetsAt = $null; Save-GlobalState $g
    Write-WatchdogLog $null 'Limit window elapsed, projects resuming where they left off' 'EVENT'
    return $false
}

function Wait-DailyCapReset {
    <#
      If every active project is at its daily cost cap, there is nothing
      useful to retry until the calendar day rolls over (the cap only
      resets on a date change - see Get-WatchdogState). Polling every few
      minutes just burns wall-clock for nothing, so this waits once, in
      long increments, until local midnight.
    #>
    $now = Get-Date
    $midnight = $now.Date.AddDays(1)
    $sec = [int]($midnight - $now).TotalSeconds + 30
    Write-WatchdogLog $null ("All active projects are at their daily cost cap - waiting until midnight ({0:HH:mm})" -f $midnight) 'WARN'
    $elapsed = 0
    while ($elapsed -lt $sec) {
        if (Test-Path (Join-Path $ToolPath 'STOP.txt')) {
            Write-WatchdogLog $null 'STOP.txt - daily cap wait interrupted' 'EVENT'
            return $true
        }
        Start-Sleep -Seconds 60
        $elapsed += 60
    }
    Write-WatchdogLog $null 'New day started, daily caps should be reset - resuming' 'EVENT'
    return $false
}

function Invoke-Cycle {
    $r = Get-Registry
    $settings = $r.settings
    if ($r.projects.Count -eq 0) { Write-WatchdogLog $null 'No registered projects.' 'WARN'; return $false }

    $ordered = @($r.projects | Where-Object { $_.active } |
                Sort-Object -Property @{Expression={ -1 * [int]$_.priority }}, name)
    if ($Project) { $ordered = @($ordered | Where-Object { $_.name -eq $Project -or $_.path -eq $Project }) }
    if ($ordered.Count -eq 0) { Write-WatchdogLog $null 'No active project to work on.' 'WARN'; return $false }

    $didWork = $false
    $allDailyCap = $true
    foreach ($p in $ordered) {
        if (Test-Path (Join-Path $ToolPath 'STOP.txt')) {
            Write-WatchdogLog $null 'STOP.txt - cycle stopped' 'EVENT'
            return $false
        }
        if (Wait-LimitReset $settings) { return $false }

        $outcome = Invoke-ProjectTurn -Project $p -Settings $settings
        if ($outcome -ne 'dailyCap') { $allDailyCap = $false }
        if ($outcome -eq 'auth') {
            Write-WatchdogLog $null 'Authentication failed - watchdog stopping.' 'ERROR'
            $script:AuthError = $true
            return $false
        }
        if ($outcome -eq 'limit') {
            if (Wait-LimitReset $settings) { return $false }
            $didWork = $true
        }
        elseif ($outcome -eq 'network') {
            if (-not (Wait-NetworkConnection -MaxMinutes 30)) { return $false }
            $didWork = $true
        }
        elseif (@('continue','rotation','transient','error','timeout','permission','dryRun') -contains $outcome) {
            $didWork = $true
        }

        # A full/stuck chat -> DON'T WAIT, open a new session immediately and
        # keep working the same project right away.
        if (@('rotation','timeout') -contains $outcome) {
            Write-WatchdogLog $p.path "$($p.name) - resuming immediately in a new session" 'EVENT'
            $outcome2 = Invoke-ProjectTurn -Project $p -Settings $settings
            if ($outcome2 -eq 'auth') { $script:AuthError = $true; return $false }
            if ($outcome2 -eq 'limit') { if (Wait-LimitReset $settings) { return $false } }
        }
    }

    if ($allDailyCap) {
        if (Wait-DailyCapReset) { return $false }
        return $true
    }

    Update-PendingReport
    $g = Get-GlobalState; $g.lastCycle = (Get-Date).ToString('o'); Save-GlobalState $g
    return $didWork
}

function Invoke-Start {
    # --- SINGLE INSTANCE LOCK ---
    # Two loops running at once will both write the same state file, hand the
    # same task to two different sessions, and generally corrupt everything.
    $lockPath = Join-Path $ToolPath 'watchdog.pid'
    if (Test-Path $lockPath) {
        $oldPid = 0
        try { $oldPid = [int]((Get-Content $lockPath -Raw).Trim()) } catch { $oldPid = 0 }
        if ($oldPid -gt 0) {
            $oldProcess = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
            if ($oldProcess -and $oldProcess.ProcessName -match 'powershell|pwsh') {
                Write-WatchdogLog $null "Another watchdog is already running (PID $oldPid) - this instance is exiting." 'WARN'
                return
            }
        }
        Remove-Item $lockPath -Force -ErrorAction SilentlyContinue
    }
    Set-Content -Path $lockPath -Value $PID -Encoding Ascii

    Write-WatchdogLog $null "Claude Watchdog started (continuous=$Continuous turns=$Turns maxHours=$MaxHours)" 'EVENT'
    $r = Get-Registry
    $count = 0
    $start = Get-Date
    while ($true) {
        $count++
        if ($MaxHours -gt 0) {
            $elapsedHours = ((Get-Date) - $start).TotalHours
            if ($elapsedHours -ge $MaxHours) {
                Write-WatchdogLog $null ("Time limit reached ({0:N1}/{1:N1} hours) - watchdog stopped" -f $elapsedHours, $MaxHours) 'EVENT'
                break
            }
        }
        $hadWork = Invoke-Cycle
        if ($script:AuthError) { break }
        if (Test-Path (Join-Path $ToolPath 'STOP.txt')) {
            Write-WatchdogLog $null 'STOP.txt - watchdog stopped' 'EVENT'
            break
        }
        if (-not $Continuous -and $count -ge $Turns) { break }
        if (-not $hadWork) {
            Write-WatchdogLog $null 'Nothing left to do (done, or waiting on an answer).' 'EVENT'
            if (-not $Continuous) { break }
            Start-Sleep -Seconds 300
        } else {
            Start-Sleep -Seconds ([int]$r.settings.cycleWaitSec)
        }
    }
    Remove-Item $lockPath -Force -ErrorAction SilentlyContinue
    Invoke-Report
}

# ============================ Entry point ============================

switch ($PSCmdlet.ParameterSetName) {
    'Add'      { Invoke-Add }
    'Remove'   { Invoke-Remove }
    'Pause'    { Set-ProjectActive -Name $Pause -Active $false }
    'Resume'   { Set-ProjectActive -Name $Resume -Active $true }
    'List'     { Invoke-ListProjects }
    'Questions'{ Invoke-ListQuestions }
    'Report'   { Invoke-Report }
    default    { Invoke-Start }
}
