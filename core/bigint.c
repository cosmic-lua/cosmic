/* AWS-LC's internal header names pthread_rwlock_t, which -std=c11
 * hides without POSIX.1-2008; Darwin then hides its own extensions. */
#define _POSIX_C_SOURCE 200809L
#define _DARWIN_C_SOURCE

/* The numbers are AWS-LC's BIGNUM, the bignum its RSA and ECC use.
 *
 * Two halves of the library are called. The functions that take a time
 * depending on their operands' values, and powmod, use its public API
 * (openssl/bn.h). The ones that are constant in time also call the
 * library's own functions for that, which its public headers do not
 * declare: crypto/fipsmodule/bn/internal.h, a header of its sources that
 * build.zig puts on the core's include path, declares them, and the
 * library's RSA calls them on secrets. This file calls only those the
 * header documents as treating their operands' values as secret:
 * bn_div_consttime, bn_mod_add_consttime, bn_mod_sub_consttime,
 * bn_mul_consttime and bn_uadd_consttime, and BN_mod_exp_mont_consttime,
 * which openssl/bn.h documents so and which uses every limb of its
 * exponent and not the exponent's bits. With them it calls
 * BN_mod_mul_montgomery (and BN_to_montgomery, which is that
 * multiplication by a number the modulus fixes) on operands as wide as
 * the modulus: no header says that it is constant in time, but its code
 * branches only on widths, and the library's exponentiation for a secret
 * exponent calls it on secrets. A BIGNUM keeps a width in
 * limbs apart from its value: BN_bin2bn sets it from the count of bytes
 * read, and each of those functions sets its result's from its operands'
 * widths. BN_bn2bin_padded writes a number at a fixed width, and checks
 * that it fits by reading every byte above it once. No branch, index or
 * loop bound in that half of this file reads an operand's value: each is
 * fixed by a length or by the modulus, which is public. */
#include "bigint.h"

#include <stdbool.h>
#include <string.h>

#include <openssl/bn.h>
#include <openssl/err.h>

#include "crypto.h"

/* The header is one of the library's sources, held to the library's
 * warnings and not the core's. */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wundef"
#pragma GCC diagnostic ignored "-Wsign-conversion"
#pragma GCC diagnostic ignored "-Wconversion"
#pragma GCC diagnostic ignored "-Wcast-qual"
#pragma GCC diagnostic ignored "-Wcast-align"
#pragma GCC diagnostic ignored "-Wshadow"
#pragma GCC diagnostic ignored "-Wunused-parameter"
#include "crypto/fipsmodule/bn/internal.h"
#pragma GCC diagnostic pop

#include "fail.h"
#include "guard.h"
#include "lauxlib.h"
#include "memory.h"

/* The most bytes of a modulus or an exponent: 8192 bits, well under the
 * 65536 bits AWS-LC's Montgomery arithmetic takes of a modulus. */
#define MODULUS_MAX 1024

/* The most bytes of any other operand: a product of two numbers below a
 * modulus still fits, so it can be reduced. */
#define OPERAND_MAX (2 * MODULUS_MAX)

enum { numbers_held = 4 };

/* Every number one call works with, and the library's scratch for it.
 * An operand of argument `n` is `value[n - 1]`, and the result is the
 * last. `mont` is the setup of Montgomery's multiplication, for a call
 * that makes one. */
struct numbers {
  BIGNUM *value[numbers_held];
  BN_CTX *ctx;
  BN_MONT_CTX *mont;
};

/* Frees the numbers, their limbs wiped first: a limb may hold a secret.
 * (The library wipes every block it frees, the scratch's too.) */
static void release_numbers (void *resource) {
  struct numbers *numbers = resource;
  for (int i = 0; i < numbers_held; i++) BN_clear_free(numbers->value[i]);
  BN_MONT_CTX_free(numbers->mont);
  BN_CTX_free(numbers->ctx);
  cosmic_free(numbers);
}

/* Pushes a guard holding a call's numbers, each zero, and their scratch:
 * they are released when the call returns or raises. */
static struct numbers *push_numbers (lua_State *L) {
  struct cosmic_guard *guard = cosmic_guard_push(L, release_numbers);
  struct numbers *numbers = cosmic_calloc(1, sizeof *numbers);
  if (numbers == NULL) {
    luaL_error(L, "not enough memory");
    abort(); /* luaL_error never returns */
  }
  guard->resource = numbers;
  /* An entry another module left must not name this call's failure. */
  ERR_clear_error();
  for (int i = 0; i < numbers_held; i++) {
    numbers->value[i] = BN_new();
    if (numbers->value[i] == NULL) luaL_error(L, "not enough memory");
  }
  numbers->ctx = BN_CTX_new();
  if (numbers->ctx == NULL) luaL_error(L, "not enough memory");
  return numbers;
}

