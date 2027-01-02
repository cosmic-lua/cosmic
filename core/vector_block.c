#include "vector_corpus.h"

#include <float.h>
#include <string.h>

#include "fail.h"
#include "lauxlib.h"
#include "memory.h"
#include "vector_value.h"
#include "words.h"

/* Packed blocks: many vectors of one dimension count and one storage in a
 * single blob, so a table of them has a row per block instead of a row
 * (and for a 3 KB vector, a page) per vector. A block is a corpus
 * serialized: the same buffers, in the same forms, so the corpus's kernels
 * score it in place and [`cosmic_vector_add_block`] copies it in.
 *
 * Layout, little-endian, every section starting at a multiple of 8:
 *   0   "VBLK"
 *   4   storage: 0 f32, 1 f16, 2 int8; then three zero bytes
 *   8   dims, u32
 *   12  count, u32
 *   16  ids: count int64
 *       inverse lengths: count float
 *       int8 only: count code_rows (scale, sum of squares, sum)
 *       the vectors back to back: count * dims numbers of the storage
 * and nothing after, so the length is a function of the header. */

_Static_assert(F32 == 0 && F16 == 1 && INT8 == 2, "a block stores the storage's number");

#define BLOCK_HEADER 16

static const unsigned char block_magic[4] = {'V', 'B', 'L', 'K'};

struct block_layout {
  uint64_t inverse;
  uint64_t codes;
  uint64_t data;
  uint64_t total;
};

static uint64_t pad8 (uint64_t n) {
  return (n + 7) & ~(uint64_t)7;
}

/* Where each section starts. `count` is at most 2^32 and `dims` 16000, so
 * nothing here overflows 64 bits; a block is held only where `total` is
 * within SQLite's limit on a value, or is a length in memory, so each fits
 * a size_t of 32 bits too. */
static struct block_layout layout_of (enum storage storage, uint64_t dims, uint64_t count) {
  struct block_layout l;
  l.inverse = BLOCK_HEADER + count * sizeof(int64_t);
  l.codes = pad8(l.inverse + count * sizeof(float));
  l.data = pad8(l.codes + (storage == INT8 ? count * sizeof(struct code_row) : 0));
  l.total = l.data + count * dims * element_size(storage);
  return l;
}

/* Reads `len` bytes at `bytes`, which are 8-aligned, as a block. Returns
 * NULL with `*b` the corpus the block serializes, for the scorers, or why
 * they are not one. That corpus owns nothing, and nothing is written
 * through it. The header and the length are held exactly, and each row's
 * own length and scale are held to be finite and not negative; the
 * vectors' numbers are not read (that is O(dims * count)), so a hand-made
 * block can hold a number a search scores as NaN, which ranks nowhere. */
static const char *block_view (const unsigned char *bytes, size_t len, struct corpus *b) {
  if (len < BLOCK_HEADER || memcmp(bytes, block_magic, sizeof block_magic) != 0) {
    return "not a vector block";
  }
  if (bytes[4] > INT8 || (bytes[5] | bytes[6] | bytes[7]) != 0) {
    return "a vector block's header is malformed";
  }
  memset(b, 0, sizeof *b);
  b->storage = (enum storage)bytes[4];
  uint32_t dims = cosmic_load_le32(bytes + 8);
  uint32_t count = cosmic_load_le32(bytes + 12);
  if (dims < 1 || dims > MAX_DIMS) return "a vector block has 1 to 16000 dimensions";
  struct block_layout l = layout_of(b->storage, dims, count);
  if (l.total != len) return "a vector block's length does not match its header";
  b->dims = dims;
  b->count = count;
  b->capacity = count;
  b->ids = (int64_t *)(void *)(bytes + BLOCK_HEADER);
  b->inverse = (float *)(void *)(bytes + l.inverse);
  b->codes = (struct code_row *)(void *)(bytes + l.codes);
  b->data = (void *)(bytes + l.data);
  for (size_t i = 0; i < b->count; i++) {
    if (!(b->inverse[i] >= 0.0f && isfinite(b->inverse[i]))) {
      return "a vector block holds a length that is not a number";
    }
    /* A scale over FLT_MAX / 127 would make a code stand for a number that
     * is not finite. */
    if (b->storage == INT8 && !(b->codes[i].scale >= 0.0f && b->codes[i].scale <= FLT_MAX / 127.0f)) {
      return "a vector block holds a scale out of range";
    }
  }
  return NULL;
}

