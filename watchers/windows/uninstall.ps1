# Removes the Noticer watcher from this PC.
#
#   uninstall.ps1          Shows what it will remove and asks you to type YES.
#   uninstall.ps1 -Yes     Removes without asking.
#   uninstall.ps1 -KeepLedger
#                          Removes the task and scripts but keeps ledger.jsonl and ledger.html.
#
# Removes: the scheduled task "Noticer Watcher" and the folder %USERPROFILE%\Noticer, plus
# %LOCALAPPDATA%\Noticer if an older version left one there. It touches nothing else.

[CmdletBinding()]
param([switch]$Yes, [switch]$KeepLedger)

$ErrorActionPreference = 'Stop'
$TaskName = 'Noticer Watcher'
$nHome = Join-Path $env:USERPROFILE 'Noticer'
$oldHome = Join-Path $env:LOCALAPPDATA 'Noticer'

$task = Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue
Write-Host 'This will remove:'
if ($task) { Write-Host ('  1) The scheduled task "' + $TaskName + '"') } else { Write-Host '  1) (no scheduled task found)' }
if (Test-Path -LiteralPath $nHome) {
    if ($KeepLedger) { Write-Host ('  2) Everything in ' + $nHome + ' except ledger.jsonl and ledger.html') }
    else { Write-Host ('  2) The folder ' + $nHome + ' (scripts, settings, encrypted key, ledger, log)') }
} else { Write-Host '  2) (no Noticer folder found)' }
if (Test-Path -LiteralPath $oldHome) { Write-Host ('  3) The older Noticer folder ' + $oldHome) }

if (-not $Yes) {
    $a = Read-Host 'Type YES to remove, or press Enter to stop'
    if ($a -cne 'YES') { Write-Host 'Stopped. Nothing was removed.'; exit 0 }
}

if ($task) { Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false }

if (Test-Path -LiteralPath $nHome) {
    if ($KeepLedger) {
        Get-ChildItem -LiteralPath $nHome -Force | Where-Object { $_.Name -ne 'ledger.jsonl' -and $_.Name -ne 'ledger.html' } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
    } else {
        # The running copy of this script may live inside the folder; PowerShell has already read it.
        Remove-Item -LiteralPath $nHome -Recurse -Force
    }
}
if (Test-Path -LiteralPath $oldHome) { Remove-Item -LiteralPath $oldHome -Recurse -Force }
Write-Host 'Removed.'
