# c

How to write the C of cosmic's core (`core/`). Read it before writing or
reviewing C.

## warnings and analysis

The core's own C builds under `own_warnings` in `build.zig`, as errors.
Fix a warning rather than silencing it. `-Wcast-qual` is left out only
because the core's calls take const-dropping casts by design.

Begin a C file with a comment that says what it is, at least 20
characters longer than its path. The build puts a `#line` directive in the
comment's place, so that an error names the tree's file, not its copy in
zig's cache.

`cosmic check` runs clang's static analyzer over the same files, and
fails on a finding. A file that names a macro of another system or
architecture, such as `__APPLE__`, or includes a header of the tree that
does, is also analyzed for the target that has it. So a finding in macOS
code fails on Linux. `cosmic fix` does the same
for each file it is given. A pass is kept in the build directory, and a file
whose inputs have not changed is not analyzed again. No build runs the
analyzer.

## calling a vendored library

The release Linux cores can link only the vendored functions that
[`core/vendor_symbols.zig`] names. When a link fails with `undefined
symbol: <name>` for one of them, add it there.

## a parser in Wuffs

A loop over a peer's bytes that is too slow in Teal can move into the
core in [Wuffs] rather than C, as [`core/hpack.wuffs`] and
[`core/delta.wuffs`] did. Its compiler refuses a program unless it can
prove that no index leaves its bounds and no sum overflows by accident.
It does not prove that a loop ends or that the answer is right: tests do
that. Measure first: a loop gains where many bytes become few Lua
values.

- `core/NAME.wuffs` is the parser: bytes in, bytes and numbers out. It
  allocates nothing.
- `core/NAME_wuffs.h` is the C the compiler makes of it. Do not edit it.
- `core/NAME.c` ([`core/json.c`] for `jsontape`) includes that header, sizes the buffers and makes the Lua
  values. Limits, and what a failure means, stay in Teal. Coverage watches
  no function of a parser, but it watches what is inlined into this file:
  call a method that loops over many bytes through a function declared
  `PARSER_CALL` ([`core/wuffs.h`]) where a measurement shows a gain. The
  marks take up to a third of the time over HTML, and nothing that shows in
  [`core/chunks.wuffs`] and [`core/protobuf.wuffs`].

After an edit of a `.wuffs` file, run
[`bin/wuffs-parsers`] with Go on `PATH`, and
commit both files. A build needs no Go.
[`internal/build/wuffs_parsers_test.tl`] fails where the header was made
from another text, and CI where it is not what the
compiler makes ([`.github/scripts/wuffs-parsers.sh`]).

The compiler has two faults to write around: no public function may return
`base.bool`, and one with a `base.io_reader` or `base.io_writer` argument
may not return a status. Pass slices instead.

C that reads bytes anyone may send can move too, for the proof alone, as
[`core/protobuf.wuffs`] did. The proof covers what the parser reads, not
what C makes of the numbers it answers: take a length for C from a slice
(`rest = rest[.. length]`, then `rest.length()`), so that the compiler
demands its check.

## a proof of the C

[`test/proofs/run.tl`] proves with [CBMC] that some functions of the C
around these parsers keep to their memory, for every input up to a bound.
Its rows name the functions and the bounds. Run it after a change to a
file it names, or to that file's parser. No CI job does. It
needs `cbmc` on `PATH`, and all of it takes about 15 minutes:

```sh
bin/cosmic test/proofs/run.tl
bin/cosmic test/proofs/run.tl tags delta
```

A new proof is a row there:

- Where the parser and the C are proven together, the bound is a few
  bytes: the solver's time grows fast. For long inputs, put a stand-in in
  place of the parser, which returns all that the parser may, as
  [`test/proofs/tags_parts.h`] does. Take what it returns only from what
  the `.wuffs` proves, or prove it apart, as
  [`test/proofs/protobuf_reader.h`] does.
- A proof whose stand-in returns too little passes and proves nothing. So
  each row names a fault to plant, and fails where the proof does not
  find it.

## what `cosmic fix` checks

`cosmic fix` writes each C file back in Lua's own layout
([`internal/build/c/layout.tl`]), then holds it to the items marked (checked) below, as
[`internal/build/c/rules.tl`] defines them. A case a rule cannot see past goes in
`exempt` there, with its reason.

