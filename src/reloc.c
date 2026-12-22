/*
 * reloc.c - one external symbol whose address is referenced by driver.c.
 *
 * clang folds a self-reference such as "&DriverEntry" into a link-time
 * constant, so lld-link would emit no .reloc section at all.  A kernel image
 * without a relocation directory cannot be relocated off its preferred base
 * (0x140000000 lives in the user-mode half of the address space), so the
 * loader refuses it with STATUS_CONFLICTING_ADDRESSES (0xC0000018) - what
 * "sc start" surfaces as error 487.
 *
 * Referencing a symbol that is only declared in driver.c keeps a real
 * IMAGE_REL_AMD64_ADDR64 relocation alive, which makes lld-link emit .reloc
 * and the image loadable at any base.
 */

#include <ntddk.h>

const ULONG_PTR BcImageAnchor = 0;