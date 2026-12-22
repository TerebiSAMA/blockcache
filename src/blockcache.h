/*++

Module Name: blockcache.h

Abstract:
    Shared definitions for the block-level read cache storage filter driver.

    M2: read cache only.  The cache data lives in a pre-allocated file on a
    fast device (default \??\H:\bcache.bin); the index that maps source block
    numbers to cache slots is a compact direct-mapped array kept in non-paged
    pool.  Writes are never cached: they go down untouched and invalidate any
    cache slot that covers the written range.

--*/

#ifndef _BLOCKCACHE_H_
#define _BLOCKCACHE_H_

#include <ntddk.h>
#include <ntddvol.h>
#include <mountmgr.h>
#include "l2layout.h"

//
// 4K cache block = 8 sectors of 512 bytes.
//
#define BC_BLOCK_SIZE           (4096UL)
#define BC_SECTORS_PER_BLOCK    (BC_BLOCK_SIZE / 512UL)   // 8
//
// BC_BLOCK_SHIFT converts a byte offset into a block index (and a block count
// into a byte count).  It must be log2(BC_BLOCK_SIZE) = 12.  It used to be 3
// here, i.e. the sector shift, and every use site then computed "block index =
// offset / 8" while still moving 4096 bytes per slot.  The two mistakes
// cancelled out for the common 4K-aligned access pattern, which is why the
// driver appeared to work, but the cache held only 1/512 of the intended
// capacity and two blocks whose volume offsets differed by 128 MiB could land
// on the same slot and serve each other's data.  Do not "fix" this back to 3.
//
#define BC_SECTORS_SHIFT        3
#define BC_BLOCK_SHIFT          12
#define BC_BLOCK_MASK           (BC_BLOCK_SIZE - 1)

//
// L2 geometry.
//
// v3 geometry constants (BC_L2_MIN_BLOCKS = 65536 / 256 MiB,
// BC_L2_MAX_BLOCKS = 268435456 / 1 TiB, BC_L2_SUPER_VERSION_V2/_V3) come from
// l2layout.h.  Only the legacy 32 GiB defaults remain here for old references;
// they are not a v3 capacity limit and must not truncate a v3 file.
//
#define BC_L2_DEFAULT_BLOCKS    (32ULL * 1024 * 1024 * 1024 / BC_BLOCK_SIZE)

#define BC_L2_DEFAULT_PATH      L"\\??\\H:\\bcache.bin"

//
// Default cache size: 32 GiB.  BC_L2_DEFAULT_BLOCKS is already a power of
// two, so the index mask needs no rounding.
//
#define BC_L2_DEFAULT_BYTES     ((ULONGLONG)BC_L2_DEFAULT_BLOCKS << BC_BLOCK_SHIFT)

//
// Longest cache file path accepted by BC_IOCTL_OPEN_L2, in WCHARs.
//
#define BC_L2_PATH_MAX          512

//
// M2: the only volume that gets a cache.  Resolved in DriverEntry.
//
#define BC_TARGET_DEVICE_NAME   L"\\DosDevices\\F:"

//
// Control device name.
//
#define BC_CTRL_DEVICE_NAME     L"\\Device\\BlockCacheCtrl"
#define BC_CTRL_SYMLINK_NAME    L"\\DosDevices\\BlockCacheCtrl"

//
// Value a create handler must return in Irp->IoStatus.Information.  FILE_OPENED
// lives in ntifs.h, which this driver does not include, so it is spelled out.
//
#define BC_FILE_OPENED          0x00000001

//
// Private IOCTLs (user mode -> driver).
//
#define BC_IOCTL_BASE           0x8000
#define BC_IOCTL_ENABLE         CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 1, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_DISABLE        CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 2, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_GET_STATS      CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 3, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_RESET_STATS    CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 4, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_EXCLUDE        CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 5, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_GET_VERSION    CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 6, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_OPEN_L2        CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 7, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_CLOSE_L2       CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 8, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_GET_L2INFO     CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 9, METHOD_BUFFERED, FILE_ANY_ACCESS)
#define BC_IOCTL_INVALIDATE     CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 10, METHOD_BUFFERED, FILE_ANY_ACCESS)

//
// Turns caching on for the volume a device path resolves to.  Input has the
// same shape as BC_IOCTL_OPEN_L2 (ULONG Length in bytes, then a NUL
// terminated path).  Output: ULONG VolumeId of the volume that was enabled.
//
// The driver is a volume upper filter, so its device objects already exist
// for every volume; this call only decides which one caches.
//
#define BC_IOCTL_ATTACH_VOLUME  CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 11, METHOD_BUFFERED, FILE_ANY_ACCESS)

