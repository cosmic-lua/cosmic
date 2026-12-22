/* The checked core's <stdlib.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <stdlib.h>
#include "cosmic_fortify.h"
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_STDLIB_H)
#define COSMIC_CHECKED_LIBC_STDLIB_H
int atexit (void (*)(void)) __attribute__((nonnull(1)));
int atoi (const char *) __attribute__((nonnull(1)));
void *bsearch (const void *, const void *, size_t, size_t, int (*)(const void *, const void *)) __attribute__((nonnull(1, 2, 5)));
char *getenv (const char *) __attribute__((nonnull(1)));
char *mkdtemp (char *) __attribute__((nonnull(1)));
int mkostemp (char *, int) __attribute__((nonnull(1)));
int mkstemp (char *) __attribute__((nonnull(1)));
void qsort (void *, size_t, size_t, int (*)(const void *, const void *)) __attribute__((nonnull(1, 4)));
int setenv (const char *, const char *, int) __attribute__((nonnull(2)));
double strtod (const char *, char **) __attribute__((nonnull(1)));
long strtol (const char *, char **, int) __attribute__((nonnull(1)));
unsigned long strtoul (const char *, char **, int) __attribute__((nonnull(1)));
unsigned long long strtoull (const char *, char **, int) __attribute__((nonnull(1)));
int unsetenv (const char *) __attribute__((nonnull(1)));
#if defined(COSMIC_FORTIFY) && (defined(_XOPEN_SOURCE) || defined(_GNU_SOURCE) || defined(_BSD_SOURCE))
char *cosmic_libc_realpath (const char *__restrict, char *__restrict) __asm__("realpath");
/* A buffer given is written up to PATH_MAX, Linux's 4096. */
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1))) char *realpath (const char *__restrict path, char *const __restrict to COSMIC_MEMBER_SIZED) {
  if (to != 0 && COSMIC_MEMBER_SIZE(to) < 4096) __chk_fail();
  return cosmic_libc_realpath(path, to);
}
#endif
#endif
