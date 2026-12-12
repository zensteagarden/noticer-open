// NoticerLauncher: a tiny program with no window of its own. The scheduled task starts it,
// and it starts PowerShell on run.ps1 (the file next to it) with no console window, waits,
// and hands back PowerShell's exit code. It reads no files, sends nothing and keeps nothing.
// setup.ps1 builds it on the PC from this source with the C# compiler that ships with Windows.
// Written for the C# 5 compiler in .NET Framework 4 (no newer syntax).
using System;
using System.Diagnostics;
using System.IO;

public static class NoticerLauncher
{
    public static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string sys = Environment.Is64BitOperatingSystem && !Environment.Is64BitProcess ? "Sysnative" : "System32";
        string ps = Path.Combine(Environment.GetEnvironmentVariable("SystemRoot"), sys + "\\WindowsPowerShell\\v1.0\\powershell.exe");
        string psArgs;
        if (args.Length > 0 && args[0] == "--selftest")
        {
            psArgs = "-NoProfile -NonInteractive -Command exit 7";
        }
        else
        {
            psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Path.Combine(dir, "run.ps1") + "\"";
        }
        ProcessStartInfo info = new ProcessStartInfo(ps, psArgs);
        info.UseShellExecute = false;
        info.CreateNoWindow = true;
        info.WindowStyle = ProcessWindowStyle.Hidden;
        info.WorkingDirectory = dir;
        try
        {
            using (Process p = Process.Start(info))
            {
                p.WaitForExit();
                return p.ExitCode;
            }
        }
        catch (Exception)
        {
            return 9;
        }
    }
}
