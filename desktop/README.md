# desktop

The page at https://use.cosmic.as: a desktop in a browser tab whose terminal runs cosmic. This is its source while it
is worked on, in a branch; `cosmic` itself is to serve it.

- `web/` is the page. `programs.sh` makes its programs, which are not kept here: `core.wasm`, the core of both, and the
  databases of `cosmic` and of `tabos` (`cmd/tabos`) in parts of 256 KB. The pages a start reads lie in the first parts,
  so the page starts with those and loads the rest behind the prompt; a program that reads a part before it has come
  fetches it. Any server of plain files will do: no part of a file is ever asked for.
- `../cmd/tabos/` is the tab's own node, its store and the sites of the tailnet.
- `web/chat.js` is the window of `open chat`: `cosmic agent rpc` shown as messages, in the sessions that `cosmic agent chat`
  has too. A question of the page lies in it as long as it is seen whole there.
- `web/agent.js` is what `cosmic agent` may see and do at the desktop, and what it must ask for. `../cmd/tabos/desktop.tl`
  offers that as an MCP server, whose description tells a new session where it runs, the windows and the files' names. What a page load knows of the files that agents made ends with it.
- `serve.mjs` serves `web/` at http://127.0.0.1:8090. `publish.sh DIR` lays out the published branch.
- `web/sw.js` keeps a whole version for a start with no network. To end it in every browser that has it, publish
  `web/sw-off.js` in place of `sw.js` at the root: each start with a network asks for it, and it drops what was kept.
- `tests/` drive the page with Playwright, beside a Headscale that `services.sh` starts.

A link can bring the key to join a tailnet with (`web/invite.js`):
`https://use.cosmic.as/#auth-key=KEY`, and for a control server of your own `&login-server=https://headscale.example.com`,
with `&control-key=mkey:…` where that server does not let a page read its key. The page names the server and asks first.
What follows the `#` reaches no server, and the page takes it out of the address bar at once; the browser's history may
still hold it, so make a key that serves once and ends soon. `tests/exit.cjs` tests the link and the exit node.
