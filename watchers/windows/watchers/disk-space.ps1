# Watcher: disk space. Reads free space for the drives chosen in setup. Read only.

function Invoke-NoticerDiskSpaceWatcher {
    param(
        [Parameter(Mandatory = $true)]$Config
    )
    $client = [string](Get-NoticerProp -Object $Config -Name 'client')
    $every = [int](Get-NoticerProp -Object $Config -Name 'send_every_minutes' -Default 60)
    $settings = Get-NoticerProp -Object (Get-NoticerProp -Object $Config -Name 'watchers') -Name 'disk-space'
    $threshold = [int](Get-NoticerProp -Object $settings -Name 'threshold_pct' -Default 10)
    $wanted = @(Get-NoticerProp -Object $settings -Name 'drives' -Default @('C'))

    $out = @()
    $drives = @()
    $readError = ''
    try { $drives = @(Get-NoticerFixedDrives) } catch { $readError = $_.Exception.Message }

    foreach ($letter in $wanted) {
        $letter = ([string]$letter).TrimEnd(':').ToUpperInvariant()
        $claimed = 'Drive ' + $letter + ': has at least ' + $threshold + ' percent free'
        $label = ConvertTo-NoticerLabel -Text ('Disk ' + $letter + ' free space')
        $d = $drives | Where-Object { $_.drive -eq $letter } | Select-Object -First 1
        if ($readError -or $null -eq $d) {
            $reason = 'drive not found'
            if ($readError) { $reason = 'could not read drives' }
            $facts = [ordered]@{ drive = $letter; read_ok = $false }
            $out += New-NoticerObservation -Watcher 'disk-space' -SubjectKey ('disk:' + $letter) -Label $label -Claimed $claimed -Facts $facts -NoEvidenceReason $reason
            continue
        }
        $facts = [ordered]@{ drive = $letter; free_pct = $d.free_pct; free_gb = $d.free_gb; size_gb = $d.size_gb; read_ok = $true }
        $body = [ordered]@{
            client                 = $client
            workflow               = $label
            count                  = [int][math]::Floor($d.free_pct)
            expected_min           = $threshold
            expected_max           = 100
            expected_every_minutes = $every
        }
        $out += New-NoticerObservation -Watcher 'disk-space' -SubjectKey ('disk:' + $letter) -Label $label -Claimed $claimed -Facts $facts -Body $body
    }
    return $out
}
