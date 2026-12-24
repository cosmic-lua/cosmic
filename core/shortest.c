/* The shortest digits of a float, read back from the text yyjson writes of
 * it. Compiled with yyjson (internal/build/vendor_libs.zig), not with the
 * rest of core/, so that LTO joins it to Lua, which calls it too. */

#include "shortest.h"

#include <stdbool.h>

#include "yyjson.h"

int cosmic_shortest_digits (double f, char digits[COSMIC_SHORTEST_DIGITS], int *point) {
  yyjson_val val;
  val.tag = YYJSON_TYPE_NUM | YYJSON_SUBTYPE_REAL;
  val.uni.f64 = f;
  char text[48];
  const char *end = yyjson_write_number(&val, text);
  const char *c = text;
  int count = 0;
  int zeros = 0; /* the 0s since the last digit other than 0 */
  int before = 0; /* digits before the point, or less the 0s after it */
  bool seen_point = false;
  if (*c == '-') c++;
  for (; c < end && *c != 'e'; c++) {
    if (*c == '.') {
      seen_point = true;
    } else if (count == 0 && *c == '0') {
      if (seen_point) before--;
    } else {
      if (!seen_point) before++;
      if (*c == '0') {
        zeros++;
        continue;
      }
      for (; zeros > 0; zeros--) digits[count++] = '0';
      digits[count++] = *c;
    }
  }
  if (count == 0) { /* zero, whose text has no other digit */
    digits[0] = '0';
    *point = 1;
    return 1;
  }
  if (c < end) {
    bool negative = *++c == '-';
    int exponent = 0;
    for (c += negative; c < end; c++) exponent = exponent * 10 + (*c - '0');
    before += negative ? -exponent : exponent;
  }
  *point = before;
  return count;
}
