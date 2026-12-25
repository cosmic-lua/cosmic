#!/bin/sh
# Makes the program of the page, in out/: the core, and the database of cosmic in parts, with what a start and the
# commands of runs.mjs read first. The cosmic in bin/ is to carry a core for wasm (`bin/zig build boot
# -Dboot-cores=all`).
set -e
tree=$(cd "$(dirname "$0")/.." && pwd); out=$tree/desktop/out
made=$(mktemp -d); trap 'rm -r "$made"' EXIT
cd "$made"; "$tree/bin/cosmic" pack -o cosmic.wasm --arch wasi-wasm32 --without launcher
# The commit names the program, which `cosmic status` says.
(cd "$tree"; "$tree/bin/cosmic" -e "local Row, Stamp = require('ci.artifact_row'), require('internal.build.commit_stamp') local path = '$made/cosmic.wasm'
assert(Fs.write(path, Row.with(assert(Fs.read(path)), '$made/named.db', nil, assert(Stamp.read('.')))))")
"$tree/bin/cosmic" -e 'local prefix = assert(require("internal.build.embed").portable.prefix()) assert(Fs.write("launcher.bin", prefix))'
node "$tree/core/wasm/parts.mjs" cosmic.wasm cosmic "$tree/desktop/runs.mjs"
rm -rf "$out"; mkdir "$out"
mv "$made/cosmic" "$out"; mv "$made/cosmic.core.wasm" "$out/core.wasm"; mv "$made/launcher.bin" "$out"