/* The distance a hit's rank stands for, lower nearer, as the SQL
 * functions report it: the negative inner product (pgvector's `<#>`),
 * `cosine_distance` (NULL, as `has` false, for a vector without a
 * direction) and `l2_distance`. */
static double block_distance (enum metric metric, double rank, bool *has) {
  *has = true;
  switch (metric) {
    case INNER_PRODUCT: return 0.0 - rank;
    case COSINE: {
      if (rank == -INFINITY) {
        *has = false;
        return 0.0;
      }
      return 0.0 - rank;
    }
    default: return sqrt(-rank);
  }
}

/* vector_block(id, vector [, storage]), an aggregate: the block of its
 * rows, a blob, or NULL for none. The rows are held as they arrive in
 * the buffers of the block, converted to the storage as a corpus does,
 * and assembled once at the end. */
struct block_state {
  bool failed;
  bool started;
  enum storage storage;
  size_t dims;
  size_t count;
  size_t capacity;
  int64_t *ids;
  float *inverse;
  struct code_row *codes;
  unsigned char *data;
};

static void block_release (struct block_state *s) {
  cosmic_free(s->ids);
  cosmic_free(s->inverse);
  cosmic_free(s->codes);
  cosmic_free(s->data);
  s->ids = NULL;
  s->inverse = NULL;
  s->codes = NULL;
  s->data = NULL;
}

static void block_fail (sqlite3_context *ctx, struct block_state *s, const char *why) {
  s->failed = true;
  sqlite3_result_error(ctx, why, -1);
}

/* Resizes `*buffer` to `bytes`, keeping it as it was where the allocator
 * refuses. */
static bool resize (void **buffer, size_t bytes) {
  void *grown = cosmic_realloc(*buffer, bytes);
  if (grown == NULL) return false;
  *buffer = grown;
  return true;
}

/* Room for one more row, within SQLite's length limit on a value. */
static bool block_grow (sqlite3_context *ctx, struct block_state *s) {
  if (s->count < s->capacity) return true;
  uint64_t limit = (uint64_t)sqlite3_limit(sqlite3_context_db_handle(ctx), SQLITE_LIMIT_LENGTH, -1);
  if (layout_of(s->storage, s->dims, s->count + 1).total > limit) {
    block_fail(ctx, s, "a vector block would be longer than SQLite allows a value to be");
    return false;
  }
  size_t grown = s->capacity == 0 ? 16 : s->capacity * 2;
  if (layout_of(s->storage, s->dims, grown).total > limit) grown = s->count + 1;
  bool ok = resize((void **)&s->ids, grown * sizeof *s->ids)
            && resize((void **)&s->inverse, grown * sizeof *s->inverse)
            && (s->storage != INT8 || resize((void **)&s->codes, grown * sizeof *s->codes))
            && resize((void **)&s->data, grown * s->dims * element_size(s->storage));
  if (!ok) {
    s->failed = true;
    sqlite3_result_error_nomem(ctx);
    return false;
  }
  s->capacity = grown;
  return true;
}

