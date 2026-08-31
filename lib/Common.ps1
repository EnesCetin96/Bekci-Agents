# Common.ps1 - shared helpers (ASCII-only: PowerShell 5.1 misreads BOM-less UTF-8 as ANSI)
Set-StrictMode -Version 2.0

function Get-WatchdogRoot {
    param([string]$ProjectPath)
    Join-Path $ProjectPath '.watchdog'
}

function Initialize-WatchdogRoot {
    param([string]$ProjectPath)
    $root = Get-WatchdogRoot $ProjectPath
    foreach ($d in @($root, (Join-Path $root 'log'))) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    return $root
}

function Write-WatchdogLog {
    param(
        [string]$ProjectPath,
        [string]$Message,
        [ValidateSet('INFO','WARN','ERROR','EVENT')][string]$Level = 'INFO'
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$stamp] [$Level] $Message"
    Write-Host $line
    if ($ProjectPath) {
        $root = Initialize-WatchdogRoot $ProjectPath
        Add-Content -Path (Join-Path $root 'watchdog.log') -Value $line -Encoding UTF8
    }
}

# PowerShell 5.1's Out-File -Encoding utf8 adds a BOM; this helper avoids
# writing a BOM into markdown/source files.
function Write-Utf8File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $encoding)
}

function Read-JsonFile {
    param([string]$Path, $Default = $null)
    if (-not (Test-Path $Path)) { return $Default }
    try {
        $raw = Get-Content -Path $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
        return ($raw | ConvertFrom-Json)
    } catch {
        Write-Host "Could not read JSON: $Path -> $($_.Exception.Message)"
        return $Default
    }
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Write-Utf8File -Path $Path -Content ($Object | ConvertTo-Json -Depth 12)
}

function Get-WatchdogState {
    param([string]$ProjectPath)
    $path = Join-Path (Get-WatchdogRoot $ProjectPath) 'state.json'
    $s = Read-JsonFile $path $null
    if ($null -eq $s) {
        $s = [pscustomobject]@{
            sessionId      = $null
            turn           = 0
            totalTurns     = 0
            sessionCount   = 0
            lastModel      = 'sonnet'
            lastEffort     = 'medium'
            lastTask       = ''
            errorCount     = 0
            stalledCount   = 0
            cost           = 0.0
            status         = 'active'
            difficultyHint = 'medium'
            updatedAt      = (Get-Date).ToString('o')
            dailyCost      = 0.0
            dailyDate      = (Get-Date).ToString('yyyy-MM-dd')
            startTime      = $null
        }
    }
    # Older state files may be missing these fields - add them with defaults.
    foreach ($field in @('dailyCost','dailyDate','startTime')) {
        if (-not (Get-Member -InputObject $s -Name $field -MemberType NoteProperty)) {
            $default = $null
            if ($field -eq 'dailyCost') { $default = 0.0 }
            if ($field -eq 'dailyDate') { $default = (Get-Date).ToString('yyyy-MM-dd') }
            Add-Member -InputObject $s -MemberType NoteProperty -Name $field -Value $default
        }
    }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if ($s.dailyDate -ne $today) { $s.dailyDate = $today; $s.dailyCost = 0.0 }
    return $s
}

function Save-WatchdogState {
    param([string]$ProjectPath, $State)
    $State.updatedAt = (Get-Date).ToString('o')
    Write-JsonFile (Join-Path (Initialize-WatchdogRoot $ProjectPath) 'state.json') $State
}

# Repo fingerprint: a cheap way to detect a stalled turn (nothing changed).
function Get-RepoSignature {
    param([string]$ProjectPath)
    try {
        $exclude = '[\\/](\.git|\.watchdog|node_modules|dist|build|target|__pycache__|\.venv|venv|\.next|out' +
                   '|Library|Temp|Logs|obj|bin|UserSettings|\.cache)[\\/]'
        $files = Get-ChildItem -Path $ProjectPath -Recurse -File -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch $exclude }
        $count = 0; $size = [int64]0; $latest = [datetime]'1970-01-01'
        foreach ($f in $files) {
            $count++
            $size += $f.Length
            if ($f.LastWriteTimeUtc -gt $latest) { $latest = $f.LastWriteTimeUtc }
        }
        return "$count|$size|$($latest.ToString('o'))"
    } catch {
        return "no-signature|$((Get-Date).Ticks)"
    }
}

function Test-StopFlag {
    param([string]$ProjectPath, [string]$ToolPath)
    if (Test-Path (Join-Path $ProjectPath 'STOP.txt')) { return $true }
    if ($ToolPath -and (Test-Path (Join-Path $ToolPath 'STOP.txt'))) { return $true }
    return $false
}

# Per-project work window (e.g. "22:00" - "07:00"). If start > end it's treated
# as a window that crosses midnight (like 22:00-07:00). If either is empty/unset
# there's no restriction (backward compatible default: always allowed).
function Test-WithinWorkWindow {
    param([string]$Start, [string]$End, [datetime]$Now = (Get-Date))
    if (-not $Start -or -not $End) { return $true }
    try {
        $b = [datetime]::ParseExact($Start, 'HH:mm', $null)
        $e = [datetime]::ParseExact($End, 'HH:mm', $null)
    } catch {
        return $true  # unrecognized format - don't restrict, avoid silent surprises
    }
    $nowTime = [datetime]::ParseExact($Now.ToString('HH:mm'), 'HH:mm', $null)
    if ($b -le $e) {
        # window within the same day, e.g. 09:00-17:00
        return ($nowTime -ge $b -and $nowTime -lt $e)
    } else {
        # window crossing midnight, e.g. 22:00-07:00
        return ($nowTime -ge $b -or $nowTime -lt $e)
    }
}

function Test-DoneFlag {
    param([string]$ProjectPath)
    $root = Get-WatchdogRoot $ProjectPath
    return ((Test-Path (Join-Path $root 'DONE.txt')) -or (Test-Path (Join-Path $ProjectPath 'DONE.txt')))
}
