/*++

Module Name: l2.c

Abstract:
    Level-2 cache storage for the block read cache driver.

    The cache data lives in a pre-allocated file on a fast device.  The index
    is a direct-mapped array of BC_L2_ENTRY kept in non-paged pool:

        v2: slot = hash(source block) & (L2TotalBlocks - 1)
        v3: slot = (hash(source block) * L2TotalBlocks) >> 32

    A slot is valid only when its State is BC_L2_VALID and its SourceBlock
    matches, so a collision simply evicts the previous occupant.

    v2 files are kept compatible: index at offset 0, superblock at
    blocks*8, data at 4096 + alignUp(blocks*8, 4096).  v3 files put the
    superblock at offset 0, the index at 4096 and data at
    alignUp(4096 + blocks*8, 4096), supporting non-power-of-two slot counts.

    All file I/O runs at PASSIVE_LEVEL in a waitable context.  Callers must
    check the IRQL before touching the cache; the read dispatch path does.

--*/

#include "blockcache.h"

//
// ZwFlushBuffersFile is exported by ntoskrnl but is not declared by the WDK
// headers used for this driver.
//
NTSYSAPI NTSTATUS NTAPI ZwFlushBuffersFile(HANDLE FileHandle,
                                          PIO_STATUS_BLOCK IoStatusBlock);

//
// File alignment / access flags used for the cache file.
//
ULONG BcL2LastIosbStatus = 0;
ULONG BcL2OpenCount = 0;
ULONG BcL2CloseCount = 0;
ULONG_PTR BcL2HandleAtWrite = 0;
ULONG BcL2LoadCount = 0;

#define BC_L2_ACCESS    (FILE_READ_DATA | FILE_WRITE_DATA)
#define BC_L2_SHARE     (FILE_SHARE_READ | FILE_SHARE_WRITE)
#define BC_L2_OPTIONS   (FILE_NON_DIRECTORY_FILE | \
                         FILE_SYNCHRONOUS_IO_NONALERT | \
                         FILE_RANDOM_ACCESS)

static VOID BcL2FlushThread(_In_ PVOID Context);
static VOID BcL2SignalFlush(_In_ PBC_DEV_EXT Ext);

#define BC_L2_FNV_OFFSET  14695981039346656037ULL
#define BC_L2_FNV_PRIME   1099511628211ULL

static ULONGLONG
BcL2HashBytes(
    _In_ ULONGLONG Hash,
    _In_reads_bytes_(Length) const UCHAR *Bytes,
    _In_ SIZE_T Length
    )
{
    SIZE_T i;

    for (i = 0; i < Length; i++) {
        Hash ^= Bytes[i];
        Hash *= BC_L2_FNV_PRIME;
    }
    return Hash;
}

static ULONGLONG
BcL2IndexChecksum(
    _In_reads_(Blocks) PBC_L2_ENTRY Index,
    _In_ ULONG Blocks
    )
{
    ULONGLONG hash = BC_L2_FNV_OFFSET;
    ULONG     i;

    for (i = 0; i < Blocks; i++) {
        hash ^= (ULONGLONG)Index[i].SourceBlock;
        hash *= BC_L2_FNV_PRIME;
        hash ^= (ULONGLONG)Index[i].State;
        hash *= BC_L2_FNV_PRIME;
    }
    return hash;
}

static ULONGLONG
BcL2HeaderChecksum(
    _In_ PBC_L2_SUPERBLOCK Sb
    )
{
    return BcL2HashBytes(
               BC_L2_FNV_OFFSET,
               (const UCHAR *)Sb,
               FIELD_OFFSET(BC_L2_SUPERBLOCK, HeaderChecksum)
               );
}

static VOID
BcL2BuildSuperblock(
    _Out_ PBC_L2_SUPERBLOCK Sb,
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG Blocks,
    _In_ ULONG Version,
    _In_ ULONG Flags,
    _In_ ULONGLONG Generation,
    _In_ ULONGLONG IndexChecksum
    )
{
    RtlZeroMemory(Sb, BC_L2_SUPER_SIZE);
    Sb->Magic         = BC_L2_SUPER_MAGIC;
    Sb->Version       = Version;
    Sb->HeaderSize    = BC_L2_SUPER_SIZE;
    Sb->BlockSize     = BC_BLOCK_SIZE;
    Sb->TotalBlocks   = Blocks;
    Sb->Flags         = Flags;
    Sb->VolumeSerial  = Ext->L2VolumeSerial;
    RtlCopyMemory(Sb->VolumeGuid, Ext->L2VolumeGuid, sizeof(Sb->VolumeGuid));
    Sb->IndexBytes    = (ULONGLONG)Blocks * sizeof(BC_L2_ENTRY);
    Sb->FileBytes     = Ext->L2FileBytes;
    Sb->Generation    = Generation;
    Sb->IndexChecksum = IndexChecksum;
    Sb->HeaderChecksum = BcL2HeaderChecksum(Sb);
}

static NTSTATUS
BcL2ReadAt(
    _In_ HANDLE FileHandle,
    _In_ ULONGLONG Offset,
    _Out_writes_bytes_(Length) PVOID Buffer,
    _In_ ULONG Length
    )
{
    LARGE_INTEGER   off;
    IO_STATUS_BLOCK iosb;
    NTSTATUS        status;

    RtlZeroMemory(&iosb, sizeof(iosb));
    off.QuadPart = (LONGLONG)Offset;
    status = ZwReadFile(FileHandle, NULL, NULL, NULL, &iosb, Buffer,
                        Length, &off, NULL);
    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    if (NT_SUCCESS(status) && iosb.Information != Length) {
        status = STATUS_IO_DEVICE_ERROR;
    }
    return status;
}

static NTSTATUS
BcL2WriteAt(
    _In_ HANDLE FileHandle,
    _In_ ULONGLONG Offset,
    _In_reads_bytes_(Length) const VOID *Buffer,
    _In_ ULONG Length
    )
{
    LARGE_INTEGER   off;
    IO_STATUS_BLOCK iosb;
    NTSTATUS        status;

    RtlZeroMemory(&iosb, sizeof(iosb));
    off.QuadPart = (LONGLONG)Offset;
    status = ZwWriteFile(FileHandle, NULL, NULL, NULL, &iosb, (PVOID)Buffer,
                         Length, &off, NULL);
    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    if (NT_SUCCESS(status) && iosb.Information != Length) {
        status = STATUS_IO_DEVICE_ERROR;
    }
    return status;
}

static NTSTATUS
BcL2FlushFile(
    _In_ HANDLE FileHandle
    )
{
    IO_STATUS_BLOCK iosb;
    NTSTATUS        status;

    RtlZeroMemory(&iosb, sizeof(iosb));
    status = ZwFlushBuffersFile(FileHandle, &iosb);
    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    return status;
}

static BOOLEAN
BcL2Prefix(
    _In_reads_(Length) const WCHAR *String,
    _In_ USHORT Length,
    _In_reads_(PrefixLength) const WCHAR *Prefix,
    _In_ USHORT PrefixLength
    )
{
    USHORT i;

    if (Length < PrefixLength) {
        return FALSE;
    }
    for (i = 0; i < PrefixLength; i++) {
        if (RtlUpcaseUnicodeChar(String[i]) !=
            RtlUpcaseUnicodeChar(Prefix[i])) {
            return FALSE;
        }
    }
    return TRUE;
}

