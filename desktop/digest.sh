#!/bin/sh
# Prints the digest of the program in out/: of its core, its launcher and its database, not of the order in which the parts of that lie.
set -e
cd "$(dirname "$0")/out"
{ sha256sum < core.wasm; sha256sum < launcher.bin; grep -o '"sha256": *"[0-9a-f]\{64\}"' cosmic/index.json; } | sha256sum | cut -c1-64
