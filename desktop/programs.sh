#!/bin/sh
# Makes the programs of web/: the core, one for both, and the databases of cosmic and of cmd/tabos in parts, with what a
# start and the commands below read first. The cosmic in bin/ is to carry a core for wasm (`bin/zig build boot
# -Dboot-cores=all`).
set -e
tree=$(cd "$(dirname "$0")/.." && pwd); web=$tree/desktop/web
made=$(mktemp -d); trap 'rm -r "$made"' EXIT
# In cosmic's own tree `build` writes the tool alone, so the tab's node is built as a project of its own.
mkdir -p "$made/node/cmd"; cp -r "$tree/cmd/tabos" "$made/node/cmd/"; cd "$made/node"; git init -q .
"$tree/bin/cosmic" pack -o "$made/cosmic.wasm" --arch wasi-wasm32 --without launcher
"$tree/bin/cosmic" build --arch wasi-wasm32 -o "$made/built" cmd/tabos
node=$(find "$made/built" -type f)
parts() { node "$tree/core/wasm/parts.mjs" "$@"; }
parts "$node" "$made/tabos"
parts "$made/cosmic.wasm" "$made/cosmic" "$tree/desktop/runs.mjs"
cmp "$made/tabos.core.wasm" "$made/cosmic.core.wasm"
rm -rf "$web/cosmic" "$web/tabos" "$web"/*.wasm
mv "$made/tabos" "$made/cosmic" "$web"; mv "$made/cosmic.core.wasm" "$web/core.wasm"
