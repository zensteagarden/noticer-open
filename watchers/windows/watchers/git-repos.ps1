# Watcher: git repos. Checks that local commits exist on the remote. Read only:
# no fetch, no push, no index refresh, no credential prompts.

function Invoke-NoticerGitReposWatcher {
    param(
        [Parameter(Mandatory = $true)]$Config
    )
    $client = [string](Get-NoticerProp -Object $Config -Name 'client')
    $every = [int](Get-NoticerProp -Object $Config -Name 'send_every_minutes' -Default 60)
    $plain = [bool](Get-NoticerProp -Object $Config -Name 'plain_names' -Default $true)
    $settings = Get-NoticerProp -Object (Get-NoticerProp -Object $Config -Name 'watchers') -Name 'git-repos'
    $wanted = @(Get-NoticerProp -Object $settings -Name 'repos' -Default @())

    $out = @()
    foreach ($repo in $wanted) {
        $repo = [string]$repo
        $name = Split-Path -Leaf $repo
        $key = 'repo:' + $repo
        $label = Get-NoticerSubjectLabel -Prefix 'Repo' -Name ($name + ' on remote') -Key $key -PlainNames $plain
        $claimed = 'Every commit on the current branch of ' + $name + ' is on its remote'
        if (-not $plain) { $claimed = 'Every commit on the current branch of ' + $label + ' is on its remote' }

        if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) {
            $out += New-NoticerObservation -Watcher 'git-repos' -SubjectKey $key -Label $label -Claimed $claimed -Facts ([ordered]@{ read_ok = $false }) -NoEvidenceReason 'repo folder not found'
            continue
        }
        $head = Invoke-NoticerGit -Repo $repo -GitArgs @('rev-parse', '--verify', 'HEAD')
        if (-not $head.ok -or $head.out -notmatch '^[0-9a-f]{40,64}$') {
            $out += New-NoticerObservation -Watcher 'git-repos' -SubjectKey $key -Label $label -Claimed $claimed -Facts ([ordered]@{ read_ok = $false }) -NoEvidenceReason 'repo has no commits yet'
            continue
        }
        $headSha = $head.out
        $branch = (Invoke-NoticerGit -Repo $repo -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')).out
        $remotes = Invoke-NoticerGit -Repo $repo -GitArgs @('remote')
        $remoteNames = @()
        if ($remotes.ok -and $remotes.out) { $remoteNames = @($remotes.out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

        $facts = [ordered]@{
            head          = $headSha.Substring(0, 12)
            has_remote    = ($remoteNames.Count -gt 0)
            remote_head   = ''
            not_on_remote = 0
            read_ok       = $true
        }
        $reason = ''
        $count = 0

        if ($remoteNames.Count -eq 0) {
            $all = Invoke-NoticerGit -Repo $repo -GitArgs @('rev-list', '--count', 'HEAD')
            $count = 0
            if ($all.ok) { $count = [int]$all.out }
            $reason = 'no-remote'
        } else {
            $remote = 'origin'
            if ($remoteNames -notcontains 'origin') { $remote = $remoteNames[0] }
            if ($branch -eq 'HEAD' -or -not $branch) {
                $out += New-NoticerObservation -Watcher 'git-repos' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -NoEvidenceReason 'not on a branch'
                continue
            }
            $ls = Invoke-NoticerGit -Repo $repo -GitArgs @('ls-remote', '--heads', $remote, ('refs/heads/' + $branch))
            if (-not $ls.ok) {
                $out += New-NoticerObservation -Watcher 'git-repos' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -NoEvidenceReason 'remote could not be reached'
                continue
            }
            $remoteSha = ''
            if ($ls.out) { $remoteSha = (($ls.out -split "`n")[0] -split "\s+")[0] }
            if (-not $remoteSha) {
                $local = Invoke-NoticerGit -Repo $repo -GitArgs @('rev-list', '--count', 'HEAD', '--not', '--remotes')
                if ($local.ok) { $count = [int]$local.out }
                $reason = 'branch-not-on-remote'
            } else {
                $facts.remote_head = $remoteSha.Substring(0, 12)
                if ($remoteSha -eq $headSha) {
                    $count = 0
                    $reason = 'same'
                } else {
                    $known = Invoke-NoticerGit -Repo $repo -GitArgs @('cat-file', '-e', ($remoteSha + '^{commit}'))
                    if ($known.ok) {
                        $ahead = Invoke-NoticerGit -Repo $repo -GitArgs @('rev-list', '--count', ($remoteSha + '..HEAD'))
                        if ($ahead.ok) { $count = [int]$ahead.out }
                        if ($count -gt 0) { $reason = 'ahead' } else { $reason = 'behind' }
                    } else {
                        $local = Invoke-NoticerGit -Repo $repo -GitArgs @('rev-list', '--count', 'HEAD', '--not', '--remotes')
                        if ($local.ok) { $count = [int]$local.out }
                        $reason = 'remote-has-newer-commits'
                    }
                }
            }
        }
        $facts.not_on_remote = $count
        $body = [ordered]@{
            client                 = $client
            workflow               = $label
            count                  = $count
            record_id              = (ConvertTo-NoticerId -Text ('head:' + $headSha.Substring(0, 12) + ':' + $reason))
            expected_min           = 0
            expected_max           = 0
            expected_every_minutes = $every
        }
        $out += New-NoticerObservation -Watcher 'git-repos' -SubjectKey $key -Label $label -Claimed $claimed -Facts $facts -Body $body
    }
    return $out
}
