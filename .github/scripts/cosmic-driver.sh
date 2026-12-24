#!/bin/sh
# Bootstraps the pinned CI driver for the workflows' jobs, through the
# cosmic-driver action (.github/actions/cosmic-driver), which restores
# its cache and runs this from ci/, or, in ci.yml's `jobs` and
# its gate on a train, alone, with no cache restored:
#
#     sh ../.github/scripts/cosmic-driver.sh [zig-cache | gate]
#
# bin/cosmic-bootstrap fetches and verifies the pinned release into
# $XDG_CACHE_HOME/cosmic/bootstrap, where bin/zig finds it again, and
# checks a restored cache against the pin first. The driver is put
# on the job's PATH as cosmic-driver, through a two-line wrapper that runs the
# entry point bin/cosmic-bootstrap prints: it holds a `--standalone` run to
# ci/bootstrap-files.txt. ci/ is a part of the checkout's tree, whose modules
# are ci.*, so the pin runs the CI driver from a copy of it,
# $RUNNER_TEMP/ci-stage/ci, made again each time: `cosmic-ci <command>` runs
# ci/driver.tl there (internal/build/fix/pinned_ci.tl checks the same copy locally).
# `zig-cache` also points the job's later steps at the caches the platform
# job restores.
# `gate`, for the job that runs after every other, stages ci/gate.tl and the
# modules of ci/ it requires alone, and `cosmic-ci <command>` runs that: the
# pin compiles all that is staged, some 6 s for the whole of ci/.
#
# What it and the programs it starts read of the checkout, which
# internal/build/workflows_test.tl holds each sparse checkout to:
# reads: ci/ bin/cosmic-bootstrap
set -eu

case "${1-}" in
  "" | zig-cache | gate) ;;
  *) echo "usage: cosmic-driver.sh [zig-cache | gate]" >&2; exit 2 ;;
esac

driver=$(COSMIC_BOOTSTRAP_VERIFY=1 XDG_CACHE_HOME="$RUNNER_TEMP/cache" \
  sh ../bin/cosmic-bootstrap)
mkdir -p "$RUNNER_TEMP/bin"
for wrapper in cosmic-driver cosmic-ci; do
  if [ -e "$RUNNER_TEMP/bin/$wrapper" ] || [ -L "$RUNNER_TEMP/bin/$wrapper" ]; then
    echo "$RUNNER_TEMP/bin/$wrapper already exists" >&2; exit 1
  fi
done
# The pin's project is the directory it runs in, with the links in its path
# resolved, and a project that holds cosmic/ is refused: so a real copy, not a
# link, of ci/ alone (without its build products, o/), at a path that does not
# change, since the pin keys its build directory by it.
stage="$RUNNER_TEMP/ci-stage"
rm -rf "$stage"
mkdir -p "$stage/ci"
# Stages the module file $1 of ci/ and each one it requires, once.
stage_module() {
  [ ! -e "$stage/ci/$1" ] || return 0
  cp "$1" "$stage/ci/$1"
  for module in $(sed -n 's/.*require("ci\.\([a-z0-9_]*\)").*/\1/p' "$1"); do
    stage_module "$module.tl"
  done
}
if [ "${1-}" = gate ]; then
  program=ci/gate.tl
  stage_module gate.tl
else
  program=ci/driver.tl
  for entry in ./* ./.[!.]*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ "$entry" = ./o ] && continue
    cp -R "$entry" "$stage/ci/"
  done
fi
# Wrappers, not links, so the path of the entry point is one a shell reads
# once, quoted.
# Each path is written single-quoted, with each ' in it closed, escaped and
# reopened, so no character of it (a ", $, backtick or newline) is read as
# shell.
quoted=$(printf '%s' "$driver" | sed "s/'/'\\\\''/g")
quoted_stage=$(printf '%s' "$stage" | sed "s/'/'\\\\''/g")
printf '#!/bin/sh\nexec '"'%s'"' "$@"\n' "$quoted" > "$RUNNER_TEMP/bin/cosmic-driver"
printf '#!/bin/sh\ncd '"'%s'"' && exec '"'%s'"' %s "$@"\n' "$quoted_stage" "$quoted" "$program" \
  > "$RUNNER_TEMP/bin/cosmic-ci"
chmod 755 "$RUNNER_TEMP/bin/cosmic-driver" "$RUNNER_TEMP/bin/cosmic-ci"
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"

if [ "${1-}" = zig-cache ]; then
  echo "XDG_CACHE_HOME=$RUNNER_TEMP/cache" >> "$GITHUB_ENV"
  # zig's global cache -- libc, compiler-rt and its standard library,
  # keyed by content -- is used where actions/cache restored it,
  # outside the checkout, as its project cache is (the seed, below).
  echo "COSMIC_ZIG_GLOBAL_CACHE=$RUNNER_TEMP/zig-build/zig-global" >> "$GITHUB_ENV"
  # Where ci.yml restored the zig-build cache, whose zig-cache the
  # driver's builds use in place. Spelled from $RUNNER_TEMP, not
  # `runner.temp`: in the alpine job container the expression is the
  # host's path, which does not exist there, so the seed would not be
  # found and the leg would recompile vendor/ and core/ each run.
  echo "COSMIC_ZIG_CACHE_SEED=$RUNNER_TEMP/zig-build" >> "$GITHUB_ENV"
  # The test verdicts every checkout shares (internal/build/shared_verdicts.tl),
  # keyed by what each test declares (internal/build/declared_key.tl), kept in a
  # cache of their own that ci.yml restores before the leg's suites and
  # saves after them, each leg its own, trimmed to what the run reached
  # where it passed (ci/verdicts.tl). Whether a suite stands on
  # them is ci/orchestration.tl's (`stands`): every leg does, in
  # a push's run and a pull request's -- the Linux legs sandboxed, the
  # macOS leg keyed by declared inputs unenforced, as the tree's tool
  # and pinned driver key every unsandboxed run -- and none in a manual or
  # scheduled run.
  # The portable suite stands on this file too (`suite_verdicts`).
  echo "COSMIC_VERDICT_CACHE=$RUNNER_TEMP/verdicts/verdicts.db" >> "$GITHUB_ENV"
  # The compiles and parses every build of the leg shares
  # (internal/build/shared_compiles.tl), in a cache of their own that ci.yml
  # restores before the leg's builds and saves after them, trimmed to
  # what the run used; the fixtures, which check what a fresh tree
  # compiles, share none (ci/orchestration.tl's `fixture`),
  # but for the self-rebuild and fixed-point cases that take back a copy
  # of it (`seed_compiles`).
  echo "COSMIC_BUILD_CACHE=$RUNNER_TEMP/build-cache/cache.db" >> "$GITHUB_ENV"
fi
