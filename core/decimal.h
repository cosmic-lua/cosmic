/* The double nearest a number written in decimal or hexadecimal digits, at a
 * cost that a short text cannot make large: libc's strtod takes 5 to 20 us
 * for `1e300` or `5e-324`, which a peer may write by the megabyte. */

#ifndef COSMIC_DECIMAL_H
#define COSMIC_DECIMAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* The powers of ten that a double holds exactly. */
extern const double cosmic_exact_powers[23];

/* Whether `digits` and ten to the `power` are doubles themselves, or that to
 * the `-power` is; then `*f` is their product or quotient, which one
 * operation rounds right. */
static inline bool cosmic_decimal_exact (uint64_t digits, int64_t power, double *f) {
  if (digits > (uint64_t)1 << 53 || power < -22 || power > 22) return false;
  *f = power < 0 ? (double)digits / cosmic_exact_powers[-power] : (double)digits * cosmic_exact_powers[power];
  return true;
}

/* The double nearest `digits` times ten to the `power`: a tie goes to the
 * even one, and what is past the range is an infinity or 0. */
double cosmic_decimal_scaled (uint64_t digits, int64_t power);

/* The double nearest the number whose text is the `n` bytes at `s`: a sign or
 * none, then `0x` and hexadecimal digits, or decimal digits with a point
 * among, before or after them or none, and an exponent or none. The caller
 * has checked that it is one. */
double cosmic_decimal_read (const char *s, size_t n);

#endif
