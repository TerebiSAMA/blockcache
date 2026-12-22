/*++

Module Name: driver.c

Abstract:
    Block-level read cache storage filter driver (M1 skeleton).

    M1 behaviour: every IRP is passed straight down to the next lower
    device.  The only thing M1 adds on top of a pure passthrough filter is
    the control device (\\Device\\BlockCacheCtrl + \\DosDevices\\BlockCacheCtrl)
    which answers the version / enable / disable / stats / exclude IOCTLs, and
    the per-volume device extension bookkeeping that M2 will fill in.

    Writes are never cached in this version: they go down untouched, and the
    volume statistics are bumped so that the control tool has something to
    report.

--*/

#include "blockcache.h"
#include <ntstrsafe.h>
#include <wdmsec.h>

//
// Globals.
//
PDEVICE_OBJECT  BcControlDevice = NULL;
//
// Volume ids are zero based and handed out in attach order: the first volume
// we attach to is 0.  It used to start at 1 (InterlockedIncrement of a
// one-initialised counter then minus one), which made every ---VolumeId=0
// control IOCTL - the value tests\cachectl.ps1 sends by default - fail with
// STATUS_NO_SUCH_DEVICE even though the volume was attached.
//
ULONG           BcNextVolumeId = 0;
KSPIN_LOCK      BcGlobalLock;
LIST_ENTRY      BcDeviceList;
KSPIN_LOCK      BcDeviceListLock;

//
// M2: only this volume is cached.  Resolved once in DriverEntry from
// \DosDevices\F:.  NULL means "no target resolved" and nothing attaches.
//
PDEVICE_OBJECT  BcTargetDevice = NULL;
static PDEVICE_OBJECT BcL2VolumeDevice = NULL;

//
// The linker needs at least one absolute (ADDR64) relocation, otherwise it
// emits no .reloc section.  A kernel image without a relocation directory
// cannot be moved off its preferred base (0x140000000 is in user-mode range)
// and the loader rejects it with STATUS_CONFLICTING_ADDRESSES (0xC0000018).
// BcImageAnchor is defined in reloc.c and is only ever referenced here, so
// clang cannot fold the address and a real relocation survives to the linker.
//
extern const ULONG_PTR BcImageAnchor;
static const ULONG_PTR * volatile BcImageAnchorKeep = &BcImageAnchor;

//
// Bring-up breadcrumb.  During initialisation the driver writes a step
// number to \Registry\Machine\Software\BlockCacheDiag\Stage and flushes it,
// so a bugcheck inside DriverEntry still leaves a record on disk of the last
// step that started.  The key lives in the Software hive on purpose: the
// Services key may be held by the service control manager while it is
// loading us.  This is debug scaffolding, not part of the final product.
//
#define BC_DIAG_KEY     L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\blockcache\\Parameters"
#define BC_DIAG_VALUE   L"Stage"

//
// Attach-path diagnostics.  The Stage breadcrumb only keeps the *last* step,
// so "did the driver actually attach to a volume?" cannot be answered from
// it.  These counters are written once per outcome and stay in the registry.
//
static ULONG BcDbgAttachVolume = 0;   // successful volume attaches
static ULONG BcDbgSkip         = 0;   // candidates skipped (other volume / not stack top)
static BC_DIAG BcDiag;                // read-path / write-path rejection counters

extern ULONG BcL2OpenCount;
extern ULONG BcL2CloseCount;
extern ULONG_PTR BcL2HandleAtWrite;
extern ULONG BcL2LastIosbStatus;   // last cache-file I/O status, from l2.c
BOOLEAN BcShuttingDown = FALSE;
BOOLEAN BcShutdownCloseTimedOut = FALSE;
static ULONG BcDbgCreateFail   = 0;   // IoCreateDevice failures
static ULONG BcDbgVpbMatch     = 0;   // volume matched by its Vpb instead of by pointer
static ULONG BcDbgComplete     = 0;   // read completions seen (safe at any IRQL)
static volatile LONG BcDiagSuppress = 0; // >0 while inside AddDevice (early boot: no registry I/O)

VOID
BcMarkValue(
    _In_ PCWSTR ValueName,
    _In_ ULONG  Value
    )
{
    OBJECT_ATTRIBUTES   oa;
    UNICODE_STRING      keyName;
    UNICODE_STRING      valueName;
    HANDLE              key = NULL;
    ULONG               disposition = 0;
    NTSTATUS            status;

    //
    // Registry writes need PASSIVE_LEVEL.  Completion routines run at
    // whatever IRQL the lower driver completed at, and a Zw* call there
    // bugchecks the machine, so the breadcrumbs are silently skipped
    // instead of being allowed to lie about the crash site.
    //
    if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
        return;
    }

    //
    // 2026-12-15: AddDevice runs while the boot volume stack is being built,
    // before the file system is mounted.  Flushing the registry hive there
    // requires volume I/O on a stack that is not ready yet and turned the
    // boot into INACCESSIBLE_BOOT_DEVICE (0x7B).  No registry breadcrumbs
    // from inside AddDevice.
    //
    if (InterlockedCompareExchange(&BcDiagSuppress, 0, 0) > 0) {
        return;
    }

    RtlInitUnicodeString(&keyName, BC_DIAG_KEY);

    InitializeObjectAttributes(&oa,
                               &keyName,
                               OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE,
                               NULL,
                               NULL);

    status = ZwCreateKey(&key,
                         KEY_SET_VALUE,
                         &oa,
                         0,
                         NULL,
                         REG_OPTION_NON_VOLATILE,
                         &disposition);

    if (!NT_SUCCESS(status)) {
        return;
    }

    RtlInitUnicodeString(&valueName, (PWSTR)ValueName);

    ZwSetValueKey(key, &valueName, 0, REG_DWORD, &Value, sizeof(Value));

    //
    // Forced to disk: a bugcheck does not flush the hive by itself, and the
    // whole point of the breadcrumb is to survive the bugcheck.
    //
    ZwFlushKey(key);
    ZwClose(key);
}

static VOID
BcMarkStage(
    _In_ ULONG Stage
    )
{
    BcMarkValue(BC_DIAG_VALUE, Stage);
}

//
// Boot-time safety configuration.
//
// The driver is installed as a boot-start service (start= system) so that it
// attaches to a volume *before* a file system mounts on top of it.  These
// values make a bad build recoverable without a rescue disk:
//
//   Disabled        - 1: DriverEntry refuses to load at all.
//   BootAttempt     - incremented on every DriverEntry; the user mode checker
//                     resets it to 0 once the machine proved healthy.
//   MaxBootAttempt  - once the counter passes this limit the driver still
//                     loads but attaches nothing, so a bugcheck inside the
//                     attach path cannot turn the machine into a boot loop.
//   AllowLiveAttach - 0 (default): a device that already has something
//                     attached above it is left alone.  A filter may only
//                     become the *top* of a stack on its own terms; inserting
//                     under a live file system without bumping that file
//                     system's StackSize is what bugchecked this machine five
//                     times on 2026-12-07.
//   EnableDumpGuard - 0 (default): the passthrough guard on disk partition
//                     devices is off until M3 makes it dump-safe.
//
#define BC_PARA_KEY L"\\Registry\\Machine\\System\\CurrentControlSet\\Services\\blockcache\\Parameters"

typedef struct _BC_CONFIG {
    ULONG   Disabled;
    ULONG   BootAttempt;
    ULONG   MaxBootAttempt;
    ULONG   AllowLiveAttach;
    ULONG   EnableDumpGuard;
    ULONG   CacheReads;       // 0 = the cached volume still passes reads through
    ULONG   Populate;         // 0 = misses are not written into the cache file
    ULONG   AutoAttach;       // 1 = boot-time worker attaches the target itself
    WCHAR   TargetVolume[64];
    WCHAR   AutoL2Path[BC_L2_PATH_MAX + 1];
} BC_CONFIG;

static BC_CONFIG BcConfig;
static BOOLEAN   BcAttachAllowed = FALSE;

//
// Boot-time auto attach.  The worker runs once at boot and exits as soon as
// the target volume and cache file are both usable (or after two minutes).
// No user-mode task is required, so this also works on a machine that never
// logs in.
//
#define BC_AUTO_POLL_MS         500
#define BC_AUTO_MAX_ATTEMPTS    240     // 2 minutes

static KEVENT   BcAutoStopEvent;
static BOOLEAN  BcAutoEventInit = FALSE;
static PVOID    BcAutoThreadObj = NULL;

//
// Exported by ntoskrnl; non-zero while the system booted into safe mode.  A
// safe-mode boot must never touch the volume stacks, it is the operator's
// way out of a bad boot-start driver.
//
// InitSafeBootMode was tried as a safe-boot gate: the symbol is not declared
// by the WDK headers, and referencing it through the kernel import library
// yielded a non-zero value on a normal boot, so the gate blocked every load.

static NTSTATUS
BcReadDword(
    _In_ HANDLE Key,
    _In_ PCWSTR ValueName,
    _Out_ PULONG Value
    )
{
    UNICODE_STRING                  name;
    UCHAR                           buf[sizeof(KEY_VALUE_PARTIAL_INFORMATION) + sizeof(ULONG)];
    PKEY_VALUE_PARTIAL_INFORMATION  info;
    ULONG                           len = 0;
    NTSTATUS                        status;

    *Value = 0;
    info = (PKEY_VALUE_PARTIAL_INFORMATION)buf;

    RtlInitUnicodeString(&name, ValueName);

    status = ZwQueryValueKey(Key,
                             &name,
                             KeyValuePartialInformation,
                             buf,
                             sizeof(buf),
                             &len);

    if (!NT_SUCCESS(status)) {
        return status;
    }

    if (info->Type != REG_DWORD || info->DataLength < sizeof(ULONG)) {
        return STATUS_OBJECT_TYPE_MISMATCH;
    }

    *Value = *(PULONG)info->Data;
    return STATUS_SUCCESS;
}

static VOID
BcWriteDword(
    _In_ HANDLE Key,
    _In_ PCWSTR ValueName,
    _In_ ULONG Value
    )
{
    UNICODE_STRING name;

    RtlInitUnicodeString(&name, ValueName);
    ZwSetValueKey(Key, &name, 0, REG_DWORD, &Value, sizeof(Value));
}

//
// Reads a REG_SZ parameter into a fixed buffer.  The stored data is not
// guaranteed to be NUL terminated (the installer may write it without one),
// so the length comes from KeyValuePartialInformation, not from a scan.
//
static NTSTATUS
BcReadString(
    _In_ HANDLE Key,
    _In_ PCWSTR ValueName,
    _Out_writes_(Count) PWSTR Buffer,
    _In_ ULONG Count
    )
{
    static UCHAR                    s_buf[sizeof(KEY_VALUE_PARTIAL_INFORMATION) +
                                           (BC_L2_PATH_MAX + 1) * sizeof(WCHAR)];
    UNICODE_STRING                  name;
    PKEY_VALUE_PARTIAL_INFORMATION  info;
    ULONG                           len = 0;
    NTSTATUS                        status;
    ULONG                           chars;

    info = (PKEY_VALUE_PARTIAL_INFORMATION)s_buf;

    RtlInitUnicodeString(&name, ValueName);

    status = ZwQueryValueKey(Key,
                             &name,
                             KeyValuePartialInformation,
                             s_buf,
                             sizeof(s_buf),
                             &len);

    if (!NT_SUCCESS(status)) {
        return status;
    }

    if (info->Type != REG_SZ || info->DataLength < sizeof(WCHAR)) {
        return STATUS_OBJECT_TYPE_MISMATCH;
    }

    chars = info->DataLength / sizeof(WCHAR);
    while (chars > 0 && ((PWCHAR)info->Data)[chars - 1] == L'\0') {
        chars--;
    }

    if (chars == 0 || chars >= Count) {
        return STATUS_INVALID_PARAMETER;
    }

    RtlCopyMemory(Buffer, info->Data, chars * sizeof(WCHAR));
    Buffer[chars] = L'\0';
    return STATUS_SUCCESS;
}

