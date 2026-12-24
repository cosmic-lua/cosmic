#!/bin/sh
# Moves the checkout beside $GITHUB_WORKSPACE, to a directory whose name holds
# a space, so a step or a test that leaves the tree's path unquoted fails:
#
#     place-tree.sh             move it, and leave a link to it
#     place-tree.sh --restore   move it back, if it moved
#
# The link is relative, so it resolves in a job container and on its host. The
# tree stays as deep as it was: actions/cache names a path outside the
# workspace relative to it (../../_temp/...), and enters the link to archive it.
#
# The restore comes before the checkout's post step, whose git refuses a
# repository at another path than the one it was told is safe. It can run
# twice, or after a move that stopped halfway.
set -eu

tree="$(dirname "$GITHUB_WORKSPACE")/the tree"
if [ "${1-}" = --restore ]; then
  if [ -L "$GITHUB_WORKSPACE" ]; then rm "$GITHUB_WORKSPACE"; fi
  if [ ! -e "$GITHUB_WORKSPACE" ] && [ -d "$tree" ]; then mv "$tree" "$GITHUB_WORKSPACE"; fi
  exit 0
fi
if [ -e "$tree" ]; then
  echo "place-tree.sh: $tree exists already" >&2
  exit 1
fi
mv "$GITHUB_WORKSPACE" "$tree"
ln -s "the tree" "$GITHUB_WORKSPACE"
