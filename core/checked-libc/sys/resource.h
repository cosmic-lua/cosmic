/* The checked core's <sys/resource.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <sys/resource.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_SYS_RESOURCE_H)
#define COSMIC_CHECKED_LIBC_SYS_RESOURCE_H
int getrlimit (int, struct rlimit *) __attribute__((nonnull(2)));
int setrlimit (int, const struct rlimit *) __attribute__((nonnull(2)));
#endif