static VOID
BcLoadConfig(VOID)
{
    OBJECT_ATTRIBUTES   oa;
    UNICODE_STRING      keyName;
    HANDLE              key = NULL;
    ULONG               disposition = 0;
    NTSTATUS            status;

    RtlZeroMemory(&BcConfig, sizeof(BcConfig));

    BcConfig.MaxBootAttempt = 3;
    RtlStringCchCopyW(BcConfig.TargetVolume,
                      RTL_NUMBER_OF(BcConfig.TargetVolume),
                      BC_TARGET_DEVICE_NAME);

    RtlInitUnicodeString(&keyName, BC_PARA_KEY);
    InitializeObjectAttributes(&oa,
                               &keyName,
                               OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE,
                               NULL,
                               NULL);

    status = ZwCreateKey(&key,
                         KEY_ALL_ACCESS,
                         &oa,
                         0,
                         NULL,
                         REG_OPTION_NON_VOLATILE,
                         &disposition);

    //
    // No Parameters key yet: run with the built-in defaults and no boot
    // budget bookkeeping.  The very first boot after install lands here,
    // which is also the boot the user mode installer prepares.
    //
    if (!NT_SUCCESS(status)) {
        return;
    }

    BcReadDword(key, L"Disabled", &BcConfig.Disabled);
    BcReadDword(key, L"BootAttempt", &BcConfig.BootAttempt);
    BcReadDword(key, L"MaxBootAttempt", &BcConfig.MaxBootAttempt);
    BcReadDword(key, L"AllowLiveAttach", &BcConfig.AllowLiveAttach);
    BcReadDword(key, L"EnableDumpGuard", &BcConfig.EnableDumpGuard);

    //
    // CacheReads and Populate default to 1.  They must only be overwritten
    // when the value really exists: BcReadDword zeroes the caller's variable
    // before it knows whether the query succeeds, so an unconditional call
    // turned "no registry value" into "caching disabled".  That is exactly why
    // every read was rejected with RejPolicy until 2026-12-07.
    //
    BcConfig.CacheReads = 1;
    BcConfig.Populate = 1;

    {
        ULONG value;

        if (NT_SUCCESS(BcReadDword(key, L"CacheReads", &value))) {
            BcConfig.CacheReads = value;
        }

        if (NT_SUCCESS(BcReadDword(key, L"Populate", &value))) {
            BcConfig.Populate = value;
        }
    }

    //
    // The target volume was never read back before 2026-12-07, so every build
    // silently used the compiled-in \DosDevices\F: default.  A guest with no
    // F: then reported TargetResolved=0 / STATUS_OBJECT_NAME_NOT_FOUND and
    // attached nothing.
    //
    if (NT_SUCCESS(BcReadString(key,
                                L"TargetVolume",
                                BcConfig.TargetVolume,
                                RTL_NUMBER_OF(BcConfig.TargetVolume)))) {
        BcMarkValue(L"TargetFromConfig", 1);
    } else {
        BcMarkValue(L"TargetFromConfig", 0);
    }

    //
    // Optional boot-time auto attach.  The path is several characters longer
    // than TargetVolume, so it gets its own registry read into a full-size
    // buffer.  An absent value leaves AutoL2Path empty and disables the
    // feature even if AutoAttach was set.
    //
    {
        ULONG autoValue = 0;

        if (NT_SUCCESS(BcReadDword(key, L"AutoAttach", &autoValue))) {
            BcConfig.AutoAttach = autoValue;
        }
    }
    BcReadString(key,
                 L"AutoL2Path",
                 BcConfig.AutoL2Path,
                 RTL_NUMBER_OF(BcConfig.AutoL2Path));

    if (BcConfig.MaxBootAttempt == 0) {
        BcConfig.MaxBootAttempt = 3;
    }

    BcConfig.BootAttempt++;
    BcWriteDword(key, L"BootAttempt", BcConfig.BootAttempt);
    ZwFlushKey(key);
    ZwClose(key);
}

static BOOLEAN
BcIsStackTop(
    _In_ PDEVICE_OBJECT Device
    )
{
    return (Device->AttachedDevice == NULL);
}

//
// Forward declarations.
//
static NTSTATUS
BcCreateControlDevice(
    _In_ PDRIVER_OBJECT DriverObject
    );

static NTSTATUS
BcEnumerateAndAttach(
    _In_ PDRIVER_OBJECT DriverObject
    );

static VOID
BcAttachByPath(
    _In_ PDRIVER_OBJECT DriverObject,
    _In_ PUNICODE_STRING FullPath,
    _In_ BOOLEAN IsVolume
    );

static NTSTATUS
BcControlDispatch(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    );

//
// One block queued for the cache file.  The work item is allocated in the
// dispatch path, where PASSIVE_LEVEL is still available, because a completion
// routine runs at DISPATCH_LEVEL and must not call IoAllocateWorkItem.
//
typedef struct _BC_POPULATE_WORK {
    PIO_WORKITEM    WorkItem;
    PBC_DEV_EXT     Ext;
    ULONG           Slot;
    ULONG           SourceBlock;
    ULONG           Generation;
    UCHAR           Data[BC_BLOCK_SIZE];
} BC_POPULATE_WORK, *PBC_POPULATE_WORK;

static NTSTATUS
BcPowerComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    );

static NTSTATUS
BcPnpComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    );

static NTSTATUS
BcStopComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    );

static NTSTATUS
BcReadComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    );

static NTSTATUS
BcWriteComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    );

static VOID
BcCompleteIrp(
    _In_ PIRP Irp,
    _In_ NTSTATUS Status
    );

static PBC_DEV_EXT
BcFindVolume(
    _In_ ULONG VolumeId
    );

static PBC_DEV_EXT
BcFindTargetVolume(VOID);

static PBC_DEV_EXT
BcFindVolumeByPhysical(
    _In_ PDEVICE_OBJECT Physical
    );

static PBC_DEV_EXT
BcFindVolumeByDosName(
    _In_ PCUNICODE_STRING Dos
    );

static VOID
BcAutoAttachThread(
    _In_ PVOID Context
    );

//
// All non-paged code lives in INIT until the driver is loaded; the rest is
// pageable.
//
#pragma alloc_text(INIT, DriverEntry)
#pragma alloc_text(INIT, BcCreateControlDevice)
#pragma alloc_text(INIT, BcEnumerateAndAttach)

#define BC_IS_CONTROL(d)    ((d) == BcControlDevice)

