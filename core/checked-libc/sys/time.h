/* The checked core's <sys/time.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <sys/time.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_SYS_TIME_H)
#define COSMIC_CHECKED_LIBC_SYS_TIME_H
int gettimeofday (struct timeval *__restrict, void *__restrict) __attribute__((nonnull(1)));
int utimes (const char *, const struct timeval *) __attribute__((nonnull(1)));
#endif
