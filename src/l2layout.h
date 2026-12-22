/*++

Module Name: l2layout.h

Abstract:
    L2 v3 on-disk layout, capacity mapping and hash-slot pure functions.

    The header intentionally includes no kernel or CRT headers. The caller
    supplies ULONG, ULONGLONG, BOOLEAN and __inline (the driver includes this
    from blockcache.h after ntddk.h; host tests typedef the basic types).

    v3 file layout (all offsets in bytes):
        [0, 4096)                     reserved superblock page
        [4096, DataOffset)            index: 8 bytes per cached block
        [DataOffset, FileBytes)       data: 4096 bytes per cached block

--*/

#ifndef BC_L2LAYOUT_H
#define BC_L2LAYOUT_H

#define BC_L2_SUPER_VERSION_V2 2UL
#define BC_L2_SUPER_VERSION_V3 3UL

#define BC_L2_MIN_BLOCKS (1ULL << 16)       /* 65536 blocks = 256 MiB of data */
#define BC_L2_MAX_BLOCKS (268435456ULL)     /* 268435456 blocks = 1 TiB of data */

typedef struct _BC_L2_V3_GEOMETRY {
    ULONGLONG IndexBytes;
    ULONGLONG DataOffset;
    ULONGLONG FileBytes;
} BC_L2_V3_GEOMETRY;

/*
 * Compute the v3 file geometry for a block count in [MIN, MAX].
 * Returns FALSE (0) for out-of-range block counts and leaves *Geom untouched.
 */
static __inline BOOLEAN
BcL2V3GeometryForBlocks(ULONGLONG Blocks, BC_L2_V3_GEOMETRY *Geom)
{
    ULONGLONG indexBytes;

    if (Blocks < BC_L2_MIN_BLOCKS || Blocks > BC_L2_MAX_BLOCKS) {
        return 0;
    }

    indexBytes = Blocks * 8ULL;
    Geom->IndexBytes = indexBytes;
    Geom->DataOffset = 4096ULL + ((indexBytes + 4095ULL) & ~4095ULL);
    Geom->FileBytes = Geom->DataOffset + Blocks * 4096ULL;
    return 1;
}

/*
 * Return the largest block count whose v3 file fits in FileBytes, or 0 if
 * even the minimum geometry does not fit. Capped at BC_L2_MAX_BLOCKS.
 */
static __inline ULONG
BcL2V3MaxBlocksForFile(ULONGLONG FileBytes)
{
    BC_L2_V3_GEOMETRY geom;
    ULONGLONG lo;
    ULONGLONG hi;
    ULONGLONG mid;
    ULONGLONG best;

    if (!BcL2V3GeometryForBlocks(BC_L2_MIN_BLOCKS, &geom) ||
        FileBytes < geom.FileBytes) {
        return 0;
    }

    lo = BC_L2_MIN_BLOCKS;
    hi = FileBytes / 4096ULL;
    if (hi > BC_L2_MAX_BLOCKS) {
        hi = BC_L2_MAX_BLOCKS;
    }
    best = 0;

    while (lo <= hi) {
        mid = lo + ((hi - lo) >> 1);
        if (BcL2V3GeometryForBlocks(mid, &geom) && geom.FileBytes <= FileBytes) {
            best = mid;
            lo = mid + 1ULL;
        } else {
            hi = mid - 1ULL;
        }
    }

    return (ULONG)best;
}

/* Deterministic integer mix of a source block index into a 32-bit hash. */
static __inline ULONG
BcL2HashBlock(ULONG SourceBlock)
{
    ULONG s = SourceBlock;

    s ^= s >> 16;
    s *= 0x9E3779B1UL;
    return s;
}

/*
 * Map a 32-bit hash into a cache slot in [1, TotalBlocks).
 * Zero is redirected to slot 1; the upper guard is defensive for abnormal
 * callers (the multiplier of a valid hash and TotalBlocks is already < 2^64).
 */
static __inline ULONG
BcL2SlotForV3(ULONG Hash, ULONG TotalBlocks)
{
    ULONG slot = (ULONG)(((ULONGLONG)Hash * (ULONGLONG)TotalBlocks) >> 32);

    if (slot == 0) {
        slot = 1;
    }
    if (slot >= TotalBlocks) {
        slot = TotalBlocks - 1;
    }
    return slot;
}

#endif /* BC_L2LAYOUT_H */