/*++

Routine Description:

    Driver entry point.  Creates the control device, then walks the
    \Device\HarddiskVolumeX and \Device\HarddiskX\DRX name space and attaches
    a filter device object on top of everything it finds.

Arguments:

    DriverObject - the driver object being initialized.
    RegistryPath - unused.

Return Value:

    STATUS_SUCCESS on success.

--*/
NTSTATUS
DriverEntry(
    _In_ PDRIVER_OBJECT DriverObject,
    _In_ PUNICODE_STRING RegistryPath
    )
{
    ULONG i;
    NTSTATUS status;

    UNREFERENCED_PARAMETER(RegistryPath);

    //
    // Keep the anchor reference alive so the .reloc section survives linking.
    //
    if (BcImageAnchorKeep == NULL) {
        return STATUS_UNSUCCESSFUL;
    }

    BcMarkStage(1);             // DriverEntry entered

    //
    // The machine may be booting from a build that bugchecked last time.
    // Read the budget before touching any device stack.
    //
    BcLoadConfig();

    KeInitializeEvent(&BcAutoStopEvent, NotificationEvent, FALSE);
    BcAutoEventInit = TRUE;

    //
    // Disabled means fail open: load as a pure passthrough filter instead of
    // failing DriverEntry.  Returning STATUS_UNSUCCESSFUL here while the
    // service is listed in the Volume class UpperFilters makes the class
    // filter fail during boot and the machine bugchecks 0x7B
    // INACCESSIBLE_BOOT_DEVICE.  Keep the filter device in the stack, reject
    // every cache-enabling IOCTL, and never set CacheEnabled.
    //
    if (BcConfig.Disabled != 0) {
        BcAttachAllowed = FALSE;
        BcMarkStage(900);       // disabled by configuration: load inert
    } else if (BcConfig.BootAttempt > BcConfig.MaxBootAttempt) {
        //
        // The last MaxBootAttempt boots did not reach user mode.  Load, but
        // stay inert: the operator gets a usable desktop and can fix the
        // configuration instead of fighting a boot loop.
        //
        BcAttachAllowed = FALSE;
        BcMarkStage(902);       // boot budget exhausted, inert
    } else {
        BcAttachAllowed = TRUE;
    }

    KeInitializeSpinLock(&BcGlobalLock);
    KeInitializeSpinLock(&BcDeviceListLock);
    InitializeListHead(&BcDeviceList);

    DriverObject->MajorFunction[IRP_MJ_CREATE] = BcDispatchCreate;
    DriverObject->MajorFunction[IRP_MJ_CLOSE] = BcDispatchClose;
    DriverObject->MajorFunction[IRP_MJ_CLEANUP] = BcDispatchCleanup;
    DriverObject->MajorFunction[IRP_MJ_READ] = BcDispatchRead;
    DriverObject->MajorFunction[IRP_MJ_WRITE] = BcDispatchWrite;
    DriverObject->MajorFunction[IRP_MJ_FLUSH_BUFFERS] = BcDispatchFlush;
    DriverObject->MajorFunction[IRP_MJ_SHUTDOWN] = BcDispatchShutdown;
    DriverObject->MajorFunction[IRP_MJ_DEVICE_CONTROL] = BcDispatchDeviceControl;
    DriverObject->MajorFunction[IRP_MJ_POWER] = BcDispatchPower;
    DriverObject->MajorFunction[IRP_MJ_SYSTEM_CONTROL] = BcDispatchSystemControl;
    DriverObject->MajorFunction[IRP_MJ_PNP] = BcDispatchPnp;

    //
    // Anything we did not name explicitly is a plain passthrough.
    //
    for (i = 0; i <= IRP_MJ_MAXIMUM_FUNCTION; i++) {
        if (DriverObject->MajorFunction[i] == NULL) {
            DriverObject->MajorFunction[i] = BcDispatchPassthrough;
        }
    }

    DriverObject->DriverUnload = BcUnload;

    //
    // The control device must exist before anything else; without it the
    // user mode tool has no way in.
    //
    status = BcCreateControlDevice(DriverObject);

    if (!NT_SUCCESS(status)) {
        BcMarkStage(91);        // control device failed
        return status;
    }

    BcMarkStage(2);             // control device created

    //
    // M2: resolve the single volume that gets a cache.  \DosDevices\F: is
    // the mounted volume; the device object it points at is the physical
    // device the volume stack is built on, which is what BcAttachByPath
    // compares against before attaching.
    //
    {
        UNICODE_STRING  targetPath;
        PFILE_OBJECT    targetFile = NULL;
        PDEVICE_OBJECT  targetDevice = NULL;

        RtlInitUnicodeString(&targetPath, BcConfig.TargetVolume);

        BcMarkStage(3);         // about to resolve the target volume

        status = IoGetDeviceObjectPointer(
                     &targetPath,
                     FILE_READ_DATA,
                     &targetFile,
                     &targetDevice
                     );

        if (NT_SUCCESS(status)) {
            BcTargetDevice = targetDevice;
            ObDereferenceObject(targetFile);
            BcMarkStage(4);     // target volume resolved
            BcMarkValue(L"TargetResolved", 1);
        } else {
            BcMarkStage(5);     // target volume not resolved
            BcMarkValue(L"TargetResolved", 0);
            BcMarkValue(L"TargetStatus", (ULONG)status);
        }
    }

    //
    // Attach to whatever is already in the system.  Failures here are not
    // fatal: a volume we cannot attach to simply stays un-cached.
    //
    if (BcAttachAllowed || BcConfig.Disabled != 0) {
        //
        // Volume attach is PnP driven from here on.  The driver is registered
        // as an upper filter of the Volume class, so the I/O manager calls
        // BcAddDevice() for every volume device while it starts - i.e. before
        // a file system mounts on it, which is the only point where becoming
        // part of a volume stack is safe.  Walking the device namespace from
        // DriverEntry and inserting under an already mounted volume is what
        // bugchecked the test guest with 0x44 MULTIPLE_IRP_COMPLETE_REQUESTS:
        // the file system's IRPs were allocated with a stack size that did not
        // include this device.
        //
        DriverObject->DriverExtension->AddDevice = BcAddDevice;
        BcMarkStage(202);       // PnP attach path registered

        //
        // P2: optionally drive ATTACH + OPEN_L2 ourselves at boot.  This is
        // a deferred worker on purpose: the driver is loaded before volumes
        // are mounted, so resolving \DosDevices\F: and opening C:\...
        // here would fail with STATUS_OBJECT_NAME_NOT_FOUND.  The worker
        // retries while user mode starts, then exits.
        //
        if (BcConfig.AutoAttach != 0 &&
            BcConfig.AutoL2Path[0] != L'\0') {
            HANDLE threadHandle = NULL;
            NTSTATUS threadStatus;

            threadStatus = PsCreateSystemThread(&threadHandle,
                                                THREAD_ALL_ACCESS,
                                                NULL,
                                                NULL,
                                                NULL,
                                                BcAutoAttachThread,
                                                NULL);
            if (NT_SUCCESS(threadStatus)) {
                PVOID threadObject = NULL;

                threadStatus = ObReferenceObjectByHandle(
                                   threadHandle,
                                   THREAD_ALL_ACCESS,
                                   *PsThreadType,
                                   KernelMode,
                                   &threadObject,
                                   NULL);
                ZwClose(threadHandle);
                if (NT_SUCCESS(threadStatus)) {
                    BcAutoThreadObj = threadObject;
                    BcMarkValue(L"AutoAttachArmed", 1);
                } else {
                    BcMarkValue(L"AutoThreadRefFail", (ULONG)threadStatus);
                }
            } else {
                BcMarkValue(L"AutoThreadFail", (ULONG)threadStatus);
            }
        }
    } else {
        BcMarkStage(201);       // inert: PnP attach path not registered
    }

    BcMarkStage(500);           // DriverEntry about to return success

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Creates \Device\BlockCacheCtrl and its \DosDevices symlink.

--*/
static NTSTATUS
BcCreateControlDevice(
    _In_ PDRIVER_OBJECT DriverObject
    )
{
    static const GUID controlClassGuid =
        { 0x7b2c6c4a, 0x1f63, 0x4d8e, { 0x9a, 0x31, 0x8f, 0x44, 0x2c, 0x7e, 0x61, 0xb5 } };
    NTSTATUS        status;
    PDEVICE_OBJECT  device;
    UNICODE_STRING  devName;
    UNICODE_STRING  symName;
    PBC_DEV_EXT     ext;

    RtlInitUnicodeString(&devName, BC_CTRL_DEVICE_NAME);

    // The control IOCTLs can enable/disable caching and open/close the L2
    // file, so only SYSTEM and Administrators may open the device.  The
    // previous IoCreateDevice call inherited the default DACL, which gave
    // standard users FILE_READ_DATA/FILE_WRITE_DATA and access to every
    // FILE_ANY_ACCESS control code.
    status = IoCreateDeviceSecure(
                 DriverObject,
                 sizeof(BC_DEV_EXT),
                 &devName,
                 FILE_DEVICE_UNKNOWN,
                 FILE_DEVICE_SECURE_OPEN,
                 FALSE,
                 &SDDL_DEVOBJ_SYS_ALL_ADM_ALL,
                 &controlClassGuid,
                 &device
                 );

    if (!NT_SUCCESS(status)) {
        return status;
    }

    //
    // The control IOCTLs are METHOD_BUFFERED: without DO_BUFFERED_IO the
    // I/O manager leaves Irp->AssociatedIrp.SystemBuffer NULL and the very
    // first GET_VERSION would dereference NULL.
    //
    device->Flags |= DO_BUFFERED_IO;
    device->Flags &= ~DO_DEVICE_INITIALIZING;

    RtlInitUnicodeString(&symName, BC_CTRL_SYMLINK_NAME);

    status = IoCreateSymbolicLink(&symName, &devName);

    if (!NT_SUCCESS(status)) {
        IoDeleteDevice(device);
        return status;
    }

    ext = (PBC_DEV_EXT)device->DeviceExtension;
    RtlZeroMemory(ext, sizeof(BC_DEV_EXT));

    ext->Type = BcDeviceControl;
    ext->Self = device;
    KeInitializeSpinLock(&ext->Lock);

    BcControlDevice = device;

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Attaches to every volume and every disk partition device object that
    exists at load time.  Newly arriving disks are picked up by the PnP
    path in M3; M1 only covers what is already there.

--*/
static NTSTATUS
BcEnumerateAndAttach(
    _In_ PDRIVER_OBJECT DriverObject
    )
{
    WCHAR           buf[64];
    UNICODE_STRING  path;
    ULONG           i;
    ULONG           r;

    path.Buffer = buf;
    path.MaximumLength = sizeof(buf);
    path.Length = 0;

    for (i = 0; i < 32; i++) {
        RtlUnicodeStringPrintf(&path, L"\\Device\\HarddiskVolume%u", i);
        BcMarkStage(10 + i);    // about to attach \Device\HarddiskVolumeN
        BcAttachByPath(DriverObject, &path, TRUE);
    }

    for (i = 0; i < 16; i++) {
        for (r = 0; r < 4; r++) {
            RtlUnicodeStringPrintf(&path, L"\\Device\\Harddisk%u\\DR%u", i, r);
            BcMarkStage(100 + (i * 4) + r);  // about to attach \Device\HarddiskX\DRY
            BcAttachByPath(DriverObject, &path, FALSE);
        }
    }

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Looks up FullPath and, if it resolves, creates a filter device object on
    top of it.  IsVolume selects the fat BC_DEV_EXT (cache state) over the
    thin BC_DUMP_EXT (dump-path guard only).

--*/
static VOID
BcAttachByPath(
    _In_ PDRIVER_OBJECT DriverObject,
    _In_ PUNICODE_STRING FullPath,
    _In_ BOOLEAN IsVolume
    )
{
    NTSTATUS        status;
    PFILE_OBJECT    file;
    PDEVICE_OBJECT  physical;
    PDEVICE_OBJECT  device;

    status = IoGetDeviceObjectPointer(
                 FullPath,
                 FILE_READ_DATA,
                 &file,         // file object, dereferenced below
                 &physical      // device object we attach on top of
                 );

    if (!NT_SUCCESS(status)) {
        return;
    }

    //
    // M2: only the target volume is cached.  Every other volume would get
    // an un-cached filter device, which only adds stack depth and failure
    // modes, so it is skipped entirely.
    //
    if (IsVolume && physical != BcTargetDevice) {
        BcMarkValue(L"SkipCount", ++BcDbgSkip);
        ObDereferenceObject(file);
        return;
    }

    //
    // SAFETY INVARIANT.  We only ever become the top of a stack.  Inserting
    // a device *between* an existing upper device and this one means the
    // upper device's StackSize no longer matches the number of stack
    // locations it reserves, and its very next IoCallDriver walks off the
    // end of the IRP's stack array and bugchecks the box (0x3B / 0xC0000005
    // inside ntoskrnl, five times on 2026-12-07).  Anything with a device
    // attached above it - which includes every mounted volume - is skipped
    // unless AllowLiveAttach explicitly opts in.
    //
    if (BcConfig.AllowLiveAttach == 0 && !BcIsStackTop(physical)) {
        BcMarkStage(IsVolume ? 700 : 710);  // skipped: stack already has an upper device
        BcMarkValue(L"SkipCount", ++BcDbgSkip);
        ObDereferenceObject(file);
        return;
    }

    status = IoCreateDevice(
                 DriverObject,
                 IsVolume ? sizeof(BC_DEV_EXT) : sizeof(BC_DUMP_EXT),
                 NULL,
                 FILE_DEVICE_UNKNOWN,
                 FILE_DEVICE_SECURE_OPEN,
                 FALSE,
                 &device
                 );

    if (NT_SUCCESS(status)) {
        device->Flags &= ~DO_DEVICE_INITIALIZING;

        if (IsVolume) {
            BcAttachVolume(device, physical);
            BcMarkValue(L"AttachVolume", ++BcDbgAttachVolume);
        } else if (BcConfig.EnableDumpGuard != 0) {
            BcAttachDumpGuard(device, physical);
        } else {
            //
            // Nothing to do with a disk partition stack in M2; drop the
            // device object instead of leaving an unattached one behind.
            //
            IoDeleteDevice(device);
        }
    }
    else {
        BcMarkValue(L"CreateFail", ++BcDbgCreateFail);
    }

    ObDereferenceObject(file);
}

/*++

Routine Description:

    Volume upper filter entry point.  Called by the I/O manager when the
    Volume class starts a device and our service is listed in
    {71a27cdd-812a-11d0-bec7-08002be2092f}\UpperFilters.

    Only the configured target volume gets a device object: every other
    volume answers STATUS_SUCCESS without a device, which is how a filter
    declines a device it has nothing to do with.

--*/
NTSTATUS
BcAddDevice(
    _In_ PDRIVER_OBJECT DriverObject,
    _In_ PDEVICE_OBJECT PhysicalDeviceObject
    )
{
    NTSTATUS        status;
    PDEVICE_OBJECT  device = NULL;

    InterlockedIncrement(&BcDiagSuppress);

    //
    // Every volume gets a device object; none of them caches anything until
    // user mode names one with BC_IOCTL_ATTACH_VOLUME.  Attaching to all of
    // them is what a class filter is for, and it is safe here because the
    // file system has not mounted yet.
    //
    status = IoCreateDevice(DriverObject,
                            sizeof(BC_DEV_EXT),
                            NULL,
                            FILE_DEVICE_DISK,
                            FILE_DEVICE_SECURE_OPEN,
                            FALSE,
                            &device);

    if (!NT_SUCCESS(status)) {
        InterlockedDecrement(&BcDiagSuppress);
        return status;
    }

    status = BcAttachVolume(device, PhysicalDeviceObject);

    if (!NT_SUCCESS(status)) {
        IoDeleteDevice(device);
        InterlockedDecrement(&BcDiagSuppress);
        return STATUS_SUCCESS;
    }

    //
    // Cleared only once the device is published in the stack.
    //
    device->Flags &= ~DO_DEVICE_INITIALIZING;

    InterlockedIncrement((PLONG)&BcDbgAttachVolume);
    InterlockedDecrement(&BcDiagSuppress);

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Attaches a cache filter device object to a volume stack and initializes
    its L1 table.

--*/
NTSTATUS
BcAttachVolume(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PDEVICE_OBJECT PhysicalDevice
    )
{
    PDEVICE_OBJECT  next;
    PBC_DEV_EXT     ext;
    KIRQL           oldIrql;

    //
    // ORDER MATTERS.  IoAttachDeviceToDeviceStack publishes this device
    // object as the new top of the volume stack, and from that instant the
    // I/O manager can hand us IRPs.  On a live volume (F: carries the
    // workspace, so it is never idle) that happens within microseconds, so
    // the extension must be fully valid *before* the attach call.  Doing the
    // RtlZeroMemory afterwards left NextLower NULL and crashed the machine
    // with 0x3B inside IoCallDriver.  NextLower is provisionally set to the
    // device we are attaching to, which is exactly what the stack will give
    // us back while our own device is the top of the stack.
    //
    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;
    RtlZeroMemory(ext, sizeof(BC_DEV_EXT));

    ext->Type = BcDeviceVolume;
    ext->Self = DeviceObject;
    ext->NextLower = PhysicalDevice;
    ext->Lower = PhysicalDevice;
    KeInitializeSpinLock(&ext->Lock);
    KeInitializeEvent(&ext->L2DrainEvent, SynchronizationEvent, FALSE);
    KeInitializeMutex(&ext->L2ControlLock, 0);

    ext->VolumeId = InterlockedIncrement((PLONG)&BcNextVolumeId) - 1;
    {
        WCHAR diagName[32];

        RtlStringCchPrintfW(diagName, RTL_NUMBER_OF(diagName),
                            L"Vol%uSelf", ext->VolumeId);
        BcMarkValue(diagName, (ULONG)(ULONG_PTR)DeviceObject);

        RtlStringCchPrintfW(diagName, RTL_NUMBER_OF(diagName),
                            L"Vol%uLow", ext->VolumeId);
        BcMarkValue(diagName, (ULONG)(ULONG_PTR)PhysicalDevice);
    }

    //
    // A volume upper filter is attached to every volume long before user mode
    // knows which one the operator wants cached, so caching starts off and is
    // turned on later with BC_IOCTL_ATTACH_VOLUME.
    //
    ext->CacheEnabled = FALSE;
    ext->Excluded = FALSE;
    ext->Bypassed = FALSE;

    //
    // A filter device must reserve one stack location more than the device it
    // sits on, and must inherit the lower device's transfer method.  Without
    // this the I/O manager allocates IRPs sized for our 1-deep stack and the
    // first IRP that walks down the four-deep volume stack runs off the end of
    // the stack-location array, which corrupts pool and bugchecks inside
    // ntoskrnl (0x3B / 0xC0000005) a few milliseconds after DriverEntry
    // returns.
    //
    DeviceObject->StackSize = PhysicalDevice->StackSize + 1;
    DeviceObject->AlignmentRequirement = PhysicalDevice->AlignmentRequirement;
    DeviceObject->Flags |= PhysicalDevice->Flags & (DO_BUFFERED_IO | DO_DIRECT_IO);

    //
    // M2: the L2 cache file is not opened here.  It lives on another volume
    // and opening it during DriverEntry would deadlock the mount, so the
    // user mode tool opens it with BC_IOCTL_OPEN_L2 once the system is up.
    //

    BcMarkStage(300);           // volume: about to publish into the stack

    next = IoAttachDeviceToDeviceStack(DeviceObject, PhysicalDevice);

    if (next == NULL) {
        ext->Type = BcDeviceControl;
        ext->NextLower = NULL;
        return STATUS_NO_SUCH_DEVICE;
    }

    ext->NextLower = next;

    BcMarkStage(301);           // volume: published, chained to the real lower

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);
    InsertTailList(&BcDeviceList, &ext->ListEntry);
    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    BcMarkStage(302);           // volume: attach complete

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Attaches a pure passthrough guard to a disk partition stack.  Used to
    keep the dump path intact: no caching, no allocation, no failure.

--*/
NTSTATUS
BcAttachDumpGuard(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PDEVICE_OBJECT PhysicalDevice
    )
{
    PDEVICE_OBJECT  next;
    PBC_DUMP_EXT    ext;
    KIRQL           oldIrql;

    //
    // Same ordering rule as BcAttachVolume: make the extension valid before
    // the attach publishes us into the stack.
    //
    ext = (PBC_DUMP_EXT)DeviceObject->DeviceExtension;
    RtlZeroMemory(ext, sizeof(BC_DUMP_EXT));

    ext->Type = BcDeviceDumpGuard;
    ext->Self = DeviceObject;
    ext->NextLower = PhysicalDevice;
    ext->Lower = PhysicalDevice;

    DeviceObject->StackSize = PhysicalDevice->StackSize + 1;
    DeviceObject->AlignmentRequirement = PhysicalDevice->AlignmentRequirement;
    DeviceObject->Flags |= PhysicalDevice->Flags & (DO_BUFFERED_IO | DO_DIRECT_IO);

    next = IoAttachDeviceToDeviceStack(DeviceObject, PhysicalDevice);

    if (next == NULL) {
        ext->Type = BcDeviceControl;
        ext->NextLower = NULL;
        return STATUS_NO_SUCH_DEVICE;
    }

    ext->NextLower = next;

    BcMarkStage(311);           // dump guard: published and chained

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);
    InsertTailList(&BcDeviceList, &ext->ListEntry);
    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Detaches from the lower device and releases the per-device cache state.

--*/
VOID
BcDetach(
    _In_ PDEVICE_OBJECT DeviceObject
    )
{
    PBC_DEV_EXT ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    if (ext->Type == BcDeviceVolume) {
        if (ext->ShutdownRegistered &&
            KeGetCurrentIrql() == PASSIVE_LEVEL) {
            IoUnregisterShutdownNotification(DeviceObject);
            ext->ShutdownRegistered = FALSE;
        }
        BcMarkValue(L"DetachL2Start", 1);
        BcL2Close(ext);
        BcMarkValue(L"DetachL2Done", 1);
    }

    IoDetachDevice(ext->NextLower);
}

//
// Register the selected cache volume with the I/O manager so that its
// IRP_MJ_SHUTDOWN reaches BcDispatchShutdown.  Without this the driver only
// sees shutdown IRPs that happen to be passed down the volume stack, which
// is not guaranteed for a filter and left the L2 handle open across power-off.
// Must be called at PASSIVE_LEVEL.
//
static VOID
BcEnsureShutdownRegistration(
    _In_ PBC_DEV_EXT Ext
    )
{
    if (Ext->ShutdownRegistered || Ext->Type != BcDeviceVolume ||
        Ext->Self == NULL || KeGetCurrentIrql() > PASSIVE_LEVEL) {
        return;
    }

    if (NT_SUCCESS(IoRegisterShutdownNotification(Ext->Self))) {
        Ext->ShutdownRegistered = TRUE;
        BcMarkValue(L"ShutdownRegistered", 1);
    } else {
        BcMarkValue(L"ShutdownRegisterFail", 1);
    }
}

/*++

Routine Description:

    Unload.  Removes the symlink, detaches from every device in the global
    list, then deletes the device objects.

--*/
VOID
BcUnload(
    _In_ PDRIVER_OBJECT DriverObject
    )
{
    UNICODE_STRING  symName;
    LIST_ENTRY      pending;
    PLIST_ENTRY     entry;
    PDEVICE_OBJECT  device;
    KIRQL           oldIrql;

    UNREFERENCED_PARAMETER(DriverObject);

    if (BcAutoEventInit) {
        KeSetEvent(&BcAutoStopEvent, IO_NO_INCREMENT, FALSE);
    }
    if (BcAutoThreadObj != NULL) {
        KeWaitForSingleObject((PKTHREAD)BcAutoThreadObj,
                              Executive,
                              KernelMode,
                              FALSE,
                              NULL);
        ObDereferenceObject(BcAutoThreadObj);
        BcAutoThreadObj = NULL;
    }

    RtlInitUnicodeString(&symName, BC_CTRL_SYMLINK_NAME);
    IoDeleteSymbolicLink(&symName);

    //
    // Take the whole list under the lock, then release the lock before
    // touching the device objects: detaching and deleting can take the
    // same locks the lower driver does.
    //
    InitializeListHead(&pending);

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);
    while (!IsListEmpty(&BcDeviceList)) {
        entry = RemoveHeadList(&BcDeviceList);
        InsertTailList(&pending, entry);
    }
    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    while (!IsListEmpty(&pending)) {
        entry = RemoveHeadList(&pending);
        device = CONTAINING_RECORD(entry, BC_DEV_EXT, ListEntry)->Self;
        BcDetach(device);
        IoDeleteDevice(device);
    }

    if (BcControlDevice != NULL) {
        IoDeleteDevice(BcControlDevice);
        BcControlDevice = NULL;
    }
}

/*++

Routine Description:

    Fills in the IRP status and completes it with no priority boost.

--*/
static VOID
BcCompleteIrp(
    _In_ PIRP Irp,
    _In_ NTSTATUS Status
    )
{
    Irp->IoStatus.Status = Status;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
}

/*++

Routine Description:

    Default dispatch: control device requests are completed by us, anything
    else goes straight down the stack.

--*/
NTSTATUS
BcDispatchPassthrough(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Returns the system-space buffer the read data lands in.  Direct I/O
    requests carry an MDL; buffered I/O uses the IRP system buffer.

--*/
static PVOID
BcIrpBuffer(
    _In_ PIRP Irp
    )
{
    if (Irp->MdlAddress != NULL) {
        return MmGetSystemAddressForMdlSafe(Irp->MdlAddress, NormalPagePriority);
    }

    return Irp->AssociatedIrp.SystemBuffer;
}

/*++

Routine Description:

    Decides whether a read can be served from the cache.  Only whole 4K
    blocks aligned on a 4K boundary are cacheable; everything else is passed
    through untouched.

--*/
static BOOLEAN
BcReadIsCacheable(
    _In_ PIRP Irp,
    _Out_ PULONG StartBlock
    )
{
    PIO_STACK_LOCATION sp = IoGetCurrentIrpStackLocation(Irp);
    //
    // Paging reads must never enter the cache: populating from a paging
    // completion means issuing a synchronous write to the cache file while
    // the volume manager still owns the paging path, which deadlocks the
    // whole file system instead of failing one request.
    //
    if ((Irp->Flags & (IRP_PAGING_IO | IRP_SYNCHRONOUS_PAGING_IO)) != 0) {
        return FALSE;
    }

    LARGE_INTEGER        offset;

    if (sp->Parameters.Read.Length != BC_BLOCK_SIZE) {
        return FALSE;
    }

    offset = sp->Parameters.Read.ByteOffset;

    if ((offset.QuadPart & BC_BLOCK_MASK) != 0) {
        return FALSE;
    }

    *StartBlock = (ULONG)(offset.QuadPart >> BC_BLOCK_SHIFT);

    return TRUE;
}

/*++

Routine Description:

    Read path.  A 4K aligned read of exactly one block is looked up in the
    direct-mapped index.  On a hit the block is read out of the cache file
    and the IRP is completed here.  On a miss the request goes down and
    BcReadComplete fills the cache afterwards.

--*/
NTSTATUS
BcDispatchRead(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;
    ULONG       startBlock = 0;
    ULONG       slot;
    PVOID       buffer;
    BOOLEAN     hit;
    KIRQL       oldIrql;
    NTSTATUS    status;
    ULONG       generation = 0;
    BOOLEAN     l2Gone = FALSE;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    //
    // Anything that is not a plain 4K read on the cached volume goes
    // straight down.  KeGetCurrentIrql is cheap and guards the file I/O
    // below, which must run at PASSIVE_LEVEL.
    //
    if (ext->Type != BcDeviceVolume ||
        !ext->CacheEnabled ||
        ext->Excluded ||
        ext->Bypassed ||
        ext->L2File == NULL ||
        ext->L2Closing ||
        BcConfig.Populate == 0 ||
        BcConfig.CacheReads == 0 ||
        KeGetCurrentIrql() > PASSIVE_LEVEL ||
        !BcReadIsCacheable(Irp, &startBlock)) {

        //
        // Recorded so a test can tell "the filter was never in the path"
        // from "the filter saw the read and refused it".
        //
        InterlockedIncrement((PLONG)&BcDiag.ReadEntry);

        if (ext->Type != BcDeviceVolume) {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejType);
        } else if (!ext->CacheEnabled || ext->Excluded || ext->Bypassed) {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejDisabled);
        } else if (ext->L2File == NULL || ext->L2Closing) {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejL2);
        } else if (BcConfig.Populate == 0 || BcConfig.CacheReads == 0) {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejPolicy);
        } else if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejIrql);
        } else {
            InterlockedIncrement((PLONG)&BcDiag.ReadRejNotBlock);
        }

        IoSkipCurrentIrpStackLocation(Irp);
        return IoCallDriver(ext->NextLower, Irp);
    }

    InterlockedIncrement((PLONG)&BcDiag.ReadAccepted);


    buffer = BcIrpBuffer(Irp);

    if (buffer == NULL) {
        IoSkipCurrentIrpStackLocation(Irp);
        return IoCallDriver(ext->NextLower, Irp);
    }

    //
    // The lock covers the index lookup only.  The cache file read happens
    // with the slot already chosen and the lock released.
    //
    KeAcquireSpinLock(&ext->Lock, &oldIrql);

    //
    // The early L2File check above is only an optimisation.  Re-check the
    // full L2 state under the lock: CLOSE_L2 may have started in between,
    // freed the index and arrays, and cleared L2File.  Taking a user
    // reference here makes close wait for this read before releasing them.
    //
    if (ext->L2File == NULL || ext->L2Index == NULL ||
        ext->L2SlotGuard == NULL || ext->L2SlotGen == NULL ||
        ext->L2Closing) {
        l2Gone = TRUE;
    } else {
        ext->Stats.ReadCount++;
        ext->Stats.ReadBytes += BC_BLOCK_SIZE;

        slot = BcL2SlotFor(ext, startBlock);

        hit = (!ext->L2Invalidating &&
               ext->L2Index[slot].State == BC_L2_VALID &&
               ext->L2Index[slot].SourceBlock == startBlock &&
               (ext->L2SlotGuard[slot] & 0x80000000u) == 0);

        if (hit) {
            //
            // Pin the slot so a populate worker cannot overwrite its data
            // while BcL2ReadBlock performs file I/O without the lock.  The
            // L2Users reference makes close wait for this read as well.
            //
            ext->L2SlotGuard[slot]++;
            ext->L2Users++;
            ext->Stats.ReadHitCount++;
            ext->Stats.ReadHitBytes += BC_BLOCK_SIZE;
        } else {
            ext->Stats.ReadMissCount++;
            generation = ext->L2SlotGen[slot];
        }
    }

    KeReleaseSpinLock(&ext->Lock, oldIrql);

    if (l2Gone) {
        InterlockedIncrement((PLONG)&BcDiag.ReadRejL2);
        IoSkipCurrentIrpStackLocation(Irp);
        return IoCallDriver(ext->NextLower, Irp);
    }

    if (!hit) {
        //
        // Miss: the data is only known to be good once the lower driver has
        // completed the request, so fill the cache from the completion
        // routine.  The work item has to be allocated here, at PASSIVE_LEVEL;
        // the completion routine runs at DISPATCH_LEVEL and may not allocate.
        //
        PBC_POPULATE_WORK work;

        work = (PBC_POPULATE_WORK)ExAllocatePoolUninitialized(
                                       NonPagedPool,
                                       sizeof(BC_POPULATE_WORK),
                                       'bcPW');

        if (work == NULL) {
            IoSkipCurrentIrpStackLocation(Irp);
            return IoCallDriver(ext->NextLower, Irp);
        }

        work->WorkItem = IoAllocateWorkItem(ext->Self);

        if (work->WorkItem == NULL) {
            ExFreePool(work);
            IoSkipCurrentIrpStackLocation(Irp);
            return IoCallDriver(ext->NextLower, Irp);
        }

        work->Ext = ext;
        work->Slot = slot;
        work->SourceBlock = startBlock;
        work->Generation = generation;

        IoCopyCurrentIrpStackLocationToNext(Irp);

        IoSetCompletionRoutine(Irp, BcReadComplete, work, TRUE, TRUE, TRUE);

        return IoCallDriver(ext->NextLower, Irp);
    }

    status = BcL2ReadBlock(ext, slot, buffer);

    {
        KIRQL hitIrql;

        KeAcquireSpinLock(&ext->Lock, &hitIrql);
        if (ext->L2SlotGuard != NULL) {
            ext->L2SlotGuard[slot]--;
        }
        if (ext->L2Users > 0) {
            ext->L2Users--;
        }
        if (ext->L2Closing && ext->L2Users == 0) {
            KeSetEvent(&ext->L2DrainEvent, IO_NO_INCREMENT, FALSE);
        }
        if (NT_SUCCESS(status)) {
            ext->Stats.L2ReadCount++;
        }
        KeReleaseSpinLock(&ext->Lock, hitIrql);
    }

    if (!NT_SUCCESS(status)) {
        //
        // The cache file is unreadable.  Give up on caching this volume for
        // good and let the request reach the disk.
        //
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->Bypassed = TRUE;
        ext->Stats.L2Errors++;
        ext->Stats.BypassCount++;
        KeReleaseSpinLock(&ext->Lock, oldIrql);

        IoSkipCurrentIrpStackLocation(Irp);
        return IoCallDriver(ext->NextLower, Irp);
    }

    //
    // A hit is completed here, so the IRP has to report the byte count
    // itself; the lower driver never sees this request.
    //
    Irp->IoStatus.Information = BC_BLOCK_SIZE;
    BcCompleteIrp(Irp, STATUS_SUCCESS);

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Fills one cache slot from a worker thread.

    The write to the cache file must never happen inside a completion routine:
    the completion runs on the thread the lower driver completed on, which is
    usually a file system or memory manager thread that still owns the volume's
    own resources.  Issuing file I/O from there deadlocks the whole file system
    instead of failing a single request.  A worker thread runs at PASSIVE_LEVEL
    with no file system state of its own, which is the only safe context for a
    synchronous write to another volume.

