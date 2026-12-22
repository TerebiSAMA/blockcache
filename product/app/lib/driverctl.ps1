if (-not ('BCProductClient' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class BCProductClient {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr handle, uint code,
        byte[] inBuffer, int inSize, byte[] outBuffer, int outSize,
        ref int bytesReturned, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);

    const uint GENERIC_READ = 0x80000000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint OPEN_EXISTING = 3;
    const uint DEVICE_TYPE = 0x22;

    static uint Code(uint func) {
        return (DEVICE_TYPE << 16) | (func << 2);
    }

    public static int Ioctl(uint func, byte[] inBuf, byte[] outBuf, bool wantOut) {
        IntPtr h = CreateFileW(@"\\.\BlockCacheCtrl", GENERIC_READ | GENERIC_WRITE, 0,
                               IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            int openErr = Marshal.GetLastWin32Error();
            throw new Win32Exception(openErr, "无法打开控制设备 \\\\.\\BlockCacheCtrl（驱动未运行或版本不符）");
        }
        int ret = 0;
        bool ok = DeviceIoControl(h, Code(func),
            inBuf, inBuf == null ? 0 : inBuf.Length,
            outBuf, outBuf == null ? 0 : outBuf.Length,
            ref ret, IntPtr.Zero);
        int err = Marshal.GetLastWin32Error();
        CloseHandle(h);
        if (!ok) {
            throw new Win32Exception(err, string.Format("控制请求失败（功能 0x{0:X}），Win32 错误 {1}", func, err));
        }
        return wantOut ? ret : 0;
    }

    public static int GetVersion() {
        byte[] outp = new byte[8];
        Ioctl(0x8006, null, outp, true);
        return BitConverter.ToInt32(outp, 0);
    }
    public static void AttachVolume(string path) {
        byte[] p = System.Text.Encoding.Unicode.GetBytes(path);
        byte[] inp = new byte[4 + p.Length];
        BitConverter.GetBytes((int)p.Length).CopyTo(inp, 0);
        p.CopyTo(inp, 4);
        byte[] outp = new byte[4];
        Ioctl(0x800B, inp, outp, true);
    }
    public static void OpenL2(string path) {
        byte[] p = System.Text.Encoding.Unicode.GetBytes(path);
        byte[] inp = new byte[4 + p.Length];
        BitConverter.GetBytes((int)p.Length).CopyTo(inp, 0);
        p.CopyTo(inp, 4);
        Ioctl(0x8007, inp, null, true);
    }
    public static void CloseL2(int volumeId) {
        byte[] inp = new byte[8];
        BitConverter.GetBytes(volumeId).CopyTo(inp, 0);
        Ioctl(0x8008, inp, null, true);
    }
    public static int Invalidate(int volumeId) {
        byte[] inp = new byte[4];
        BitConverter.GetBytes(volumeId).CopyTo(inp, 0);
        Ioctl(0x800A, inp, null, false);
        return 0;
    }
    public static int ResetStats(int volumeId) {
        byte[] inp = new byte[4];
        BitConverter.GetBytes(volumeId).CopyTo(inp, 0);
        Ioctl(0x8004, inp, null, false);
        return 0;
    }
    public static byte[] GetL2Info(int volumeId) {
        byte[] inp = new byte[8];
        BitConverter.GetBytes(volumeId).CopyTo(inp, 0);
        byte[] outp = new byte[32];
        Ioctl(0x8009, inp, outp, true);
        return outp;
    }
    public static byte[] GetStats(int volumeId) {
        byte[] inp = new byte[8];
        BitConverter.GetBytes(volumeId).CopyTo(inp, 0);
        byte[] outp = new byte[112];
        Ioctl(0x8003, inp, outp, true);
        return outp;
    }
    public static byte[] GetDiag() {
        byte[] outp = new byte[72];
        Ioctl(0x800C, null, outp, true);
        return outp;
    }
}
'@
}

function Get-BcCtrlVersion {
    return [BCProductClient]::GetVersion()
}