/* Raises unless `ok`, the library's answer, is success. The arguments
 * are checked before the library sees them, so what is left is memory.
 * The queue is emptied when each call starts and after a failure. */
static void succeed (lua_State *L, int ok) {
  if (ok) return;
  bool no_memory;
  uint32_t error = cosmic_aws_drain(&no_memory);
  if (no_memory) luaL_error(L, "not enough memory");
  char text[160];
  ERR_error_string_n(error, text, sizeof text);
  luaL_error(L, "bigint: the library failed: %s", text);
}

/* The bytes of argument `arg`, a string of at most `most` bytes, and
 * their count in `len`. A Lua number is refused rather than read as its
 * decimal digits. The bytes are the argument's own: it stays on the
 * stack for the call. */
static const unsigned char *check_number (lua_State *L, int arg, size_t most,
                                          size_t *len) {
  luaL_checktype(L, arg, LUA_TSTRING);
  const unsigned char *bytes = (const unsigned char *)lua_tolstring(L, arg, len);
  if (*len > most) {
    luaL_argerror(L, arg, lua_pushfstring(L, "the number is longer than %d bytes",
                                          (int)most));
  }
  return bytes;
}

/* Reads `len` bytes at `bytes` into `number`, as wide in limbs as the
 * count of bytes needs, whatever their value. */
static BIGNUM *read_bytes (lua_State *L, BIGNUM *number,
                           const unsigned char *bytes, size_t len) {
  succeed(L, BN_bin2bn(bytes, len, number) != NULL);
  return number;
}

/* Reads argument `arg`, a string of at most `most` bytes, as a number. */
static BIGNUM *read_number (lua_State *L, struct numbers *numbers, int arg,
                            size_t most) {
  size_t len;
  const unsigned char *bytes = check_number(L, arg, most, &len);
  return read_bytes(L, numbers->value[arg - 1], bytes, len);
}

/* Pushes `number` as exactly `width` big-endian bytes. The number fits. */
static int push_fixed (lua_State *L, const BIGNUM *number, size_t width) {
  luaL_Buffer buffer;
  unsigned char *out = (unsigned char *)luaL_buffinitsize(L, &buffer, width);
  int ok = BN_bn2bin_padded(out, width, number);
  luaL_pushresultsize(&buffer, width);
  succeed(L, ok);
  return 1;
}

/* Pushes `number` as its shortest big-endian bytes, one zero byte for
 * zero. */
static int push_number (lua_State *L, const BIGNUM *number) {
  size_t size = BN_num_bytes(number);
  return push_fixed(L, number, size == 0 ? 1 : size);
}

/* A public modulus: its bytes past the leading zero ones, how many
 * there are, and the width a result modulo it is written at, which is
 * the argument's own length. */
struct modulus {
  const unsigned char *bytes;
  size_t len;
  size_t width;
};

/* Reads argument `arg` as a modulus, into its number. Raises on zero,
 * and on an even one where `odd`. Its leading zero bytes are skipped by
 * their value, since a modulus is public, so the number is as wide in
 * limbs as its value needs: the width Montgomery's multiplication works
 * at. */
static struct modulus read_modulus (lua_State *L, struct numbers *numbers,
                                    int arg, bool odd) {
  struct modulus modulus;
  modulus.bytes = check_number(L, arg, MODULUS_MAX, &modulus.width);
  modulus.len = modulus.width;
  while (modulus.len > 0 && modulus.bytes[0] == 0) {
    modulus.bytes++;
    modulus.len--;
  }
  luaL_argcheck(L, modulus.len > 0, arg, "the modulus is zero");
  luaL_argcheck(L, !odd || (modulus.bytes[modulus.len - 1] & 1) == 1, arg,
                "the modulus is even");
  read_bytes(L, numbers->value[arg - 1], modulus.bytes, modulus.len);
  return modulus;
}

/* powmod(base, exponent, modulus): base^exponent mod modulus, for an odd
 * modulus. BN_mod_exp_mont_consttime is the library's exponentiation for
 * a secret exponent, constant in time in the exponent's value: it walks
 * every limb the exponent's bytes fill. It takes a base below the
 * modulus and no wider than it in limbs, so the base is reduced first,
 * and it sets the result to 1 for an exponent of no limbs unless the
 * modulus is 1. */
