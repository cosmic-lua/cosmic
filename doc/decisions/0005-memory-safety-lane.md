# 0005 a memory-safety lane

status: proposed

## context

The Linux lane runs the test suite on a checked core (ReleaseSafe, full
undefined-behavior checking, Lua's own assertions), the static analyzer, and
a walk of every allocation-failure path. Nothing checks memory safety: Zig
ships no address sanitizer, so such a lane needs a compiler outside the
pinned production toolchain. curl, c-ares and AWS-LC's TLS layer grew the C
that faces the network.

## question

Is that C now large enough to justify a lane built by another compiler?

It would run on a real clang. Its evidence stays separate from reproducible
release production: no release takes a byte from it.
