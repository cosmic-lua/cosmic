--- Every verb `cosmic` knows, in one table: how to load its command
--- (cmd/cosmic/help/<verb>.tl, whose overview is its prose) and, for a verb
--- with a module of its own, how to load its `spec`
--- (cmd/cosmic/verb_spec.tl). Each is loaded only when asked, so a command
--- line loads the one verb it runs. The verbs that name a file to run
--- (`run`, `standalone`, `eval`, `version`) have no spec, and `help`'s is
--- [`cmd.cosmic.help`]'s own, which reads this table. `groups` sets the sections and order of
--- `cosmic help`, and [`cmd.cosmic.cli`] builds the help index from both.
--- It also names the verbs that run at the root of their tree
--- (`tree_paths`), so a verb not among them loads no
--- [`cmd.cosmic.tree_root`].
---
--- Adding a verb takes a module with a `spec`, a module
--- cmd/cosmic/help/<verb>.tl, an entry in `verbs` and its place in a group.
--- The spec also names a `guide` and `tests`; cmd/cosmic/verb_list_test.tl
--- holds them to doc/guides/quickstart.md and the tree's tests.

local type Flags = require("cosmic.flags")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb_list
  --- How to load a verb's spec.
  type Load = function(): verb_spec.Spec

  --- What the table holds of one verb.
  record Entry
    --- Loads the verb's command ([`cmd.cosmic.cli.verbs`]).
    command: function(): Flags.Command
    --- Loads the verb's spec; nil for a verb that runs code, and for `help`.
    spec?: Load
  end

  --- Every verb, by its name.
  verbs: {string: Entry}

  --- The help index's sections, each a title and the verbs under it, in
  --- order. Together they name every verb once, and set its place.
  groups: {{string}}

  --- Every verb, in the order of [`verb_list.groups`]: the order help prints them in.
  order: {string}

  --- The verbs of earlier releases, each with what does its job now: a line that gives one, or `help` of one, is
  --- refused with it.
  removed: {string: string}

  --- Words other tools name a job by, and options that ask for one, each with what does it here: a line that gives one,
  --- or `help` of a word, is refused with it, as [`Flags.nearest`] cannot find it. None is a verb.
  hints: {string: string}

  --- The verbs that run at the root of the tree they are started in ([`cmd.cosmic.tree_root`]), each by which of its
  --- words are paths to read from where it was started: all of them ("all"), all but the first ("rest"), only those
  --- naming something that exists ("named"), or none that matter ("none": `docs`). `sql` looks in the working
  --- directory only, by its documentation. Kept here, which every verb's command line loads, so a verb not among them
  --- loads no [`cmd.cosmic.tree_root`].
  tree_paths: {string: string}
end

verb_list.tree_paths = {
  test = "named", fix = "all", check = "all", build = "all", uses = "rest", todos = "named",
  docs = "none",
}

verb_list.groups = {
  { "Running code", "run", "standalone", "eval", "repl", "sh", "version", "sandbox", "agent" },
  { "Project", "test", "check", "fix", "build", "lsp" },
  { "Quick tools", "sql", "json", "hash", "codec", "archive", "fetch", "time", "rand", "qr", "image", "git", "profile", "acme", "tailscale", "wireguard", "desktop", "mcp", "compile" },
  { "Lookup", "docs", "uses", "todos", "help" },
  { "This binary", "pack", "bom", "release", "cache" },
}

verb_list.removed = {
  refresh = "`cosmic pack [<file>] -o <copy> --refresh all` writes a copy with newer certificates and time zones; " ..
    "--refresh cacert,tzdata chooses datasets, and --cacert, --onecrl and --tzdata read one from a file",
  db = "`cosmic cache` names the databases and their sizes, `cosmic sql --build` lists the tables of build.db, and " ..
    "`cosmic sql --build 'SELECT name, sum(pgsize) FROM dbstat GROUP BY name'` says what each costs in bytes",
  tailnet = "`cosmic tailscale proxy` and `cosmic tailscale browse` do the same, with the same options",
}

local FIX <const> = "`cosmic fix` formats files, and `cosmic check` says which are not"
local CHECK <const> = "`cosmic check` checks format, links and types"
local CODEC <const> = "`cosmic codec` encodes and decodes hex and base64"
local ARCHIVE <const> = "`cosmic archive` creates, extracts and lists tar and zip files"
local FETCH <const> = "`cosmic fetch <url>` prints what a URL holds"
local PROJECT <const> = "`cosmic docs project` builds a project, step by step"
local RELEASE <const> = "`cosmic release get -o <file>` downloads the latest release"
local VERSION <const> = "`cosmic --version` names this build"