static int bigint_powmod (lua_State *L) {
  lua_settop(L, 3);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *base = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *exponent = read_number(L, numbers, 2, MODULUS_MAX);
  BIGNUM *modulus = numbers->value[2];
  read_modulus(L, numbers, 3, true);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_nnmod(base, base, modulus, numbers->ctx));
  succeed(L, BN_mod_exp_mont_consttime(result, base, exponent, modulus,
                                       numbers->ctx, NULL));
  return push_number(L, result);
}

static int bigint_mul (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *a = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *b = read_number(L, numbers, 2, OPERAND_MAX);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_mul(result, a, b, numbers->ctx));
  return push_number(L, result);
}

static int bigint_add (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *a = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *b = read_number(L, numbers, 2, OPERAND_MAX);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_add(result, a, b));
  return push_number(L, result);
}

/* sub(a, b): a - b, or nil and a Failure when b is the larger: no byte
 * string here is a negative number. */
static int bigint_sub (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *a = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *b = read_number(L, numbers, 2, OPERAND_MAX);
  BIGNUM *result = numbers->value[numbers_held - 1];
  if (BN_cmp(a, b) < 0) return cosmic_failure(L, "bigint: the difference is negative");
  succeed(L, BN_sub(result, a, b));
  return push_number(L, result);
}

static int bigint_mod (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *a = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *modulus = numbers->value[1];
  read_modulus(L, numbers, 2, false);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_nnmod(result, a, modulus, numbers->ctx));
  return push_number(L, result);
}

static int bigint_compare (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  BIGNUM *a = read_number(L, numbers, 1, OPERAND_MAX);
  BIGNUM *b = read_number(L, numbers, 2, OPERAND_MAX);
  int order = BN_cmp(a, b);
  lua_pushinteger(L, (order > 0) - (order < 0));
  return 1;
}

/* Reads argument `arg` and reduces it modulo `modulus`, in its own
 * number, which is then as wide as the modulus. bn_div_consttime is
 * long division a bit at a time: the work is fixed by the argument's
 * length and the modulus. The modulus's count of bits is public, and
 * lets the division take its leading limbs at once. */
static BIGNUM *reduce (lua_State *L, struct numbers *numbers, int arg,
                       const BIGNUM *modulus) {
  BIGNUM *number = read_number(L, numbers, arg, OPERAND_MAX);
  succeed(L, bn_div_consttime(NULL, number, number, modulus,
                              BN_num_bits(modulus), numbers->ctx));
  return number;
}

/* secret_mod(a, modulus): a mod modulus, as wide as the modulus. */
static int bigint_reduce (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  struct modulus m = read_modulus(L, numbers, 2, false);
  return push_fixed(L, reduce(L, numbers, 1, numbers->value[1]), m.width);
}

/* secret_addmod(a, b, modulus): (a + b) mod modulus, as wide as the
 * modulus. bn_mod_add_consttime adds the two reduced operands and
 * subtracts the modulus, and chooses by a mask. */
static int bigint_addmod (lua_State *L) {
  lua_settop(L, 3);
  struct numbers *numbers = push_numbers(L);
  struct modulus m = read_modulus(L, numbers, 3, false);
  BIGNUM *modulus = numbers->value[2];
  BIGNUM *a = reduce(L, numbers, 1, modulus);
  BIGNUM *b = reduce(L, numbers, 2, modulus);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, bn_mod_add_consttime(result, a, b, modulus, numbers->ctx));
  return push_fixed(L, result, m.width);
}

/* secret_submod(a, b, modulus): (a - b) mod modulus, as wide as the
 * modulus. bn_mod_sub_consttime subtracts the two reduced operands and
 * adds the modulus, and chooses by a mask. */
static int bigint_submod (lua_State *L) {
  lua_settop(L, 3);
  struct numbers *numbers = push_numbers(L);
  struct modulus m = read_modulus(L, numbers, 3, false);
  BIGNUM *modulus = numbers->value[2];
  BIGNUM *a = reduce(L, numbers, 1, modulus);
  BIGNUM *b = reduce(L, numbers, 2, modulus);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, bn_mod_sub_consttime(result, a, b, modulus, numbers->ctx));
  return push_fixed(L, result, m.width);
}

/* secret_mulmod(a, b, modulus): (a * b) mod modulus, for an odd modulus,
 * as wide as the modulus. Montgomery's multiplication writes its
 * factors' product over R, so the first factor is put in Montgomery's
 * form, times R, first. Its setup reads the modulus alone. */
