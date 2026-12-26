--- The help of every verb: how to load its command, and the sections and order that `cosmic help` prints them in. It loads
--- no verb's own module, so a verb may read it; [`cmd.cosmic.verb_list`] adds to each what runs it.

local type Flags = require("cosmic.flags")

local record verb_help
  --- How to load each verb's command, by the verb: cmd/cosmic/help/<verb>.tl.
  commands: {string: function(): Flags.Command}
  --- The help index's sections, each a title and the verbs under it, in
  --- order. Together they name every verb once, and set its place.
  groups: {{string}}
  --- Every verb, in the order of [`verb_help.groups`]: the order help prints them in.
  order: {string}
end

verb_help.groups = {
  { "Running code", "run", "standalone", "eval", "repl", "sh", "version", "sandbox", "agent" },
  { "Project", "test", "check", "fix", "build", "deploy", "lsp" },
  { "Quick tools", "sql", "json", "hash", "codec", "archive", "fetch", "time", "rand", "qr", "image", "git", "profile", "acme", "tailscale", "wireguard", "desktop", "mcp", "compile" },
  { "Lookup", "docs", "uses", "todos", "help" },
  { "This binary", "pack", "bom", "release", "cache" },
}

--- The verbs of `groups` in turn: slot 1 of a group is its title, and its verbs follow.
local function order_of(groups: {{string}}): {string}
  local out: mut {string} = {}
  for _, group in ipairs(groups) do
    for slot = 2, #group do
      out[#out + 1] = group[slot]
    end
  end
  return out
end

verb_help.order = order_of(verb_help.groups)

verb_help.commands = {
  run = function(): Flags.Command return require("cmd.cosmic.help.run") end,
  standalone = function(): Flags.Command return require("cmd.cosmic.help.standalone") end,
  eval = function(): Flags.Command return require("cmd.cosmic.help.eval") end,
  repl = function(): Flags.Command return require("cmd.cosmic.help.repl") end,
  desktop = function(): Flags.Command return require("cmd.cosmic.help.desktop") end,
  sh = function(): Flags.Command return require("cmd.cosmic.help.sh") end,
  version = function(): Flags.Command return require("cmd.cosmic.help.version") end,
  sandbox = function(): Flags.Command return require("cmd.cosmic.help.sandbox") end,
  agent = function(): Flags.Command return require("cmd.cosmic.help.agent") end,
  test = function(): Flags.Command return require("cmd.cosmic.help.test") end,
  check = function(): Flags.Command return require("cmd.cosmic.help.check") end,
  fix = function(): Flags.Command return require("cmd.cosmic.help.fix") end,
  build = function(): Flags.Command return require("cmd.cosmic.help.build") end,
  deploy = function(): Flags.Command return require("cmd.cosmic.help.deploy") end,
  lsp = function(): Flags.Command return require("cmd.cosmic.help.lsp") end,
  sql = function(): Flags.Command return require("cmd.cosmic.help.sql") end,
  json = function(): Flags.Command return require("cmd.cosmic.help.json") end,
  hash = function(): Flags.Command return require("cmd.cosmic.help.hash") end,
  codec = function(): Flags.Command return require("cmd.cosmic.help.codec") end,
  archive = function(): Flags.Command return require("cmd.cosmic.help.archive") end,
  fetch = function(): Flags.Command return require("cmd.cosmic.help.fetch") end,
  time = function(): Flags.Command return require("cmd.cosmic.help.time") end,
  rand = function(): Flags.Command return require("cmd.cosmic.help.rand") end,
  qr = function(): Flags.Command return require("cmd.cosmic.help.qr") end,
  image = function(): Flags.Command return require("cmd.cosmic.help.image") end,
  profile = function(): Flags.Command return require("cmd.cosmic.help.profile") end,
  git = function(): Flags.Command return require("cmd.cosmic.help.git") end,
  acme = function(): Flags.Command return require("cmd.cosmic.help.acme") end,
  tailscale = function(): Flags.Command return require("cmd.cosmic.help.tailscale") end,
  wireguard = function(): Flags.Command return require("cmd.cosmic.help.wireguard") end,
  mcp = function(): Flags.Command return require("cmd.cosmic.help.mcp") end,
  compile = function(): Flags.Command return require("cmd.cosmic.help.compile") end,
  docs = function(): Flags.Command return require("cmd.cosmic.help.docs") end,
  uses = function(): Flags.Command return require("cmd.cosmic.help.uses") end,
  todos = function(): Flags.Command return require("cmd.cosmic.help.todos") end,
  help = function(): Flags.Command return require("cmd.cosmic.help.help") end,
  pack = function(): Flags.Command return require("cmd.cosmic.help.pack") end,
  bom = function(): Flags.Command return require("cmd.cosmic.help.bom") end,
  release = function(): Flags.Command return require("cmd.cosmic.help.release") end,
  cache = function(): Flags.Command return require("cmd.cosmic.help.cache") end,
}

return verb_help