--*/
static VOID
BcPopulateFreeWorker(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PVOID Context
    )
{
    PBC_POPULATE_WORK work = (PBC_POPULATE_WORK)Context;

    UNREFERENCED_PARAMETER(DeviceObject);

    IoFreeWorkItem(work->WorkItem);
    ExFreePool(work);
}

static VOID
BcPopulateWorker(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PVOID Context
    )
{
    PBC_POPULATE_WORK work = (PBC_POPULATE_WORK)Context;
    PBC_DEV_EXT       ext = work->Ext;
    KIRQL             oldIrql;
    NTSTATUS          status = STATUS_SUCCESS;
    BOOLEAN           skip = FALSE;
    BOOLEAN           published = FALSE;
    ULONG             gen;

    UNREFERENCED_PARAMETER(DeviceObject);

    KeAcquireSpinLock(&ext->Lock, &oldIrql);

    //
    // Never overwrite a slot that a reader has pinned, that another worker
    // is filling, or that belongs to an index being torn down.  Dropping
    // this populate only costs a future cache miss; overwriting the data
    // would hand another source block's contents to a reader.
    //
    if (ext->L2Closing ||
        ext->L2Invalidating ||
        ext->L2Index == NULL ||
        ext->L2SlotGuard == NULL ||
        ext->L2SlotGen == NULL ||
        work->Slot >= ext->L2TotalBlocks ||
        ext->L2SlotGuard[work->Slot] != 0 ||
        ext->L2SlotGen[work->Slot] != work->Generation) {
        skip = TRUE;
    } else {
        ext->L2SlotGuard[work->Slot] = 0x80000000u;
        ext->L2Users++;
        gen = work->Generation;

        //
        // Invalidate the old mapping before the data block is overwritten.
        // The pre-write EMPTY entry is persisted too: if the machine loses
        // power between the data write and the post-write index save, the
        // old VALID entry must not reload and point at the new bytes.
        //
        ext->L2Index[work->Slot].State = BC_L2_EMPTY;
        ext->L2IndexDirty = TRUE;
    }

    KeReleaseSpinLock(&ext->Lock, oldIrql);

    if (skip) {
        IoFreeWorkItem(work->WorkItem);
        ExFreePool(work);
        return;
    }

    status = BcL2SaveIndex(ext, work->Slot);

    if (NT_SUCCESS(status)) {
        status = BcL2WriteBlock(ext, work->Slot, work->Data);
    }

    KeAcquireSpinLock(&ext->Lock, &oldIrql);

    if (NT_SUCCESS(status) &&
        !ext->L2Invalidating &&
        ext->L2Index != NULL &&
        ext->L2SlotGen != NULL &&
        ext->L2SlotGen[work->Slot] == gen) {
        ext->L2Index[work->Slot].SourceBlock = work->SourceBlock;
        ext->L2Index[work->Slot].State = BC_L2_VALID;
        ext->Stats.L2WriteCount++;
        ext->Stats.L2PopulateCount++;
        ext->L2IndexDirty = TRUE;

        BcDiag.L2OpenCount = BcL2OpenCount;
        BcDiag.L2CloseCount = BcL2CloseCount;
        published = TRUE;
    } else if (!NT_SUCCESS(status)) {
        ext->Bypassed = TRUE;
        ext->Stats.L2Errors++;
        ext->Stats.BypassCount++;
        BcDiag.L2WriteStatus = (ULONG)status;
        BcDiag.L2WriteIosb = BcL2LastIosbStatus;
    }

    KeReleaseSpinLock(&ext->Lock, oldIrql);

    //
    // Persist the new index entry so the block survives a restart.  This runs
    // at PASSIVE_LEVEL outside the spinlock; the data block was written first.
    // Keep the busy mark and the L2Users reference until this final write is
    // done, otherwise CLOSE_L2 could free L2Index/L2File underneath it.
    //
    if (published) {
        BcL2SaveIndex(ext, work->Slot);
    }

    KeAcquireSpinLock(&ext->Lock, &oldIrql);
    if (ext->L2SlotGuard != NULL) {
        ext->L2SlotGuard[work->Slot] = 0;
    }
    if (ext->L2Users > 0) {
        ext->L2Users--;
    }
    if (ext->L2Closing && ext->L2Users == 0) {
        KeSetEvent(&ext->L2DrainEvent, IO_NO_INCREMENT, FALSE);
    }
    KeReleaseSpinLock(&ext->Lock, oldIrql);

    IoFreeWorkItem(work->WorkItem);
    ExFreePool(work);
}

