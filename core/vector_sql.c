/* The vector functions of SQL, under pgvector's names. */

#include "vector.h"

#include "sqlite.h"
#include "vector_corpus.h"
#include "vector_kernels.h"
#include "vector_value.h"

static void l2_distance_function (sqlite3_context *ctx, int argc,
                                  sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector a, b;
  if (!cosmic_vector_read_pair(ctx, argv, &a, &b)) return;
  double squares = (double)squared_l2(a.values, b.values, a.dims);
  /* A float sum that overflowed, or underflowed to zero or a subnormal
   * (differences near 1e-30 square to 1e-60), is redone in double; the
   * double sum of equal vectors is exactly zero, as it was. */
  if (!isfinite(squares) || squares < FLT_MIN) {
    squares = squared_l2_wide(a.values, b.values, a.dims);
  }
  sqlite3_result_double(ctx, sqrt(squares));
  cosmic_vector_release(&a);
  cosmic_vector_release(&b);
}

static void inner_product_function (sqlite3_context *ctx, int argc,
                                    sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector a, b;
  if (!cosmic_vector_read_pair(ctx, argv, &a, &b)) return;
  double product = (double)dot(a.values, b.values, a.dims);
  /* Redone in double when the float sum overflowed, or when its size is
   * below a normal float's, where products like 1e-30 * 1e-30 are lost. */
  if (!isfinite(product) || fabs(product) < FLT_MIN) {
    product = dot_wide(a.values, b.values, a.dims);
  }
  sqlite3_result_double(ctx, product);
  cosmic_vector_release(&a);
  cosmic_vector_release(&b);
}

/* One minus the cosine of the angle between the vectors, from 0 (same
 * direction) to 2 (opposite); NULL where either is all zeros, which has
 * no direction. */
static void cosine_distance_function (sqlite3_context *ctx, int argc,
                                      sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector a, b;
  if (!cosmic_vector_read_pair(ctx, argv, &a, &b)) return;
  float fab, faa, fbb;
  cosine_parts(a.values, b.values, a.dims, &fab, &faa, &fbb);
  double ab = fab, aa = faa, bb = fbb;
  /* A sum that underflowed to zero or a subnormal, or overflowed, is
   * redone in double, so a vector of 1e-30s or of 1e20s keeps its
   * direction. */
  if (aa < FLT_MIN || bb < FLT_MIN || !isfinite(ab) || !isfinite(aa) || !isfinite(bb)) {
    ab = dot_wide(a.values, b.values, a.dims);
    aa = dot_wide(a.values, a.values, a.dims);
    bb = dot_wide(b.values, b.values, b.dims);
  }
  cosmic_vector_release(&a);
  cosmic_vector_release(&b);
  double norms = sqrt(aa * bb);
  if (norms == 0.0) {
    sqlite3_result_null(ctx);
    return;
  }
  double similarity = ab / norms;
  /* Rounding can carry the cosine just past 1 or -1. */
  if (similarity > 1.0) similarity = 1.0;
  if (similarity < -1.0) similarity = -1.0;
  sqlite3_result_double(ctx, 1.0 - similarity);
}

static void l1_distance_function (sqlite3_context *ctx, int argc,
                                  sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector a, b;
  if (!cosmic_vector_read_pair(ctx, argv, &a, &b)) return;
  double total = (double)l1(a.values, b.values, a.dims);
  if (!isfinite(total)) total = l1_wide(a.values, b.values, a.dims);
  sqlite3_result_double(ctx, total);
  cosmic_vector_release(&a);
  cosmic_vector_release(&b);
}

static void result_floats (sqlite3_context *ctx, const float *values,
                           size_t dims) {
  sqlite3_result_blob64(ctx, dims == 0 ? "" : (const void *)values,
                        dims * sizeof(float), SQLITE_TRANSIENT);
}

/* `vector(X)`: X as a blob of floats, so a text is parsed once, where it
 * is stored, rather than in every comparison. It is also where a blob is
 * checked for NaN and infinity: the distance functions do not look, to
 * keep a scan fast, and give NaN for a vector that holds one. */
static void vector_function (sqlite3_context *ctx, int argc,
                             sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  if (!all_finite(v.values, v.dims)) {
    cosmic_vector_release(&v);
    sqlite3_result_error(ctx, "a vector holds finite numbers", -1);
    return;
  }
  result_floats(ctx, v.values, v.dims);
  cosmic_vector_release(&v);
}

/* `vector_text(X)`: X as `[1,2.5,-3]`, each float written with nine
 * significant digits, which is enough to read back the same float. */