static int bigint_mulmod (lua_State *L) {
  lua_settop(L, 3);
  struct numbers *numbers = push_numbers(L);
  struct modulus m = read_modulus(L, numbers, 3, true);
  BIGNUM *modulus = numbers->value[2];
  numbers->mont = BN_MONT_CTX_new_for_modulus(modulus, numbers->ctx);
  succeed(L, numbers->mont != NULL);
  BIGNUM *a = reduce(L, numbers, 1, modulus);
  BIGNUM *b = reduce(L, numbers, 2, modulus);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_to_montgomery(a, a, numbers->mont, numbers->ctx));
  succeed(L, BN_mod_mul_montgomery(result, a, b, numbers->mont, numbers->ctx));
  return push_fixed(L, result, m.width);
}

/* secret_powmod(base, exponent, modulus): base^exponent mod modulus, for
 * an odd modulus, as wide as the modulus. The base is reduced, and
 * BN_mod_exp_mont_consttime, the library's exponentiation for a secret
 * exponent, does the rest: it is constant in time in the base and the
 * exponent, and walks every limb the exponent's bytes fill. */
static int bigint_expmod (lua_State *L) {
  lua_settop(L, 3);
  struct numbers *numbers = push_numbers(L);
  struct modulus m = read_modulus(L, numbers, 3, true);
  BIGNUM *modulus = numbers->value[2];
  BIGNUM *exponent = read_number(L, numbers, 2, MODULUS_MAX);
  BIGNUM *base = reduce(L, numbers, 1, modulus);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, BN_mod_exp_mont_consttime(result, base, exponent, modulus,
                                       numbers->ctx, NULL));
  return push_fixed(L, result, m.width);
}

/* secret_mul(a, b): a * b in exactly as many bytes as a and b have
 * together. */
static int bigint_product (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  size_t a_len, b_len;
  const unsigned char *a_bytes = check_number(L, 1, OPERAND_MAX, &a_len);
  const unsigned char *b_bytes = check_number(L, 2, OPERAND_MAX, &b_len);
  BIGNUM *a = read_bytes(L, numbers->value[0], a_bytes, a_len);
  BIGNUM *b = read_bytes(L, numbers->value[1], b_bytes, b_len);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, bn_mul_consttime(result, a, b, numbers->ctx));
  return push_fixed(L, result, a_len + b_len);
}

/* secret_add(a, b): a + b in exactly one byte more than the longer of a
 * and b has, which no carry leaves. */
static int bigint_sum (lua_State *L) {
  lua_settop(L, 2);
  struct numbers *numbers = push_numbers(L);
  size_t a_len, b_len;
  const unsigned char *a_bytes = check_number(L, 1, OPERAND_MAX, &a_len);
  const unsigned char *b_bytes = check_number(L, 2, OPERAND_MAX, &b_len);
  BIGNUM *a = read_bytes(L, numbers->value[0], a_bytes, a_len);
  BIGNUM *b = read_bytes(L, numbers->value[1], b_bytes, b_len);
  BIGNUM *result = numbers->value[numbers_held - 1];
  succeed(L, bn_uadd_consttime(result, a, b));
  return push_fixed(L, result, (a_len > b_len ? a_len : b_len) + 1);
}

/* wrapping_add, wrapping_sub and wrapping_mul: of two Lua integers, by
 * unsigned arithmetic, which wraps. */
static int integer_add (lua_State *L) {
  lua_pushinteger(L, luaL_intop(+, luaL_checkinteger(L, 1), luaL_checkinteger(L, 2)));
  return 1;
}

static int integer_sub (lua_State *L) {
  lua_pushinteger(L, luaL_intop(-, luaL_checkinteger(L, 1), luaL_checkinteger(L, 2)));
  return 1;
}

static int integer_mul (lua_State *L) {
  lua_pushinteger(L, luaL_intop(*, luaL_checkinteger(L, 1), luaL_checkinteger(L, 2)));
  return 1;
}

static const luaL_Reg module[] = {
  {"powmod", bigint_powmod},
  {"mul", bigint_mul},
  {"add", bigint_add},
  {"sub", bigint_sub},
  {"mod", bigint_mod},
  {"compare", bigint_compare},
  {"secret_mod", bigint_reduce},
  {"secret_addmod", bigint_addmod},
  {"secret_submod", bigint_submod},
  {"secret_mulmod", bigint_mulmod},
  {"secret_powmod", bigint_expmod},
  {"secret_mul", bigint_product},
  {"secret_add", bigint_sum},
  {"wrapping_add", integer_add},
  {"wrapping_sub", integer_sub},
  {"wrapping_mul", integer_mul},
  {NULL, NULL},
};

int cosmic_open_bigint (lua_State *L) {
  luaL_newlib(L, module);
  lua_pushinteger(L, OPERAND_MAX);
  lua_setfield(L, -2, "operand_max");
  lua_pushinteger(L, MODULUS_MAX);
  lua_setfield(L, -2, "modulus_max");
  return 1;
}