//
// Read-path rejection counters, for diagnosing why a request did not enter
// the cache.  Output: BC_DIAG.  No input.
//
#define BC_IOCTL_GET_DIAG       CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 12, METHOD_BUFFERED, FILE_ANY_ACCESS)

#ifdef BC_TEST_HOOK
//
// Test-only hook: invalidates a block range while running at
// DISPATCH_LEVEL, so the invalidation path's IRQL handling can be exercised
// without a real IRP at raised IRQL.  Never built into production images.
// Input: ULONG VolumeId, ULONG StartBlock, ULONG EndBlock.
//
#define BC_IOCTL_TEST_IRQ_INVALIDATE CTL_CODE(FILE_DEVICE_UNKNOWN, BC_IOCTL_BASE + 13, METHOD_BUFFERED, FILE_ANY_ACCESS)
#endif

typedef struct _BC_DIAG {
    ULONG ReadEntry;        // IRP_MJ_READ seen on a volume device
    ULONG ReadRejType;      // not a volume device
    ULONG ReadRejDisabled;  // !CacheEnabled or Excluded or Bypassed
    ULONG ReadRejL2;        // cache file not open
    ULONG ReadRejPolicy;    // Populate/CacheReads configuration is off
    ULONG ReadRejIrql;      // above PASSIVE_LEVEL
    ULONG ReadRejNotBlock;  // not one aligned 4K block
    ULONG ReadRejNoBuffer;  // no mapped buffer
    ULONG ReadAccepted;     // lookup performed
    ULONG WriteEntry;       // IRP_MJ_READ... writes seen on a volume device
    ULONG WriteIrqlBypass;  // write completed without our completion routine
    ULONG L2WriteStatus;    // status of the last failed cache-file write
    ULONG L2WriteIosb;      // the IO_STATUS_BLOCK status that came with it
    ULONG L2OpenCount;      // successful cache-file opens
    ULONG L2CloseCount;     // cache-file closes
    ULONG L2HandleLow;      // low half of the handle used by the failing write
    ULONG L2ProbeOpen;      // write issued inside the open, in the caller context
    ULONG L2ProbeWorker;    // query issued from the populate worker, before the write
} BC_DIAG, *PBC_DIAG;

//
// Version reported by BC_IOCTL_GET_VERSION.
//
#define BC_VERSION              0x00030000

//
// Cache slot states.
//
#define BC_L2_EMPTY             0
#define BC_L2_VALID             1

//
// One index entry per cache slot.  Direct mapped: slot = hash(source block).
// 8 bytes, so a 32 GiB cache needs 64 MiB of index.
//
typedef struct _BC_L2_ENTRY {
    ULONG    SourceBlock;       // block index on the source volume
    ULONG    State;             // BC_L2_EMPTY / BC_L2_VALID
} BC_L2_ENTRY, *PBC_L2_ENTRY;

//
// Resolved L2 file layout.  v3: superblock at offset 0, index at 4096, data at
// DataOffset.  v2 (legacy): index at offset 0, superblock at SuperOffset
// (indexBytes), data at DataOffset.  All offsets are in bytes.
//
typedef struct _BC_L2_LAYOUT {
    BOOLEAN     IsV3;
    ULONG       TotalBlocks;
    ULONGLONG   IndexOffset;
    ULONGLONG   SuperOffset;
    ULONGLONG   IndexBytes;
    ULONGLONG   DataOffset;
    ULONGLONG   FileBytes;
} BC_L2_LAYOUT, *PBC_L2_LAYOUT;

//
// L2 header / session superblock.  In v2 it lives in the 4 KiB gap between
// the end of the serialized index and the first data block; in v3 it lives in
// the reserved 4 KiB page at offset 0 and the index starts at 4096.  A valid
// CLEAN header with matching target-volume identity, geometry and index
// checksum is the only way a persisted index is trusted after a restart.
// While an L2 is open the header on disk is Dirty (Flags == 0); a crash or
// forced power-off therefore makes the next open discard the whole index
// instead of loading writes that were never flushed to the cache data file.
//
#define BC_L2_SUPER_MAGIC       0x324C4342UL   // "BCL2"
#define BC_L2_SUPER_SIZE        4096UL
#define BC_L2_SUPER_FLAG_CLEAN  0x00000001UL

typedef struct _BC_L2_SUPERBLOCK {
    ULONG       Magic;
    ULONG       Version;
    ULONG       HeaderSize;
    ULONG       BlockSize;
    ULONG       TotalBlocks;
    ULONG       Flags;
    ULONG       VolumeSerial;
    ULONG       Reserved0;
    UCHAR       VolumeGuid[16];
    ULONGLONG   IndexBytes;
    ULONGLONG   FileBytes;
    ULONGLONG   Generation;
    ULONGLONG   IndexChecksum;
    ULONGLONG   HeaderChecksum;
} BC_L2_SUPERBLOCK, *PBC_L2_SUPERBLOCK;

