' Starts run.ps1 with no window. Task Scheduler calls this file every few minutes.
' It only starts PowerShell on run.ps1 next to it. It reads and changes nothing itself.
Option Explicit
Dim fso, shell, here, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")
here = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & here & "\run.ps1"""
' 0 = hidden window, True = wait so Task Scheduler sees when the run ends.
Dim code, started, f
started = Now
code = shell.Run(cmd, 0, True)
' Keep the start time and result of the last run next to the ledger, for troubleshooting.
On Error Resume Next
Set f = fso.CreateTextFile(fso.GetParentFolderName(here) & "\last-exit.txt", True)
f.WriteLine "started " & started & ", ended " & Now & ", PowerShell exit code " & code
f.Close
On Error GoTo 0
WScript.Quit code
