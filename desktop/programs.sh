#!/bin/sh
# Makes the program of the page, in out/: the core, and the database of cosmic in parts, with what a start and the
# commands of runs.mjs read first; and the pages to read (cmd/cosmic/pages.tl). The cosmic in bin/ is to carry a core for wasm (`bin/zig build boot
# -Dboot-cores=all`).
set -e
tree=$(cd "$(dirname "$0")/.." && pwd); out=$tree/desktop/out
made=$(mktemp -d); trap 'rm -r "$made"' EXIT
# The program is of a copy that has the commit as its name, so that `cosmic --version` and `cosmic desktop status` say it there.
# `pack` first builds a tool anew that is older than its tree, which `-e` does not.
cd "$tree"; "$tree/bin/cosmic" pack > "$made/tool"
"$tree/bin/cosmic" -e "local Row, Stamp = require('ci.artifact_row'), require('internal.build.commit_stamp')
assert(Fs.write('$made/named', Row.with(assert(Fs.read((assert(require('cosmic.proc').executable())))), '$made/named.db', nil, (assert(Stamp.read('.')))), 0x1c0))"
cd "$made"; ./named -e 'local Embed, Store = require("internal.build.embed"), require("cosmic.store")
assert(Fs.write("core.wasm", assert(Embed.arch_core("wasi-wasm32")).bytes)) assert(Fs.write("cosmic.db", assert(Store.own_database())))
local prefix = assert(Embed.portable.prefix()) assert(Fs.write("launcher.bin", prefix))'
node "$tree/core/wasm/parts.mjs" core.wasm cosmic.db cosmic "$tree/desktop/runs.mjs"
./named -e 'assert(require("cmd.cosmic.pages").write("pages"))'
rm -rf "$out"; mkdir "$out"
mv "$made/cosmic" "$out"; mv "$made/pages" "$out"; mv "$made/core.wasm" "$made/launcher.bin" "$out"
