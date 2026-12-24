/* Regular expressions with Perl-style syntax and a guarantee of linear
 * time: a compiled program is a userdata, and a match runs a Pike VM
 * over the subject's UTF-8 text, so the time of a match is the subject's
 * length times the program's, whatever the pattern. */

#ifndef COSMIC_REGEX_H
#define COSMIC_REGEX_H

#include <stdbool.h>
#include <stddef.h>

#include "lua.h"

/* Opens the table that backs the [`cosmic.regex`] wrapper, registered
 * under the raw [`internal.cosmic.regex`] name. */
int cosmic_open_regex (lua_State *L);

/* A compiled pattern with its own scratch memory, for C callers such as
 * SQLite's REGEXP. One match at a time may use it. */
struct cosmic_regex;

/* Compiles `pattern` (`length` bytes) with `flags`, a string of i, m, s,
 * u and x. NULL with `*error` set to a static message and `*error_at` to
 * the 0-based byte it is about where the pattern is refused, or with
 * `*error` NULL where memory ran out. */
struct cosmic_regex *cosmic_regex_new (const char *pattern, size_t length,
                                       const char *flags, const char **error,
                                       size_t *error_at);

/* Whether `r` matches anywhere in `text` (`length` bytes, read as UTF-8,
 * under 2 GiB): 1 or 0, or -1 where `stopped`, asked now and then with
 * `asked`, said to stop. */
int cosmic_regex_test (struct cosmic_regex *r, const char *text, size_t length,
                       bool (*stopped)(void *asked), void *asked);

/* Frees `r`; NULL is none. */
void cosmic_regex_free (struct cosmic_regex *r);

#endif
