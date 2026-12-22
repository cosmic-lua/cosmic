/* The checked core's <sys/stat.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <sys/stat.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_SYS_STAT_H)
#define COSMIC_CHECKED_LIBC_SYS_STAT_H
int chmod (const char *, mode_t) __attribute__((nonnull(1)));
int fchmodat (int, const char *, mode_t, int) __attribute__((nonnull(2)));
int fstat (int, struct stat *) __attribute__((nonnull(2)));
int fstatat (int, const char *__restrict, struct stat *__restrict, int) __attribute__((nonnull(2, 3)));
int lstat (const char *__restrict, struct stat *__restrict) __attribute__((nonnull(1, 2)));
int mkdir (const char *, mode_t) __attribute__((nonnull(1)));
int mkdirat (int, const char *, mode_t) __attribute__((nonnull(2)));
int mkfifo (const char *, mode_t) __attribute__((nonnull(1)));
int stat (const char *__restrict, struct stat *__restrict) __attribute__((nonnull(1, 2)));
int utimensat (int, const char *, const struct timespec *, int) __attribute__((nonnull(2)));
#endif
