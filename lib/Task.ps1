# Task.ps1 - task list reading, sequential selection, parked questions
Set-StrictMode -Version 2.0

$script:AnswerPlaceholder = '(write your answer here)'
$script:TaskPlaceholder = 'Write your first task here'

function Test-PlaceholderTask {
    param([string]$Text)
    if (-not $Text) { return $false }
    return ($Text.Trim() -eq $script:TaskPlaceholder)
}

function Find-TaskFile {
    param([string]$ProjectPath, [string]$Preferred = $null)
    if ($Preferred) {
        $t = if ([System.IO.Path]::IsPathRooted($Preferred)) { $Preferred } else { Join-Path $ProjectPath $Preferred }
        if (Test-Path $t) { return $t }
    }
    $candidates = @('TASKS.md','TODO.md','TASKS.md','tasks.md','docs/TASKS.md','.watchdog/TASKS.md')
    foreach ($c in $candidates) {
        $p = Join-Path $ProjectPath $c
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Get-TaskList {
    <# Returns: order, lineNo, mark(' '|'x'|'~'), text, raw #>
    param([string]$TaskFile)
    $list = @()
    if (-not $TaskFile -or -not (Test-Path $TaskFile)) { return $list }
    $lines = @(Get-Content -Path $TaskFile -Encoding UTF8)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $s = $lines[$i]
        if ($s -match '^\s*(?:[-*+]|\d+[.)])\s*\[([ xX~\-!])\]\s*(.+)$') {
            $list += [pscustomobject]@{
                order  = $list.Count + 1
                lineNo = $i
                mark   = $Matches[1].ToLowerInvariant()
                text   = $Matches[2].Trim()
                raw    = [string]$s
            }
        }
    }
    return $list
}

function Get-NextTask {
    <# Sequential: the first unmarked ([ ]) task. Parked ([~]) and done ([x]) are skipped. #>
    param([string]$TaskFile)
    $list = @(Get-TaskList $TaskFile)
    foreach ($t in $list) {
        if ($t.mark -eq ' ') { return $t }
    }
    return $null
}

function Get-TaskSummary {
    param([string]$TaskFile)
    $list = @(Get-TaskList $TaskFile)
    $done   = @($list | Where-Object { $_.mark -eq 'x' }).Count
    $parked = @($list | Where-Object { $_.mark -eq '~' }).Count
    $open   = @($list | Where-Object { $_.mark -eq ' ' }).Count
    return [pscustomobject]@{ total = $list.Count; done = $done; parked = $parked; open = $open }
}

# ---------------- Questions ----------------

function Get-QuestionsFile {
    param([string]$ProjectPath)
    Join-Path (Join-Path $ProjectPath '.watchdog') 'QUESTIONS.md'
}

function Get-Questions {
    <# Block format:
       ## Q-0001 | 2026-08-27 14:22 | task: <task text>
       **Question:** ...
       **ANSWER:** ...
       **STATUS:** waiting | answered | applied
    #>
    param([string]$ProjectPath)
    $path = Get-QuestionsFile $ProjectPath
    if (-not (Test-Path $path)) { return @() }
    $raw = Get-Content -Path $path -Raw -Encoding UTF8
    $blocks = @([regex]::Split($raw, '(?m)^(?=##\s+Q-)') | Where-Object { $_ -match '^##\s+Q-' })
    $result = @()
    foreach ($b in $blocks) {
        $id = ''; $task = ''; $question = ''; $answer = ''; $status = 'waiting'
        if ($b -match '(?m)^##\s+(Q-\d+)\s*\|\s*([^|]*)\|\s*task:\s*(.*)$') {
            $id = $Matches[1]; $task = $Matches[3].Trim()
        } elseif ($b -match '(?m)^##\s+(Q-\d+)') { $id = $Matches[1] }
        if ($b -match '(?ms)\*\*Question:\*\*\s*(.*?)(?=\r?\n\*\*|\z)')  { $question = $Matches[1].Trim() }
        # [ \t]* only eats spaces on the SAME line; the line break is left to
        # the (?ms) lookahead. A plain \s* would also swallow the line break,
        # so if ANSWER is immediately followed by **STATUS:** the lookahead
        # never sees the boundary and greedily captures the STATUS line too.
        if ($b -match '(?ms)\*\*ANSWER:\*\*[ \t]*(.*?)(?=\r?\n\*\*|\z)')  { $answer = $Matches[1].Trim() }
        if ($b -match '(?m)\*\*STATUS:\*\*\s*(\S+)')                    { $status = $Matches[1].Trim() }
        $answered = ($answer -and $answer -ne $script:AnswerPlaceholder -and $answer.Length -gt 1)
        $result += [pscustomobject]@{
            id = $id; task = $task; question = $question; answer = $answer
            status = $status; answered = $answered; block = $b
        }
    }
    return $result
}

function Get-PendingQuestions {
    param([string]$ProjectPath)
    @(Get-Questions $ProjectPath | Where-Object { $_.status -ne 'applied' -and -not $_.answered })
}

function Get-AnsweredQuestions {
    param([string]$ProjectPath)
    @(Get-Questions $ProjectPath | Where-Object { $_.status -ne 'applied' -and $_.answered })
}

function Set-QuestionApplied {
    param([string]$ProjectPath, [string]$QuestionId)
    $path = Get-QuestionsFile $ProjectPath
    if (-not (Test-Path $path)) { return }
    $raw = Get-Content -Path $path -Raw -Encoding UTF8
    $blocks = @([regex]::Split($raw, '(?m)^(?=##\s+Q-)'))
    $updated = @()
    foreach ($b in $blocks) {
        if ($b -match [regex]::Escape($QuestionId)) {
            if ($b -match '(?m)\*\*STATUS:\*\*\s*\S+') {
                $b = [regex]::Replace($b, '(?m)(\*\*STATUS:\*\*\s*)\S+', '${1}applied')
            } else {
                $b = $b.TrimEnd() + "`n**STATUS:** applied`n"
            }
        }
        $updated += $b
    }
    Write-Utf8File -Path $path -Content ($updated -join '')
}

function Initialize-QuestionsFile {
    param([string]$ProjectPath)
    $path = Get-QuestionsFile $ProjectPath
    if (-not (Test-Path $path)) {
        $header = @"
# Pending Questions

When the watchdog agent needs your decision to keep going, it adds a block
here and marks that task ``- [~]`` (parked) in TASKS.md, then **keeps working
on other tasks**. Once you fill in the ``**ANSWER:**`` line, the watchdog
carries the answer into the relevant session on its next turn, flips the task
back to ``- [ ]``, and picks up where it left off.

---
"@
        Write-Utf8File -Path $path -Content $header
    }
    return $path
}

function Set-TaskMark {
    param([string]$TaskFile, [int]$LineNo, [string]$NewMark)
    if (-not (Test-Path $TaskFile)) { return }
    $lines = @(Get-Content -Path $TaskFile -Encoding UTF8)
    if ($LineNo -lt 0 -or $LineNo -ge $lines.Count) { return }
    $lines[$LineNo] = [regex]::Replace($lines[$LineNo], '\[([ xX~\-!])\]', "[$NewMark]", 1)
    Write-Utf8File -Path $TaskFile -Content (($lines -join "`r`n") + "`r`n")
}

function Restore-ParkedTask {
    <# Flips a now-answered task's [~] back to [ ]. #>
    param([string]$TaskFile, [string]$TaskText)
    if (-not $TaskFile -or -not $TaskText) { return $false }
    $list = @(Get-TaskList $TaskFile)
    foreach ($t in $list) {
        if ($t.mark -eq '~' -and ($t.text -like "*$TaskText*" -or $TaskText -like "*$($t.text)*")) {
            Set-TaskMark -TaskFile $TaskFile -LineNo $t.lineNo -NewMark ' '
            return $true
        }
    }
    return $false
}
