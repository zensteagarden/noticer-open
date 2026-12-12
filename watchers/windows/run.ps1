# Noticer watcher: run every chosen watcher once.
#
#   run.ps1 -DryRun   Reads and prints what would be sent. Writes nothing, sends nothing.
#   run.ps1           Normal run (the scheduled task uses this). Sends claims to the intake,
#                     records the verdicts that come back, and rewrites the local ledger page.
#
# A claim for a subject is sent when its facts changed since the last check, or when
# send_every_minutes has passed since its last receipt. Verdicts come only from the intake.

[CmdletBinding()]
param(
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
try {
    Import-Module (Join-Path $PSScriptRoot 'Noticer.Watch.psm1') -Force -DisableNameChecking
} catch {
    # The module writes the log, so a failure here is written by hand, then the run stops.
    $logDir = Join-Path $env:LOCALAPPDATA 'Noticer'
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    [System.IO.File]::AppendAllText((Join-Path $logDir 'watcher.log'), ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) + ' Run failed to start: ' + $_.Exception.Message + "`r`n"))
    exit 1
}

$watcherDir = Join-Path $PSScriptRoot 'watchers'

# Every normal run keeps a full record of its last run, with the time each step took, in
# %LOCALAPPDATA%\Noticer\last-run.txt. It is overwritten each run and never leaves the PC.
$runStart = [DateTime]::UtcNow
$traceOn = $false
if (-not $DryRun) {
    try { Start-Transcript -Path (Join-Path (Get-NoticerHome) 'last-run.txt') -Force | Out-Null; $traceOn = $true } catch { }
}
function Write-NoticerStep {
    param([string]$Text)
    if ($DryRun) { return }
    $secs = ([DateTime]::UtcNow - $script:runStart).TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
    Write-Host ($secs + 's ' + $Text)
}
Write-NoticerStep 'start'
$names = @('disk-space', 'scheduled-tasks', 'git-repos')

function Get-DryRunConfig {
    # With no setup done yet, a dry run watches what the scan finds, with the recommended answers.
    $tasks = @()
    try { $tasks = @(Get-NoticerUserTasks | ForEach-Object { $_.path }) } catch { }
    $systemDrive = ($env:SystemDrive -replace ':', '')
    return [pscustomobject]@{
        client             = (ConvertTo-NoticerLabel -Text $env:COMPUTERNAME)
        plain_names        = $true
        send_every_minutes = 60
        watchers           = [pscustomobject]@{
            'disk-space'      = [pscustomobject]@{ enabled = $true; drives = @($systemDrive); threshold_pct = 10 }
            'scheduled-tasks' = [pscustomobject]@{ enabled = $true; tasks = $tasks }
            'git-repos'       = [pscustomobject]@{ enabled = $true; repos = @(Find-NoticerGitRepos) }
        }
    }
}

# One run at a time.
$mutex = New-Object System.Threading.Mutex($false, 'Local\NoticerWatcherRun')
$gotMutex = $false
try {
    $gotMutex = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    # An earlier run ended without letting go (sign out, crash). We own it now.
    $gotMutex = $true
}
if (-not $gotMutex) {
    Write-Output 'Another Noticer run is still going. Skipping this one.'
    if ($traceOn) { try { Stop-Transcript | Out-Null } catch { } }
    exit 0
}

