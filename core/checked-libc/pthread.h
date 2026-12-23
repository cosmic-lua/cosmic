/* The checked core's <pthread.h>: musl's, then glibc's nonnull arguments
 * on the functions of it the tree calls (see vendor_libs.zig's checkedLibc). */
#include_next <pthread.h>
#if !defined(__cplusplus) && !defined(COSMIC_CHECKED_LIBC_PTHREAD_H)
#define COSMIC_CHECKED_LIBC_PTHREAD_H
int pthread_create (pthread_t *__restrict, const pthread_attr_t *__restrict, void *(*)(void *), void *__restrict) __attribute__((nonnull(1, 3)));
int pthread_key_create (pthread_key_t *, void (*)(void *)) __attribute__((nonnull(1)));
int pthread_mutex_destroy (pthread_mutex_t *) __attribute__((nonnull(1)));
int pthread_mutex_lock (pthread_mutex_t *) __attribute__((nonnull(1)));
int pthread_mutex_trylock (pthread_mutex_t *) __attribute__((nonnull(1)));
int pthread_mutex_unlock (pthread_mutex_t *) __attribute__((nonnull(1)));
int pthread_once (pthread_once_t *, void (*)(void)) __attribute__((nonnull(1, 2)));
int pthread_rwlock_destroy (pthread_rwlock_t *) __attribute__((nonnull(1)));
int pthread_rwlock_init (pthread_rwlock_t *__restrict, const pthread_rwlockattr_t *__restrict) __attribute__((nonnull(1)));
int pthread_rwlock_rdlock (pthread_rwlock_t *) __attribute__((nonnull(1)));
int pthread_rwlock_unlock (pthread_rwlock_t *) __attribute__((nonnull(1)));
int pthread_rwlock_wrlock (pthread_rwlock_t *) __attribute__((nonnull(1)));
#endif
