/* Decimal text to the nearest double (core/decimal.h). Most numbers take one
 * multiplication by a table's power of ten, Wuffs' Eisel-Lemire. What it
 * leaves is settled exactly, by a comparison of whole numbers. */

#include "decimal.h"

#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <string.h>

/* The reader of floats in Wuffs' base library, compiled into this file. */
#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__BASE__FLOATCONV
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "wuffs.h"
#pragma clang diagnostic pop

/* The powers of ten that Eisel-Lemire's table holds. */
#define POWER_LEAST (-307)
#define POWER_MOST 288

/* The most digits of a number that are compared: with one more digit for
 * all after them, they tell it from any point halfway between two doubles,
 * which has 768 at the most. */
#define DIGITS_MOST 800

/* The limbs of the largest number compared: 801 digits, or five to the
 * 1,124 and a double's 54 bits, are 84 at the most. The rest is to spare. */
#define LIMBS_MOST 100

/* A whole number, its lowest 32 bits first; none are at and past `used`. */
struct big {
  int used;
  uint32_t limb[LIMBS_MOST];
};

/* `b` = `b` * `by` + `add`. */
static void big_multiply (struct big *b, uint32_t by, uint32_t add) {
  uint64_t carry = add;
  for (int i = 0; i < b->used; i++) {
    carry += (uint64_t)b->limb[i] * by;
    b->limb[i] = (uint32_t)carry;
    carry >>= 32;
  }
  if (carry != 0 && b->used < LIMBS_MOST) b->limb[b->used++] = (uint32_t)carry;
}

/* Multiplies `b` by five to the `power`. */
static void big_fives (struct big *b, int64_t power) {
  for (; power >= 13; power -= 13) big_multiply(b, 1220703125, 0);
  uint32_t rest = 1;
  while (power-- > 0) rest *= 5;
  big_multiply(b, rest, 0);
}

/* Multiplies `b` by two to the `power`. */
static void big_shift (struct big *b, int64_t power) {
  int limbs = (int)(power / 32);
  if (b->used == 0 || limbs == 0) {
    big_multiply(b, (uint32_t)1 << (power % 32), 0);
    return;
  }
  big_multiply(b, (uint32_t)1 << (power % 32), 0);
  if (limbs > LIMBS_MOST - b->used) limbs = LIMBS_MOST - b->used;
  memmove(b->limb + limbs, b->limb, (size_t)b->used * sizeof b->limb[0]);
  memset(b->limb, 0, (size_t)limbs * sizeof b->limb[0]);
  b->used += limbs;
}

/* Less than, equal to or more than 0, as `a` is to `b`. */
static int big_compare (const struct big *a, const struct big *b) {
  if (a->used != b->used) return a->used < b->used ? -1 : 1;
  for (int i = a->used; i-- > 0;) {
    if (a->limb[i] != b->limb[i]) return a->limb[i] < b->limb[i] ? -1 : 1;
  }
  return 0;
}

/* A number's digits: `count` of them from its first that is not 0, a point
 * among them passed over, as a whole number to be scaled by ten to the
 * `power`. */
struct digits {
  const char *at;
  int64_t count;
  int64_t power;
};

/* How the number `d` compares with the point halfway between `f`, which is
 * finite and not negative, and the next double above it. */
static int compare_halfway (const struct digits *d, double f) {
  uint64_t bits;
  memcpy(&bits, &f, sizeof bits);
  int64_t exponent = (int64_t)(bits >> 52);
  uint64_t whole = bits & (((uint64_t)1 << 52) - 1);
  if (exponent != 0) {
    whole |= (uint64_t)1 << 52;
  } else {
    exponent = 1;
  }
  /* Halfway is `whole` twice and one more, times two to the `twos`. */
  int64_t twos = exponent - 1076;
  whole = whole * 2 + 1;
  struct big half = {2, {(uint32_t)whole, (uint32_t)(whole >> 32)}};
  if (half.limb[1] == 0) half.used = 1;

  struct big number = {0, {0}};
  int64_t power = d->power;
  int64_t taken = d->count;
  if (taken > DIGITS_MOST) {
    taken = DIGITS_MOST;
    power += d->count - DIGITS_MOST;
  }
  uint32_t part = 0;
  uint32_t room = 1;
  const char *s = d->at;
  for (int64_t i = 0; i < taken; s++) {
    if (*s == '.') continue;
    part = part * 10 + (uint32_t)(*s - '0');
    room *= 10;
    i++;
    if (room == 1000000000 || i == taken) {
      big_multiply(&number, room, part);
      part = 0;
      room = 1;
    }
  }
  if (d->count > DIGITS_MOST) {
    /* The last digit of any number is not 0, so some are lost. */
    big_multiply(&number, 10, 1);
    power--;
  }

  /* Each side takes the factors that leave the other whole. */
  if (power >= 0) {
    big_fives(&number, power);
  } else {
    big_fives(&half, -power);
  }
  twos -= power;
  if (twos >= 0) {
    big_shift(&half, twos);
  } else {
    big_shift(&number, -twos);
  }
  return big_compare(&number, &half);
}