static void block_step (sqlite3_context *ctx, int argc, sqlite3_value **argv) {
  struct block_state *s = sqlite3_aggregate_context(ctx, sizeof *s);
  if (s == NULL) {
    sqlite3_result_error_nomem(ctx);
    return;
  }
  if (s->failed) return;
  /* A row without a vector is left out, as an aggregate leaves a NULL. */
  if (sqlite3_value_type(argv[1]) == SQLITE_NULL) return;
  if (sqlite3_value_type(argv[0]) != SQLITE_INTEGER) {
    block_fail(ctx, s, "vector_block wants an integer id");
    return;
  }
  enum storage storage = F32;
  if (argc == 3) {
    const char *name = sqlite3_value_type(argv[2]) == SQLITE_TEXT
                           ? (const char *)sqlite3_value_text(argv[2])
                           : NULL;
    if (!cosmic_vector_storage_named(name, &storage)) {
      block_fail(ctx, s, cosmic_vector_not_a_storage);
      return;
    }
  }
  if (s->started && storage != s->storage) {
    block_fail(ctx, s, "a block holds one storage");
    return;
  }
  struct vector v;
  const char *why = cosmic_vector_read_value(argv[1], &v);
  if (why == cosmic_vector_out_of_memory) {
    s->failed = true;
    sqlite3_result_error_nomem(ctx);
    return;
  }
  if (why != NULL) {
    block_fail(ctx, s, why);
    return;
  }
  if (s->started && v.dims != s->dims) {
    cosmic_vector_release(&v);
    block_fail(ctx, s, "the vectors have different dimensions");
    return;
  }
  for (size_t i = 0; i < v.dims; i++) {
    if (!isfinite(v.values[i])) {
      cosmic_vector_release(&v);
      block_fail(ctx, s, "a vector holds finite numbers");
      return;
    }
    if (storage == F16 && !(fabsf(v.values[i]) < HALF_LIMIT)) {
      cosmic_vector_release(&v);
      block_fail(ctx, s, "a half-precision vector holds numbers under 65520 in magnitude");
      return;
    }
  }
  if (!s->started) {
    s->started = true;
    s->storage = storage;
    s->dims = v.dims;
  }
  if (!block_grow(ctx, s)) {
    cosmic_vector_release(&v);
    return;
  }
  struct corpus rows;
  memset(&rows, 0, sizeof rows);
  rows.dims = s->dims;
  rows.storage = s->storage;
  rows.data = s->data;
  rows.codes = s->codes;
  double length = cosmic_vector_store_row(&rows, s->count, v.values);
  s->inverse[s->count] = inverse_of(length);
  s->ids[s->count] = sqlite3_value_int64(argv[0]);
  s->count++;
  cosmic_vector_release(&v);
}

static void block_final (sqlite3_context *ctx) {
  struct block_state *s = sqlite3_aggregate_context(ctx, 0);
  if (s == NULL) {
    sqlite3_result_null(ctx);
    return;
  }
  if (s->failed || s->count == 0) {
    if (!s->failed) sqlite3_result_null(ctx);
    block_release(s);
    return;
  }
  struct block_layout l = layout_of(s->storage, s->dims, s->count);
  unsigned char *out = cosmic_calloc(1, (size_t)l.total);
  if (out == NULL) {
    sqlite3_result_error_nomem(ctx);
    block_release(s);
    return;
  }
  /* Zeroed, so the header's reserved bytes and the padding between the
   * sections are, and a block is the same bytes whenever it is made. */
  memcpy(out, block_magic, sizeof block_magic);
  out[4] = (unsigned char)s->storage;
  cosmic_store_le32(out + 8, (uint32_t)s->dims);
  cosmic_store_le32(out + 12, (uint32_t)s->count);
  memcpy(out + BLOCK_HEADER, s->ids, s->count * sizeof *s->ids);
  memcpy(out + l.inverse, s->inverse, s->count * sizeof *s->inverse);
  if (s->storage == INT8) memcpy(out + l.codes, s->codes, s->count * sizeof *s->codes);
  memcpy(out + l.data, s->data, (size_t)(l.total - l.data));
  block_release(s);
  sqlite3_result_blob64(ctx, out, l.total, cosmic_free);
}

