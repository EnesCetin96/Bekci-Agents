# Prompt.ps1 - turn prompt generation
Set-StrictMode -Version 2.0

function Get-TemplateText {
    param([string]$ToolPath, [string]$Name)
    $p = Join-Path (Join-Path $ToolPath 'templates') $Name
    return (Get-Content -Path $p -Raw -Encoding UTF8)
}

function Get-AnswersSection {
    param($Answers)
    if (-not $Answers -or $Answers.Count -eq 0) { return '' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('## Answers from the user (PRIORITY)')
    [void]$sb.AppendLine('The questions below have been answered by the user. Apply these FIRST this')
    [void]$sb.AppendLine('turn, finish the parked tasks, then return to the normal queue.')
    [void]$sb.AppendLine('')
    foreach ($a in $Answers) {
        [void]$sb.AppendLine("- **$($a.id)** (task: $($a.task))")
        [void]$sb.AppendLine("  - Question: $($a.question)")
        [void]$sb.AppendLine("  - ANSWER: $($a.answer)")
    }
    [void]$sb.AppendLine('')
    return $sb.ToString()
}

function Get-HandoffSection {
    param([string]$ProjectPath)
    $p = Get-HandoffFile $ProjectPath
    if (-not (Test-Path $p)) { return '' }
    $content = Get-Content -Path $p -Raw -Encoding UTF8
    return @"
## Handoff note from the previous session
The previous session closed because it hit the context limit. Same project,
same work. Use the note below as ground truth - don't redo finished work,
pick up exactly where it left off.

$content
"@
}

function New-OpeningPrompt {
    param(
        [string]$ToolPath, [string]$ProjectName, [string]$ProjectPath,
        [string]$TaskFile, [string]$FirstTask, $Answers, [int]$QuestionNo = 1
    )
    $s = Get-TemplateText $ToolPath 'session-start.md'
    $s = $s.Replace('{{PROJECT_NAME}}', $ProjectName)
    $s = $s.Replace('{{PROJECT_PATH}}', $ProjectPath)
    $s = $s.Replace('{{TASK_FILE}}', $TaskFile)
    $s = $s.Replace('{{QUESTION_NO}}', ('{0:0000}' -f $QuestionNo))
    $s = $s.Replace('{{DATE}}', (Get-Date -Format 'yyyy-MM-dd HH:mm'))
    $s = $s.Replace('{{HANDOFF_SECTION}}', (Get-HandoffSection $ProjectPath))
    $s = $s.Replace('{{ANSWERS_SECTION}}', (Get-AnswersSection $Answers))
    $s = $s.Replace('{{FIRST_TASK}}', $FirstTask)
    return $s
}

function New-ContinuePrompt {
    param(
        [string]$ToolPath, [string]$TaskFile, [string]$PreviousSummary,
        $Answers, [string]$Warning = ''
    )
    $s = Get-TemplateText $ToolPath 'turn-continue.md'
    $s = $s.Replace('{{TASK_FILE}}', $TaskFile)
    $s = $s.Replace('{{PREVIOUS_SUMMARY}}', $PreviousSummary)
    $s = $s.Replace('{{ANSWERS_SECTION}}', (Get-AnswersSection $Answers))
    $s = $s.Replace('{{WARNING_SECTION}}', $Warning)
    return $s
}

function Get-StallWarning {
    param([int]$StalledCount, [int]$ErrorCount, [string]$Model)
    if ($StalledCount -lt 1 -and $ErrorCount -lt 1) { return '' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('## HEADS UP - a stall was detected')
    if ($StalledCount -ge 1) {
        [void]$sb.AppendLine("No file in the project changed for the last $StalledCount turn(s). Enough")
        [void]$sb.AppendLine('analysis - make a concrete file change this turn.')
    }
    if ($ErrorCount -ge 1) {
        [void]$sb.AppendLine("The last $ErrorCount turn(s) ended in an error. Don't keep insisting on the")
        [void]$sb.AppendLine('same approach: shrink the problem, drop to the simplest thing that works,')
        [void]$sb.AppendLine('split the task if needed.')
    }
    [void]$sb.AppendLine("The model for this turn was escalated to **$Model**.")
    [void]$sb.AppendLine('If you still can not solve it, park the task and move to the next one.')
    return $sb.ToString()
}
