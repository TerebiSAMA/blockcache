# =============================================================================
#  cachectl.ps1 - user-mode control client for blockcache.sys
#
#  Talks to \Device\BlockCacheCtrl (symlink \DosDevices\BlockCacheCtrl).
#  Requires the driver to be loaded (sc create / sc start).
#
#  Usage:
#    . .\cachectl.ps1
#    Get-BCVersion
#    Open-BCL2 -Path '\??\H:\bcache.bin'     # 32 GiB default
#    Get-BCL2Info -VolumeId 1
#    Enable-BC -VolumeId 1
#    Get-BCStats -VolumeId 1
#    Reset-BCStats -VolumeId 1
#    Invalidate-BC -VolumeId 1
#    Exclude-BC -VolumeId 1
#    Close-BCL2 -VolumeId 1
#    Disable-BC -VolumeId 1
# =============================================================================

$script:BC_CTL_PATH = '\\.\BlockCacheCtrl'

if (-not ('BCClient.Native' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class BCClient {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(string name, uint access, uint share,
        IntPtr security, uint disposition, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(IntPtr handle, uint code,
        byte[] inBuffer, int inSize, byte[] outBuffer, int outSize,
        ref int bytesReturned, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadFile(IntPtr h, byte[] buf, int n,
        ref int read, IntPtr overlapped);

    [DllImport("kernel32.dll", EntryPoint = "ReadFile", SetLastError = true)]
    public static extern bool ReadFilePtr(IntPtr h, IntPtr buf, int n,
        ref int read, IntPtr overlapped);

    [DllImport("kernel32.dll", EntryPoint = "WriteFile", SetLastError = true)]
    public static extern bool WriteFilePtr(IntPtr h, IntPtr buf, int n,
        ref int wrote, IntPtr overlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool SetFilePointerEx(IntPtr h, long distance,
        out long newPointer, uint method);

    public const uint FILE_BEGIN = 0;

    //
    // Seeks to `offset` and throws if that fails.  Every block-level helper
    // below goes through this so the offset argument is actually honoured:
    // without it all reads/writes landed on block 0 of the file, which made
    // the invalidation counters look wrong in earlier runs.
    //
    static void SeekOrThrow(IntPtr h, long offset) {
        long pos;
        if (!SetFilePointerEx(h, offset, out pos, FILE_BEGIN) || pos != offset) {
            throw new System.ComponentModel.Win32Exception(
                Marshal.GetLastWin32Error(), "SetFilePointerEx(" + offset + ") failed");
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint protect);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint freeType);

    public const uint MEM_COMMIT    = 0x00001000;
    public const uint MEM_RESERVE   = 0x00002000;
    public const uint MEM_RELEASE   = 0x00008000;
    public const uint PAGE_READWRITE = 0x04;
    public const uint FILE_FLAG_WRITE_THROUGH = 0x80000000;

    public const uint GENERIC_READ  = 0x80000000;
    public const uint GENERIC_WRITE = 0x40000000;
    public const uint OPEN_EXISTING = 3;
    public const uint FILE_FLAG_NO_BUFFERING = 0x20000000;

    //
    // Reads `length` bytes at `offset` straight from the volume, bypassing the
    // Windows file cache so the request actually reaches the filter.  The
    // offset and length must be multiples of the sector size.
    //
    public static int ReadBlockFile(string path, long offset, int length) {
        IntPtr h = CreateFileW(path, GENERIC_READ,
                               FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero,
                               OPEN_EXISTING, FILE_FLAG_NO_BUFFERING, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            throw new System.ComponentModel.Win32Exception(
                Marshal.GetLastWin32Error(), "CreateFile(" + path + ") failed");
        }
        IntPtr buf = AlignedAlloc(length);
        int got = 0;
        SeekOrThrow(h, offset);
        bool ok = ReadFilePtr(h, buf, length, ref got, IntPtr.Zero);
        int err = Marshal.GetLastWin32Error();
        CloseHandle(h);
        VirtualFree(buf, UIntPtr.Zero, MEM_RELEASE);
        if (!ok || got != length) {
            throw new System.ComponentModel.Win32Exception(err, "ReadFile failed");
        }
        return got;
    }

    //
    // Writes one block with FILE_FLAG_NO_BUFFERING | FILE_FLAG_WRITE_THROUGH so
    // the request reaches the volume filter instead of the file cache.
    //
    public static int WriteBlockFile(string path, long offset, int length, byte fill) {
        IntPtr h = CreateFileW(path, GENERIC_WRITE,
                               FILE_SHARE_READ | FILE_SHARE_WRITE, IntPtr.Zero,
                               OPEN_EXISTING,
                               FILE_FLAG_NO_BUFFERING | FILE_FLAG_WRITE_THROUGH, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            throw new System.ComponentModel.Win32Exception(
                Marshal.GetLastWin32Error(), "CreateFile(" + path + ") failed");
        }
        IntPtr buf = AlignedAlloc(length);
        for (int i = 0; i < length; i++) {
            Marshal.WriteByte(buf, i, fill);
        }
        int wrote = 0;
        SeekOrThrow(h, offset);
        bool ok = WriteFilePtr(h, buf, length, ref wrote, IntPtr.Zero);
        int err = Marshal.GetLastWin32Error();
        CloseHandle(h);
        VirtualFree(buf, UIntPtr.Zero, MEM_RELEASE);
        if (!ok || wrote != length) {
            throw new System.ComponentModel.Win32Exception(err, "WriteFile failed");
        }
        return wrote;
    }

    public static IntPtr AlignedAlloc(int length) {
        IntPtr p = VirtualAlloc(IntPtr.Zero, (UIntPtr)length, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (p == IntPtr.Zero) {
            throw new System.OutOfMemoryException("VirtualAlloc failed");
        }
        return p;
    }

    public const uint FILE_SHARE_READ  = 0x00000001;
    public const uint FILE_SHARE_WRITE = 0x00000002;

    public static uint Code(uint func) {
        // CTL_CODE(FILE_DEVICE_UNKNOWN(0x22), func, METHOD_BUFFERED(0), FILE_ANY_ACCESS(0))
        return (0x22u << 16) | (0u << 14) | (func << 2) | 0u;
    }

    public static int Ioctl(uint code, byte[] inBuf, byte[] outBuf) {
        IntPtr h = CreateFileW(@"\\.\BlockCacheCtrl",
                               GENERIC_READ | GENERIC_WRITE, 0, IntPtr.Zero,
                               OPEN_EXISTING, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            throw new System.ComponentModel.Win32Exception(
                Marshal.GetLastWin32Error(), "CreateFile(\\\\.\\BlockCacheCtrl) failed");
        }
        int ret = 0;
        // The BC_IOCTL_* constants are function numbers; the wire value needs
        // the CTL_CODE device/access bits as well.
        bool ok = DeviceIoControl(h, Code(code), inBuf, inBuf == null ? 0 : inBuf.Length,
                                  outBuf, outBuf == null ? 0 : outBuf.Length,
                                  ref ret, IntPtr.Zero);
        int err = Marshal.GetLastWin32Error();
        CloseHandle(h);
        if (!ok) {
            throw new System.ComponentModel.Win32Exception(err,
                string.Format("DeviceIoControl(0x{0:X8}) failed, win32=0x{1:X8}", Code(code), err));
        }
        return ret;
    }

    // BC_IOCTL_* : CTL_CODE(FILE_DEVICE_UNKNOWN, 0x8000 + n, METHOD_BUFFERED, FILE_ANY_ACCESS)
    public const uint IOCTL_GET_VERSION = 0x8006;
    public const uint IOCTL_ENABLE      = 0x8001;
    public const uint IOCTL_DISABLE     = 0x8002;
    public const uint IOCTL_GET_STATS   = 0x8003;
    public const uint IOCTL_RESET_STATS = 0x8004;
    public const uint IOCTL_EXCLUDE     = 0x8005;
    public const uint IOCTL_OPEN_L2     = 0x8007;
    public const uint IOCTL_CLOSE_L2    = 0x8008;
    public const uint IOCTL_GET_L2INFO  = 0x8009;
    public const uint IOCTL_INVALIDATE  = 0x800A;
public const uint IOCTL_ATTACH_VOLUME = 0x800B;
public const uint IOCTL_GET_DIAG   = 0x800C;
    public const uint IOCTL_TEST_IRQ_INVALIDATE = 0x800D;
}
'@
}

function Get-BCVersion {
    $out = New-Object byte[] 8
    [void][BCClient]::Ioctl([BCClient]::IOCTL_GET_VERSION, $null, $out)
    $v = [BitConverter]::ToUInt32($out, 0)
    'blockcache.sys version 0x{0:X8}' -f $v
}

#
# Read-path / write-path counters.  These answer the question the volume
# statistics cannot: whether the filter ever saw the request at all.
#
function Get-BCDiag {
    $out = New-Object byte[] 72
    try {
        [void][BCClient]::Ioctl([BCClient]::IOCTL_GET_DIAG, $null, $out)
    } catch {
        return "GET_DIAG failed: $($_.Exception.Message)"
    }
    $names = 'ReadEntry', 'RejType', 'RejDisabled', 'RejL2', 'RejPolicy',
             'RejIrql', 'RejNotBlock', 'RejNoBuffer', 'Accepted',
             'WriteEntry', 'WriteBypass', 'L2WStatus', 'L2WIosb', 
'L2OpenCount', 'L2CloseCount', 'L2HandleLow', 
'L2ProbeOpen', 'L2ProbeWorker'
    $parts = @()
    for ($i = 0; $i -lt $names.Count; $i++) {
        $parts += ('{0}={1}' -f $names[$i], [BitConverter]::ToUInt32($out, $i * 4))
    }
    $parts -join ' '
}

#
# Turns caching on for the volume a device path resolves to, and returns the
# VolumeId the driver assigned to it.  This is how a volume upper filter is
# told which of the volumes it already filtered should actually cache.
#
function Attach-BCVolume {
    param([string]$Path = '\??\D:')
    $bytes = [System.Text.Encoding]::Unicode.GetByteCount($Path)
    $in = New-Object byte[] (4 + $bytes)
    [BitConverter]::GetBytes([int]$bytes).CopyTo($in, 0)
    [System.Text.Encoding]::Unicode.GetBytes($Path).CopyTo($in, 4)
    $out = New-Object byte[] 4
    [void][BCClient]::Ioctl([BCClient]::IOCTL_ATTACH_VOLUME, $in, $out)
    [BitConverter]::ToInt32($out, 0)
}

function Enable-BC {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_ENABLE, $in, $null)
    "cache enabled (VolumeId=$VolumeId)"
}

function Disable-BC {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_DISABLE, $in, $null)
    "cache disabled (VolumeId=$VolumeId)"
}

function Reset-BCStats {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_RESET_STATS, $in, $null)
    "stats reset (VolumeId=$VolumeId)"
}

function Exclude-BC {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_EXCLUDE, $in, $null)
    "volume $VolumeId excluded"
}

function Invalidate-BC {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_INVALIDATE, $in, $null)
    "cache invalidated (VolumeId=$VolumeId)"
}

