# desktop

The page at https://use.cosmic.as: a desktop in a browser tab whose terminal runs cosmic. This is its source while it
is worked on, in a branch; `cosmic` itself is to serve it.

- `web/` is the page. `web/cosmic.wasm` is `cosmic pack -o web/cosmic.wasm --arch wasi-wasm32 --without launcher`, and
  `web/tabos.wasm` is `cosmic build --arch wasi-wasm32 cmd/tabos`: neither is kept here.
- `../cmd/tabos/` is the tab's own node, its store and the sites of the tailnet.
- `serve.mjs` serves `web/` at http://127.0.0.1:8090. `publish.sh DIR` lays out the published branch.
- `tests/` drive the page with Playwright, beside a Headscale that `services.sh` starts.
