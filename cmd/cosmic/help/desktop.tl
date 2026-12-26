--- `cosmic desktop [--listen host:port]`: serves a desktop that runs in a browser tab, until a signal stops it. Open the
--- address that it prints. The page has terminals, files, windows and an agent, and all that they run is this cosmic, as
--- WebAssembly in the tab: nothing runs on the machine that serves it. It is the page of https://use.cosmic.as.
---
--- The cosmic has the whole page in it, so it needs no network. The tab keeps its files in the browser, under the address of
--- the page: with another port the desktop starts empty, and the files are there again at the old one.
---
--- It has pages to read too, with no desktop: /docs, /errors, /guides and /help, where `/docs/cosmic.csv` or `/errors/nil_not_allowed`
--- shows what `cosmic docs` says of that name, and with `.md` after it as Markdown.
---
--- `cosmic download`, typed in a terminal of the desktop, saves a cosmic with that desktop in it: the files, the windows
--- and the keys of models and of GitHub, sealed under a key that the page shows once. `desktop` of that file asks for the
--- key and goes on from there, in a browser that has no desktop at this address yet.
--- Whoever gets a copy of that file gets the sealed desktop with it, and so does what `pack` makes of it. The two do not follow each other, and
--- the new one is a new machine to a tailnet.
---
--- It listens at 127.0.0.1:8088. Another machine reaches the page only over https, since a browser gives a page over plain
--- http no storage of its own: put a server with a certificate in front, or `tailscale serve` of Tailscale's own program.
---
--- It exits 0 when a signal stops it, 5 where it cannot listen or this cosmic has no core for wasm (one that was booted for its own system alone),
--- and 2 on a command line it refuses.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "serve a desktop in a browser tab",
  usage = "[--listen host:port]",
  spec = {
    ["--listen"] = { value = "host:port", default = "127.0.0.1:8088", about = "where to serve it, a numeric address" },
  },
  examples = {
    { line = "", about = "a desktop at http://localhost:8088" },
  },
}

return command
