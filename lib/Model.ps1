# Model.ps1 - per-project, per-task model and effort (speed) selection
Set-StrictMode -Version 2.0

# Capability ladder. Fable is off by default; a project can opt in.
$script:ModelLadder = @('haiku','sonnet','opus')

$script:LowKeywords = @(
    'typo','format','lint','prettier','rename','copy','text',
    'readme','doc','docs','comment','changelog','bump','version bump',
    'delete','cleanup','dead code','fix import','folder','move','rename file',
    'translation string','string','i18n key','icon','copy asset','gitignore','license'
)
$script:HighKeywords = @(
    'architecture','design','from scratch','refactor','restructure','migration',
    'race','deadlock','concurrency','performance',
    'optimize','algorithm','shader','physics','security','auth','crypto',
    'debug','hard bug','elusive bug','flaky','memory leak','profile',
    'protocol','state machine','compiler','parser','train a model'
)
$script:MediumKeywords = @(
    'add','implement','write','test','endpoint','component',
    'screen','ui','api','integrate','fix','bug','hook','store','service','migrate data'
)

function Get-TaskDifficulty {
    param([string]$TaskText, [string]$Hint = 'medium')

    $m = ''
    if ($TaskText) { $m = $TaskText.ToLowerInvariant() }
    $score = 0

    foreach ($k in $script:HighKeywords)   { if ($m -like "*$k*") { $score += 2 } }
    foreach ($k in $script:MediumKeywords) { if ($m -like "*$k*") { $score += 1 } }
    foreach ($k in $script:LowKeywords)    { if ($m -like "*$k*") { $score -= 2 } }

    switch ($Hint) {
        'low'      { $score -= 2 }
        'high'     { $score += 3 }
        'critical' { $score += 5 }
        default    { }
    }

    if ($score -le -1) { return 'low' }
    if ($score -ge 4)  { return 'high' }
    return 'medium'
}

function Get-ModelChoice {
    <#
      Difficulty + recent-failure history -> model + effort.
      Escalation is not permanent: a successful turn resets back to the
      base level.
    #>
    param(
        [string]$Difficulty = 'medium',
        [int]$ErrorCount = 0,
        [int]$StalledCount = 0,
        $ProjectSettings = $null
    )

    $baseIndex = switch ($Difficulty) {
        'low'  { 0 }
        'high' { 2 }
        default { 1 }
    }

    # Per-project floor/ceiling
    $minIndex = 0; $maxIndex = 2
    if ($ProjectSettings) {
        if ($ProjectSettings.PSObject.Properties.Name -contains 'minModel') {
            $i = $script:ModelLadder.IndexOf([string]$ProjectSettings.minModel)
            if ($i -ge 0) { $minIndex = $i }
        }
        if ($ProjectSettings.PSObject.Properties.Name -contains 'maxModel') {
            $i = $script:ModelLadder.IndexOf([string]$ProjectSettings.maxModel)
            if ($i -ge 0) { $maxIndex = $i }
        }
    }

    # Stuck / errored -> escalate
    $escalation = 0
    if ($ErrorCount -ge 1)   { $escalation += 1 }
    if ($ErrorCount -ge 3)   { $escalation += 1 }
    if ($StalledCount -ge 2) { $escalation += 1 }

    $index = $baseIndex + $escalation
    if ($index -lt $minIndex) { $index = $minIndex }
    if ($index -gt $maxIndex) { $index = $maxIndex }

    $model = $script:ModelLadder[$index]

    # Fable: only if the project explicitly opted in and this task is creative work.
    if ($ProjectSettings -and ($ProjectSettings.PSObject.Properties.Name -contains 'fableEnabled') -and $ProjectSettings.fableEnabled -and $index -ge 1) {
        $model = 'fable'
    }

    $effort = switch ($true) {
        ($escalation -ge 2)   { 'xhigh'; break }
        ($index -eq 2)        { 'high';  break }
        ($Difficulty -eq 'low') { 'low';   break }
        ($index -eq 0)         { 'low';   break }
        default                { 'medium' }
    }

    return [pscustomobject]@{
        model      = $model
        effort     = $effort
        index      = $index
        escalation = $escalation
        difficulty = $Difficulty
        reason     = "difficulty=$Difficulty base=$($script:ModelLadder[$baseIndex]) escalation=+$escalation"
    }
}

function Get-ModelLadder { return $script:ModelLadder }
