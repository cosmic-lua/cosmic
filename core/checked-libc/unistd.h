/* The checked core's <unistd.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see build.zig's checkedLibc). */
#include_next <unistd.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_UNISTD_H)
#define COSMIC_CHECKED_LIBC_UNISTD_H
int access (const char *, int) __attribute__((nonnull(1)));
int chdir (const char *) __attribute__((nonnull(1)));
int chown (const char *, uid_t, gid_t) __attribute__((nonnull(1)));
int chroot (const char *) __attribute__((nonnull(1)));
int execve (const char *, char *const *, char *const *) __attribute__((nonnull(1, 2)));
int faccessat (int, const char *, int, int) __attribute__((nonnull(2)));
int fchownat (int, const char *, uid_t, gid_t, int) __attribute__((nonnull(2)));
int gethostname (char *, size_t) __attribute__((nonnull(1)));
int lchown (const char *, uid_t, gid_t) __attribute__((nonnull(1)));
int linkat (int, const char *, int, const char *, int) __attribute__((nonnull(2, 4)));
long pathconf (const char *, int) __attribute__((nonnull(1)));
ssize_t readlink (const char *__restrict, char *__restrict, size_t) __attribute__((nonnull(1, 2)));
ssize_t readlinkat (int, const char *__restrict, char *__restrict, size_t) __attribute__((nonnull(2, 3)));
int rmdir (const char *) __attribute__((nonnull(1)));
int symlink (const char *, const char *) __attribute__((nonnull(1, 2)));
int symlinkat (const char *, int, const char *) __attribute__((nonnull(1, 3)));
int truncate (const char *, off_t) __attribute__((nonnull(1)));
int ttyname_r (int, char *, size_t) __attribute__((nonnull(2)));
int unlink (const char *) __attribute__((nonnull(1)));
int unlinkat (int, const char *, int) __attribute__((nonnull(2)));
#endif