/*++

Routine Description:

    Completion routine for reads that missed the cache.  The data in the IRP
    is now valid, so it is copied out and queued for the worker.  The slot is
    only marked valid after the write succeeded, otherwise a concurrent reader
    could pick up an unwritten block.

--*/
static NTSTATUS
BcReadComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    )
{
    PBC_POPULATE_WORK work = (PBC_POPULATE_WORK)Context;
    PBC_DEV_EXT       ext = work->Ext;
    ULONG             startBlock;
    PVOID             buffer;

    UNREFERENCED_PARAMETER(DeviceObject);
    InterlockedIncrement((PLONG)&BcDbgComplete);

    //
    // This routine runs at DISPATCH_LEVEL, where IoAllocateWorkItem and
    // ExFreePool are not allowed.  The work item was therefore allocated in
    // the dispatch path; here it can only be queued.  When the block cannot
    // be cached the item is queued to a worker that just frees it, so the
    // free still happens at PASSIVE_LEVEL.
    //
    if (ext->Type != BcDeviceVolume ||
        ext->Bypassed ||
        ext->L2File == NULL ||
        BcConfig.Populate == 0 ||
        !NT_SUCCESS(Irp->IoStatus.Status) ||
        Irp->IoStatus.Information < BC_BLOCK_SIZE ||
        !BcReadIsCacheable(Irp, &startBlock)) {

        //
        // A filter driver must not complete the IRP here: the I/O manager
        // completes it as soon as this routine returns STATUS_SUCCESS.  The
        // old code called IoCompleteRequest in both exits, which completed
        // the IRP twice and wedged the first thread that wrote through us.
        //
        IoQueueWorkItem(work->WorkItem, BcPopulateFreeWorker, DelayedWorkQueue, work);

        return STATUS_SUCCESS;
    }

    buffer = BcIrpBuffer(Irp);

    if (buffer == NULL) {
        IoQueueWorkItem(work->WorkItem, BcPopulateFreeWorker, DelayedWorkQueue, work);
        return STATUS_SUCCESS;
    }

    //
    // Copy the block before completing: the caller may free the buffer as
    // soon as the IRP completes.
    //
    work->Slot = BcL2SlotFor(ext, startBlock);
    work->SourceBlock = startBlock;
    RtlCopyMemory(work->Data, buffer, BC_BLOCK_SIZE);

    IoQueueWorkItem(work->WorkItem, BcPopulateWorker, DelayedWorkQueue, work);

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Completion routine for writes.  Invalidates the written range a second
    time so a read that slipped in while the write was in flight cannot leave
    a stale block in the cache.

--*/
static NTSTATUS
BcWriteComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    )
{
    PBC_DEV_EXT ext = (PBC_DEV_EXT)Context;

    UNREFERENCED_PARAMETER(DeviceObject);

    if (ext->Type == BcDeviceVolume &&
        ext->L2File != NULL &&
        !ext->Bypassed &&
        NT_SUCCESS(Irp->IoStatus.Status)) {

        PIO_STACK_LOCATION sp = IoGetCurrentIrpStackLocation(Irp);
        LARGE_INTEGER      offset;
        ULONGLONG          length;

        offset = sp->Parameters.Write.ByteOffset;
        length = sp->Parameters.Write.Length;

        if (length != 0) {
            BcL2InvalidateRange(
                ext,
                (ULONGLONG)offset.QuadPart >> BC_BLOCK_SHIFT,
                ((ULONGLONG)offset.QuadPart + length - 1) >> BC_BLOCK_SHIFT
                );
        }
    }

    //
    // No IoCompleteRequest: the I/O manager completes the IRP after this
    // routine returns.  Completing it here too is a double completion.
    //
    return STATUS_SUCCESS;
}