//
// Input for BC_IOCTL_OPEN_L2: ULONG Length (bytes) followed by a NUL
// terminated wide path, relative to the object manager root (e.g.
// L"\\??\\H:\\bcache.bin").
//
typedef struct _BC_L2_OPEN {
    ULONG    Length;
    WCHAR    Path[1];
} BC_L2_OPEN, *PBC_L2_OPEN;

//
// Output for BC_IOCTL_GET_L2INFO.
//
typedef struct _BC_L2_INFO {
    ULONGLONG   TotalBytes;     // size of the cache file
    ULONGLONG   UsedBytes;      // bytes currently held in valid slots
    ULONG       TotalBlocks;    // number of cache slots
    ULONG       BlockSize;      // BC_BLOCK_SIZE
    ULONG       Ready;          // non-zero when the cache file is open
    ULONG       Pad;
} BC_L2_INFO, *PBC_L2_INFO;

//
// Per-volume statistics (non-atomic aggregates, updated under spin lock).
//
typedef struct _BC_STATS {
    ULONGLONG   ReadCount;
    ULONGLONG   ReadHitCount;
    ULONGLONG   ReadMissCount;
    ULONGLONG   ReadBytes;
    ULONGLONG   ReadHitBytes;
    ULONGLONG   WriteCount;
    ULONGLONG   WriteBytes;
    ULONGLONG   FlushCount;
    ULONGLONG   InvalidatedBlocks;
    ULONGLONG   L2Errors;
    ULONGLONG   BypassCount;
    ULONGLONG   L2ReadCount;
    ULONGLONG   L2WriteCount;
    ULONGLONG   L2PopulateCount;
} BC_STATS, *PBC_STATS;

typedef enum _BC_DEVICE_TYPE {
    BcDeviceControl = 0,
    BcDeviceVolume,
    BcDeviceDumpGuard
} BC_DEVICE_TYPE;

//
// Device extension for the volume cache filter.
//
typedef struct _BC_DEV_EXT {
    BC_DEVICE_TYPE      Type;
    PDEVICE_OBJECT      Self;
    PDEVICE_OBJECT      NextLower;       // next lower device in stack
    PDEVICE_OBJECT      Lower;           // physical device we attached to
    LIST_ENTRY          ListEntry;       // global BcDeviceList

    ULONG               VolumeId;        // monotonically assigned
    BOOLEAN             CacheEnabled;
    BOOLEAN             ShutdownRegistered; // IoRegisterShutdownNotification succeeded
    BOOLEAN             Excluded;
    BOOLEAN             Bypassed;        // set on L2 error -> permanent passthrough

    KSPIN_LOCK          Lock;            // protects the index + stats

    //
    // L2 cache state.
    //
    PFILE_OBJECT        L2File;
    PBC_L2_ENTRY        L2Index;
    //
    // Per-slot in-memory coordination for the data path.  L2SlotGuard packs
    // a busy bit (bit 31) with a reader pin count; a populate worker refuses
    // to overwrite a slot that is pinned or busy.  L2SlotGen is bumped by
    // invalidations so a populate that started before a write cannot
    // republish stale data afterwards.
    //
    PULONG              L2SlotGuard;
    PULONG              L2SlotGen;
    ULONG               L2TotalBlocks;   // slots used (power of two only for v2)
    ULONG               L2Mask;          // v2 slot mask only
    BOOLEAN             L2IsV3;          // v3 layout active
    BC_L2_LAYOUT        L2Layout;        // immutable while L2File != NULL
    ULONGLONG           L2Bytes;
    UCHAR               L2VolumeGuid[16];
    ULONG               L2VolumeSerial;
    ULONG               L2Pad;
    ULONGLONG           L2FileBytes;
    ULONGLONG           L2Generation;
    LONG                L2Users;         // hit readers + populate workers (under Lock)
    BOOLEAN             L2Closing;       // close is draining; new L2 users rejected
    BOOLEAN             L2Invalidating;  // INVALIDATE all is walking the index
    KEVENT              L2DrainEvent;    // signaled when L2Users reaches 0 while closing
    KMUTEX              L2ControlLock;   // serializes OPEN_L2 / CLOSE_L2

    //
    // Deferred index persistence.  Invalidation can run at IRQL > PASSIVE,
    // where ZwWriteFile is illegal, so the memory index is cleared under the
    // spin lock, L2IndexDirty is raised, and a PASSIVE system thread is woken
    // to rewrite the serialized index.  Protected by Lock except the thread
    // handle, which is only created in BcL2Open and waited on/closed in
    // BcL2Close.
    //
    HANDLE              L2FlushThread;
    PVOID               L2FlushThreadObj; // referenced thread object for reliable wait
    KEVENT              L2FlushEvent;
    BOOLEAN             L2IndexDirty;
    BOOLEAN             L2FlushStop;
    KMUTEX              L2IndexWriteLock;  // serializes index file writes

    BC_STATS            Stats;
} BC_DEV_EXT, *PBC_DEV_EXT;

