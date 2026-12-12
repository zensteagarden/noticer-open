# Noticer watcher setup for Windows PowerShell 5.1.
#
# Reads the PC, asks short multiple choice questions one at a time, then shows exactly what it
# would add and asks before adding anything. Until that last yes it only reads.
#
#   setup.ps1                 Ask every question here, in this window.
#   setup.ps1 -ScanOnly       Print what can be watched, numbered. Changes nothing.
#   setup.ps1 -Drives C -ThresholdPct 10 -Tasks '\Name' -Repos 'C:\path' -PlainNames $true `
#             -IntervalMinutes 15 -IntakeUrl https://... -Install
#                             Use these answers without asking. -Install is the yes to add the
#                             files and the scheduled task. The API key is still asked for in a
#                             Windows prompt, so no one else sees it.
#   setup.ps1 -UpdateFiles    Replace only the installed scripts with these ones. Keeps the
#                             settings, key, ledger and scheduled task as they are.
#   setup.ps1 -UpdateTask     Change only what the scheduled task runs (PowerShell directly).
#
# What install adds (and uninstall.ps1 removes):
#   %LOCALAPPDATA%\Noticer\watcher\   a copy of these scripts
#   %LOCALAPPDATA%\Noticer\           config.json (API key encrypted for this Windows user),
#                                     state.json, ledger.jsonl, ledger.html, watcher.log
#   Task Scheduler: one task, "Noticer Watcher", runs the watchers every N minutes with no window.

