#include "vector.h"

#include <float.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#include "fail.h"
#include "guard.h"
#include "meta.h"
#include "lauxlib.h"
#include "process.h"
#include "vector_corpus.h"
#include "vector_kernels.h"
#include "vector_value.h"

#if defined(__x86_64__)
#include <cpuid.h>
#include <immintrin.h>
#define INT8_VNNI 1
#endif

/* The int8 dot product of a row and the query. `biased` is the query's
 * codes plus 128, as unsigned bytes, and `sum` the sum of the row's codes:
 * VNNI multiplies an unsigned operand by a signed one, and
 * sum(row * query) = sum(row * (query + 128)) - 128 * sum(row).
 *
 * The integer sums are exact, so every kernel returns the same, whatever
 * order it sums in. They cannot overflow 32 bits: 16000 * 127 * 127 <
 * 2^31, and with the query biased by 128, below 16000 * 255 * 127. The
 * correction is unsigned arithmetic, which wraps: a `sum` that is not the
 * sum of the row's codes (a block made by hand lies about it) scores that
 * row wrongly, and by a kernel's own measure, but is not undefined. */
typedef int32_t (*dot_i8_fn) (const int8_t *row, int32_t sum, const int8_t *codes,
                              const uint8_t *biased, size_t n);

/* TODO: once a caller runs int8 corpora on x86-64 hosts without VNNI: the
 * compiler makes this loop 128-bit `vpmaddwd`s, and a 256-bit loop of
 * intrinsics measured about 20% faster at 768 dimensions in cache (130
 * against 156 ns a row). Write that loop under `__AVX2__`. */
static int32_t dot_i8_generic (const int8_t *row, int32_t sum, const int8_t *codes,
                               const uint8_t *biased, size_t n) {
  (void)sum;
  (void)biased;
  int32_t total = 0;
  for (size_t i = 0; i < n; i++) total += (int32_t)row[i] * (int32_t)codes[i];
  return total;
}

#ifdef INT8_VNNI
/* VNNI multiplies 32 unsigned bytes by 32 signed ones and adds each four
 * products into a 32-bit lane in one instruction. It comes in two
 * encodings of the same operation: AVX-512 VNNI with the 256-bit forms of
 * AVX-512 VL (Skylake-SP and Cascade Lake servers onward), and AVX-VNNI
 * (Alder Lake and Sapphire Rapids onward). The 512-bit form scans no
 * faster: the scan is bound by memory. */
__attribute__((target("avx512f,avx512vl,avx512vnni")))
static int32_t dot_i8_avx512_vnni (const int8_t *row, int32_t sum, const int8_t *codes,
                                   const uint8_t *biased, size_t n) {
  (void)codes;
  __m256i first = _mm256_setzero_si256(), second = _mm256_setzero_si256();
  size_t i = 0;
  for (; i + 64 <= n; i += 64) {
    first = _mm256_dpbusd_epi32(first,
        _mm256_loadu_si256((const __m256i *)(const void *)(biased + i)),
        _mm256_loadu_si256((const __m256i *)(const void *)(row + i)));
    second = _mm256_dpbusd_epi32(second,
        _mm256_loadu_si256((const __m256i *)(const void *)(biased + i + 32)),
        _mm256_loadu_si256((const __m256i *)(const void *)(row + i + 32)));
  }
  int32_t lanes[8];
  _mm256_storeu_si256((__m256i *)(void *)lanes, _mm256_add_epi32(first, second));
  int32_t total = ((lanes[0] + lanes[1]) + (lanes[2] + lanes[3]))
                  + ((lanes[4] + lanes[5]) + (lanes[6] + lanes[7]));
  for (; i < n; i++) total += (int32_t)row[i] * (int32_t)biased[i];
  return (int32_t)((uint32_t)total - 128u * (uint32_t)sum);
}

__attribute__((target("avx2,avxvnni")))
static int32_t dot_i8_avx_vnni (const int8_t *row, int32_t sum, const int8_t *codes,
                                const uint8_t *biased, size_t n) {
  (void)codes;
  __m256i first = _mm256_setzero_si256(), second = _mm256_setzero_si256();
  size_t i = 0;
  for (; i + 64 <= n; i += 64) {
    first = _mm256_dpbusd_avx_epi32(first,
        _mm256_loadu_si256((const __m256i *)(const void *)(biased + i)),
        _mm256_loadu_si256((const __m256i *)(const void *)(row + i)));
    second = _mm256_dpbusd_avx_epi32(second,
        _mm256_loadu_si256((const __m256i *)(const void *)(biased + i + 32)),
        _mm256_loadu_si256((const __m256i *)(const void *)(row + i + 32)));
  }
  int32_t lanes[8];
  _mm256_storeu_si256((__m256i *)(void *)lanes, _mm256_add_epi32(first, second));
  int32_t total = ((lanes[0] + lanes[1]) + (lanes[2] + lanes[3]))
                  + ((lanes[4] + lanes[5]) + (lanes[6] + lanes[7]));
  for (; i < n; i++) total += (int32_t)row[i] * (int32_t)biased[i];
  return (int32_t)((uint32_t)total - 128u * (uint32_t)sum);
}

/* The register state the operating system saves (xgetbv's XCR0), or 0
 * when it does not say. A CPU feature is usable only if its registers
 * are saved. */
static unsigned saved_state (void) {
  unsigned a, b, c, d;
  if (!__get_cpuid(1, &a, &b, &c, &d) || (c & (1u << 27)) == 0) return 0;
  unsigned low, high;
  __asm__ volatile ("xgetbv" : "=a"(low), "=d"(high) : "c"(0));
  return low;
}

/* AVX-512 F and VL (leaf 7's ebx bits 16, 31) and VNNI (ecx bit 11),
 * with the opmask and vector state saved (XCR0 bits 1, 2, 5, 6, 7). */
static bool has_avx512_vnni (void) {
  unsigned a, b, c, d;
  if ((saved_state() & 0xE6u) != 0xE6u || !__get_cpuid_count(7, 0, &a, &b, &c, &d)) return false;
  const unsigned need = (1u << 16) | (1u << 31);
  return (b & need) == need && (c & (1u << 11)) != 0;
}

/* AVX-VNNI (leaf 7 subleaf 1's eax bit 4), with the 256-bit state saved
 * (XCR0 bits 1, 2). The core is built for x86-64-v3, so it has AVX2. */
static bool has_avx_vnni (void) {
  unsigned a, b, c, d;
  return (saved_state() & 0x6u) == 0x6u && __get_cpuid_count(7, 1, &a, &b, &c, &d)
         && (a & (1u << 4)) != 0;
}
#endif

/* The int8 kernel in use, chosen once when the module opens and changed
 * only by [`vector_kernel`] (the tests'). */
static dot_i8_fn dot_i8_kernel = dot_i8_generic;
static const char *dot_i8_name = "generic";

