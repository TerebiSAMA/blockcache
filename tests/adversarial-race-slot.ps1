# adversarial-race-slot.ps1 - slot overwrite / inverse publish race stress
# Uses raw read-only volume \\.\F: so source block number == offset/4096, allowing
# deterministic direct-map hash collisions. ASCII only.
$ErrorActionPreference = 'Continue'
. C:\bc\cachectl.ps1
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;

public static class AdvRace {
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
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, int inSize, IntPtr outBuf, int outSize, out int ret, IntPtr ov);

    public static uint PairA;
    public static uint PairB;
    public static int ByteA;
    public static int ByteB;
    public static int Scanned;

    static uint Slot(uint block, uint mask) {
        uint s = block;
        s ^= s >> 16;
        s *= 0x9E3779B1u;
        s &= mask;
        if (s == 0) s = 1;
        return s;
    }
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
    public static string PrepData(string path, int blocks) {
        using (System.IO.FileStream fs = new System.IO.FileStream(path, System.IO.FileMode.OpenOrCreate, System.IO.FileAccess.Write, System.IO.FileShare.Read)) {
            fs.SetLength((long)blocks * 4096L);
            byte[] block = new byte[4096];
            for (int i = 0; i < blocks; i++) {
                block[0] = (byte)((i % 251) + 1);
                fs.Position = (long)i * 4096L;
                fs.Write(block, 0, 4096);
            }
            fs.Flush(true);
        }
        return "prepped blocks=" + blocks;
    }
    public static string FindPairInExtent(uint startLcn, int blocks, uint mask) {
        int slots = (int)mask + 1;
        uint[] firstRaw = new uint[slots];
        byte[] firstByte = new byte[slots];
        bool[] used = new bool[slots];
        for (int i = 0; i < blocks; i++) {
            uint raw = (uint)((long)startLcn + i);
            int b = (i % 251) + 1;
            uint s = Slot(raw, mask);
            if (used[s]) {
                if ((int)firstByte[s] != b) {
                    PairA = firstRaw[s];
                    PairB = raw;
                    ByteA = (int)firstByte[s];
                    ByteB = b;
                    return string.Format("FOUND A={0}(0x{1:X2}) B={2}(0x{3:X2}) slot={4} i={5}",
                        PairA, ByteA, PairB, ByteB, s, i);
                }
            } else {
                used[s] = true;
                firstRaw[s] = raw;
                firstByte[s] = (byte)b;
            }
        }
        return "NOTFOUND-IN-EXTENT blocks=" + blocks;
    }
    public static string ProbeRaw(string rawPath, uint block) {
        IntPtr h = OpenRead(rawPath);
        if (h == new IntPtr(-1)) return "OPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        int b = ReadBlockFirst(h, (long)block * 4096L, buf);
        CloseHandle(h);
        VirtualFree(buf, UIntPtr.Zero, 0x8000);
        return "block=" + block + " result=" + b;
    }
    public static string FindPair(string rawPath, uint mask, int maxBlock) {
        IntPtr h = OpenRead(rawPath);
        if (h == new IntPtr(-1)) return "OPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        try {
            int slots = (int)mask + 1;
            uint[] firstBlock = new uint[slots];
            byte[] firstByte = new byte[slots];
            bool[] used = new bool[slots];
            int ok = 0, err = 0, firstErr = 0, diff = 0, coll = 0;
            for (uint block = 64; block < (uint)maxBlock; block++) {
                int b = ReadBlockFirst(h, (long)block * 4096L, buf);
                Scanned++;
                if (b < 0) { err++; if (firstErr == 0) firstErr = b; continue; }
                ok++;
                uint s = Slot(block, mask);
                if (used[s]) {
                    coll++;
                    if ((int)firstByte[s] != b) {
                        diff++;
                        PairA = firstBlock[s];
                        PairB = block;
                        ByteA = (int)firstByte[s];
                        ByteB = b;
                        return string.Format("FOUND A={0}(0x{1:X2}) B={2}(0x{3:X2}) slot={4} scanned={5} ok={6} err={7} coll={8}",
                            PairA, ByteA, PairB, ByteB, s, Scanned, ok, err, coll);
                    }
                } else {
                    used[s] = true;
                    firstBlock[s] = block;
                    firstByte[s] = (byte)b;
                }
            }
            return string.Format("NOTFOUND scanned={0} ok={1} err={2} firstErr={3} coll={4} diff={5}",
                Scanned, ok, err, firstErr, coll, diff);
        } finally {
            CloseHandle(h);
            VirtualFree(buf, UIntPtr.Zero, 0x8000);
        }
    }
    public static string Hammer(string rawPath, uint blockA, int byteA, uint blockB, int byteB, int iters, int nthreads) {
        IntPtr main = OpenRead(rawPath);
        if (main == new IntPtr(-1)) return "OPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr mainBuf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        int total = 0, bad = 0, sawA = 0, errs = 0, verifyBad = 0, iterBad = 0;
        try {
            for (int it = 0; it < iters; it++) {
                ReadBlockFirst(main, (long)blockB * 4096L, mainBuf);
                Thread.Sleep(12);
                ReadBlockFirst(main, (long)blockB * 4096L, mainBuf);
                Thread.Sleep(3);
                object gate = new object();
                int started = 0;
                bool[] stop = new bool[1];
                int[] agg = new int[4];
                Thread[] ts = new Thread[nthreads];
                for (int t = 0; t < nthreads; t++) {
                    ts[t] = new Thread(delegate() {
                        IntPtr h = OpenRead(rawPath);
                        IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                        lock (gate) { started++; }
                        int tot = 0, bd = 0, sa = 0, er = 0;
                        while (!stop[0]) {
                            int v = ReadBlockFirst(h, (long)blockB * 4096L, buf);
                            tot++;
                            if (v < 0) er++;
                            else if (v != byteB) {
                                bd++;
                                if (v == byteA) sa++;
                            }
                        }
                        CloseHandle(h);
                        VirtualFree(buf, UIntPtr.Zero, 0x8000);
                        lock (gate) { agg[0] += tot; agg[1] += bd; agg[2] += sa; agg[3] += er; }
                    });
                    ts[t].Start();
                }
                while (true) { lock (gate) { if (started >= nthreads) break; } Thread.Sleep(1); }
                Thread.Sleep(2);
                ReadBlockFirst(main, (long)blockA * 4096L, mainBuf);
                Thread.Sleep(35);
                stop[0] = true;
                foreach (Thread t in ts) t.Join();
                total += agg[0]; bad += agg[1]; sawA += agg[2]; errs += agg[3];
                if (agg[1] > 0) iterBad++;
                ReadBlockFirst(main, (long)blockB * 4096L, mainBuf);
                Thread.Sleep(5);
                int vb = ReadBlockFirst(main, (long)blockB * 4096L, mainBuf);
                if (vb != byteB) verifyBad++;
            }
            return string.Format("iters={0} threads={1} reads={2} bad={3} sawA={4} readErrors={5} badIters={6} verifyBad={7}",
                iters, nthreads, total, bad, sawA, errs, iterBad, verifyBad);
        } finally {
            CloseHandle(main);
            VirtualFree(mainBuf, UIntPtr.Zero, 0x8000);
        }
    }
    public static string PairBurst(string rawPath, string ctlPath, uint blockA, int byteA, uint blockB, int byteB, int iters) {
        IntPtr ctl = CreateFileW(ctlPath, 0xC0000000u, 3u, IntPtr.Zero, 3u, 0, IntPtr.Zero);
        if (ctl == new IntPtr(-1)) return "CTLOPENFAIL:" + Marshal.GetLastWin32Error();
        byte[] inv = new byte[4];
        uint invCode = (0x22u << 16) | ((0x800Au & 0xFFFFu) << 2);
        int mismatchA = 0, mismatchB = 0, invFail = 0, errs = 0;
        string firstDetail = "";
        try {
            for (int it = 0; it < iters; it++) {
                int ret;
                if (!DeviceIoControl(ctl, invCode, inv, 4, IntPtr.Zero, 0, out ret, IntPtr.Zero)) invFail++;
                int[] res = new int[2];
                Thread t1 = new Thread(delegate() {
                    IntPtr h = OpenRead(rawPath);
                    if (h == new IntPtr(-1)) { res[0] = -1; return; }
                    IntPtr b = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                    res[0] = ReadBlockFirst(h, (long)blockA * 4096L, b);
                    CloseHandle(h); VirtualFree(b, UIntPtr.Zero, 0x8000);
                });
                Thread t2 = new Thread(delegate() {
                    IntPtr h = OpenRead(rawPath);
                    if (h == new IntPtr(-1)) { res[1] = -1; return; }
                    IntPtr b = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                    res[1] = ReadBlockFirst(h, (long)blockB * 4096L, b);
                    CloseHandle(h); VirtualFree(b, UIntPtr.Zero, 0x8000);
                });
                t1.Start(); t2.Start(); t1.Join(); t2.Join();
                if (res[0] < 0 || res[1] < 0) errs++;
                Thread.Sleep(35);
                IntPtr h2 = OpenRead(rawPath);
                IntPtr b2 = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
                int va = ReadBlockFirst(h2, (long)blockA * 4096L, b2);
                int vb = ReadBlockFirst(h2, (long)blockB * 4096L, b2);
                CloseHandle(h2); VirtualFree(b2, UIntPtr.Zero, 0x8000);
                if (va != byteA) {
                    mismatchA++;
                    if (firstDetail.Length == 0) firstDetail = string.Format("iter={0} A read byte=0x{1:X2} expected=0x{2:X2}", it, va, byteA);
                }
                if (vb != byteB) {
                    mismatchB++;
                    if (firstDetail.Length == 0) firstDetail = string.Format("iter={0} B read byte=0x{1:X2} expected=0x{2:X2}", it, vb, byteB);
                }
            }
            return string.Format("iters={0} mismatchA={1} mismatchB={2} invFail={3} readErrors={4} detail={5}",
                iters, mismatchA, mismatchB, invFail, errs, firstDetail);
        } finally {
            CloseHandle(ctl);
        }
    }
}
'@
function Log([string]$s) { Write-Output ("[ADV-RACE] " + $s) }
try {
    Log ("START time=" + (Get-Date -Format 'o'))
    $vid = Attach-BCVolume -Path '\??\F:'
    Log ("ATTACH F: -> VolumeId=$vid")
    try { $info = Get-BCL2Info -VolumeId $vid; if ($info.Ready -eq 1) { Log (Close-BCL2 -VolumeId $vid); Start-Sleep -Milliseconds 300 } } catch { Log ("pre-close err: " + $_.Exception.Message) }

    $raw = '\\.\F:'
    $mask = 65535
    Log ("PREP " + [AdvRace]::PrepData('F:\adv-big.bin', 131072))
    $q = & fsutil file queryextents F:\adv-big.bin 2>&1
    $q | ForEach-Object { Log ("EXT " + $_) }
    $lcnHex = $null; $lenHex = $null
    foreach ($line in $q) {
        if ("$line" -match 'VCN:\s*0x0\b.*0x([0-9a-fA-F]+)\s+LCN:\s*0x([0-9a-fA-F]+)') {
            $lenHex = $Matches[1]; $lcnHex = $Matches[2]; break
        }
    }
    if (-not $lcnHex) { throw "failed to parse first extent" }
    $startLcn = [Convert]::ToUInt32($lcnHex, 16)
    $extBlocks = [Convert]::ToInt32($lenHex, 16)
    Log ("EXTENT first startLcn={0} blocks={1}" -f $startLcn,$extBlocks)
    $r = [AdvRace]::FindPairInExtent($startLcn, $extBlocks, $mask)
    Log ("PAIR " + $r)
    if ($r.StartsWith('FOUND')) {
        Log ("PROBE " + [AdvRace]::ProbeRaw($raw, [AdvRace]::PairA) + " / " + [AdvRace]::ProbeRaw($raw, [AdvRace]::PairB))
    } else {
        Log ("FALLBACK " + [AdvRace]::FindPair($raw, $mask, 8192))
    }
    if (-not $r.StartsWith('FOUND')) { throw "no colliding pair found" }
    $blockA = [AdvRace]::PairA; $blockB = [AdvRace]::PairB
    $byteA = [AdvRace]::ByteA; $byteB = [AdvRace]::ByteB

    $l2 = 'C:\bc\adv-race-l2.bin'
    if (Test-Path $l2) { Remove-Item $l2 -Force }
    $fs = [System.IO.File]::Create($l2); $fs.SetLength(314572800); $fs.Close()
    Log (Open-BCL2 -Path '\??\C:\bc\adv-race-l2.bin' -VolumeId $vid)
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO TotalBlocks={0} UsedBytes={1} Ready={2}" -f $info.TotalBlocks,$info.UsedBytes,$info.Ready)
    if ($info.TotalBlocks -ne 65536) { throw "unexpected TotalBlocks=$($info.TotalBlocks)" }
    Reset-BCStats -VolumeId $vid | Out-Null

    Log ("PHASE A: slot overwrite hammer A={0}(0x{1:X2}) B={2}(0x{3:X2})" -f $blockA,$byteA,$blockB,$byteB)
    $h = [AdvRace]::Hammer($raw, $blockA, $byteA, $blockB, $byteB, 120, 6)
    Log ("HAMMER RESULT " + $h)

    Log "PHASE B: pair burst (two cold reads same slot after invalidation)"
    $pb = [AdvRace]::PairBurst($raw, '\\.\BlockCacheCtrl', $blockA, $byteA, $blockB, $byteB, 150)
    Log ("PAIRBURST RESULT " + $pb)

    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO end UsedBytes={0} Ready={1}" -f $info.UsedBytes,$info.Ready)
    Log (Close-BCL2 -VolumeId $vid)
} catch {
    Log ("ERROR: " + $_.Exception.Message)
}
Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
