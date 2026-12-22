# adversarial-race-close.ps1 - concurrent raw reads + CLOSE_L2 race stress
$ErrorActionPreference = 'Continue'
. C:\bc\cachectl.ps1
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

public static class AdvClose {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr h, IntPtr buf, int n, out int got, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(IntPtr h, long dist, out long np, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint prot);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint freeType);

    static volatile bool stopFlag;
    static Thread[] workers;
    static long totalReads;
    static int readErrors;
    static int wrongData;
    static byte[] expected;

    static IntPtr OpenRead(string path) {
        return CreateFileW(path, 0x80000000u, 3u, IntPtr.Zero, 3u, 0x20000000u, IntPtr.Zero);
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
    public static void Start(string rawPath, int startBlock, int count, int nthreads) {
        stopFlag = false;
        totalReads = 0; readErrors = 0; wrongData = 0;
        expected = new byte[count];
        IntPtr hp = OpenRead(rawPath);
        IntPtr bp = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        for (int i = 0; i < count; i++) expected[i] = (byte)ReadBlockFirst(hp, (long)(startBlock + i) * 4096L, bp);
        CloseHandle(hp); VirtualFree(bp, UIntPtr.Zero, 0x8000);
        workers = new Thread[nthreads];
        for (int t = 0; t < nthreads; t++) {
            workers[t] = new Thread(delegate() {
                IntPtr h = OpenRead(rawPath);
                if (h == new IntPtr(-1)) { Interlocked.Increment(ref readErrors); return; }
                IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                try {
                    while (!stopFlag) {
                        for (int i = 0; i < count; i++) {
                            int v = ReadBlockFirst(h, (long)(startBlock + i) * 4096L, buf);
                            Interlocked.Increment(ref totalReads);
                            if (v < 0) Interlocked.Increment(ref readErrors);
                            else if (v != (int)expected[i]) Interlocked.Increment(ref wrongData);
                        }
                    }
                } finally {
                    CloseHandle(h);
                    VirtualFree(buf, UIntPtr.Zero, 0x8000);
                }
            });
            workers[t].Start();
        }
    }
    public static string Stop() {
        stopFlag = true;
        if (workers != null) foreach (Thread t in workers) if (t != null) t.Join();
        return string.Format("reads={0} readErrors={1} wrongData={2}", totalReads, readErrors, wrongData);
    }
}
'@
function Log([string]$s) { Write-Output ("[ADV-CLOSE] " + $s) }
try {
    Log ("START time=" + (Get-Date -Format 'o'))
    $vid = Attach-BCVolume -Path '\??\F:'
    Log ("ATTACH F: -> VolumeId=$vid")
    try { $info = Get-BCL2Info -VolumeId $vid; if ($info.Ready -eq 1) { Log (Close-BCL2 -VolumeId $vid); Start-Sleep -Milliseconds 300 } } catch { Log ("pre-close err: " + $_.Exception.Message) }

    $l2 = 'C:\bc\adv-close-l2.bin'
    if (Test-Path $l2) { Remove-Item $l2 -Force }
    $fs = [System.IO.File]::Create($l2); $fs.SetLength(314572800); $fs.Close()
    $startBlock = 5518
    $count = 256
    Log ("POPULATE " + [AdvClose]::Populate('\\.\F:', $startBlock, $count))

    for ($round = 1; $round -le 6; $round++) {
        Log ("ROUND $round OPEN")
        try { Log ([string](Open-BCL2 -Path '\??\C:\bc\adv-close-l2.bin' -VolumeId $vid)) } catch { Log ("open err: " + $_.Exception.Message) }
        $info = Get-BCL2Info -VolumeId $vid
        Log ("ROUND $round L2INFO UsedBytes={0} Ready={1}" -f $info.UsedBytes,$info.Ready)
        Reset-BCStats -VolumeId $vid | Out-Null
        Log ("ROUND $round POP " + [AdvClose]::Populate('\\.\F:', $startBlock, $count))
        Start-Sleep -Milliseconds 100
        [AdvClose]::Start('\\.\F:', $startBlock, $count, 8)
        Start-Sleep -Milliseconds 15
        Log ("ROUND $round CLOSE begin")
        try { Log ([string](Close-BCL2 -VolumeId $vid)) } catch { Log ("close err: " + $_.Exception.Message) }
        Start-Sleep -Milliseconds 25
        $st = [AdvClose]::Stop()
        Log ("ROUND $round HAMMER $st")
        try { $v = Get-BCVersion; Log ("ROUND $round GET_VERSION after close = " + [System.BitConverter]::ToString($v)) } catch { Log ("ROUND $round version err: " + $_.Exception.Message) }
        $st = sc.exe query bcok3 | Out-String
        Log ("ROUND $round SVC " + (($st -replace "`r?`n",' ') -replace '\s+',' '))
    }
} catch {
    Log ("ERROR: " + $_.Exception.Message)
}
Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
