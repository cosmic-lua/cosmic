# use.cosmic.as

A desktop in a browser tab: a terminal whose shell runs the cosmic command line,
as WebAssembly. It makes the tab a machine on your tailnet, encrypts what the
tab keeps with a passkey, and gives `cosmic agent` an OpenRouter key.

- `core.wasm` and `cosmic/`: the cosmic tool, `cosmic pack --arch wasi-wasm32 --without launcher`, its database in parts.
- `tabos/`: the tab's own node and store, from `source/`,
  `cosmic build --arch wasi-wasm32 cmd/tabos`.
- `kernel.js` starts each command in a worker of its own (`program.js`) and is its
  way to the tailnet, to https sites and to the files.

The library and the core are on the branch `claude/project-thread-wrt49q` of this
repository. This branch always holds one commit.

Everything but `index.html` lies in a folder named by what it holds (`source/publish.sh`),
so that a browser's cache never mixes two versions. `app.js` and `style.css` at the root
are for an old `index.html` in a cache.

The colors are those of Pierre Dark for protanopia and deuteranopia, from `@pierre/theme`
(Apache License 2.0; the theme is built on `primer/github-vscode-theme`, MIT). The letters
are IBM Plex Sans and Mono (SIL Open Font License, `fonts/LICENSE.txt` in the version's folder).
