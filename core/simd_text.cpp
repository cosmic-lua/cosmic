/* simdutf compiled into the core with only base64 and UTF-8 turned on (the
 * SIMDUTF_FEATURE_* flags internal/build/vendor_libs.zig passes), and the C
 * calls core/simd_text.h declares. One translation unit: the amalgamation is
 * included here, so its flags and this file's are the same compile. */

#include "simdutf.cpp"

#include "simd_text.h"

static simdutf::base64_options options_of (int url, int padded) {
  return url
    ? (padded ? simdutf::base64_url_with_padding : simdutf::base64_url)
    : (padded ? simdutf::base64_default : simdutf::base64_default_no_padding);
}

extern "C" int cosmic_simdutf_unbase64 (const char *text, size_t len, char *out, size_t *outlen, int url, int padded) {
  size_t room = *outlen;
  simdutf::result r = simdutf::base64_to_binary_safe(text, len, out, room, options_of(url, padded),
    simdutf::last_chunk_handling_options::strict, false);
  if (r.error != simdutf::error_code::SUCCESS) return 0;
  *outlen = room;
  return 1;
}

extern "C" size_t cosmic_simdutf_base64 (const char *bytes, size_t len, char *out, int url, int padded) {
  return simdutf::binary_to_base64(bytes, len, out, options_of(url, padded));
}

extern "C" bool cosmic_simdutf_is_utf8 (const char *s, size_t len) {
  return simdutf::validate_utf8(s, len);
}

extern "C" bool cosmic_simdutf_utf8_count (const char *s, size_t len, size_t *count) {
  if (!simdutf::validate_utf8(s, len)) return false;
  *count = simdutf::count_utf8(s, len);
  return true;
}