/* The Lua side: [`internal.cosmic.vector`]. A corpus is a userdata
 * holding its vectors in one buffer, with the id of each and, once a
 * search asks for a binary first pass, a bit vector of each.
 *
 * Every buffer is a userdata of its own, held in one of the corpus's
 * user values, so Lua's allocator owns each byte: the collector counts
 * them (a corpus of a million vectors is not a 100-byte object to it),
 * the checked core refuses them like any Lua allocation, and nothing is
 * left on the C heap for a __gc to release. A buffer never moves while
 * the corpus holds it, so the pointers below stay valid across a Lua
 * call that has the corpus on the stack and does not add to it. Growing allocates the bigger
 * buffer, copies, and only then swaps it in: a refusal raises with the
 * corpus as it was. */

#define CORPUS_TYPE "cosmic.vector.corpus"

/* The user value each buffer is held in. */
enum { SLOT_DATA = 1, SLOT_INVERSE, SLOT_IDS, SLOT_BITS, SLOT_CODES, SLOTS = SLOT_CODES };

/* What a caller calls each storage and metric, by its number, and what a
 * name that is none of them is refused with. */
const char *const cosmic_vector_storage_names[] = {[F32] = "f32", [F16] = "f16", [INT8] = "int8"};
const char *const cosmic_vector_metric_names[] = {
  [INNER_PRODUCT] = "inner_product", [COSINE] = "cosine", [L2] = "l2",
};
const char cosmic_vector_not_a_storage[] = "a storage is f32, f16 or int8";
const char cosmic_vector_not_a_metric[] = "a metric is inner_product, cosine or l2";

/* The storage `name` spells, or false; NULL spells none. */
bool cosmic_vector_storage_named (const char *name, enum storage *storage) {
  for (int i = F32; name != NULL && i <= INT8; i++) {
    if (strcmp(name, cosmic_vector_storage_names[i]) == 0) {
      *storage = (enum storage)i;
      return true;
    }
  }
  return false;
}

/* The metric `name` spells, or false; NULL spells none. */
bool cosmic_vector_metric_named (const char *name, enum metric *metric) {
  for (int i = INNER_PRODUCT; name != NULL && i <= L2; i++) {
    if (strcmp(name, cosmic_vector_metric_names[i]) == 0) {
      *metric = (enum metric)i;
      return true;
    }
  }
  return false;
}

/* Whether a guard of cosmic.signal has caught SIGHUP, SIGINT or
 * SIGTERM. It does not take the signal: the guard's holder still sees
 * it. The long calls
 * below ask every few hundred rows and, when it is so, stop and return
 * `nil, "interrupted"` ([`interrupted`]) as http and socket do. What they
 * hold is Lua's own, so stopping leaves nothing to release, and the
 * corpus is left as it was: search and kmeans never change the corpus,
 * and [`ensure_bits`] publishes the bit vectors only after its loop
 * ends. */
static bool check_interrupt (void) {
  return cosmic_signal_caught();
}

/* What a long call that stopped for a signal returns: `nil, "interrupted"`. */
static int interrupted (lua_State *L) {
  return cosmic_refused(L, "interrupted");
}

struct corpus *cosmic_vector_corpus (lua_State *L, int arg) {
  return luaL_checkudata(L, arg, CORPUS_TYPE);
}

/* How often a row loop asks: a power of two minus one, to mask a row
 * number with: a signal is seen within that many rows' work, which is
 * milliseconds at thousands of dimensions. */
#define CHECK_EVERY 255u

/* Reads argument `arg` as a vector of `dims` floats into a freshly
 * pushed, aligned userdata; raises on another length or a number that
 * is not finite. */
static float *check_floats (lua_State *L, int arg, size_t dims) {
  size_t len;
  const char *s = luaL_checklstring(L, arg, &len);
  luaL_argcheck(L, len == dims * sizeof(float), arg,
                "the vector's length is not the corpus's dimensions");
  float *out = lua_newuserdatauv(L, len + sizeof(float), 0);
  memcpy(out, s, len);
  luaL_argcheck(L, all_finite(out, dims), arg, "a vector holds finite numbers");
  return out;
}

/* The length of a vector, its squares summed in double as the SQL
 * functions do: in float the squares of small numbers underflow to a
 * length of zero and of large ones overflow. */
static double length_of (const float *v, size_t n) {
  double squares = 0.0;
  for (size_t i = 0; i < n; i++) squares += (double)v[i] * (double)v[i];
  return sqrt(squares);
}

/* Quantizes `v` to int8 codes with one scale: the largest magnitude over
 * 127, each code the value over the scale rounded to nearest (ties to
 * even). Returns the scale and sets the sum of the squares of the codes
 * and the sum of the codes.
 * A vector whose scale is below a normal float's has no direction worth
 * keeping and becomes all zero codes, as the f32 corpus treats a length
 * it cannot invert. */
static float quantize_i8 (const float *v, size_t n, int8_t *codes, uint32_t *sumsq,
                          int32_t *sum) {
  float largest = 0.0f;
  for (size_t i = 0; i < n; i++) {
    float magnitude = fabsf(v[i]);
    if (magnitude > largest) largest = magnitude;
  }
  float scale = largest / 127.0f;
  if (!(scale >= FLT_MIN)) {
    memset(codes, 0, n);
    *sumsq = 0;
    *sum = 0;
    return 0.0f;
  }
  uint32_t squares = 0;
  int32_t total = 0;
  for (size_t i = 0; i < n; i++) {
    float r = rintf(v[i] / scale);
    int code = (int)(r > 127.0f ? 127.0f : r < -127.0f ? -127.0f : r);
    codes[i] = (int8_t)code;
    squares += (uint32_t)(code * code);
    total += code;
  }
  *sumsq = squares;
  *sum = total;
  return scale;
}

static int vector_corpus (lua_State *L) {
  lua_Integer dims = luaL_checkinteger(L, 1);
  luaL_argcheck(L, dims >= 1 && dims <= MAX_DIMS, 1,
                "dimensions are from 1 to 16000");
  enum storage storage = F32;
  luaL_argcheck(L, cosmic_vector_storage_named(luaL_optstring(L, 2, cosmic_vector_storage_names[F32]), &storage), 2,
                cosmic_vector_not_a_storage);
  struct corpus *c = lua_newuserdatauv(L, sizeof *c, SLOTS);
  memset(c, 0, sizeof *c);
  c->storage = storage;
  c->dims = (size_t)dims;
  c->bytes = ((size_t)dims + 7) / 8;
  luaL_setmetatable(L, CORPUS_TYPE);
  return 1;
}

/* Whether n elements of `size` bytes can be asked of the allocator at
 * all: Lua refuses a block too large itself, but the product must not
 * wrap first. */
static bool fits (size_t n, size_t size) {
  return n <= SIZE_MAX / size;
}

