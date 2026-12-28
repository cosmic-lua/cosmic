--- Loads the `spec` (cmd/cosmic/verb_spec.tl) for each `cosmic` verb that has its own module. Each spec loads on
--- demand, so a command line loads only the verb it runs. The file-run and option verbs (`run`, `standalone`, `eval`,
--- `version`) have no spec, and `help` uses its own module [`cmd.cosmic.help`], which reads this module. Each verb's
--- help and order live in [`cmd.cosmic.verb_help`]. This module also lists the verbs that run at the root of their
--- tree (`tree_paths`), so other verbs do not load [`cmd.cosmic.tree_root`].
---
--- To add a verb, create a module with a `spec` and add it to `loads`, then add cmd/cosmic/help/<verb>.tl and
--- register it in [`cmd.cosmic.verb_help`]. The spec also sets `guide` and `tests`. cmd/cosmic/verb_list_test.tl
--- checks them against doc/guides/quickstart.md and the tree's tests.

local verb_help = require("cmd.cosmic.verb_help")
local verb_spec = require("cmd.cosmic.verb_spec")

local record verb_list
  --- How to load a verb's spec.
  type Load = function(): verb_spec.Spec

  --- Loaders for verbs with their own module, keyed by verb name.
  loads: {string: Load}

  --- Removed verbs, each mapped to its replacement message. A command line or `help` call that uses a removed verb is
  --- refused with that message.
  removed: {string: string}

  --- Command names from other tools and option flags, each mapped to the `cosmic` equivalent. A command line that
  --- uses one, or `help` for a word, is refused with that hint because [`Flags.nearest`] cannot match it. None of
  --- these keys is a verb.
  hints: {string: string}

  --- Verbs that run at the root of the tree they are started in ([`cmd.cosmic.tree_root`]). Each value states which
  --- arguments are paths read from the starting directory: all of them ("all"), all but the first ("rest"), only
  --- those naming something that exists ("named"), or none that matter ("none": `docs`). `sql` looks only in the
  --- working directory, per its documentation. This table lives here, where every command line loads it, so other
  --- verbs do not load [`cmd.cosmic.tree_root`].
  tree_paths: {string: string}
end

verb_list.tree_paths = {
  test = "named", fix = "all", check = "all", build = "all", uses = "rest", todos = "named",
  docs = "none",
}

verb_list.removed = {
  refresh = "`cosmic pack [<file>] -o <copy> --refresh all` writes a copy with newer certificates and time zones; " ..
    "--refresh cacert,tzdata chooses datasets, and --cacert, --onecrl and --tzdata read one from a file",
  db = "`cosmic cache` lists the databases and their sizes, `cosmic sql --build` lists the tables of build.db, and " ..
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

local FIX <const> = "`cosmic fix` formats files, and `cosmic check` lists unformatted ones"
local CHECK <const> = "`cosmic check` checks format, links and types"
local CODEC <const> = "`cosmic codec` encodes and decodes hex and base64"
local ARCHIVE <const> = "`cosmic archive` creates, extracts and lists tar and zip files"
local FETCH <const> = "`cosmic fetch <url>` prints what a URL holds"
local PROJECT <const> = "`cosmic docs project` builds a project, step by step"
local RELEASE <const> = "`cosmic release get -o <file>` downloads the latest release"
local VERSION <const> = "`cosmic --version` names this build"
--- Returns the hint for a desktop command.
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
  key = "`cosmic agent key` keeps a model provider's key, or signs in to GitHub",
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

--- Returns every verb's spec, in help order ([`cmd.cosmic.verb_help.order`]).
function verb_list.specs(): mut {verb_spec.Spec}
  local specs: mut {verb_spec.Spec} = {}
  for _, name in ipairs(verb_help.order) do
    local load_spec = verb_list.loads[name]
    if load_spec ~= nil then specs[#specs + 1] = load_spec() end
  end
  return specs
end

--- Returns the spec of the verb `name`, loading only that verb's module, or nil when no listed verb with a spec has
--- that name.
function verb_list.find(name: string): verb_spec.Spec?
  local load_spec = verb_list.loads[name]
  return if load_spec ~= nil then load_spec() else nil end
end

return verb_list