//
// Opens the target volume through its DOS symlink and queries the identity
// stored in the L2 superblock.  The cache is bound to this volume, not just
// to whatever file happens to sit at the cache path.
//
static NTSTATUS
BcL2QueryVolumeIdentity(
    _In_ PBC_DEV_EXT Ext,
    _Out_writes_bytes_(16) UCHAR Guid[16],
    _Out_ PULONG Serial
    )
{
    UNICODE_STRING   dos;
    UNICODE_STRING   path;
    OBJECT_ATTRIBUTES oa;
    HANDLE           volume = NULL;
    IO_STATUS_BLOCK  iosb;
    NTSTATUS         status;
    const WCHAR     *src;
    USHORT           chars;
    WCHAR            buf[600];
    ULONG            outChars = 0;
    USHORT           i;
    UCHAR            volBuf[512];
    PFILE_FS_VOLUME_INFORMATION volInfo =
        (PFILE_FS_VOLUME_INFORMATION)volBuf;
    FILE_FS_OBJECTID_INFORMATION objInfo;

    RtlInitUnicodeString(&dos, NULL);
    status = IoVolumeDeviceToDosName(Ext->Lower, &dos);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    src = dos.Buffer;
    chars = (USHORT)(dos.Length / sizeof(WCHAR));

    if (BcL2Prefix(src, chars, L"\\??\\", 4)) {
        src += 4;
        chars = (USHORT)(chars - 4);
        buf[outChars++] = L'\\';
        buf[outChars++] = L'?';
        buf[outChars++] = L'?';
        buf[outChars++] = L'\\';
    } else if (BcL2Prefix(src, chars, L"\\DosDevices\\", 12)) {
        src += 12;
        chars = (USHORT)(chars - 12);
        buf[outChars++] = L'\\';
        buf[outChars++] = L'?';
        buf[outChars++] = L'?';
        buf[outChars++] = L'\\';
    } else if (BcL2Prefix(src, chars, L"\\Device\\", 8)) {
        /* Already a device path. */
    } else {
        buf[outChars++] = L'\\';
        buf[outChars++] = L'?';
        buf[outChars++] = L'?';
        buf[outChars++] = L'\\';
    }

    if (chars == 0 || outChars + chars + 1 >= ARRAYSIZE(buf)) {
        ExFreePool(dos.Buffer);
        return STATUS_INVALID_DEVICE_STATE;
    }
    for (i = 0; i < chars; i++) {
        buf[outChars++] = src[i];
    }
    if (buf[outChars - 1] != L'\\') {
        buf[outChars++] = L'\\';
    }

    path.Buffer = buf;
    path.Length = (USHORT)(outChars * sizeof(WCHAR));
    path.MaximumLength = path.Length;

    InitializeObjectAttributes(
        &oa,
        &path,
        OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE,
        NULL,
        NULL
        );

    status = ZwOpenFile(
                 &volume,
                 FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                 &oa,
                 &iosb,
                 FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                 FILE_SYNCHRONOUS_IO_NONALERT | FILE_DIRECTORY_FILE
                 );
    if (!NT_SUCCESS(status) &&
        path.Length >= 2 * sizeof(WCHAR) &&
        path.Buffer[path.Length / sizeof(WCHAR) - 1] == L'\\') {
        path.Length = (USHORT)(path.Length - sizeof(WCHAR));
        status = ZwOpenFile(
                     &volume,
                     FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                     &oa,
                     &iosb,
                     FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                     FILE_SYNCHRONOUS_IO_NONALERT | FILE_DIRECTORY_FILE
                     );
    }

    ExFreePool(dos.Buffer);

    if (!NT_SUCCESS(status)) {
        return status;
    }

    RtlZeroMemory(volBuf, sizeof(volBuf));
    status = ZwQueryVolumeInformationFile(
                 volume,
                 &iosb,
                 volBuf,
                 sizeof(volBuf),
                 FileFsVolumeInformation
                 );
    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    if (!NT_SUCCESS(status)) {
        ZwClose(volume);
        return status;
    }
    *Serial = volInfo->VolumeSerialNumber;

    RtlZeroMemory(&objInfo, sizeof(objInfo));
    status = ZwQueryVolumeInformationFile(
                 volume,
                 &iosb,
                 &objInfo,
                 sizeof(objInfo),
                 FileFsObjectIdInformation
                 );
    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    ZwClose(volume);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    RtlCopyMemory(Guid, objInfo.ObjectId, 16);
    return STATUS_SUCCESS;
}

//
// Validate a v3 superblock against the actual file size and derive the
// layout.  No file I/O is performed here and *Layout is only written on
// success.  Any geometry mismatch rejects the file instead of converting it.
//
static BOOLEAN
BcL2V3HeaderToLayout(
    _In_ PBC_L2_SUPERBLOCK Sb,
    _In_ ULONGLONG FileBytes,
    _Out_ PBC_L2_LAYOUT Layout
    )
{
    BC_L2_V3_GEOMETRY geom;
    ULONGLONG         indexBytes;
    ULONGLONG         dataOffset;
    ULONGLONG         dataBytes;

    if (Sb->HeaderSize != BC_L2_SUPER_SIZE ||
        Sb->BlockSize != BC_BLOCK_SIZE) {
        return FALSE;
    }
    if ((ULONGLONG)Sb->TotalBlocks < BC_L2_MIN_BLOCKS ||
        (ULONGLONG)Sb->TotalBlocks > BC_L2_MAX_BLOCKS) {
        return FALSE;
    }
    if (!BcL2V3GeometryForBlocks((ULONGLONG)Sb->TotalBlocks, &geom)) {
        return FALSE;
    }

    indexBytes = (ULONGLONG)Sb->TotalBlocks * sizeof(BC_L2_ENTRY);
    if (Sb->IndexBytes != indexBytes || geom.IndexBytes != indexBytes) {
        return FALSE;
    }
    dataOffset = BC_L2_SUPER_SIZE +
                 ((indexBytes + BC_BLOCK_SIZE - 1) & ~((ULONGLONG)BC_BLOCK_SIZE - 1));
    if (geom.DataOffset != dataOffset) {
        return FALSE;
    }
    if (Sb->FileBytes != FileBytes) {
        return FALSE;
    }
    dataBytes = (ULONGLONG)Sb->TotalBlocks * BC_BLOCK_SIZE;
    if (dataOffset + dataBytes > FileBytes ||
        geom.FileBytes > FileBytes) {
        return FALSE;
    }
    if (indexBytes > MAXULONG) {
        return FALSE;
    }

    RtlZeroMemory(Layout, sizeof(*Layout));
    Layout->IsV3        = TRUE;
    Layout->TotalBlocks = Sb->TotalBlocks;
    Layout->IndexOffset = BC_L2_SUPER_SIZE;
    Layout->SuperOffset = 0;
    Layout->IndexBytes  = indexBytes;
    Layout->DataOffset  = dataOffset;
    Layout->FileBytes   = FileBytes;
    return TRUE;
}

//
// Legacy v2 block count: start from a power-of-two bound and halve until the
// whole file (index + 4K superblock gap + data) fits in FileBytes.  Returns
// 0 when even the 256 MiB minimum does not fit.  The primary candidate starts
// at BC_L2_MAX_BLOCKS so any EOF-derived power of two is found; the legacy
// candidate starts at the old 32 GiB default so a v2 file created by the old
// driver on an oversized preallocated file is still found at its old offset.
//
static ULONG
BcL2V2BlocksForFile(
    _In_ ULONGLONG FileBytes,
    _In_ ULONG StartBlocks
    )
{
    ULONG     blocks = StartBlocks;
    ULONGLONG need;

    for (;;) {
        need = (ULONGLONG)BC_L2_SUPER_SIZE +
               ((ULONGLONG)blocks * sizeof(BC_L2_ENTRY)) +
               ((ULONGLONG)blocks << BC_BLOCK_SHIFT);
        if (blocks <= BC_L2_MIN_BLOCKS || FileBytes >= need) {
            break;
        }
        blocks >>= 1;
    }
    if (FileBytes < need) {
        return 0;
    }
    return blocks;
}