/* vector_block_search(block, query, k [, metric]), a table-valued
 * function: the (at most) k rows of `block` nearest to `query`, as
 * (id, distance) in order of distance, ties to the lower id. */
enum { HIDDEN_BLOCK, HIDDEN_QUERY, HIDDEN_K, HIDDEN_METRIC, HIDDEN_COUNT };

/* The first two columns are what a query yields. */
enum { COLUMN_ID, COLUMN_DISTANCE, COLUMN_HIDDEN };

struct block_hit {
  int64_t id;
  double distance;
  bool has_distance;
};

struct block_cursor {
  sqlite3_vtab_cursor base;
  struct block_hit *hits;
  size_t count;
  size_t at;
  sqlite3_int64 k;
  const char *metric;
};

static int block_connect (sqlite3 *db, void *aux, int argc, const char *const *argv,
                          sqlite3_vtab **out, char **error) {
  (void)aux;
  (void)argc;
  (void)argv;
  (void)error;
  int rc = sqlite3_declare_vtab(
      db, "CREATE TABLE x(id INTEGER, distance REAL, block HIDDEN, query HIDDEN, k HIDDEN, "
          "metric HIDDEN)");
  if (rc != SQLITE_OK) return rc;
  /* Pure arithmetic on its arguments, like the functions: a view in a
   * database file may use it. */
  sqlite3_vtab_config(db, SQLITE_VTAB_INNOCUOUS);
  sqlite3_vtab *vtab = cosmic_malloc(sizeof *vtab);
  if (vtab == NULL) return SQLITE_NOMEM;
  memset(vtab, 0, sizeof *vtab);
  *out = vtab;
  return SQLITE_OK;
}

static int block_disconnect (sqlite3_vtab *vtab) {
  cosmic_free(vtab);
  return SQLITE_OK;
}

/* The block, query and k must be given as equalities a join can supply;
 * the metric may be. Anything else the planner tried is refused, so it
 * plans the block's table first. */
static int block_best_index (sqlite3_vtab *vtab, sqlite3_index_info *info) {
  (void)vtab;
  int found[HIDDEN_COUNT];
  for (int i = 0; i < HIDDEN_COUNT; i++) found[i] = -1;
  int unusable = 0;
  for (int i = 0; i < info->nConstraint; i++) {
    const struct sqlite3_index_constraint *k = info->aConstraint + i;
    if (k->iColumn < COLUMN_HIDDEN || k->op != SQLITE_INDEX_CONSTRAINT_EQ) continue;
    if (!k->usable) {
      unusable = 1;
      continue;
    }
    found[k->iColumn - COLUMN_HIDDEN] = i;
  }
  if (unusable || found[HIDDEN_BLOCK] < 0 || found[HIDDEN_QUERY] < 0 || found[HIDDEN_K] < 0) {
    return SQLITE_CONSTRAINT;
  }
  int argument = 0, mask = 0;
  for (int i = 0; i < HIDDEN_COUNT; i++) {
    if (found[i] < 0) continue;
    info->aConstraintUsage[found[i]].argvIndex = ++argument;
    info->aConstraintUsage[found[i]].omit = 1;
    mask |= 1 << i;
  }
  info->idxNum = mask;
  info->estimatedCost = 100.0;
  info->estimatedRows = 10;
  return SQLITE_OK;
}

static int block_open (sqlite3_vtab *vtab, sqlite3_vtab_cursor **out) {
  (void)vtab;
  struct block_cursor *cursor = cosmic_malloc(sizeof *cursor);
  if (cursor == NULL) return SQLITE_NOMEM;
  memset(cursor, 0, sizeof *cursor);
  *out = &cursor->base;
  return SQLITE_OK;
}

static void block_clear (struct block_cursor *cursor) {
  cosmic_free(cursor->hits);
  cursor->hits = NULL;
  cursor->count = 0;
  cursor->at = 0;
}