/* The double nearest `d`, from `f`, one near it. */
static double settle (const struct digits *d, double f) {
  if (!(f <= DBL_MAX)) f = DBL_MAX;
  /* Down while the number is under the point halfway below `f`, or on it
   * with `f` odd; then up in the same way. */
  while (f > 0) {
    double below = nextafter(f, 0);
    int order = compare_halfway(d, below);
    uint64_t bits;
    memcpy(&bits, &f, sizeof bits);
    if (order > 0 || (order == 0 && (bits & 1) == 0)) break;
    f = below;
  }
  while (f <= DBL_MAX) {
    int order = compare_halfway(d, f);
    uint64_t bits;
    memcpy(&bits, &f, sizeof bits);
    if (order < 0 || (order == 0 && (bits & 1) == 0)) break;
    f = nextafter(f, HUGE_VAL);
  }
  return f;
}

const double cosmic_exact_powers[23] = {
  1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
  1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

/* The double nearest `digits`, which is not 0, times ten to the `power`, as
 * cosmic_decimal_exact does or by Eisel-Lemire; or false where neither
 * says. */
static bool scaled (uint64_t digits, int64_t power, double *f) {
  if (cosmic_decimal_exact(digits, power, f)) return true;
  if (power < POWER_LEAST || power > POWER_MOST) return false;
  int64_t bits = wuffs_private_impl__parse_number_f64_eisel_lemire(digits, (int32_t)power);
  if (bits < 0) return false;
  memcpy(f, &bits, sizeof bits);
  return true;
}

/* A double within a few of `digits` times ten to the `power`, which is
 * neither past the range nor far below it. */
static double near (uint64_t digits, int64_t power) {
  int64_t held = power < POWER_LEAST ? POWER_LEAST : power > POWER_MOST ? POWER_MOST : power;
  return (double)digits * pow(10, (double)held) * pow(10, (double)(power - held));
}

/* As [`cosmic_decimal_read`], for `d`, which has a digit that is not 0. */
static double read_digits (const struct digits *d) {
  /* The first 19 digits, which fit, and what they are scaled by. */
  uint64_t first = 0;
  int64_t taken = 0;
  for (const char *s = d->at; taken < d->count && taken < 19; s++) {
    if (*s == '.') continue;
    first = first * 10 + (uint64_t)(*s - '0');
    taken++;
  }
  int64_t power = d->power + (d->count - taken);
  /* The number is at least 10^(power + taken - 1), and less than ten times
   * that; the least double is 4.9e-324. */
  if (power + taken > 309) return HUGE_VAL;
  if (power + taken < -323) return 0;
  while (power > POWER_MOST && first <= UINT64_MAX / 10 && taken == d->count) {
    first *= 10;
    power--;
  }
  double f, above;
  if (scaled(first, power, &f)) {
    /* The digits past the first 19 are nothing, or less than one. */
    if (taken == d->count || (scaled(first + 1, power, &above) && f >= above)) return f;
  }
  return settle(d, near(first, power));
}

double cosmic_decimal_scaled (uint64_t digits, int64_t power) {
  double f;
  if (digits == 0) return 0;
  if (scaled(digits, power, &f)) return f;
  char text[20];
  int at = (int)sizeof text;
  /* read_digits drops no zero that ends the digits. */
  for (; digits % 10 == 0; digits /= 10) power++;
  for (; digits != 0; digits /= 10) text[--at] = (char)('0' + digits % 10);
  struct digits d = {text + at, (int64_t)sizeof text - at, power};
  return read_digits(&d);
}

/* The double nearest the `n` hexadecimal digits at `s`. */
static double read_hex (const char *s, size_t n) {
  /* The highest 64 bits or fewer, the lowest of them set where a bit below
   * them is, which is enough to round by. */
  uint64_t high = 0;
  int64_t below = 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    uint64_t digit = c <= '9' ? (uint64_t)(c - '0') : (uint64_t)((c | 0x20) - 'a' + 10);
    if (high >> 60 == 0) {
      high = high << 4 | digit;
    } else {
      if (digit != 0) high |= 1;
      below += 4;
    }
  }
  return ldexp((double)high, below > 4096 ? 4096 : (int)below);
}

double cosmic_decimal_read (const char *s, size_t n) {
  const char *end = s + n;
  bool negative = n > 0 && *s == '-';
  if (n > 0 && (*s == '-' || *s == '+')) s++;
  double f = 0;
  if (end - s > 2 && s[0] == '0' && (s[1] | 0x20) == 'x') {
    f = read_hex(s + 2, (size_t)(end - s - 2));
    return negative ? -f : f;
  }
  struct digits d = {NULL, 0, 0};
  /* `count` runs to the last digit that is not 0; `zeros` are after it. */
  int64_t zeros = 0;
  bool fraction = false;
  for (; s < end && (*s == '.' || (*s >= '0' && *s <= '9')); s++) {
    if (*s == '.') {
      fraction = true;
      continue;
    }
    if (fraction) d.power--;
    if (*s != '0') {
      if (d.at == NULL) d.at = s;
      d.count += zeros + 1;
      zeros = 0;
    } else if (d.at != NULL) {
      zeros++;
    }
  }
  d.power += zeros;
  if (d.at == NULL) return negative ? -0.0 : 0.0;
  if (s < end) {
    /* Past the `e`. */
    s++;
    bool down = s < end && *s == '-';
    if (s < end && (*s == '-' || *s == '+')) s++;
    int64_t exponent = 0;
    for (; s < end; s++) {
      /* More is past any text's digits. */
      if (exponent < INT64_C(1000000000000000)) exponent = exponent * 10 + (*s - '0');
    }
    d.power += down ? -exponent : exponent;
  }
  f = read_digits(&d);
  return negative ? -f : f;
}
