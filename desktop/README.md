# desktop

The page at https://use.cosmic.as: a desktop in a browser tab whose terminal runs cosmic. This is its source while it
is worked on, in a branch; `cosmic` itself is to serve it.

- `web/` is the page. `web/cosmic.wasm` is `cosmic pack -o web/cosmic.wasm --arch wasi-wasm32 --without launcher`, and
  `web/tabos.wasm` is `cosmic build --arch wasi-wasm32 cmd/tabos`: neither is kept here.
- `../cmd/tabos/` is the tab's own node, its store and the sites of the tailnet.
- `serve.mjs` serves `web/` at http://127.0.0.1:8090. `publish.sh DIR` lays out the published branch.
- `tests/` drive the page with Playwright, beside a Headscale that `services.sh` starts.

A link can bring the key to join a tailnet with (`web/invite.js`):
`https://use.cosmic.as/#auth-key=KEY`, and for a control server of your own `&login-server=https://headscale.example.com`,
with `&control-key=mkey:…` where that server does not let a page read its key. The page names the server and asks first.
What follows the `#` reaches no server, and the page takes it out of the address bar at once; the browser's history may
still hold it, so make a key that serves once and ends soon. `tests/exit.cjs` tests the link and the exit node.
