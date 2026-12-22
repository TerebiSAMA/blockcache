# adversarial-index.ps1 - deterministic test: stale valid slots survive a magic mismatch
# and reappear after the driver rewrites only slot0 magic. ASCII only.
$ErrorActionPreference = 'Continue'
. C:\bc\cachectl.ps1
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class AdvRead {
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
    public static string ReadFirst(string path, long offset) {
        IntPtr h = CreateFileW(path, 0x80000000u, 3, IntPtr.Zero, 3, 0x20000000u, IntPtr.Zero);
        if (h == new IntPtr(-1)) return "OPENFAIL:" + Marshal.GetLastWin32Error();
        IntPtr buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)4096, 0x3000, 0x04);
        try {
            long np;
            if (!SetFilePointerEx(h, offset, out np, 0)) return "SEEKFAIL:" + Marshal.GetLastWin32Error();
            int got;
            bool ok = ReadFile(h, buf, 4096, out got, IntPtr.Zero);
            int err = Marshal.GetLastWin32Error();
            if (!ok) return "READFAIL:" + err;
            return got >= 1 ? Marshal.ReadByte(buf, 0).ToString("X2") : "SHORT:" + got;
        } finally {
            CloseHandle(h);
            VirtualFree(buf, UIntPtr.Zero, 0x8000);
        }
    }
}
'@
function Log([string]$s) { Write-Output ("[ADV-IDX] " + $s) }
function StatLine([string]$label, [int]$vid) {
    $st = Get-BCStats -VolumeId $vid
    $h = @{}
    foreach ($x in $st) {
        if ($x -ne $null -and $x.PSObject.Properties['Counter']) { $h[$x.Counter] = $x.Value }
    }
    Log ("{0} Read={1} Hit={2} Miss={3} Write={4} Inval={5} L2Err={6} Bypass={7} L2Read={8} L2Write={9} L2Pop={10}" -f `
        $label,$h.ReadCount,$h.ReadHitCount,$h.ReadMissCount,$h.WriteCount,$h.InvalidatedBlocks,$h.L2Errors,$h.BypassCount,$h.L2ReadCount,$h.L2WriteCount,$h.L2PopulateCount)
}
try {
    Log ("START time=" + (Get-Date -Format 'o'))
    $vid = Attach-BCVolume -Path '\??\F:'
    Log ("ATTACH F: -> VolumeId=$vid")
    # Ensure no L2 is open before touching files.
    try { $info = Get-BCL2Info -VolumeId $vid; if ($info.Ready -eq 1) { Log (Close-BCL2 -VolumeId $vid); Start-Sleep -Milliseconds 300 } } catch { Log ("pre-close info err: " + $_.Exception.Message) }

    $l2 = 'C:\bc\adv-l2.bin'
    $l2Path = '\??\C:\bc\adv-l2.bin'
    $data = 'F:\adv-idx.bin'
    if (Test-Path $l2) { Remove-Item $l2 -Force }
    if (Test-Path 'C:\bc\adv-short.bin') { Remove-Item 'C:\bc\adv-short.bin' -Force -ErrorAction SilentlyContinue }
    $fs = [System.IO.File]::Create($l2); $fs.SetLength(314572800); $fs.Close()
    Log ("created L2 " + (Get-Item $l2).Length)
    if (-not (Test-Path $data)) {
        $fs = [System.IO.File]::Create($data); $fs.SetLength(8MB); $fs.Close()
    }
    $PayloadA = @(0xA1,0xA2,0xA3,0xA4)
    $PayloadB = @(0xB1,0xB2,0xB3,0xB4)
    for ($i=0; $i -lt 4; $i++) { [void][BCClient]::WriteBlockFile($data, $i*4096, 4096, [byte]$PayloadA[$i]) }
    Log "wrote payload A to blocks 0..3"

    Log (Open-BCL2 -Path $l2Path -VolumeId $vid)
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO open1 TotalBlocks={0} UsedBytes={1} Ready={2}" -f $info.TotalBlocks,$info.UsedBytes,$info.Ready)
    Reset-BCStats -VolumeId $vid | Out-Null
    for ($i=0; $i -lt 4; $i++) { [void][BCClient]::ReadBlockFile($data, $i*4096, 4096) }
    Start-Sleep -Seconds 3
    StatLine "after cold reads A" $vid
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO populated UsedBytes={0}" -f $info.UsedBytes)
    # One warm read to prove hits and payload A.
    Reset-BCStats -VolumeId $vid | Out-Null
    for ($i=0; $i -lt 4; $i++) {
        $got = [AdvRead]::ReadFirst($data, $i*4096)
        Log ("warm read block{0} firstByte={1} expected={2:X2}" -f $i,$got,$PayloadA[$i])
    }
    StatLine "after warm reads A" $vid
    Log (Close-BCL2 -VolumeId $vid)
    Start-Sleep -Milliseconds 500

    # Corrupt magic only (State field of entry 0 is at byte offset 4);
    # leave the per-slot entries on disk intact.
    $fs = [System.IO.File]::Open($l2, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::ReadWrite)
    $buf = New-Object byte[] 4
    $fs.Seek(4, [System.IO.SeekOrigin]::Begin) | Out-Null
    [void]$fs.Read($buf,0,4)
    $oldMagic = [BitConverter]::ToUInt32($buf,0)
    $bad = [byte[]](0xEF,0xBE,0xAD,0xDE)
    $fs.Seek(4, [System.IO.SeekOrigin]::Begin) | Out-Null
    $fs.Write($bad,0,4); $fs.Flush(); $fs.Close()
    Log ("corrupted magic old=0x{0:X8} -> 0xDEADBEEF" -f $oldMagic)

    # Disk blocks now change to payload B while cache file still holds the old A entries.
    for ($i=0; $i -lt 4; $i++) { [void][BCClient]::WriteBlockFile($data, $i*4096, 4096, [byte]$PayloadB[$i]) }
    Log "wrote payload B to source blocks 0..3 while L2 closed"

    # First open after corruption: magic mismatch wipes memory and rewrites 8 bytes of magic only.
    Log (Open-BCL2 -Path $l2Path -VolumeId $vid)
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO reopen1(after bad magic) UsedBytes={0} Ready={1}" -f $info.UsedBytes,$info.Ready)
    Log (Close-BCL2 -VolumeId $vid)
    Start-Sleep -Milliseconds 500

    # Second open: magic now matches, so the full on-disk index (including old VALID A entries) loads.
    Log (Open-BCL2 -Path $l2Path -VolumeId $vid)
    $info = Get-BCL2Info -VolumeId $vid
    Log ("L2INFO reopen2(after magic rewritten) UsedBytes={0} Ready={1}" -f $info.UsedBytes,$info.Ready)
    Reset-BCStats -VolumeId $vid | Out-Null
    $mismatch = 0
    for ($i=0; $i -lt 4; $i++) {
        $got = [AdvRead]::ReadFirst($data, $i*4096)
        $exp = ('{0:X2}' -f $PayloadB[$i])
        if ($got -ne $exp) { $mismatch++ }
        Log ("post-corruption read block{0} firstByte={1} expectedDiskB={2}" -f $i,$got,$exp)
    }
    StatLine "after reads post-resurrect" $vid
    Log ("RESULT mismatch={0} (4 means old payload A served as hits over on-disk B)" -f $mismatch)
    Log (Close-BCL2 -VolumeId $vid)
} catch {
    Log ("ERROR: " + $_.Exception.Message)
}
Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
