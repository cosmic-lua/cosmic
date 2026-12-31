--- `cosmic inferno`: the shell of Inferno.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run Inferno's shell, whose values are lists and blocks",
  usage = "[-i] [-e] [-x] [-c <commands> | <file>] [args]",
  spec = {
    ["-i"] = { about = "print the prompt even when input is not a terminal" },
    ["-c"] = { value = "commands", about = "run these commands; the words after are `$*`" },
    ["-e"] = { about = "end at the first command that fails" },
    ["-x"] = { about = "print each command before it runs" },
  },
  examples = {
    { line = "", about = "a prompt" },
    { line = "-c 'for f in *.md { wc -l $f }'", about = "run a line" },
    { line = "build all", about = "run a file of commands with an argument" },
  },
}

return command