static void vector_text_function (sqlite3_context *ctx, int argc,
                                  sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  sqlite3_str *out = sqlite3_str_new(sqlite3_context_db_handle(ctx));
  sqlite3_str_appendchar(out, 1, '[');
  for (size_t i = 0; i < v.dims; i++) {
    if (i > 0) sqlite3_str_appendchar(out, 1, ',');
    /* SQLite's printf writes the zero of -0.0 without its sign, which
     * would read back as a different blob. */
    if (v.values[i] == 0.0f && signbit(v.values[i])) {
      sqlite3_str_appendall(out, "-0");
    }
    else {
      sqlite3_str_appendf(out, "%.9g", (double)v.values[i]);
    }
  }
  sqlite3_str_appendchar(out, 1, ']');
  cosmic_vector_release(&v);
  int rc = sqlite3_str_errcode(out);
  char *text = sqlite3_str_finish(out);
  if (rc != SQLITE_OK || text == NULL) {
    sqlite3_free(text);
    if (rc != SQLITE_OK) sqlite3_result_error_code(ctx, rc);
    else sqlite3_result_error_nomem(ctx);
    return;
  }
  sqlite3_result_text(ctx, text, -1, sqlite3_free);
}

static void vector_dims_function (sqlite3_context *ctx, int argc,
                                  sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  sqlite3_result_int64(ctx, (sqlite3_int64)v.dims);
  cosmic_vector_release(&v);
}

/* `l2_normalize(X)`: X scaled to length 1, so the inner product of two
 * normalized vectors is their cosine; all zeros stays all zeros. */
static void l2_normalize_function (sqlite3_context *ctx, int argc,
                                   sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  float *out = sqlite3_malloc64(v.dims * sizeof *out + 1);
  if (out == NULL) {
    cosmic_vector_release(&v);
    sqlite3_result_error_nomem(ctx);
    return;
  }
  /* Summed in double: the squares of small floats underflow, and of
   * large ones overflow, in float. */
  double squares = 0.0;
  for (size_t i = 0; i < v.dims; i++) {
    squares += (double)v.values[i] * (double)v.values[i];
  }
  double norm = sqrt(squares);
  for (size_t i = 0; i < v.dims; i++) {
    out[i] = norm == 0.0 ? 0.0f : (float)((double)v.values[i] / norm);
  }
  cosmic_vector_release(&v);
  sqlite3_result_blob64(ctx, out, v.dims * sizeof *out, sqlite3_free);
}

/* `subvector(X, start, count)`: count of X's dimensions from start,
 * counted from 1, as pgvector's: the head of a Matryoshka embedding is
 * `subvector(X, 1, 256)`. The range is clipped to X as SQL's substring
 * clips it: a start below 1 counts from 1 but still uses up count for
 * the dimensions before it, and a count past the end stops at the end.
 * Only a range that leaves no dimension is an error. */
static void subvector_function (sqlite3_context *ctx, int argc,
                                sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  sqlite3_int64 start = sqlite3_value_int64(argv[1]);
  sqlite3_int64 count = sqlite3_value_int64(argv[2]);
  /* The half-open range [first, last) of 1-based dimensions, clipped to
   * [1, dims + 1) without overflowing start + count. */
  sqlite3_int64 first = start, last;
  if (count < 1) last = first;
  else if (start > INT64_MAX - count) last = INT64_MAX;
  else last = start + count;
  if (first < 1) first = 1;
  if (last > (sqlite3_int64)v.dims + 1) last = (sqlite3_int64)v.dims + 1;
  if (last <= first) {
    cosmic_vector_release(&v);
    sqlite3_result_error(ctx, "a vector has at least 1 dimension", -1);
    return;
  }
  result_floats(ctx, v.values + (first - 1), (size_t)(last - first));
  cosmic_vector_release(&v);
}

/* `binary_quantize(X)`: one bit per dimension, set where it is above
 * zero, first dimension in the high bit of the first byte, as pgvector's
 * bit type orders them; the last byte is padded with zeros. */
static void binary_quantize_function (sqlite3_context *ctx, int argc,
                                      sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  struct vector v;
  if (!cosmic_vector_read(ctx, argv[0], &v)) return;
  size_t len = (v.dims + 7) / 8;
  unsigned char *bits = sqlite3_malloc64(len + 1);
  if (bits == NULL) {
    cosmic_vector_release(&v);
    sqlite3_result_error_nomem(ctx);
    return;
  }
  memset(bits, 0, len);
  for (size_t i = 0; i < v.dims; i++) {
    if (v.values[i] > 0.0f) bits[i / 8] |= (unsigned char)(0x80u >> (i % 8));
  }
  cosmic_vector_release(&v);
  sqlite3_result_blob64(ctx, bits, len, sqlite3_free);
}