static BOOLEAN
BcL2V2HeaderMatches(
    _In_ PBC_L2_SUPERBLOCK Sb,
    _In_ ULONG Blocks,
    _In_ ULONGLONG FileBytes
    )
{
    ULONGLONG indexBytes = (ULONGLONG)Blocks * sizeof(BC_L2_ENTRY);

    return Sb->Magic == BC_L2_SUPER_MAGIC &&
           Sb->Version == BC_L2_SUPER_VERSION_V2 &&
           Sb->HeaderSize == BC_L2_SUPER_SIZE &&
           Sb->BlockSize == BC_BLOCK_SIZE &&
           Sb->TotalBlocks == Blocks &&
           Sb->IndexBytes == indexBytes &&
           Sb->FileBytes == FileBytes;
}

#define BC_L2_V2_TRY_NONE  0UL
#define BC_L2_V2_TRY_OK    1UL
#define BC_L2_V2_TRY_BAD   2UL
#define BC_L2_V2_TRY_ERROR 3UL

//
// Read the v2 superblock candidate at Blocks*8 and classify it.  A BCL2 magic
// with a non-v2 version or mismatched geometry is reported as BAD so the
// caller fails with STATUS_REVISION_MISMATCH without writing.  A successful
// read with no BCL2 magic is NONE.  A failed read is ERROR and returns the
// exact NTSTATUS in *ReadStatus; it must never be mistaken for "no magic".
//
static ULONG
BcL2TryV2At(
    _In_ HANDLE Handle,
    _In_ ULONG Blocks,
    _In_ ULONGLONG FileBytes,
    _Inout_ PBC_L2_SUPERBLOCK Scratch,
    _Out_ PBC_L2_LAYOUT Layout,
    _Out_ PNTSTATUS ReadStatus
    )
{
    ULONGLONG indexBytes = (ULONGLONG)Blocks * sizeof(BC_L2_ENTRY);
    ULONGLONG superOffset = indexBytes;
    NTSTATUS  status;

    *ReadStatus = STATUS_SUCCESS;
    RtlZeroMemory(Scratch, BC_L2_SUPER_SIZE);
    status = BcL2ReadAt(Handle, superOffset, Scratch, BC_L2_SUPER_SIZE);
    if (!NT_SUCCESS(status)) {
        *ReadStatus = status;
        return BC_L2_V2_TRY_ERROR;
    }
    if (Scratch->Magic != BC_L2_SUPER_MAGIC) {
        return BC_L2_V2_TRY_NONE;
    }
    if (!BcL2V2HeaderMatches(Scratch, Blocks, FileBytes)) {
        return BC_L2_V2_TRY_BAD;
    }

    RtlZeroMemory(Layout, sizeof(*Layout));
    Layout->IsV3        = FALSE;
    Layout->TotalBlocks = Blocks;
    Layout->IndexOffset = 0;
    Layout->SuperOffset = superOffset;
    Layout->IndexBytes  = indexBytes;
    Layout->DataOffset  = (ULONGLONG)BC_L2_SUPER_SIZE +
                          ((indexBytes + BC_BLOCK_SIZE - 1) &
                           ~((ULONGLONG)BC_BLOCK_SIZE - 1));
    Layout->FileBytes   = FileBytes;
    return BC_L2_V2_TRY_OK;
}

