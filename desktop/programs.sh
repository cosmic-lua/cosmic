#!/bin/sh
# Makes the programs of the page, in out/: the core, one for both, and the databases of cosmic and of cmd/cosmic/tabos in parts, with what a
# start and the commands below read first. The cosmic in bin/ is to carry a core for wasm (`bin/zig build boot
# -Dboot-cores=all`).
set -e
tree=$(cd "$(dirname "$0")/.." && pwd); out=$tree/desktop/out
made=$(mktemp -d); trap 'rm -r "$made"' EXIT
cd "$made"; "$tree/bin/cosmic" pack -o cosmic.wasm --arch wasi-wasm32 --without launcher
"$tree/bin/cosmic" -e 'local node = "cmd.cosmic.tabos.main" assert(Store.seal(Store.closure({ node }), "tabos.db", { main = node }))'
"$tree/bin/cosmic" -e 'local prefix = assert(require("internal.build.embed").portable.prefix()) assert(Fs.write("launcher.bin", prefix))'
parts() { node "$tree/core/wasm/parts.mjs" "$@"; }
parts cosmic.wasm cosmic "$tree/desktop/runs.mjs"
parts cosmic.core.wasm+tabos.db tabos
rm -rf "$out"; mkdir "$out"
mv "$made/tabos" "$made/cosmic" "$out"; mv "$made/cosmic.core.wasm" "$out/core.wasm"; mv "$made/launcher.bin" "$out"
