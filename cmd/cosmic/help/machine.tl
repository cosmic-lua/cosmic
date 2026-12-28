--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]).
--- It reads requests from its standard input and writes what happens to
--- its standard output, a JSON object a line, and runs until its input
--- ends. A user interface starts it, in a web page or on this machine.
---
--- With a file, that is the machine's disk: a volume ([`cosmic.volume`]),
--- made where it is not there, that the programs have at `/machine`, their
--- home and the directory they start in. Without one they have the files
--- of the directory where the machine was started.
---
--- A client can give it the key of a person for a host. Programs then
--- send `key:HOST` in an authorization header, and the machine puts the
--- key there as the request leaves. The key is in no file and no variable.
---
--- With `--encrypted` the disk is one that only its key opens, and a new
--- one is made with it. The key is 32 random bytes, which the client
--- writes to standard input ahead of the first request. A disk that is
--- there and not encrypted is refused.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run programs for a client, by messages",
  usage = "[--encrypted] [<file>]",
  examples = {
    { line = "", about = "serve one client over standard input and output" },
    { line = "home.db", about = "the same, with the files of the machine in home.db" },
  },
  spec = {
    ["--encrypted"] = { about = "the file is encrypted: its key is the first 32 bytes of standard input" },
  },
}

return command