## the checklist

When writing or reviewing C, check for:

- A value pushed above an open `luaL_Buffer`: only `luaL_addvalue` may
  find one there. Every other buffer call needs the buffer's own slot on
  top. (checked)
- A pointer into a Lua string kept after the value leaves the stack. Copy
  it first. (checked, for a string counted from the top)
- A resource held in a C local across a Lua call that can allocate: any
  call can raise on memory. Hold it in a guard ([`core/guard.h`]), or, for
  one the caller is to own, acquire it after everything that allocates.
  (checked)
- An integer argument cast to `int`. Use `cosmic_checkint` or
  `cosmic_optint` ([`core/check.h`]), which refuse a value that does not
  fit. (checked)
- A binding's failure in another shape than its contract's: a degenerate
  argument raises, and a runtime failure returns `nil` or `false`, a
  message, and an errno ([`core/fail.h`]): `false` through
  `cosmic_fail_effect` for one declared `boolean`, `nil` through
  `cosmic_fail` for one declared a value, never `boolean|nil`. (checked:
  what a binding returns, against its declaration in
  [`core/syscalls.h`]) A binding outside the syscall table typed
  `(T) | (nil, Failure)` in its `.d.tl` returns `nil` and a Failure
  through `cosmic_failure`, its value alone on success.
- A header's function returning `int` that only ever returns 0, 1 or a
  truth: it is a pass or a fail, so it returns `bool`, true for success.
  One forwarding a library's status stays `int`, its contract said where
  it is declared. (checked)
- A function of external linkage returning the same constant on every
  path: it returns `void`. (checked)
- A binding that returns `true` and nothing else on every path: it returns
  nothing. (checked)
- A function a header declares that only its own file refers to: it is
  `static` there and out of the header. (checked, only when every C file
  is checked at once, as CI's `cosmic check .` does)
- A function that never returns without `_Noreturn`.
- A new C function without a test that enters it: a whole run fails for
  one unless [`internal/build/c_functions.tl`] exempts it with the reason no test
  can. Allocation-failure paths are walked on the checked core in
  [`core/allocation_test.tl`].

Run the tests that reach a change to C on the checked core too, whose C
stops at undefined behavior and failed assertions:
`bin/cosmic test --checked cosmic/string_test.tl` builds it and runs the
file on it. [`doc/contributing.md`] lists the rest of the checks.

[`.github/scripts/wuffs-parsers.sh`]: ../.github/scripts/wuffs-parsers.sh
[`core/allocation_test.tl`]: ../core/allocation_test.tl
[`core/check.h`]: ../core/check.h
[`core/chunks.wuffs`]: ../core/chunks.wuffs
[`core/delta.wuffs`]: ../core/delta.wuffs
[`core/fail.h`]: ../core/fail.h
[`core/guard.h`]: ../core/guard.h
[`core/hpack.wuffs`]: ../core/hpack.wuffs
[`core/json.c`]: ../core/json.c
[`core/store.c`]: ../core/store.c
[`core/syscalls.h`]: ../core/syscalls.h
[`core/vendor_symbols.zig`]: ../core/vendor_symbols.zig
[`core/wuffs.h`]: ../core/wuffs.h
[`doc/contributing.md`]: contributing.md
[`internal/build/c/layout.tl`]: ../internal/build/c/layout.tl
[`internal/build/c/rules.tl`]: ../internal/build/c/rules.tl
[`internal/build/wuffs_parsers_test.tl`]: ../internal/build/wuffs_parsers_test.tl
[`internal/build/c_functions.tl`]: ../internal/build/c_functions.tl
[`core/protobuf.wuffs`]: ../core/protobuf.wuffs
[`test/proofs/protobuf_reader.h`]: ../test/proofs/protobuf_reader.h
[`test/proofs/run.tl`]: ../test/proofs/run.tl
[`test/proofs/tags_parts.h`]: ../test/proofs/tags_parts.h
[CBMC]: https://github.com/diffblue/cbmc
[Wuffs]: https://github.com/google/wuffs

[`bin/wuffs-parsers`]: ../bin/wuffs-parsers
