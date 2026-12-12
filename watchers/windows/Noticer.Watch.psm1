# Noticer watcher for Windows: shared functions.
# Windows PowerShell 5.1. Reads only. Sends counts, ids and SHA256 fingerprints, never file contents.
# Verdicts come back from the Noticer intake; this code never decides PROVED or DISPROVED.

Set-StrictMode -Version 2

$script:TaskName = 'Noticer Watcher'

function Get-NoticerHome {
    # %USERPROFILE%\Noticer, not AppData: an app installed as a Windows package (MSIX) that
    # writes to AppData has its writes redirected into its own private copy, which Task
    # Scheduler never sees. The user profile folder itself is not redirected.
    return (Join-Path $env:USERPROFILE 'Noticer')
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

$script:NoticerSalt = ''

function Set-NoticerSalt {
    # Random per-install secret from config.json. Fingerprints sent to the intake use it, so a
    # fingerprint cannot be matched to a path by guessing common folder names.
    param([AllowEmptyString()][string]$Salt)
    $script:NoticerSalt = [string]$Salt
}

function New-NoticerSalt {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-NoticerShortId {
    # First 12 hex characters of the fingerprint: enough to tell subjects apart in a label.
    # With a salt (after setup) this is an HMAC-SHA256, otherwise a plain SHA-256.
    param([Parameter(Mandatory = $true)][string]$Text)
    if (-not $script:NoticerSalt) { return (Get-NoticerSha256 -Text $Text).Substring(7, 12) }
    $hmac = New-Object System.Security.Cryptography.HMACSHA256
    $hmac.Key = [System.Text.Encoding]::UTF8.GetBytes($script:NoticerSalt)
    try { $bytes = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) } finally { $hmac.Dispose() }
    return ((($bytes | ForEach-Object { $_.ToString('x2') }) -join '')).Substring(0, 12)
}

function Remove-NoticerPrivateBits {
    # Takes Windows account ids (S-1-5-...), GUIDs and the Windows user name out of a name.
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    $t = [regex]::Replace($Text, 'S-1-\d+(-\d+)+', ' ')
    $t = [regex]::Replace($t, '\{?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}?', ' ')
    if ($env:USERNAME -and $env:USERNAME.Length -ge 3) {
        $t = [regex]::Replace($t, '(?<![\p{L}\p{N}])' + [regex]::Escape($env:USERNAME) + '(?![\p{L}\p{N}])', ' ', 'IgnoreCase')
    }
    return $t
}

function Get-NoticerNowUtc {
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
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
    if ($PlainNames) { return (ConvertTo-NoticerLabel -Text ($Prefix + ' ' + (Remove-NoticerPrivateBits -Text $Name))) }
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
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$SetAsideIfBad)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try {
        return ($raw | ConvertFrom-Json)
    } catch {
        # A damaged file is kept aside as .bad so the next run starts clean instead of failing forever.
        if ($SetAsideIfBad) { Move-Item -LiteralPath $Path -Destination ($Path + '.bad') -Force -ErrorAction SilentlyContinue; return $null }
        throw
    }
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
    Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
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

$script:NoticerGitExe = $null
$script:NoticerOwnSsh = $null

function Get-NoticerGitExe {
    # Finds git.exe once. Returns $null when git is not installed or not on PATH.
    if ($null -eq $script:NoticerGitExe) {
        $cmd = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $script:NoticerGitExe = $cmd.Source } else { $script:NoticerGitExe = '' }
    }
    if ($script:NoticerGitExe) { return $script:NoticerGitExe }
    return $null
}

function ConvertTo-NoticerArg {
    # Quote one command line argument the way Windows programs read it.
    param([string]$Value)
    if ($Value -notmatch '[\s"]' -and $Value.Length -gt 0) { return $Value }
    $v = $Value -replace '(\\*)"', '$1$1\"'
    $v = $v -replace '(\\+)$', '$1$1'
    return '"' + $v + '"'
}

