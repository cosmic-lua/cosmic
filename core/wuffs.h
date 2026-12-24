/* The vendored Wuffs decoders, as core/compress.c calls them: the
 * declarations of the one C file the library is, which
 * internal/build/vendor_libs.zig compiles. Outside that compile a decoder's
 * struct is incomplete, so one is allocated by the size its `sizeof__`
 * function returns, and AVOID_CPU_ARCH only spares the including file the
 * headers of the processor's intrinsics.
 *
 * A parser of the core's own (`core/NAME_wuffs.h`, doc/c.md) includes it
 * too, with WUFFS_IMPLEMENTATION and its own module's name defined, for the
 * library's inline helpers: there its struct is whole. */

#ifndef COSMIC_WUFFS_H
#define COSMIC_WUFFS_H

/* No code of Wuffs, a parser of the core's own among it, is watched for the
 * coverage of core/coverage.c, as no library is: over a text, a mark in each
 * of its blocks takes up to half as long again. */
#define UNWATCHED __attribute__((no_sanitize("coverage")))

#define WUFFS_CONFIG__AVOID_CPU_ARCH
#pragma clang attribute push(UNWATCHED, apply_to = function)
#include "wuffs-v0.4.c"
#pragma clang attribute pop

#ifdef WUFFS_CONFIG__STATIC_FUNCTIONS
#undef WUFFS_BASE__GENERATED_C_CODE
#define WUFFS_BASE__GENERATED_C_CODE UNWATCHED __attribute__((no_sanitize("unsigned-integer-overflow")))

/* Declares a function that hands a parser its bytes. What is inlined into a
 * function that is watched is watched with it, so a loop over many bytes
 * is called through one of these. */
#define PARSER_CALL static __attribute__((noinline)) UNWATCHED
#endif

#endif
