/* The checked core's <time.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <time.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_TIME_H)
#define COSMIC_CHECKED_LIBC_TIME_H
/* Their types are POSIX's, which musl's C header declares only for
 * a file that asks for POSIX. */
#if defined(_POSIX_SOURCE) || defined(_POSIX_C_SOURCE) || defined(_XOPEN_SOURCE) || \
    defined(_GNU_SOURCE) || defined(_BSD_SOURCE)
int clock_gettime (clockid_t, struct timespec *) __attribute__((nonnull(2)));
#endif
#endif
