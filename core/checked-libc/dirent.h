/* The checked core's <dirent.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <dirent.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_DIRENT_H)
#define COSMIC_CHECKED_LIBC_DIRENT_H
int closedir (DIR *) __attribute__((nonnull(1)));
int dirfd (DIR *) __attribute__((nonnull(1)));
DIR *opendir (const char *) __attribute__((nonnull(1)));
struct dirent *readdir (DIR *) __attribute__((nonnull(1)));
void rewinddir (DIR *) __attribute__((nonnull(1)));
#endif
