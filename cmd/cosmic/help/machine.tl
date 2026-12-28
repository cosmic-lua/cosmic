--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]).
--- It reads requests from its standard input and writes what happens to
--- its standard output, a JSON object a line, and runs until its input
--- ends. A user interface starts it, in a web page or on this machine.
---
--- With a file, that is the machine's disk: a volume ([`cosmic.volume`]),
--- made where it is not there, that the programs have at `/machine`, their
--- home and the directory they start in. Without one they have the files
--- of the directory where the machine was started.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "[<file>]",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
    { line = "home.db", about = "the same, with the files of the machine in home.db" },
  },
  spec = {},
}

return command