/*++

Routine Description:

    Flush path.  The cache is dropped in full and the flush goes down
    untouched, so the disk is the only thing that can answer a later read.

--*/
NTSTATUS
BcDispatchFlush(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;
    KIRQL       oldIrql;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    if (ext->Type == BcDeviceVolume) {
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->Stats.FlushCount++;
        KeReleaseSpinLock(&ext->Lock, oldIrql);

        //
        // A flush does not make cached blocks stale: writes are passed
        // through and invalidate only the range they cover, so every valid
        // slot still mirrors what is on the volume.  Dropping the whole
        // cache here would wipe the hit rate on every write-through flush,
        // so the request is simply forwarded.
        //
    }

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Write path.  Never cached in this version: the write goes down
    untouched, and the volume statistics are updated so the control tool has
    something to show.

--*/
NTSTATUS
BcDispatchWrite(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;
    KIRQL       oldIrql;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    if (ext->Type == BcDeviceVolume) {
        InterlockedIncrement((PLONG)&BcDiag.WriteEntry);

        PIO_STACK_LOCATION sp = IoGetCurrentIrpStackLocation(Irp);
        LARGE_INTEGER      offset;
        ULONGLONG          length;

        offset = sp->Parameters.Write.ByteOffset;
        length = sp->Parameters.Write.Length;

        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->Stats.WriteCount++;
        ext->Stats.WriteBytes += length;
        KeReleaseSpinLock(&ext->Lock, oldIrql);

        //
        // Invalidate before the write goes down.  A read arriving after this
        // point misses and is re-read from the disk, so it cannot be served
        // stale data.  The completion routine invalidates again to catch a
        // read that was already in flight when the write started.
        //
        if (length != 0 && ext->L2File != NULL) {
            BcL2InvalidateRange(
                ext,
                (ULONGLONG)offset.QuadPart >> BC_BLOCK_SHIFT,
                ((ULONGLONG)offset.QuadPart + length - 1) >> BC_BLOCK_SHIFT
                );

            //
            // Hook completion even when this dispatch is at raised IRQL.
            // The completion routine only takes the spinlock and signals the
            // PASSIVE flush thread, so it is safe at DISPATCH_LEVEL; skipping
            // it would let a read already in flight republish stale data
            // after the write completes.
            //
            IoCopyCurrentIrpStackLocationToNext(Irp);
            IoSetCompletionRoutine(Irp, BcWriteComplete, ext, TRUE, TRUE, TRUE);
            return IoCallDriver(ext->NextLower, Irp);
        }
    }

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Device control.  Our own IOCTLs are handled here; everything else is
    forwarded.

--*/
NTSTATUS
BcDispatchDeviceControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        return BcControlDispatch(DeviceObject, Irp);
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Power requests are forwarded down with a completion routine so the IRP
    is completed at PASSIVE_LEVEL after the lower driver is done.

--*/
NTSTATUS
BcDispatchPower(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoCopyCurrentIrpStackLocationToNext(Irp);

    IoSetCompletionRoutine(
        Irp,
        BcPowerComplete,
        NULL,
        TRUE,
        TRUE,
        TRUE
        );

    //
    // Power IRPs must travel with PoCallDriver: the power manager tracks the
    // IRP it owns and only PoCallDriver keeps that bookkeeping straight.
    //
    return PoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Completion routine for power IRPs.

--*/
static NTSTATUS
BcPowerComplete(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp,
    _In_ PVOID Context
    )
{
    UNREFERENCED_PARAMETER(DeviceObject);
    UNREFERENCED_PARAMETER(Context);

    //
    // The lower driver already completed this IRP.  Calling IoCompleteRequest
    // here as well completed it a second time and bugchecked 0x44
    // MULTIPLE_IRP_COMPLETE_REQUESTS; all this routine owes the power manager
    // is the next IRP in the queue.
    //
    PoStartNextPowerIrp(Irp);

    return STATUS_SUCCESS;
}

/*++

Routine Description:

    PnP requests.  IRP_MN_REMOVE_DEVICE is completed by us after the lower
    driver has torn the stack down; everything else is forwarded.

--*/
//
// PnP REMOVE_DEVICE is the only correct way to tear down a volume-filter
// device object.  The SCM cannot stop a PnP driver with `sc stop` (1052 is
// expected), so STOP_DEVICE is passed through untouched.  REMOVE_DEVICE is
// handled synchronously in the dispatch context (PASSIVE_LEVEL), not in an
// I/O completion routine: BcL2Close waits for in-flight users and does file
// I/O, neither of which is safe from an arbitrary completion IRQL.
//

NTSTATUS
BcDispatchPnp(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT         ext;
    PIO_STACK_LOCATION  sp;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    sp = IoGetCurrentIrpStackLocation(Irp);

    //
    // Shutdown hangs are the open defect: the guest asks to power off, the
    // volume never goes away, and the machine sits there.  These marks say
    // which PnP minor function actually reached us, which is the one fact
    // neither the guest logs nor the offline hive could show so far.
    //
    if (sp->MajorFunction == IRP_MJ_PNP) {
        switch (sp->MinorFunction) {
        case IRP_MN_QUERY_REMOVE_DEVICE:    BcMarkValue(L"PnPQueryRm", 1);  break;
        case IRP_MN_REMOVE_DEVICE:          BcMarkValue(L"PnPRemoveIn", 1); break;
        case IRP_MN_CANCEL_REMOVE_DEVICE:   BcMarkValue(L"PnPCancelRm", 1); break;
        case IRP_MN_SURPRISE_REMOVAL:       BcMarkValue(L"PnPSurprise", 1); break;
        case IRP_MN_QUERY_STOP_DEVICE:      BcMarkValue(L"PnPQueryStop", 1);break;
        case IRP_MN_STOP_DEVICE:            BcMarkValue(L"PnPStop", 1);     break;
        default: break;
        }
    }

    if ((ext->Type == BcDeviceVolume || ext->Type == BcDeviceDumpGuard) &&
        sp->MinorFunction == IRP_MN_REMOVE_DEVICE &&
        KeGetCurrentIrql() == PASSIVE_LEVEL) {

        NTSTATUS removeStatus;
        KIRQL    oldIrql;

        //
        // Unlink first so control lookups and DriverUnload can no longer find
        // this extension.  Close L2 here, while we are still at PASSIVE and
        // before the lower stack has removed the device.
        //
        KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);
        RemoveEntryList(&ext->ListEntry);
        KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

        if (ext->Type == BcDeviceVolume) {
            if (ext->ShutdownRegistered) {
                IoUnregisterShutdownNotification(DeviceObject);
                ext->ShutdownRegistered = FALSE;
            }
            BcMarkValue(L"PnPL2Start", 1);
            BcL2Close(ext);
            BcMarkValue(L"PnPL2Done", 1);
        }

        BcMarkValue(L"PnPRemoveDone", 1);

        IoSkipCurrentIrpStackLocation(Irp);
        removeStatus = IoCallDriver(ext->NextLower, Irp);
        IoDetachDevice(ext->NextLower);
        IoDeleteDevice(DeviceObject);
        return removeStatus;
    }

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*+++ 

    BcPnpComplete / BcStopComplete are intentionally gone.  Teardown now runs
    in BcDispatchPnp at PASSIVE_LEVEL (see IRP_MN_REMOVE_DEVICE above).

--*/

/*++

Routine Description:

    System control (WMI / dump).  Passthrough.

--*/
NTSTATUS
BcDispatchSystemControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    IRP_MJ_SHUTDOWN.  Passthrough.

--*/
NTSTATUS
BcDispatchShutdown(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    //
    // The L2 file is opened on a volume this driver is attached to.  A handle
    // held open on a volume keeps that volume from dismounting, and the guest
    // then waits forever for the volume to go away at power-off (the observed
    // "volume never disappears, machine sits there" hang).  A read cache has
    // nothing to preserve across a shutdown, so drop the handle here, before
    // the IRP goes down and the file system starts tearing the volume down.
    //
    //
    // Only a real volume extension has L2 state and the lifecycle mutex.
    // BC_DUMP_EXT is smaller than BC_DEV_EXT; treating a dump guard as a
    // volume here read and wrote past the end of its extension.
    //
    if (ext->Type == BcDeviceVolume &&
        KeGetCurrentIrql() <= PASSIVE_LEVEL) {
        BcMarkValue(L"ShBeginTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
        BcMarkValue(L"ShStep", 0);
        BcMarkValue(L"ShTimeout", 0);
        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
        if (BcAutoEventInit) {
            KeSetEvent(&BcAutoStopEvent, IO_NO_INCREMENT, FALSE);
        }
        BcMarkValue(L"ShutdownL2Start", 1);
        BcShuttingDown = TRUE;
        BcShutdownCloseTimedOut = FALSE;
        BcL2Close(ext);
        if (!BcShutdownCloseTimedOut) {
            BcMarkValue(L"ShStep", 11);
        }
        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
        BcMarkValue(L"ShutdownL2Done", 1);
    }

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    IRP_MJ_CREATE.  Passthrough.

--*/
NTSTATUS
BcDispatchCreate(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        //
        // A successful create must report FILE_OPENED in IoStatus.Information.
        // Completing with STATUS_SUCCESS and Information == 0 makes the I/O
        // manager treat the open as "superseded with an empty name", and it
        // dereferences the resulting state later - the 0x3B we kept hitting.
        //
        Irp->IoStatus.Information = BC_FILE_OPENED;
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    IRP_MJ_CLOSE.  Passthrough.

--*/
NTSTATUS
BcDispatchClose(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    IRP_MJ_CLEANUP.  Passthrough.

--*/
NTSTATUS
BcDispatchCleanup(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    PBC_DEV_EXT ext;

    if (BC_IS_CONTROL(DeviceObject)) {
        BcCompleteIrp(Irp, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    ext = (PBC_DEV_EXT)DeviceObject->DeviceExtension;

    IoSkipCurrentIrpStackLocation(Irp);

    return IoCallDriver(ext->NextLower, Irp);
}

/*++

Routine Description:

    Finds a volume device extension by volume id.

--*/
static PBC_DEV_EXT
BcFindVolume(
    _In_ ULONG VolumeId
    )
{
    PLIST_ENTRY     entry;
    PBC_DEV_EXT     ext;
    PBC_DEV_EXT     found = NULL;
    KIRQL           oldIrql;

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);

    for (entry = BcDeviceList.Flink;
         entry != &BcDeviceList;
         entry = entry->Flink) {

        ext = CONTAINING_RECORD(entry, BC_DEV_EXT, ListEntry);

        if (ext->Type == BcDeviceVolume && ext->VolumeId == VolumeId) {
            found = ext;
            break;
        }
    }

    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    return found;
}

/*++

Routine Description:

    Finds the volume device extension that filters a given volume device
    object.  Used by BC_IOCTL_ATTACH_VOLUME: user mode resolves a drive path
    with IoGetDeviceObjectPointer and the driver maps the resulting device
    object back to its own filter device.

--*/
static PBC_DEV_EXT
BcFindVolumeByPhysical(
    _In_ PDEVICE_OBJECT Physical
    )
{
    PLIST_ENTRY     entry;
    PBC_DEV_EXT     ext;
    PBC_DEV_EXT     found = NULL;
    KIRQL           oldIrql;
    PDEVICE_OBJECT  stack[8];
    ULONG           stackCount = 0;
    ULONG           i;
    PDEVICE_OBJECT  probe = Physical;
    PVPB            vpb  = NULL;
    PDEVICE_OBJECT  real = NULL;

    //
    // \DosDevices\X: resolves to the volume *function* device, and the class
    // upper filters (volsnap, then this driver) are attached above it, so the
    // object the caller passes is usually neither our device nor our lower
    // device.  Collect the whole attached-device chain first; the lock is only
    // needed for the list walk itself.
    //
    //
    // A volume is the same volume even when the pointer differs (the name
    // resolves to the named device, the filter sits somewhere else in the
    // stack), and every volume carries exactly one VPB.
    //
    vpb  = (Physical != NULL) ? Physical->Vpb : NULL;
    real = (vpb != NULL) ? vpb->RealDevice : NULL;

    while (probe != NULL && stackCount < RTL_NUMBER_OF(stack)) {
        stack[stackCount++] = probe;
        probe = probe->AttachedDevice;
    }

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);

    for (entry = BcDeviceList.Flink;
         entry != &BcDeviceList;
         entry = entry->Flink) {

        ext = CONTAINING_RECORD(entry, BC_DEV_EXT, ListEntry);

        //
        // NextLower is checked as well so the call also works when the
        // pointer is the device directly above us.
        //
        if (ext->Type != BcDeviceVolume) {
            continue;
        }

        for (i = 0; i < stackCount; i++) {
            if (ext->Self == stack[i] ||
                ext->Lower == stack[i] ||
                ext->NextLower == stack[i]) {

                found = ext;
                break;
            }
        }

        //
        // vpb->RealDevice is the volume PDO, which is exactly the object a
        // class upper filter is attached to; the VPB itself lives on the
        // volume function device, so it cannot be compared with Lower->Vpb.
        //
        if (found == NULL && real != NULL && ext->Lower != NULL &&
            (ext->Lower == real || ext->NextLower == real)) {

            BcDbgVpbMatch++;
            found = ext;
        }

        if (found != NULL) {
            break;
        }
    }

    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    return found;
}

/*++

Routine Description:

    Finds the volume extension whose volume has the given DOS name ("D:").
    Pointer comparison is not reliable across a class filter stack: the name
    resolves to the volume function device while the filter is attached to the
    volume PDO, and neither Vpb nor the attached-device chain links the two on
    every build.  The DOS name is the only identifier both sides agree on.

--*/
static PBC_DEV_EXT
BcFindVolumeByDosName(
    _In_ PCUNICODE_STRING Dos
    )
{
    PBC_DEV_EXT     snap[16];
    ULONG           count = 0;
    ULONG           i;
    PLIST_ENTRY     entry;
    PBC_DEV_EXT     ext;
    PBC_DEV_EXT     found = NULL;
    KIRQL           oldIrql;

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);

    for (entry = BcDeviceList.Flink;
         entry != &BcDeviceList && count < RTL_NUMBER_OF(snap);
         entry = entry->Flink) {

        ext = CONTAINING_RECORD(entry, BC_DEV_EXT, ListEntry);
        if (ext->Type == BcDeviceVolume && ext->Lower != NULL) {
            snap[count++] = ext;
        }
    }

    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    for (i = 0; i < count; i++) {
        UNICODE_STRING name;

        RtlInitUnicodeString(&name, NULL);

        if (!NT_SUCCESS(IoVolumeDeviceToDosName(snap[i]->Lower, &name))) {
            continue;
        }

        if (name.Length == Dos->Length &&
            RtlEqualUnicodeString(&name, Dos, TRUE)) {
            found = snap[i];
        }

        ExFreePool(name.Buffer);

        if (found != NULL) {
            break;
        }
    }

    return found;
}

/*++

Routine Description:

    Finds the volume device extension that sits on the target volume, i.e.
    the one and only volume this driver caches.

--*/
static PBC_DEV_EXT
BcFindTargetVolume(VOID)
{
    PLIST_ENTRY     entry;
    PBC_DEV_EXT     ext;
    PBC_DEV_EXT     found = NULL;
    KIRQL           oldIrql;

    KeAcquireSpinLock(&BcDeviceListLock, &oldIrql);

    for (entry = BcDeviceList.Flink;
         entry != &BcDeviceList;
         entry = entry->Flink) {

        ext = CONTAINING_RECORD(entry, BC_DEV_EXT, ListEntry);

        //
        // The cached volume is unique: exactly one extension has caching on.
        // Matching BcTargetDevice by pointer is only a shortcut and fails
        // whenever the named volume device differs from the PDO the filter is
        // attached to, which is the normal case for a class upper filter.
        //
        if (ext->Type == BcDeviceVolume && ext->CacheEnabled) {
            found = ext;
            break;
        }
    }

    KeReleaseSpinLock(&BcDeviceListLock, oldIrql);

    return found;
}

/*++

Routine Description:

    Returns TRUE when Ext is the volume that hosts the running Windows
    installation.  The check opens the kernel image through \SystemRoot and
    compares the volume's real device (VPB->RealDevice) with the PDO this
    filter is attached to.  This works for whichever drive letter or volume
    GUID the caller used to name the target, and does not depend on C: being
    the system volume.

--*/
static BOOLEAN
BcIsSystemVolume(
    _In_ PBC_DEV_EXT Ext
    )
{
    OBJECT_ATTRIBUTES oa;
    UNICODE_STRING    path;
    IO_STATUS_BLOCK   iosb;
    HANDLE            handle = NULL;
    PFILE_OBJECT      fileObj = NULL;
    NTSTATUS          status;
    BOOLEAN           same = FALSE;

    if (Ext == NULL || Ext->Lower == NULL) {
        return FALSE;
    }

    if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
        return FALSE;
    }

    RtlInitUnicodeString(&path, L"\\SystemRoot\\System32\\ntoskrnl.exe");
    InitializeObjectAttributes(&oa,
                               &path,
                               OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE,
                               NULL,
                               NULL);

    status = ZwCreateFile(&handle,
                          FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                          &oa,
                          &iosb,
                          NULL,
                          FILE_ATTRIBUTE_NORMAL,
                          FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                          FILE_OPEN,
                          FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE,
                          NULL,
                          0);

    if (!NT_SUCCESS(status)) {
        return FALSE;
    }

    status = ObReferenceObjectByHandle(handle,
                                       0,
                                       *IoFileObjectType,
                                       KernelMode,
                                       (PVOID *)&fileObj,
                                       NULL);

    if (NT_SUCCESS(status)) {
        if (fileObj->Vpb != NULL) {
            PDEVICE_OBJECT real = fileObj->Vpb->RealDevice;

            if (real == Ext->Lower ||
                real == Ext->NextLower ||
                real == Ext->Self) {
                same = TRUE;
            }
        }
        ObDereferenceObject(fileObj);
    }

    ZwClose(handle);
    return same;
}

/*++

Routine Description:

    Deferred boot worker for P2.  Waits for the target DOS device and the
    cache file to become reachable, then performs the same ATTACH + OPEN_L2
    sequence user mode would have done.  Only one worker runs, it is started
    from DriverEntry when AutoAttach=1 and AutoL2Path is configured, and it
    exits after success, after BC_AUTO_MAX_ATTEMPTS, or when the driver is
    shutting down/unloading.

--*/
static VOID
BcAutoAttachThread(
    _In_ PVOID Context
    )
{
    UNICODE_STRING  targetPath;
    UNICODE_STRING  l2Path;
    LARGE_INTEGER   delay;
    ULONG           attempt;
    ULONG           lastStatus = STATUS_UNSUCCESSFUL;
    BOOLEAN         success = FALSE;

    UNREFERENCED_PARAMETER(Context);

    RtlInitUnicodeString(&targetPath, BcConfig.TargetVolume);
    RtlInitUnicodeString(&l2Path, BcConfig.AutoL2Path);
    delay.QuadPart = -((LONGLONG)BC_AUTO_POLL_MS * 10000);

    BcMarkValue(L"AutoAttachStart", 1);

    for (attempt = 0; attempt < BC_AUTO_MAX_ATTEMPTS; attempt++) {
        LARGE_INTEGER   zero;
        PFILE_OBJECT    targetFile = NULL;
        PDEVICE_OBJECT  targetDevice = NULL;
        PBC_DEV_EXT     ext = NULL;
        NTSTATUS        status;

        zero.QuadPart = 0;
        if (KeWaitForSingleObject(&BcAutoStopEvent, Executive, KernelMode,
                                  FALSE, &zero) == STATUS_WAIT_0) {
            lastStatus = STATUS_CANCELLED;
            break;
        }

        status = IoGetDeviceObjectPointer(&targetPath,
                                          0,
                                          &targetFile,
                                          &targetDevice);
        if (NT_SUCCESS(status)) {
            ext = BcFindVolumeByPhysical(targetDevice);
            if (ext == NULL) {
                ext = BcFindVolumeByDosName(&targetPath);
            }
        } else {
            lastStatus = status;
        }

        if (ext != NULL && ext->Type == BcDeviceVolume) {
            BOOLEAN         sameVolume = FALSE;
            PDEVICE_OBJECT  l2Volume = NULL;
            BOOLEAN         openedButStopping = FALSE;

            if (BcIsSystemVolume(ext)) {
                lastStatus = STATUS_ACCESS_DENIED;
                BcMarkValue(L"AutoTargetSystem", 1);
                if (targetFile != NULL) {
                    ObDereferenceObject(targetFile);
                }
                break;
            }

            if (!NT_SUCCESS(KeWaitForSingleObject(&ext->L2ControlLock,
                                                  Executive,
                                                  KernelMode,
                                                  FALSE,
                                                  NULL))) {
                lastStatus = STATUS_UNSUCCESSFUL;
            } else {
                if (ext->L2File == NULL && !ext->L2Closing) {
                    status = BcL2Open(ext,
                                      &l2Path,
                                      &sameVolume,
                                      &l2Volume);
                    if (NT_SUCCESS(status) && !sameVolume) {
                        if (KeReadStateEvent(&BcAutoStopEvent)) {
                            lastStatus = STATUS_CANCELLED;
                            openedButStopping = TRUE;
                        } else {
                            KIRQL oldIrql;

                            BcL2VolumeDevice = l2Volume;
                            KeAcquireSpinLock(&ext->Lock, &oldIrql);
                            ext->CacheEnabled = TRUE;
                            ext->Excluded = FALSE;
                            KeReleaseSpinLock(&ext->Lock, oldIrql);
                            BcTargetDevice = ext->Lower;
                            BcEnsureShutdownRegistration(ext);
                            BcMarkValue(L"AutoL2Opened", 1);
                            BcMarkValue(L"AutoAttachVolume", ext->VolumeId);
                            lastStatus = STATUS_SUCCESS;
                            success = TRUE;
                        }
                    } else {
                        lastStatus = status;
                        if (sameVolume) {
                            ext->Excluded = TRUE;
                            BcMarkValue(L"AutoL2SameVolume", 1);
                        }
                    }
                } else {
                    lastStatus = STATUS_DEVICE_BUSY;
                }
                KeReleaseMutex(&ext->L2ControlLock, FALSE);
            }

            if (openedButStopping) {
                BcL2Close(ext);
            }
        } else if (ext == NULL) {
            lastStatus = STATUS_OBJECT_NAME_NOT_FOUND;
        }

        if (targetFile != NULL) {
            ObDereferenceObject(targetFile);
        }

        if (success) {
            break;
        }

        if (KeWaitForSingleObject(&BcAutoStopEvent, Executive, KernelMode,
                                  FALSE, &delay) == STATUS_WAIT_0) {
            lastStatus = STATUS_CANCELLED;
            break;
        }
    }

    if (success) {
        BcMarkValue(L"AutoAttachOk", 1);
        BcMarkValue(L"AutoAttachAttempts", attempt + 1);
    } else {
        BcMarkValue(L"AutoAttachFail", 1);
        BcMarkValue(L"AutoAttachAttempts", attempt);
        BcMarkValue(L"AutoAttachStatus", lastStatus);
    }

    PsTerminateSystemThread(STATUS_SUCCESS);
}

/*++

Routine Description:

    Clears the per-volume statistics.

--*/
VOID
BcStatsReset(
    _In_ PBC_DEV_EXT Ext
    )
{
    KIRQL oldIrql;

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    RtlZeroMemory(&Ext->Stats, sizeof(BC_STATS));
    KeReleaseSpinLock(&Ext->Lock, oldIrql);
}

/*++

Routine Description:

    Control device dispatch.  Handles the private BC_IOCTL_* set.

--*/
static NTSTATUS
BcControlDispatch(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP Irp
    )
{
    NTSTATUS            status = STATUS_SUCCESS;
    PIO_STACK_LOCATION  sp;
    ULONG               info = 0;
    ULONG               volumeId = 0;
    PBC_DEV_EXT         ext = NULL;
    KIRQL               oldIrql;

    UNREFERENCED_PARAMETER(DeviceObject);

    sp = IoGetCurrentIrpStackLocation(Irp);

    if (BcConfig.Disabled != 0 &&
        sp->Parameters.DeviceIoControl.IoControlCode != BC_IOCTL_GET_VERSION &&
        sp->Parameters.DeviceIoControl.IoControlCode != BC_IOCTL_GET_DIAG) {
        status = STATUS_ACCESS_DENIED;
        goto Done;
    }

    if (sp->Parameters.DeviceIoControl.IoControlCode != BC_IOCTL_GET_VERSION &&
        sp->Parameters.DeviceIoControl.IoControlCode != BC_IOCTL_OPEN_L2 &&
        sp->Parameters.DeviceIoControl.IoControlCode != BC_IOCTL_GET_DIAG) {
        //
        // Every other IOCTL needs a volume id in the input buffer.
        // BC_IOCTL_OPEN_L2 carries a path instead and always applies to the
        // single target volume.
        //
        if (sp->Parameters.DeviceIoControl.InputBufferLength < sizeof(ULONG) ||
            Irp->AssociatedIrp.SystemBuffer == NULL) {
            status = STATUS_INVALID_PARAMETER;
            goto Done;
        }

        volumeId = *(PULONG)Irp->AssociatedIrp.SystemBuffer;
    }

    switch (sp->Parameters.DeviceIoControl.IoControlCode) {

    case BC_IOCTL_GET_VERSION:
        if (sp->Parameters.DeviceIoControl.OutputBufferLength < sizeof(ULONG)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        *(PULONG)Irp->AssociatedIrp.SystemBuffer = BC_VERSION;
        info = sizeof(ULONG);
        break;

    case BC_IOCTL_ENABLE:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
            status = STATUS_INVALID_DEVICE_STATE;
            break;
        }
        if (BcIsSystemVolume(ext)) {
            KeAcquireSpinLock(&ext->Lock, &oldIrql);
            ext->Excluded = TRUE;
            ext->CacheEnabled = FALSE;
            KeReleaseSpinLock(&ext->Lock, oldIrql);
            status = STATUS_ACCESS_DENIED;
            break;
        }
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->CacheEnabled = TRUE;
        KeReleaseSpinLock(&ext->Lock, oldIrql);
        BcEnsureShutdownRegistration(ext);
        break;

    case BC_IOCTL_DISABLE:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->CacheEnabled = FALSE;
        KeReleaseSpinLock(&ext->Lock, oldIrql);
        break;

    case BC_IOCTL_EXCLUDE:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        ext->Excluded = TRUE;
        KeReleaseSpinLock(&ext->Lock, oldIrql);
        break;

    case BC_IOCTL_RESET_STATS:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        BcStatsReset(ext);
        break;

    case BC_IOCTL_GET_DIAG:
        if (sp->Parameters.DeviceIoControl.OutputBufferLength < sizeof(BC_DIAG)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        RtlCopyMemory(Irp->AssociatedIrp.SystemBuffer, &BcDiag, sizeof(BC_DIAG));
        info = sizeof(BC_DIAG);
        break;

    case BC_IOCTL_GET_STATS:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        if (sp->Parameters.DeviceIoControl.OutputBufferLength < sizeof(BC_STATS)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        KeAcquireSpinLock(&ext->Lock, &oldIrql);
        RtlCopyMemory(Irp->AssociatedIrp.SystemBuffer,
                      &ext->Stats,
                      sizeof(BC_STATS));
        KeReleaseSpinLock(&ext->Lock, oldIrql);
        info = sizeof(BC_STATS);
        break;

    case BC_IOCTL_ATTACH_VOLUME:
    {
        PBC_L2_OPEN     attach = (PBC_L2_OPEN)Irp->AssociatedIrp.SystemBuffer;
        UNICODE_STRING  path;
        PFILE_OBJECT    file = NULL;
        PDEVICE_OBJECT  device = NULL;
        PBC_DEV_EXT     found;

        if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
            status = STATUS_INVALID_DEVICE_STATE;
            break;
        }

        if (attach == NULL ||
            attach->Length == 0 ||
            attach->Length > BC_L2_PATH_MAX * sizeof(WCHAR) ||
            attach->Length > sp->Parameters.DeviceIoControl.InputBufferLength - sizeof(ULONG)) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }

        path.Buffer = attach->Path;
        path.Length = (USHORT)attach->Length;
        path.MaximumLength = (USHORT)attach->Length;

        status = IoGetDeviceObjectPointer(&path, 0, &file, &device);

        if (!NT_SUCCESS(status)) {
            BcMarkValue(L"AttachPathStatus", (ULONG)status);
            break;
        }

        ObDereferenceObject(file);

        BcMarkValue(L"AttachDeviceLow", (ULONG)(ULONG_PTR)device);
        found = BcFindVolumeByPhysical(device);

        if (found == NULL && path.Length >= 8 &&
            path.Buffer[0] == L'\\' && path.Buffer[1] == L'?' &&
            path.Buffer[2] == L'?' && path.Buffer[3] == L'\\') {

            UNICODE_STRING dos;

            dos.Buffer        = path.Buffer + 4;
            dos.Length        = (USHORT)(path.Length - 4 * sizeof(WCHAR));
            dos.MaximumLength = dos.Length;

            found = BcFindVolumeByDosName(&dos);
            BcMarkValue(L"AttachDosMatch", (found != NULL) ? 1 : 0);
        }

        if (found == NULL) {
            BcMarkValue(L"AttachFoundVolume", 0);
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }

        //
        // Default exclusion: the system volume (pagefile/hiberfil host) is
        // never cached.  Mark it excluded so a later ENABLE cannot turn it
        // back on by volume id, and refuse the attach.
        //
        {
            BOOLEAN isSystem = BcIsSystemVolume(found);
            BOOLEAN isL2Volume = (BcL2VolumeDevice != NULL &&
                                  found->Lower == BcL2VolumeDevice);

            if (isSystem || isL2Volume) {
            KeAcquireSpinLock(&found->Lock, &oldIrql);
            found->Excluded = TRUE;
            found->CacheEnabled = FALSE;
            KeReleaseSpinLock(&found->Lock, oldIrql);
            if (isSystem) {
                BcMarkValue(L"AttachDeniedSystem", 1);
            } else {
                BcMarkValue(L"AttachDeniedL2", 1);
            }
            status = STATUS_ACCESS_DENIED;
            break;
            }
        }

        BcMarkValue(L"AttachVpbMatch", BcDbgVpbMatch);
        BcMarkValue(L"AttachFoundVolume", 1);

        KeAcquireSpinLock(&found->Lock, &oldIrql);
        found->CacheEnabled = TRUE;
        KeReleaseSpinLock(&found->Lock, oldIrql);
        BcEnsureShutdownRegistration(found);

        BcTargetDevice = device;
        BcMarkValue(L"EnableVolume", ++BcDbgAttachVolume);

        *(PULONG)Irp->AssociatedIrp.SystemBuffer = found->VolumeId;
        info = sizeof(ULONG);
        break;
    }

    case BC_IOCTL_OPEN_L2:
    {
        PBC_L2_OPEN     open = (PBC_L2_OPEN)Irp->AssociatedIrp.SystemBuffer;
        UNICODE_STRING  path;
        BOOLEAN         sameVolume = FALSE;
        PDEVICE_OBJECT  l2Volume = NULL;

        if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
            //
            // Opening the cache file does file I/O and must not run at
            // elevated IRQL.
            //
            status = STATUS_INVALID_DEVICE_STATE;
            break;
        }

        //
        // Validate the fixed header before dereferencing the variable-length
        // path.  Doing the subtraction in the other order underflows when
        // InputBufferLength is smaller than sizeof(ULONG), turning a short
        // input into a kernel-pool over-read.
        //
        if (sp->Parameters.DeviceIoControl.InputBufferLength < sizeof(ULONG) ||
            open == NULL) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }

        ext = BcFindTargetVolume();

        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }

        if (open->Length == 0 ||
            (open->Length & (sizeof(WCHAR) - 1)) != 0 ||
            open->Length > BC_L2_PATH_MAX * sizeof(WCHAR) ||
            open->Length > sp->Parameters.DeviceIoControl.InputBufferLength - sizeof(ULONG)) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }

        //
        // Serialize with CLOSE_L2 / shutdown / detach.  Without this an open
        // racing a close can publish a new L2File while close is freeing the
        // old index or clear the handle that open just installed.
        //
        KeWaitForSingleObject(
            &ext->L2ControlLock,
            Executive,
            KernelMode,
            FALSE,
            NULL
            );

        if (ext->L2File != NULL || ext->L2Closing) {
            KeReleaseMutex(&ext->L2ControlLock, FALSE);
            status = STATUS_DEVICE_BUSY;
            break;
        }

        path.Buffer = open->Path;
        path.Length = (USHORT)open->Length;
        path.MaximumLength = (USHORT)open->Length;

        BcMarkStage(650);       // OPEN_L2: about to open the cache file

        status = BcL2Open(ext, &path, &sameVolume, &l2Volume);

        if (NT_SUCCESS(status)) {
            if (l2Volume != NULL) {
                BcL2VolumeDevice = l2Volume;
            }
            BcMarkStage(651);   // OPEN_L2: cache file is open
        } else if (sameVolume) {
            //
            // Refusing an L2 file that lives on the cached volume is the
            // default "exclude the L2 volume" rule.  Mark the target so a
            // later OPEN_L2 cannot sneak past it either.
            //
            KeAcquireSpinLock(&ext->Lock, &oldIrql);
            ext->Excluded = TRUE;
            ext->CacheEnabled = FALSE;
            KeReleaseSpinLock(&ext->Lock, oldIrql);
            BcMarkValue(L"L2SameVolume", 1);
            BcMarkStage(652);
            status = STATUS_ACCESS_DENIED;
        } else {
            BcMarkValue(L"L2OpenStatus", (ULONG)status);
        }

        KeReleaseMutex(&ext->L2ControlLock, FALSE);
        break;
    }

    case BC_IOCTL_CLOSE_L2:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
            status = STATUS_INVALID_DEVICE_STATE;
            break;
        }
        BcL2Close(ext);
        BcL2VolumeDevice = NULL;
        break;

    case BC_IOCTL_GET_L2INFO:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        if (sp->Parameters.DeviceIoControl.OutputBufferLength < sizeof(BC_L2_INFO)) {
            status = STATUS_BUFFER_TOO_SMALL;
            break;
        }
        {
            PBC_L2_INFO infoOut = (PBC_L2_INFO)Irp->AssociatedIrp.SystemBuffer;
            BOOLEAN     haveL2 = FALSE;
            ULONGLONG   used = 0;
            ULONGLONG   totalBytes = 0;
            ULONG       totalBlocks = 0;

            //
            // Take a reference under the lock before walking the index.  A
            // concurrent CLOSE_L2 would otherwise free the arrays mid-scan;
            // close waits for L2Users to drain before freeing anything.
            //
            KeAcquireSpinLock(&ext->Lock, &oldIrql);
            if (ext->L2File != NULL && ext->L2Index != NULL &&
                !ext->L2Closing) {
                ext->L2Users++;
                haveL2 = TRUE;
                totalBytes = ext->L2Bytes;
                totalBlocks = ext->L2TotalBlocks;
            }
            KeReleaseSpinLock(&ext->Lock, oldIrql);

            if (haveL2) {
                used = BcL2UsedBytes(ext);

                KeAcquireSpinLock(&ext->Lock, &oldIrql);
                if (ext->L2Users > 0) {
                    ext->L2Users--;
                }
                if (ext->L2Closing && ext->L2Users == 0) {
                    KeSetEvent(&ext->L2DrainEvent, IO_NO_INCREMENT, FALSE);
                }
                KeReleaseSpinLock(&ext->Lock, oldIrql);
            }

            infoOut->TotalBytes  = totalBytes;
            infoOut->UsedBytes   = used;
            infoOut->TotalBlocks = totalBlocks;
            infoOut->BlockSize   = BC_BLOCK_SIZE;
            infoOut->Ready       = haveL2 ? 1 : 0;
            infoOut->Pad         = 0;
        }
        info = sizeof(BC_L2_INFO);
        break;

    case BC_IOCTL_INVALIDATE:
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        BcL2InvalidateAll(ext);
        break;

#ifdef BC_TEST_HOOK
    case BC_IOCTL_TEST_IRQ_INVALIDATE:
    {
        PULONG args = (PULONG)Irp->AssociatedIrp.SystemBuffer;
        ULONG  startBlock;
        ULONG  endBlock;
        ULONG  invBefore;
        ULONG  invAfter;
        ULONG  slot = 0xFFFFFFFF;
        ULONG  stateBefore = 0xFFFFFFFF;
        ULONG  sourceBefore = 0xFFFFFFFF;
        ULONG  stateAfter = 0xFFFFFFFF;
        ULONG  sourceAfter = 0xFFFFFFFF;
        ULONGLONG usedBefore;
        ULONGLONG usedAfter;

        if (sp->Parameters.DeviceIoControl.InputBufferLength < 3 * sizeof(ULONG) ||
            sp->Parameters.DeviceIoControl.OutputBufferLength < 12 * sizeof(ULONG)) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }
        ext = BcFindVolume(volumeId);
        if (ext == NULL) {
            status = STATUS_NO_SUCH_DEVICE;
            break;
        }
        startBlock = args[1];
        endBlock   = args[2];
        usedBefore = BcL2UsedBytes(ext);
        invBefore  = ext->Stats.InvalidatedBlocks;
        if (startBlock == 0xFFFFFFFFUL) {
            ULONG i;
            ULONG count = 0;
            ULONG minSource = 0xFFFFFFFFUL;
            ULONG maxSource = 0;

            if (ext->L2Index != NULL) {
                for (i = 0; i < ext->L2TotalBlocks; i++) {
                    if (ext->L2Index[i].State == BC_L2_VALID) {
                        if (count == 0 || ext->L2Index[i].SourceBlock < minSource) {
                            minSource = ext->L2Index[i].SourceBlock;
                        }
                        if (count == 0 || ext->L2Index[i].SourceBlock > maxSource) {
                            maxSource = ext->L2Index[i].SourceBlock;
                        }
                        count++;
                    }
                }
            }
            args[0] = 0x54455354;
            args[1] = 0xFFFFFFFFUL;
            args[2] = 0;
            args[3] = (ULONG)(usedBefore / BC_BLOCK_SIZE);
            args[4] = (ULONG)(usedBefore / BC_BLOCK_SIZE);
            args[5] = invBefore;
            args[6] = invBefore;
            args[7] = count;
            args[8] = minSource;
            args[9] = maxSource;
            args[10] = 0;
            args[11] = 0;
            info = 12 * sizeof(ULONG);
            break;
        }
        if (ext->L2Index != NULL) {
            slot = BcL2SlotFor(ext, startBlock);
            stateBefore = ext->L2Index[slot].State;
            sourceBefore = ext->L2Index[slot].SourceBlock;
        }
        KeRaiseIrql(DISPATCH_LEVEL, &oldIrql);
        BcL2InvalidateRange(ext, startBlock, endBlock);
        KeLowerIrql(oldIrql);
        usedAfter = BcL2UsedBytes(ext);
        invAfter  = ext->Stats.InvalidatedBlocks;
        if (ext->L2Index != NULL && slot != 0xFFFFFFFF) {
            stateAfter = ext->L2Index[slot].State;
            sourceAfter = ext->L2Index[slot].SourceBlock;
        }
        args[0] = 0x54455354; /* 'TSET' */
        args[1] = startBlock;
        args[2] = endBlock;
        args[3] = (ULONG)(usedBefore / BC_BLOCK_SIZE);
        args[4] = (ULONG)(usedAfter / BC_BLOCK_SIZE);
        args[5] = invBefore;
        args[6] = invAfter;
        args[7] = slot;
        args[8] = stateBefore;
        args[9] = sourceBefore;
        args[10] = stateAfter;
        args[11] = sourceAfter;
        info = 12 * sizeof(ULONG);
        break;
    }
#endif

    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;
    }

Done:

    Irp->IoStatus.Information = info;
    BcCompleteIrp(Irp, status);

    return status;
}
