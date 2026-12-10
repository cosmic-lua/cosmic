/* simdutf's base64 codecs and UTF-8 check, behind C calls for core/text.c,
 * core/json.c, core/protobuf.c and Lua's utf8.len (patch/lua). simdutf is C++; core/simd_text.cpp
 * compiles its single-header amalgamation with only the base64 and UTF-8
 * parts turned on, and with no C++ runtime: no exceptions, no RTTI and no
 * libc++. */

#ifndef COSMIC_SIMD_TEXT_H
#define COSMIC_SIMD_TEXT_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

  /* Decodes the `len` bytes at `text`, base64 in the standard alphabet or
   * the URL-safe one where `url`, into `out`, which holds `*outlen` bytes;
   * `padded` says the text carries `=` padding. simdutf skips ASCII white
   * space anywhere and refuses nonzero bits in the last character. Returns
   * 1 and sets `*outlen` to the bytes written, or 0 for anything simdutf
   * refused, including an `out` too short. */
  int cosmic_simdutf_unbase64 (const char *text, size_t len, char *out, size_t *outlen, int url, int padded);

  /* Encodes the `len` bytes at `bytes` as base64 into `out`, in the
   * standard alphabet or the URL-safe one where `url`, with `=` padding
   * where `padded`, and returns the characters written: 4 for every 3
   * bytes, and for 1 or 2 left over 4 padded or 2 or 3 unpadded. `out`
   * must hold that many. */
  size_t cosmic_simdutf_base64 (const char *bytes, size_t len, char *out, int url, int padded);

  /* Whether the `len` bytes at `s` are well-formed UTF-8: no byte that
   * begins nothing, no overlong form, no surrogate, nothing past U+10FFFF
   * and no sequence cut short, as core/chars.h's cosmic_is_utf8 reads it. */
  bool cosmic_simdutf_is_utf8 (const char *s, size_t len);

  /* Where the `len` bytes at `s` are well-formed UTF-8, as
   * cosmic_simdutf_is_utf8 reads them, sets `*count` to the characters
   * they hold and returns true; else returns false and leaves `*count`. */
  bool cosmic_simdutf_utf8_count (const char *s, size_t len, size_t *count);

#ifdef __cplusplus
}
#endif

#ifndef __cplusplus
#include "chars.h"

/* The length from which cosmic_utf8_valid hands a string to simdutf.
 * Measured on x86-64-v3 (AVX2): below 128 bytes of ASCII the scalar check
 * is at most 1 ns faster (16 bytes: 2.3 against 2.9 ns), and from 16
 * bytes with a two-byte character in every ten simdutf is faster at every
 * length (32 bytes: 4.7 against 16.5 ns). So only the shortest strings,
 * where the call is most of the cost, stay here. */
#define COSMIC_SIMD_UTF8_MIN 32

/* Whether the `n` bytes at `s` are well-formed UTF-8: core/chars.h reads a
 * short string, simdutf a long one. */
static inline bool cosmic_utf8_valid (const unsigned char *s, size_t n) {
  if (n >= COSMIC_SIMD_UTF8_MIN) return cosmic_simdutf_is_utf8((const char *)s, n);
  return cosmic_is_utf8(s, n);
}
#endif

#endif
