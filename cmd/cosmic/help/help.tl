--- `cosmic help [verb | exit]`: with no word, the guides to start
--- from, an index of every verb, one line each, and where to read
--- more. `cosmic help <verb>`
--- prints that verb's usage, summary, options, examples and full text. `cosmic help
--- exit` prints the exit codes and summary every verb shares.
--- `cosmic <verb> --help` is `cosmic help <verb>`. `cosmic help
--- <verb> <subcommand>...` prints a subcommand's own help, at any
--- depth (`cosmic help tailscale file get`), as do `cosmic <verb>
--- <subcommand>... --help` and `cosmic <verb> help <subcommand>...`.
---
--- `cosmic help` keeps within the terminal's width where that is below
--- 80 columns, and `COLUMNS` names another width.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "show this index, or a verb's full text",
  usage = "[verb]",
  examples = {
    { line = "", about = "show the index of verbs" },
    { line = "json", about = "show one verb's full text" },
  },
}

return command
