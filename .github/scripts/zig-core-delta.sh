#!/bin/sh
# What a leg's zig build wrote over the entry it restored, for a core
# that entry was not built from (ci.yml's "save zig build outputs of
# this core", .github/actions/leg-setup's "restore zig build outputs of
# this core").
#
# main saves a leg's whole zig build outputs (some 275 MB) once per
# vendor part, as `<vendor>full-<core>-<run>`: one a core change would
# take too much of the cache. A run whose core differs restores that
# entry and compiles and links its core again (146 s where a match takes
# 25 s). This keeps only what such a run wrote, the core's compiles and
# links and the manifests vouching for them, which a later run lays over
# the very entry it was made on, its key naming that entry's.
#
#     zig-core-delta.sh apply   <build> <delta>
#     zig-core-delta.sh collect <build> <delta>
#
# The driver's boot writes <build>.restored once it has taken the
# restored files' new inodes into zig's manifests (ci/orchestration.tl's
# `boot`, ci/zig_restat.tl): a file of <build> whose status changed later
# (its ctime, which no copy or extraction can set back) is one the build
# wrote. `apply` lays <delta>
# over <build>, keeping each file's mtime, which zig's manifests record
# (ci/zig_restat.tl). `collect` copies into <delta>, which it empties
# first, every file of <build> changed since the mark, and says what it
# took.
set -eu

usage() {
  echo "usage: zig-core-delta.sh apply <build> <delta> | collect <build> <delta>" >&2
  exit 2
}

[ $# -eq 3 ] || usage
command=$1
build=$2
case $command in
  apply)
    delta=$3
    mkdir -p "$build"
    # tar keeps mtimes and merges into the directories there. No pipe:
    # sh would hide a failed archive behind a passing extraction.
    tar -C "$delta" -cf "$delta.tar" .
    tar -C "$build" -xf "$delta.tar"
    rm -f "$delta.tar"
    echo "zig-core-delta: laid $(cd "$delta" && find . ! -type d | wc -l | tr -d ' ') files over $build"
    ;;
  collect)
    delta=$3
    if [ ! -e "$build.restored" ]; then
      echo "zig-core-delta: no $build.restored: nothing marks what the run wrote" >&2
      exit 1
    fi
    rm -rf "$delta"
    mkdir -p "$delta"
    list=$delta.list
    # Names in zig's caches are hex digests and a few fixed words: one a
    # line reads each whole.
    (cd "$build" && find . -cnewer "$build.restored" ! -type d -print) > "$list"
    # No pipe, as in apply: a file tar could not read must fail the step,
    # not save a manifest without its output.
    if [ -s "$list" ]; then
      tar -C "$build" -cf "$delta.tar" -T "$list"
      tar -C "$delta" -xf "$delta.tar"
      rm -f "$delta.tar"
    fi
    echo "zig-core-delta: $(wc -l < "$list" | tr -d ' ') files written since the restore, $(du -sk "$delta" | cut -f1) KB"
    rm -f "$list"
    ;;
  *)
    usage
    ;;
esac