/* Reads two bit vectors, blobs of the same length. They are compared by
 * their bytes alone, so a vector of 9 bits and one of 16 are the same
 * length. */
static int read_bits (sqlite3_context *ctx, sqlite3_value **argv,
                      const unsigned char **a, const unsigned char **b,
                      size_t *len) {
  if (sqlite3_value_type(argv[0]) != SQLITE_BLOB
      || sqlite3_value_type(argv[1]) != SQLITE_BLOB) {
    sqlite3_result_error(ctx, "a bit vector is a blob", -1);
    return 0;
  }
  /* The blob first, then its length: fetching a zeroblob expands it,
   * which can fail, leaving NULL beside a length above zero. */
  *a = sqlite3_value_blob(argv[0]);
  size_t len_a = (size_t)sqlite3_value_bytes(argv[0]);
  *b = sqlite3_value_blob(argv[1]);
  size_t len_b = (size_t)sqlite3_value_bytes(argv[1]);
  if ((*a == NULL && len_a > 0) || (*b == NULL && len_b > 0)) {
    sqlite3_result_error_nomem(ctx);
    return 0;
  }
  if (len_a != len_b) {
    sqlite3_result_error(ctx, "the bit vectors have different lengths", -1);
    return 0;
  }
  *len = len_a;
  return 1;
}

/* Counts the bits set in a & b, a | b and a ^ b, a word at a time. */
static void bit_counts (const unsigned char *a, const unsigned char *b,
                        size_t len, sqlite3_int64 *both, sqlite3_int64 *either,
                        sqlite3_int64 *differ) {
  *both = *either = *differ = 0;
  size_t i = 0;
  for (; i + 8 <= len; i += 8) {
    uint64_t x, y;
    memcpy(&x, a + i, 8);
    memcpy(&y, b + i, 8);
    *both += popcount64(x & y);
    *either += popcount64(x | y);
    *differ += popcount64(x ^ y);
  }
  for (; i < len; i++) {
    *both += popcount64((uint64_t)(a[i] & b[i]));
    *either += popcount64((uint64_t)(a[i] | b[i]));
    *differ += popcount64((uint64_t)(a[i] ^ b[i]));
  }
}

static void hamming_distance_function (sqlite3_context *ctx, int argc,
                                       sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  const unsigned char *a, *b;
  size_t len;
  if (!read_bits(ctx, argv, &a, &b, &len)) return;
  sqlite3_int64 both, either, differ;
  bit_counts(a, b, len, &both, &either, &differ);
  sqlite3_result_int64(ctx, differ);
}

/* One minus the share of set bits the two have in common; 0 for two
 * vectors with no bit set. */
static void jaccard_distance_function (sqlite3_context *ctx, int argc,
                                       sqlite3_value **argv) {
  if (cosmic_any_null(argc, argv)) {
    sqlite3_result_null(ctx);
    return;
  }
  const unsigned char *a, *b;
  size_t len;
  if (!read_bits(ctx, argv, &a, &b, &len)) return;
  sqlite3_int64 both, either, differ;
  bit_counts(a, b, len, &both, &either, &differ);
  sqlite3_result_double(ctx, either == 0 ? 0.0
                                         : 1.0 - (double)both / (double)either);
}

struct function {
  const char *name;
  int arity;
  void (*call)(sqlite3_context *, int, sqlite3_value **);
};

/* TODO: pgvector's avg(vector) and sum(vector) aggregates, a centroid in
 * SQL; they wait on a caller that needs one. */
static const struct function functions[] = {
  {"vector", 1, vector_function},
  {"vector_text", 1, vector_text_function},
  {"vector_dims", 1, vector_dims_function},
  {"l2_distance", 2, l2_distance_function},
  {"inner_product", 2, inner_product_function},
  {"cosine_distance", 2, cosine_distance_function},
  {"l1_distance", 2, l1_distance_function},
  {"l2_normalize", 1, l2_normalize_function},
  {"subvector", 3, subvector_function},
  {"binary_quantize", 1, binary_quantize_function},
  {"hamming_distance", 2, hamming_distance_function},
  {"jaccard_distance", 2, jaccard_distance_function},
};

int cosmic_vector_functions (sqlite3 *db) {
  /* Pure arithmetic on their arguments, so innocuous: a database file's
   * own views, generated columns and expression indexes may use them,
   * which is how a stored `binary_quantize(embedding)` is indexed. */
  for (size_t i = 0; i < sizeof functions / sizeof *functions; i++) {
    int rc = sqlite3_create_function(
        db, functions[i].name, functions[i].arity,
        SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS, NULL,
        functions[i].call, NULL, NULL);
    if (rc != SQLITE_OK) return rc;
  }
  return cosmic_vector_blocks(db);
}
