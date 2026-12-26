#!/bin/sh
# Lays out in the new folder $1 the project of the store's program, cmd/boxes, for `cosmic build` and `cosmic deploy`, which take none of cosmic's own tree.
set -e
from=$(cd "$(dirname "$0")" && pwd)
mkdir "$1"; mkdir -p "$1/cmd" "$1/desktop/store"
cp -R "$from/cmd/boxes" "$1/cmd/"; cp "$from/boxes.tl" "$1/desktop/store/"
