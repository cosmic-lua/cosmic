--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]).
--- It reads requests from its standard input and writes what happens to
--- its standard output, a JSON object a line, and runs until its input
--- ends. A user interface starts it, in a web page or on this machine.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
  },
  spec = {},
}

return command