/*++

Routine Description:

    Opens the cache file, detects its layout (v3, legacy v2, or a new all-zero
    file) and allocates the index.  Must run at PASSIVE_LEVEL.

Arguments:

    Ext        - volume device extension.
    Path       - object manager path of the cache file.
    SameVolume - set when the cache file lives on the cached volume.
    L2Volume   - receives the physical device hosting the cache file.

Return Value:

    STATUS_SUCCESS, or the failing status.

--*/
NTSTATUS
BcL2Open(
    _In_ PBC_DEV_EXT Ext,
    _In_ PUNICODE_STRING Path,
    _Out_ PBOOLEAN SameVolume,
    _Out_ PDEVICE_OBJECT *L2Volume
    )
{
    NTSTATUS            status;
    KIRQL               oldIrql;
    OBJECT_ATTRIBUTES   oa;
    HANDLE              handle = NULL;
    IO_STATUS_BLOCK     iosb;
    FILE_STANDARD_INFORMATION stdInfo;

    ULONGLONG           fileBytes;
    ULONG               blocks;
    BC_L2_LAYOUT        layout;
    BC_L2_V3_GEOMETRY   geom;
    BOOLEAN             recognized = FALSE;
    BOOLEAN             sawBadV2 = FALSE;
    PBC_L2_SUPERBLOCK   head = NULL;
    SIZE_T              indexBytes;
    PBC_L2_ENTRY        index = NULL;
    PULONG              slotGuard = NULL;
    PULONG              slotGen = NULL;
    PUCHAR              super = NULL;
    UCHAR               volumeGuid[16];
    ULONG               volumeSerial = 0;
    ULONGLONG           generation = 1;

    if (SameVolume != NULL) {
        *SameVolume = FALSE;
    }
    if (L2Volume != NULL) {
        *L2Volume = NULL;
    }

    if (Path == NULL || Path->Buffer == NULL || Path->Length == 0) {
        return STATUS_INVALID_PARAMETER;
    }

    RtlZeroMemory(&layout, sizeof(layout));
    RtlZeroMemory(&geom, sizeof(geom));

    InitializeObjectAttributes(
        &oa,
        Path,
        OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE,
        NULL,
        NULL);

    status = ZwCreateFile(
                 &handle,
                 BC_L2_ACCESS,
                 &oa,
                 &iosb,
                 NULL,
                 FILE_ATTRIBUTE_NORMAL,
                 BC_L2_SHARE,
                 FILE_OPEN_IF,
                 BC_L2_OPTIONS,
                 NULL,
                 0
                 );

    if (!NT_SUCCESS(status)) {
        return status;
    }

    //
    // Default exclusion: the volume that hosts the L2 cache file must never
    // be the volume being cached.  Identify the cache file's volume from the
    // file object's VPB and compare its real device with the target PDO.
    //
    {
        PFILE_OBJECT    fileObj = NULL;
        NTSTATUS        refStatus;

        refStatus = ObReferenceObjectByHandle(handle,
                                              0,
                                              *IoFileObjectType,
                                              KernelMode,
                                              (PVOID *)&fileObj,
                                              NULL);
        if (NT_SUCCESS(refStatus)) {
            if (fileObj->Vpb != NULL) {
                PDEVICE_OBJECT vol = fileObj->Vpb->RealDevice;

                if (L2Volume != NULL) {
                    *L2Volume = vol;
                }
                if (vol == Ext->Lower ||
                    vol == Ext->NextLower ||
                    vol == Ext->Self) {
                    if (SameVolume != NULL) {
                        *SameVolume = TRUE;
                    }
                }
            }
            ObDereferenceObject(fileObj);
        }

        if (SameVolume != NULL && *SameVolume) {
            ZwClose(handle);
            return STATUS_ACCESS_DENIED;
        }
    }

    //
    // The file must already be large enough; the product/test scripts
    // pre-allocate it so the driver never has to grow it under load.
    //
    status = ZwQueryInformationFile(
                 handle,
                 &iosb,
                 &stdInfo,
                 sizeof(stdInfo),
                 FileStandardInformation
                 );

    if (!NT_SUCCESS(status)) {
        ZwClose(handle);
        return status;
    }

    fileBytes = (ULONGLONG)stdInfo.EndOfFile.QuadPart;

    //
    // Read the first 4 KiB page.  A v3 superblock lives at offset 0; a v2
    // index lives at offset 0 instead (its first 4 bytes are slot 0's
    // SourceBlock, normally zero).  Brand-new files are all zero.
    //
    head = (PBC_L2_SUPERBLOCK)ExAllocatePoolUninitialized(
                                   NonPagedPool,
                                   BC_L2_SUPER_SIZE,
                                   'bcHd');
    if (head == NULL) {
        ZwClose(handle);
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    RtlZeroMemory(head, BC_L2_SUPER_SIZE);
    status = BcL2ReadAt(handle, 0, head, BC_L2_SUPER_SIZE);
    if (!NT_SUCCESS(status)) {
        //
        // I/O failure is not an empty/new file.  Fail closed and return the
        // exact read status before any write path can be reached.
        //
        ExFreePool(head);
        ZwClose(handle);
        return status;
    }

    if (head->Magic == BC_L2_SUPER_MAGIC) {
        if (head->Version == BC_L2_SUPER_VERSION_V3) {
            //
            // A v3 superblock with invalid geometry is corruption, not a new
            // file: fail without writing so the existing file is preserved.
            //
            if (!BcL2V3HeaderToLayout(head, fileBytes, &layout)) {
                ExFreePool(head);
                ZwClose(handle);
                return STATUS_INVALID_PARAMETER;
            }
            recognized = TRUE;
            blocks = layout.TotalBlocks;
        } else {
            //
            // BCL2 magic at offset 0 with any version other than 3 is an
            // unknown revision (v2 superblocks live at blocks*8).  Fail
            // closed without modifying the file.
            //
            ExFreePool(head);
            ZwClose(handle);
            return STATUS_REVISION_MISMATCH;
        }
    } else {
        //
        // Not a v3 header.  Probe v2 superblock candidates derived from EOF:
        // first the largest EOF-fitting power of two up to the v3 maximum,
        // then the legacy 32 GiB default (the old driver never grew past it,
        // even on a larger preallocated file).  Reuse head as scratch.
        //
        ULONG candidates[2];
        ULONG candidateCount = 0;
        ULONG i;
        ULONG primary;
        ULONG legacy;
        NTSTATUS v2IoStatus = STATUS_SUCCESS;

        primary = BcL2V2BlocksForFile(fileBytes, (ULONG)BC_L2_MAX_BLOCKS);
        legacy = BcL2V2BlocksForFile(fileBytes, (ULONG)BC_L2_DEFAULT_BLOCKS);
        if (primary != 0) {
            candidates[candidateCount++] = primary;
        }
        if (legacy != 0 && legacy != primary) {
            candidates[candidateCount++] = legacy;
        }

        for (i = 0; i < candidateCount; i++) {
            NTSTATUS readStatus = STATUS_SUCCESS;
            ULONG v2Result = BcL2TryV2At(handle, candidates[i], fileBytes,
                                         head, &layout, &readStatus);
            if (v2Result == BC_L2_V2_TRY_OK) {
                recognized = TRUE;
                break;
            }
            if (v2Result == BC_L2_V2_TRY_BAD) {
                sawBadV2 = TRUE;
            } else if (v2Result == BC_L2_V2_TRY_ERROR &&
                       NT_SUCCESS(v2IoStatus)) {
                v2IoStatus = readStatus;
            }
        }

        if (!recognized) {
            //
            // A BCL2 magic with a non-v2 version or mismatched v2 geometry is
            // an unsupported revision: fail without writing or converting.
            //
            if (sawBadV2) {
                ExFreePool(head);
                ZwClose(handle);
                return STATUS_REVISION_MISMATCH;
            }

            //
            // No candidate was OK and none carried a malformed BCL2 header,
            // but at least one candidate read failed.  A read error is not an
            // all-zero/new file: fail closed with the exact I/O status and do
            // not enter the v3 formatting/write path.
            //
            if (!NT_SUCCESS(v2IoStatus)) {
                ExFreePool(head);
                ZwClose(handle);
                return v2IoStatus;
            }

            //
            // All-zero / no recognizable header: format as a new v3 file sized
            // to the largest block count that fits in EOF.
            //
            blocks = BcL2V3MaxBlocksForFile(fileBytes);
            if (blocks == 0 ||
                !BcL2V3GeometryForBlocks((ULONGLONG)blocks, &geom)) {
                ExFreePool(head);
                ZwClose(handle);
                return STATUS_END_OF_FILE;
            }
            RtlZeroMemory(&layout, sizeof(layout));
            layout.IsV3        = TRUE;
            layout.TotalBlocks = blocks;
            layout.IndexOffset = BC_L2_SUPER_SIZE;
            layout.SuperOffset = 0;
            layout.IndexBytes  = geom.IndexBytes;
            layout.DataOffset  = geom.DataOffset;
            layout.FileBytes   = fileBytes;
        }
        blocks = layout.TotalBlocks;
    }

    ExFreePool(head);
    head = NULL;

    if (layout.IndexBytes == 0 || layout.IndexBytes > MAXULONG) {
        ZwClose(handle);
        return STATUS_INVALID_PARAMETER;
    }

    //
    // One index entry per slot; 8 bytes each.
    //
    indexBytes = (SIZE_T)layout.IndexBytes;
    index = (PBC_L2_ENTRY)ExAllocatePoolUninitialized(
                                NonPagedPool,
                                indexBytes,
                                'bcLx');
    if (index == NULL) {
        ZwClose(handle);
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    RtlZeroMemory(index, indexBytes);

    //
    // Existing v2/v3 file: load its index from the layout's index offset.
    // New all-zero file: the index stays zeroed.  A read failure becomes an
    // all-zero index, which the checksum/CLEAN validation below rejects.
    //
    if (recognized) {
        status = BcL2ReadAt(handle, layout.IndexOffset, index,
                            (ULONG)indexBytes);
        if (!NT_SUCCESS(status)) {
            RtlZeroMemory(index, indexBytes);
        }
    }

    //
    // Bind this cache file to the target volume and a specific session.  A
    // header is only trusted when it is CLEAN, matches the volume identity,
    // geometry and file size, and the entire index matches its checksum.
    // Anything else (brand-new file, Dirty v2/v3, magic damage, truncation,
    // crash while Dirty, checksum mismatch) discards the whole index.  Invalid
    // v3 geometry and unknown versions were already rejected without writing.
    //
    {
        PBC_L2_SUPERBLOCK sb = (PBC_L2_SUPERBLOCK)super;
        BOOLEAN headerValid = FALSE;
        ULONG   sbVersion = layout.IsV3 ? BC_L2_SUPER_VERSION_V3
                                        : BC_L2_SUPER_VERSION_V2;

        RtlZeroMemory(volumeGuid, sizeof(volumeGuid));
        status = BcL2QueryVolumeIdentity(Ext, volumeGuid, &volumeSerial);
        if (!NT_SUCCESS(status)) {
            ExFreePool(index);
            ZwClose(handle);
            return status;
        }

        RtlCopyMemory(Ext->L2VolumeGuid, volumeGuid, sizeof(volumeGuid));
        Ext->L2VolumeSerial = volumeSerial;
        Ext->L2FileBytes = fileBytes;

        super = (PUCHAR)ExAllocatePoolUninitialized(
                            NonPagedPool,
                            BC_L2_SUPER_SIZE,
                            'bcSb');
        if (super == NULL) {
            ExFreePool(index);
            ZwClose(handle);
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        sb = (PBC_L2_SUPERBLOCK)super;

        BcL2LoadCount++;

        RtlZeroMemory(super, BC_L2_SUPER_SIZE);
        if (NT_SUCCESS(BcL2ReadAt(handle, layout.SuperOffset, super,
                                  BC_L2_SUPER_SIZE))) {
            if (sb->Magic == BC_L2_SUPER_MAGIC &&
                sb->Version == sbVersion &&
                sb->HeaderSize == BC_L2_SUPER_SIZE &&
                sb->BlockSize == BC_BLOCK_SIZE &&
                sb->TotalBlocks == blocks &&
                sb->IndexBytes == (ULONGLONG)blocks * sizeof(BC_L2_ENTRY) &&
                sb->FileBytes == fileBytes &&
                sb->VolumeSerial == volumeSerial &&
                RtlCompareMemory(sb->VolumeGuid, volumeGuid, 16) == 16 &&
                (sb->Flags & BC_L2_SUPER_FLAG_CLEAN) != 0 &&
                index[0].State == BC_L2_MAGIC &&
                sb->HeaderChecksum == BcL2HeaderChecksum(sb) &&
                sb->IndexChecksum == BcL2IndexChecksum(index, blocks)) {
                headerValid = TRUE;
            }
        }

        if (!headerValid) {
            RtlZeroMemory(index, indexBytes);
            index[0].State = BC_L2_MAGIC;

            //
            // Persist the clean slate now at the layout's index offset.  If
            // this fails, do not leave old slots on disk behind an in-memory
            // zero map: a later successful open would have no way to know
            // which on-disk entries are real.
            //
            status = BcL2WriteAt(handle, layout.IndexOffset, index,
                                 (ULONG)indexBytes);
            if (!NT_SUCCESS(status)) {
                ExFreePool(super);
                ExFreePool(index);
                ZwClose(handle);
                return status;
            }
        }

        generation = headerValid ? (sb->Generation + 1) : 1;

        //
        // Mark the session Dirty before publishing the L2.  The only way the
        // header becomes Clean again is BcL2Close, after the final index
        // snapshot and data flush.  A crash anywhere in between makes the
        // next open discard the index.
        //
        BcL2BuildSuperblock(sb, Ext, blocks, sbVersion, 0, generation,
                            BcL2IndexChecksum(index, blocks));
        status = BcL2WriteAt(handle, layout.SuperOffset, super,
                             BC_L2_SUPER_SIZE);
        if (NT_SUCCESS(status)) {
            status = BcL2FlushFile(handle);
        }
        if (!NT_SUCCESS(status)) {
            ExFreePool(super);
            ExFreePool(index);
            ZwClose(handle);
            return status;
        }
    }

    slotGuard = (PULONG)ExAllocatePoolUninitialized(
                           NonPagedPool,
                           (SIZE_T)blocks * sizeof(ULONG),
                           'bcSg');
    slotGen = (PULONG)ExAllocatePoolUninitialized(
                         NonPagedPool,
                         (SIZE_T)blocks * sizeof(ULONG),
                         'bcSx');
    if (slotGuard == NULL || slotGen == NULL) {
        if (slotGuard != NULL) {
            ExFreePool(slotGuard);
        }
        if (slotGen != NULL) {
            ExFreePool(slotGen);
        }
        ExFreePool(super);
        ExFreePool(index);
        ZwClose(handle);
        return STATUS_INSUFFICIENT_RESOURCES;
    }
    RtlZeroMemory(slotGuard, (SIZE_T)blocks * sizeof(ULONG));
    RtlZeroMemory(slotGen, (SIZE_T)blocks * sizeof(ULONG));

    KeInitializeMutex(&Ext->L2IndexWriteLock, 0);
    Ext->L2FlushThread = NULL;
    Ext->L2FlushThreadObj = NULL;
    Ext->L2IndexDirty  = FALSE;
    Ext->L2FlushStop   = FALSE;
    Ext->L2Users       = 0;
    Ext->L2Closing     = FALSE;
    Ext->L2Invalidating = FALSE;
    KeInitializeEvent(&Ext->L2FlushEvent, NotificationEvent, FALSE);

    {
        HANDLE threadHandle = NULL;
        PVOID  threadObj = NULL;

        status = PsCreateSystemThread(
                     &threadHandle,
                     THREAD_ALL_ACCESS,
                     NULL,
                     NULL,
                     NULL,
                     BcL2FlushThread,
                     Ext
                     );
        if (NT_SUCCESS(status)) {
            status = ObReferenceObjectByHandle(
                         threadHandle,
                         THREAD_ALL_ACCESS,
                         *PsThreadType,
                         KernelMode,
                         &threadObj,
                         NULL
                         );
            if (!NT_SUCCESS(status)) {
                KeAcquireSpinLock(&Ext->Lock, &oldIrql);
                Ext->L2FlushStop = TRUE;
                KeReleaseSpinLock(&Ext->Lock, oldIrql);
                KeSetEvent(&Ext->L2FlushEvent, IO_NO_INCREMENT, FALSE);
                ZwClose(threadHandle);
            } else {
                Ext->L2FlushThread = threadHandle;
                Ext->L2FlushThreadObj = threadObj;
            }
        }
        if (!NT_SUCCESS(status)) {
            ExFreePool(super);
            ExFreePool(index);
            ExFreePool(slotGuard);
            ExFreePool(slotGen);
            ZwClose(handle);
            return status;
        }
    }

    //
    // Publish the index before the file.  A concurrent read that observes
    // L2File != NULL immediately dereferences L2Index and consults L2Layout /
    // L2IsV3, so L2File must be the last field written.
    //
    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    Ext->L2Index       = index;
    Ext->L2SlotGuard   = slotGuard;
    Ext->L2SlotGen     = slotGen;
    Ext->L2TotalBlocks = blocks;
    Ext->L2Mask        = blocks - 1;
    Ext->L2Layout      = layout;
    Ext->L2IsV3        = (BOOLEAN)layout.IsV3;
    Ext->L2Bytes       = layout.FileBytes;
    Ext->L2Generation  = generation;
    Ext->L2File        = (PFILE_OBJECT)handle;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    ExFreePool(super);
    BcL2OpenCount++;

    return STATUS_SUCCESS;
}

/*++
Routine Description:

    Wakes the deferred index writer.  KeSetEvent is safe up to DISPATCH_LEVEL,
    which covers the write dispatch and completion paths where invalidation can
    run.  At still higher IRQL the dirty bit stays set and the next wakeup or
    close flushes it.

--*/
static VOID
BcL2SignalFlush(
    _In_ PBC_DEV_EXT Ext
    )
{
    if (Ext->L2FlushThread != NULL &&
        KeGetCurrentIrql() <= DISPATCH_LEVEL) {
        KeSetEvent(&Ext->L2FlushEvent, IO_NO_INCREMENT, FALSE);
    }
}

/*++
Routine Description:

    PASSIVE_LEVEL worker that serializes the in-memory index to the cache file.
    It is the only writer of whole-index flushes, which keeps file I/O out of
    the spin-locked invalidation path and out of high-IRQL callers.

--*/
static VOID
BcL2FlushThread(
    _In_ PVOID Context
    )
{
    PBC_DEV_EXT Ext = (PBC_DEV_EXT)Context;

    for (;;) {
        KeWaitForSingleObject(
            &Ext->L2FlushEvent,
            Executive,
            KernelMode,
            FALSE,
            NULL
            );
        KeResetEvent(&Ext->L2FlushEvent);

        for (;;) {
            KIRQL   oldIrql;
            BOOLEAN stop;
            BOOLEAN dirty;
            NTSTATUS flushStatus;

            KeAcquireSpinLock(&Ext->Lock, &oldIrql);
            stop  = Ext->L2FlushStop;
            dirty = Ext->L2IndexDirty;
            Ext->L2IndexDirty = FALSE;
            KeReleaseSpinLock(&Ext->Lock, oldIrql);

            if (dirty) {
                flushStatus = BcL2FlushIndex(Ext);
                if (!NT_SUCCESS(flushStatus) && !stop) {
                    LARGE_INTEGER delay;

                    //
                    // Keep the invalidation pending and retry shortly.  A
                    // failed flush must never be treated as if the stale
                    // index had reached disk.
                    //
                    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
                    Ext->L2IndexDirty = TRUE;
                    Ext->Stats.L2Errors++;
                    KeReleaseSpinLock(&Ext->Lock, oldIrql);

                    delay.QuadPart = -500000;   // 50 ms
                    KeDelayExecutionThread(KernelMode, FALSE, &delay);
                }
                continue;
            }

            if (stop) {
                PsTerminateSystemThread(STATUS_SUCCESS);
            }

            break;
        }
    }
}

/*++

Routine Description:

    Closes the cache file and releases the index.  PASSIVE_LEVEL only.

--*/
VOID
BcL2Close(
    _In_ PBC_DEV_EXT Ext
    )
{
    KIRQL          oldIrql;
    HANDLE         threadHandle;
    PVOID          threadObj;
    PFILE_OBJECT   fileObj;
    PBC_L2_ENTRY   index;
    PULONG         guard;
    PULONG         gen;
    PUCHAR         super;
    ULONG          blocks;
    ULONG          usersAtClose = 0;
    NTSTATUS       flushStatus;
    NTSTATUS       waitStatus;
    LARGE_INTEGER  waitTimeout;
    ULONG          drainLoops = 0;

    BcMarkValue(L"ShBeginTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
    if (BcShuttingDown) {
        waitTimeout.QuadPart = -20000000LL;   // 2 s
        waitStatus = KeWaitForSingleObject(
                         &Ext->L2ControlLock,
                         Executive,
                         KernelMode,
                         FALSE,
                         &waitTimeout
                         );
        if (waitStatus == STATUS_TIMEOUT) {
            BcMarkValue(L"ShStep", 0x11);
            BcMarkValue(L"ShTimeout", 1);
            BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
            BcShutdownCloseTimedOut = TRUE;
            return;
        }
    } else {
        KeWaitForSingleObject(
            &Ext->L2ControlLock,
            Executive,
            KernelMode,
            FALSE,
            NULL
            );
    }
    BcMarkValue(L"ShStep", 1);
    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));

    //
    // Block new data-path users first.  In-flight hit readers and populate
    // workers hold L2Users; none of the arrays or the file may be released
    // until they have left.
    //
    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    Ext->L2Closing = TRUE;
    threadHandle = Ext->L2FlushThread;
    threadObj = Ext->L2FlushThreadObj;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    //
    // Stop the index writer before draining the data path.  The thread may
    // be inside BcL2FlushIndex, so only wait on its referenced object.
    //
    if (threadHandle != NULL) {
        KeAcquireSpinLock(&Ext->Lock, &oldIrql);
        Ext->L2FlushStop = TRUE;
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        KeSetEvent(&Ext->L2FlushEvent, IO_NO_INCREMENT, FALSE);
        BcMarkValue(L"ShStep", 2);
        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));

        if (threadObj != NULL) {
            if (BcShuttingDown) {
                waitTimeout.QuadPart = -20000000LL;   // 2 s
                waitStatus = KeWaitForSingleObject(
                                 threadObj,
                                 Executive,
                                 KernelMode,
                                 FALSE,
                                 &waitTimeout
                                 );
                if (waitStatus == STATUS_TIMEOUT) {
                    BcMarkValue(L"ShStep", 0x22);
                    BcMarkValue(L"ShTimeout", 1);
                    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
                    BcShutdownCloseTimedOut = TRUE;
                    KeReleaseMutex(&Ext->L2ControlLock, FALSE);
                    return;
                }
            } else {
                KeWaitForSingleObject(
                    threadObj,
                    Executive,
                    KernelMode,
                    FALSE,
                    NULL
                    );
            }
            ObDereferenceObject(threadObj);
        } else {
            PVOID fallbackObj = NULL;
            NTSTATUS refStatus;

            refStatus = ObReferenceObjectByHandle(
                            threadHandle,
                            THREAD_ALL_ACCESS,
                            *PsThreadType,
                            KernelMode,
                            &fallbackObj,
                            NULL
                            );
            if (NT_SUCCESS(refStatus)) {
                if (BcShuttingDown) {
                    waitTimeout.QuadPart = -20000000LL;   // 2 s
                    waitStatus = KeWaitForSingleObject(
                                     fallbackObj,
                                     Executive,
                                     KernelMode,
                                     FALSE,
                                     &waitTimeout
                                     );
                    if (waitStatus == STATUS_TIMEOUT) {
                        BcMarkValue(L"ShStep", 0x23);
                        BcMarkValue(L"ShTimeout", 1);
                        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
                        BcShutdownCloseTimedOut = TRUE;
                        KeReleaseMutex(&Ext->L2ControlLock, FALSE);
                        return;
                    }
                } else {
                    KeWaitForSingleObject(
                        fallbackObj,
                        Executive,
                        KernelMode,
                        FALSE,
                        NULL
                        );
                }
                ObDereferenceObject(fallbackObj);
            }
        }

        Ext->L2FlushThreadObj = NULL;
        Ext->L2FlushThread = NULL;
        ZwClose(threadHandle);
    }
    BcMarkValue(L"ShStep", 3);
    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));

    //
    // Drain hit readers and populate workers.  Each one signals
    // L2DrainEvent when it drops the last reference while closing.
    //
    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    usersAtClose = (ULONG)Ext->L2Users;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);
    BcMarkValue(L"ShUsers", usersAtClose);
    BcMarkValue(L"ShStep", 4);
    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    while (Ext->L2Users > 0) {
        if (BcShuttingDown) {
            if (drainLoops >= 20) {   // 20 x 100 ms = 2 s
                KeReleaseSpinLock(&Ext->Lock, oldIrql);
                BcMarkValue(L"ShStep", 0x44);
                BcMarkValue(L"ShTimeout", 1);
                BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
                BcShutdownCloseTimedOut = TRUE;
                KeReleaseMutex(&Ext->L2ControlLock, FALSE);
                return;
            }
            waitTimeout.QuadPart = -1000000LL;   // 100 ms
            KeReleaseSpinLock(&Ext->Lock, oldIrql);
            KeWaitForSingleObject(
                &Ext->L2DrainEvent,
                Executive,
                KernelMode,
                FALSE,
                &waitTimeout
                );
            KeAcquireSpinLock(&Ext->Lock, &oldIrql);
            drainLoops++;
            continue;
        }
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        KeWaitForSingleObject(
            &Ext->L2DrainEvent,
            Executive,
            KernelMode,
            FALSE,
            NULL
            );
        KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    }

    Ext->L2IndexDirty = FALSE;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);
    BcMarkValue(L"ShStep", 5);
    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));

    //
    // Nobody else can touch the index now.  Always serialize the final index
    // and wait for it to reach disk before publishing a CLEAN superblock; if
    // this fails the on-disk header stays Dirty and the next open discards
    // the whole index.
    //
    blocks = Ext->L2TotalBlocks;
    flushStatus = STATUS_INVALID_DEVICE_STATE;
    if (Ext->L2File != NULL && Ext->L2Index != NULL) {
        BcMarkValue(L"ShStep", 6);
        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
        flushStatus = BcL2FlushIndex(Ext);
        BcMarkValue(L"ShFlushStatus", (ULONG)flushStatus);
        BcMarkValue(L"ShStep", 7);
        BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
    }

    if (NT_SUCCESS(flushStatus) &&
        Ext->L2File != NULL && Ext->L2Index != NULL &&
        Ext->L2TotalBlocks == blocks) {

        super = (PUCHAR)ExAllocatePoolUninitialized(
                            NonPagedPool,
                            BC_L2_SUPER_SIZE,
                            'bcSb');
        if (super != NULL) {
            PBC_L2_SUPERBLOCK sb = (PBC_L2_SUPERBLOCK)super;

            BcL2BuildSuperblock(sb, Ext, blocks,
                                Ext->L2IsV3 ? BC_L2_SUPER_VERSION_V3
                                            : BC_L2_SUPER_VERSION_V2,
                                BC_L2_SUPER_FLAG_CLEAN,
                                Ext->L2Generation,
                                BcL2IndexChecksum(Ext->L2Index, blocks));
            BcMarkValue(L"ShStep", 8);
            BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
            flushStatus = BcL2WriteAt(
                              (HANDLE)Ext->L2File,
                              Ext->L2Layout.SuperOffset,
                              super,
                              BC_L2_SUPER_SIZE);
            if (NT_SUCCESS(flushStatus)) {
                BcMarkValue(L"ShStep", 9);
                BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));
                flushStatus = BcL2FlushFile((HANDLE)Ext->L2File);
            }
            BcMarkValue(L"ShSuperStatus", (ULONG)flushStatus);
            ExFreePool(super);
        } else {
            flushStatus = STATUS_INSUFFICIENT_RESOURCES;
        }
    }

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    Ext->L2FlushStop  = FALSE;
    Ext->L2IndexDirty = FALSE;
    Ext->L2Closing    = FALSE;
    Ext->L2Invalidating = FALSE;
    fileObj     = Ext->L2File;
    index       = Ext->L2Index;
    guard       = Ext->L2SlotGuard;
    gen         = Ext->L2SlotGen;
    Ext->L2File        = NULL;
    Ext->L2Index       = NULL;
    Ext->L2SlotGuard   = NULL;
    Ext->L2SlotGen     = NULL;
    Ext->L2TotalBlocks = 0;
    Ext->L2Mask        = 0;
    Ext->L2IsV3        = FALSE;
    RtlZeroMemory(&Ext->L2Layout, sizeof(Ext->L2Layout));
    Ext->L2Bytes       = 0;
    Ext->L2Generation  = 0;
    Ext->L2FileBytes   = 0;
    Ext->L2VolumeSerial = 0;
    RtlZeroMemory(Ext->L2VolumeGuid, sizeof(Ext->L2VolumeGuid));
    if (fileObj != NULL) {
        BcL2CloseCount++;
    }
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    //
    // Close the file before freeing the arrays.  No data-path user can
    // observe these pointers now: L2File/L2Index were cleared under the lock
    // and L2Closing blocked new arrivals.
    //
    if (fileObj != NULL) {
        ZwClose((HANDLE)fileObj);
    }
    if (index != NULL) {
        ExFreePool(index);
    }
    if (guard != NULL) {
        ExFreePool(guard);
    }
    if (gen != NULL) {
        ExFreePool(gen);
    }
    BcMarkValue(L"ShStep", 10);
    BcMarkValue(L"ShTick", (ULONG)(KeQueryInterruptTime() / 10000ULL));

    KeReleaseMutex(&Ext->L2ControlLock, FALSE);
}

