--- Help for the `cosmic` verbs: `cosmic help` prints an index of them
--- and `cosmic help <verb>` one verb's full text. Each verb is a module
--- of its own, cmd/cosmic/help/<verb>.tl: its overview is the verb's text
--- (`cosmic docs cmd.cosmic.help.test`, [`cmd.cosmic.help.build`], ... show it), and
--- it returns the verb's [`Flags.Command`]. A verb's own code requires
--- that module alone. Where a module has the verb's name (`json`, `test`),
--- `cosmic docs json` shows the module and ends with a line pointing to
--- the verb. This is not an argument parser for a project's own command
--- line: a project's cmd/<name>/main.tl gets its arguments as a plain
--- array, and `Flags.parse(argv, 1, spec)` from cosmic.flags reads its
--- options, or `Flags.dispatch(argv, 1, commands, name)` its commands --
--- see argv.
---
--- The index comes from each verb's `usage` and `about` and from `groups`,
--- a verb's page from its module's overview and its `spec`, in the order
--- `order` gives.

local Flags = require("cosmic.flags")

local record Module
  --- Each verb as [`Flags.Command`] records it, by verb. Its `spec` is the
  --- verb's options, as [`Flags.parse`] reads a spec: what the verb parses
  --- its command line with, and what `cosmic help` lists beneath its
  --- prose, so the two cannot drift apart; a verb with none leaves it
  --- out. Its `about` is what the verb does, as one short phrase for the
  --- index, and its `usage` what follows the verb's name on its line
  --- there. The four typed as no word of their own -- `cosmic <file.tl>`,
  --- `--standalone`, `-e` and `--version` -- have the `usage` that follows
  --- what is typed instead. No verb's `run` is set.
  verbs: {string: Flags.Command}
  --- The index's sections, each a title and the verbs under it, in
  --- order. Together they name every verb once, and set its place.
  groups: {{string}}
  --- Every verb, in the order of [`Module.groups`]: the order help
  --- prints them in.
  order: {string}
end

local GROUPS <const>: {{string}} = {
  { "Running code", "run", "standalone", "eval", "version", "sandbox", "agent" },
  { "Project", "test", "fix", "build", "db", "lsp" },
  { "Quick tools", "sql", "cache", "json", "hash", "codec", "archive", "fetch", "time", "rand", "qr", "profile", "acme", "tailscale", "mcp", "compile" },
  { "Lookup", "docs", "uses", "todos", "help" },
  { "This binary", "bom", "refresh", "release" },
}

--- The verbs of `groups` in turn: slot 1 of a group is its title, and
--- its verbs follow.
local function order_of(groups: {{string}}): {string}
  local out: mut {string} = {}
  for _, group in ipairs(groups) do
    for slot = 2, #group do
      out[#out + 1] = group[slot]
    end
  end
  return out
end

local module: Module = {
  verbs = {
    run = require("cmd.cosmic.help.run"),
    standalone = require("cmd.cosmic.help.standalone"),
    eval = require("cmd.cosmic.help.eval"),
    version = require("cmd.cosmic.help.version"),
    test = require("cmd.cosmic.help.test"),
    fix = require("cmd.cosmic.help.fix"),
    build = require("cmd.cosmic.help.build"),
    db = require("cmd.cosmic.help.db"),
    lsp = require("cmd.cosmic.help.lsp"),
    sql = require("cmd.cosmic.help.sql"),
    cache = require("cmd.cosmic.help.cache"),
    json = require("cmd.cosmic.help.json"),
    hash = require("cmd.cosmic.help.hash"),
    codec = require("cmd.cosmic.help.codec"),
    archive = require("cmd.cosmic.help.archive"),
    fetch = require("cmd.cosmic.help.fetch"),
    time = require("cmd.cosmic.help.time"),
    rand = require("cmd.cosmic.help.rand"),
    qr = require("cmd.cosmic.help.qr"),
    profile = require("cmd.cosmic.help.profile"),
    acme = require("cmd.cosmic.help.acme"),
    tailscale = require("cmd.cosmic.help.tailscale"),
    mcp = require("cmd.cosmic.help.mcp"),
    docs = require("cmd.cosmic.help.docs"),
    uses = require("cmd.cosmic.help.uses"),
    todos = require("cmd.cosmic.help.todos"),
    bom = require("cmd.cosmic.help.bom"),
    refresh = require("cmd.cosmic.help.refresh"),
    release = require("cmd.cosmic.help.release"),
    agent = require("cmd.cosmic.help.agent"),
    sandbox = require("cmd.cosmic.help.sandbox"),
    compile = require("cmd.cosmic.help.compile"),
    help = require("cmd.cosmic.help.help"),
  },
  groups = GROUPS,
  order = order_of(GROUPS),
}

return module
