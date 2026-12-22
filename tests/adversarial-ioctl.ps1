# adversarial-ioctl.ps1 - malformed IOCTL / buffer-length probes against blockcache.sys
# ASCII only. Run inside guest as admin. Read-only probes except OPEN_L2 failure cases
# which target a deliberately tiny scratch file under C:\bc.
$ErrorActionPreference = 'Continue'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class BcAdv {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(IntPtr h, uint code,
        IntPtr inBuf, int inSize, IntPtr outBuf, int outSize,
        out int bytesReturned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr h);

    public static string Raw(uint func, byte[] inData, int inSize, int outSize) {
        IntPtr h = CreateFileW(@"\\.\BlockCacheCtrl", 0xC0000000u, 0,
            IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            return "OPENFAIL err=" + Marshal.GetLastWin32Error();
        }
        IntPtr pin = inSize > 0 ? Marshal.AllocHGlobal(inSize) : IntPtr.Zero;
        IntPtr pout = outSize > 0 ? Marshal.AllocHGlobal(outSize) : IntPtr.Zero;
        try {
            if (inSize > 0) {
                byte[] tmp = new byte[inSize];
                for (int i = 0; i < inSize; i++) tmp[i] = 0xCC;
                if (inData != null) Array.Copy(inData, tmp, Math.Min(inData.Length, inSize));
                Marshal.Copy(tmp, 0, pin, inSize);
            }
            if (outSize > 0) {
                byte[] tmp = new byte[outSize];
                for (int i = 0; i < outSize; i++) tmp[i] = 0xAA;
                Marshal.Copy(tmp, 0, pout, outSize);
            }
            int ret = 0;
            uint code = (0x22u << 16) | ((func & 0xFFFFu) << 2);
            bool ok = DeviceIoControl(h, code, pin, inSize, pout, outSize,
                out ret, IntPtr.Zero);
            int err = Marshal.GetLastWin32Error();
            string outHex = "";
            if (outSize > 0) {
                byte[] tmp = new byte[outSize];
                Marshal.Copy(pout, tmp, 0, outSize);
                outHex = BitConverter.ToString(tmp).Replace("-", "");
                if (outHex.Length > 96) outHex = outHex.Substring(0, 96) + "...";
            }
            return string.Format("ok={0} err={1} ret={2} out={3}", ok, err, ret, outHex);
        } finally {
            if (pin != IntPtr.Zero) Marshal.FreeHGlobal(pin);
            if (pout != IntPtr.Zero) Marshal.FreeHGlobal(pout);
            CloseHandle(h);
        }
    }
}
'@

function Log([string]$s) { Write-Output ("[ADV] " + $s) }
function Probe([string]$name, [uint32]$func, [byte[]]$in, [int]$inSize, [int]$outSize) {
    $r = [BcAdv]::Raw($func, $in, $inSize, $outSize)
    Log ("{0} func=0x{1:X4} in={2} out={3} -> {4}" -f $name, $func, $inSize, $outSize, $r)
}

Log ("START time=" + (Get-Date -Format 'o'))
sc.exe query bcok3

# ---- Phase 1: well-formed sizes / short output lengths ----
Log "PHASE1 buffer length checks"
foreach ($out in 0,1,2,3,4,8) {
    Probe "GET_VERSION" 0x8006 $null 0 $out
}
foreach ($out in 0,1,3,4,8) {
    Probe "GET_DIAG" 0x800C $null 0 $out
}
foreach ($in in 0,1,2,3,4,5) {
    Probe "ENABLE" 0x8001 ([byte[]](0,0,0,0,0,0)) $in 0
}
foreach ($in in 0,1,2,3,4) {
    Probe "GET_STATS" 0x8003 ([byte[]](0,0,0,0)) $in 1
    Probe "GET_STATS" 0x8003 ([byte[]](0,0,0,0)) $in 120
    Probe "GET_L2INFO" 0x8009 ([byte[]](0,0,0,0)) $in 40
}
Probe "CLOSE_L2_bad_vol" 0x8008 ([byte[]](0xFF,0xFF,0xFF,0xFF)) 4 0
Probe "INVALIDATE_bad_vol" 0x800A ([byte[]](0xFF,0xFF,0xFF,0xFF)) 4 0
foreach ($func in 0x8000,0x800E,0x800F,0x7FFF) {
    Probe "UNKNOWN" $func ([byte[]](0,0,0,0)) 4 0
}

