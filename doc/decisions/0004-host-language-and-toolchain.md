# 0004 host language and toolchain

status: proposed

## context

The core is C, built by a pinned Zig. [`bin/zig`] and [`bin/vendor`] run on a
pinned bootstrap cosmic, so the build driver is already self-hosted while the
compiler is not. That is evidence, not the answer.

## question

Is a C core with a pinned Zig build still the right base, against Rust, Zig
as the implementation language, and the vendored Cosmopolitan of the
previous tree (the `old` branch: `git show origin/old:<path>`)?

An answer compares the maintained systems on size, portability,
reproducibility, who owns the patches, and how alike their failures are on
each platform. Full self-hosting is not assumed to be the goal.

[`bin/vendor`]: ../../bin/vendor
[`bin/zig`]: ../../bin/zig