[CmdletBinding()]
param(
    [switch]$ScanOnly,
    [string[]]$Drives,
    [int]$ThresholdPct = 0,
    [string[]]$Tasks,
    [string[]]$Repos,
    [object]$PlainNames = $null,
    [int]$IntervalMinutes = 0,
    [int]$SendEveryMinutes = 60,
    [string]$IntakeUrl,
    [switch]$Install,
    [switch]$UpdateFiles,
    [switch]$UpdateTask
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Noticer.Watch.psm1') -Force -DisableNameChecking
$TaskName = 'Noticer Watcher'

# -UpdateFiles: replace only the installed scripts with the ones next to this file. Settings,
# the encrypted key, state, ledger and the scheduled task are left exactly as they are.
if ($UpdateFiles) {
    $dest = Join-Path (Get-NoticerHome) 'watcher'
    if (-not (Test-Path -LiteralPath (Get-NoticerConfigPath))) { Write-Output 'No install found. Run setup.ps1 first.'; exit 2 }
    foreach ($rel in (Copy-NoticerProgramFiles -Source $PSScriptRoot -Destination $dest)) { Write-Output ('Updated ' + $rel) }
    Write-Output 'Script files updated. Settings, key, ledger and the scheduled task were not touched.'
    exit 0
}

# -UpdateTask: change only what the existing scheduled task runs. Its schedule, settings and
# account stay as they are, and so do the key, settings, state and ledger.
if ($UpdateTask) {
    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
    if ($null -eq $existing) { Write-Output 'No Noticer Watcher task found. Run setup.ps1 first.'; exit 2 }
    $run = New-NoticerRunAction -InstallDir (Join-Path (Get-NoticerHome) 'watcher')
    Set-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $run.action | Out-Null
    $a = (Get-ScheduledTask -TaskName $TaskName -TaskPath '\').Actions[0]
    Write-Output ('Task now runs: ' + $a.Execute + ' ' + $a.Arguments)
    Write-Output ('That is ' + $run.how + '. Its schedule, key, settings and ledger were not touched.')
    exit 0
}

$interactive = [Environment]::UserInteractive -and -not $Install

# powershell -File passes every value as text: turn '$false' into false and 'a,b' into two items.
if ($PlainNames -is [string]) { $PlainNames = ($PlainNames -match '^\$?(true|1|yes)$') }
function Split-NoticerList {
    param($Value)
    if ($null -eq $Value) { return $null }
    $v = @($Value)
    if ($v.Count -eq 1 -and ([string]$v[0]).Contains(',')) {
        return @(([string]$v[0]).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    return $v
}
$Drives = Split-NoticerList $Drives
$Tasks = Split-NoticerList $Tasks
$Repos = Split-NoticerList $Repos

function Read-Choice {
    # One question, numbered answers, Enter picks the first (recommended) answer.
    param([string]$Question, [string[]]$Options)
    Write-Host ''
    Write-Host $Question -ForegroundColor White
    for ($i = 0; $i -lt $Options.Count; $i++) {
        $mark = ''
        if ($i -eq 0) { $mark = '  (recommended)' }
        Write-Host ('  ' + ($i + 1) + ') ' + $Options[$i] + $mark)
    }
    while ($true) {
        $a = Read-Host 'Type a number and press Enter (Enter alone = 1)'
        if ([string]::IsNullOrWhiteSpace($a)) { return 1 }
        $n = 0
        if ([int]::TryParse($a.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $n }
        Write-Host 'Please type one of the numbers shown.'
    }
}

function Read-Numbers {
    param([string]$Prompt, [int]$Max)
    while ($true) {
        $a = Read-Host $Prompt
        $picked = @()
        $okAll = $true
        foreach ($part in ($a -split '[,\s]+' | Where-Object { $_ })) {
            $n = 0
            if ([int]::TryParse($part, [ref]$n) -and $n -ge 1 -and $n -le $Max) { $picked += $n } else { $okAll = $false }
        }
        if ($okAll -and $picked.Count -gt 0) { return @($picked | Sort-Object -Unique) }
        Write-Host ('Type numbers from 1 to ' + $Max + ', separated by commas.')
    }
}

# ---------------------------------------------------------------- scan (read only)

Write-Host 'Noticer setup. Reading this PC. Nothing is changed until the last question.' -ForegroundColor Cyan
$foundDrives = @(Get-NoticerFixedDrives)
$foundTasks = @(Get-NoticerUserTasks)
$foundRepos = @(Find-NoticerGitRepos)

if ($ScanOnly) {
    Write-Output 'DRIVES'
    $i = 0; foreach ($d in $foundDrives) { $i++; Write-Output ('  ' + $i + ') ' + $d.drive + ': ' + $d.free_gb + ' GB free of ' + $d.size_gb + ' GB (' + $d.free_pct + '%)') }
    Write-Output 'SCHEDULED TASKS'
    $i = 0; foreach ($t in $foundTasks) { $i++; $s = ''; if ($t.disabled) { $s = '  [turned off]' }; Write-Output ('  ' + $i + ') ' + $t.path + $s) }
    Write-Output 'GIT REPOS'
    $i = 0; foreach ($r in $foundRepos) {
        $i++
        $rem = Invoke-NoticerGit -Repo $r -GitArgs @('remote')
        $s = '  [no remote]'; if ($rem.ok -and $rem.out) { $s = '' }
        Write-Output ('  ' + $i + ') ' + $r + $s)
    }
    exit 0
}

# ---------------------------------------------------------------- questions

# 1. Drives
if (-not $Drives) {
    $sys = ($env:SystemDrive -replace ':', '')
    if ($interactive) {
        $sysInfo = $foundDrives | Where-Object { $_.drive -eq $sys } | Select-Object -First 1
        $first = $sys + ': only'
        if ($sysInfo) { $first = $sys + ': only (' + $sysInfo.free_pct + '% free now)' }
        $c = Read-Choice -Question '1. Which drives should I watch for free space?' -Options @($first, 'All fixed drives', 'Skip disk space')
        if ($c -eq 1) { $Drives = @($sys) } elseif ($c -eq 2) { $Drives = @($foundDrives | ForEach-Object { $_.drive }) } else { $Drives = @() }
    } else { $Drives = @($sys) }
}

# 2. Threshold
if ($ThresholdPct -le 0) {
    $ThresholdPct = 10
    if ($interactive -and $Drives.Count -gt 0) {
        $c = Read-Choice -Question '2. Warn me when free space falls below:' -Options @('10 percent', '15 percent', '20 percent')
        $ThresholdPct = @(10, 15, 20)[$c - 1]
    }
}

# 3 and 4. Scheduled tasks
if ($null -eq $Tasks) {
    $Tasks = @()
    if ($interactive) {
        foreach ($t in @($foundTasks | Where-Object { $_.disabled })) {
            $c = Read-Choice -Question ('3. The task "' + $t.name + '" is turned off. Should it be running?') -Options @('Yes, watch it (it will show red until it runs)', 'No, I turned it off on purpose. Ignore it')
            if ($c -eq 1) { $Tasks += $t.path }
        }
        $others = @($foundTasks | Where-Object { -not $_.disabled })
        if ($others.Count -gt 0) {
            $c = Read-Choice -Question ('4. Which of the other ' + $others.Count + ' scheduled tasks should I watch?') -Options @(('All ' + $others.Count), 'Let me pick', 'None')
            if ($c -eq 1) { $Tasks += @($others | ForEach-Object { $_.path }) }
            elseif ($c -eq 2) {
                for ($i = 0; $i -lt $others.Count; $i++) { Write-Host ('  ' + ($i + 1) + ') ' + $others[$i].path) }
                foreach ($n in (Read-Numbers -Prompt 'Numbers to watch' -Max $others.Count)) { $Tasks += $others[$n - 1].path }
            }
        }
    } else {
        $Tasks = @($foundTasks | Where-Object { -not $_.disabled } | ForEach-Object { $_.path })
    }
}

# 5. Repos
if ($null -eq $Repos) {
    $Repos = @()
    if ($interactive -and $foundRepos.Count -gt 0) {
        $c = Read-Choice -Question '5. Which code folders must be safe on their remote (GitHub)?' -Options @('Let me pick from the list', ('All ' + $foundRepos.Count), 'None')
        if ($c -eq 1) {
            for ($i = 0; $i -lt $foundRepos.Count; $i++) {
                $rem = Invoke-NoticerGit -Repo $foundRepos[$i] -GitArgs @('remote')
                $s = '  [no remote: exists only on this PC]'; if ($rem.ok -and $rem.out) { $s = '' }
                Write-Host ('  ' + ($i + 1) + ') ' + $foundRepos[$i] + $s)
            }
            foreach ($n in (Read-Numbers -Prompt 'Numbers to watch' -Max $foundRepos.Count)) { $Repos += $foundRepos[$n - 1] }
        } elseif ($c -eq 2) { $Repos = $foundRepos }
    }
}

# 6. Names
if ($null -eq $PlainNames) {
    $PlainNames = $true
    if ($interactive) {
        $c = Read-Choice -Question '6. May plain task and folder names go to your private ledger?' -Options @('Yes, only I see them', 'No, send fingerprints only')
        $PlainNames = ($c -eq 1)
    }
}
$PlainNames = [bool]$PlainNames

# 7. Interval
if ($IntervalMinutes -le 0) {
    $IntervalMinutes = 15
    if ($interactive) {
        $c = Read-Choice -Question '7. How often should the watchers check?' -Options @('Every 15 minutes', 'Every hour')
        $IntervalMinutes = @(15, 60)[$c - 1]
    }
}

# Intake address
if (-not $IntakeUrl) {
    $IntakeUrl = 'https://noticer-live.vercel.app/api/v1/claims'
    if ($interactive) {
        $c = Read-Choice -Question 'Where should the watchers send their facts?' -Options @($IntakeUrl, 'Type another address')
        if ($c -eq 2) { $IntakeUrl = (Read-Host 'Intake address (https://...)').Trim() }
    }
}
if ($IntakeUrl -notmatch '^https://[^\s@]+$') { throw 'The intake address must start with https://' }

# ---------------------------------------------------------------- the plan, then one yes

$nHome = Get-NoticerHome
$installDir = Join-Path $nHome 'watcher'
Write-Host ''
Write-Host 'Here is what install will add to this PC:' -ForegroundColor White
Write-Host ('  1) A copy of the watcher scripts in ' + $installDir)
Write-Host ('  2) Settings, ledger and log files in ' + $nHome + ' (your API key is encrypted for your Windows user)')
Write-Host ('  3) One scheduled task, "' + $TaskName + '", that runs the watchers every ' + $IntervalMinutes + ' minutes with no window, only while you are signed in')
Write-Host '  Watching: ' -NoNewline
Write-Host ($Drives.Count.ToString() + ' drive(s), ' + $Tasks.Count + ' scheduled task(s), ' + $Repos.Count + ' code folder(s)')
Write-Host '  To remove everything later: run uninstall.ps1'

if (-not $Install) {
    if (-not $interactive) { Write-Output 'Not installed: run again with -Install to add these.'; exit 0 }
    $yes = Read-Host 'Type YES to add these, or press Enter to stop without changing anything'
    if ($yes -cne 'YES') { Write-Host 'Stopped. Nothing was changed.'; exit 0 }
}

# API key: asked in a Windows prompt so it never appears in this window or any log.
$cred = Get-Credential -UserName 'Noticer API key' -Message 'Paste your Noticer API key in the Password box. It starts with nk_.'
if ($null -eq $cred) { Write-Host 'No key given. Stopped. Nothing was changed.'; exit 1 }
$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($cred.Password)
try {
    $plainKey = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    $validKey = ($plainKey -match '^nk_[a-f0-9]{48}$')
} finally {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    $plainKey = $null
}
if (-not $validKey) { Write-Host 'That does not look like a Noticer API key (nk_ and 48 letters or digits). Stopped. Nothing was changed.'; exit 1 }
$protected = ConvertFrom-SecureString -SecureString $cred.Password

# 1) Copy the scripts, and check that every one arrived.
[void](Copy-NoticerProgramFiles -Source $PSScriptRoot -Destination $installDir)

# 2) Settings.
# Keep the secret from an earlier setup so fingerprints stay the same after a reinstall.
$salt = ''
$oldConfig = $null
try { $oldConfig = Read-NoticerJsonFile -Path (Get-NoticerConfigPath) } catch { }
if ($null -ne $oldConfig) { $salt = [string](Get-NoticerProp -Object $oldConfig -Name 'fingerprint_salt' -Default '') }
if (-not $salt) { $salt = New-NoticerSalt }
Set-NoticerSalt -Salt $salt
$config = [ordered]@{
    version            = '0.1'
    client             = (Get-NoticerSubjectLabel -Prefix 'PC' -Name $env:COMPUTERNAME -Key ('pc:' + $env:COMPUTERNAME) -PlainNames $PlainNames)
    plain_names        = $PlainNames
    fingerprint_salt   = $salt
    interval_minutes   = $IntervalMinutes
    send_every_minutes = [math]::Max($SendEveryMinutes, $IntervalMinutes)
    intake_url         = $IntakeUrl
    api_key_dpapi      = $protected
    watchers           = [ordered]@{
        'disk-space'      = [ordered]@{ enabled = ($Drives.Count -gt 0); drives = @($Drives); threshold_pct = $ThresholdPct }
        'scheduled-tasks' = [ordered]@{ enabled = ($Tasks.Count -gt 0); tasks = @($Tasks); overdue_grace_minutes = 30 }
        'git-repos'       = [ordered]@{ enabled = ($Repos.Count -gt 0); repos = @($Repos) }
    }
}
Write-NoticerJsonFile -Path (Get-NoticerConfigPath) -Value $config

# 3) The scheduled task.
$run = New-NoticerRunAction -InstallDir $installDir
$action = $run.action
# A daily trigger that repeats every N minutes for a full day. This pattern works on every
# Windows 10 build; a one-time trigger with no end date does not behave the same on all builds.
$trigger = New-ScheduledTaskTrigger -Daily -At ([DateTime]::Today)
$trigger.Repetition = (New-ScheduledTaskTrigger -Once -At ([DateTime]::Today) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) -RepetitionDuration (New-TimeSpan -Days 1)).Repetition
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$principal = New-ScheduledTaskPrincipal -UserId ([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Noticer watcher: reads only, sends counts and fingerprints. Remove with uninstall.ps1.' -Force | Out-Null

# Read back what was registered, so a wrong repeat setting is visible now, not in a week.
$check = Get-ScheduledTask -TaskName $TaskName -TaskPath '\'
$rep = $check.Triggers[0].Repetition
Write-Host ''
Write-Host ('Installed. Task "' + $TaskName + '" repeats every ' + $rep.Interval + ' for ' + $rep.Duration + ', starting again each day.') -ForegroundColor Green
Write-Host ('It runs with ' + $run.how + '.')
Write-Host ('Your ledger: ' + (Get-NoticerLedgerHtmlPath))

# First run now, so the ledger has rows straight away.
& (Join-Path $installDir 'run.ps1')
Write-Host 'First check done. Open the ledger page above to see it.'