/* The length of the table at `index`, for each entry of which the caller
 * holds up to `size` bytes; raises where so many bytes have no size_t.
 * A table with holes can say any length, however little it holds. */
static size_t table_length (lua_State *L, int index, size_t size) {
  lua_Unsigned length = lua_rawlen(L, index);
  if (length > SIZE_MAX / size) luaL_error(L, "not enough memory");
  return (size_t)length;
}

/* Binary quantization by the sign of each dimension of the f32 input,
 * the same bits for every storage. */
static void quantize (const float *v, size_t dims, unsigned char *bits) {
  memset(bits, 0, (dims + 7) / 8);
  for (size_t i = 0; i < dims; i++) {
    if (v[i] > 0.0f) bits[i / 8] |= (unsigned char)(0x80u >> (i % 8));
  }
}

/* The length of stored row `row`, in double: of its numbers as they are
 * stored, not as they were given; an int8 row's is read from its header. */
double cosmic_vector_stored_length (const struct corpus *c, size_t row) {
  size_t dims = c->dims;
  switch (c->storage) {
    case F32: return length_of((const float *)c->data + row * dims, dims);
    case F16: {
      const half *v = (const half *)c->data + row * dims;
      double squares = 0.0;
      size_t i = 0;
      /* Widened eight at a time, as a scan does; summed in order. */
      for (; i + LANES <= dims; i += LANES) {
        lanes_f wide = load_h(v + i);
        for (size_t k = 0; k < LANES; k++) squares += (double)wide[k] * (double)wide[k];
      }
      for (; i < dims; i++) squares += (double)(float)v[i] * (double)(float)v[i];
      return sqrt(squares);
    }
    default: return (double)c->codes[row].scale * sqrt((double)c->codes[row].sumsq);
  }
}

/* Stores `v`, which holds finite numbers, as row `row`, with an int8
 * row's header. Returns the row's length ([`cosmic_vector_stored_length`]). */
double cosmic_vector_store_row (struct corpus *c, size_t row, const float *v) {
  size_t dims = c->dims;
  switch (c->storage) {
    case F32: memcpy((float *)c->data + row * dims, v, dims * sizeof *v); break;
    case F16: {
      half *out = (half *)c->data + row * dims;
      for (size_t i = 0; i < dims; i++) out[i] = (half)v[i];
      break;
    }
    default: {
      struct code_row *header = c->codes + row;
      header->scale = quantize_i8(v, dims, (int8_t *)c->data + row * dims, &header->sumsq,
                                   &header->sum);
      break;
    }
  }
  return cosmic_vector_stored_length(c, row);
}

/* Makes room for `extra` more rows; the corpus is at stack index 1. The
 * buffers are allocated bigger than needed (double the old, or `extra`
 * if more), all of them first, each held on the stack and so safe from
 * the collector the next allocation may run; the corpus is changed only
 * once none can be refused. */
void cosmic_vector_reserve (lua_State *L, struct corpus *c, size_t extra) {
  if (extra <= c->capacity - c->count) return;
  if (extra > SIZE_MAX / 2 - c->count) luaL_error(L, "not enough memory");
  size_t grown = c->capacity == 0 ? 64 : c->capacity * 2;
  if (grown < c->count + extra) grown = c->count + extra;
  if (!fits(grown, (c->dims + 2) * sizeof(int64_t))) luaL_error(L, "not enough memory");
  size_t element = element_size(c->storage);
  int slots[SLOTS], pushed = 0;
  void *data = lua_newuserdatauv(L, grown * c->dims * element, 0);
  slots[pushed++] = SLOT_DATA;
  float *inverse = lua_newuserdatauv(L, grown * sizeof *inverse, 0);
  slots[pushed++] = SLOT_INVERSE;
  int64_t *ids = lua_newuserdatauv(L, grown * sizeof *ids, 0);
  slots[pushed++] = SLOT_IDS;
  struct code_row *codes = NULL;
  if (c->storage == INT8) {
    codes = lua_newuserdatauv(L, grown * sizeof *codes, 0);
    slots[pushed++] = SLOT_CODES;
  }
  /* A quantized corpus no longer has the floats a lazy build would read,
   * so each row's bits are made as it is added. */
  unsigned char *bits = NULL;
  if (c->storage != F32) {
    bits = lua_newuserdatauv(L, grown * c->bytes, 0);
    slots[pushed++] = SLOT_BITS;
  }
  if (c->count > 0) {
    memcpy(data, c->data, c->count * c->dims * element);
    memcpy(inverse, c->inverse, c->count * sizeof *inverse);
    memcpy(ids, c->ids, c->count * sizeof *ids);
    if (codes != NULL) memcpy(codes, c->codes, c->count * sizeof *codes);
    if (bits != NULL) memcpy(bits, c->bits, c->count * c->bytes);
  }
  while (pushed > 0) lua_setiuservalue(L, 1, slots[--pushed]);
  c->data = data;
  c->inverse = inverse;
  c->ids = ids;
  c->capacity = grown;
  if (codes != NULL) c->codes = codes;
  if (bits != NULL) c->bits = bits;
}

/* Appends `v`, which holds finite numbers (under 65520 in magnitude for
 * f16), as the next row; room for it is reserved. */
void cosmic_vector_append_row (struct corpus *c, int64_t id, const float *v) {
  double length = cosmic_vector_store_row(c, c->count, v);
  c->inverse[c->count] = inverse_of(length);
  c->ids[c->count] = id;
  if (c->storage != F32) {
    quantize(v, c->dims, c->bits + c->count * c->bytes);
    c->bits_built = c->count + 1;
  }
  c->count++;
}

static int corpus_add (lua_State *L) {
  struct corpus *c = cosmic_vector_corpus(L, 1);
  lua_Integer id = luaL_checkinteger(L, 2);
  float *v = check_floats(L, 3, c->dims);
  if (c->storage == F16) {
    for (size_t i = 0; i < c->dims; i++) {
      luaL_argcheck(L, fabsf(v[i]) < HALF_LIMIT, 3,
                    "a half-precision vector holds numbers under 65520 in magnitude");
    }
  }
  cosmic_vector_reserve(L, c, 1);
  cosmic_vector_append_row(c, id, v);
  return 0;
}

static int corpus_count (lua_State *L) {
  lua_pushinteger(L, (lua_Integer)cosmic_vector_corpus(L, 1)->count);
  return 1;
}

/* Brings the bit vectors up to every vector added so far; the corpus is
 * at stack index 1. Only an f32 corpus builds them here, from its floats:
 * a quantized one made each row's as the row was added. Returns false,
 * with the corpus as it was, when a signal interrupted it. A new buffer
 * is made each time rather than grown in place: the rows already built
 * are copied, which costs less than the scan that follows. */
