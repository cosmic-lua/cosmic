/* The checked core's <strings.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <strings.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_STRINGS_H)
#define COSMIC_CHECKED_LIBC_STRINGS_H
int bcmp (const void *, const void *, size_t) __attribute__((nonnull(1, 2)));
int strcasecmp (const char *, const char *) __attribute__((nonnull(1, 2)));
int strncasecmp (const char *, const char *, size_t) __attribute__((nonnull(1, 2)));
#endif