/*++

Routine Description:

    Maps a source block number to a cache slot.

--*/
ULONG
BcL2SlotFor(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG SourceBlock
    )
{
    ULONG hash = BcL2HashBlock(SourceBlock);
    ULONG s;

    //
    // Slot 0 holds the index magic, so it is never used for a block.
    // v3 uses multiply-high mapping over the full non-power-of-two block
    // count; L2Mask is only valid for legacy v2 files.
    //
    if (Ext->L2IsV3) {
        return BcL2SlotForV3(hash, Ext->L2TotalBlocks);
    }

    s = hash & Ext->L2Mask;
    if (s == 0) {
        s = 1;
    }

    return s;
}

/*++

Routine Description:

    Reads one 4K block out of the cache file.  PASSIVE_LEVEL only.

--*/
/*++

Routine Description:

    Maps a slot to the byte offset of its 4K data block in the cache file.
    The index sits at the front, padded up to a 4K boundary.

--*/
static ULONGLONG
BcL2DataOffset(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG Slot
    )
{
    ULONGLONG base;

    if (Ext->L2IsV3) {
        return Ext->L2Layout.DataOffset +
               ((ULONGLONG)Slot << BC_BLOCK_SHIFT);
    }

    //
    // Legacy v2: index at offset 0, 4K superblock gap, then data.
    //
    base = 4096 + (((ULONGLONG)Ext->L2TotalBlocks * sizeof(BC_L2_ENTRY) + 4095) & ~4095ULL);

    return base + ((ULONGLONG)Slot << BC_BLOCK_SHIFT);
}

