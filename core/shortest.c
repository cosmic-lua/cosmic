/* A float read from its digits, by Wuffs (cosmic_read_double), and the
 * shortest digits of a float (core/shortest.h), by Schubfach: Raffaello
 * Giulietti, "The Schubfach way to render doubles", 2020. A double stands for
 * each number of an interval about it. The largest power of ten that is no
 * longer than the interval has a multiple in it, and ten times that power
 * has one at the most, which is then the shortest. A multiplication by a
 * table's power, for the double and for each end, finds both.
 *
 * Compiled with the vendored libraries (internal/build/vendor_libs.zig),
 * not with the rest of core/, so that LTO joins it to Lua, which calls it
 * too. */

#include "shortest.h"

#include <string.h>

/* Only for the reader of floats in Wuffs' base library, and its table. */
#define WUFFS_IMPLEMENTATION
#define WUFFS_CONFIG__AVOID_CPU_ARCH
#define WUFFS_CONFIG__STATIC_FUNCTIONS
#define WUFFS_CONFIG__MODULES
#define WUFFS_CONFIG__MODULE__BASE__FLOATCONV
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "wuffs-v0.4.c"
#pragma clang diagnostic pop

/* The powers of ten of Wuffs' table, each cut to its first 128 bits, the
 * lower 64 first. */
#define POWER_LEAST (-307)
#define POWER_MOST 288

/* The powers past that table that the smallest doubles need, alike. */
static const uint64_t larger_powers[36][2] = {
  {0xC831FD53C5FF7EAB, 0x83585D8FD9C25DB7}, /* 1e289 */
  {0xBA3E7CA8B77F5E55, 0xA42E74F3D032F525}, /* 1e290 */
  {0x28CE1BD2E55F35EB, 0xCD3A1230C43FB26F}, /* 1e291 */
  {0x7980D163CF5B81B3, 0x80444B5E7AA7CF85}, /* 1e292 */
  {0xD7E105BCC332621F, 0xA0555E361951C366}, /* 1e293 */
  {0x8DD9472BF3FEFAA7, 0xC86AB5C39FA63440}, /* 1e294 */
  {0xB14F98F6F0FEB951, 0xFA856334878FC150}, /* 1e295 */
  {0x6ED1BF9A569F33D3, 0x9C935E00D4B9D8D2}, /* 1e296 */
  {0x0A862F80EC4700C8, 0xC3B8358109E84F07}, /* 1e297 */
  {0xCD27BB612758C0FA, 0xF4A642E14C6262C8}, /* 1e298 */
  {0x8038D51CB897789C, 0x98E7E9CCCFBD7DBD}, /* 1e299 */
  {0xE0470A63E6BD56C3, 0xBF21E44003ACDD2C}, /* 1e300 */
  {0x1858CCFCE06CAC74, 0xEEEA5D5004981478}, /* 1e301 */
  {0x0F37801E0C43EBC8, 0x95527A5202DF0CCB}, /* 1e302 */
  {0xD30560258F54E6BA, 0xBAA718E68396CFFD}, /* 1e303 */
  {0x47C6B82EF32A2069, 0xE950DF20247C83FD}, /* 1e304 */
  {0x4CDC331D57FA5441, 0x91D28B7416CDD27E}, /* 1e305 */
  {0xE0133FE4ADF8E952, 0xB6472E511C81471D}, /* 1e306 */
  {0x58180FDDD97723A6, 0xE3D8F9E563A198E5}, /* 1e307 */
  {0x570F09EAA7EA7648, 0x8E679C2F5E44FF8F}, /* 1e308 */
  {0x2CD2CC6551E513DA, 0xB201833B35D63F73}, /* 1e309 */
  {0xF8077F7EA65E58D1, 0xDE81E40A034BCF4F}, /* 1e310 */
  {0xFB04AFAF27FAF782, 0x8B112E86420F6191}, /* 1e311 */
  {0x79C5DB9AF1F9B563, 0xADD57A27D29339F6}, /* 1e312 */
  {0x18375281AE7822BC, 0xD94AD8B1C7380874}, /* 1e313 */
  {0x8F2293910D0B15B5, 0x87CEC76F1C830548}, /* 1e314 */
  {0xB2EB3875504DDB22, 0xA9C2794AE3A3C69A}, /* 1e315 */
  {0x5FA60692A46151EB, 0xD433179D9C8CB841}, /* 1e316 */
  {0xDBC7C41BA6BCD333, 0x849FEEC281D7F328}, /* 1e317 */
  {0x12B9B522906C0800, 0xA5C7EA73224DEFF3}, /* 1e318 */
  {0xD768226B34870A00, 0xCF39E50FEAE16BEF}, /* 1e319 */
  {0xE6A1158300D46640, 0x81842F29F2CCE375}, /* 1e320 */
  {0x60495AE3C1097FD0, 0xA1E53AF46F801C53}, /* 1e321 */
  {0x385BB19CB14BDFC4, 0xCA5E89B18B602368}, /* 1e322 */
  {0x46729E03DD9ED7B5, 0xFCF62C1DEE382C42}, /* 1e323 */
  {0x6C07A2C26A8346D1, 0x9E19DB92B4E31BA9}, /* 1e324 */
};

/* The high 64 bits of `a` times `b`; the low ones are added to `*low`,
 * with their carry. */
static inline uint64_t multiply_add (uint64_t a, uint64_t b, uint64_t *low) {
  __extension__ typedef unsigned __int128 wide;
  wide product = (wide)a * b + *low;
  *low = (uint64_t)product;
  return (uint64_t)(product >> 64);
}

