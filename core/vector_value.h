/* A vector as SQL gives one: a blob of floats, or its text. */

#ifndef COSMIC_VECTOR_VALUE_H
#define COSMIC_VECTOR_VALUE_H

#include <stdbool.h>
#include <stddef.h>

#include "sqlite3.h"

/* A vector as the functions below read one: its floats, aligned, and
 * whether they were copied (and so are freed with sqlite3_free). Every
 * target cosmic ships is little-endian, so a blob's bytes are the floats
 * themselves. */
struct vector {
  const float *values;
  size_t dims;
  float *owned;
};

/* The most dimensions a vector may have, pgvector's limit: enough for any
 * embedding a model writes, and a bound on what a text may make us
 * allocate. */
#define MAX_DIMS 16000

/* Frees what `v` holds. */
void cosmic_vector_release (struct vector *v);

/* Reads `[1, 2.5, -3e-2]`: a bracketed, comma-separated list of numbers.
 * Space is what JSON takes as such: a space, a tab, a line feed, a carriage
 * return. A number must be finite as a float, and there must be at least one. */
const char *cosmic_vector_parse_text (const char *text, struct vector *v);

/* What [`cosmic_vector_read_value`] returns for memory the allocator refused,
 * in place of a message. */
extern const char cosmic_vector_out_of_memory[];

/* Reads `value` as a vector, a blob of floats or its text. Returns NULL,
 * or why it is not one: `cosmic_vector_out_of_memory`, or a message. Nothing
 * is held when it returns a reason. */
const char *cosmic_vector_read_value (sqlite3_value *value, struct vector *v);

/* Reads argument `value` as a vector, a blob of floats or its text. An
 * error is already the context's result when this returns false. */
bool cosmic_vector_read (sqlite3_context *ctx, sqlite3_value *value,
                         struct vector *v);

/* Reads two vectors of the same dimensions; on false an error is the
 * result and nothing is held. */
bool cosmic_vector_read_pair (sqlite3_context *ctx, sqlite3_value **argv,
                              struct vector *a, struct vector *b);

#endif
