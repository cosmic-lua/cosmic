--- A test's effective inputs are what the test may read: the default inputs given by its module's place in the tree
--- and the inputs its module declares ([`internal.build.inputs`]).
---
--- A test's default inputs are:
---
--- - its module's import closure, as source files: its own file and the file of every module it requires by value,
---   directly or indirectly (a `local type` require is not an edge; see `closure`), as the build's module graph has
---   them, or the declaration file for a module covered only by a declaration;
--- - every fuzz corpus (`testdata/fuzz/`, where [`cosmic.fuzz`] looks), when the closure includes [`cosmic.fuzz`];
--- - the tree's public guides (`doc/guides/*.md`), for a module that declares `store_text`, as modules of its
---   closure; and
--- - a pinned environment (`pinned_env`): what the fuzzer reads from it, and what a process of this program needs.
---
--- The module declares the rest in a [`cosmic.test`] `policy`. The harness reads these as paths in the tree
--- (`reads`), host paths (`host`), environment variables (`env`), the network (`network`), the tool itself (`tool`),
--- a root of its own for what it starts (`nests`), the tree's projection opened directly (`store`), and the system's
--- own programs and files (`system`).
---
--- Regardless of what a test declares, a worker refuses to let it `require` any module of the tree outside the
--- closure ([`internal.build.test_worker`]'s `refusal`). A sandboxed worker is held to all declared inputs
--- ([`internal.build.test_sandbox`]), and its verdict is keyed by them ([`internal.build.declared_key`]). An
--- unsandboxed worker is held to nothing more, and its verdict is keyed by them all the same. A sandboxed test that
--- reads what it does not declare finds nothing there and fails with its own error.

local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local Test = require("cosmic.test")
local cache_names = require("internal.build.cache_names")
local CodeWalk = require("internal.build.code_walk")
local type PolicyRules = require("internal.build.policy_rules")
local type TestPolicy = require("internal.cosmic.test_policy")
local type inputs = require("internal.build.inputs")
local type staged = require("internal.build.module")

local type Module = staged.Plan

local record test_inputs
  --- The closure store a worker receives ([`internal.build.closure_store`]). `pure` is its module's own, without the
  --- source of what it does not read. `bare` is the closure's store without its text rows. `text` is the closure's
  --- store with its text rows.
  enum StoreKind
    "pure"
    "bare"
    "text"
  end

  --- What one test module's tests may read.
  record Effective
    --- The import closure's source files, by path of the tree.
    files: mut {string:boolean}
    --- Paths of the tree, each a file or a directory and all beneath
    --- it: the fuzz corpora, and what the module declares.
    reads: mut {string}
    --- The paths of `reads` the module declares its tests run: a sandboxed
    --- worker may run these, and no other path of the tree.
    mut runs?: mut {string}
    --- Absolute paths outside the tree, each a file or /proc.
    mut host: mut {string}
    --- Environment variables, pinned or declared, by name.
    env: mut {string:boolean}
    --- The loopback addresses the tests may reach, by address.
    network: mut {string:boolean}
    mut tool: boolean
    --- Whether the module starts this program only to run Lua ([`cosmic.test`]'s `lua`). When true, the closure holds
    --- `lua_loads` too.
    mut lua?: boolean
    --- Whether the worker is left unheld by Landlock, so a process the worker starts may have its own root
    --- ([`cosmic.test`]'s `nests`).
    mut nests?: boolean
    --- Whether its worker's filter lets a mode carry the setuid or setgid
    --- bit ([`cosmic.test`]'s `setid`).
    mut setid?: boolean
    mut noexec?: boolean
    --- Whether this run proved private noexec scratch usable by this worker's identity, and the reason if it was
    --- requested but unavailable.
    mut noexec_ready?: boolean
    mut noexec_trouble?: string
    mut store: boolean
    --- Whether the worker is given the system's own paths ([`confine.worker_unveil`]), and its key holds the host's
    --- packages and system ([`declared_key.system_identity`]).
    mut system?: boolean
    --- Whether its key holds the processor's features
    --- ([`declared_key.host_cpu`]): the outcome of its tests may turn on them
    --- ([`cosmic.test`]'s `cpu_features`).
    mut cpu_features?: boolean
    --- Whether its worker is given the text-derived rows of its closure's store
    --- ([`cosmic.test`]'s `store_text`).
    mut store_text?: boolean
    --- Whether the worker is given the pure store ([`internal.build.closure_store`]'s `write`) and only its own
    --- module's source file. True when the run is sandboxed ([`test_inputs.effective`]'s `sandboxed`), the module
    --- declares none of `store`, `store_text`, `lua` and `tool` ([`is_pure`]), and no module in its closure declares
    --- that it reads text by requiring [`internal.build.reads.all`]. A closure with such a module gets the closure's
    --- store with its text.
    mut pure?: boolean
    --- Whether the worker is given the closure's store without the text-derived rows
    --- ([`internal.build.closure_store`]'s `write`). True when the run is sandboxed, the test is not `pure`, it
    --- declares neither `store` nor `store_text`, and no module in its closure requires [`internal.build.reads.all`].
    mut bare?: boolean
    --- The declared host caches, by name ([`internal.build.caches`]), and their paths on this host once the runner
    --- resolves them (empty until then).
    caches?: {string}
    mut cache_paths?: {string}
    --- The declared files in the project root's parent directory ([`cosmic.test`]'s `parent`), by relative path.
    parent?: {string}
    --- After `resolve` runs, the reason a `host` path cannot be given, or "" when all `host` paths can be given.
    mut unresolved?: string
  end

  mut lua_loads: {string}
  mut standalone_loads: {string}
end

--- Environment variables every test may read without declaring them, pinned for a sandboxed worker: what the fuzzer
--- reads, and what the program running the tests reads to run at all ([`Test.runtime_environment`]).
local pinned_env: mut {string} = { "FUZZ_SEED", "FUZZ_ITERS", "FUZZ_SECONDS", "FUZZ_CASE" }
for _, name in ipairs(Test.runtime_environment) do
  pinned_env[#pinned_env + 1] = name
end

--- The tree modules a process of this program runs before a `cosmic -e` chunk runs ([`cmd/cosmic/dispatch.tl`], then
--- [`cmd/cosmic/eval.tl`]), and nothing else from the tree. This is cosmic's main and the lean path dispatch takes to
--- `-e` and `--version` ([`cmd/cosmic/version.tl`]), with what each requires at its top level.
---
--- `-e` checks and compiles its chunk with the checker ([`internal.build.standalone`] and what it requires). A module
--- that declares `lua` ([`cosmic.test`]) holds that closure alongside these modules, as if it required
--- [`internal.build.standalone`] at its top level. Its key holds each module, and every process its tests start runs
--- a sealed database of that closure ([`internal.build.test_key`]'s `sealed_for`), which carries no other module of
--- the program.
---
--- A module added to that path is not found by such a process until it is added here.
--- internal/build/lua_children_test.tl enforces that a `-e` child loads no more. cosmic.errors and what it requires
--- beyond these and `standalone_loads` are included too. The core requires it for an uncaught error's location and
--- guidance (core/main.c's `ask_errors`), which a child that could not load it would silently omit.
test_inputs.lua_loads = {
  "cmd.cosmic.dispatch", "cmd.cosmic.eval", "cmd.cosmic.stale", "cmd.cosmic.version", "internal.build.exit_status", "internal.build.help_source", "internal.build.paths",
  "internal.build.logger", "cosmic.terminal_text", "lang.chunk_requires", "cmd.cosmic.main", "cosmic.codec", "cosmic.env", "cosmic.failure", "cosmic.fs", "cosmic.hash", "cosmic.log",
  "cosmic.errors", "cosmic.errno", "internal.cosmic.source_run", "cosmic.removed",
}

--- The modules `cosmic -e` and `cosmic --standalone` load beyond `lua_loads` before running the chunk or file they
--- check ([`internal.build.standalone`]): the checker that types the text ([`internal.build.pipeline`]), with what
--- each requires at its top level.
---
--- A module that declares `lua` ([`cosmic.test`]) holds these modules in its closure, just like a module that
--- requires [`internal.build.standalone`], so an edit to the checker runs its tests.
--- internal/build/lua_standalone_test.tl enforces that a standalone child loads no more, and that
--- [`internal.build.standalone`]'s closure holds all of them. A chunk or file that requires a standard library module
--- is typed from its declaration too, which the test module holds by requiring that module at its top level.
test_inputs.standalone_loads = {
  "internal.build.standalone", "cosmic.sqlite", "cosmic.store",
}

--- Where [`cosmic.fuzz`] keeps the corpus of every property.
local corpora <const> = "testdata/fuzz/"

--- Returns true if `m`, or a module it loads, requires one of the library's modules that check Teal
--- ([`CodeWalk.markers`]).
local function checks_teal(m: Module, by_path: {string:Module}, loads_none?: {string:{string:boolean}}): boolean
  local seen: mut {string:boolean} = { [m.path] = true }
  local stack: mut {Module} = { m }
  while #stack > 0 do
    local here = assert(table.remove(stack))
    local erased = (if loads_none ~= nil then loads_none[here.path] else nil end) or {}
    for _, name in ipairs(here.requires) do
      if erased[name] == true or seen[name] == true then continue end
      if CodeWalk.markers[name] == "all" and name:sub(1, 7) == "cosmic." then return true end
      seen[name] = true
      local other = by_path[name]
      if other ~= nil then stack[#stack + 1] = other end
    end
  end
  return false
end

--- Returns the sorted source files of `m`'s import closure, whether [`cosmic.fuzz`] is in it, and the sorted module
--- names. The closure includes `m` itself and every module in `by_path` that `m` requires, directly or indirectly.
--- Modules carried by the binary rather than the tree are not in `by_path`. For a required module covered only by
--- `declarations` (the tree's declaration files by import path), its declaration file is included.
---
--- `loads_none` lists edges not followed (importer path, then required name): the `local type` requires that Teal
--- erases, so nothing from the required module loads when the importer runs ([`internal.build.test_key`]'s
--- `type_only_imports`). Any run-time check for an imported type (an `is` against a record's `where` or an enum's
--- test) is compiled into the importer's bytecode, which the closure holds. All of a test module's own requires are
--- followed, so `local type _ = require("x")` in a test still brings `x` (its source and declarations, for a snippet
--- the test type-checks) into its closure.
---
--- `requires` holds the literal names passed to `require` and `pcall(require, ...)`. A computed name is refused at
--- compile time. A computed name that gets past that check (such as `require` held in a variable) is not followed.
--- The worker refuses any such `require` that names a tree module outside this closure
--- ([`internal.build.test_worker`]), so the miss fails the test rather than leaving its key short.
---
--- `declared_modules` lists, for each declaration, the tree modules it requires directly or through other
--- declarations ([`internal.build.test_key`]'s `declaration_modules`), such as internal/cosmic/hash.d.tl's
--- `local type Failure = require("cosmic.failure")`. A closure that holds the declaration also holds each of those
--- modules and what they require, so the store carries what the checker uses to type the declaration. This is more
--- than the checker reads, because a module's whole closure comes with it, so the key over-approximates.
---
--- The global and standard library declarations (`lang.prelude` and `lang.stdlib`) are not part of the closure, even
--- though [`lang.checker_declarations`] reads them by name rather than by `require`. A key over the closure includes
--- them through the address of the closure store that carries them alongside it ([`internal.build.closure_store`]'s
--- `declared_beside`).
---
--- If a module in the closure checks Teal ([`checks_teal`]), the closure also holds what each module requires for its
--- types alone, because the checker reads the types that a type is made of.
local function closure(m: Module, by_path: {string:Module},
                       declarations: {string:string},
                       loads_none?: {string:{string:boolean}},
                       own_file_only?: boolean,
                       declared_modules?: {string:{string}}): {string}, boolean, {string}
  local seen: mut {string:boolean} = {}
  local files: mut {string} = {}
  local names: mut {string} = {}
  local fuzzes = false
  local type_only = if checks_teal(m, by_path, loads_none) then nil else loads_none end
  local stack: mut {Module} = { m }
  -- `cosmic -e` checks and compiles its chunk, so a module that declares `lua` holds the checker just like a module
  -- that requires internal.build.standalone.
  local standalone = by_path["internal.build.standalone"]
  if m.inputs ~= nil and m.inputs.lua and standalone ~= nil then stack[#stack + 1] = standalone end
  while #stack > 0 do
    local here = assert(table.remove(stack))
    if seen[here.path] ~= true then
      seen[here.path] = true
      if own_file_only ~= true or here == m then files[#files + 1] = here.file end
      names[#names + 1] = here.path
      local erased = (if type_only ~= nil then type_only[here.path] else nil end) or {}
      for _, name in ipairs(here.requires) do
        local other = by_path[name]
        local declared = declarations[name]
        if name == "cosmic.fuzz" then fuzzes = true end
        if erased[name] == true then
          -- Loads nothing, so no part of the closure.
        elseif other ~= nil and seen[name] ~= true then
          stack[#stack + 1] = other
        elseif other == nil and declared ~= nil and seen[name] ~= true then
          seen[name] = true
          files[#files + 1] = declared
          names[#names + 1] = name
          local typed_by: {string} = if declared_modules ~= nil then declared_modules[name] or {} else {} end
          for _, required in ipairs(typed_by) do
            local module = by_path[required]
            if module ~= nil and seen[required] ~= true then stack[#stack + 1] = module end
          end
        end
      end
    end
  end
  -- For a module that declares `lua`, includes each module in `lua_loads` without following its requires. Each
  -- module's top-level requires are already in `lua_loads`.
  local declared: PolicyRules.Declared? = m.inputs
  local function hold(loads: {string})
    for _, name in ipairs(loads) do
      local other = by_path[name]
      if other ~= nil and seen[name] ~= true then
        seen[name] = true
        files[#files + 1] = other.file
        names[#names + 1] = name
      end
    end
  end
  if declared ~= nil and declared.lua then
    hold(test_inputs.lua_loads)
  end
  -- A test that reads its store's text may read the tree's documentation, whose public guides are modules that no
  -- module requires. Including them ensures the store covers them as the built program does, and the test key changes
  -- when a guide is edited.
  if declared ~= nil and declared.store_text == true then
    local guides: mut {string} = {}
    for name in pairs(by_path) do
      -- Matches a guide directly under `doc/guides/`, as [`internal.cosmic.symbols`]'s `is_public_guide` defines it
      -- (this module, loaded by every worker, does not require it). Also matches a program's own guide, which its
      -- built program carries in place of a `doc/guides/` guide ([`internal.build.embed`]).
      if name:match("^doc%.guides%.[^.]+$") ~= nil or name:match("^cmd%.[^.]+%.doc%.guides%.[^.]+$") ~= nil then
        guides[#guides + 1] = name
      end
    end
    table.sort(guides)
    hold(guides)
  end
  table.sort(files)
  table.sort(names)
  return files, fuzzes, names
end

--- Returns the sorted names of the modules in `m`'s import closure: `m` itself, every module in `by_path` that `m`
--- requires directly or indirectly, and each required module covered only by `declarations`. These are the tree
--- modules a worker lets its tests `require`.
function test_inputs.modules(m: Module, by_path: {string:Module},
                             declarations: {string:string},
                             type_only?: {string:{string:boolean}},
                             declared_modules?: {string:{string}}): {string}
  local _, _, names = closure(m, by_path, declarations, type_only, false, declared_modules)
  return names
end

--- Returns true if a test with `declared` receives the pure store ([`internal.build.closure_store`]'s `write`) when
--- the run is sandboxed (`held`). This holds when the test declares none of:
---
--- - `store`, which reads the whole projection
--- - `store_text`, which reads the text of the closure's store
--- - `lua` and `tool`, which start the program, whose checker types a chunk against the sources and stubs of the
---   store it receives
local function is_pure(declared: PolicyRules.Declared?, held?: boolean): boolean
  if held ~= true then return false end
  if declared == nil then return true end
  return not (declared.store or declared.store_text == true or declared.lua or declared.tool)
end

--- Returns which store of `m`'s closure a worker for `m` receives. Takes the same arguments as
--- [`test_inputs.effective`].
function test_inputs.store_kind(m: Module, by_path: {string:Module},
                                declarations: {string:string},
                                type_only?: {string:{string:boolean}},
                                sandboxed?: boolean,
                                declared_modules?: {string:{string}}): test_inputs.StoreKind
  if sandboxed ~= true then return "text" end
  local declares = m.inputs
  if declares ~= nil and (declares.store or declares.store_text == true) then return "text" end
  -- A module in the closure that declares it reads any text ([`internal.build.code_walk`]'s `markers`) gives the test
  -- the full store with its text.
  for _, name in ipairs(test_inputs.modules(m, by_path, declarations, type_only, declared_modules)) do
    if CodeWalk.markers[name] == "all" then return "text" end
    -- The closure of a project's test holds no library modules, but the project's modules list the library modules
    -- they require.
    local module = by_path[name]
    if module == nil then continue end
    for _, required in ipairs(module.requires) do
      if CodeWalk.markers[required] == "all" then return "text" end
    end
  end
  -- A test that starts the program receives the store of its closure, but not its text unless the test declares it.
  return if is_pure(declares, sandboxed) then "pure" else "bare" end
end

--- Returns `m`'s default and declared inputs together. `by_path` holds every module the build compiled, keyed by
--- path. `declarations` holds every declaration file in the tree (`<path>.d.tl`), keyed by import path.
---
--- When `sandboxed` is true, a test that declares none of `store`, `store_text`, `lua` and `tool` receives the pure
--- store ([`internal.build.closure_store`]). (`lua` and `tool` start the program, whose checker types against the
--- closure's text.) The pure store holds only the source that the closure declares it reads (the walks of
--- [`internal.build.reads.pipeline`] and its siblings) and the stubs a test names, and leaves out the tables of
--- text-derived rows. Such a test receives, and its key holds, its own module's source file and the declarations it
--- requires, not the source files of the modules it imports. A test whose closure contains a module that requires
--- [`internal.build.reads.all`] receives the store of its closure with its text, like a test that declares
--- `store_text`, and `pure` is false.
function test_inputs.effective(m: Module, by_path: {string:Module},
                               declarations: {string:string},
                               type_only?: {string:{string:boolean}},
                               sandboxed?: boolean,
                               declared_modules?: {string:{string}}): test_inputs.Effective
  local parent: mut {string} = {}
  local caches: mut {string} = {}
  local out: test_inputs.Effective = {
    files = {}, reads = {}, host = {}, env = {}, network = {},
    tool = false, lua = false, nests = false, noexec = false, noexec_ready = false,
    noexec_trouble = "", store = false,
    system = false, cpu_features = false, caches = caches, parent = parent,
    cache_paths = {}, unresolved = "",
  }
  local kind = test_inputs.store_kind(m, by_path, declarations, type_only, sandboxed, declared_modules)
  local pure = kind == "pure"
  out.pure, out.bare = pure, kind == "bare"
  local files, fuzzes = closure(m, by_path, declarations, type_only, pure, declared_modules)
  for _, file in ipairs(files) do
    out.files[file] = true
  end
  -- Every corpus, not only the ones the module names: a property's
  -- name may be computed, and corpora are small.
  if fuzzes then out.reads[1] = corpora end
  -- PATH is pinned only when the run is not sandboxed: a sandboxed worker has PATH only when its module declares it,
  -- and almost no sandboxed worker starts a host program.
  for _, name in ipairs(pinned_env) do
    if not (sandboxed == true and name == "PATH") then out.env[name] = true end
  end
  local declared: PolicyRules.Declared? = m.inputs
  if declared ~= nil then
    for _, path in ipairs(declared.reads) do
      out.reads[#out.reads + 1] = path
    end
    local runs: mut {string} = {}
    for _, path in ipairs(declared.runs or {}) do
      runs[#runs + 1] = path
    end
    out.runs = runs
    for _, path in ipairs(declared.host) do
      out.host[#out.host + 1] = path
    end
    for _, name in ipairs(declared.env) do
      out.env[name] = true
    end
    for _, name in ipairs(declared.network) do
      out.network[name] = true
    end
    out.tool, out.store = declared.tool, declared.store
    out.lua = declared.lua == true
    out.nests = declared.nests == true
    out.setid = declared.setid == true
    out.noexec = declared.noexec == true
    out.system = declared.system == true
    out.cpu_features = declared.cpu_features == true
    out.store_text = declared.store_text == true
    for _, relative in ipairs(declared.parent or {}) do
      parent[#parent + 1] = relative
    end
    -- A cache is declared with the variables that locate it.
    for _, name in ipairs(declared.caches) do
      caches[#caches + 1] = name
      for _, variable in ipairs(cache_names.variables(name)) do
        out.env[variable] = true
      end
    end
  end
  return out
end

--- Returns `path` normalized lexically, as a declaration spells it: drops "." names, empty names and trailing "/",
--- and collapses each ".." with the name before it. This is lexical because a read that climbs is already placed by
--- what it resolved to. Returns "." for a relative path that names nothing else, and "/" for an absolute path that
--- names nothing else.
function test_inputs.plain(path: string): string
  local absolute = path:sub(1, 1) == "/"
  local names: mut {string} = {}
  for name in path:gmatch("[^/]+") do
    if name == ".." and #names > 0 and names[#names] ~= ".." then
      names[#names] = nil
    elseif name ~= "." and not (name == ".." and absolute) then
      names[#names + 1] = name
    end
  end
  local joined = table.concat(names, "/")
  if absolute then return "/" .. joined end
  return if joined == "" then "." else joined end
end

--- Returns true if `path` equals `prefix` or is beneath it, ignoring any trailing "/" on either.
local function beneath(path: string, prefix: string): boolean
  prefix = prefix:gsub("/+$", "")
  path = path:gsub("/+$", "")
  if prefix == "" then return path:sub(1, 1) == "/" end
  -- Not String.starts_with: every worker loads this module, and
  -- [`worker.judge`] fails a test whose worker ran a module in neither its
  -- closure nor [`worker.loads`]. Naming cosmic.string there would move what
  -- every worker loads, and so every key.
  return path == prefix or path:sub(1, #prefix + 1) == prefix .. "/"
end

--- Returns the resolved path for a `host` path `declared` by a module, or nil and an error message if it cannot be
--- granted. `roots` holds the tree's path and its resolved path. A path cannot be granted if it is the tree, beneath
--- it or above it.
function test_inputs.resolved(declared: string, roots: {string}): string?, string
  local path = declared
  local said = string.format("Test.policy grant of the host path %q", declared)
  local real = confine.resolution(path)
  for _, root in ipairs(roots) do
    for _, where in ipairs({ path, real }) do
      if where ~= "" and root ~= "" and beneath(where, root) then
        return nil, string.format("%s: %s is in the tree; grant a tree path " ..
            "without a leading \"/\"", said, path)
      elseif where ~= "" and root ~= "" and beneath(root, where) then
        return nil, string.format("%s: %s holds the tree; grant the paths beneath it " ..
            "the tests read", said, path)
      end
    end
  end
  return path, ""
end

--- Returns the directory above the project rooted at `root` (the real path of `root` without its last segment), where
--- files named by a `/parent/` grant live.
function test_inputs.parent_directory(root: string): string
  local real = confine.resolution(root)
  if real == "" then real = root end
  local above = real:match("^(.*)/[^/]+/*$")
  if above == nil or above == "" then return "/" end
  return above
end

--- Resolves each `host` path in `effective` using `resolved` with `roots`, and records in `unresolved` why a path
--- cannot be granted. A path fails for the reasons in `resolved`, or if it is a directory (except /proc, which
--- [`cosmic.test`]'s host grants never name).
function test_inputs.resolve(effective: test_inputs.Effective, roots: {string})
  local host: mut {string} = {}
  effective.unresolved = ""
  for _, declared in ipairs(effective.host) do
    local path, trouble = test_inputs.resolved(declared, roots)
    -- Host grants must be files or /proc, because no key records a directory by its contents (R3). A missing path is
    -- not a directory, just like a file from another platform.
    local st: sys.Stat? = nil
    if path ~= nil then
      local found, _ = sys.stat(path)
      st = found
    end
    if path ~= nil and st ~= nil and st.kind == "dir" and not beneath(path, "/proc") then
      path, trouble = nil, string.format("Test.policy grant of the host path %q: %s is a " ..
          "directory; host grants must be files or /proc: grant the files the tests read",
        declared, path)
    end
    if path == nil then
      if effective.unresolved == "" then effective.unresolved = trouble end
    else
      host[#host + 1] = path
    end
  end
  effective.host = host
  -- Each path above the project must exist and be a file, so a test that reads a file the host lacks fails with this
  -- error instead of its own.
  local above = if #(effective.parent or {}) > 0 then test_inputs.parent_directory(roots[1] or "") else "" end
  for _, relative in ipairs(effective.parent or {}) do
    local st, _ = sys.stat(above .. "/" .. relative)
    if effective.unresolved == "" and (st == nil or st.kind ~= "file") then
      effective.unresolved = string.format("Test.policy grant of /parent/%s: %s/%s is %s; a " ..
          "grant of /parent/ must be a file in the directory above the project root",
        relative, above, relative, if st == nil then "not there" else "not a file" end)
    end
  end
end

--- Returns a canonical text form of `maybe` for comparing two declarations, or "" if `maybe` is nil. Writes one line
--- per field value in literal order, keeping duplicates and quoting each value with `%q` (which marks where it ends),
--- and one line with `true` for each flag that is set. Ignores `place`.
function test_inputs.canonical(maybe: PolicyRules.Declared?): string
  if maybe == nil then return "" end
  local declared: PolicyRules.Declared = maybe
  local lines: mut {string} = {}
  local function list(field: string, values: {string})
    for _, value in ipairs(values) do
      table.insert(lines, field .. " " .. string.format("%q", value))
    end
  end
  list("reads", declared.reads)
  list("runs", declared.runs or {})
  list("host", declared.host)
  list("env", declared.env)
  list("network", declared.network)
  if declared.tool then lines[#lines + 1] = "tool true" end
  if declared.lua then lines[#lines + 1] = "lua true" end
  if declared.nests then lines[#lines + 1] = "nests true" end
  if declared.setid == true then lines[#lines + 1] = "setid true" end
  if declared.noexec then lines[#lines + 1] = "noexec true" end
  if declared.store then lines[#lines + 1] = "store true" end
  if declared.system then lines[#lines + 1] = "system true" end
  if declared.cpu_features == true then lines[#lines + 1] = "cpu_features true" end
  if declared.store_text == true then lines[#lines + 1] = "store_text true" end
  list("caches", declared.caches)
  list("parent", declared.parent or {})
  list("requires", declared.requires)
  if declared.timeout ~= nil then
    local line = "timeout " .. tostring(declared.timeout)
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

--- Converts `policy` (passed to the runner by a module's `policy` call) into the declaration shape used by
--- [`internal.build.policy_rules`], for `canonical`.
function test_inputs.as_read(policy: TestPolicy.Declared): PolicyRules.Declared
  return { reads = policy.reads, runs = policy.runs, host = policy.host, env = policy.env, network = policy.network,
    tool = policy.tool, lua = policy.lua, nests = policy.nests, setid = policy.setid, noexec = policy.noexec,
    store = policy.store, system = policy.system, cpu_features = policy.cpu_features, store_text = policy.store_text,
    caches = policy.caches, parent = policy.parent, requires = policy.requires, timeout = policy.timeout }
end

--- Converts `needs` (what a `policy` stands for) into the declaration shape used by [`internal.build.policy_rules`],
--- for `canonical`. Returns nil if `needs` is nil.
function test_inputs.as_declared(needs: inputs.Needs?): PolicyRules.Declared?
  if needs == nil then return nil end
  return { reads = needs.reads or {}, runs = needs.runs or {}, host = needs.host or {},
    env = needs.env or {}, network = needs.network or {},
    tool = needs.tool == true, lua = needs.lua == true,
    nests = needs.nests == true,
    setid = needs.setid == true,
    noexec = needs.noexec == true,
    store = needs.store == true, system = needs.system == true,
    cpu_features = needs.cpu_features == true, store_text = needs.store_text == true,
    caches = needs.caches or {}, parent = needs.parent or {}, requires = needs.requires or {},
    timeout = needs.timeout }
end

return test_inputs