static int block_close (sqlite3_vtab_cursor *base) {
  struct block_cursor *cursor = (struct block_cursor *)base;
  block_clear(cursor);
  cosmic_free(cursor);
  return SQLITE_OK;
}

/* Makes `why` the statement's error. */
static int block_error (sqlite3_vtab_cursor *base, const char *why) {
  sqlite3_free(base->pVtab->zErrMsg);
  base->pVtab->zErrMsg = sqlite3_mprintf("%s", why);
  return base->pVtab->zErrMsg == NULL ? SQLITE_NOMEM : SQLITE_ERROR;
}

/* Reads the block, whose blob is `value`; it is copied if it is not
 * 8-aligned (SQLite's own values are, so that is for a virtual table
 * whose column is a blob at an odd offset). `*owned` is what to free. */
static const char *block_of_value (sqlite3_value *value, struct corpus *b, void **owned) {
  *owned = NULL;
  if (sqlite3_value_type(value) != SQLITE_BLOB) return "a vector block is a blob";
  size_t len = (size_t)sqlite3_value_bytes(value);
  const void *bytes = sqlite3_value_blob(value);
  if (bytes == NULL) return len == 0 ? "not a vector block" : cosmic_vector_out_of_memory;
  if ((uintptr_t)bytes % 8 != 0) {
    *owned = cosmic_malloc(len);
    if (*owned == NULL) return cosmic_vector_out_of_memory;
    memcpy(*owned, bytes, len);
    bytes = *owned;
  }
  return block_view(bytes, len, b);
}

/* TODO: once a caller's packed scan is bound by preparing its query: keep
 * the prepared query (read, checked and, for int8, quantized) between the
 * blocks of a statement. A prototype that did gained about 5% of an int8
 * scan of 768 dimensions in 64 KB pages, within the noise of the VM it
 * was measured on.
 *
 * TODO: once a caller searches more blocks than a full scan suits: give a
 * block a bit vector per row beside its vectors, so that
 * `vector_block_search` can take a `candidates` count as a corpus search
 * does. */