try {
    $config = Read-NoticerJsonFile -Path (Get-NoticerConfigPath)
    if ($null -eq $config) {
        if (-not $DryRun) {
            Write-Output 'No setup found. Run setup.ps1 first, or run.ps1 -DryRun to see what would be sent.'
            exit 2
        }
        $config = Get-DryRunConfig
    }
    Write-NoticerStep 'settings read'

    Set-NoticerSalt -Salt ([string](Get-NoticerProp -Object $config -Name 'fingerprint_salt' -Default ''))
    $state = $null
    if (-not $DryRun) { $state = Read-NoticerJsonFile -Path (Get-NoticerStatePath) -SetAsideIfBad }
    else { try { $state = Read-NoticerJsonFile -Path (Get-NoticerStatePath) } catch { $state = $null } }
    $subjects = @{}
    if ($null -ne $state) {
        $s = Get-NoticerProp -Object $state -Name 'subjects'
        if ($null -ne $s) {
            foreach ($p in $s.PSObject.Properties) { $subjects[$p.Name] = $p.Value }
        }
    }
    Write-NoticerStep ('state read: ' + $subjects.Count + ' subjects')
    $previousFacts = @{}
    foreach ($k in $subjects.Keys) {
        # Compare against the facts the intake last received, so a change that failed to send is not lost.
        $pf = Get-NoticerProp -Object $subjects[$k] -Name 'last_sent_facts'
        if ($null -eq $pf) { $pf = Get-NoticerProp -Object $subjects[$k] -Name 'facts' }
        $previousFacts[$k] = $pf
    }

    $observations = @()
    foreach ($name in $names) {
        $settings = Get-NoticerProp -Object (Get-NoticerProp -Object $config -Name 'watchers') -Name $name
        if ($null -eq $settings -or -not [bool](Get-NoticerProp -Object $settings -Name 'enabled' -Default $true)) { continue }
        $watchStart = [DateTime]::UtcNow
        $before = $observations.Count
        try {
            $manifest = Read-NoticerJsonFile -Path (Join-Path $watcherDir ($name + '.json'))
            . (Join-Path $watcherDir ($name + '.ps1'))
            $entry = [string]$manifest.entry
            if ($name -eq 'scheduled-tasks') {
                $observations += @(& $entry -Config $config -Previous $previousFacts)
            } else {
                $observations += @(& $entry -Config $config)
            }
        } catch {
            $msg = $name + ' failed: ' + $_.Exception.Message
            if ($DryRun) { Write-Warning $msg } else { Write-NoticerStep $msg; Write-NoticerLog -Message $msg }
        }
        Write-NoticerStep ($name + ': ' + ($observations.Count - $before) + ' checks in ' + ([DateTime]::UtcNow - $watchStart).TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 's')
    }

    if ($DryRun) {
        Write-Output ('Dry run on ' + $env:COMPUTERNAME + ': ' + $observations.Count + ' checks. Nothing was written or sent.')
        Write-Output ''
        $observations | ConvertTo-Json -Depth 6
        exit 0
    }

    $url = [string](Get-NoticerProp -Object $config -Name 'intake_url')
    $protectedKey = [string](Get-NoticerProp -Object $config -Name 'api_key_dpapi')
    $apiKey = ''
    if ($protectedKey) {
        try { $apiKey = Get-NoticerApiKey -Protected $protectedKey } catch { Write-NoticerLog -Message 'Could not read the stored API key.' }
    }
    $sendEvery = [int](Get-NoticerProp -Object $config -Name 'send_every_minutes' -Default 60)
    $now = [DateTime]::UtcNow

    foreach ($o in $observations) {
        $prev = $null
        if ($subjects.ContainsKey($o.subject)) { $prev = $subjects[$o.subject] }
        $factsJson = ($o.facts | ConvertTo-Json -Depth 4 -Compress)
        $bodyJson = ''
        if ($null -ne $o.body) { $bodyJson = ($o.body | ConvertTo-Json -Depth 4 -Compress) }
        $prevBody = [string](Get-NoticerProp -Object $prev -Name 'last_body' -Default '')
        $prevReason = [string](Get-NoticerProp -Object $prev -Name 'last_no_evidence' -Default '')
        $prevError = [string](Get-NoticerProp -Object $prev -Name 'last_error' -Default '')
        $prevSentFacts = Get-NoticerProp -Object $prev -Name 'last_sent_facts'
        $lastSent = Get-NoticerProp -Object $prev -Name 'last_sent_at'
        $due = $true
        if ($lastSent) {
            try { $due = ($now - [DateTime]::Parse([string]$lastSent).ToUniversalTime()).TotalMinutes -ge $sendEvery } catch { $due = $true }
        }

        $row = [ordered]@{
            observed_at  = $o.observed_at
            record_label = 'LIVE'
            watcher      = $o.watcher
            subject      = $o.subject
            label        = $o.label
            claimed      = $o.claimed
            facts        = $o.facts
            verdict      = 'INCONCLUSIVE'
            verdict_from = 'local: no receipt'
            finding      = ''
            note         = ''
            receipt_id   = ''
            receipt_url  = ''
            proof_url    = ''
        }
        $newState = [ordered]@{
            facts            = $o.facts
            last_body        = $prevBody
            last_sent_at     = $lastSent
            last_sent_facts  = $prevSentFacts
            last_no_evidence = ''
            last_error       = ''
            checked_at       = $o.observed_at
        }

        if ($null -eq $o.body) {
            # No evidence could be read. Record it once per change, send nothing.
            $newState.last_no_evidence = $o.no_evidence_reason
            if ($prevReason -ne $o.no_evidence_reason) {
                $row.note = 'No evidence read: ' + $o.no_evidence_reason + '. Nothing was sent, so there is no receipt.'
                Add-NoticerLedgerRow -Row $row
            }
        } elseif ($bodyJson -ne $prevBody -or $due) {
            if (-not $url -or -not $apiKey) {
                $row.note = 'Not sent: setup has no intake address or API key.'
                $newState.last_error = $row.note
                if ($prevError -ne $row.note) { Add-NoticerLedgerRow -Row $row }
            } else {
                $sendStart = [DateTime]::UtcNow
                $res = Send-NoticerClaim -Url $url -ApiKey $apiKey -Body $o.body
                Write-NoticerStep ('sent ' + $o.label + ': status ' + $res.status + ' in ' + ([DateTime]::UtcNow - $sendStart).TotalSeconds.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 's')
                if ($res.ok) {
                    $d = $res.data
                    $v = ([string](Get-NoticerProp -Object $d -Name 'verdict' -Default 'INCONCLUSIVE')).ToUpperInvariant()
                    $row.verdict_from = 'intake'
                    if (@('PROVED', 'DISPROVED', 'INCONCLUSIVE') -notcontains $v) { $v = 'INCONCLUSIVE' }
                    $row.verdict = $v
                    $row.finding = [string](Get-NoticerProp -Object $d -Name 'finding' -Default '')
                    $row.receipt_id = [string](Get-NoticerProp -Object $d -Name 'receipt_id' -Default '')
                    $row.receipt_url = [string](Get-NoticerProp -Object $d -Name 'receipt_url' -Default '')
                    $row.proof_url = [string](Get-NoticerProp -Object $d -Name 'proof_url' -Default '')
                    $newState.last_body = $bodyJson
                    $newState.last_sent_facts = $o.facts
                    $newState.last_sent_at = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
                } else {
                    if ($res.status -eq 0) { $row.note = 'Not sent: the intake could not be reached: ' + $res.error }
                    else { $row.note = 'Not accepted: the intake answered ' + $res.status + ': ' + $res.error }
                    $newState.last_error = $row.note
                    Write-NoticerLog -Message ($o.label + ': ' + $row.note)
                }
                # A failure is shown once until it changes; it is retried on every run.
                if ($res.ok -or $prevError -ne $row.note) { Add-NoticerLedgerRow -Row $row }
            }
        }
        $subjects[$o.subject] = $newState
    }

    $stateOut = [ordered]@{ updated_at = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture); subjects = $subjects }
    Write-NoticerJsonFile -Path (Get-NoticerStatePath) -Value $stateOut
    Write-NoticerStep 'state written'
    [void](Write-NoticerLedgerHtml)
    Write-NoticerStep 'ledger page written. Done.'
} catch {
    if (-not $DryRun) {
        Write-NoticerStep ('Run failed: ' + $_.Exception.Message)
        Write-Host ($_ | Out-String)
        Write-Host ([string]$_.ScriptStackTrace)
        try { Write-NoticerLog -Message ('Run failed: ' + $_.Exception.Message) } catch { }
    }
    throw
} finally {
    if ($gotMutex) { try { $mutex.ReleaseMutex() } catch { } }
    $mutex.Dispose()
    if ($traceOn) { try { Stop-Transcript | Out-Null } catch { } }
}
exit 0
