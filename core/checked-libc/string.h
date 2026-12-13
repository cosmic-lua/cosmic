/* The checked core's <string.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see build.zig's checkedLibc). */
#include_next <string.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_STRING_H)
#define COSMIC_CHECKED_LIBC_STRING_H
void *memchr (const void *, int, size_t) __attribute__((nonnull(1)));
int memcmp (const void *, const void *, size_t) __attribute__((nonnull(1, 2)));
void *memcpy (void *, const void *, size_t) __attribute__((nonnull(1, 2)));
void *memmem (const void *, size_t, const void *, size_t) __attribute__((nonnull(1, 3)));
void *memmove (void *, const void *, size_t) __attribute__((nonnull(1, 2)));
void *memset (void *, int, size_t) __attribute__((nonnull(1)));
char *strcat (char *, const char *) __attribute__((nonnull(1, 2)));
char *strchr (const char *, int) __attribute__((nonnull(1)));
int strcmp (const char *, const char *) __attribute__((nonnull(1, 2)));
int strcoll (const char *, const char *) __attribute__((nonnull(1, 2)));
char *strcpy (char *, const char *) __attribute__((nonnull(1, 2)));
size_t strcspn (const char *, const char *) __attribute__((nonnull(1, 2)));
char *strdup (const char *) __attribute__((nonnull(1)));
int strerror_r (int, char *, size_t) __attribute__((nonnull(2)));
size_t strlen (const char *) __attribute__((nonnull(1)));
int strncmp (const char *, const char *, size_t) __attribute__((nonnull(1, 2)));
size_t strnlen (const char *, size_t) __attribute__((nonnull(1)));
char *strpbrk (const char *, const char *) __attribute__((nonnull(1, 2)));
char *strrchr (const char *, int) __attribute__((nonnull(1)));
size_t strspn (const char *, const char *) __attribute__((nonnull(1, 2)));
char *strstr (const char *, const char *) __attribute__((nonnull(1, 2)));
#endif