static int block_filter (sqlite3_vtab_cursor *base, int mask, const char *index_string, int argc,
                         sqlite3_value **argv) {
  (void)index_string;
  (void)argc;
  struct block_cursor *cursor = (struct block_cursor *)base;
  block_clear(cursor);
  sqlite3_value *given[HIDDEN_COUNT] = {0};
  for (int i = 0, next = 0; i < HIDDEN_COUNT; i++) {
    if (mask & (1 << i)) given[i] = argv[next++];
  }
  /* A NULL block, query or k yields no rows, as the functions return NULL. */
  for (int i = 0; i < HIDDEN_K + 1; i++) {
    if (sqlite3_value_type(given[i]) == SQLITE_NULL) return SQLITE_OK;
  }
  if (sqlite3_value_type(given[HIDDEN_K]) != SQLITE_INTEGER) {
    return block_error(base, "k is an integer");
  }
  sqlite3_int64 k = sqlite3_value_int64(given[HIDDEN_K]);
  if (k < 1) return block_error(base, "k is at least 1");
  enum metric metric = INNER_PRODUCT;
  if (given[HIDDEN_METRIC] != NULL) {
    const char *name = sqlite3_value_type(given[HIDDEN_METRIC]) == SQLITE_TEXT
                           ? (const char *)sqlite3_value_text(given[HIDDEN_METRIC])
                           : NULL;
    if (!cosmic_vector_metric_named(name, &metric)) return block_error(base, cosmic_vector_not_a_metric);
  }
  cursor->k = k;
  cursor->metric = cosmic_vector_metric_names[metric];
  struct corpus block;
  void *owned_block;
  const char *why = block_of_value(given[HIDDEN_BLOCK], &block, &owned_block);
  if (why != NULL) {
    cosmic_free(owned_block);
    return why == cosmic_vector_out_of_memory ? SQLITE_NOMEM : block_error(base, why);
  }
  struct vector query;
  why = cosmic_vector_read_value(given[HIDDEN_QUERY], &query);
  bool read = why == NULL;
  if (read && query.dims != block.dims) why = "the query's dimensions are not the block's";
  if (why == NULL && !all_finite(query.values, query.dims)) why = "a vector holds finite numbers";
  if (why != NULL) {
    if (read) cosmic_vector_release(&query);
    cosmic_free(owned_block);
    if (why == cosmic_vector_out_of_memory) return SQLITE_NOMEM;
    return block_error(base, why);
  }
  size_t limit = (uint64_t)k < block.count ? (size_t)k : block.count;
  struct query asked;
  void *codes = NULL;
  struct hit *items = NULL;
  struct block_hit *hits = NULL;
  bool fits_all = true;
  if (block.storage == INT8) {
    codes = cosmic_malloc(2 * block.dims + 1);
    fits_all = codes != NULL;
  }
  items = cosmic_malloc((limit + 1) * sizeof *items);
  hits = cosmic_malloc((limit + 1) * sizeof *hits);
  fits_all = fits_all && items != NULL && hits != NULL;
  int rc = SQLITE_OK;
  if (!fits_all) {
    rc = SQLITE_NOMEM;
  }
  else {
    cosmic_vector_query_init(&asked, query.values, block.dims, block.storage, codes);
    struct heap heap = {items, 0, limit};
    struct rows rows = {block.count, NULL, NULL};
    if (!cosmic_vector_scan(&block, &rows, &asked, metric, true, &heap)) {
      rc = block_error(base, "interrupted");
      if (rc == SQLITE_ERROR) rc = SQLITE_INTERRUPT;
    }
    else {
      cursor->count = heap.size;
      while (heap.size > 0) {
        struct block_hit *out = hits + (heap.size - 1);
        struct hit worst = cosmic_vector_pop_worst(&heap);
        out->id = worst.id;
        out->distance = block_distance(metric, worst.key, &out->has_distance);
      }
      cursor->hits = hits;
      hits = NULL;
    }
  }
  cosmic_free(hits);
  cosmic_free(items);
  cosmic_free(codes);
  cosmic_vector_release(&query);
  cosmic_free(owned_block);
  return rc;
}

static int block_next (sqlite3_vtab_cursor *base) {
  ((struct block_cursor *)base)->at++;
  return SQLITE_OK;
}

static int block_eof (sqlite3_vtab_cursor *base) {
  const struct block_cursor *cursor = (struct block_cursor *)base;
  return cursor->at >= cursor->count;
}

static int block_column (sqlite3_vtab_cursor *base, sqlite3_context *ctx, int column) {
  const struct block_cursor *cursor = (struct block_cursor *)base;
  const struct block_hit *hit = cursor->hits + cursor->at;
  if (column == COLUMN_ID) sqlite3_result_int64(ctx, hit->id);
  else if (column == COLUMN_DISTANCE && hit->has_distance) sqlite3_result_double(ctx, hit->distance);
  /* The arguments read back as they were given, for a WHERE on one that
   * the planner did not take as the argument; the block and the query
   * are too large to keep, and read NULL. */
  else if (column == COLUMN_HIDDEN + HIDDEN_K) sqlite3_result_int64(ctx, cursor->k);
  else if (column == COLUMN_HIDDEN + HIDDEN_METRIC) {
    sqlite3_result_text(ctx, cursor->metric, -1, SQLITE_STATIC);
  }
  return SQLITE_OK;
}

static int block_rowid (sqlite3_vtab_cursor *base, sqlite3_int64 *rowid) {
  *rowid = (sqlite3_int64)((struct block_cursor *)base)->at;
  return SQLITE_OK;
}

