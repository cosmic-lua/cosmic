/*
 * The character rules more than one file of the core must agree on: a hex
 * digit's value, a well-formed UTF-8 sequence, and the bytes a URI carries
 * unescaped and how it escapes the rest. Each is small and called per byte
 * on hot paths (JSON, protobuf, regex), so each is `static inline`.
 */

#ifndef COSMIC_CHARS_H
#define COSMIC_CHARS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* The value of the hex digit `c` (either case), or -1 for any other byte. */
static inline int cosmic_hex_digit (unsigned char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* Decodes the character at `s`, which has `n` (at least 1) bytes left, to
 * `*code` and returns its width, or 0 where the bytes are not well-formed
 * UTF-8: a byte that begins nothing, an overlong form, a surrogate,
 * anything past U+10FFFF, or a sequence cut short. */
static inline size_t cosmic_utf8_decode (const unsigned char *s, size_t n,
                                         uint32_t *code) {
  uint32_t c = s[0];
  if (c < 0x80) {
    *code = c;
    return 1;
  }
  if (c >= 0xc2 && c <= 0xdf) {
    if (n < 2 || (s[1] & 0xc0) != 0x80) return 0;
    *code = ((c & 0x1fu) << 6) | (s[1] & 0x3fu);
    return 2;
  }
  if (c >= 0xe0 && c <= 0xef) {
    if (n < 3 || (s[1] & 0xc0) != 0x80 || (s[2] & 0xc0) != 0x80) return 0;
    uint32_t v = ((c & 0x0fu) << 12) | ((s[1] & 0x3fu) << 6) | (s[2] & 0x3fu);
    if (v < 0x800 || (v >= 0xd800 && v <= 0xdfff)) return 0;
    *code = v;
    return 3;
  }
  if (c >= 0xf0 && c <= 0xf4) {
    if (n < 4 || (s[1] & 0xc0) != 0x80 || (s[2] & 0xc0) != 0x80 ||
        (s[3] & 0xc0) != 0x80)
      return 0;
    uint32_t v = ((c & 0x07u) << 18) | ((s[1] & 0x3fu) << 12) |
                 ((s[2] & 0x3fu) << 6) | (s[3] & 0x3fu);
    if (v < 0x10000 || v > 0x10ffff) return 0;
    *code = v;
    return 4;
  }
  return 0;
}

/* Whether the `n` bytes at `s` are well-formed UTF-8, as
 * [`cosmic_utf8_decode`] reads each character. */
static inline bool cosmic_is_utf8 (const unsigned char *s, size_t n) {
  size_t at = 0;
  while (at < n) {
    if (s[at] < 0x80) {
      /* Eight ASCII bytes in one step, where there are eight. */
      uint64_t eight = UINT64_C(0x8080808080808080);
      if (n - at >= sizeof eight) memcpy(&eight, s + at, sizeof eight);
      at += (eight & UINT64_C(0x8080808080808080)) == 0 ? sizeof eight : 1;
      continue;
    }
    uint32_t code;
    size_t width = cosmic_utf8_decode(s + at, n - at, &code);
    if (width == 0) return false;
    at += width;
  }
  return true;
}

/* Whether a URI carries the byte `c` as it is: one of RFC 3986's
 * unreserved characters (`A-Z a-z 0-9 - . _ ~`), or with `slash` a `/`
 * too, as a path does. */
static inline bool cosmic_uri_plain (unsigned char c, bool slash) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' ||
         c == '~' || (slash && c == '/');
}

/* Writes the escape of the byte `c` a URI carries, `%` and two uppercase
 * hex digits, into `out`, which has room for three. */
static inline void cosmic_percent_escape (unsigned char c, char out[3]) {
  static const char hex[] = "0123456789ABCDEF";
  out[0] = '%';
  out[1] = hex[c >> 4];
  out[2] = hex[c & 15];
}

#endif
