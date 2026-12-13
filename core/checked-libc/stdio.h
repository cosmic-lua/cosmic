/* The checked core's <stdio.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see build.zig's checkedLibc). */
#include_next <stdio.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_STDIO_H)
#define COSMIC_CHECKED_LIBC_STDIO_H
void clearerr (FILE *) __attribute__((nonnull(1)));
int fclose (FILE *) __attribute__((nonnull(1)));
int feof (FILE *) __attribute__((nonnull(1)));
int ferror (FILE *) __attribute__((nonnull(1)));
char *fgets (char *__restrict, int, FILE *__restrict) __attribute__((nonnull(3)));
int fileno (FILE *) __attribute__((nonnull(1)));
int fprintf (FILE *__restrict, const char *__restrict, ...) __attribute__((nonnull(1)));
int fputc (int, FILE *) __attribute__((nonnull(2)));
int fputs (const char *__restrict, FILE *__restrict) __attribute__((nonnull(2)));
size_t fread (void *, size_t, size_t, FILE *) __attribute__((nonnull(4)));
FILE *freopen (const char *__restrict, const char *__restrict, FILE *__restrict) __attribute__((nonnull(3)));
int fseek (FILE *, long, int) __attribute__((nonnull(1)));
long ftell (FILE *) __attribute__((nonnull(1)));
size_t fwrite (const void *, size_t, size_t, FILE *) __attribute__((nonnull(4)));
int getc (FILE *) __attribute__((nonnull(1)));
int setvbuf (FILE *__restrict, char *__restrict, int, size_t) __attribute__((nonnull(1)));
/* Their types are POSIX's, which musl's C header declares only for
 * a file that asks for POSIX. */
#if defined(_POSIX_SOURCE) || defined(_POSIX_C_SOURCE) || defined(_XOPEN_SOURCE) || \
    defined(_GNU_SOURCE) || defined(_BSD_SOURCE)
int fseeko (FILE *, off_t, int) __attribute__((nonnull(1)));
off_t ftello (FILE *) __attribute__((nonnull(1)));
#endif
#endif
