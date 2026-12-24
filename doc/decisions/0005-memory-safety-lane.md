# 0005 a memory-safety lane

status: accepted

## context

The Linux lane runs the test suite on a checked core (ReleaseSafe, full
undefined-behavior checking, Lua's own assertions), the static analyzer, and
a walk of every allocation-failure path. None of them sees a read past a
block or of a freed one. The core's C reads bytes from the network and from
files, and so do c-ares, AWS-LC and SQLite.

Zig's compiler can put AddressSanitizer's checks in C, but zig ships no
runtime for them.

## decision

1. **`bin/zig build sanitized -Daddress-sanitizer=<runtime>` builds the
   checked core with AddressSanitizer.** The pinned zig compiles every C
   file of the core and of its libraries. The runtime is clang 18's, from
   Ubuntu's archive. That runtime needs glibc, so this core links glibc.
2. **The weekly fuzz run uses it.** The fuzz properties that reach the core's
   C run on it, in a job beside the one on the plain checked core. No pull
   request and no train waits for it.
3. **It is evidence alone.** No release takes a byte from this core.

## rejected alternatives

- **A harness of its own for each parser (libFuzzer).** It picks inputs by
  the code they reach, which the properties do not. But each parser needs a
  target and a build beside the tree's, and a target checks nothing
  but memory. The properties exist, check results too, and cover each new
  parser as it gets its fuzz test.
- **A build by a real clang.** It would compile other code than zig
  does, from a second list of files and flags.
- **AddressSanitizer in place of the plain checked core.** It is not the libc
  or the allocator that ship, its workers run unsandboxed, and the properties
  written in Teal alone would draw fewer inputs in the same time.
- **The whole suite on it, on every train.** It would make each train slower.

## consequences

- A memory fault is found within a week of the change that made it, if a
  property draws an input that reaches it.
- An input too short for a wide loop never enters it, so a generator must draw
  some long ones.
- A cache of freed blocks, or many slots in one block, hides a fault from the
  runtime. So the core's own cache (core/surface.c), SQLite's lookaside and
  the one block it takes for its first pages are off in this core. A page's header lies after the page in one block, so a write a
  few bytes past a page stays unseen.
- The runtime warns once, on standard error, of a child started on a stack
  of its own (core/spawn.c). The warning names no fault.
- The runtime's version is Ubuntu 24.04's, apart from zig's own clang. A zig
  whose checks need a newer one fails to link, by a version symbol.
