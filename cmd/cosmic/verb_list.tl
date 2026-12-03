--- The verbs `cosmic` dispatches to a module of their own, each by how
--- to load its `spec` (build/verb_spec.tl), loaded only when asked, so a
--- command line loads the one verb it runs. The verbs that name a file
--- to run (`run`, `standalone`, `eval`, `version`) have none, and `help`
--- is cmd/cosmic/dispatch.tl's own. It also names the verbs that run at the
--- root of their tree (`tree_paths`), so a verb not among them loads no
--- [`cmd.cosmic.tree_root`].
---
--- Adding a verb takes a module with a `spec`, a line in `loads` and in
--- `commands`, a module cmd/cosmic/help/<verb>.tl whose overview is its prose,
--- and in [`cmd.cosmic.cli`] its `verbs` entry and its place in a group,
--- which sets its order in help (cmd/cosmic/verb_list_test.tl holds the
--- verbs here to be those groups name). The spec also names a `guide`
--- and `tests` (build/tree_checks/docs.tl's `verbs` holds them to the
--- quickstart and the tree's tests).

local type Flags = require("cosmic.flags")
local verb_spec = require("build.verb_spec")

local record verb_list
  --- How to load a verb's spec.
  type Load = function(): verb_spec.Spec

  --- How to load each verb's spec, by its name.
  loads: {string: Load}

  --- How to load each verb's command ([`cmd.cosmic.cli.verbs`]), by its name: every verb, those with no spec too.
  --- Each loads that verb's module of [`cmd.cosmic.cli`] alone, where [`cmd.cosmic.cli`] loads them all.
  commands: {string: function(): Flags.Command}

  --- The verbs that run at the root of the tree they are started in ([`cmd.cosmic.tree_root`]), each by which of its
  --- words are paths to read from where it was started: all of them ("all"), all but the first ("rest"), only those
  --- naming something that exists ("named"), or none that matter ("none": `docs`). `sql` looks in the working
  --- directory only, by its documentation. Kept here, which every verb's command line loads, so a verb not among them
  --- loads no [`cmd.cosmic.tree_root`].
  tree_paths: {string: string}
end

verb_list.tree_paths = {
  test = "named", fix = "all", build = "all", db = "all", uses = "rest", todos = "named",
  docs = "none",
}

verb_list.loads = {
  test = function(): verb_spec.Spec return require("cmd.cosmic.test").spec end,
  fix = function(): verb_spec.Spec return require("cmd.cosmic.fix").spec end,
  build = function(): verb_spec.Spec return require("cmd.cosmic.build").spec end,
  db = function(): verb_spec.Spec return require("cmd.cosmic.databases").spec end,
  lsp = function(): verb_spec.Spec return require("cmd.cosmic.lsp").spec end,
  sql = function(): verb_spec.Spec return require("cmd.cosmic.sql").spec end,
  cache = function(): verb_spec.Spec return require("cmd.cosmic.cache").spec end,
  json = function(): verb_spec.Spec return require("cmd.cosmic.json").spec end,
  hash = function(): verb_spec.Spec return require("cmd.cosmic.hash").spec end,
  codec = function(): verb_spec.Spec return require("cmd.cosmic.codec").spec end,
  archive = function(): verb_spec.Spec return require("cmd.cosmic.archive").spec end,
  fetch = function(): verb_spec.Spec return require("cmd.cosmic.fetch").spec end,
  time = function(): verb_spec.Spec return require("cmd.cosmic.time").spec end,
  rand = function(): verb_spec.Spec return require("cmd.cosmic.rand").spec end,
  qr = function(): verb_spec.Spec return require("cmd.cosmic.qr").spec end,
  profile = function(): verb_spec.Spec return require("cmd.cosmic.profile").spec end,
  acme = function(): verb_spec.Spec return require("cmd.cosmic.acme").spec end,
  tailscale = function(): verb_spec.Spec return require("cmd.cosmic.tailscale").spec end,
  mcp = function(): verb_spec.Spec return require("cmd.cosmic.mcp").spec end,
  compile = function(): verb_spec.Spec return require("cmd.cosmic.compile").spec end,
  docs = function(): verb_spec.Spec return require("cmd.cosmic.docs").spec end,
  uses = function(): verb_spec.Spec return require("cmd.cosmic.docs").uses_spec end,
  todos = function(): verb_spec.Spec return require("cmd.cosmic.todos").spec end,
  bom = function(): verb_spec.Spec return require("cmd.cosmic.bom").spec end,
  refresh = function(): verb_spec.Spec return require("cmd.cosmic.refresh").spec end,
  release = function(): verb_spec.Spec return require("cmd.cosmic.release").spec end,
  sandbox = function(): verb_spec.Spec return require("cmd.cosmic.sandbox").spec end,
  agent = function(): verb_spec.Spec return require("cmd.cosmic.agent").spec end,
}

verb_list.commands = {
  run = function(): Flags.Command return require("cmd.cosmic.help.run") end,
  standalone = function(): Flags.Command return require("cmd.cosmic.help.standalone") end,
  eval = function(): Flags.Command return require("cmd.cosmic.help.eval") end,
  version = function(): Flags.Command return require("cmd.cosmic.help.version") end,
  sandbox = function(): Flags.Command return require("cmd.cosmic.help.sandbox") end,
  agent = function(): Flags.Command return require("cmd.cosmic.help.agent") end,
  test = function(): Flags.Command return require("cmd.cosmic.help.test") end,
  fix = function(): Flags.Command return require("cmd.cosmic.help.fix") end,
  build = function(): Flags.Command return require("cmd.cosmic.help.build") end,
  db = function(): Flags.Command return require("cmd.cosmic.help.db") end,
  lsp = function(): Flags.Command return require("cmd.cosmic.help.lsp") end,
  sql = function(): Flags.Command return require("cmd.cosmic.help.sql") end,
  cache = function(): Flags.Command return require("cmd.cosmic.help.cache") end,
  json = function(): Flags.Command return require("cmd.cosmic.help.json") end,
  hash = function(): Flags.Command return require("cmd.cosmic.help.hash") end,
  codec = function(): Flags.Command return require("cmd.cosmic.help.codec") end,
  archive = function(): Flags.Command return require("cmd.cosmic.help.archive") end,
  fetch = function(): Flags.Command return require("cmd.cosmic.help.fetch") end,
  time = function(): Flags.Command return require("cmd.cosmic.help.time") end,
  rand = function(): Flags.Command return require("cmd.cosmic.help.rand") end,
  qr = function(): Flags.Command return require("cmd.cosmic.help.qr") end,
  profile = function(): Flags.Command return require("cmd.cosmic.help.profile") end,
  acme = function(): Flags.Command return require("cmd.cosmic.help.acme") end,
  tailscale = function(): Flags.Command return require("cmd.cosmic.help.tailscale") end,
  mcp = function(): Flags.Command return require("cmd.cosmic.help.mcp") end,
  compile = function(): Flags.Command return require("cmd.cosmic.help.compile") end,
  docs = function(): Flags.Command return require("cmd.cosmic.help.docs") end,
  uses = function(): Flags.Command return require("cmd.cosmic.help.uses") end,
  todos = function(): Flags.Command return require("cmd.cosmic.help.todos") end,
  help = function(): Flags.Command return require("cmd.cosmic.help.help") end,
  bom = function(): Flags.Command return require("cmd.cosmic.help.bom") end,
  refresh = function(): Flags.Command return require("cmd.cosmic.help.refresh") end,
  release = function(): Flags.Command return require("cmd.cosmic.help.release") end,
}

--- Every verb's spec, in help's order ([`cmd.cosmic.cli.order`]).
function verb_list.specs(): mut {verb_spec.Spec}
  local Cli = require("cmd.cosmic.cli")
  local specs: mut {verb_spec.Spec} = {}
  for _, name in ipairs(Cli.order) do
    local loader = verb_list.loads[name]
    if loader ~= nil then specs[#specs + 1] = loader() end
  end
  return specs
end

--- The spec of the verb `name`, loading that verb's module alone, or nil
--- when no listed verb has that name.
function verb_list.find(name: string): verb_spec.Spec?
  local loader = verb_list.loads[name]
  if loader == nil then return nil end
  return loader()
end

return verb_list
