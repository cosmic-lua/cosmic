# desktop

The page at https://use.cosmic.as: a desktop in a browser tab whose terminal runs cosmic. This is its source while it
is worked on, in a branch; `cosmic` itself is to serve it.

- `web/` is the page. `programs.sh` makes its programs, which are not kept here: `core.wasm`, the core of both, and the
  databases of `cosmic` and of `tabos` (`cmd/tabos`) in parts of 256 KB. The pages a start reads lie in the first parts,
  so the page starts with those and loads the rest behind the prompt; a program that reads a part before it has come
  fetches it. Any server of plain files will do: no part of a file is ever asked for.
- `../cmd/tabos/` is the tab's own node, its store and the sites of the tailnet.
- `serve.mjs` serves `web/` at http://127.0.0.1:8090. `publish.sh DIR` lays out the published branch.
- `tests/` drive the page with Playwright, beside a Headscale that `services.sh` starts.
