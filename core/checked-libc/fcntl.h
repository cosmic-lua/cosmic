/* The checked core's <fcntl.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <fcntl.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_FCNTL_H)
#define COSMIC_CHECKED_LIBC_FCNTL_H
int open (const char *, int, ...) __attribute__((nonnull(1)));
int openat (int, const char *, int, ...) __attribute__((nonnull(2)));
#endif
