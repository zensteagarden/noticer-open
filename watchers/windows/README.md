# Noticer watcher for Windows

A small set of PowerShell scripts that watch a Windows PC for things that fail without
telling anyone, and ask a Noticer intake to prove what actually happened. This is the open
half of Noticer. The verification engine is not here and these scripts do not need it.

Status: first build, not yet run on a real PC. Every record it makes on a real PC is labelled
LIVE. Records in this README are SYNTHETIC examples.

## What it watches (version 0.1, three watchers)

| Watcher | It reads | Claim it sends |
|---|---|---|
| disk-space | free space on the drives you chose | whole percent free, with your threshold as the expected minimum |
| scheduled-tasks | state, last result, missed runs and next run of the tasks you chose | 1 if the task is on, last result was 0, no new missed runs and it is not overdue, else 0 |
| git-repos | the folders you chose: commits that are only on this PC | number of commits not on the remote, expected 0 |

No new watcher is added until these three have produced real receipts.

## What leaves the PC

Only these fields, to the intake address you chose during setup:
`client`, `workflow`, `count`, `record_id`, `expected_min`, `expected_max`.

- `workflow` is a plain name (like `Disk C`) or a fingerprint (like `Task 3f9a1c02`). You choose. Plain names have Windows account ids, GUIDs and your user name removed. Fingerprints use a random secret made at setup, so they cannot be matched to a path by guessing.
- `record_id` is a short reason code (like `ok`, `disabled`, `new-missed-4`, `head:1a2b3c4d5e6f:ahead`).
- No file contents, no file lists, no task commands, no remote addresses, no user names.

The verdict (PROVED, DISPROVED or INCONCLUSIVE) and the signed receipt come back from the intake.
These scripts never decide a verdict. When a watcher cannot read its evidence, the run records a
local INCONCLUSIVE row with the reason and sends nothing.

## What it changes on the PC

Nothing until you type YES at the end of setup. Then:

- `%USERPROFILE%\Noticer\watcher\` a copy of these scripts
- `%USERPROFILE%\Noticer\` `config.json` (your API key encrypted for your Windows user with DPAPI),
  `state.json`, `ledger.jsonl`, `ledger.html`, `watcher.log`, and `last-run.txt` (a record of the last run, for troubleshooting)
- `%USERPROFILE%\Noticer\watcher\NoticerLauncher.exe`, a tiny program with no window that setup builds
  on your PC from `NoticerLauncher.cs` (about 40 lines, in this folder) with the C# compiler that ships
  with Windows. It only starts PowerShell on `run.ps1` with no window and hands back its exit code.
- one scheduled task, `Noticer Watcher`, that runs `run.ps1` through that launcher every 15 or 60 minutes
  while you are signed in, with no window. If the launcher cannot be built or fails its test, setup
  falls back to PowerShell with a hidden window, which may show for a moment

`uninstall.ps1` removes all of it.

## Use

Windows PowerShell 5.1, which ships with Windows 10 and 11. Nothing to install.

```powershell
# See what would be watched and sent. Writes nothing, sends nothing to the intake.
# The git watcher does ask each repo's own remote which commits it has (read only, no sign-in prompts).
powershell -NoProfile -ExecutionPolicy Bypass -File .\run.ps1 -DryRun

# List what can be watched, numbered. Changes nothing.
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -ScanOnly

# Set up: short questions one at a time, then a YES before anything is added.
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1

# Update an install to these scripts. Keeps settings, key, ledger and the scheduled task.
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -UpdateFiles

# Rebuild the launcher and point the existing scheduled task at it. Changes nothing else.
powershell -NoProfile -ExecutionPolicy Bypass -File .\setup.ps1 -UpdateTask

# Remove everything.
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\Noticer\watcher\uninstall.ps1"
```

## Example record (SYNTHETIC)

```json
{
  "record_label": "SYNTHETIC",
  "observed_at": "2026-12-12T18:00:00Z",
  "watcher": "disk-space",
  "subject": "Disk C",
  "claimed": "At least 10 percent of drive C is free",
  "sent": { "count": 5, "expected_min": 10, "expected_max": 100, "record_id": "free-pct" },
  "verdict": "DISPROVED",
  "receipt_id": "rcpt_example"
}
```

## Adding a watcher later

A watcher is two files in `watchers/`: a JSON manifest (`name`, `entry`, `version`, `reads`,
`sends`) and a `.ps1` that defines the entry function. The function returns observations made
with `New-NoticerObservation`. It must only read, and it must never put file contents or
private paths in the body it returns.

## License

Apache 2.0, the same as the rest of this repository.
