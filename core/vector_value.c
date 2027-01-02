#include "vector_value.h"

#include <math.h>
#include <string.h>

#include "decimal.h"
#include "sqlite.h"

void cosmic_vector_release (struct vector *v) {
  sqlite3_free(v->owned);
  v->owned = NULL;
}

static const char *past_digits (const char *p) {
  while (*p >= '0' && *p <= '9') p++;
  return p;
}

/* The length of the decimal number at `p`, 0 for none. It is more lenient
 * than JSON: it also takes a leading `+` or `0`, `.5` and `1.`. */
static size_t number_length (const char *p) {
  const char *start = p;
  if (*p == '+' || *p == '-') p++;
  const char *whole = p;
  p = past_digits(p);
  size_t digits = (size_t)(p - whole);
  if (*p == '.') {
    const char *part = p + 1;
    p = past_digits(part);
    digits += (size_t)(p - part);
  }
  if (digits == 0) return 0;
  if (*p == 'e' || *p == 'E') {
    const char *power = p + 1;
    if (*power == '+' || *power == '-') power++;
    const char *end = past_digits(power);
    if (end != power) p = end;
  }
  return (size_t)(p - start);
}

/* Reads `[1, 2.5, -3e-2]`: a bracketed, comma-separated list of numbers.
 * Space is what JSON takes as such: a space, a tab, a line feed, a carriage
 * return. A number must be finite as a float, and there must be at least one. */
const char *cosmic_vector_parse_text (const char *text, struct vector *v) {
  const char *p = text;
  while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
  if (*p != '[') return "a vector's text starts with [";
  p++;
  size_t capacity = 16;
  float *out = sqlite3_malloc64(capacity * sizeof *out);
  if (out == NULL) return "out of memory";
  size_t n = 0;
  for (;;) {
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p == ']' && n == 0) {
      sqlite3_free(out);
      return "a vector has at least 1 dimension";
    }
    size_t length = number_length(p);
    double x = length == 0 ? 0 : cosmic_decimal_read(p, length);
    if (length == 0 || !isfinite(x) || !isfinite((float)x)) {
      sqlite3_free(out);
      return "a vector's text holds finite numbers";
    }
    if (n == MAX_DIMS) {
      sqlite3_free(out);
      return "a vector has at most 16000 dimensions";
    }
    if (n == capacity) {
      capacity *= 2;
      float *grown = sqlite3_realloc64(out, capacity * sizeof *out);
      if (grown == NULL) {
        sqlite3_free(out);
        return "out of memory";
      }
      out = grown;
    }
    out[n++] = (float)x;
    p += length;
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p == ',') {
      p++;
      continue;
    }
    if (*p == ']') {
      p++;
      break;
    }
    sqlite3_free(out);
    return "a vector's numbers are separated by commas and end with ]";
  }
  while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
  if (*p != '\0') {
    sqlite3_free(out);
    return "nothing may follow a vector's ]";
  }
  v->values = out;
  v->owned = out;
  v->dims = n;
  return NULL;
}

/* What [`cosmic_vector_read_value`] returns for memory the allocator refused, in place of
 * a message. */
const char cosmic_vector_out_of_memory[] = "out of memory";

/* Reads `value` as a vector, a blob of floats or its text. Returns NULL,
 * or why it is not one: `cosmic_vector_out_of_memory`, or a message. Nothing is held
 * when it returns a reason. */
const char *cosmic_vector_read_value (sqlite3_value *value, struct vector *v) {
  v->values = NULL;
  v->owned = NULL;
  v->dims = 0;
  const char *why = NULL;
  switch (sqlite3_value_type(value)) {
    case SQLITE_BLOB: {
      /* The length first: for a zeroblob it is reported without
       * expanding the blob, and the expansion is what can fail. */
      size_t len = (size_t)sqlite3_value_bytes(value);
      if (len % sizeof(float) != 0) {
        why = "a vector's blob is a whole number of 4-byte floats";
        break;
      }
      v->dims = len / sizeof(float);
      if (v->dims > MAX_DIMS) {
        why = "a vector has at most 16000 dimensions";
        break;
      }
      if (v->dims == 0) {
        why = "a vector has at least 1 dimension";
        break;
      }
      const void *data = sqlite3_value_blob(value);
      if (data == NULL) {
        /* A zeroblob that could not be expanded; the length said it
         * is not empty. */
        v->dims = 0;
        return cosmic_vector_out_of_memory;
      }
      if ((uintptr_t)data % _Alignof(float) == 0) {
        v->values = data;
      }
      else {
        /* SQLite's own values are malloc'd, so aligned: a table column is
         * copied out of its page (OP_Column), and a bound or computed
         * blob is held in a block of its own. This is for a virtual
         * table whose column is a static blob at an odd offset, which no
         * SQL in the tree reaches (cosmic/vector_sql_test.tl says so). */
        v->owned = sqlite3_malloc64(len);
        if (v->owned == NULL) return cosmic_vector_out_of_memory;
        memcpy(v->owned, data, len);
        v->values = v->owned;
      }
      break;
    }
    case SQLITE_TEXT: {
      const char *text = (const char *)sqlite3_value_text(value);
      if (text == NULL) return cosmic_vector_out_of_memory;
      /* The parser reads to the first NUL, so a text with one would be
       * read as only its head: `[1]` NUL junk is not the vector `[1]`. */
      if (strlen(text) != (size_t)sqlite3_value_bytes(value)) {
        why = "a vector's text holds no NUL";
        break;
      }
      why = cosmic_vector_parse_text(text, v);
      break;
    }
    default:
    why = "a vector is a blob of floats or a text like [1,2,3]";
    break;
  }
  return why;
}

/* Reads argument `value` as a vector, a blob of floats or its text. An
 * error is already the context's result when this returns false. */
bool cosmic_vector_read (sqlite3_context *ctx, sqlite3_value *value,
                         struct vector *v) {
  const char *why = cosmic_vector_read_value(value, v);
  if (why == cosmic_vector_out_of_memory) {
    sqlite3_result_error_nomem(ctx);
    return false;
  }
  if (why != NULL) {
    sqlite3_result_error(ctx, why, -1);
    return false;
  }
  return true;
}

/* Reads two vectors of the same dimensions; on false an error is the
 * result and nothing is held. */
bool cosmic_vector_read_pair (sqlite3_context *ctx, sqlite3_value **argv,
                              struct vector *a, struct vector *b) {
  if (!cosmic_vector_read(ctx, argv[0], a)) return false;
  if (!cosmic_vector_read(ctx, argv[1], b)) {
    cosmic_vector_release(a);
    return false;
  }
  if (a->dims != b->dims) {
    cosmic_vector_release(a);
    cosmic_vector_release(b);
    sqlite3_result_error(ctx, "the vectors have different dimensions", -1);
    return false;
  }
  return true;
}
