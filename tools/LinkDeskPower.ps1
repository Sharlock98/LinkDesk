# Run once in the Windows user's PowerShell. No administrator rights required.
& {
    $ErrorActionPreference = 'Stop'
    $source = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

public static class LinkDeskPower {
    [StructLayout(LayoutKind.Sequential)]
    struct Session {
        public int Id;
        public IntPtr Name;
        public int State;
    }
    [DllImport("wtsapi32.dll")]
    static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr data, out int count);
    [DllImport("wtsapi32.dll")]
    static extern void WTSFreeMemory(IntPtr data);
    [DllImport("PowrProf.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.U1)]
    static extern bool SetSuspendState([MarshalAs(UnmanagedType.U1)] bool hibernate,
        [MarshalAs(UnmanagedType.U1)] bool force, [MarshalAs(UnmanagedType.U1)] bool disableWake);

    // -1 cancels on error, another active desktop or a session in transition.
    static int State(int id) {
        IntPtr data;
        int count;
        if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out data, out count)) return -1;
        try {
            int state = -1;
            for (int i = 0; i < count; ++i) {
                IntPtr row = IntPtr.Add(data, i * Marshal.SizeOf(typeof(Session)));
                Session s = (Session)Marshal.PtrToStructure(row, typeof(Session));
                if (s.Id == id) state = s.State;
                else if (s.State == 0) return -1;
            }
            return state;
        } finally { WTSFreeMemory(data); }
    }

    public static void Run(int delay, bool hibernate) {
        int id = Process.GetCurrentProcess().SessionId;
        if (id <= 0 || (delay != 0 && delay != 300)) return;
        Stopwatch timer = Stopwatch.StartNew();
        // The shortcut may start before or just after the RDP disconnect.
        while (State(id) == 0 && timer.Elapsed.TotalSeconds < 10) Thread.Sleep(200);
        if (State(id) != 4) return;
        timer.Restart();
        do {
            Thread.Sleep(500);
            if (State(id) != 4) return;
        } while (timer.Elapsed.TotalSeconds < delay);
        if (timer.Elapsed.TotalSeconds > delay + 5) return;
        if (!SetSuspendState(hibernate, false, false))
            throw new InvalidOperationException("Windows did not accept the requested power state.");
    }
}
'@
    $folder = Join-Path $env:LOCALAPPDATA 'LinkDesk'
    $file = Join-Path $folder 'DisconnectPower.cs'
    $programs = [Environment]::GetFolderPath('Programs')
    $shell = New-Object -ComObject WScript.Shell
    $actions = @(
        @('Sleep', 'F9', '0,$false'),
        @('Sleep in 5 minutes', 'F10', '300,$false'),
        @('Hibernate', 'F11', '0,$true')
    )
    if ((Test-Path -LiteralPath $file) -and ([IO.File]::ReadAllText($file) -ne $source)) {
        throw "Check the existing file before replacing it: $file"
    }
    $marker = 'LinkDesk disconnect power shortcut'
    foreach ($a in $actions) {
        $path = Join-Path $programs ("LinkDesk - " + $a[0] + ".lnk")
        if ((Test-Path -LiteralPath $path) -and ($shell.CreateShortcut($path).Description -ne $marker)) {
            throw "Shortcut name already in use: $path"
        }
    }
    if (-not ('LinkDeskPower' -as [type])) { Add-Type -TypeDefinition $source }
    [void][IO.Directory]::CreateDirectory($folder)
    [IO.File]::WriteAllText($file, $source)
    foreach ($a in $actions) {
        $path = Join-Path $programs ("LinkDesk - " + $a[0] + ".lnk")
        $shortcut = $shell.CreateShortcut($path)
        $shortcut.Description = $marker
        $shortcut.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $shortcut.Arguments = '-NoProfile -NonInteractive -Command "Add-Type -Path (Join-Path $env:LOCALAPPDATA ''LinkDesk\DisconnectPower.cs'') -ErrorAction Stop; [LinkDeskPower]::Run(' + $a[2] + ')"'
        $shortcut.Hotkey = 'CTRL+ALT+SHIFT+' + $a[1]
        $shortcut.WindowStyle = 7
        $shortcut.Save()
        $saved = $shell.CreateShortcut($path)
        if (!$saved.Hotkey -or $saved.Arguments -ne $shortcut.Arguments) { throw "Check shortcut: $path" }
        Write-Output ($saved.Hotkey + '    ' + $path)
    }
    Write-Output 'LinkDesk power shortcuts created. Check available sleep states with powercfg /a.'
}
