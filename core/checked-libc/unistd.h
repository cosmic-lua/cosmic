/* The checked core's <unistd.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <unistd.h>
#include "cosmic_fortify.h"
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
#ifdef COSMIC_FORTIFY
ssize_t cosmic_libc_read (int, void *, size_t) __asm__("read");
COSMIC_FORTIFY_FN ssize_t read (int fd, void *const to COSMIC_SIZED, size_t size) {
  if (size > COSMIC_OBJECT_SIZE(to)) __chk_fail();
  return cosmic_libc_read(fd, to, size);
}
ssize_t cosmic_libc_pread (int, void *, size_t, off_t) __asm__("pread");
COSMIC_FORTIFY_FN ssize_t pread (int fd, void *const to COSMIC_SIZED, size_t size, off_t at) {
  if (size > COSMIC_OBJECT_SIZE(to)) __chk_fail();
  return cosmic_libc_pread(fd, to, size, at);
}
char *cosmic_libc_getcwd (char *, size_t) __asm__("getcwd");
COSMIC_FORTIFY_FN char *getcwd (char *const to COSMIC_MEMBER_SIZED, size_t size) {
  if (size > COSMIC_MEMBER_SIZE(to)) __chk_fail();
  return cosmic_libc_getcwd(to, size);
}
ssize_t cosmic_libc_readlink (const char *__restrict, char *__restrict, size_t) __asm__("readlink");
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) ssize_t readlink (const char *__restrict path, char *const __restrict to COSMIC_MEMBER_SIZED,
                                                  size_t size) {
  if (size > COSMIC_MEMBER_SIZE(to)) __chk_fail();
  return cosmic_libc_readlink(path, to, size);
}
ssize_t cosmic_libc_readlinkat (int, const char *__restrict, char *__restrict, size_t) __asm__("readlinkat");
COSMIC_FORTIFY_FN __attribute__((__nonnull__(2, 3))) ssize_t readlinkat (int at, const char *__restrict path,
                                                    char *const __restrict to COSMIC_MEMBER_SIZED, size_t size) {
  if (size > COSMIC_MEMBER_SIZE(to)) __chk_fail();
  return cosmic_libc_readlinkat(at, path, to, size);
}
#endif
#endif
