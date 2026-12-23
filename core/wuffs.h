/* The vendored Wuffs decoders, as core/compress.c calls them: the
 * declarations of the one C file the library is, which
 * internal/build/vendor_libs.zig compiles. Outside that compile a decoder's
 * struct is incomplete, so one is allocated by the size its `sizeof__`
 * function returns, and AVOID_CPU_ARCH only spares the including file the
 * headers of the processor's intrinsics. */

#ifndef COSMIC_WUFFS_H
#define COSMIC_WUFFS_H

#define WUFFS_CONFIG__AVOID_CPU_ARCH
#include "wuffs-v0.4.c"

#endif