function Get-BcL2State {
    param([int]$VolumeId = 0)
    $b = [BCProductClient]::GetL2Info($VolumeId)
    return [pscustomobject]@{
        VolumeId = $VolumeId
        TotalBytes = [BitConverter]::ToUInt64($b, 0)
        UsedBytes = [BitConverter]::ToUInt64($b, 8)
        TotalBlocks = [BitConverter]::ToUInt32($b, 16)
        BlockSize = [BitConverter]::ToUInt32($b, 20)
        Ready = [BitConverter]::ToUInt32($b, 24)
    }
}

function Find-BcReadyL2Volume {
    $deviceOk = $false
    try { [void](Get-BcCtrlVersion); $deviceOk = $true } catch { return $null }
    if (-not $deviceOk) { return $null }
    # Volume IDs are assigned monotonically and a real system can have more
    # than five volumes (e.g. hidden/recovery volumes), so don't assume 0..4.
    # The boot auto-attach records its VolumeId; check that first, then fall
    # back to a small scan for manually attached volumes.
    $ids = New-Object System.Collections.Generic.List[int]
    try {
        $auto = (Get-BcParameters).AutoAttachVolume
        $parsed = 0
        if ($null -ne $auto -and [int]::TryParse([string]$auto, [ref]$parsed) -and $parsed -ge 0) {
            $ids.Add($parsed)
        }
    } catch { }
    for ($id = 0; $id -le 31; $id++) {
        if (-not $ids.Contains($id)) { $ids.Add($id) }
    }
    foreach ($id in $ids) {
        try {
            $st = Get-BcL2State -VolumeId $id
            if ($st.Ready -eq 1) { return $st }
        } catch { }
    }
    return $null
}

function Get-BcVolumeStats {
    param([int]$VolumeId = 0)
    $b = [BCProductClient]::GetStats($VolumeId)
    $names = @('ReadCount','ReadHitCount','ReadMissCount','ReadBytes','ReadHitBytes',
               'WriteCount','WriteBytes','FlushCount','InvalidatedBlocks','L2Errors',
               'BypassCount','L2ReadCount','L2WriteCount','L2PopulateCount')
    $o = [ordered]@{ VolumeId = $VolumeId }
    for ($i = 0; $i -lt $names.Count; $i++) {
        $o[$names[$i]] = [BitConverter]::ToUInt64($b, $i * 8)
    }
    return [pscustomobject]$o
}

function Get-BcDiagnostics {
    $b = [BCProductClient]::GetDiag()
    $names = @('ReadEntry','RejType','RejDisabled','RejL2','RejPolicy',
               'RejIrql','RejNotBlock','RejNoBuffer','Accepted',
               'WriteEntry','WriteBypass','L2WStatus','L2WIosb',
               'L2OpenCount','L2CloseCount','L2HandleLow','L2ProbeOpen','L2ProbeWorker')
    $o = [ordered]@{}
    for ($i = 0; $i -lt $names.Count; $i++) {
        $o[$names[$i]] = [BitConverter]::ToUInt32($b, $i * 4)
    }
    return [pscustomobject]$o
}

function Invoke-BcCloseL2 {
    param([int]$VolumeId = 0)
    [BCProductClient]::CloseL2($VolumeId)
}
function Invoke-BcInvalidate {
    param([Parameter(Mandatory=$true)][int]$VolumeId)
    try {
        [void][BCProductClient]::Invalidate($VolumeId)
    } catch [System.ComponentModel.Win32Exception] {
        $err = $_.Exception.NativeErrorCode
        $msg = "清空缓存请求失败（卷 {0}），Win32 错误 {1}：{2}" -f $VolumeId, $err, $_.Exception.Message
        throw (New-Object System.ComponentModel.Win32Exception($err, $msg))
    }
}
function Invoke-BcResetStats {
    param([Parameter(Mandatory=$true)][int]$VolumeId)
    try {
        [void][BCProductClient]::ResetStats($VolumeId)
    } catch [System.ComponentModel.Win32Exception] {
        $err = $_.Exception.NativeErrorCode
        $msg = "重置统计请求失败（卷 {0}），Win32 错误 {1}：{2}" -f $VolumeId, $err, $_.Exception.Message
        throw (New-Object System.ComponentModel.Win32Exception($err, $msg))
    }
}
function Invoke-BcOpenL2 {
    param([string]$Path)
    [BCProductClient]::OpenL2($Path)
}
function Invoke-BcAttachVolume {
    param([string]$Path)
    [BCProductClient]::AttachVolume($Path)
}