/*++

Routine Description:

    Serializes one index entry into the cache file.  Runs at PASSIVE_LEVEL in a
    worker thread, after the data block itself has landed.

--*/
NTSTATUS
BcL2SaveIndex(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG Slot
    )
{
    LARGE_INTEGER    offset;
    IO_STATUS_BLOCK  iosb;
    NTSTATUS         status;
    BC_L2_ENTRY      entry;
    KIRQL            oldIrql;
    ULONGLONG        indexOffset;

    if (Ext->L2File == NULL || Ext->L2Index == NULL ||
        Slot >= Ext->L2TotalBlocks) {
        return STATUS_INVALID_PARAMETER;
    }

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    if (Ext->L2Index == NULL) {
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        return STATUS_INVALID_DEVICE_STATE;
    }
    entry = Ext->L2Index[Slot];
    indexOffset = Ext->L2Layout.IndexOffset;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    offset.QuadPart = (LONGLONG)(indexOffset +
                                 (ULONGLONG)Slot * sizeof(BC_L2_ENTRY));

    KeWaitForSingleObject(
        &Ext->L2IndexWriteLock,
        Executive,
        KernelMode,
        FALSE,
        NULL
        );

    status = ZwWriteFile(
                 (HANDLE)Ext->L2File,
                 NULL,
                 NULL,
                 NULL,
                 &iosb,
                 &entry,
                 sizeof(BC_L2_ENTRY),
                 &offset,
                 NULL
                 );

    KeReleaseMutex(&Ext->L2IndexWriteLock, FALSE);

    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }

    return status;
}

