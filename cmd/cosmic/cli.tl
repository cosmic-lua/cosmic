--- Help for the `cosmic` verbs. `cosmic help` prints an index of them, and `cosmic help <verb>` prints one verb's
--- full text. Each verb is a module of its own, cmd/cosmic/help/<verb>.tl. Its overview is the verb's text
--- (`cosmic docs cmd.cosmic.help.test`, [`cmd.cosmic.help.build`], ... show it), and it returns the verb's
--- [`Flags.Command`]. A verb's own code requires that module alone. Where a module has the verb's name (`json`,
--- `test`), `cosmic docs json` shows the module and ends with a line pointing to the verb.
---
--- This module is not an argument parser for a project's own command line. A project's cmd/<name>/main.tl gets its
--- arguments as a plain array. `Flags.parse(argv, 1, spec)` from cosmic.flags reads its options, or
--- `Flags.dispatch(argv, 1, commands, name)` reads its commands. See argv.
---
--- The index comes from each verb's `usage` and `about` and from `groups`, in the order `order` gives. A verb's page
--- comes from its module's overview and its `spec`.

local Flags = require("cosmic.flags")

local record Module
  --- Each verb as [`Flags.Command`] records it, by verb. Its `spec` is the verb's options, as [`Flags.parse`] reads a
  --- spec. The verb parses its command line with `spec`, and `cosmic help` lists it beneath the verb's prose, so the
  --- two cannot drift apart. A verb with no options leaves `spec` out. Its `about` is what the verb does, as one
  --- short phrase for the index. Its `usage` is what follows the verb's name on its line in the index. A verb with
  --- `subcommands` can leave it out, and the line then lists them. The four typed
  --- as no word of their own (`cosmic <file.tl>`, `--standalone`, `-e` and `--version`) have the `usage` that follows
  --- what is typed instead. No verb's `run` is set.
  verbs: {string: Flags.Command}
  --- The index's sections, each a title and the verbs under it, in order. Together they list every verb once and set
  --- its place.
  groups: {{string}}
  --- Every verb, in the order of [`Module.groups`]: the order help
  --- prints them in.
  order: {string}
end

local verb_help = require("cmd.cosmic.verb_help")

--- Returns every verb's command, each loaded from [`verb_help.commands`].
local function commands(): {string: Flags.Command}
  local out: mut {string: Flags.Command} = {}
  for name, load_command in pairs(verb_help.commands) do
    out[name] = load_command()
  end
  return out
end

local module: Module = {
  verbs = commands(),
  groups = verb_help.groups,
  order = verb_help.order,
}

return module