static bool ensure_bits (lua_State *L, struct corpus *c) {
  if (c->bits_built == c->count) return true;
  unsigned char *bits = lua_newuserdatauv(L, c->count * c->bytes, 0);
  if (c->bits_built > 0) memcpy(bits, c->bits, c->bits_built * c->bytes);
  for (size_t i = c->bits_built; i < c->count; i++) {
    if ((i & CHECK_EVERY) == 0 && check_interrupt()) return false;
    quantize((const float *)c->data + i * c->dims, c->dims, bits + i * c->bytes);
  }
  lua_setiuservalue(L, 1, SLOT_BITS);
  c->bits = bits;
  c->bits_built = c->count;
  return true;
}

static unsigned hamming (const unsigned char *a, const unsigned char *b,
                         size_t len) {
  unsigned differ = 0;
  size_t i = 0;
  for (; i + 8 <= len; i += 8) {
    uint64_t x, y;
    memcpy(&x, a + i, 8);
    memcpy(&y, b + i, 8);
    differ += (unsigned)popcount64(x ^ y);
  }
  for (; i < len; i++) differ += (unsigned)popcount64((uint64_t)(a[i] ^ b[i]));
  return differ;
}

static bool better (struct hit a, struct hit b) {
  if (a.key != b.key) return a.key > b.key;
  return a.id < b.id;
}

/* The heap's root is its worst hit, the one to replace. */
static void sift_down (struct heap *h, size_t at) {
  for (;;) {
    size_t worst = at, l = 2 * at + 1, r = l + 1;
    if (l < h->size && better(h->items[worst], h->items[l])) worst = l;
    if (r < h->size && better(h->items[worst], h->items[r])) worst = r;
    if (worst == at) return;
    struct hit t = h->items[at];
    h->items[at] = h->items[worst];
    h->items[worst] = t;
    at = worst;
  }
}

/* Puts `hit` in the heap, in place of its worst where it is full. */
static void keep (struct heap *h, struct hit hit) {
  if (h->size < h->limit) {
    size_t at = h->size++;
    h->items[at] = hit;
    while (at > 0) {
      size_t parent = (at - 1) / 2;
      if (!better(h->items[parent], h->items[at])) break;
      struct hit t = h->items[at];
      h->items[at] = h->items[parent];
      h->items[parent] = t;
      at = parent;
    }
  }
  else {
    h->items[0] = hit;
    sift_down(h, 0);
  }
}

/* Keeps `hit` if it is among the best so far. Most rows of a scan are not,
 * so the test is made inline and only a kept one costs a call. */
INLINE static void offer (struct heap *h, struct hit hit) {
  if (h->size < h->limit || (h->limit > 0 && better(hit, h->items[0]))) keep(h, hit);
}

/* Takes the worst hit out of a heap that holds one, so a result is filled
 * from its tail. */
struct hit cosmic_vector_pop_worst (struct heap *h) {
  struct hit worst = h->items[0];
  h->items[0] = h->items[--h->size];
  sift_down(h, 0);
  return worst;
}

static size_t slot_of (int64_t id, size_t slots) {
  return (size_t)(((uint64_t)id * UINT64_C(0x9E3779B97F4A7C15)) >> 20)
         & (slots - 1);
}

/* The table at `index` of ids as a mask over the corpus's rows, in a
 * pushed userdata. Sets `*eligible` to the rows it keeps. */
static unsigned char *allow_mask (lua_State *L, const struct corpus *c,
                                  int index, size_t *eligible) {
  /* Under 4 slots an id, of 9 bytes each. */
  size_t n = table_length(L, index, 36);
  size_t slots = 16;
  while (slots < 2 * n) slots *= 2;
  size_t key_offset = (slots + 7) / 8 * 8;
  unsigned char *used = lua_newuserdatauv(
      L, key_offset + slots * sizeof(int64_t), 0);
  int64_t *keys = (int64_t *)(void *)(used + key_offset);
  memset(used, 0, slots);
  for (size_t i = 1; i <= n; i++) {
    lua_rawgeti(L, index, (lua_Integer)i);
    int ok;
    lua_Integer id = lua_tointegerx(L, -1, &ok);
    if (!ok) luaL_error(L, "allow holds integers");
    lua_pop(L, 1);
    size_t at = slot_of(id, slots);
    while (used[at] && keys[at] != id) at = (at + 1) & (slots - 1);
    used[at] = 1;
    keys[at] = id;
  }
  unsigned char *mask = lua_newuserdatauv(L, c->count + 1, 0);
  *eligible = 0;
  for (size_t row = 0; row < c->count; row++) {
    int64_t id = c->ids[row];
    size_t at = slot_of(id, slots);
    while (used[at] && keys[at] != id) at = (at + 1) & (slots - 1);
    mask[row] = used[at];
    *eligible += used[at];
  }
  lua_remove(L, -2);
  return mask;
}

/* Prepares `q` to score the f32 vector `floats` against rows of `storage`.
 * An int8 corpus needs `codes`, 2 * dims + 1 bytes the query's quantized
 * form is held in; any other storage takes NULL. */
void cosmic_vector_query_init (struct query *q, const float *floats, size_t dims,
                               enum storage storage, void *codes) {
  *q = (struct query){floats, NULL, NULL, 0.0f, 0, 0.0f, 0.0};
  if (storage == INT8) {
    int8_t *held = codes;
    uint8_t *biased = (uint8_t *)held + dims;
    int32_t sum;
    q->codes = held;
    q->biased = biased;
    q->scale = quantize_i8(floats, dims, held, &q->sumsq, &sum);
    for (size_t i = 0; i < dims; i++) biased[i] = (uint8_t)(held[i] + 128);
    q->length = (double)q->scale * sqrt((double)q->sumsq);
  }
  else q->length = length_of(floats, dims);
  q->inverse = inverse_of(q->length);
}

/* An int8 squared distance rounded to a float where it fits one. The
 * identity's double sum carries rounding that would order two rows of one
 * reported distance (a square root, which drops those bits) by it rather
 * than by id. A distance past a float's range stays a double. */
static double int8_squares (double key) {
  return fabs(key) <= (double)FLT_MAX ? (double)(float)key : key;
}

/* The sums a float or half row is scored by against `v`, in float, and in
 * double for a row whose float sum `lost` its value. */
INLINE static float row_dot (const struct corpus *c, size_t row, const float *v) {
  size_t at = row * c->dims;
  if (c->storage == F32) return dot((const float *)c->data + at, v, c->dims);
  return dot_f16((const half *)c->data + at, v, c->dims);
}

static double row_dot_wide (const struct corpus *c, size_t row, const float *v) {
  size_t at = row * c->dims;
  if (c->storage == F32) return dot_wide((const float *)c->data + at, v, c->dims);
  return dot_f16_wide((const half *)c->data + at, v, c->dims);
}