/*++

Routine Description:

    Rewrites the whole index region in one write.  Used when an invalidation
    touches more entries than the small batch buffer can hold.

--*/
NTSTATUS
BcL2FlushIndex(
    _In_ PBC_DEV_EXT Ext
    )
{
    LARGE_INTEGER   offset;
    IO_STATUS_BLOCK iosb;
    NTSTATUS        status;
    PBC_L2_ENTRY    snapshot;
    SIZE_T          indexBytes;
    KIRQL           oldIrql;
    ULONGLONG       indexOffset;

    if (Ext->L2File == NULL || Ext->L2Index == NULL) {
        return STATUS_INVALID_PARAMETER;
    }

    indexBytes = (SIZE_T)Ext->L2TotalBlocks * sizeof(BC_L2_ENTRY);
    snapshot = (PBC_L2_ENTRY)ExAllocatePoolUninitialized(
                                  NonPagedPool,
                                  indexBytes,
                                  'bcFs');
    if (snapshot == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    //
    // Hold the write lock across snapshot+write.  A single-entry
    // BcL2SaveIndex that runs after this snapshot must land after the full
    // index write, never before it; otherwise a stale VALID snapshot could
    // overwrite a newer EMPTY entry written by an invalidation.
    //
    KeWaitForSingleObject(
        &Ext->L2IndexWriteLock,
        Executive,
        KernelMode,
        FALSE,
        NULL
        );

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    if (Ext->L2Index == NULL) {
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        KeReleaseMutex(&Ext->L2IndexWriteLock, FALSE);
        ExFreePool(snapshot);
        return STATUS_INVALID_DEVICE_STATE;
    }
    RtlCopyMemory(snapshot, Ext->L2Index, indexBytes);
    indexOffset = Ext->L2Layout.IndexOffset;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);
    snapshot[0].State = BC_L2_MAGIC;

    offset.QuadPart = (LONGLONG)indexOffset;

    status = ZwWriteFile(
                 (HANDLE)Ext->L2File,
                 NULL,
                 NULL,
                 NULL,
                 &iosb,
                 snapshot,
                 (ULONG)indexBytes,
                 &offset,
                 NULL
                 );

    KeReleaseMutex(&Ext->L2IndexWriteLock, FALSE);

    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }
    if (NT_SUCCESS(status) && iosb.Information != indexBytes) {
        status = STATUS_IO_DEVICE_ERROR;
    }

    ExFreePool(snapshot);

    return status;
}

