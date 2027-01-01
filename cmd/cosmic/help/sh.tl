--- `cosmic sh`: a shell with its commands in it.
--- @public

local Flags = require("cosmic.flags")

local command: Flags.Command = {
  about = "run a shell, with its commands in it",
  usage = "[--inferno] [-i] [-e] [-u] [-x] [-o <option>] [-c <commands> | -s | <file>|-] [args]",
  spec = {
    ["--inferno"] = { about = "be the shell of Inferno; stands first, and `cosmic sh --inferno --help` is a page on it" },
    ["-c"] = { value = "commands", about = "run these commands; the words after are `$0`, `$1` and on" },
    ["-i"] = { about = "print the prompt even when input is not a terminal" },
    ["-s"] = { about = "read the commands from the input; every word after is an argument" },
    ["-o"] = { value = "option", about = "set a `set -o` option, such as `pipefail`; `nowords` keeps the prompt from an agent" },
    ["-e"] = { about = "end at the first command that fails, as `set -e`" },
    ["-u"] = { about = "refuse a variable that is not set, as `set -u`" },
    ["-x"] = { about = "print each command before it runs, as `set -x`" },
  },
  examples = {
    { line = "", about = "a prompt" },
    { line = "-c 'ls | wc -l'", about = "run a line" },
    { line = "build.sh all", about = "run a file of commands with an argument" },
  },
}

return command
