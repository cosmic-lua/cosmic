--- `cosmic machine`: runs programs for a client that asks by messages ([`cosmic.machine`]). It reads requests from
--- standard input and writes what happens to standard output, one JSON object per line, until its input ends. A user
--- interface starts it, in a web page or on this machine.
---
--- If you pass a file, it is the machine's disk: a volume ([`cosmic.volume`]), created if it does not exist. Programs
--- have it at `/machine`, their home and the directory they start in. Without a file, they have the files of the
--- directory where the machine was started.
---
--- A client can give the machine a person's key for a host. Programs then send `key:HOST` in an authorization header,
--- and the machine puts the key there as the request leaves. The key is in no file and no variable.
---
--- With `--encrypted`, only the key opens the disk, and a new disk is created with that key. The key is 32 random
--- bytes that the client writes to standard input before the first request. An existing disk that is not encrypted is
--- refused.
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