/* The first 64 bits of `power` times `c`, over 2 to the 128. The last bit is
 * set too if a bit after it is, but for the lowest, which the power's own
 * error reaches. */
static inline uint64_t scale (const uint64_t power[2], uint64_t c) {
  uint64_t low = 0;
  uint64_t middle = multiply_add(power[0], c, &low);
  uint64_t high = multiply_add(power[1], c, &middle);
  return high | (middle > 1);
}

/* The eight digits of `n`, with 0s before them: all at once, in the lanes of
 * one integer, first four and four, then in pairs, then one by one. A
 * lane is divided by a multiplication and a shift. */
static inline void put_eight (char *text, uint32_t n) {
  uint64_t lanes = n / 10000 | (uint64_t)(n % 10000) << 32;
  uint64_t tops = ((lanes * 10486) >> 20) & 0x0000007F0000007F;
  lanes = tops | (lanes - tops * 100) << 16;
  tops = ((lanes * 103) >> 10) & 0x000F000F000F000F;
  lanes = tops | (lanes - tops * 10) << 8;
  lanes |= 0x3030303030303030;
  memcpy(text, &lanes, sizeof lanes); /* every target is little-endian */
}

int cosmic_shortest_digits (double f, char digits[COSMIC_SHORTEST_DIGITS],
                            int *point) {
  uint64_t bits;
  memcpy(&bits, &f, sizeof bits);
  uint64_t fraction = bits & (((uint64_t)1 << 52) - 1);
  int exponent = (int)((bits >> 52) & 0x7FF);
  if (exponent == 0 && fraction == 0) {
    digits[0] = '0';
    *point = 1;
    return 1;
  }
  /* |f| is `whole` times two to the `twos`. */
  uint64_t whole = fraction;
  int twos = -1074;
  if (exponent != 0) {
    whole |= (uint64_t)1 << 52;
    twos = exponent - 1075;
  }

  uint64_t decimal; /* |f| is this times ten to the `tens` */
  int tens;
  if (twos <= 0 && twos >= -52 && (whole & (((uint64_t)1 << -twos) - 1)) == 0) {
    decimal = whole >> -twos;
    tens = 0;
  } else {
    /* The double below a power of two is half as far as the one above. */
    bool near_below = fraction == 0 && exponent > 1;
    /* An end of the interval reads as |f| if `whole` is even. */
    uint64_t outside = whole & 1;
    /* `tens` is the logarithm to ten of the interval's length, rounded
     * down; `shift` lines the product up for `scale`. */
    tens = (twos * 1262611 - (near_below ? 524031 : 0)) >> 22;
    int shift = twos + ((-tens * 1741647) >> 19) + 1;
    uint64_t power[2];
    memcpy(power,
           -tens > POWER_MOST
               ? larger_powers[-tens - POWER_MOST - 1]
               : wuffs_private_impl__powers_of_10[-tens - POWER_LEAST],
           sizeof power);
    /* Rounded up, unless it is whole: five to the 55 has 128 bits. */
    if (-tens < 0 || -tens > 55) power[1] += ++power[0] == 0;

    /* Four times |f| and the two ends, over ten to the `tens`. */
    uint64_t low = scale(power, (4 * whole - 2 + near_below) << shift);
    uint64_t middle = scale(power, (4 * whole) << shift);
    uint64_t high = scale(power, (4 * whole + 2) << shift);
    low += outside;
    high -= outside;

    /* Which way to round is a sum, not a branch: no processor could guess
     * it. */
    decimal = middle / 4;
    uint64_t half = 4 * decimal + 2;
    bool below = low <= 4 * decimal;
    bool above = 4 * decimal + 4 <= high;
    bool nearer = middle > half || (middle == half && (decimal & 1) != 0);
    uint64_t shorter = decimal / 10;
    bool shorter_below = low <= 40 * shorter;
    bool shorter_above = 40 * shorter + 40 <= high;
    decimal += below != above ? above : nearer; /* or the even one */
    if (shorter != 0 && shorter_below != shorter_above) {
      decimal = shorter + shorter_above;
      tens++;
    }
  }

  /* A short number has many 0s at its end here. */
  if (decimal % 100000000 == 0) {
    decimal /= 100000000;
    tens += 8;
  }
  while (decimal % 10 == 0) {
    decimal /= 10;
    tens++;
  }
  if (decimal >= 1000000000000000) { /* 16 or 17 digits */
    char text[2 * COSMIC_SHORTEST_DIGITS] = {0};
    uint64_t rest = decimal / 100000000;
    text[0] = (char)('0' + rest / 100000000);
    put_eight(text + 1, (uint32_t)(rest % 100000000));
    put_eight(text + 9, (uint32_t)(decimal % 100000000));
    int start = text[0] == '0';
    memcpy(digits, text + start, COSMIC_SHORTEST_DIGITS);
    *point = COSMIC_SHORTEST_DIGITS - start + tens;
    return COSMIC_SHORTEST_DIGITS - start;
  }
  int count = 1;
  for (uint64_t past = 10; decimal >= past; past *= 10) count++;
  for (int i = count; i-- > 0; decimal /= 10) {
    digits[i] = (char)('0' + decimal % 10);
  }
  *point = count + tens;
  return count;
}

bool cosmic_read_double (uint64_t whole, int tens, double *f) {
  if (whole == 0) {
    *f = 0;
    return true;
  }
  if (tens < POWER_LEAST || tens > POWER_MOST) return false;
  int64_t bits = wuffs_private_impl__parse_number_f64_eisel_lemire(whole, tens);
  if (bits < 0) return false;
  memcpy(f, &bits, sizeof *f);
  return true;
}