verb_list.hints = {
  fmt = FIX, format = FIX,
  lint = CHECK, typecheck = CHECK, ["--check"] = CHECK,
  bench = "`cosmic test --bench` times a tree's benches",
  base64 = CODEC, hex = CODEC,
  tar = ARCHIVE, zip = ARCHIVE,
  uuid = "`cosmic rand uuid` prints one",
  curl = FETCH, get = FETCH,
  init = PROJECT, new = PROJECT,
  update = RELEASE, upgrade = RELEASE,
  licenses = "`cosmic bom licenses` prints the notices of this binary's components",
  clean = "`cosmic cache clean` removes the build directory and the shared caches",
  ["-v"] = VERSION, ["-V"] = VERSION,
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

verb_list.order = order_of(verb_list.groups)

verb_list.verbs = {
  -- Running code
  run = {
    command = function(): Flags.Command return require("cmd.cosmic.help.run") end,
  },
  standalone = {
    command = function(): Flags.Command return require("cmd.cosmic.help.standalone") end,
  },
  eval = {
    command = function(): Flags.Command return require("cmd.cosmic.help.eval") end,
  },
  repl = {
    command = function(): Flags.Command return require("cmd.cosmic.help.repl") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.repl").spec end,
  },
  desktop = {
    command = function(): Flags.Command return require("cmd.cosmic.help.desktop") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.desktop").spec end,
  },
  sh = {
    command = function(): Flags.Command return require("cmd.cosmic.help.sh") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.sh").spec end,
  },
  version = {
    command = function(): Flags.Command return require("cmd.cosmic.help.version") end,
  },
  sandbox = {
    command = function(): Flags.Command return require("cmd.cosmic.help.sandbox") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.sandbox").spec end,
  },
  agent = {
    command = function(): Flags.Command return require("cmd.cosmic.help.agent") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.agent").spec end,
  },
  -- Project
  test = {
    command = function(): Flags.Command return require("cmd.cosmic.help.test") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.test").spec end,
  },
  check = {
    command = function(): Flags.Command return require("cmd.cosmic.help.check") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.check").spec end,
  },
  fix = {
    command = function(): Flags.Command return require("cmd.cosmic.help.fix") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.fix").spec end,
  },
  build = {
    command = function(): Flags.Command return require("cmd.cosmic.help.build") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.build").spec end,
  },
  lsp = {
    command = function(): Flags.Command return require("cmd.cosmic.help.lsp") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.lsp").spec end,
  },
  -- Quick tools
  sql = {
    command = function(): Flags.Command return require("cmd.cosmic.help.sql") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.sql").spec end,
  },
  json = {
    command = function(): Flags.Command return require("cmd.cosmic.help.json") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.json").spec end,
  },
  hash = {
    command = function(): Flags.Command return require("cmd.cosmic.help.hash") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.hash").spec end,
  },
  codec = {
    command = function(): Flags.Command return require("cmd.cosmic.help.codec") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.codec").spec end,
  },
  archive = {
    command = function(): Flags.Command return require("cmd.cosmic.help.archive") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.archive").spec end,
  },
  fetch = {
    command = function(): Flags.Command return require("cmd.cosmic.help.fetch") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.fetch").spec end,
  },
  time = {
    command = function(): Flags.Command return require("cmd.cosmic.help.time") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.time").spec end,
  },
  rand = {
    command = function(): Flags.Command return require("cmd.cosmic.help.rand") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.rand").spec end,
  },
  qr = {
    command = function(): Flags.Command return require("cmd.cosmic.help.qr") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.qr").spec end,
  },
  image = {
    command = function(): Flags.Command return require("cmd.cosmic.help.image") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.image").spec end,
  },
  profile = {
    command = function(): Flags.Command return require("cmd.cosmic.help.profile") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.profile").spec end,
  },
  git = {
    command = function(): Flags.Command return require("cmd.cosmic.help.git") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.git").spec end,
  },
  acme = {
    command = function(): Flags.Command return require("cmd.cosmic.help.acme") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.acme").spec end,
  },
  tailscale = {
    command = function(): Flags.Command return require("cmd.cosmic.help.tailscale") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.tailscale").spec end,
  },
  wireguard = {
    command = function(): Flags.Command return require("cmd.cosmic.help.wireguard") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.wireguard").spec end,
  },
  mcp = {
    command = function(): Flags.Command return require("cmd.cosmic.help.mcp") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.mcp").spec end,
  },
  compile = {
    command = function(): Flags.Command return require("cmd.cosmic.help.compile") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.compile").spec end,
  },
  -- Lookup
  docs = {
    command = function(): Flags.Command return require("cmd.cosmic.help.docs") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.docs").spec end,
  },
  uses = {
    command = function(): Flags.Command return require("cmd.cosmic.help.uses") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.uses").spec end,
  },
  todos = {
    command = function(): Flags.Command return require("cmd.cosmic.help.todos") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.todos").spec end,
  },
  help = {
    command = function(): Flags.Command return require("cmd.cosmic.help.help") end,
  },
  -- This binary
  pack = {
    command = function(): Flags.Command return require("cmd.cosmic.help.pack") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.pack").spec end,
  },
  bom = {
    command = function(): Flags.Command return require("cmd.cosmic.help.bom") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.bom").spec end,
  },
  release = {
    command = function(): Flags.Command return require("cmd.cosmic.help.release") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.release").spec end,
  },
  cache = {
    command = function(): Flags.Command return require("cmd.cosmic.help.cache") end,
    spec = function(): verb_spec.Spec return require("cmd.cosmic.cache").spec end,
  },
}

--- Every verb's spec, in help's order ([`verb_list.order`]).
function verb_list.specs(): mut {verb_spec.Spec}
  local specs: mut {verb_spec.Spec} = {}
  for _, name in ipairs(verb_list.order) do
    local entry = verb_list.verbs[name]
    if entry ~= nil and entry.spec ~= nil then specs[#specs + 1] = entry.spec() end
  end
  return specs
end

--- The spec of the verb `name`, loading that verb's module alone, or nil
--- when no listed verb with a spec has that name.
function verb_list.find(name: string): verb_spec.Spec?
  local entry = verb_list.verbs[name]
  if entry == nil or entry.spec == nil then return nil end
  return entry.spec()
end

return verb_list