function Invoke-NoticerGit {
    # Runs git read only: no prompts (HTTPS or SSH), no optional locks, killed after TimeoutSec.
    # Returns @{ ok; out }.
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string[]]$GitArgs,
        [int]$TimeoutSec = 60
    )
    $exe = Get-NoticerGitExe
    if ($null -eq $exe) { return @{ ok = $false; out = 'git not found' } }
    $all = @('--no-optional-locks', '-c', 'credential.interactive=false', '-c', 'http.lowSpeedLimit=1', '-c', 'http.lowSpeedTime=30', '-C', $Repo) + $GitArgs
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = (($all | ForEach-Object { ConvertTo-NoticerArg -Value ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $psi.EnvironmentVariables['GCM_INTERACTIVE'] = 'never'
    if ($null -eq $script:NoticerOwnSsh) {
        # Respect the owner's own SSH setup (GIT_SSH, core.sshCommand, PuTTY, Windows OpenSSH).
        $configured = ''
        try { $configured = [string](& $exe config --get core.sshCommand 2>$null) } catch { }
        $script:NoticerOwnSsh = [bool]($env:GIT_SSH -or $env:GIT_SSH_COMMAND -or $configured)
    }
    if (-not $script:NoticerOwnSsh) {
        $psi.EnvironmentVariables['GIT_SSH_COMMAND'] = 'ssh -o BatchMode=yes -o ConnectTimeout=15'
    }
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $proc.StandardInput.Close()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch { }
            return @{ ok = $false; out = 'git timed out' }
        }
        $proc.WaitForExit()
        $text = ([string]$outTask.Result).Trim()
        [void]$errTask.Result
        return @{ ok = ($proc.ExitCode -eq 0); out = $text }
    } catch {
        return @{ ok = $false; out = 'git could not start' }
    } finally {
        $proc.Dispose()
    }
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

function Copy-NoticerProgramFiles {
    # Copies the watcher scripts (never settings, state, ledger or the key) from Source to
    # Destination, then checks every file arrived with the same size. Throws if any did not.
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )
    $files = @('Noticer.Watch.psm1', 'run.ps1', 'uninstall.ps1', 'README.md', 'NoticerLauncher.cs')
    $srcWatchers = Join-Path $Source 'watchers'
    if (-not (Test-Path -LiteralPath $srcWatchers -PathType Container)) { throw ('The watchers folder is missing next to setup.ps1: ' + $srcWatchers) }
    foreach ($f in @(Get-ChildItem -LiteralPath $srcWatchers -File | Where-Object { $_.Extension -eq '.ps1' -or $_.Extension -eq '.json' })) {
        $files += ('watchers\' + $f.Name)
    }
    New-Item -ItemType Directory -Path (Join-Path $Destination 'watchers') -Force | Out-Null
    $missing = @()
    foreach ($rel in $files) {
        $from = Join-Path $Source $rel
        $to = Join-Path $Destination $rel
        Copy-Item -LiteralPath $from -Destination $to -Force -ErrorAction Stop
        if (-not (Test-Path -LiteralPath $to -PathType Leaf) -or (Get-Item -LiteralPath $to).Length -ne (Get-Item -LiteralPath $from).Length) { $missing += $rel }
    }
    if ($missing.Count -gt 0) { throw ('These files did not copy: ' + ($missing -join ', ')) }
    return $files
}

function New-NoticerRunAction {
    # The scheduled task's action. Three ways, tried in this order, each tested first: it must
    # hand back the exit code of what it ran (7 in the test), or it is not used.
    #   1) NoticerLauncher.exe, built here from NoticerLauncher.cs with the C# compiler that
    #      ships with Windows. It has no window and starts PowerShell with no window: silent.
    #   2) conhost --headless, where this Windows supports it: silent.
    #   3) PowerShell with a hidden window: works everywhere, but may flash for a moment.
    param([Parameter(Mandatory = $true)][string]$InstallDir)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psArgs = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + (Join-Path $InstallDir 'run.ps1') + '"'

    $launcherNote = ''
    $src = Join-Path $InstallDir 'NoticerLauncher.cs'
    $exe = Join-Path $InstallDir 'NoticerLauncher.exe'
    if (Test-Path -LiteralPath $src) {
        try {
            if (Test-Path -LiteralPath $exe) { Remove-Item -LiteralPath $exe -Force }
            Add-Type -TypeDefinition ([System.IO.File]::ReadAllText($src)) -Language CSharp -OutputAssembly $exe -OutputType WindowsApplication -ErrorAction Stop
            $p = Start-Process -FilePath $exe -ArgumentList '--selftest' -PassThru
            if ($p.WaitForExit(20000)) {
                if ($p.ExitCode -eq 7) {
                    $action = New-ScheduledTaskAction -Execute $exe -WorkingDirectory $InstallDir
                    return @{ action = $action; how = 'NoticerLauncher.exe, no window' }
                }
                $launcherNote = ' (the launcher test gave ' + $p.ExitCode + ', not 7)'
            } else {
                try { $p.Kill() } catch { }
                $launcherNote = ' (the launcher test did not finish)'
            }
        } catch {
            $launcherNote = ' (the launcher could not be built or started: ' + $_.Exception.Message + ')'
        }
    }

    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $headless = $false
    if (Test-Path -LiteralPath $conhost) {
        try {
            $p = Start-Process -FilePath $conhost -ArgumentList ('--headless "' + $ps + '" -NoProfile -NonInteractive -Command exit 7') -WindowStyle Hidden -PassThru
            if ($p.WaitForExit(20000)) { $headless = ($p.ExitCode -eq 7) } else { try { $p.Kill() } catch { } }
        } catch { $headless = $false }
    }
    if ($headless) {
        $action = New-ScheduledTaskAction -Execute $conhost -Argument ('--headless "' + $ps + '" ' + $psArgs) -WorkingDirectory $InstallDir
        return @{ action = $action; how = 'conhost --headless, no window' + $launcherNote }
    }
    $action = New-ScheduledTaskAction -Execute $ps -Argument $psArgs -WorkingDirectory $InstallDir
    return @{ action = $action; how = 'PowerShell with a hidden window (it may show for a moment)' + $launcherNote }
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
        $resp = Invoke-RestMethod -UseBasicParsing -Method Post -Uri $Url -Body $bytes -ContentType 'application/json; charset=utf-8' -Headers @{ Authorization = ('Bearer ' + $ApiKey) } -TimeoutSec 30 -ErrorAction Stop
        return @{ ok = $true; status = 200; data = $resp; error = '' }
    } catch {
        $status = 0
        $message = $_.Exception.Message
        $webResp = $null
        if ($_.Exception -is [System.Net.WebException]) { $webResp = $_.Exception.Response }
        if ($null -ne $webResp) {
            try { $status = [int]$webResp.StatusCode } catch { $status = 0 }
        }
        $text = ''
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $text = [string]$_.ErrorDetails.Message }
        if ($text) {
            try {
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
        elseif (([string](Get-NoticerProp -Object $r -Name 'verdict_from' -Default '')).StartsWith('local')) { [void]$body.Append('<div class="note">No receipt. The intake did not check this one.</div>') }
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
