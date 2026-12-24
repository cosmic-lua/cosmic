#!/bin/sh
# Compiles each core/*.wuffs with the Wuffs compiler, of vendor/wuffs/PIN's
# version, and fails where core/*_wuffs.h holds other C
# (internal/build/wuffs_parsers.tl), whitespace outside its strings aside:
# the header is laid out as the core's C is, by cosmic, which this does not
# run. What stands ahead of the compiler's C, and the pragma after it, is
# internal/build/wuffs_parsers_test.tl's to hold.
#
#     wuffs-parsers.sh [BASE]
#
# With BASE, a commit, it does so only where one of these files changed since.
# Run it from the tree's root, with Go on PATH.
set -eu

base=${1-}
# A shallow checkout may lack the base. Where it cannot be had, the diff fails
# too, and the parsers are compiled.
if [ -n "$base" ] && ! git cat-file -e "$base^{commit}" 2> /dev/null; then
  git fetch --quiet --no-tags --depth=1 origin "$base" || :
fi
if [ -n "$base" ] && git diff --quiet "$base" HEAD -- 'core/*.wuffs' 'core/*_wuffs.h' vendor/wuffs/PIN \
  .github/scripts/wuffs-parsers.sh; then
  echo "no Wuffs parser changed since $base"
  exit 0
fi
version=$(sed -n 's/^version //p' vendor/wuffs/PIN)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for source in core/*.wuffs; do
  name=$(basename "$source" .wuffs)
  go run "github.com/google/wuffs/cmd/wuffs-c@v$version" gen -package_name "$name" "$source" > "$work/raw"
  sed 's|^#include "./wuffs-base.c"$|#include "wuffs.h"|' "$work/raw" > "$work/made"
  sed -n -e '/^#pragma clang attribute pop$/d' -e '/^#ifndef WUFFS_INCLUDE_GUARD__/,$p' \
    "core/${name}_wuffs.h" > "$work/kept"
  for file in made kept; do
    grep -o '"[^"]*"' "$work/$file" > "$work/$file-strings" || :
  done
  if ! diff -u -w -B "$work/kept" "$work/made" || ! diff -u "$work/kept-strings" "$work/made-strings"; then
    echo "core/${name}_wuffs.h is not what the compiler makes of $source:" \
      "run bin/wuffs-parsers" >&2
    exit 1
  fi
  echo "core/${name}_wuffs.h is what wuffs-c $version makes of $source"
done
