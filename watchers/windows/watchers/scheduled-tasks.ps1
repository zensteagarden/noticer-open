# Watcher: scheduled tasks. Reads run history for the tasks chosen in setup. Read only.
# Result codes: 0x41301 running, 0x41303 not yet run (Microsoft Task Scheduler constants).

function Invoke-NoticerScheduledTasksWatcher {
    param(
        [Parameter(Mandatory = $true)]$Config,
        $Previous = @{}
    )
    $client = [string](Get-NoticerProp -Object $Config -Name 'client')
    $plain = [bool](Get-NoticerProp -Object $Config -Name 'plain_names' -Default $true)
    $settings = Get-NoticerProp -Object (Get-NoticerProp -Object $Config -Name 'watchers') -Name 'scheduled-tasks'
    $wanted = @(Get-NoticerProp -Object $settings -Name 'tasks' -Default @())
    $graceMinutes = [int](Get-NoticerProp -Object $settings -Name 'overdue_grace_minutes' -Default 30)
    $now = Get-Date

    $out = @()
    foreach ($path in $wanted) {
        $path = [string]$path
        $split = $path.LastIndexOf('\')
        $taskPath = $path.Substring(0, $split + 1)
        $taskName = $path.Substring($split + 1)
        $key = 'task:' + $path
        $label = Get-NoticerSubjectLabel -Prefix 'Task' -Name $taskName -Key $key -PlainNames $plain
        $claimed = 'Task ' + $taskName + ' runs when it is meant to and finishes with result 0'
        if (-not $plain) { $claimed = $label + ' runs when it is meant to and finishes with result 0' }

        $task = $null
        $info = $null
        try {
            $task = Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop
            $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop
        } catch {
            $facts = [ordered]@{ read_ok = $false }
            $out += New-NoticerObservation -Watcher 'scheduled-tasks' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -NoEvidenceReason 'task not found or could not be read'
            continue
        }

        $result = [int64]$info.LastTaskResult
        if ($result -lt 0) { $result = $result + 4294967296 }
        $code = '0x' + $result.ToString('X')
        $missed = [int]$info.NumberOfMissedRuns
        $enabled = ([string]$task.State -ne 'Disabled')
        # Times are shown exactly as Task Scheduler gives them, in this PC's time with its offset
        # (for example 11:53:53-06:00). No conversion, so nothing can shift them.
        $lastRun = ''
        if ($info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $lastRun = $info.LastRunTime.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture) }
        # A trigger with a random delay (OneDrive's update task uses up to 4 hours) makes Windows give
        # a new next run time on every read. The delay is added to the grace, and the moving time is
        # kept only in the local facts, never in what is sent, so it cannot raise a flag by itself.
        $randomDelayMinutes = 0
        foreach ($tr in @($task.Triggers)) {
            $rd = ''
            try { $rd = [string]$tr.RandomDelay } catch { $rd = '' }
            if ($rd) {
                try {
                    $m = [System.Xml.XmlConvert]::ToTimeSpan($rd).TotalMinutes
                    if ($m -gt $randomDelayMinutes) { $randomDelayMinutes = $m }
                } catch { }
            }
        }
        $nextRun = ''
        $overdue = $false
        if ($info.NextRunTime -and $info.NextRunTime.Year -gt 2000) {
            $nextRun = $info.NextRunTime.ToString('yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture)
            if ($enabled -and $info.NextRunTime -lt $now.AddMinutes(-1 * ($graceMinutes + $randomDelayMinutes))) { $overdue = $true }
        }

        $subject = Get-NoticerSha256 -Text $key
        $prevMissed = $null
        $prev = $null
        if ($Previous -and $Previous.ContainsKey($subject)) { $prev = $Previous[$subject] }
        $pm = Get-NoticerProp -Object $prev -Name 'missed_runs'
        if ($null -ne $pm) { $prevMissed = [int]$pm }
        $newMissed = 0
        if ($enabled -and $null -ne $prevMissed -and $missed -gt $prevMissed) { $newMissed = $missed - $prevMissed }

        $facts = [ordered]@{
            enabled         = $enabled
            last_run        = $lastRun
            last_result     = $code
            next_run        = $nextRun
            missed_runs     = $missed
            new_missed_runs = $newMissed
            overdue         = $overdue
            read_ok         = $true
        }
        if ($randomDelayMinutes -gt 0) { $facts.random_delay_minutes = [int]$randomDelayMinutes }
        if (-not $enabled) {
            # Task Scheduler keeps counting misses and shows a next run for a turned off task.
            # Neither means anything while it is off, so they are left out.
            $facts.next_run = ''
            $facts.missed_runs = $null
            $facts.new_missed_runs = 0
        }

        if ($enabled -and ($result -eq 0x41301 -or $result -eq 0x41303)) {
            $why = 'task is running now'
            if ($result -eq 0x41303) { $why = 'task has not run yet' }
            $out += New-NoticerObservation -Watcher 'scheduled-tasks' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -NoEvidenceReason $why
            continue
        }

        $reasons = @()
        if (-not $enabled) { $reasons += 'disabled' }
        if ($result -ne 0) { $reasons += ('result-' + $code) }
        if ($newMissed -gt 0) { $reasons += ('new-missed-' + $newMissed) }
        if ($overdue) { $reasons += 'overdue' }
        $ok = 0
        if ($reasons.Count -eq 0) { $ok = 1; $reasons = @('ok') }

        $body = [ordered]@{
            client                 = $client
            workflow               = $label
            count                  = $ok
            record_id              = (ConvertTo-NoticerId -Text ($reasons -join '.'))
            expected_min           = 1
            expected_max           = 1
        }
        $out += New-NoticerObservation -Watcher 'scheduled-tasks' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -Body $body
    }
    return $out
}