# ---- Phase 2: OPEN_L2 malformed input sizes ----
Log "PHASE2 OPEN_L2 malformed input sizes"
foreach ($out in 0,1,2,3,4) {
    Probe "OPEN_L2" 0x8007 $null 0 $out
}
foreach ($in in 1,2,3) {
    foreach ($out in 0,1,4) {
        Probe "OPEN_L2_fillFF" 0x8007 ([byte[]](0xFF,0xFF,0xFF)) $in $out
        Probe "OPEN_L2_fill00" 0x8007 ([byte[]](0,0,0)) $in $out
    }
}

# ---- Phase 3: OPEN_L2 structurally invalid payloads ----
Log "PHASE3 OPEN_L2 invalid structs"
# Length 0
Probe "OPEN_L2_len0" 0x8007 ([byte[]](0,0,0,0)) 4 0
# Length > 1024
Probe "OPEN_L2_lenbig" 0x8007 ([byte[]](1,4,0,0)) 4 0
# Length 1 (odd), input just the header + 2 bytes
Probe "OPEN_L2_len1" 0x8007 ([byte[]](1,0,0,0,0x5C,0)) 6 0
# Length field large inside short input (should fail length check)
Probe "OPEN_L2_len40_in12" 0x8007 ([byte[]](40,0,0,0,0x5C,0,0x3F,0x3F,0,0,0,0)) 12 0
# Valid length 8 ('\??\Z:') but nonexistent drive -> should fail, not crash
$p = [System.Text.Encoding]::Unicode.GetBytes('\??\Z:\nope.bin')
$in = New-Object byte[] (4 + $p.Length)
[BitConverter]::GetBytes([uint32]$p.Length).CopyTo($in,0)
$p.CopyTo($in,4)
Probe "OPEN_L2_bad_drive" 0x8007 $in $in.Length 0
# Tiny scratch file under C:\bc: create 4KB, OPEN_L2 must reject without crash
$scratch = 'C:\bc\adv-short.bin'
try {
    if (Test-Path $scratch) { Remove-Item $scratch -Force -ErrorAction SilentlyContinue }
    $fs = [System.IO.File]::Create($scratch); $fs.SetLength(4096); $fs.Close()
    $p = [System.Text.Encoding]::Unicode.GetBytes('\??\C:\bc\adv-short.bin')
    $in = New-Object byte[] (4 + $p.Length)
    [BitConverter]::GetBytes([uint32]$p.Length).CopyTo($in,0)
    $p.CopyTo($in,4)
    Probe "OPEN_L2_shortfile" 0x8007 $in $in.Length 0
    Probe "OPEN_L2_shortfile_again" 0x8007 $in $in.Length 0
    Probe "GET_L2INFO_after" 0x8009 ([byte[]](0,0,0,0)) 4 40
} catch { Log ("scratch error: " + $_.Exception.Message) }

# ---- Phase 4: ATTACH_VOLUME malformed ----
Log "PHASE4 ATTACH_VOLUME malformed"
foreach ($in in 0,1,2,3,4) {
    Probe "ATTACH" 0x800B ([byte[]](0,0,0,0)) $in 0
    Probe "ATTACH" 0x800B ([byte[]](0,0,0,0)) $in 4
}
Probe "ATTACH_len0" 0x800B ([byte[]](0,0,0,0)) 4 4
Probe "ATTACH_lenbig" 0x800B ([byte[]](1,4,0,0)) 4 4
$p = [System.Text.Encoding]::Unicode.GetBytes('\??\Z:\nope')
$in = New-Object byte[] (4 + $p.Length)
[BitConverter]::GetBytes([uint32]$p.Length).CopyTo($in,0)
$p.CopyTo($in,4)
Probe "ATTACH_bad_path" 0x800B $in $in.Length 4

Log ("DONE time=" + (Get-Date -Format 'o'))
sc.exe query bcok3