NTSTATUS
BcL2ReadBlock(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG Slot,
    _In_ PVOID Buffer
    )
{
    IO_STATUS_BLOCK  iosb;
    LARGE_INTEGER    offset;
    NTSTATUS         status;

    if (Ext->L2File == NULL || Buffer == NULL) {
        return STATUS_INVALID_DEVICE_STATE;
    }

    offset.QuadPart = (LONGLONG)BcL2DataOffset(Ext, Slot);



    //
    // A FILE_SYNCHRONOUS_IO_NONALERT handle completes inline: no Event and no
    // APC routine are allowed, and the returned status is the I/O status.
    // Passing a KEVENT pointer in the Event slot made the I/O manager treat it
    // as a handle and fail the whole call with STATUS_INVALID_HANDLE.
    //
    status = ZwReadFile(
                 (HANDLE)Ext->L2File,
                 NULL,
                 NULL,
                 NULL,
                 &iosb,
                 Buffer,
                 BC_BLOCK_SIZE,
                 &offset,
                 NULL
                 );

    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }

    BcL2LastIosbStatus = (ULONG)iosb.Status;
    BcL2HandleAtWrite = (ULONG_PTR)Ext->L2File;

    if (NT_SUCCESS(status) && iosb.Information != BC_BLOCK_SIZE) {
        status = STATUS_END_OF_FILE;
    }

    return status;
}

/*++

Routine Description:

    Writes one 4K block into the cache file.  PASSIVE_LEVEL only.

--*/
NTSTATUS
BcL2WriteBlock(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONG Slot,
    _In_ PVOID Buffer
    )
{
    IO_STATUS_BLOCK  iosb;
    LARGE_INTEGER    offset;
    NTSTATUS         status;

    if (Ext->L2File == NULL || Buffer == NULL) {
        return STATUS_INVALID_DEVICE_STATE;
    }

    offset.QuadPart = (LONGLONG)BcL2DataOffset(Ext, Slot);



    status = ZwWriteFile(
                 (HANDLE)Ext->L2File,
                 NULL,
                 NULL,
                 NULL,
                 &iosb,
                 Buffer,
                 BC_BLOCK_SIZE,
                 &offset,
                 NULL
                 );

    if (NT_SUCCESS(status)) {
        status = iosb.Status;
    }

    BcL2LastIosbStatus = (ULONG)iosb.Status;
    BcL2HandleAtWrite = (ULONG_PTR)Ext->L2File;

    if (NT_SUCCESS(status) && iosb.Information != BC_BLOCK_SIZE) {
        status = STATUS_INVALID_DEVICE_STATE;
    }

    return status;
}

/*++

Routine Description:

    Invalidates every slot that holds a block in [StartBlock, EndBlock].

--*/
VOID
BcL2InvalidateRange(
    _In_ PBC_DEV_EXT Ext,
    _In_ ULONGLONG StartBlock,
    _In_ ULONGLONG EndBlock
    )
{
    ULONG    slot;
    KIRQL    oldIrql;
    ULONGLONG block;
    ULONGLONG first;
    ULONGLONG last;
    BOOLEAN  changed = FALSE;

    if (EndBlock < StartBlock) {
        return;
    }

    first = StartBlock;
    last  = EndBlock;

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);

    if (Ext->L2Index == NULL || Ext->L2SlotGen == NULL) {
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        return;
    }

    for (block = first; ; block++) {
        slot = BcL2SlotFor(Ext, (ULONG)block);

        if (Ext->L2SlotGen != NULL) {
            Ext->L2SlotGen[slot]++;
        }

        if (Ext->L2Index[slot].State == BC_L2_VALID &&
            (ULONGLONG)Ext->L2Index[slot].SourceBlock == block) {

            Ext->L2Index[slot].State = BC_L2_EMPTY;
            Ext->Stats.InvalidatedBlocks++;
            changed = TRUE;
        }

        if (block == last) {
            break;
        }
    }

    if (changed) {
        Ext->L2IndexDirty = TRUE;
    }

    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    /*
     * The cleared entries must eventually reach the cache file, otherwise a
     * later boot reloads the old VALID index and serves stale data.  File I/O
     * cannot run at raised IRQL, so a PASSIVE system thread performs the
     * write; the spin-locked path only marks the index dirty and wakes it.
     */
    if (changed) {
        BcL2SignalFlush(Ext);
    }
}

/*++

Routine Description:

    Invalidates the whole cache.  Fast path: zero the index.

--*/
VOID
BcL2InvalidateAll(
    _In_ PBC_DEV_EXT Ext
    )
{
    KIRQL oldIrql;
    ULONG total;
    ULONG start;
    ULONG end;
    ULONG i;

    //
    // INVALIDATE is an IOCTL and runs at PASSIVE_LEVEL.  Holding
    // L2ControlLock stops OPEN_L2/CLOSE_L2 from freeing the arrays while the
    // walk releases the spinlock between chunks; L2Invalidating makes the
    // read/populate paths treat the cache as empty until the walk finishes.
    //
    if (KeGetCurrentIrql() > PASSIVE_LEVEL) {
        return;
    }

    KeWaitForSingleObject(
        &Ext->L2ControlLock,
        Executive,
        KernelMode,
        FALSE,
        NULL
        );

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);

    if (Ext->L2Index == NULL || Ext->L2SlotGen == NULL) {
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        KeReleaseMutex(&Ext->L2ControlLock, FALSE);
        return;
    }

    Ext->L2Invalidating = TRUE;
    total = Ext->L2TotalBlocks;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    //
    // Clear a slice at a time instead of zeroing up to 64 MiB of index while
    // holding the spinlock (which would stall every read/write on the volume
    // and can trip the CLR/DPC watchdog).  4096 entries = 32 KiB per hold.
    //
    start = 0;
    while (start < total) {
        end = start + 4096;
        if (end > total) {
            end = total;
        }
        KeAcquireSpinLock(&Ext->Lock, &oldIrql);
        if (Ext->L2Index != NULL && Ext->L2SlotGen != NULL &&
            Ext->L2TotalBlocks == total) {
            RtlZeroMemory(&Ext->L2Index[start],
                          (SIZE_T)(end - start) * sizeof(BC_L2_ENTRY));
            for (i = start; i < end; i++) {
                Ext->L2SlotGen[i]++;
            }
        }
        KeReleaseSpinLock(&Ext->Lock, oldIrql);
        start = end;
    }

    KeAcquireSpinLock(&Ext->Lock, &oldIrql);
    Ext->L2Index[0].State = BC_L2_MAGIC;
    Ext->L2IndexDirty = TRUE;
    Ext->L2Invalidating = FALSE;
    KeReleaseSpinLock(&Ext->Lock, oldIrql);

    BcL2SignalFlush(Ext);
    KeReleaseMutex(&Ext->L2ControlLock, FALSE);
}

/*++

Routine Description:

    Counts the bytes currently held in valid slots.  Used for statistics
    only, so it walks the index without the lock.

--*/
ULONGLONG
BcL2UsedBytes(
    _In_ PBC_DEV_EXT Ext
    )
{
    ULONG     i;
    ULONGLONG used = 0;

    if (Ext->L2Index == NULL) {
        return 0;
    }

    for (i = 0; i < Ext->L2TotalBlocks; i++) {
        if (Ext->L2Index[i].State == BC_L2_VALID) {
            used += BC_BLOCK_SIZE;
        }
    }

    return used;
}