INLINE static float row_squares (const struct corpus *c, size_t row, const float *v) {
  size_t at = row * c->dims;
  if (c->storage == F32) return squared_l2((const float *)c->data + at, v, c->dims);
  return squared_l2_f16((const half *)c->data + at, v, c->dims);
}

static double row_squares_wide (const struct corpus *c, size_t row, const float *v) {
  size_t at = row * c->dims;
  if (c->storage == F32) return squared_l2_wide((const float *)c->data + at, v, c->dims);
  return squared_l2_f16_wide((const half *)c->data + at, v, c->dims);
}

/* The dot product of an int8 row's codes and the query's. It is exact but
 * for a hand-made block whose row lies about the sum of its codes. Never
 * inlined, so that a run reports entering it: a test that does turns on
 * the processor's features, whichever kernel is chosen
 * ([`internal.build.dispatch_sites`]). */
__attribute__((noinline)) static double row_codes_dot (const struct corpus *c, size_t row, const struct query *q) {
  const int8_t *codes = (const int8_t *)c->data + row * c->dims;
  return (double)dot_i8_kernel(codes, c->codes[row].sum, q->codes, q->biased, c->dims);
}

/* The squared distance of row `row` from the query. */
INLINE static double row_distance (const struct corpus *c, size_t row, const struct query *q) {
  if (c->storage != INT8) {
    float squares = row_squares(c, row, q->floats);
    return lost(squares) ? row_squares_wide(c, row, q->floats) : (double)squares;
  }
  const struct code_row *codes = c->codes + row;
  double scale = codes->scale, asked = q->scale;
  double squares = scale * scale * (double)codes->sumsq + asked * asked * (double)q->sumsq
                   - 2.0 * (scale * asked * row_codes_dot(c, row, q));
  return squares > 0.0 ? int8_squares(squares) : 0.0;
}

/* A cosine from a dot product and the lengths, all in double: for the
 * rows whose float sums are redone, and those whose length is too large
 * for 1 over it to be a normal float. */
__attribute__((cold, noinline)) static double cosine_wide (const struct corpus *c, size_t row,
                                                           double product, double theirs) {
  double mine = cosmic_vector_stored_length(c, row);
  /* Only a hand-made block's row reaches here without a length (a
   * stored inverse below a normal float over a vector of zeros): it has
   * no direction. One holding a number that is not finite stays NaN, no
   * hit. */
  if (mine == 0.0 || theirs == 0.0) return -INFINITY;
  return product / mine / theirs;
}

/* The key a row ranks by under `metric`, higher better, a finite double.
 * A float or half row is summed in float, and a sum that `lost` its
 * value is redone in double, as the SQL distance functions do; a cosine
 * is redone too where 1 over either length is below a normal float. An
 * int8 row is scored by an exact integer dot product of the codes,
 * scaled by both scales; its cosine uses the stored length of the codes'
 * dequantized vector, and its distance the identity
 * |a - b|^2 = |a|^2 + |b|^2 - 2 a.b over the dequantized vectors, summed
 * in double and clamped at zero. The identity is exact for a vector
 * against its own codes, which score 0. A vector without a direction has
 * a cosine of -infinity, as SQL's cosine_distance of one is NULL: it
 * ranks below every row that has one. */
INLINE static double row_key (const struct corpus *c, size_t row, const struct query *q,
                              enum metric metric) {
  if (metric == L2) return -row_distance(c, row, q);
  bool cosine = metric == COSINE;
  float mine = c->inverse[row], theirs = q->inverse;
  if (cosine && (mine == 0.0f || theirs == 0.0f)) return -INFINITY;
  /* Whether to divide by the lengths in double. */
  bool wide = mine < FLT_MIN || theirs < FLT_MIN;
  double product;
  if (c->storage == INT8) {
    product = row_codes_dot(c, row, q) * ((double)c->codes[row].scale * (double)q->scale);
  }
  else {
    float sum = row_dot(c, row, q->floats);
    product = sum;
    if (lost(sum) || (cosine && (wide || short_zero(sum, mine, theirs)))) {
      product = row_dot_wide(c, row, q->floats);
      wide = true;
    }
  }
  if (!cosine) return product;
  if (wide) return cosine_wide(c, row, product, q->length);
  return product * (double)mine * (double)theirs;
}

/* [`cosmic_vector_scan`] under one metric, a constant where it is inlined, so that no
 * row pays for the choice. Without that, an inner product scan of f32 rows
 * measured 4% slower at 768 dimensions and 11% at 32. */
INLINE static bool scan_by (const struct corpus *c, const struct rows *rows, const struct query *q,
                            enum metric metric, bool by_distance, struct heap *heap) {
  for (size_t at = 0; at < rows->count; at++) {
    if ((at & CHECK_EVERY) == 0 && check_interrupt()) return false;
    size_t row = rows->listed != NULL ? rows->listed[at] : at;
    if (rows->mask != NULL && !rows->mask[row]) continue;
    double key = row_key(c, row, q, metric);
    /* A hand-made block's number that is not finite scores NaN, as a
     * corpus's cannot: it is no hit. */
    if (isnan(key)) continue;
    if (metric == COSINE && by_distance && key != -INFINITY) {
      key = fmax(-1.0, fmin(1.0, key)) - 1.0;
    }
    offer(heap, (struct hit){key, c->ids[row]});
  }
  return true;
}

/* Scores `rows` of `c` and offers each to `heap`, for a corpus search and
 * a block's alike. Returns false when a signal stopped it, asked at the
 * first row and every few hundred since.
 *
 * With `by_distance`, a cosine ranks by the distance a block search
 * reports, 1 less its clamped similarity, negated so that higher is
 * nearer: rows at the same distance, one that rounded past 1 and one that
 * did not, or two so near 0 that 1 less them is 1, must rank by their ids.
 * A corpus reports the similarity itself, and ranks by that. A vector
 * without a direction keeps its key of -infinity, which ranks last. */
bool cosmic_vector_scan (const struct corpus *c, const struct rows *rows, const struct query *q,
                         enum metric metric, bool by_distance, struct heap *heap) {
  switch (metric) {
    case INNER_PRODUCT: return scan_by(c, rows, q, INNER_PRODUCT, by_distance, heap);
    case COSINE: return scan_by(c, rows, q, COSINE, by_distance, heap);
    default: return scan_by(c, rows, q, L2, by_distance, heap);
  }
}

/* Narrows `rows`, all of the corpus at stack index 1 that a mask keeps,
 * to the best `candidates` of them by Hamming distance between the sign
 * bits, the earliest rows among equals; there are more than that. Their
 * list is a pushed userdata. Returns false when a signal stopped it. */
