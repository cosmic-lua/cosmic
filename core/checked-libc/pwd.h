/* The checked core's <pwd.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <pwd.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_PWD_H)
#define COSMIC_CHECKED_LIBC_PWD_H
int getpwnam_r (const char *, struct passwd *, char *, size_t, struct passwd **) __attribute__((nonnull(1, 2, 3, 5)));
#endif
