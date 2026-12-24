/* The lengths of the codes the core's own compressors write their symbols
 * with. */

#ifndef COSMIC_HUFFMAN_H
#define COSMIC_HUFFMAN_H

#include <stddef.h>
#include <stdint.h>

/* The most symbols one code has. */
#define COSMIC_CODE_SYMBOLS 288

/* Sets `len[s]`, for each of `n` symbols, to the length of its code in the
 * best prefix code no longer than `limit` bits (at most 20) for symbols used
 * `uses[s]` times each, under 1 << 23; 0 for one never used. At least two
 * symbols get a code, used or not: some readers refuse a code of fewer. */
void cosmic_code_lengths (uint8_t *len, const uint32_t *uses, size_t n,
                          unsigned limit);

#endif
