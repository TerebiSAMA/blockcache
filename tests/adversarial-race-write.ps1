# adversarial-race-write.ps1 - concurrent direct reads + write, check stale hit after write
$ErrorActionPreference = 'Continue'
. C:\bc\cachectl.ps1
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

public static class AdvStale {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(IntPtr h, IntPtr buf, int n, out int got, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(IntPtr h, IntPtr buf, int n, out int wrote, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(IntPtr h, long dist, out long np, uint method);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint prot);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint freeType);

    static IntPtr OpenRead(string path) {
        return CreateFileW(path, 0x80000000u, 7u, IntPtr.Zero, 3u, 0x20000000u, IntPtr.Zero);
    }
    static IntPtr OpenWrite(string path) {
        return CreateFileW(path, 0xC0000000u, 7u, IntPtr.Zero, 3u, 0xA0000000u, IntPtr.Zero);
    }
    static int ReadBlockFirst(IntPtr h, long offset, IntPtr buf) {
        long np;
        if (!SetFilePointerEx(h, offset, out np, 0)) return -Marshal.GetLastWin32Error();
        int got;
        if (!ReadFile(h, buf, 4096, out got, IntPtr.Zero)) return -Marshal.GetLastWin32Error();
        if (got < 1) return -9999;
        return (int)Marshal.ReadByte(buf, 0) & 0xFF;
    }
    static int WriteBlock(IntPtr h, long offset, IntPtr buf) {
        long np;
        if (!SetFilePointerEx(h, offset, out np, 0)) return -Marshal.GetLastWin32Error();
        int wrote;
        if (!WriteFile(h, buf, 4096, out wrote, IntPtr.Zero)) return -Marshal.GetLastWin32Error();
        if (wrote != 4096) return -8888;
        return 0;
    }
    static IntPtr MakeFillBuffer(byte fill) {
        IntPtr b = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        for (int i = 0; i < 4096; i++) Marshal.WriteByte(b, i, fill);
        return b;
    }
    public static string Stress(string path, int iters, int nthreads) {
        IntPtr w = OpenWrite(path);
        if (w == new IntPtr(-1)) return "WRITEOPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr bufA = MakeFillBuffer(0x41);
        IntPtr bufB = MakeFillBuffer(0x42);
        IntPtr rbuf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        if (rbuf == IntPtr.Zero) return "ALLOCFAIL";
        long totalReads = 0;
        int readErrors = 0, writeErrors = 0;
        int mismatch1 = 0, mismatch2 = 0, mismatchLater = 0;
        string firstDetail = "";
        try {
            // initialize block 0 = A, warm cache with A by reading twice
            int wr = WriteBlock(w, 0, bufA);
            if (wr != 0) return "INITWRITEFAIL:" + wr;
            Thread.Sleep(50);
            ReadBlockFirst(w, 0, rbuf);
            Thread.Sleep(50);
            ReadBlockFirst(w, 0, rbuf);
            Thread.Sleep(20);
            for (int it = 0; it < iters; it++) {
                byte val = (it % 2 == 0) ? (byte)0x42 : (byte)0x41;
                IntPtr wbuf = (it % 2 == 0) ? bufB : bufA;
                object gate = new object();
                int started = 0;
                bool[] stop = new bool[1];
                long[] agg = new long[2];
                Thread[] ts = new Thread[nthreads];
                for (int t = 0; t < nthreads; t++) {
                    ts[t] = new Thread(delegate() {
                        IntPtr rh = OpenRead(path);
                        if (rh == new IntPtr(-1)) { lock (gate) { agg[1]++; started++; } return; }
                        IntPtr b = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                        lock (gate) { started++; }
                        long cnt = 0; int err = 0;
                        while (!stop[0]) {
                            int v = ReadBlockFirst(rh, 0, b);
                            cnt++;
                            if (v < 0) err++;
                        }
                        CloseHandle(rh); VirtualFree(b, UIntPtr.Zero, 0x8000);
                        lock (gate) { agg[0] += cnt; agg[1] += err; }
                    });
                    ts[t].Start();
                }
                while (true) { lock (gate) { if (started >= nthreads) break; } Thread.Sleep(1); }
                Thread.Sleep(1);
                int wres = WriteBlock(w, 0, wbuf);
                if (wres != 0) writeErrors++;
                Thread.Sleep(2);
                stop[0] = true;
                foreach (Thread t in ts) t.Join();
                totalReads += agg[0]; readErrors += (int)agg[1];
                Thread.Sleep(5);
                int r1 = ReadBlockFirst(w, 0, rbuf);
                Thread.Sleep(10);
                int r2 = ReadBlockFirst(w, 0, rbuf);
                if (r1 != (int)val) {
                    mismatch1++;
                    if (firstDetail.Length == 0) firstDetail = string.Format("iter={0} expected=0x{1:X2} r1=0x{2:X2} r2=0x{3:X2}", it, val, r1, r2);
                }
                if (r2 != (int)val) {
                    mismatch2++;
                    if (firstDetail.Length == 0) firstDetail = string.Format("iter={0} expected=0x{1:X2} r1=0x{2:X2} r2=0x{3:X2}", it, val, r1, r2);
                    int rl = ReadBlockFirst(w, 0, rbuf);
                    if (rl != (int)val) mismatchLater++;
                }
            }
            return string.Format("iters={0} threads={1} reads={2} readErrors={3} writeErrors={4} mismatch1={5} mismatch2={6} mismatchLater={7} detail={8}",
                iters, nthreads, totalReads, readErrors, writeErrors, mismatch1, mismatch2, mismatchLater, firstDetail);
        } finally {
            CloseHandle(w);
            VirtualFree(bufA, UIntPtr.Zero, 0x8000);
            VirtualFree(bufB, UIntPtr.Zero, 0x8000);
            VirtualFree(rbuf, UIntPtr.Zero, 0x8000);
        }
    }
}
'@
function Log([string]$s) { Write-Output ("[ADV-WRITE] " + $s) }
try {
    Log ("START time=" + (Get-Date -Format 'o'))
    $vid = Attach-BCVolume -Path '\??\F:'
    Log ("ATTACH F: -> VolumeId=$vid")
    try { $info = Get-BCL2Info -VolumeId $vid; if ($info.Ready -eq 1) { Log (Close-BCL2 -VolumeId $vid); Start-Sleep -Milliseconds 300 } } catch { Log ("pre-close err: " + $_.Exception.Message) }

    $target = 'F:\adv-stale.bin'
    $fs = [System.IO.File]::Create($target); $fs.SetLength(8MB); $fs.Close()
    $l2 = 'C:\bc\adv-stale-l2.bin'
    if (Test-Path $l2) { Remove-Item $l2 -Force }
    $fs = [System.IO.File]::Create($l2); $fs.SetLength(314572800); $fs.Close()
    Log (Open-BCL2 -Path '\??\C:\bc\adv-stale-l2.bin' -VolumeId $vid)
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO TotalBlocks={0} UsedBytes={1} Ready={2}" -f $info.TotalBlocks,$info.UsedBytes,$info.Ready)
    Reset-BCStats -VolumeId $vid | Out-Null
    Log "STRESS start"
    $res = [AdvStale]::Stress($target, 300, 6)
    Log ("STRESS RESULT " + $res)
    $st = @{}
    foreach ($s in @(Get-BCStats -VolumeId $vid)) {
        if ($null -ne $s -and $s.PSObject.Properties['Counter'] -and $null -ne $s.Counter) {
            $st[[string]$s.Counter] = $s.Value
        }
    }
    Log ("STATS Read={0} Hit={1} Miss={2} Write={3} Inval={4} L2R={5} L2W={6} L2Pop={7} L2Err={8} Bypass={9}" -f $st['ReadCount'],$st['ReadHitCount'],$st['ReadMissCount'],$st['WriteCount'],$st['InvalidatedBlocks'],$st['L2ReadCount'],$st['L2WriteCount'],$st['L2PopulateCount'],$st['L2Errors'],$st['BypassCount'])
    Log (Close-BCL2 -VolumeId $vid)
} catch {
    Log ("ERROR: " + $_.Exception.Message)
}
Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