static bool first_pass (lua_State *L, struct corpus *c, const float *q, size_t candidates,
                        struct rows *rows) {
  const unsigned char *mask = rows->mask;
  size_t dims = c->dims;
  if (!ensure_bits(L, c)) return false;
  unsigned char *qbits = lua_newuserdatauv(L, c->bytes + 1, 0);
  quantize(q, dims, qbits);
  unsigned *histogram = lua_newuserdatauv(L, (dims + 1) * sizeof *histogram, 0);
  memset(histogram, 0, (dims + 1) * sizeof *histogram);
  uint16_t *distance = lua_newuserdatauv(L, c->count * sizeof *distance + 1, 0);
  for (size_t row = 0; row < c->count; row++) {
    if ((row & CHECK_EVERY) == 0 && check_interrupt()) return false;
    if (mask != NULL && !mask[row]) continue;
    unsigned d = hamming(c->bits + row * c->bytes, qbits, c->bytes);
    distance[row] = (uint16_t)d;
    histogram[d]++;
  }
  size_t below = 0, threshold = 0;
  while (below + histogram[threshold] < candidates) {
    below += histogram[threshold++];
  }
  size_t tied = candidates - below;
  size_t *listed = lua_newuserdatauv(L, candidates * sizeof *listed, 0);
  size_t kept = 0;
  for (size_t row = 0; row < c->count; row++) {
    if (mask != NULL && !mask[row]) continue;
    if (distance[row] < threshold) {
      listed[kept++] = row;
    }
    else if (distance[row] == threshold && tied > 0) {
      tied--;
      listed[kept++] = row;
    }
  }
  *rows = (struct rows){kept, listed, NULL};
  return true;
}

/* search(corpus, query, k, metric, candidates, allow): the ids and
 * scores of the k best, best first; `nil, "interrupted"` when a signal
 * stopped it. */
static int corpus_search (lua_State *L) {
  struct corpus *c = cosmic_vector_corpus(L, 1);
  float *q = check_floats(L, 2, c->dims);
  lua_Integer k = luaL_checkinteger(L, 3);
  luaL_argcheck(L, k >= 1, 3, "k is at least 1");
  enum metric metric = INNER_PRODUCT;
  luaL_argcheck(L, cosmic_vector_metric_named(luaL_checkstring(L, 4), &metric), 4, cosmic_vector_not_a_metric);
  lua_Integer candidates = 0;
  if (!lua_isnoneornil(L, 5)) {
    candidates = luaL_checkinteger(L, 5);
    luaL_argcheck(L, candidates >= 1, 5, "candidates is at least 1");
  }
  unsigned char *mask = NULL;
  size_t eligible = c->count;
  if (!lua_isnoneornil(L, 6)) {
    luaL_checktype(L, 6, LUA_TTABLE);
    mask = allow_mask(L, c, 6, &eligible);
  }

  size_t dims = c->dims;
  struct query query;
  cosmic_vector_query_init(&query, q, dims, c->storage,
             c->storage == INT8 ? lua_newuserdatauv(L, 2 * dims + 1, 0) : NULL);

  size_t limit = (uint64_t)k < eligible ? (size_t)k : eligible;
  struct heap heap = {0};
  heap.items = lua_newuserdatauv(L, (limit + 1) * sizeof *heap.items, 0);
  heap.limit = limit;

  struct rows rows = {c->count, NULL, mask};
  if (candidates > 0 && (uint64_t)candidates < eligible
      && !first_pass(L, c, q, (size_t)candidates, &rows)) {
    return interrupted(L);
  }
  if (!cosmic_vector_scan(c, &rows, &query, metric, false, &heap)) return interrupted(L);

  lua_createtable(L, (int)heap.size, 0);
  int ids = lua_gettop(L);
  lua_createtable(L, (int)heap.size, 0);
  int scores = lua_gettop(L);
  while (heap.size > 0) {
    lua_Integer place = (lua_Integer)heap.size;
    struct hit worst = cosmic_vector_pop_worst(&heap);
    lua_pushinteger(L, (lua_Integer)worst.id);
    lua_rawseti(L, ids, place);
    lua_pushnumber(L, metric == L2 ? sqrt(-worst.key) : worst.key);
    lua_rawseti(L, scores, place);
  }
  return 2;
}

static int vector_pack (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  size_t n = table_length(L, 1, 1);
  luaL_argcheck(L, n >= 1, 1, "a vector has at least 1 dimension");
  luaL_argcheck(L, n <= MAX_DIMS, 1, "a vector has at most 16000 dimensions");
  float *out = lua_newuserdatauv(L, n * sizeof *out + 1, 0);
  for (size_t i = 0; i < n; i++) {
    lua_rawgeti(L, 1, (lua_Integer)(i + 1));
    int ok;
    /* A number, not a string that reads as one. */
    lua_Number x = lua_tonumberx(L, -1, &ok);
    if (lua_type(L, -1) != LUA_TNUMBER) ok = 0;
    /* Compared as a double before the conversion: a double past
     * FLT_MAX has no float to convert to, and converting is undefined. */
    luaL_argcheck(L, ok && isfinite(x) && fabs(x) <= (double)FLT_MAX, 1,
                  "a vector holds finite numbers");
    out[i] = (float)x;
    lua_pop(L, 1);
  }
  lua_pushlstring(L, (const char *)out, n * sizeof *out);
  return 1;
}

static int vector_unpack (lua_State *L) {
  size_t len;
  const char *s = luaL_checklstring(L, 1, &len);
  luaL_argcheck(L, len % sizeof(float) == 0, 1,
                "a vector is a whole number of 4-byte floats");
  size_t n = len / sizeof(float);
  lua_createtable(L, (int)n, 0);
  for (size_t i = 0; i < n; i++) {
    float x;
    memcpy(&x, s + i * sizeof x, sizeof x);
    lua_pushnumber(L, (lua_Number)x);
    lua_rawseti(L, -2, (lua_Integer)(i + 1));
  }
  return 1;
}

static int vector_from_json (lua_State *L) {
  size_t text_len;
  const char *text = luaL_checklstring(L, 1, &text_len);
  if (strlen(text) != text_len) return cosmic_refused(L, "a vector's text holds no NUL");
  /* The parsed block is the guard's: pushing the result allocates, and
   * a raise there must not leak the block. */
  struct cosmic_guard *guard = cosmic_guard_push(L, sqlite3_free);
  struct vector v;
  const char *why = cosmic_vector_parse_text(text, &v);
  if (why != NULL) return cosmic_refused(L, why);
  guard->resource = v.owned;
  lua_pushlstring(L, (const char *)v.values, v.dims * sizeof(float));
  cosmic_guard_release(guard);
  return 1;
}

static int vector_normalize (lua_State *L) {
  size_t len;
  const char *s = luaL_checklstring(L, 1, &len);
  luaL_argcheck(L, len % sizeof(float) == 0, 1,
                "a vector is a whole number of 4-byte floats");
  size_t n = len / sizeof(float);
  float *in = lua_newuserdatauv(L, len + sizeof(float), 0);
  memcpy(in, s, len);
  double norm = length_of(in, n);
  for (size_t i = 0; i < n; i++) {
    in[i] = norm == 0.0 || !isfinite(norm) ? 0.0f : (float)((double)in[i] / norm);
  }
  lua_pushlstring(L, (const char *)in, len);
  return 1;
}

