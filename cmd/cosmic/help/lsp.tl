--- `cosmic lsp [--stdio] [--listen [host:]port] [--socket path]`: a
--- Language Server Protocol server for Teal, which an editor starts.
--- It publishes the checker's errors and warnings as a document is
--- opened, changed or saved, checked in memory as the editor holds it
--- and as a build checks it, with a project's `require` found as a
--- build finds modules, from open documents, then the modules a build
--- stages of the workspace's root, staged again when the editor says a
--- file changed on disk, then the binary's `cosmic.*`; it responds to hover
--- with a symbol's docs, as `cosmic docs`, to go to definition
--- with where a name is declared, formats a document as
--- `cosmic fix` does, and says what each part of it is, for the editor
--- to color. It serves one editor over standard input and
--- output, or, with `--listen` (a numeric IPv4 host or a bracketed
--- IPv6 one, the loopback when only a port is given) or `--socket`,
--- each editor that connects until SIGHUP, SIGINT or SIGTERM. Whoever reaches
--- a listener reads the files below the root it names, unasked who it
--- is: it warns on standard error when it listens beyond the loopback.
--- One that runs from cosmic's checkout ends its connections and starts
--- again, at the same address, once the checkout has a newer tool: an
--- editor connects again.
--- `--stdio` takes neither of the others.
--- A socket file already there is left for a person to remove.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "a language server for editors",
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
