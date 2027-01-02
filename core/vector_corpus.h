/* A corpus of vectors, as vector.c holds and searches one, and a packed
 * block (vector_block.c), which is read as a corpus. */

#ifndef COSMIC_VECTOR_CORPUS_H
#define COSMIC_VECTOR_CORPUS_H

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "lua.h"
#include "sqlite3.h"
#include "vector_kernels.h"

/* How a corpus holds its vectors. A vector is quantized once, in `add`;
 * a query stays f32 (an int8 corpus quantizes it once per search). */
enum storage { F32, F16, INT8 };

/* What an int8 vector keeps beside its codes: the scale (the largest
 * magnitude over 127; 0 for a vector with no direction), the sum of the
 * squares of its codes, which is exact in 32 bits at 16000 dimensions
 * (16000 * 127 * 127), and the sum of the codes. */
struct code_row {
  float scale;
  uint32_t sumsq;
  int32_t sum;
};

struct corpus {
  size_t dims;
  size_t count;
  size_t capacity;
  enum storage storage;
  void *data;          /* count * dims floats, halves or int8 codes */
  float *inverse;      /* 1 / length of each stored vector, 0 for no direction */
  int64_t *ids;
  struct code_row *codes; /* int8 only: count rows */
  unsigned char *bits; /* bits_built rows of bytes each, as binary_quantize */
  size_t bits_built;
  size_t bytes;
};

enum metric { INNER_PRODUCT, COSINE, L2 };

/* What a caller calls each storage and metric, by its number, and what a
 * name that is none of them is refused with. */
extern const char *const cosmic_vector_storage_names[];
extern const char *const cosmic_vector_metric_names[];
extern const char cosmic_vector_not_a_storage[];
extern const char cosmic_vector_not_a_metric[];

/* The storage `name` spells, or false; NULL spells none. */
bool cosmic_vector_storage_named (const char *name, enum storage *storage);

/* The metric `name` spells, or false; NULL spells none. */
bool cosmic_vector_metric_named (const char *name, enum metric *metric);

/* The corpus at `arg`; raises where it is none. */
struct corpus *cosmic_vector_corpus (lua_State *L, int arg);

/* Half precision's largest magnitude is 65504; a float of 65520 or more
 * rounds to infinity. */
#define HALF_LIMIT 65520.0f

/* The bytes one number takes in a corpus or a block of `storage`. */
static inline size_t element_size (enum storage storage) {
  return storage == F32 ? sizeof(float) : storage == F16 ? sizeof(half) : 1;
}

/* 1 over a stored vector's length. A length too small to invert in a
 * float is a vector with no direction, held as 0. */
static inline float inverse_of (double length) {
  float inverse = length == 0.0 ? 0.0f : (float)(1.0 / length);
  return isfinite(inverse) ? inverse : 0.0f;
}

/* The length of stored row `row`, in double: of its numbers as they are
 * stored, not as they were given; an int8 row's is read from its header. */
double cosmic_vector_stored_length (const struct corpus *c, size_t row);

/* Stores `v`, which holds finite numbers, as row `row`, with an int8
 * row's header. Returns the row's length ([`cosmic_vector_stored_length`]). */
double cosmic_vector_store_row (struct corpus *c, size_t row, const float *v);

/* Makes room for `extra` more rows; the corpus is at stack index 1. The
 * buffers are allocated bigger than needed (double the old, or `extra`
 * if more), all of them first, each held on the stack and so safe from
 * the collector the next allocation may run; the corpus is changed only
 * once none can be refused. */
void cosmic_vector_reserve (lua_State *L, struct corpus *c, size_t extra);

/* Appends `v`, which holds finite numbers (under 65520 in magnitude for
 * f16), as the next row; room for it is reserved. */
void cosmic_vector_append_row (struct corpus *c, int64_t id, const float *v);

/* Row i as floats: the row itself for f32, else the stored form widened
 * into `scratch`, which holds `dims` floats. */
const float *cosmic_vector_row_floats (const struct corpus *c, size_t i, float *scratch);

/* A hit as the heap holds it: higher key is better, and between equal
 * keys the lower id. The key is a double: a float sum widens exactly, a
 * sum redone in double may be past a float's range, and a ranking by a
 * distance keeps the distance's own ties. */
struct hit {
  double key;
  int64_t id;
};

struct heap {
  struct hit *items;
  size_t size;
  size_t limit;
};

/* Takes the worst hit out of a heap that holds one, so a result is filled
 * from its tail. */
struct hit cosmic_vector_pop_worst (struct heap *h);

/* A query as the stored form of a corpus compares it: the floats always
 * (an f32 or f16 row is scored against them, and the first pass reads
 * their signs), and for an int8 corpus also the codes the query
 * quantizes to. `length` is the length of what the rows are compared
 * with, the floats or the codes dequantized, in double, and `inverse` 1
 * over it as a float, 0 for a length too small to invert. */
struct query {
  const float *floats;
  const int8_t *codes;
  const uint8_t *biased;
  float scale;
  uint32_t sumsq;
  float inverse;
  double length;
};

/* Prepares `q` to score the f32 vector `floats` against rows of `storage`.
 * An int8 corpus needs `codes`, 2 * dims + 1 bytes the query's quantized
 * form is held in; any other storage takes NULL. */
void cosmic_vector_query_init (struct query *q, const float *floats, size_t dims,
                               enum storage storage, void *codes);

/* Which rows a scan scores: all `count`, or where `listed` is given the
 * `count` it lists; of those, where `mask` is given, the ones it keeps. */
struct rows {
  size_t count;
  const size_t *listed;
  const unsigned char *mask;
};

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
                         enum metric metric, bool by_distance, struct heap *heap);

/* Registers `vector_block` and `vector_block_search` on db. Returns
 * SQLite's status. */
int cosmic_vector_blocks (sqlite3 *db);

/* block_info(blob): the dimensions, storage name and count of a block,
 * or `nil` and why it is not one. */
int cosmic_vector_block_info (lua_State *L);

/* corpus:add_block(blob): appends every vector of a block, converting
 * them to the corpus's storage when it differs, and computing the lengths
 * cosine reads from the numbers rather than taking the block's. Raises on a blob that is
 * not a block, one of other dimensions, a block of numbers that are not
 * finite, an int8 block whose sums are not its codes' (for an int8
 * corpus), and, for an f16 corpus, a number of 65520 or more in
 * magnitude; the corpus is as it was then. A quantized corpus makes its
 * bit vectors from the stored numbers, as a block holds no f32 to read
 * them from. */
int cosmic_vector_add_block (lua_State *L);

#endif
