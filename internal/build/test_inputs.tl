--- What a test may read: its effective inputs, the default ones its
--- module's place in the tree gives it and the ones its module declares
--- ([`internal.build.inputs`]).
---
--- A test's default inputs are
---
--- - its module's import closure, as source files: its own file and
---   the file of every module it requires, directly or not, by value
---   (a `local type` require of a module is no edge: see `closure`), as
---   the build's module graph has them, or the declaration file of one
---   only a declaration covers;
--- - every fuzz corpus (`testdata/fuzz/`, where [`cosmic.fuzz`] looks),
---   when the closure holds [`cosmic.fuzz`];
--- - the tree's public guides (`doc/guides/*.md`), for a module that
---   declares `store_text`, as modules of its closure; and
--- - a pinned environment, `pinned_env`: what the fuzzer reads of it, and what a process of this program needs.
---
--- Its module declares the rest in a [`cosmic.test`] `policy`, which the
--- harness reads as paths of the tree (`reads`), of the host (`host`),
--- environment variables (`env`), the network (`network`), the tool itself
--- (`tool`), a root of its own for what it starts (`nests`), the tree's
--- projection opened directly (`store`), and the system's own programs
--- and files (`system`).
---
--- Whatever it declares, a worker lets a test `require` no module of the
--- tree outside the closure ([`internal.build.test_worker`]'s `refusal`). A
--- sandboxed worker is held to all the declared inputs
--- ([`internal.build.test_sandbox`]), and its verdict keyed by them
--- ([`internal.build.declared_key`]). An unsandboxed one is held to nothing more,
--- and keyed by them all the same. A sandboxed test that reads what it
--- does not declare finds nothing there, and fails with its own error.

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
  --- Which store of its closure a worker is given ([`internal.build.closure_store`]): its module's own, without the
  --- source of what it does not read (`pure`), the closure's without the rows of its text (`bare`), or with them.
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
    --- Whether it starts this program only to run Lua in it
    --- ([`cosmic.test`]'s `lua`): its closure holds `lua_loads` too.
    mut lua?: boolean
    --- Whether its worker is left unheld by Landlock, so a process it
    --- starts may have a root of its own ([`cosmic.test`]'s `nests`).
    mut nests?: boolean
    --- Whether its worker's filter lets a mode carry the setuid or setgid
    --- bit ([`cosmic.test`]'s `setid`).
    mut setid?: boolean
    mut noexec?: boolean
    --- Whether this run proved private noexec scratch usable by this
    --- worker's identity, and why not when requested but unavailable.
    mut noexec_ready?: boolean
    mut noexec_trouble?: string
    mut store: boolean
    --- Whether its worker is given the system's own paths
    --- ([`confine.worker_unveil`]), and its key the host's packages
    --- and system ([`declared_key.system_identity`]).
    mut system?: boolean
    --- Whether its key holds the processor's features
    --- ([`declared_key.host_cpu`]): the outcome of its tests may turn on them
    --- ([`cosmic.test`]'s `cpu_features`).
    mut cpu_features?: boolean
    --- Whether its worker is given the text-derived rows of its closure's store
    --- ([`cosmic.test`]'s `store_text`).
    mut store_text?: boolean
    --- Whether its worker is given the pure store ([`internal.build.closure_store`]'s `write`)
    --- and the source file of its own module alone: the run is sandboxed
    --- ([`test_inputs.effective`]'s `sandboxed`), it declares none of `store`,
    --- `store_text`, `lua` and `tool` ([`is_pure`]), and no module of its closure
    --- declares it reads any text (requires [`internal.build.reads.all`]), which gives it the
    --- store of its closure with its text.
    mut pure?: boolean
    --- Whether its worker is given the store of its closure without the text-derived rows
    --- ([`internal.build.closure_store`]'s `write`): the run is sandboxed, the test is not `pure`, it
    --- declares neither `store` nor `store_text`, and no module of its closure requires
    --- [`internal.build.reads.all`].
    mut bare?: boolean
    --- The host caches declared, by name ([`internal.build.caches`]), and where
    --- they are on this host, once the runner resolves them: empty until
    --- then.
    caches?: {string}
    mut cache_paths?: {string}
    --- The files of the project root's parent directory declared
    --- ([`cosmic.test`]'s `parent`), by their relative paths.
    parent?: {string}
    --- Once `resolve` has run: why a `host` path cannot be given, ""
    --- when every one can.
    mut unresolved?: string
  end

  mut lua_loads: {string}
  mut standalone_loads: {string}
end

--- The variables every test may read undeclared, which a sandboxed
--- worker is given pinned: what the fuzzer reads, and what a process of the program
--- running the tests reads to run at all
--- ([`Test.runtime_environment`]).
local pinned_env: mut {string} = { "FUZZ_SEED", "FUZZ_ITERS", "FUZZ_SECONDS", "FUZZ_CASE" }
for _, name in ipairs(Test.runtime_environment) do
  pinned_env[#pinned_env + 1] = name
end

--- The modules of the tree a process of this program runs before the
--- chunk `cosmic -e` hands it runs ([`cmd/cosmic/dispatch.tl`], then [`cmd/cosmic/eval.tl`]), and
--- nothing else of the tree: cosmic's main and the lean way dispatch
--- takes to `-e` and `--version` ([`cmd/cosmic/version.tl`]), with what each requires at its top level. `-e` checks and
--- compiles its chunk with the checker ([`internal.build.standalone`] and what it
--- requires), so a module that declares `lua` ([`cosmic.test`]) holds that
--- closure beside these, as if it required [`internal.build.standalone`] at its top
--- level; its key holds each by what it is, and every process its tests
--- start runs a sealed database of that closure ([`internal.build.test_key`]'s
--- `sealed_for`), which carries no other module of the program. A module
--- added to that way is not found by such a process until it is added
--- here; internal/build/lua_children_test.tl holds a `-e` child to loading no more.
--- cosmic.errors and what it requires beyond these and `standalone_loads` are
--- held too: the core requires it for an uncaught error's place and guidance (core/main.c's
--- `ask_errors`), which a child that could not load it would leave out, silently.
test_inputs.lua_loads = {
  "cmd.cosmic.dispatch", "cmd.cosmic.eval", "cmd.cosmic.stale", "cmd.cosmic.version", "internal.build.exit_status", "internal.build.help_source", "internal.build.paths",
  "internal.build.logger", "cosmic.terminal_text", "lang.chunk_requires", "cmd.cosmic.main", "cosmic.codec", "cosmic.env", "cosmic.failure", "cosmic.fs", "cosmic.hash", "cosmic.log",
  "cosmic.errors", "cosmic.errno", "internal.cosmic.source_run", "cosmic.removed",
}

--- What `cosmic -e` and `cosmic --standalone` load beyond `lua_loads` before the chunk or file they check and
--- run does ([`internal.build.standalone`]): the checker that types the text ([`internal.build.pipeline`]), with what each
--- requires at its top level. A module that declares `lua` ([`cosmic.test`]) holds them in its closure, as one that
--- requires [`internal.build.standalone`] does, so an edit to the checker runs its tests.
--- internal/build/lua_standalone_test.tl holds a standalone child to loading no
--- more, and [`internal.build.standalone`]'s closure to holding every one. A
--- chunk or file that requires a module of the
--- standard library is typed from its declaration too, which the test
--- module holds by requiring that module at its top level.
test_inputs.standalone_loads = {
  "internal.build.standalone", "cosmic.sqlite", "cosmic.store",
}

--- Where [`cosmic.fuzz`] keeps the corpus of every property.
local corpora <const> = "testdata/fuzz/"

--- Whether `m`, or a module it loads, requires one of the library's modules that check Teal ([`CodeWalk.markers`]).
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

--- Every module `m` requires, directly or not, and itself, that `by_path`
--- holds -- a module the binary carries rather than the tree is no file
--- of it -- as the files they are read from, sorted; and the declaration
--- file of each it requires that only `declarations`, the tree's
--- declaration files by import path, covers. Whether [`cosmic.fuzz`]
--- is among them rides along, and so do the modules' names, sorted.
---
--- `loads_none` names the edges not followed (importer path, then required
--- name): the `local type` requires of a module, which Teal erases, so
--- that nothing of what the required module is loads when the importer
--- runs ([`internal.build.test_key`]'s `type_only_imports`). What the imported type
--- does at run time (an `is` against a record's `where`, an enum's
--- test) is compiled into the importer's bytecode, which the closure
--- holds. A test module's own requires are all followed, so
--- `local type _ = require("x")` in a test still brings `x` -- its
--- source and declarations, for a snippet the test type-checks -- into
--- its closure.
---
--- `requires` holds the literal names handed to `require` and to
--- `pcall(require, ...)`. A computed name is refused when the module is
--- compiled; one that gets past that (a `require` held in a variable) is
--- not followed, and the worker refuses one that names a module of the
--- tree outside this closure ([`internal.build.test_worker`]), so the miss fails
--- the test rather than leaving its key short.
---
--- `declared_modules` names, for a declaration, the modules of the tree it requires, directly or through the
--- declarations it requires ([`internal.build.test_key`]'s `declaration_modules`): internal/cosmic/hash.d.tl's
--- `local type Failure = require("cosmic.failure")`. A closure that holds the declaration holds each, and what each
--- requires, so the store carries what the checker types the declaration by: more than the checker reads, as a
--- module's whole closure comes with it, which the key over-approximates.
---
--- The declarations of the globals and of the standard library -- `lang.prelude` and `lang.stdlib` -- are no module
--- of it, though [`lang.checker_declarations`] reads them by name rather than by `require`: a key over the closure holds
--- them in the address of the closure store that carries them beside it ([`internal.build.closure_store`]'s `declared_beside`).
---
--- Where a module of it checks Teal ([`checks_teal`]), it holds what each module requires for its types alone too, since
--- the checker reads the types that a type is made of.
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
  -- `cosmic -e` checks and compiles its chunk, so a module that declares `lua` holds the checker as one that requires
  -- internal.build.standalone does.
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
  -- Each of `lua_loads`, for a module that declares `lua`, as a module it
  -- requires whose own requires it does not follow: each one's top-level
  -- requires are among them.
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
  -- A test that reads its store's text may read its tree's documentation, whose public guides are modules no
  -- module requires: it holds them, so its store covers them as the built program does, and its key moves
  -- with an edit to one.
  if declared ~= nil and declared.store_text == true then
    local guides: mut {string} = {}
    for name in pairs(by_path) do
      -- A guide directly under `doc/guides/`, as [`internal.cosmic.symbols`]'s `is_public_guide` has it, which
      -- this module, loaded by every worker, does not require; or a program's own, which its built program carries in
      -- that one's place ([`internal.build.embed`]).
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

--- The names of the modules `m`'s import closure holds, sorted: itself,
--- every module of `by_path` it requires, directly or not, and each it
--- requires that only a declaration of `declarations` covers --
--- what a worker lets its tests `require` of the tree.
function test_inputs.modules(m: Module, by_path: {string:Module},
                             declarations: {string:string},
                             type_only?: {string:{string:boolean}},
                             declared_modules?: {string:{string}}): {string}
  local _, _, names = closure(m, by_path, declarations, type_only, false, declared_modules)
  return names
end

--- Whether a test that declares `declared` is given the pure store
--- ([`internal.build.closure_store`]'s `write`), where the run is sandboxed (`held`): one
--- that declares none of `store`, which reads the whole projection, `store_text`,
--- which reads the text of its closure's store, and `lua` and `tool`, which start
--- the program, whose checker types a chunk against the sources and stubs of the
--- store it is given.
local function is_pure(declared: PolicyRules.Declared?, held?: boolean): boolean
  if held ~= true then return false end
  if declared == nil then return true end
  return not (declared.store or declared.store_text == true or declared.lua or declared.tool)
end

--- Which store of its closure a worker of `m` is given, of the arguments of [`test_inputs.effective`].
function test_inputs.store_kind(m: Module, by_path: {string:Module},
                                declarations: {string:string},
                                type_only?: {string:{string:boolean}},
                                sandboxed?: boolean,
                                declared_modules?: {string:{string}}): test_inputs.StoreKind
  if sandboxed ~= true then return "text" end
  local declares = m.inputs
  if declares ~= nil and (declares.store or declares.store_text == true) then return "text" end
  -- A module that declares it reads any text ([`internal.build.code_walk`]'s `markers`) in the closure gives the test the full
  -- store with its text.
  for _, name in ipairs(test_inputs.modules(m, by_path, declarations, type_only, declared_modules)) do
    if CodeWalk.markers[name] == "all" then return "text" end
    -- The closure of a project's test holds no module of the library, but names those that its own require.
    local module = by_path[name]
    if module == nil then continue end
    for _, required in ipairs(module.requires) do
      if CodeWalk.markers[required] == "all" then return "text" end
    end
  end
  -- A test that starts the program is given the store of its closure, but not its text unless it declares it.
  return if is_pure(declares, sandboxed) then "pure" else "bare" end
end

--- `m`'s default inputs and its declared ones together: `by_path` is
--- every module the build compiled, by path, and `declarations` every
--- declaration file of the tree (`<path>.d.tl`), by import path.
---
--- `sandboxed` says the run is sandboxed, which gives a test that declares none of `store`,
--- `store_text`, `lua` and `tool` (the last two start the program, whose checker
--- types against the closure's text) the pure store ([`internal.build.closure_store`]), which holds the
--- source only of what its closure declares it reads (the walks of [`internal.build.reads.pipeline`] and its siblings) and the stubs
--- a test names, and leaves out the tables of text-derived rows: such a test is given, and its key holds, the
--- source file of its own module and the declarations it requires, and not the source files of the modules it imports.
--- A test whose closure holds a module that requires [`internal.build.reads.all`] is given the store of its closure with its
--- text, as one that declares `store_text` is, and `pure` says it is not.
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
  -- PATH is pinned only where the run is not sandboxed: a sandboxed worker
  -- has one only where its module declares it, and almost none starts a
  -- program of the host.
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

--- `path` with its "." names, empty names and trailing "/" dropped and
--- each ".." taking the name before it, as a declaration spells it:
--- lexically, since a read that climbs is placed by what it resolved
--- to already. "." for a relative path that names nothing else, and
--- "/" for an absolute one.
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

--- Whether `path` is `prefix`, or beneath it, a trailing "/" on either
--- aside.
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

--- The path a `host` path `declared` by a module resolves to, or nil and
--- why it cannot be given. `roots` are where the tree is (its path and
--- where that resolves). A path cannot be given when it is the tree,
--- beneath it or above it.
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

--- The directory above the project whose root is `root`, where the files a
--- `/parent/` grant names are: the root's real path less its last name.
function test_inputs.parent_directory(root: string): string
  local real = confine.resolution(root)
  if real == "" then real = root end
  local above = real:match("^(.*)/[^/]+/*$")
  if above == nil or above == "" then return "/" end
  return above
end

--- Resolves each `host` path of `effective` (`resolved`), and leaves in
--- `unresolved` why one cannot be given: see `resolved`, whose `roots`
--- this takes, or it is a directory, but for /proc, which
--- [`cosmic.test`]'s host grants never name.
function test_inputs.resolve(effective: test_inputs.Effective, roots: {string})
  local host: mut {string} = {}
  effective.unresolved = ""
  for _, declared in ipairs(effective.host) do
    local path, trouble = test_inputs.resolved(declared, roots)
    -- A file, or /proc: a directory no key holds by what it holds (R3).
    -- One not there is none, as a file of another platform's is not.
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
  -- Each file above the project must be there, and a file: a test that
  -- reads one the host lacks fails with this, not with its own error.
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

--- One declaration as text two can be compared by, and one text for
--- each declaration: one line for each value of a field, in the
--- literal's order, duplicates kept, quoted (`%q`, which marks where it
--- ends), and for each flag set, as `true`; "" for none. `place` plays no
--- part.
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

--- What a module's `policy` call handed its runner, as the build reads a declaration
--- ([`internal.build.policy_rules`]), for `canonical`.
function test_inputs.as_read(policy: TestPolicy.Declared): PolicyRules.Declared
  return { reads = policy.reads, runs = policy.runs, host = policy.host, env = policy.env, network = policy.network,
    tool = policy.tool, lua = policy.lua, nests = policy.nests, setid = policy.setid, noexec = policy.noexec,
    store = policy.store, system = policy.system, cpu_features = policy.cpu_features, store_text = policy.store_text,
    caches = policy.caches, parent = policy.parent, requires = policy.requires, timeout = policy.timeout }
end

--- What a `policy` stands for, as the build reads a declaration
--- ([`internal.build.policy_rules`]), for `canonical`: nil for none.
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
