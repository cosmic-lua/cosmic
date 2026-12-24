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

#define WUFFS_CONFIG__AVOID_CPU_ARCH
#include "wuffs-v0.4.c"

/* Declares a function that hands a parser its bytes. Coverage
 * (core/coverage.c) watches no function of a parser, but what is inlined
 * into a function that is watched is watched with it, and over a text a mark
 * in each block takes up to half as long again. So a parser's loop is called
 * through one of these where a measurement shows a gain. */
#define PARSER_CALL static __attribute__((noinline, no_sanitize("coverage")))

#endif
