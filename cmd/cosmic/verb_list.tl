--- What runs each verb of `cosmic` that has a module of its own: how to load its `spec` (cmd/cosmic/verb_spec.tl), only when
--- asked, so a command line loads the one verb it runs. The pages of a file run and of the options (`run`, `standalone`, `eval`,
--- `version`) have none, and `help`'s is [`cmd.cosmic.help`]'s own, which reads this module. The help of each verb, and its
--- place, is in [`cmd.cosmic.verb_help`]. This module also names the verbs that run at the root of their tree
--- (`tree_paths`), so a verb not among them loads no [`cmd.cosmic.tree_root`].
---
--- Adding a verb takes a module with a `spec` and its line in `loads`, and a module cmd/cosmic/help/<verb>.tl with its line
--- and its place in [`cmd.cosmic.verb_help`]. The spec also names a `guide` and `tests`; cmd/cosmic/verb_list_test.tl holds them
--- to doc/guides/quickstart.md and the tree's tests.

local verb_help = require("cmd.cosmic.verb_help")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb_list
  --- How to load a verb's spec.
  type Load = function(): verb_spec.Spec

  --- What loads the spec of each verb with a module of its own, by the verb.
  loads: {string: Load}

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

verb_list.removed = {
  refresh = "`cosmic pack [<file>] -o <copy> --refresh all` writes a copy with newer certificates and time zones; " ..
    "--refresh cacert,tzdata chooses datasets, and --cacert, --onecrl and --tzdata read one from a file",
  db = "`cosmic cache` names the databases and their sizes, `cosmic sql --build` lists the tables of build.db, and " ..
    "`cosmic sql --build 'SELECT name, sum(pgsize) FROM dbstat GROUP BY name'` says what each costs in bytes",
  run = "`cosmic <file.tl> [args]` runs a file, `cosmic -` runs standard input, and `cosmic --standalone <file.tl>` runs a file " ..
    "with no tree",
  eval = "`cosmic -e '<chunk>' [args]` runs a chunk",
  version = "`cosmic --version` names this build",
  hash = "`cosmic sh -c 'sha512sum <file>'` prints a digest and `sha512sum -c <sums>` checks a list, as sha256sum does; a program " ..
    "calls Hash.hex_file, and Hash.hmac for a keyed digest",
  rand = "`cosmic -e 'print(Rand.uuid())'` prints a UUID, and `cosmic -e 'print(Codec.base64url(Rand.entropy(32)!))'` a token; Rand has the rest",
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
--- The hint for a word that is a command of the desktop.
local function desktop(word: string): string
  return "`cosmic desktop " .. word .. "` does this in the desktop"
end

verb_list.hints = {
  fmt = FIX, format = FIX,
  lint = CHECK, typecheck = CHECK, ["--check"] = CHECK,
  bench = "`cosmic test --bench` times a tree's benches",
  base64 = CODEC, hex = CODEC,
  tar = ARCHIVE, zip = ARCHIVE,
  uuid = "`cosmic -e 'print(Rand.uuid())'` prints one",
  curl = FETCH, get = FETCH,
  init = PROJECT, new = PROJECT,
  update = RELEASE .. "; in the desktop, `cosmic desktop update` loads the newest version", upgrade = RELEASE,
  licenses = "`cosmic bom licenses` prints the notices of this binary's components",
  clean = "`cosmic cache clean` removes the build directory and the shared caches",
  status = desktop("status"), lock = desktop("lock"), unlock = desktop("unlock"), erase = desktop("erase"), download = desktop("download"),
  hosts = desktop("hosts"), store = desktop("store"), feedback = desktop("feedback"), desktops = desktop("list"),
  key = "`cosmic agent key` keeps the key of a provider of models, or signs in to GitHub",
  ["-v"] = VERSION, ["-V"] = VERSION,
}

verb_list.loads = {
  repl = function(): verb_spec.Spec return require("cmd.cosmic.repl").spec end,
  desktop = function(): verb_spec.Spec return require("cmd.cosmic.desktop").spec end,
  sh = function(): verb_spec.Spec return require("cmd.cosmic.sh").spec end,
  sandbox = function(): verb_spec.Spec return require("cmd.cosmic.sandbox").spec end,
  agent = function(): verb_spec.Spec return require("cmd.cosmic.agent").spec end,
  test = function(): verb_spec.Spec return require("cmd.cosmic.test").spec end,
  check = function(): verb_spec.Spec return require("cmd.cosmic.check").spec end,
  fix = function(): verb_spec.Spec return require("cmd.cosmic.fix").spec end,
  build = function(): verb_spec.Spec return require("cmd.cosmic.build").spec end,
  lsp = function(): verb_spec.Spec return require("cmd.cosmic.lsp").spec end,
  machine = function(): verb_spec.Spec return require("cmd.cosmic.machine").spec end,
  sql = function(): verb_spec.Spec return require("cmd.cosmic.sql").spec end,
  json = function(): verb_spec.Spec return require("cmd.cosmic.json").spec end,
  codec = function(): verb_spec.Spec return require("cmd.cosmic.codec").spec end,
  archive = function(): verb_spec.Spec return require("cmd.cosmic.archive").spec end,
  fetch = function(): verb_spec.Spec return require("cmd.cosmic.fetch").spec end,
  time = function(): verb_spec.Spec return require("cmd.cosmic.time").spec end,
  qr = function(): verb_spec.Spec return require("cmd.cosmic.qr").spec end,
  image = function(): verb_spec.Spec return require("cmd.cosmic.image").spec end,
  profile = function(): verb_spec.Spec return require("cmd.cosmic.profile").spec end,
  git = function(): verb_spec.Spec return require("cmd.cosmic.git").spec end,
  acme = function(): verb_spec.Spec return require("cmd.cosmic.acme").spec end,
  tailscale = function(): verb_spec.Spec return require("cmd.cosmic.tailscale").spec end,
  wireguard = function(): verb_spec.Spec return require("cmd.cosmic.wireguard").spec end,
  mcp = function(): verb_spec.Spec return require("cmd.cosmic.mcp").spec end,
  compile = function(): verb_spec.Spec return require("cmd.cosmic.compile").spec end,
  docs = function(): verb_spec.Spec return require("cmd.cosmic.docs").spec end,
  uses = function(): verb_spec.Spec return require("cmd.cosmic.uses").spec end,
  todos = function(): verb_spec.Spec return require("cmd.cosmic.todos").spec end,
  pack = function(): verb_spec.Spec return require("cmd.cosmic.pack").spec end,
  bom = function(): verb_spec.Spec return require("cmd.cosmic.bom").spec end,
  release = function(): verb_spec.Spec return require("cmd.cosmic.release").spec end,
  cache = function(): verb_spec.Spec return require("cmd.cosmic.cache").spec end,
}

--- Every verb's spec, in help's order ([`cmd.cosmic.verb_help.order`]).
function verb_list.specs(): mut {verb_spec.Spec}
  local specs: mut {verb_spec.Spec} = {}
  for _, name in ipairs(verb_help.order) do
    local load_spec = verb_list.loads[name]
    if load_spec ~= nil then specs[#specs + 1] = load_spec() end
  end
  return specs
end

--- The spec of the verb `name`, loading that verb's module alone, or nil
--- when no listed verb with a spec has that name.
function verb_list.find(name: string): verb_spec.Spec?
  local load_spec = verb_list.loads[name]
  return if load_spec ~= nil then load_spec() else nil end
end

return verb_list
