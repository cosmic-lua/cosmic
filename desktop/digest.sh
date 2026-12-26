#!/bin/sh
# Prints the digest of the program in out/: of its core, its launcher, its pages to read and its database, not of the order in which the parts of that lie, which
# may differ from one build to the next. `digest.sh all`: of every file there.
set -e
cd "$(dirname "$0")/out"
if [ "$1" = all ]; then
  held=$(find . -type f -exec sha256sum {} + | LC_ALL=C sort -k 2)
else
  held=$(find core.wasm launcher.bin pages -type f -exec sha256sum {} + | LC_ALL=C sort -k 2; grep -o '"sha256": *"[0-9a-f]\{64\}"' cosmic/index.json)
fi
echo "$held" | sha256sum | cut -c1-64
