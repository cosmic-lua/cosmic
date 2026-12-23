/* The checked core's <string.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <string.h>
#include "cosmic_fortify.h"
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
#ifdef COSMIC_FORTIFY
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) void *memcpy (void *const __restrict to COSMIC_SIZED, const void *__restrict from, size_t size) {
  return __builtin___memcpy_chk(to, from, size, COSMIC_OBJECT_SIZE(to));
}
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) void *memmove (void *const to COSMIC_SIZED, const void *from, size_t size) {
  return __builtin___memmove_chk(to, from, size, COSMIC_OBJECT_SIZE(to));
}
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1))) void *memset (void *const to COSMIC_SIZED, int byte, size_t size) {
  return __builtin___memset_chk(to, byte, size, COSMIC_OBJECT_SIZE(to));
}
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) char *strcpy (char *const __restrict to COSMIC_MEMBER_SIZED, const char *__restrict from) {
  return __builtin___strcpy_chk(to, from, COSMIC_MEMBER_SIZE(to));
}
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) char *strcat (char *const __restrict to COSMIC_MEMBER_SIZED, const char *__restrict from) {
  return __builtin___strcat_chk(to, from, COSMIC_MEMBER_SIZE(to));
}
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1, 2))) char *strncpy (char *const __restrict to COSMIC_MEMBER_SIZED, const char *__restrict from, size_t size) {
  return __builtin___strncpy_chk(to, from, size, COSMIC_MEMBER_SIZE(to));
}
#if defined(_GNU_SOURCE) || defined(_BSD_SOURCE)
void cosmic_libc_explicit_bzero (void *, size_t) __asm__("explicit_bzero");
COSMIC_FORTIFY_FN __attribute__((__nonnull__(1))) void explicit_bzero (void *const to COSMIC_SIZED, size_t size) {
  if (size > COSMIC_OBJECT_SIZE(to)) __chk_fail();
  cosmic_libc_explicit_bzero(to, size);
}
#endif
#endif
#endif
