# adversarial-race-lifecycle.ps1 - concurrent raw reads + OPEN/CLOSE/GET_L2INFO churn
$ErrorActionPreference = 'Continue'
. C:\bc\cachectl.ps1
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class AdvLife {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr h, IntPtr buf, int n, out int got, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(IntPtr h, long dist, out long np, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, int inLen, byte[] outBuf, int outLen, out int ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint prot);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint freeType);

    const uint IOCTL_OPEN_L2 = 0x8007;
    const uint IOCTL_CLOSE_L2 = 0x8008;
    const uint IOCTL_GET_L2INFO = 0x8009;
    static uint Code(uint func) { return (0x22u << 16) | (func << 2); }

    static IntPtr OpenCtrl() { return CreateFileW(@"\\.\BlockCacheCtrl", 0xC0000000u, 0, IntPtr.Zero, 3, 0, IntPtr.Zero); }
    static IntPtr OpenRead(string path) { return CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0x20000000u, IntPtr.Zero); }
    static int Ioctl(uint code, byte[] inBuf, byte[] outBuf) {
        IntPtr h = OpenCtrl();
        if (h == new IntPtr(-1)) return -Marshal.GetLastWin32Error();
        int ret;
        bool ok = DeviceIoControl(h, Code(code), inBuf, inBuf == null ? 0 : inBuf.Length,
                                  outBuf, outBuf == null ? 0 : outBuf.Length, out ret, IntPtr.Zero);
        int err = ok ? 0 : Marshal.GetLastWin32Error();
        CloseHandle(h);
        return err;
    }
    static int OpenL2(string path) {
        byte[] pb = Encoding.Unicode.GetBytes(path);
        byte[] inb = new byte[4 + pb.Length];
        BitConverter.GetBytes(pb.Length).CopyTo(inb, 0);
        pb.CopyTo(inb, 4);
        return Ioctl(IOCTL_OPEN_L2, inb, null);
    }
    static int CloseL2(int vid) {
        byte[] inb = new byte[8];
        BitConverter.GetBytes(vid).CopyTo(inb, 0);
        return Ioctl(IOCTL_CLOSE_L2, inb, null);
    }
    static int InfoL2(int vid, out long used) {
        byte[] inb = new byte[8];
        BitConverter.GetBytes(vid).CopyTo(inb, 0);
        byte[] outb = new byte[32];
        int e = Ioctl(IOCTL_GET_L2INFO, inb, outb);
        used = e == 0 ? BitConverter.ToInt64(outb, 8) : -1;
        return e;
    }
    static int ReadBlockFirst(IntPtr h, long offset, IntPtr buf) {
        long np;
        if (!SetFilePointerEx(h, offset, out np, 0)) return -Marshal.GetLastWin32Error();
        int got;
        if (!ReadFile(h, buf, 4096, out got, IntPtr.Zero)) return -Marshal.GetLastWin32Error();
        if (got < 1) return -9999;
        return (int)Marshal.ReadByte(buf, 0) & 0xFF;
    }
    public static string Populate(string rawPath, int startBlock, int count) {
        IntPtr h = OpenRead(rawPath);
        if (h == new IntPtr(-1)) return "OPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        try {
            byte[] eb = new byte[count];
            for (int i = 0; i < count; i++) {
                int v = ReadBlockFirst(h, (long)(startBlock + i) * 4096L, buf);
                if (v < 0) return "READFAIL:" + v;
                eb[i] = (byte)v;
            }
            return "populated " + count + " first=" + eb[0] + " last=" + eb[count - 1];
        } finally {
            CloseHandle(h);
            VirtualFree(buf, UIntPtr.Zero, 0x8000);
        }
    }

    static volatile bool stop;
    static Thread[] threads;
    static long reads, readErrors, wrong;
    static long openOk, openBusy, openErr, closeOk, closeErr, infoOk, infoErr;
    static long lastErr;
    static byte[] expected;
    static int vid;
    static string l2Path;

    public static void Start(string path, int volumeId, string rawPath, int startBlock, int count, int nreaders, int nchurn, int ninfo) {
        stop = false; reads = readErrors = wrong = 0;
        openOk = openBusy = openErr = closeOk = closeErr = infoOk = infoErr = 0; lastErr = 0;
        vid = volumeId; l2Path = path;
        expected = new byte[count];
        IntPtr hp = OpenRead(rawPath);
        IntPtr bp = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        for (int i = 0; i < count; i++) expected[i] = (byte)ReadBlockFirst(hp, (long)(startBlock + i) * 4096L, bp);
        CloseHandle(hp); VirtualFree(bp, UIntPtr.Zero, 0x8000);
        threads = new Thread[nreaders + nchurn + ninfo];
        int ti = 0;
        for (int n = 0; n < nreaders; n++) {
            threads[ti++] = new Thread(delegate() {
                IntPtr h = OpenRead(rawPath);
                if (h == new IntPtr(-1)) { Interlocked.Increment(ref readErrors); return; }
                IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                try {
                    while (!stop) {
                        for (int i = 0; i < count; i++) {
                            int v = ReadBlockFirst(h, (long)(startBlock + i) * 4096L, buf);
                            Interlocked.Increment(ref reads);
                            if (v < 0) Interlocked.Increment(ref readErrors);
                            else if (v != (int)expected[i]) Interlocked.Increment(ref wrong);
                        }
                    }
                } finally {
                    CloseHandle(h);
                    VirtualFree(buf, UIntPtr.Zero, 0x8000);
                }
            });
        }
        for (int n = 0; n < nchurn; n++) {
            threads[ti++] = new Thread(delegate() {
                while (!stop) {
                    int e = OpenL2(l2Path);
                    if (e == 0) {
                        Interlocked.Increment(ref openOk);
                        e = CloseL2(vid);
                        if (e == 0) Interlocked.Increment(ref closeOk);
                        else { Interlocked.Increment(ref closeErr); Interlocked.Exchange(ref lastErr, e); }
                    } else if (e == 170) {
                        Interlocked.Increment(ref openBusy);
                    } else {
                        Interlocked.Increment(ref openErr);
                        Interlocked.Exchange(ref lastErr, e);
                    }
                }
            });
        }
        for (int n = 0; n < ninfo; n++) {
            threads[ti++] = new Thread(delegate() {
                while (!stop) {
                    long used;
                    int e = InfoL2(vid, out used);
                    if (e == 0) Interlocked.Increment(ref infoOk);
                    else { Interlocked.Increment(ref infoErr); Interlocked.Exchange(ref lastErr, e); }
                }
            });
        }
        foreach (Thread t in threads) t.Start();
    }
    public static string Stop() {
        stop = true;
        foreach (Thread t in threads) if (t != null) t.Join();
        return string.Format("reads={0} readErrors={1} wrongData={2} openOk={3} openBusy={4} openErr={5} closeOk={6} closeErr={7} infoOk={8} infoErr={9} lastErr={10}",
            reads, readErrors, wrong, openOk, openBusy, openErr, closeOk, closeErr, infoOk, infoErr, lastErr);
    }
}
'@
function Log([string]$s) { Write-Output ("[ADV-LIFE] " + $s) }
try {
    Log ("START time=" + (Get-Date -Format 'o'))
    $vid = Attach-BCVolume -Path '\??\F:'
    Log ("ATTACH F: -> VolumeId=$vid")
    try { $info = Get-BCL2Info -VolumeId $vid; if ($info.Ready -eq 1) { Log (Close-BCL2 -VolumeId $vid); Start-Sleep -Milliseconds 300 } } catch { Log ("pre-close err: " + $_.Exception.Message) }

    $l2 = 'C:\bc\adv-life-l2.bin'
    if (Test-Path $l2) { Remove-Item $l2 -Force }
    $fs = [System.IO.File]::Create($l2); $fs.SetLength(314572800); $fs.Close()
    $startBlock = 5518
    $count = 256
    Log ("POPULATE " + [AdvLife]::Populate('\\.\F:', $startBlock, $count))

    for ($round = 1; $round -le 3; $round++) {
        Log ("ROUND $round begin")
        [AdvLife]::Start('\??\C:\bc\adv-life-l2.bin', $vid, '\\.\F:', $startBlock, $count, 6, 2, 2)
        Start-Sleep -Seconds 10
        Log ("ROUND $round stats " + [AdvLife]::Stop())
        Start-Sleep -Milliseconds 300
        try { Log ([string](Close-BCL2 -VolumeId $vid)) } catch { Log ("post-close err: " + $_.Exception.Message) }
        $st = sc.exe query bcok3 | Out-String
        Log ("ROUND $round SVC " + (($st -replace "`r?`n",' ') -replace '\s+',' '))
    }
} catch {
    Log ("ERROR: " + $_.Exception.Message)
}
Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
