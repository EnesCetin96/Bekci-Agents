# Signal.ps1 - classifies raw `claude` CLI output into a status
Set-StrictMode -Version 2.0

function ConvertTo-WatchdogResult {
    <#
      Normalizes `claude -p --output-format json` output.
      Returns: status, text, cost, sessionId, limitResetsAt, difficultyHint, task
    #>
    param(
        [string]$RawOutput,
        [string]$RawError,
        [int]$ExitCode
    )

    $result = [pscustomobject]@{
        status         = 'unknown'   # ok | limit | context | overloaded | network | error | timeout | permission | auth
        text           = ''
        errorText      = $RawError
        cost           = 0.0
        sessionId      = $null
        limitResetsAt  = $null
        difficultyHint = 'medium'
        task           = ''
        taskStatus     = ''
        exitCode       = $ExitCode
    }

    $json = $null
    if (-not [string]::IsNullOrWhiteSpace($RawOutput)) {
        try { $json = $RawOutput | ConvertFrom-Json } catch { $json = $null }
    }

    if ($json) {
        $names = $json.PSObject.Properties.Name
        if ($names -contains 'result')          { $result.text      = [string]$json.result }
        if ($names -contains 'total_cost_usd')   { $result.cost      = [double]$json.total_cost_usd }
        if ($names -contains 'session_id')       { $result.sessionId = [string]$json.session_id }
        if ($names -contains 'subtype' -and $json.subtype -eq 'error_max_turns') {
            $result.status = 'context'
        }
    }
    if (-not $result.text) { $result.text = $RawOutput }

    $combined = "$RawOutput`n$RawError"

    # --- Authentication ---
    if ($combined -match '(?i)(failed to authenticate|oauth (session|token) expired|invalid api key|authentication_error|please run .?claude (auth|login)|not logged in)') {
        $result.status = 'auth'
        return $result
    }

    # --- Usage limit ---
    # The real CLI message looks like "You've hit your session limit -
    # resets 1:40am (Europe/Berlin)" / "...weekly limit - resets 1pm (...)".
    # Match both the epoch form and the "resets at ..." form.
    if ($combined -match "(?i)(usage limit reached|rate[_ ]?limit|limit will reset|out of (weekly|session) (usage|limit)|hit (your |a )?(session|weekly) limit|429)") {
        $result.status = 'limit'
        # "Claude usage limit reached|1735689600" form
        if ($combined -match 'limit reached\D{0,20}(\d{10})') {
            $result.limitResetsAt = [DateTimeOffset]::FromUnixTimeSeconds([int64]$Matches[1]).LocalDateTime
        # "resets 1:40am (Europe/Berlin)" / "resets 1pm" / "resets at 1:40am" - "at/on" is optional
        } elseif ($combined -match '(?i)resets?\s+(?:at\s+|on\s+)?([0-9]{1,2}(?::[0-9]{2})?\s*(?:am|pm))') {
            try {
                $h = [datetime]::Parse($Matches[1])
                if ($h -lt (Get-Date)) { $h = $h.AddDays(1) }
                $result.limitResetsAt = $h
            } catch { }
        }
        return $result
    }

    # --- Context / conversation too long ---
    if ($combined -match '(?i)(prompt is too long|context (window|length) (exceeded|limit)|conversation is too long|too many tokens|context_length_exceeded|maximum context)') {
        $result.status = 'context'
        return $result
    }

    # --- Network / DNS outage (transient; NOT the task's fault) ---
    if ($combined -match "(?i)(ENOTFOUND|EAI_AGAIN|ENETUNREACH|EHOSTUNREACH|ECONNREFUSED|getaddrinfo|can.?t reach the api server|network is unreachable|dns)") {
        $result.status = 'network'
        return $result
    }

    # --- Transient overload ---
    if ($combined -match '(?i)(overloaded|529|503|502|internal server error|ECONNRESET|ETIMEDOUT|socket hang up|fetch failed)') {
        $result.status = 'overloaded'
        return $result
    }

    # --- Waiting for permission/approval ---
    if ($combined -match '(?i)(requires (permission|approval)|permission denied by user|was not granted permission|awaiting (your )?approval)') {
        $result.status = 'permission'
        return $result
    }

    if ($json -and ($json.PSObject.Properties.Name -contains 'is_error') -and $json.is_error) {
        if ($result.status -eq 'unknown') { $result.status = 'error' }
    } elseif ($ExitCode -ne 0) {
        if ($result.status -eq 'unknown') { $result.status = 'error' }
    } elseif ($result.status -eq 'unknown') {
        $result.status = 'ok'
    }

    # --- Structured status line reported by the agent itself ---
    if ($result.text -match 'WATCHDOG_STATUS:\s*(\{.*?\})\s*(?:\r?\n|$)') {
        try {
            $d = $Matches[1] | ConvertFrom-Json
            $names2 = $d.PSObject.Properties.Name
            if ($names2 -contains 'nextDifficulty' -and $d.nextDifficulty) { $result.difficultyHint = [string]$d.nextDifficulty }
            if ($names2 -contains 'task')   { $result.task = [string]$d.task }
            if ($names2 -contains 'status') { $result.taskStatus = [string]$d.status }
        } catch { }
    }

    return $result
}

function Get-LimitWaitSeconds {
    param([datetime]$LimitResetsAt, [int]$DefaultMinutes = 30)
    if (-not $LimitResetsAt) { return ($DefaultMinutes * 60) }
    $diff = ($LimitResetsAt - (Get-Date)).TotalSeconds + 90
    if ($diff -lt 60)      { return 60 }
    if ($diff -gt 6*3600)  { return 6*3600 }
    return [int]$diff
}
