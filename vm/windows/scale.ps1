# scale.ps1 PERCENT: makes text and buttons this large, as Settings > Display > Scale does.
param([int]$percent)
Add-Type @'
using System; using System.Runtime.InteropServices;
public class Scale {
    [StructLayout(LayoutKind.Sequential)] public struct Get { public int type, size; public long adapter; public int id, min, now, max; }
    [StructLayout(LayoutKind.Sequential)] public struct Set { public int type, size; public long adapter; public int id, value; }
    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(int flags, out int paths, out int modes);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(int flags, ref int paths, byte[] path, ref int modes, byte[] mode, IntPtr topology);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref Get g);
    [DllImport("user32.dll")] static extern int DisplayConfigSetDeviceInfo(ref Set s);
    public static string To(int percent) {
        int[] steps = {100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500};
        int paths, modes; GetDisplayConfigBufferSizes(2, out paths, out modes);
        byte[] path = new byte[paths * 72], mode = new byte[modes * 64];
        int e = QueryDisplayConfig(2, ref paths, path, ref modes, mode, IntPtr.Zero); if (e != 0 || paths < 1) return "no display " + e;
        Get g = new Get { type = -3, size = 32 }; g.adapter = BitConverter.ToInt64(path, 0); g.id = BitConverter.ToInt32(path, 8);
        e = DisplayConfigGetDeviceInfo(ref g); if (e != 0) return "can't ask " + e;
        string s = "recommended " + steps[-g.min] + ", was " + steps[g.now - g.min] + ", largest " + steps[g.max - g.min];
        if (percent == 0) return s;
        int want = Array.IndexOf(steps, percent) + g.min;
        Set t = new Set { type = -4, size = 24, adapter = g.adapter, id = g.id, value = want };
        return s + ", set " + percent + ": " + DisplayConfigSetDeviceInfo(ref t);
    }
}
'@
[Scale]::To($percent)
