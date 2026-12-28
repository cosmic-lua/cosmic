# c

How to write the C of cosmic's core (`core/`). Read it before writing or
reviewing C.

## warnings and analysis

The core's own C builds under `own_warnings` in `build.zig`, as errors.
Fix a warning rather than silencing it. `-Wcast-qual` is left out only
because the core's calls take const-dropping casts by design.

Begin a C file with a comment that says what it is, at least 20
characters longer than its path. The build puts a `#line` directive in
the comment's place, so that an error names the tree's file, not its
copy in zig's cache.

`cosmic check` runs clang's static analyzer over the same files, and
fails on a finding. If a file uses a macro for another system or
architecture, such as `__APPLE__`, or includes a tree header that does,
the analyzer also runs for that target. As a result, a finding in macOS
code fails on Linux. `cosmic fix` does the same for each file it is
given. The build directory caches each pass, so a file whose inputs have
not changed is not analyzed again. Builds do not run the analyzer.

## calling a vendored library

The release Linux cores can link only the vendored functions that
[`core/vendor_symbols.zig`] lists. If a link fails with
`undefined symbol: <name>` for a vendored function, add it there.

## a parser in Wuffs

A loop over a peer's bytes that is too slow in Teal can move into the
core in [Wuffs] rather than C, as [`core/hpack.wuffs`] and
[`core/delta.wuffs`] do. The Wuffs compiler refuses a program unless it
can prove that no index leaves its bounds and no sum overflows by
accident. It does not prove that a loop ends or that the result is
right; tests do that. Measure first: a loop gains where many bytes
become few Lua values.

- `core/NAME.wuffs` is the parser: bytes in, bytes and numbers out. It
  allocates nothing.
- `core/NAME_wuffs.h` is the C that the compiler generates from it. Do
  not edit it.
- `core/NAME.c` ([`core/json.c`] for `jsontape`) includes that header,
  sizes the buffers and makes the Lua values. Limits, and what a failure
  means, stay in Teal. Coverage does not instrument parser functions,
  but it does instrument code inlined into this file. If a measurement
  shows a gain, call a method that loops over many bytes through a
  function declared `PARSER_CALL` ([`core/wuffs.h`]). Coverage marks
  take up to a third of the time over HTML, and nothing measurable in
  [`core/chunks.wuffs`] or [`core/protobuf.wuffs`].

After editing a `.wuffs` file, run [`bin/wuffs-parsers`] with Go on
`PATH` and commit both files. A build does not need Go.
[`internal/build/wuffs_parsers_test.tl`] fails if the header was
generated from different source, and CI fails if the header does not
match the compiler's output (`bin/wuffs-parsers --check`).

The compiler has two bugs to work around: no public function may return
`base.bool`, and a function with a `base.io_reader` or `base.io_writer`
argument may not return a status. Pass slices instead.

C that reads bytes anyone may send can move to Wuffs for the proof
alone, as [`core/protobuf.wuffs`] does. The proof covers what the parser
reads, not what C does with the numbers it returns. Take a length for C
from a slice (`rest = rest[.. length]`, then `rest.length()`), so the
compiler requires its check.

## a proof of the C

[`test/proofs/run.tl`] uses [CBMC] to prove that some C functions around
these parsers stay within their memory for every input up to a bound.
Its rows list the functions and the bounds. Run it after changing a file
it lists or that file's parser. No CI job runs it. It needs `cbmc` on
`PATH`, and a full run takes about 15 minutes:

```sh
bin/cosmic test/proofs/run.tl
bin/cosmic test/proofs/run.tl tags delta
```

A new proof is a row there:

- When proving the parser and the C together, keep the bound to a few
  bytes because the solver's time grows fast. For long inputs, replace
  the parser with a stand-in that returns every value the parser can, as
  [`test/proofs/tags_parts.h`] does. Derive its return values only from
  what the `.wuffs` file proves, or prove them separately, as
  [`test/proofs/protobuf_reader.h`] does.
- A proof with a stand-in that returns too little passes and proves
  nothing. Each row names a fault to plant, and fails if the proof does
  not find it.

## what `cosmic fix` checks

`cosmic fix` formats each C file in Lua's layout
([`internal/build/c/layout.tl`]) and checks it against the items marked
(checked) below, defined in [`internal/build/c/rules.tl`]. Put any case
a rule cannot handle in `exempt` there, with its reason.

## the checklist

When writing or reviewing C, check for:

- A value pushed above an open `luaL_Buffer`: only `luaL_addvalue` may
  find one there. Every other buffer call needs the buffer's own slot on
  top. (checked)
- A pointer into a Lua string kept after the value leaves the stack.
  Copy it first. (checked, for a string counted from the top)
- A resource held in a C local across a Lua call that can allocate: any
  such call can raise on memory. Hold it in a guard ([`core/guard.h`]).
  If the caller will own it, acquire it after all allocating calls.
  (checked)
- An integer argument cast to `int`. Use `cosmic_checkint` or
  `cosmic_optint` ([`core/check.h`]), which refuse a value that does not
  fit. (checked)
- A binding whose failure shape breaks its contract. A degenerate
  argument raises. A runtime failure returns `nil` or `false`, a
  message, and an errno ([`core/fail.h`]). Use `cosmic_fail_effect`
  (`false`) for a `boolean` declaration and `cosmic_fail` (`nil`) for a
  value declaration, never `boolean|nil`. (checked: what a binding
  returns, against its declaration in [`core/syscalls.h`]) A binding
  outside the syscall table typed `(T) | (nil, Failure)` in its `.d.tl`
  returns its value alone on success, or `nil` and a Failure through
  `cosmic_failure`.
- A header function returning `int` that only ever returns 0, 1 or a
  truth value. Return `bool` instead, with true for success. A function
  forwarding a library status stays `int`, with its contract stated at
  its declaration. (checked)
- A function of external linkage returning the same constant on every
  path: it returns `void`. (checked)
- A binding that returns `true` and nothing else on every path: it
  returns nothing. (checked)
- A function declared in a header that only its own file uses. Make it
  `static` in that file and remove it from the header. (checked, only
  when every C file is checked at once, as CI's `cosmic check .` does)
- A function that never returns without `_Noreturn`.
- A new C function with no test that calls it. A full test run fails
  unless [`internal/build/c_functions.tl`] exempts it with the reason no
  test can reach it. Allocation-failure paths run on the checked core in
  [`core/allocation_test.tl`].

Also run tests that reach C changes on the checked core, which stops at
undefined behavior and failed assertions. For example,
`bin/cosmic test --checked cosmic/string_test.tl` builds the checked
core and runs that test file on it. [`doc/contributing.md`] lists the
rest of the checks.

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
