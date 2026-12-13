/* What the checked core's libc wrappers fortify a call with, as glibc's
 * _FORTIFY_SOURCE did: an inline overload of the function that compares
 * the size the call names with the size of the object it writes, where
 * the compiler knows that, and stops the process through `__chk_fail`
 * past it; it then calls libc's own symbol. The size comes from the
 * call (clang's `pass_object_size`, which overload resolution prefers):
 * `__builtin_object_size` of a parameter inside the function knows
 * nothing. Taking a fortified function's address takes libc's. Zig's compiler-rt exports `__chk_fail`
 * and the `__*_chk` copies the builtins call (lib/compiler_rt/ssp.zig).
 * Sizes are known only once inlined and optimized, so only an optimized
 * compile fortifies. */
#ifndef COSMIC_CHECKED_LIBC_FORTIFY_H
#define COSMIC_CHECKED_LIBC_FORTIFY_H
#if defined(__OPTIMIZE__) && !defined(__cplusplus)
#define COSMIC_FORTIFY 1
#define COSMIC_FORTIFY_FN static __inline __attribute__((__always_inline__, __overloadable__, __artificial__))
/* A parameter whose object's size the call passes: the whole object it
 * points into, or for a string written into a member, that member.
 * Read with COSMIC_OBJECT_SIZE or COSMIC_MEMBER_SIZE: (size_t)-1 where
 * the caller's compiler did not know it. */
#define COSMIC_SIZED __attribute__((__pass_object_size__(0)))
#define COSMIC_MEMBER_SIZED __attribute__((__pass_object_size__(1)))
#define COSMIC_OBJECT_SIZE(p) __builtin_object_size(p, 0)
#define COSMIC_MEMBER_SIZE(p) __builtin_object_size(p, 1)
__attribute__((__noreturn__)) void __chk_fail (void);
#endif
#endif
