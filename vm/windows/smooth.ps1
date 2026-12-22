# Makes the pointer and scrolling smooth, and shares the clipboard with the Mac. Runs once, as the user with administrator's rights, at Windows' first start.
$at = "$env:ProgramFiles\Harbor"
# Windows' own text and cross pointers only invert what's below them. The screen's driver can't hand those to the Mac, so
# Windows would draw them into the picture, where they trail behind the mouse. These ones have colors.
$key = 'HKCU:\Control Panel\Cursors'
Set-ItemProperty $key IBeam "$at\ibeam.cur" -Type ExpandString
Set-ItemProperty $key Crosshair "$at\crosshair.cur" -Type ExpandString
# File Explorer opens on This PC, where the folders the Mac shares are, as drives.
Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' LaunchTo 1 -Type DWord

# The mouse's driver only knows whole notches of a wheel, so Harbor sends scrolling to this program, which also
# copies the clipboard each way.
Stop-ScheduledTask Harbor -ErrorAction SilentlyContinue
Get-Process harbor -ErrorAction SilentlyContinue | ForEach-Object { $_.Kill(); $_.WaitForExit() }
Remove-Item "$at\harbor.exe" -ErrorAction SilentlyContinue
Add-Type -IgnoreWarnings -OutputType WindowsApplication -OutputAssembly "$at\harbor.exe" -ReferencedAssemblies System.Windows.Forms, System.Drawing @'
using System; using System.Collections.Generic; using System.Drawing; using System.Drawing.Imaging; using System.IO;
using System.Runtime.InteropServices; using System.Text; using System.Threading; using System.Windows.Forms; using Microsoft.Win32.SafeHandles;
static class Harbor {
    struct Mouse { public int x, y, data, flags, time; public IntPtr extra; }
    struct Input { public int type; public Mouse mouse; }
    [DllImport("user32.dll")] static extern uint SendInput(int count, Input[] inputs, int size);
    [DllImport("user32.dll")] static extern bool SystemParametersInfo(int action, int a, IntPtr b, int flags);
    [DllImport("user32.dll")] static extern uint GetClipboardSequenceNumber();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string name, uint access, int share, IntPtr security, int how, int flags, IntPtr template);

    // The SPICE agent's protocol, on the port the Linux desktops have for the clipboard (DesktopClipboard.swift): each
    // message has a chunk's header and its own. 4 is what's on a clipboard, 6 asks who is here, 7 says what one has and
    // 8 asks for it; 100 is Harbor's own: "I scroll", and how far.
    const int Clip = 4, Who = 6, Grab = 7, Ask = 8, Scroll = 100, Headers = 28, Text = 1, Png = 2;
    const int Abilities = 1 << 5 | 1 << 6;  // the clipboard on demand, with selections
    static Stream port;
    static readonly object writing = new object(), state = new object();
    static bool connected;
    static uint seen;  // the clipboard's number the Mac knows about
    static List<int> wanted = new List<int>();  // asked from the Mac and not yet come
    static Dictionary<int, byte[]> got = new Dictionary<int, byte[]>();

    static byte[] Read(Stream s, int n) {
        byte[] b = new byte[n];
        for (int at = 0; at < n;) { int k = s.Read(b, at, n - at); if (k == 0) Thread.Sleep(50); at += k; }
        return b;
    }
    // A whole message, from its chunks.
    static byte[] Next(Stream s) {
        MemoryStream all = new MemoryStream();
        for (;;) {
            int n = BitConverter.ToInt32(Read(s, 8), 4);
            if (n < 0 || n > 64 << 20) throw new InvalidDataException();
            all.Write(Read(s, n), 0, n);
            if (all.Length < 20) continue;
            long size = 20 + (long)BitConverter.ToUInt32(all.GetBuffer(), 16);
            if (size > (64 << 20) + 20) throw new InvalidDataException();
            if (all.Length >= size) return all.ToArray();
        }
    }
    static void Send(int type, int[] words, byte[] more) {
        int n = words.Length * 4 + (more == null ? 0 : more.Length);
        byte[] m = new byte[Headers + n];
        int[] head = { 1, 20 + n, 1, type, 0, 0, n };
        for (int k = 0; k < head.Length; k++) Buffer.BlockCopy(BitConverter.GetBytes(head[k]), 0, m, 4 * k, 4);
        for (int k = 0; k < words.Length; k++) Buffer.BlockCopy(BitConverter.GetBytes(words[k]), 0, m, Headers + 4 * k, 4);
        if (more != null) Buffer.BlockCopy(more, 0, m, Headers + words.Length * 4, more.Length);
        lock (writing) { port.Write(m, 0, m.Length); port.Flush(); }
    }
    static void Hello(int ask) {
        Send(Scroll, new int[0], null);
        Send(Who, new[] { ask, Abilities }, null);
    }
    static void Wheel(int flag, int by) {
        if (by != 0) SendInput(1, new[] { new Input { mouse = new Mouse { data = by, flags = flag } } }, Marshal.SizeOf(typeof(Input)));
    }

    static void Serve(Stream s) {
        port = s;
        lock (state) { connected = false; seen = 0; }
        wanted.Clear();
        Hello(1);
        for (;;) {
            byte[] m = Next(s);
            int type = BitConverter.ToInt32(m, 4);
            int[] w = new int[Math.Min((m.Length - 20) / 4, 16)];
            for (int k = 0; k < w.Length; k++) w[k] = BitConverter.ToInt32(m, 20 + 4 * k);
            if (type == Scroll && w.Length >= 2) { Wheel(0x1000, w[0]); Wheel(0x800, w[1]); continue; }
            if (type == Who) {
                if (w.Length > 0 && w[0] != 0) Hello(0);
                lock (state) { connected = true; seen = 0; }
                continue;
            }
            if (w.Length == 0 || (w[0] & 0xFF) != 0) continue;  // not the clipboard, but the text that's selected
            if (type == Grab) {
                got.Clear();
                wanted.Clear();
                foreach (int k in new[] { Text, Png }) if (Array.IndexOf(w, k, 1) > 0) wanted.Add(k);
                foreach (int k in wanted) Send(Ask, new[] { 0, k }, null);
            } else if (type == Ask && w.Length > 1) {
                byte[] d = Contents(w[1]);
                Send(Clip, new[] { 0, d == null ? 0 : w[1] }, d);
            } else if (type == Clip && w.Length > 1 && wanted.Count > 0) {
                int k = w[1] == 0 ? wanted[0] : w[1];  // an answer without a type is for the first one asked
                if (!wanted.Remove(k)) continue;
                if (w[1] != 0) { byte[] d = new byte[m.Length - 28]; Buffer.BlockCopy(m, 28, d, 0, d.Length); got[k] = d; }  // after the selection and the type
                if (wanted.Count == 0) Take();
            }
        }
    }

    static byte[] Contents(int kind) {
        try {
            if (kind == Text && Clipboard.ContainsText()) return Encoding.UTF8.GetBytes(Clipboard.GetText().Replace("\r\n", "\n"));
            if (kind != Png) return null;
            MemoryStream png = Clipboard.GetData("PNG") as MemoryStream;
            if (png != null) return png.ToArray();
            Image image = Clipboard.GetImage();
            if (image != null) using (MemoryStream o = new MemoryStream()) { image.Save(o, ImageFormat.Png); return o.ToArray(); }
        } catch (ExternalException) { }
        return null;
    }
    // What the Mac's clipboard has, on Windows'.
    static void Take() {
        byte[] text, png;
        got.TryGetValue(Text, out text);
        got.TryGetValue(Png, out png);
        got.Clear();
        DataObject o = new DataObject();
        if (text != null && text.Length > 0) o.SetText(Encoding.UTF8.GetString(text).Replace("\r\n", "\n").Replace("\n", "\r\n"));
        if (png != null && png.Length > 0) { o.SetData("PNG", false, new MemoryStream(png)); o.SetImage(new Bitmap(new MemoryStream(png))); }
        if (o.GetFormats().Length == 0) return;
        lock (state) {
            try { Clipboard.SetDataObject(o, true, 5, 100); } catch (ExternalException) { }
            seen = GetClipboardSequenceNumber();
        }
    }
    // Windows doesn't say when its clipboard changes to a program without a window.
    static void Watch() {
        for (;; Thread.Sleep(500)) {
            List<int> kinds = new List<int> { 0 };
            lock (state) {
                uint now = GetClipboardSequenceNumber();
                if (!connected || now == seen) continue;
                seen = now;
                try {
                    if (Clipboard.ContainsText()) kinds.Add(Text);
                    if (Clipboard.ContainsImage() || Clipboard.ContainsData("PNG")) kinds.Add(Png);
                } catch (ExternalException) { seen = 0; continue; }
            }
            if (kinds.Count > 1) try { Send(Grab, kinds.ToArray(), null); } catch (Exception) { }
        }
    }

    [STAThread] static void Main() {
        SystemParametersInfo(0x57, 0, IntPtr.Zero, 0);  // takes the pointers from the registry
        Thread watch = new Thread(Watch) { IsBackground = true };
        watch.SetApartmentState(ApartmentState.STA);  // which Windows' clipboard needs
        watch.Start();
        for (;; Thread.Sleep(1000)) {
            try {
                // Overlapped, as Windows otherwise holds a write until a read that waits is done.
                using (SafeFileHandle h = CreateFile(@"\\.\Global\com.redhat.spice.0", 0xC0000000, 0, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero))
                    if (!h.IsInvalid) using (FileStream s = new FileStream(h, FileAccess.ReadWrite, 1, true)) Serve(s);
            } catch (IOException) { } catch (InvalidDataException) { }
            lock (state) connected = false;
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