static sqlite3_module block_module = {
  .iVersion = 0,
  .xConnect = block_connect,
  .xBestIndex = block_best_index,
  .xDisconnect = block_disconnect,
  .xDestroy = block_disconnect,
  .xOpen = block_open,
  .xClose = block_close,
  .xFilter = block_filter,
  .xNext = block_next,
  .xEof = block_eof,
  .xColumn = block_column,
  .xRowid = block_rowid,
};

int cosmic_vector_blocks (sqlite3 *db) {
  /* Aggregates of the same kind as the functions: pure, so innocuous. */
  const int flags = SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS;
  int rc = sqlite3_create_function(db, "vector_block", 2, flags, NULL, NULL, block_step,
                                   block_final);
  if (rc == SQLITE_OK) {
    rc = sqlite3_create_function(db, "vector_block", 3, flags, NULL, NULL, block_step,
                                 block_final);
  }
  if (rc == SQLITE_OK) rc = sqlite3_create_module(db, "vector_block_search", &block_module, NULL);
  return rc;
}

/* The block `blob` (argument `arg`) holds, 8-aligned: copied into a
 * pushed userdata where the string is not. Returns NULL, or why it is not
 * a block. */
static const char *lua_block (lua_State *L, int arg, struct corpus *b) {
  size_t len;
  const char *s = luaL_checklstring(L, arg, &len);
  if ((uintptr_t)s % 8 != 0) {
    void *copy = lua_newuserdatauv(L, len + 1, 0);
    memcpy(copy, s, len);
    s = copy;
  }
  return block_view((const unsigned char *)s, len, b);
}

/* block_info(blob): the dimensions, storage name and count of a block,
 * or `nil` and why it is not one. */
int cosmic_vector_block_info (lua_State *L) {
  struct corpus b;
  const char *why = lua_block(L, 1, &b);
  if (why != NULL) return cosmic_refused(L, why);
  lua_pushinteger(L, (lua_Integer)b.dims);
  lua_pushstring(L, cosmic_vector_storage_names[b.storage]);
  lua_pushinteger(L, (lua_Integer)b.count);
  return 3;
}

/* Whether every number of the block's vectors is under `limit` in
 * magnitude (`INFINITY` asks for finite ones). An int8 block's are
 * widened a row at a time through `scratch`. */
static bool numbers_below (const struct corpus *b, float limit, float *scratch) {
  size_t n = b->count * b->dims;
  unsigned bad = 0;
  if (b->storage == F32) {
    const float *v = b->data;
    for (size_t i = 0; i < n; i++) bad |= !(fabsf(v[i]) < limit);
  }
  else if (b->storage == F16) {
    const half *v = b->data;
    for (size_t i = 0; i < n; i++) bad |= !(fabsf((float)v[i]) < limit);
  }
  else {
    for (size_t row = 0; row < b->count; row++) {
      const float *v = cosmic_vector_row_floats(b, row, scratch);
      for (size_t i = 0; i < b->dims; i++) bad |= !(fabsf(v[i]) < limit);
    }
  }
  return bad == 0;
}

/* Whether each row of an int8 block holds the sums its header claims, the
 * sum of its codes and of their squares, and no code of -128: the scorers'
 * bounds, and the VNNI kernels' correction, hold for codes from -127 to
 * 127 and the true sum. */
static bool codes_consistent (const struct corpus *b) {
  for (size_t row = 0; row < b->count; row++) {
    const int8_t *v = (const int8_t *)b->data + row * b->dims;
    int32_t sum = 0;
    uint32_t squares = 0;
    for (size_t i = 0; i < b->dims; i++) {
      if (v[i] < -127) return false;
      sum += v[i];
      squares += (uint32_t)(v[i] * v[i]);
    }
    if (sum != b->codes[row].sum || squares != b->codes[row].sumsq) return false;
  }
  return true;
}

/* The sign bits of stored row `row` as `quantize` makes them from the f32
 * numbers, read from the stored form: a block has no f32. */
