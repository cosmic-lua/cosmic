--- `cosmic lsp [--stdio] [--listen [host:]port] [--socket path]`: a Language Server Protocol server for Teal that an
--- editor starts.
---
--- The server publishes the checker's errors when a document is opened, changed or saved. It checks the document in
--- memory as the editor holds it, as a build checks it. It resolves `require` as a build does: open documents first,
--- then modules staged from the workspace root, then the binary's `cosmic.*`. It stages the workspace again when the
--- editor reports a file changed on disk.
---
--- It responds to hover with a symbol's docs (as `cosmic docs` does) and to go to definition with where a name is
--- declared. It formats a document as `cosmic fix` does, and reports what each part of a document is for the editor
--- to color.
---
--- It serves one editor over standard input and output. With `--listen` or `--socket`, it serves each editor that
--- connects until SIGHUP, SIGINT or SIGTERM. `--listen` takes a numeric IPv4 host or a bracketed IPv6 host with a
--- port, or a port alone for the loopback. `--stdio` cannot be used with `--listen` or `--socket`. An existing socket
--- file is left for a person to remove.
---
--- Anyone who reaches a listener can read files below the root it names, with no authentication. The server warns on
--- standard error when it listens beyond the loopback. A server running from cosmic's checkout closes its connections
--- and restarts at the same address once the checkout has a newer tool. An editor then connects again.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run a language server for editors",
  usage = "[--stdio] [--listen [host:]port] [--socket path]",
  examples = {
    { line = "", about = "serve one editor over standard input and output" },
  },
  spec = {
    ["--stdio"] = { about = "serve one editor over standard input and output (the default)" },
    ["--listen"] = { value = "[host:]port",
      about = "serve each editor that connects to this TCP port" },
    ["--socket"] = { value = "path",
      about = "serve each editor that connects to this socket file" },
  },
}

return command
