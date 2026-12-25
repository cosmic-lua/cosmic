--- `cosmic desktop [--listen host:port]`: serves a desktop that runs in a browser tab, until a signal stops it. Open the
--- address that it prints. The page has terminals, files, windows and an agent, and all that they run is this cosmic, as
--- WebAssembly in the tab: nothing runs on the machine that serves it. It is the page of https://use.cosmic.as.
---
--- The cosmic has the whole page in it, so it needs no network. The tab keeps its files in the browser, under the address of
--- the page: with another port the desktop starts empty, and the files are there again at the old one.
---
--- It listens at 127.0.0.1:8088. Another machine reaches the page only over https, since a browser gives a page over plain
--- http no storage of its own: put a server with a certificate in front, or `tailscale serve` of Tailscale's own program.
---
--- It exits 0 when a signal stops it, 5 where it cannot listen or this cosmic has no core for wasm (one that was booted for its own system alone),
--- and 2 on a command line it refuses.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "serve a desktop that runs cosmic in a browser tab",
  usage = "[--listen host:port]",
  spec = {
    ["--listen"] = { value = "host:port", default = "127.0.0.1:8088", about = "where to serve it, a numeric address" },
  },
  examples = {
    { line = "", about = "a desktop at http://127.0.0.1:8088" },
  },
}

return command