#
# Test-only hook (driver built with BC_TEST_HOOK): invalidates a block range
# while running at DISPATCH_LEVEL.  Input is {VolumeId, StartBlock, EndBlock}.
#
function Get-BCTestIrqEntryRange {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 12
    $out = New-Object byte[] 48
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [BitConverter]::GetBytes([uint32]::MaxValue).CopyTo($in, 4)
    [BitConverter]::GetBytes([uint32]0).CopyTo($in, 8)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_TEST_IRQ_INVALIDATE, $in, $out)
    $v = @()
    for ($i = 0; $i -lt 12; $i++) { $v += [BitConverter]::ToUInt32($out, $i * 4) }
    if ($v[0] -ne 0x54455354) { throw ("test hook query bad magic 0x{0:X8}" -f $v[0]) }
    [pscustomobject]@{ Count = $v[7]; MinSource = $v[8]; MaxSource = $v[9] }
}

function Invoke-BCTestIrqInvalidate {
    param(
        [int]$VolumeId = 0,
        [uint32]$StartBlock = 0,
        [uint32]$EndBlock = 0
    )
    $in = New-Object byte[] 12
    $out = New-Object byte[] 48
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [BitConverter]::GetBytes([uint32]$StartBlock).CopyTo($in, 4)
    [BitConverter]::GetBytes([uint32]$EndBlock).CopyTo($in, 8)
    $n = [BCClient]::Ioctl([BCClient]::IOCTL_TEST_IRQ_INVALIDATE, $in, $out)
    $v = @()
    for ($i = 0; $i -lt 12; $i++) { $v += [BitConverter]::ToUInt32($out, $i * 4) }
    if ($v[0] -ne 0x54455354) { throw ("test hook bad magic 0x{0:X8} n={1}" -f $v[0], $n) }
    "test irq invalidate: volume=$VolumeId range=$StartBlock..$EndBlock drvStart={0} drvEnd={1} entriesBefore={2} entriesAfter={3} invBefore={4} invAfter={5} slot={6} stateBefore={7} sourceBefore={8} stateAfter={9} sourceAfter={10}" -f `
        $v[1], $v[2], $v[3], $v[4], $v[5], $v[6], $v[7], $v[8], $v[9], $v[10], $v[11]
}

#
# Opens the L2 cache file.  The file must already exist and be large enough
# (the driver never grows it).  Path is an object-manager path such as
# '\??\H:\bcache.bin'.
#
function Open-BCL2 {
    param(
        [string]$Path = '\??\H:\bcache.bin',
        [int]$VolumeId = 0
    )
    $bytes = [System.Text.Encoding]::Unicode.GetByteCount($Path)
    $in = New-Object byte[] (4 + $bytes)
    [BitConverter]::GetBytes([int]$bytes).CopyTo($in, 0)
    [System.Text.Encoding]::Unicode.GetBytes($Path).CopyTo($in, 4)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_OPEN_L2, $in, $null)
    "L2 opened: $Path (VolumeId=$VolumeId)"
}

function Close-BCL2 {
    param([int]$VolumeId = 0)
    $in = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    [void][BCClient]::Ioctl([BCClient]::IOCTL_CLOSE_L2, $in, $null)
    "L2 closed (VolumeId=$VolumeId)"
}

function Get-BCL2Info {
    param([int]$VolumeId = 0)
    $in  = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    $out = New-Object byte[] 32
    [void][BCClient]::Ioctl([BCClient]::IOCTL_GET_L2INFO, $in, $out)
    # Layout must match BC_L2_INFO in src\blockcache.h:
    #   ULONGLONG TotalBytes  @0
    #   ULONGLONG UsedBytes   @8
    #   ULONG     TotalBlocks @16
    #   ULONG     BlockSize   @20
    #   ULONG     Ready       @24
    #   ULONG     Pad         @28
    [ordered]@{
        VolumeId    = $VolumeId
        TotalBytes  = [BitConverter]::ToUInt64($out, 0)
        UsedBytes   = [BitConverter]::ToUInt64($out, 8)
        TotalBlocks = [BitConverter]::ToUInt32($out, 16)
        BlockSize   = [BitConverter]::ToUInt32($out, 20)
        Ready       = [BitConverter]::ToUInt32($out, 24)
    }
}

#
# Reads one 4K block from a file without the Windows file cache, so the read
# reaches the blockcache filter.  Offset must be 4K aligned.
#
function Read-BCBlock {
    param(
        [string]$Path,
        [int64]$Offset = 0,
        [int]$Length = 4096
    )
    $n = [BCClient]::ReadBlockFile($Path, $Offset, $Length)
    "read $n bytes from $Path at offset $Offset"
}

function Get-BCStats {
    param([int]$VolumeId = 0)
    $in  = New-Object byte[] 8
    [BitConverter]::GetBytes([int]$VolumeId).CopyTo($in, 0)
    $out = New-Object byte[] 112
    [void][BCClient]::Ioctl([BCClient]::IOCTL_GET_STATS, $in, $out)
    $names = @('ReadCount','ReadHitCount','ReadMissCount','ReadBytes','ReadHitBytes',
               'WriteCount','WriteBytes','FlushCount','InvalidatedBlocks','L2Errors',
               'BypassCount','L2ReadCount','L2WriteCount','L2PopulateCount')
    [ordered]@{ VolumeId = $VolumeId }
    for ($i = 0; $i -lt $names.Count; $i++) {
        [pscustomobject]@{ Counter = $names[$i]
                           Value   = [BitConverter]::ToUInt64($out, $i * 8) }
    }
}
