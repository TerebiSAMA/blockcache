/*
 * Host-side unit tests for the L2 v3 layout and slot pure functions.
 *
 * No CRT headers or CRT functions are used: this file is compiled as a
 * /nodefaultlib test DLL and invoked from PowerShell via P/Invoke.
 */

typedef unsigned int ULONG;
typedef unsigned long long ULONGLONG;
typedef unsigned char BOOLEAN;

static int Fail(int c) { return c; }

#include "..\src\l2layout.h"

#define CHECK(cond) do { if (!(cond)) return __LINE__; } while (0)

__declspec(dllexport) int TestDriverLayout(void)
{
    BC_L2_V3_GEOMETRY g;
    ULONGLONG blocks;
    ULONG i;
    ULONG b;
    ULONG nonFirstQuarter;
    static const ULONG TestBlocks[3] = { 65537UL, 100000UL, 10485760UL };

    /* Version and capacity constants from the task interface. */
    CHECK(BC_L2_SUPER_VERSION_V2 == 2UL);
    CHECK(BC_L2_SUPER_VERSION_V3 == 3UL);
    CHECK(BC_L2_MIN_BLOCKS == 65536ULL);
    CHECK(BC_L2_MAX_BLOCKS == 268435456ULL);

    /* 65536 blocks = 256 MiB of data (minimum capacity). */
    blocks = 65536ULL;
    CHECK(BcL2V3GeometryForBlocks(blocks, &g));
    CHECK(g.IndexBytes == 524288ULL);
    CHECK(g.DataOffset == 528384ULL);
    CHECK(g.FileBytes == 268963840ULL);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes) == (ULONG)blocks);
    /* One byte under the minimum file size cannot hold any block count. */
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes - 1ULL) == 0UL);

    /* 8388608 blocks = 32 GiB of data. */
    blocks = 8388608ULL;
    CHECK(BcL2V3GeometryForBlocks(blocks, &g));
    CHECK(g.IndexBytes == 67108864ULL);
    CHECK(g.DataOffset == 67112960ULL);
    CHECK(g.FileBytes == 34426851328ULL);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes) == (ULONG)blocks);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes - 1ULL) == (ULONG)blocks - 1UL);

    /* 10485760 blocks = 40 GiB of data. */
    blocks = 10485760ULL;
    CHECK(BcL2V3GeometryForBlocks(blocks, &g));
    CHECK(g.IndexBytes == 83886080ULL);
    CHECK(g.DataOffset == 83890176ULL);
    CHECK(g.FileBytes == 43033563136ULL);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes) == (ULONG)blocks);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes - 1ULL) == (ULONG)blocks - 1UL);

    /* 122093568 blocks = 465.75 GiB of data. */
    blocks = 122093568ULL;
    CHECK(BcL2V3GeometryForBlocks(blocks, &g));
    CHECK(g.IndexBytes == 976748544ULL);
    CHECK(g.DataOffset == 976752640ULL);
    CHECK(g.FileBytes == 501072007168ULL);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes) == (ULONG)blocks);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes - 1ULL) == (ULONG)blocks - 1UL);

    /* 268435456 blocks = 1 TiB of data (maximum capacity). */
    blocks = 268435456ULL;
    CHECK(BcL2V3GeometryForBlocks(blocks, &g));
    CHECK(g.IndexBytes == 2147483648ULL);
    CHECK(g.DataOffset == 2147487744ULL);
    CHECK(g.FileBytes == 1101659115520ULL);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes) == (ULONG)blocks);
    CHECK(BcL2V3MaxBlocksForFile(g.FileBytes - 1ULL) == (ULONG)blocks - 1UL);

    /* Geometry bounds: below minimum and above maximum are rejected. */
    CHECK(BcL2V3GeometryForBlocks(BC_L2_MIN_BLOCKS - 1ULL, &g) == 0);
    CHECK(BcL2V3GeometryForBlocks(BC_L2_MAX_BLOCKS + 1ULL, &g) == 0);

    /* File-size mapping boundaries. */
    CHECK(BcL2V3MaxBlocksForFile(268963839ULL) == 0);
    CHECK(BcL2V3MaxBlocksForFile(0xFFFFFFFFFFFFFFFFULL) == BC_L2_MAX_BLOCKS);

    /* Slot mapping: zero hash is nudged up to slot 1; maximum hash stays in range. */
    CHECK(BcL2SlotForV3(0UL, 65537UL) == 1UL);
    CHECK(BcL2SlotForV3(0xFFFFFFFFUL, 65537UL) == 65536UL);

    /* Slot distribution and stability over 20000 hashes for three table sizes. */
    for (b = 0; b < 3UL; b++) {
        nonFirstQuarter = 0UL;
        for (i = 0; i < 20000UL; i++) {
            ULONG h = BcL2HashBlock(i);
            ULONG slot = BcL2SlotForV3(h, TestBlocks[b]);

            CHECK(slot >= 1UL);
            CHECK(slot < TestBlocks[b]);
            CHECK(slot == BcL2SlotForV3(h, TestBlocks[b]));
            if ((ULONGLONG)slot * 4ULL >= (ULONGLONG)TestBlocks[b]) {
                nonFirstQuarter++;
            }
        }
        CHECK(nonFirstQuarter > 0UL);
    }

    /* Hash: deterministic and distinct for adjacent source blocks. */
    for (i = 0; i < 4096UL; i++) {
        ULONG h1 = BcL2HashBlock(i);
        ULONG h2 = BcL2HashBlock(i);

        CHECK(h1 == h2);
        CHECK(h1 != BcL2HashBlock(i + 1UL));
    }

    return Fail(0);
}
