/* The checked core's <utime.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <utime.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_UTIME_H)
#define COSMIC_CHECKED_LIBC_UTIME_H
int utime (const char *, const struct utimbuf *) __attribute__((nonnull(1)));
#endif