#define PACK_SIGNS(positive) \
  for (; i + 8 <= dims; i += 8) { \
    unsigned byte = 0; \
    for (size_t k = 0; k < 8; k++) byte |= (unsigned)(positive) << (7 - k); \
    bits[i / 8] = (unsigned char)byte; \
  } \
  if (i < dims) { \
    unsigned byte = 0; \
    for (size_t k = 0; i + k < dims; k++) byte |= (unsigned)(positive) << (7 - k); \
    bits[i / 8] = (unsigned char)byte; \
  }

static void quantize_stored (const struct corpus *c, size_t row, unsigned char *bits) {
  size_t dims = c->dims, i = 0;
  if (c->storage == F16) {
    const half *v = (const half *)c->data + row * dims;
    PACK_SIGNS((float)v[i + k] > 0.0f)
  }
  else {
    /* A code is positive where the number it stands for is: the scale is
     * not negative. */
    const int8_t *v = (const int8_t *)c->data + row * dims;
    PACK_SIGNS(v[i + k] > 0)
  }
}

/* corpus:add_block(blob): appends every vector of a block, converting
 * them to the corpus's storage when it differs, and computing the lengths
 * cosine reads from the numbers rather than taking the block's. Raises on a blob that is
 * not a block, one of other dimensions, a block of numbers that are not
 * finite, an int8 block whose sums are not its codes' (for an int8
 * corpus), and, for an f16 corpus, a number of 65520 or more in
 * magnitude; the corpus is as it was then. A quantized corpus makes its
 * bit vectors from the stored numbers, as a block holds no f32 to read
 * them from. */
int cosmic_vector_add_block (lua_State *L) {
  struct corpus *c = cosmic_vector_corpus(L, 1);
  struct corpus b;
  const char *why = lua_block(L, 2, &b);
  if (why != NULL) return luaL_argerror(L, 2, why);
  luaL_argcheck(L, b.dims == c->dims, 2, "the block's dimensions are not the corpus's");
  if (b.count == 0) return 0;
  size_t dims = c->dims;
  float *scratch = lua_newuserdatauv(L, dims * sizeof *scratch + 1, 0);
  /* What a corpus would have refused, found before anything is changed.
   * int8 codes copied as they are have no number to refuse, but the sums
   * the scorers read beside them must be the codes' own. */
  if (b.storage == INT8 && c->storage == INT8) {
    luaL_argcheck(L, codes_consistent(&b), 2, "a vector block's code sums are not its codes'");
  }
  else {
    luaL_argcheck(L, numbers_below(&b, INFINITY, scratch), 2, "a vector holds finite numbers");
    luaL_argcheck(L, c->storage != F16 || b.storage == F16
                         || numbers_below(&b, HALF_LIMIT, scratch),
                  2, "a half-precision vector holds numbers under 65520 in magnitude");
  }
  cosmic_vector_reserve(L, c, b.count);
  if (b.storage == c->storage) {
    size_t at = c->count, element = element_size(b.storage);
    memcpy(c->ids + at, b.ids, b.count * sizeof *b.ids);
    if (b.storage == INT8) memcpy(c->codes + at, b.codes, b.count * sizeof *b.codes);
    memcpy((unsigned char *)c->data + at * dims * element, b.data, b.count * dims * element);
    c->count += b.count;
    /* The lengths are the corpus's own to compute, from the numbers it now
     * holds, as `add` does: a block's are read by its search alone. */
    for (size_t row = at; row < c->count; row++) {
      c->inverse[row] = inverse_of(cosmic_vector_stored_length(c, row));
    }
    if (c->storage != F32) {
      for (size_t row = at; row < c->count; row++) {
        quantize_stored(c, row, c->bits + row * c->bytes);
      }
      c->bits_built = c->count;
    }
  }
  else {
    for (size_t row = 0; row < b.count; row++) {
      cosmic_vector_append_row(c, b.ids[row], cosmic_vector_row_floats(&b, row, scratch));
    }
  }
  return 0;
}
