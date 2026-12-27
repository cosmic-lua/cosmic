#!/bin/sh
# Makes the program of the page, in out/: the core, and the database of cosmic in parts, with what a start and the
# first commands load first; and the pages to read (cmd/cosmic/pages.tl). The cosmic in bin/ is to carry a core for wasm (`bin/zig build boot
# -Dboot-cores=all`).
set -e
tree=$(cd "$(dirname "$0")/.." && pwd); out=$tree/desktop/out
made=$(mktemp -d); trap 'rm -r "$made"' EXIT
# The program is of a copy that has the commit as its name, so that `cosmic --version` and `cosmic desktop status` say it there.
# `pack` first builds a tool anew that is older than its tree, which `-e` does not.
cd "$tree"; "$tree/bin/cosmic" pack > "$made/tool"
"$tree/bin/cosmic" -e "local Row, Stamp = require('ci.artifact_row'), require('internal.build.commit_stamp')
assert(Fs.write('$made/named', Row.with(assert(Fs.read((assert(require('cosmic.proc').executable())))), '$made/named.db', nil, (assert(Stamp.read('.')))), 0x1c0))"
# What the tab's node, a terminal and its first commands load: small, as the page waits for it, and whole, so that a network that goes away later ends no shell.
cd "$made"; ./named pack --page page --first cmd.cosmic.dispatch,cmd.cosmic.stale,cmd.cosmic.verb_list,cmd.cosmic.verb_help,cmd.cosmic.version,cosmic.removed,cmd.cosmic.sh,cmd.cosmic.help.sh,internal.build.bare,internal.build.line_editor,internal.shell.session,internal.shell.commands_files,internal.shell.commands_text,cmd.cosmic.tabos.main,cmd.cosmic.tabos.talk,cmd.cosmic.tabos.commands,cmd.cosmic.tabos.desktop,cmd.cosmic.tabos.measure,cmd.cosmic.tabos.pieces
./named -e 'assert(require("cmd.cosmic.pages").write("pages"))'
rm -rf "$out"; mkdir "$out"
mv "$made/page/program" "$out/cosmic"; mv "$made/pages" "$out"; mv "$made/page/core.wasm" "$made/page/launcher.bin" "$out"