/* k-means over a corpus, for the IVF scheme. The
 * algorithm is Lloyd's with k-means++ seeding on the unit-length
 * vectors (spherical k-means); no code is taken from pgvector. All
 * scratch lives in one Lua userdata, so nothing is held across a raise. */

static uint64_t splitmix (uint64_t *state) {
  uint64_t z = (*state += 0x9E3779B97F4A7C15ULL);
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

/* Row i as floats: the row itself for f32, else the stored form widened
 * into `scratch`, which holds `dims` floats. */
const float *cosmic_vector_row_floats (const struct corpus *c, size_t i, float *scratch) {
  size_t dims = c->dims;
  switch (c->storage) {
    case F32: return (const float *)c->data + i * dims;
    case F16: {
      const half *v = (const half *)c->data + i * dims;
      for (size_t d = 0; d < dims; d++) scratch[d] = (float)v[d];
      return scratch;
    }
    default: {
      const int8_t *v = (const int8_t *)c->data + i * dims;
      float scale = c->codes[i].scale;
      for (size_t d = 0; d < dims; d++) scratch[d] = (float)v[d] * scale;
      return scratch;
    }
  }
}

/* Writes row i scaled to length 1 into out. */
static void unit_row (const struct corpus *c, size_t i, float *out) {
  const float *x = cosmic_vector_row_floats(c, i, out);
  for (size_t d = 0; d < c->dims; d++) out[d] = x[d] * c->inverse[i];
}

static void normalize_in_place (float *v, size_t n) {
  double norm = sqrt((double)dot(v, v, n));
  if (norm == 0.0) return;
  for (size_t d = 0; d < n; d++) v[d] = (float)((double)v[d] / norm);
}

/* The inner product, its float sum redone in double where it `lost`
 * its value, as `nearest` scores it, so that k-means assigns a row to
 * the centroid `nearest` stores it under. */
static double score (const float *a, const float *b, size_t n) {
  float s = dot(a, b, n);
  return lost(s) ? dot_wide(a, b, n) : (double)s;
}

/* The k-means++ weight of row i against a unit centroid: its squared
 * distance, from 0 to 4. A row without a direction has weight 0, so it
 * is never drawn. */
static float seed_weight (const struct corpus *c, size_t i, const float *cent,
                          float *scratch) {
  if (c->inverse[i] == 0.0f) return 0.0f;
  float m = (float)(2.0 - 2.0 * (double)c->inverse[i] * score(cosmic_vector_row_floats(c, i, scratch), cent, c->dims));
  if (!(m > 0.0f)) return 0.0f;
  return m > 4.0f ? 4.0f : m;
}

/* The index of the pick'th row that has a direction. */
static size_t nth_directed (const struct corpus *c, size_t pick) {
  for (size_t i = 0; i < c->count; i++) {
    if (c->inverse[i] == 0.0f) continue;
    if (pick == 0) return i;
    pick--;
  }
  return 0;
}

/* corpus:kmeans(k, seed, iterations): a table of k centroid strings, or
 * `nil, "interrupted"` when a signal stopped it.
 * A row of length zero (or too short to take the inverse of) has no
 * direction: it is never a seed, and counts toward no cluster. A corpus
 * of such rows alone raises. */
static int corpus_kmeans (lua_State *L) {
  struct corpus *c = cosmic_vector_corpus(L, 1);
  lua_Integer k = luaL_checkinteger(L, 2);
  uint64_t rng = (uint64_t)luaL_checkinteger(L, 3);
  lua_Integer iterations = luaL_checkinteger(L, 4);
  luaL_argcheck(L, k >= 1 && (uint64_t)k <= c->count, 2,
                "k is from 1 to the number of vectors");
  luaL_argcheck(L, iterations >= 1, 4, "iterations is at least 1");
  size_t dims = c->dims, n = c->count, kk = (size_t)k;
  luaL_argcheck(L, (uint64_t)kk * dims <= ((size_t)1 << 30) && n <= ((size_t)1 << 30), 2,
                "too large");
  size_t directed = 0;
  for (size_t i = 0; i < n; i++) if (c->inverse[i] != 0.0f) directed++;
  if (directed == 0) return luaL_error(L, "no vector has a direction to cluster");
  uint64_t words = 2 * (uint64_t)kk * dims + n + n + kk + dims;
  if (words > SIZE_MAX / sizeof(float)) return luaL_error(L, "not enough memory");
  float *scratch = lua_newuserdatauv(L, (size_t)words * sizeof(float), 0);
  float *cent = scratch;
  float *sums = cent + kk * dims;
  float *best = sums + kk * dims;
  int32_t *assign = (int32_t *)(best + n);
  uint32_t *counts = (uint32_t *)(assign + n);
  float *rowbuf = (float *)(counts + kk);

  /* k-means++: each next centroid is drawn in proportion to its
   * squared distance (2 - 2 * similarity) from the nearest chosen. */
  unit_row(c, nth_directed(c, splitmix(&rng) % directed), cent);
  for (size_t i = 0; i < n; i++) best[i] = seed_weight(c, i, cent, rowbuf);
  for (size_t j = 1; j < kk; j++) {
    if (check_interrupt()) return interrupted(L);
    double total = 0;
    size_t last = 0;
    bool any = false;
    for (size_t i = 0; i < n; i++) {
      total += best[i];
      if (best[i] > 0) { last = i; any = true; }
    }
    size_t pick = nth_directed(c, splitmix(&rng) % directed);
    if (any) {
      double r = (double)(splitmix(&rng) >> 11) * (1.0 / 9007199254740992.0) * total;
      /* Rounding can leave r unspent: the last row that has weight. */
      pick = last;
      for (size_t i = 0; i < n; i++) {
        r -= best[i];
        if (r < 0 && best[i] > 0) { pick = i; break; }
      }
    }
    float *cj = cent + j * dims;
    unit_row(c, pick, cj);
    for (size_t i = 0; i < n; i++) {
      float m = seed_weight(c, i, cj, rowbuf);
      if (m < best[i]) best[i] = m;
    }
  }

  for (size_t i = 0; i < n; i++) assign[i] = -1;
  for (lua_Integer it = 0; it < iterations; it++) {
    size_t changed = 0;
    if (check_interrupt()) return interrupted(L);
    for (size_t i = 0; i < n; i++) {
      if ((i & 63u) == 0 && check_interrupt()) return interrupted(L);
      if (c->inverse[i] == 0.0f) { best[i] = 1.0f; continue; }
      const float *x = cosmic_vector_row_floats(c, i, rowbuf);
      double top = -INFINITY;
      int32_t at = 0;
      for (size_t j = 0; j < kk; j++) {
        double sim = score(x, cent + j * dims, dims);
        if (sim > top) { top = sim; at = (int32_t)j; }
      }
      best[i] = (float)(top * (double)c->inverse[i]);
      if (assign[i] != at) { assign[i] = at; changed++; }
    }
    if (changed == 0) break;
    memset(sums, 0, kk * dims * sizeof *sums);
    memset(counts, 0, kk * sizeof *counts);
    for (size_t i = 0; i < n; i++) {
      if (assign[i] < 0) continue;
      float *sum = sums + (size_t)assign[i] * dims;
      const float *x = cosmic_vector_row_floats(c, i, rowbuf);
      for (size_t d = 0; d < dims; d++) sum[d] += x[d] * c->inverse[i];
      counts[assign[i]]++;
    }
    for (size_t j = 0; j < kk; j++) {
      float *cj = cent + j * dims;
      if (counts[j] == 0) {
        /* An empty cluster takes the vector worst served by its own. */
        size_t far = nth_directed(c, 0);
        for (size_t i = far + 1; i < n; i++) {
          if (c->inverse[i] != 0.0f && best[i] < best[far]) far = i;
        }
        unit_row(c, far, cj);
        best[far] = 1.0f;
      } else {
        float *sum = sums + j * dims;
        normalize_in_place(sum, dims);
        memcpy(cj, sum, dims * sizeof *cj);
      }
    }
  }

  lua_createtable(L, (int)kk, 0);
  for (size_t j = 0; j < kk; j++) {
    lua_pushlstring(L, (const char *)(cent + j * dims), dims * sizeof(float));
    lua_rawseti(L, -2, (lua_Integer)(j + 1));
  }
  return 1;
}

/* nearest(centroids, v, n): the 1-based indexes of the n centroids with
 * the highest inner product with v, best first, ties to the lower. The
 * query and every centroid hold finite numbers; a float sum that `lost`
 * its value is redone in double, as a corpus search's is. */
static int vector_nearest (lua_State *L) {
  luaL_checktype(L, 1, LUA_TTABLE);
  size_t vlen;
  const char *vs = luaL_checklstring(L, 2, &vlen);
  lua_Integer want = luaL_checkinteger(L, 3);
  size_t k = table_length(L, 1, sizeof(struct hit));
  luaL_argcheck(L, k >= 1, 1, "there are no centroids");
  luaL_argcheck(L, vlen % sizeof(float) == 0 && vlen > 0, 2,
                "a vector is a whole number of 4-byte floats");
  luaL_argcheck(L, want >= 1, 3, "n is at least 1");
  if ((uint64_t)want > k) want = (lua_Integer)k;
  size_t dims = vlen / sizeof(float);
  float *q = lua_newuserdatauv(L, vlen + sizeof(float), 0);
  memcpy(q, vs, vlen);
  luaL_argcheck(L, all_finite(q, dims), 2, "a vector holds finite numbers");
  struct heap heap = {0};
  heap.limit = (size_t)want;
  heap.items = lua_newuserdatauv(L, heap.limit * sizeof *heap.items, 0);
  float *row = lua_newuserdatauv(L, vlen + sizeof(float), 0);
  for (size_t j = 0; j < k; j++) {
    lua_rawgeti(L, 1, (lua_Integer)(j + 1));
    size_t len = 0;
    const char *s = lua_type(L, -1) == LUA_TSTRING ? lua_tolstring(L, -1, &len) : NULL;
    if (s == NULL || len != vlen) {
      return luaL_argerror(L, 1, "a centroid is not a vector of the query's length");
    }
    memcpy(row, s, len);
    lua_pop(L, 1);
    luaL_argcheck(L, all_finite(row, dims), 1, "a vector holds finite numbers");
    offer(&heap, (struct hit){score(q, row, dims), (int64_t)(j + 1)});
  }
  lua_createtable(L, 0, 0);
  while (heap.size > 0) {
    lua_Integer place = (lua_Integer)heap.size;
    lua_pushinteger(L, (lua_Integer)cosmic_vector_pop_worst(&heap).id);
    lua_rawseti(L, -2, place);
  }
  return 1;
}

/* vector_kernel(name?): the int8 dot product in use, "generic",
 * "avx512_vnni" or "avx_vnni", which opening [`internal.cosmic.vector`]
 * chooses ("generic" until then); given a name, switches to it and returns
 * it. Raises on a name this CPU cannot run. It is a member of
 * [`internal.cosmic.testing`], for tests that compare the kernels: a
 * corpus's `search` returns the same under each. */
static int vector_kernel (lua_State *L) {
  if (!lua_isnoneornil(L, 1)) {
    const char *name = luaL_checkstring(L, 1);
    if (strcmp(name, "generic") == 0) {
      dot_i8_kernel = dot_i8_generic;
      dot_i8_name = "generic";
    }
#ifdef INT8_VNNI
    else if (strcmp(name, "avx512_vnni") == 0 && has_avx512_vnni()) {
      dot_i8_kernel = dot_i8_avx512_vnni;
      dot_i8_name = "avx512_vnni";
    }
    else if (strcmp(name, "avx_vnni") == 0 && has_avx_vnni()) {
      dot_i8_kernel = dot_i8_avx_vnni;
      dot_i8_name = "avx_vnni";
    }
#endif
    else return luaL_argerror(L, 1, "a kernel is generic or one this CPU has");
  }
  lua_pushstring(L, dot_i8_name);
  return 1;
}

static const luaL_Reg corpus_methods[] = {
  {"kmeans", corpus_kmeans},
  {"add", corpus_add},
  {"count", corpus_count},
  {"search", corpus_search},
  {"add_block", cosmic_vector_add_block},
  {NULL, NULL},
};

static const luaL_Reg module[] = {
  {"corpus", vector_corpus},
  {"pack", vector_pack},
  {"unpack", vector_unpack},
  {"from_json", vector_from_json},
  {"normalize", vector_normalize},
  {"nearest", vector_nearest},
  {"block_info", cosmic_vector_block_info},
  {NULL, NULL},
};

void cosmic_add_vector_kernel (lua_State *L) {
  lua_pushcfunction(L, vector_kernel);
  lua_setfield(L, -2, "vector_kernel");
}

int cosmic_open_vector (lua_State *L) {
#ifdef INT8_VNNI
  /* The widest the CPU has; the integer sums are exact, so the choice
   * changes no result. */
  if (has_avx512_vnni()) {
    dot_i8_kernel = dot_i8_avx512_vnni;
    dot_i8_name = "avx512_vnni";
  }
  else if (has_avx_vnni()) {
    dot_i8_kernel = dot_i8_avx_vnni;
    dot_i8_name = "avx_vnni";
  }
#endif
  cosmic_metatable(L, CORPUS_TYPE, NULL, NULL, corpus_methods);
  luaL_newlib(L, module);
  return 1;
}