//
// Device extension for the disk-stack dump guard (pure passthrough).
//
typedef struct _BC_DUMP_EXT {
    BC_DEVICE_TYPE      Type;
    PDEVICE_OBJECT      Self;
    PDEVICE_OBJECT      NextLower;
    PDEVICE_OBJECT      Lower;
    LIST_ENTRY          ListEntry;
} BC_DUMP_EXT, *PBC_DUMP_EXT;

//
// Globals.
//
extern PDEVICE_OBJECT   BcControlDevice;
extern ULONG            BcNextVolumeId;
extern KSPIN_LOCK       BcGlobalLock;

//
// Driver routines.
//
DRIVER_INITIALIZE DriverEntry;

DRIVER_DISPATCH       BcDispatchPassthrough;
DRIVER_DISPATCH       BcDispatchRead;
DRIVER_DISPATCH       BcDispatchWrite;
DRIVER_DISPATCH       BcDispatchFlush;
DRIVER_DISPATCH       BcDispatchDeviceControl;
DRIVER_DISPATCH       BcDispatchPower;
DRIVER_DISPATCH       BcDispatchPnp;
DRIVER_DISPATCH       BcDispatchSystemControl;
DRIVER_DISPATCH       BcDispatchShutdown;
DRIVER_DISPATCH       BcDispatchCreate;
DRIVER_DISPATCH       BcDispatchClose;
DRIVER_DISPATCH       BcDispatchCleanup;

DRIVER_UNLOAD         BcUnload;

//
// Attach / detach helpers.
//
NTSTATUS BcAttachVolume(PDEVICE_OBJECT DeviceObject, PDEVICE_OBJECT PhysicalDevice);
NTSTATUS BcAttachDumpGuard(PDEVICE_OBJECT DeviceObject, PDEVICE_OBJECT PhysicalDevice);
VOID     BcDetach(PDEVICE_OBJECT DeviceObject);

//
// Volume upper filter entry point.  Registered as DriverExtension->AddDevice:
// the I/O manager calls it when the volume class starts a volume whose stack
// names us in {71a27cdd-...}\UpperFilters.  That is the only safe moment to
// become part of a volume stack - the file system mounts on top of us
// afterwards, so its StackSize already counts this device.
//
DRIVER_ADD_DEVICE BcAddDevice;

//
// L2 cache helpers (l2.c).
//
NTSTATUS BcL2Open(PBC_DEV_EXT Ext, PUNICODE_STRING Path,
                  PBOOLEAN SameVolume, PDEVICE_OBJECT *L2Volume);
VOID     BcL2Close(PBC_DEV_EXT Ext);
VOID     BcMarkValue(PCWSTR ValueName, ULONG Value);
extern BOOLEAN BcShuttingDown;
extern BOOLEAN BcShutdownCloseTimedOut;
ULONG    BcL2SlotFor(PBC_DEV_EXT Ext, ULONG SourceBlock);
//
// Bumped from 0x494C4342 when BC_BLOCK_SHIFT moved from 3 to 12: an index file
// written with the old geometry has different slot offsets and different block
// numbering, so it must be rejected rather than silently reused.
//
#define BC_L2_MAGIC           0x494C4343UL

//
// Invalidation marks entries dirty in memory; the slot numbers travel to the
// index writer through a fixed array.  Past this many, the whole index is
// rewritten instead.
//
#define BC_L2_DIRTY_BATCH     64

NTSTATUS BcL2ReadBlock(PBC_DEV_EXT Ext, ULONG Slot, PVOID Buffer);
NTSTATUS BcL2WriteBlock(PBC_DEV_EXT Ext, ULONG Slot, PVOID Buffer);
NTSTATUS BcL2SaveIndex(PBC_DEV_EXT Ext, ULONG Slot);
NTSTATUS BcL2FlushIndex(PBC_DEV_EXT Ext);
VOID     BcL2InvalidateRange(PBC_DEV_EXT Ext, ULONGLONG StartBlock, ULONGLONG EndBlock);
VOID     BcL2InvalidateAll(PBC_DEV_EXT Ext);
ULONGLONG BcL2UsedBytes(PBC_DEV_EXT Ext);

//
// Stats helpers.
//
VOID BcStatsReset(PBC_DEV_EXT Ext);

//
// Utility.
//
#define BC_KEY(vol, blk)  (((ULONGLONG)(vol) << 32) | (ULONGLONG)(blk))

#endif  // _BLOCKCACHE_H_
