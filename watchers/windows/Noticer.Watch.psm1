# Noticer watcher for Windows: shared functions.
# Windows PowerShell 5.1. Reads only. Sends counts, ids and SHA256 fingerprints, never file contents.
# Verdicts come back from the Noticer intake; this code never decides PROVED or DISPROVED.

Set-StrictMode -Version 2

$script:TaskName = 'Noticer Watcher'

function Get-NoticerHome {
    return (Join-Path $env:LOCALAPPDATA 'Noticer')
}

function Get-NoticerSha256 {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
    } finally {
        $sha.Dispose()
    }
    return ('sha256:' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join ''))
}

function Get-NoticerShortId {
    # First 12 hex characters of the fingerprint: enough to tell subjects apart in a label.
    param([Parameter(Mandatory = $true)][string]$Text)
    return (Get-NoticerSha256 -Text $Text).Substring(7, 12)
}

function Get-NoticerNowUtc {
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function ConvertTo-NoticerLabel {
    # Intake labels allow letters, numbers, space and . _ - & ( ) / # : + , ' up to 80 characters.
    param([Parameter(Mandatory = $true)][string]$Text)
    $clean = [regex]::Replace($Text, "[^\p{L}\p{N} ._\-&()/#:+,']", ' ')
    $clean = [regex]::Replace($clean, '\s+', ' ').Trim()
    $clean = $clean.Replace('@', ' ')
    if ($clean.Length -gt 80) { $clean = $clean.Substring(0, 80).Trim() }
    if ($clean.Length -eq 0) { $clean = 'unnamed' }
    return $clean
}

function ConvertTo-NoticerId {
    # Intake ids allow letters, numbers and . _ : - / # up to 128 characters.
    param([Parameter(Mandatory = $true)][string]$Text)
    $clean = [regex]::Replace($Text, '[^A-Za-z0-9._:\-/#]', '-')
    if ($clean.Length -gt 128) { $clean = $clean.Substring(0, 128) }
    return $clean
}

function Get-NoticerSubjectLabel {
    # Plain name, or a fingerprint when the owner chose fingerprints only during setup.
    param(
        [Parameter(Mandatory = $true)][string]$Prefix,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Key,
        [bool]$PlainNames = $true
    )
    if ($PlainNames) { return (ConvertTo-NoticerLabel -Text ($Prefix + ' ' + $Name)) }
    return (ConvertTo-NoticerLabel -Text ($Prefix + ' ' + (Get-NoticerShortId -Text $Key)))
}

function New-NoticerObservation {
    # One check of one subject. Body is the claim sent to the intake, or $null when no evidence
    # could be read (the ledger then shows INCONCLUSIVE with the reason, and nothing is sent).
    param(
        [Parameter(Mandatory = $true)][string]$Watcher,
        [Parameter(Mandatory = $true)][string]$SubjectKey,
        [Parameter(Mandatory = $true)][string]$Label,
        [Parameter(Mandatory = $true)][string]$Claimed,
        [Parameter(Mandatory = $true)]$Facts,
        $Body = $null,
        [string]$NoEvidenceReason = ''
    )
    return [pscustomobject][ordered]@{
        watcher            = $Watcher
        subject            = (Get-NoticerSha256 -Text $SubjectKey)
        label              = $Label
        claimed            = $Claimed
        facts              = $Facts
        body               = $Body
        no_evidence_reason = $NoEvidenceReason
        observed_at        = (Get-NoticerNowUtc)
    }
}

function Read-NoticerJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Write-NoticerJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Value | ConvertTo-Json -Depth 8
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-NoticerProp {
    # Safe property read on objects from ConvertFrom-Json (StrictMode friendly).
    param($Object, [Parameter(Mandatory = $true)][string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

# ---------------------------------------------------------------- discovery (read only)

function Get-NoticerFixedDrives {
    $out = @()
    foreach ($d in @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {
        if (-not $d.Size) { continue }
        $out += [pscustomobject][ordered]@{
            drive    = ($d.DeviceID -replace ':', '')
            size_gb  = [math]::Round($d.Size / 1GB, 1)
            free_gb  = [math]::Round($d.FreeSpace / 1GB, 1)
            free_pct = [math]::Round(100 * $d.FreeSpace / $d.Size, 1)
        }
    }
    return $out
}

function Get-NoticerUserTasks {
    # Scheduled tasks outside Microsoft's own folder, minus this watcher's own task.
    $out = @()
    foreach ($t in @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })) {
        if ($t.TaskName -eq $script:TaskName -and $t.TaskPath -eq '\') { continue }
        $out += [pscustomobject][ordered]@{
            path     = ($t.TaskPath + $t.TaskName)
            name     = $t.TaskName
            disabled = ([string]$t.State -eq 'Disabled')
        }
    }
    return $out
}

function Find-NoticerGitRepos {
    # Folders holding a .git folder, up to 4 levels under the user profile.
    # Skips noticer-kernel, node_modules, AppData and linked folders. Never opens files.
    param([string]$Root = $env:USERPROFILE, [int]$MaxDepth = 4)
    $skip = @('noticer-kernel', 'node_modules', 'AppData')
    $found = New-Object System.Collections.Generic.List[string]
    $queue = New-Object System.Collections.Generic.Queue[object]
    $queue.Enqueue(@($Root, 1))
    while ($queue.Count -gt 0) {
        $item = $queue.Dequeue()
        $dir = [string]$item[0]
        $depth = [int]$item[1]
        if ($depth -gt $MaxDepth) { continue }
        $children = @()
        try { $children = @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction Stop) } catch { continue }
        foreach ($c in $children) {
            if ($skip -contains $c.Name) { continue }
            if ($c.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($c.Name -eq '.git') { $found.Add($dir); continue }
            $queue.Enqueue(@($c.FullName, ($depth + 1)))
        }
    }
    return @($found | Sort-Object -Unique)
}

# ---------------------------------------------------------------- git (read only)

function Invoke-NoticerGit {
    # Runs git read only, no prompts, no optional locks. Returns @{ ok; out }.
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string[]]$GitArgs
    )
    $oldPrompt = $env:GIT_TERMINAL_PROMPT
    $oldGcm = $env:GCM_INTERACTIVE
    $oldPref = $ErrorActionPreference
    $env:GIT_TERMINAL_PROMPT = '0'
    $env:GCM_INTERACTIVE = 'never'
    $ErrorActionPreference = 'Continue'
    try {
        $all = @('--no-optional-locks', '-c', 'credential.interactive=false', '-C', $Repo) + $GitArgs
        $out = & git @all 2>$null
        $code = $LASTEXITCODE
    } finally {
        $env:GIT_TERMINAL_PROMPT = $oldPrompt
        $env:GCM_INTERACTIVE = $oldGcm
        $ErrorActionPreference = $oldPref
    }
    $text = ''
    if ($null -ne $out) { $text = ((@($out) | ForEach-Object { [string]$_ }) -join "`n").Trim() }
    return @{ ok = ($code -eq 0); out = $text }
}

# ---------------------------------------------------------------- config, state, key

function Get-NoticerConfigPath { return (Join-Path (Get-NoticerHome) 'config.json') }
function Get-NoticerStatePath { return (Join-Path (Get-NoticerHome) 'state.json') }
function Get-NoticerLedgerPath { return (Join-Path (Get-NoticerHome) 'ledger.jsonl') }
function Get-NoticerLedgerHtmlPath { return (Join-Path (Get-NoticerHome) 'ledger.html') }
function Get-NoticerLogPath { return (Join-Path (Get-NoticerHome) 'watcher.log') }

function Get-NoticerApiKey {
    # The key is stored with Windows DPAPI: only this Windows user on this PC can read it back.
    param([Parameter(Mandatory = $true)][string]$Protected)
    $secure = ConvertTo-SecureString -String $Protected
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Write-NoticerLog {
    param([Parameter(Mandatory = $true)][string]$Message)
    $path = Get-NoticerLogPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 1MB)) {
        Move-Item -LiteralPath $path -Destination ($path + '.old') -Force
    }
    $line = (Get-NoticerNowUtc) + ' ' + $Message
    [System.IO.File]::AppendAllText($path, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- intake

function Send-NoticerClaim {
    # POST one claim to the intake. Returns @{ ok; status; data; error }.
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$ApiKey,
        [Parameter(Mandatory = $true)]$Body
    )
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $json = $Body | ConvertTo-Json -Depth 4 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $Url -Body $bytes -ContentType 'application/json; charset=utf-8' -Headers @{ Authorization = ('Bearer ' + $ApiKey) } -TimeoutSec 30 -ErrorAction Stop
        return @{ ok = $true; status = 200; data = $resp; error = '' }
    } catch {
        $status = 0
        $message = $_.Exception.Message
        $webResp = $null
        if ($_.Exception -is [System.Net.WebException]) { $webResp = $_.Exception.Response }
        if ($null -ne $webResp) {
            try { $status = [int]$webResp.StatusCode } catch { $status = 0 }
            try {
                $reader = New-Object System.IO.StreamReader($webResp.GetResponseStream())
                $text = $reader.ReadToEnd()
                $reader.Dispose()
                $parsed = $text | ConvertFrom-Json
                $err = Get-NoticerProp -Object $parsed -Name 'error'
                if ($err) { $message = [string]$err }
            } catch { }
        }
        return @{ ok = $false; status = $status; data = $null; error = $message }
    }
}

# ---------------------------------------------------------------- ledger

function Add-NoticerLedgerRow {
    param([Parameter(Mandatory = $true)]$Row)
    $path = Get-NoticerLedgerPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $line = $Row | ConvertTo-Json -Depth 6 -Compress
    [System.IO.File]::AppendAllText($path, $line + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

function Get-NoticerLedgerRows {
    param([int]$Last = 500)
    $path = Get-NoticerLedgerPath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    $lines = @([System.IO.File]::ReadAllLines($path, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -gt $Last) { $lines = $lines[($lines.Count - $Last)..($lines.Count - 1)] }
    $rows = @()
    foreach ($l in $lines) {
        try { $rows += ($l | ConvertFrom-Json) } catch { }
    }
    return $rows
}

function ConvertTo-NoticerHtml {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { return '' }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Format-NoticerFacts {
    param($Facts)
    if ($null -eq $Facts) { return '' }
    $parts = @()
    foreach ($p in $Facts.PSObject.Properties) {
        $parts += ($p.Name + ': ' + [string]$p.Value)
    }
    return ($parts -join ', ')
}

function Write-NoticerLedgerHtml {
    # A plain local page, newest first, color plus the word for every row. Refreshes every minute.
    $rows = @(Get-NoticerLedgerRows -Last 500)
    [array]::Reverse($rows)
    $counts = @{ PROVED = 0; DISPROVED = 0; INCONCLUSIVE = 0 }
    $body = New-Object System.Text.StringBuilder
    foreach ($r in $rows) {
        $verdict = [string](Get-NoticerProp -Object $r -Name 'verdict' -Default 'INCONCLUSIVE')
        if (-not $counts.ContainsKey($verdict)) { $verdict = 'INCONCLUSIVE' }
        $counts[$verdict] = $counts[$verdict] + 1
        $cls = $verdict.ToLowerInvariant()
        $when = [string](Get-NoticerProp -Object $r -Name 'observed_at' -Default '')
        $local = $when
        try { $local = ([DateTime]::Parse($when).ToLocalTime()).ToString('ddd MMM d, h:mm tt') } catch { }
        $note = [string](Get-NoticerProp -Object $r -Name 'note' -Default '')
        $finding = [string](Get-NoticerProp -Object $r -Name 'finding' -Default '')
        $proof = [string](Get-NoticerProp -Object $r -Name 'proof_url' -Default '')
        $record = [string](Get-NoticerProp -Object $r -Name 'record_label' -Default 'LIVE')
        $link = ''
        if ($proof -match '^https://') { $link = '<a href="' + (ConvertTo-NoticerHtml $proof) + '">Open receipt</a>' }
        $found = Format-NoticerFacts -Facts (Get-NoticerProp -Object $r -Name 'facts')
        if ($finding) { $found = $finding + ' (' + $found + ')' }
        [void]$body.Append('<li class="row ' + $cls + '">')
        [void]$body.Append('<div class="top"><span class="badge">' + $verdict + '</span><span class="when">' + (ConvertTo-NoticerHtml $local) + '</span><span class="rec">' + (ConvertTo-NoticerHtml $record) + '</span></div>')
        [void]$body.Append('<div class="what">' + (ConvertTo-NoticerHtml ([string](Get-NoticerProp -Object $r -Name 'label' -Default ''))) + '</div>')
        [void]$body.Append('<div class="said"><b>Claimed:</b> ' + (ConvertTo-NoticerHtml ([string](Get-NoticerProp -Object $r -Name 'claimed' -Default ''))) + '</div>')
        [void]$body.Append('<div class="found"><b>Found:</b> ' + (ConvertTo-NoticerHtml $found) + '</div>')
        if ($note) { [void]$body.Append('<div class="note">' + (ConvertTo-NoticerHtml $note) + '</div>') }
        if ($link) { [void]$body.Append('<div class="link">' + $link + '</div>') }
        [void]$body.Append('</li>')
    }
    if ($rows.Count -eq 0) { [void]$body.Append('<li class="empty">No checks yet.</li>') }
    $updated = (Get-Date).ToString('ddd MMM d, h:mm tt')
    $html = @"
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta http-equiv="refresh" content="60">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Noticer ledger</title>
<style>
body{font-family:Segoe UI,system-ui,sans-serif;font-size:20px;line-height:1.45;margin:0;background:#fafafa;color:#111}
header{padding:20px 24px;border-bottom:2px solid #ddd;background:#fff}
h1{font-size:28px;margin:0 0 6px}
.sum span{display:inline-block;margin-right:18px;font-weight:600}
ul{list-style:none;margin:0;padding:12px 16px}
.row{background:#fff;border:2px solid #ddd;border-left-width:12px;border-radius:8px;padding:14px 16px;margin:0 0 12px}
.proved{border-left-color:#1a7f37}.disproved{border-left-color:#c62828}.inconclusive{border-left-color:#6b6b6b}
.badge{font-weight:700;padding:2px 10px;border-radius:6px;color:#fff;margin-right:12px}
.proved .badge{background:#1a7f37}.disproved .badge{background:#c62828}.inconclusive .badge{background:#6b6b6b}
.when{color:#333;margin-right:12px}.rec{font-size:16px;color:#555;border:1px solid #bbb;border-radius:4px;padding:0 6px}
.what{font-weight:700;margin-top:6px}.note{color:#444;font-style:italic}
a{color:#0b57d0;font-weight:600}
</style></head><body>
<header><h1>Noticer ledger</h1>
<div class="sum"><span>PROVED (green): $($counts['PROVED'])</span><span>DISPROVED (red): $($counts['DISPROVED'])</span><span>INCONCLUSIVE (gray): $($counts['INCONCLUSIVE'])</span></div>
<div>Newest first. Updated $updated. This page refreshes every minute.</div></header>
<ul>
$($body.ToString())
</ul></body></html>
"@
    $path = Get-NoticerLedgerHtmlPath
    [System.IO.File]::WriteAllText($path, $html, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

Export-ModuleMember -Function *-Noticer*
