# Makes the pointer and scrolling smooth. Runs once, as the user with administrator's rights, at Windows' first start.
$at = "$env:ProgramFiles\Harbor"
# Windows' own text and cross pointers only invert what's below them. The screen's driver can't hand those to the Mac, so
# Windows would draw them into the picture, where they trail behind the mouse. These ones have colors.
$key = 'HKCU:\Control Panel\Cursors'
Set-ItemProperty $key IBeam "$at\ibeam.cur" -Type ExpandString
Set-ItemProperty $key Crosshair "$at\crosshair.cur" -Type ExpandString

# The mouse's driver only knows whole notches of a wheel, so Harbor sends scrolling to this program.
Stop-ScheduledTask Harbor -ErrorAction SilentlyContinue
Get-Process harbor -ErrorAction SilentlyContinue | ForEach-Object { $_.Kill(); $_.WaitForExit() }
Remove-Item "$at\harbor.exe" -ErrorAction SilentlyContinue
Add-Type -IgnoreWarnings -OutputType WindowsApplication -OutputAssembly "$at\harbor.exe" @'
using System; using System.IO; using System.Runtime.InteropServices; using System.Threading; using Microsoft.Win32.SafeHandles;
static class Harbor {
    struct Mouse { public int x, y, data, flags, time; public IntPtr extra; }
    struct Input { public int type; public Mouse mouse; }
    [DllImport("user32.dll")] static extern uint SendInput(int count, Input[] inputs, int size);
    [DllImport("user32.dll")] static extern bool SystemParametersInfo(int action, int a, IntPtr b, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string name, uint access, int share, IntPtr security, int how, int flags, IntPtr template);

    // The SPICE agent's protocol, on the port the Linux desktops have for the clipboard (DesktopClipboard.swift): each
    // message has a chunk's header and its own. 6 asks who is here, and 100 is Harbor's own: "I scroll", and how far.
    const int Who = 6, Scroll = 100, Headers = 28;
    static byte[] Read(Stream s, int n) {
        byte[] b = new byte[n];
        for (int at = 0; at < n;) { int k = s.Read(b, at, n - at); if (k == 0) Thread.Sleep(50); at += k; }
        return b;
    }
    static void Hello(Stream s) {
        byte[] m = new byte[Headers];
        m[0] = 1; m[4] = Headers - 8; m[8] = 1; m[12] = Scroll;
        s.Write(m, 0, m.Length); s.Flush();
    }
    static void Wheel(int flag, int by) {
        if (by != 0) SendInput(1, new[] { new Input { mouse = new Mouse { data = by, flags = flag } } }, Marshal.SizeOf(typeof(Input)));
    }
    static void Serve(Stream s) {
        Hello(s);
        for (long rest = 0;;) {  // of a message longer than its first chunk
            byte[] c = Read(s, 8), m = Read(s, BitConverter.ToInt32(c, 4));
            if (rest > 0) { rest -= m.Length; continue; }
            if (m.Length < 20) throw new InvalidDataException();
            int type = BitConverter.ToInt32(m, 4);
            rest = 20 + (long)BitConverter.ToUInt32(m, 16) - m.Length;
            if (type == Who) Hello(s);
            if (type == Scroll && m.Length >= 28) { Wheel(0x1000, BitConverter.ToInt32(m, 20)); Wheel(0x800, BitConverter.ToInt32(m, 24)); }
        }
    }
    static void Main() {
        SystemParametersInfo(0x57, 0, IntPtr.Zero, 0);  // takes the pointers from the registry
        for (;; Thread.Sleep(1000)) {
            try {
                using (SafeFileHandle h = CreateFile(@"\\.\Global\com.redhat.spice.0", 0xC0000000, 0, IntPtr.Zero, 3, 0, IntPtr.Zero))
                    if (!h.IsInvalid) using (FileStream s = new FileStream(h, FileAccess.ReadWrite, 1)) Serve(s);
            } catch (IOException) { } catch (InvalidDataException) { }
        }
    }
}
'@
# With administrator's rights, as Windows otherwise keeps it from scrolling their programs, such as Task Manager.
$me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
Register-ScheduledTask Harbor -Force -Action (New-ScheduledTaskAction "$at\harbor.exe") -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $me) `
    -Principal (New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest) `
    -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0 -Priority 4 -RestartCount 99 -RestartInterval (New-TimeSpan -Minutes 1))
Start-ScheduledTask Harbor
