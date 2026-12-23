--- A sandboxed test's key (internal/build/declared_key.tl): what moves it, what
--- does not, and how little a run reads to compute it.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Analyzer = require("internal.build.syntax_analyzer")
local type PolicyRules = require("internal.build.policy_rules")
local artifact = require("internal.build.artifact")
local core_image = require("internal.build.core_image")
local declared_key = require("internal.build.declared_key")
local key_parts = require("internal.build.key_parts")
local fixture = require("internal.build.core_image_fixture")
local test_inputs = require("internal.build.test_inputs")
local Test = require("cosmic.test")
local type positions = require("internal.build.positions")
local Clock = require("cosmic.clock")
local support = require("internal.build.test_support_fixture")

--- What the host's identity reads ([`declared_key.host_identity`]), on
--- whichever system this is, what the host says of itself, and a file a
--- link leads out of the tree to. The package databases are a copy of
--- internal/build/declared_key.tl's `package_databases`.
Test.policy{
  grants = {
    { path = "internal/build/declared_key.tl", letters = "r" },
    { path = "internal/build/test_inputs.tl", letters = "r" },
    { path = "/etc/os-release", letters = "r" },
    { path = "/etc/passwd", letters = "r" },
    { path = "/lib/apk/db/installed", letters = "r" },
    { path = "/proc", letters = "r" },
    { path = "/usr/lib/os-release", letters = "r" },
    { path = "/usr/lib/sysimage/rpm/rpmdb.sqlite", letters = "r" },
    { path = "/var/lib/dpkg/status", letters = "r" },
    { path = "/var/lib/rpm/Packages", letters = "r" },
    { path = "/var/lib/rpm/rpmdb.sqlite", letters = "r" },
  },
  env = { "COSMIC_HOST_ID", "COSMIC_SYSTEM_ID" },
}

--- A tree at `root` holding a module, the module it requires, a
--- declared data directory, and a file nothing declares.
local function tree(root: string)
  assert(Fs.mkdirs(root .. "/suite/data/deeper"))
  assert(Fs.write(root .. "/suite/t_test.tl", "local lib = require('suite.lib')\n"))
  assert(Fs.write(root .. "/suite/lib.tl", "return {}\n"))
  assert(Fs.write(root .. "/suite/data/a.txt", "a\n"))
  assert(Fs.write(root .. "/suite/data/deeper/b.txt", "b\n"))
  assert(Fs.write(root .. "/suite/unrelated.txt", "u\n"))
end

--- The spec of `suite/t_test.tl`'s `test_t` in a tree at `root`, as a
--- run would hand it: its closure, its declared data, and `env`.
local function spec(env?: {string:string}, host?: string): declared_key.Spec
  local effective: test_inputs.Effective = {
    files = { ["suite/t_test.tl"] = true, ["suite/lib.tl"] = true },
    reads = { "suite/data/" }, host = {}, env = { DECLARED = true }, network = {},
    tool = false, store = false, caches = {}, cache_paths = {},
  }
  return {
    id = "suite.t_test test_t", group = "suite.t_test", module_key = "module",
    runtime = "runtime sandboxed", library = "library", compiler = "compiler", host = host or "host",
    epoch = "1-00000000", timeout_ns = Clock.seconds(30),
    declaration = 'reads "suite/data/"\nenv "DECLARED"', effective = effective,
    environment = env or { DECLARED = "d", TMPDIR = "/tmp" },
  }
end

local function key_of(root: string, s?: declared_key.Spec): string
  local key, why = declared_key.compute(declared_key.digests(root), s or spec())
  assert(key ~= nil, why)
  return key
end

--- Nothing declared changed: the same key, in a run of its own, and in
--- another checkout of the same content at another path -- a key names
--- nothing of where the tree is, a variable's value that is a path of
--- it included.
local function test_a_key_is_the_same_while_nothing_declared_changes(tmp: string)
  tree(tmp .. "/one")
  tree(tmp .. "/two")
  local one, two = assert(Fs.absolute(tmp .. "/one")), assert(Fs.absolute(tmp .. "/two"))
  assert(key_of(one) == key_of(one))
  assert(key_of(one) == key_of(two))
  assert(key_of(one, spec({ DECLARED = one .. "/suite", TMPDIR = "/tmp" })) ==
      key_of(two, spec({ DECLARED = two .. "/suite", TMPDIR = "/tmp" })))
  -- Every part of a PATH-like value, not only its first.
  assert(key_of(one, spec({ DECLARED = "/usr/bin:" .. support.build_dir(one) .. "/bin:" .. one .. "/bin",
    TMPDIR = "/tmp" })) == key_of(two, spec({ DECLARED = "/usr/bin:" .. support.build_dir(two) .. "/bin:" ..
        two .. "/bin", TMPDIR = "/tmp" })))
end

--- Where the cores cache is (COSMIC_PORTABLE_CACHE) moves no key: what is
--- there is content-addressed, so two runs that keep their cores in two
--- places share their verdicts. Whether it is set, and a value the
--- launcher refuses, still move it.
local function test_where_the_cores_cache_is_moves_no_key(tmp: string)
  tree(tmp)
  local function with(cache?: string): string
    local env: mut {string:string} = { DECLARED = "d", TMPDIR = "/tmp" }
    if cache ~= nil then env["COSMIC_PORTABLE_CACHE"] = cache end
    return key_of(tmp, spec(env))
  end
  assert(with("/runner/_temp/cosmic-ci/platform/suite-cores") ==
      with("/runner/_temp/cosmic-ci/platform/portable-diagnostics/cache"), "the place moved the key")
  assert(with("/home/someone/.cache/cosmic/cores") ~= with(), "a cache set or not keyed alike")
  assert(with("relative/cores") ~= with("/home/someone/.cache/cosmic/cores"),
    "a relative path keyed as an absolute one")
  assert(with("relative/cores") ~= with("other/cores"), "a refused value keyed by its kind")
  assert(with("absolute cache path") ~= with("/x/cores"), "a refused value keyed as an absolute one")
end

--- A file above the project is keyed by its relative path and contents:
--- the same file in another checkout at another place keys the same, and
--- an edit to it, or a missing file, moves the key.
local function test_a_file_above_the_project_is_keyed_by_contents_not_place(tmp: string)
  for _, where in ipairs({ "one", "two" }) do
    tree(tmp .. "/" .. where .. "/root")
    assert(Fs.write(tmp .. "/" .. where .. "/up.txt", "above\n"))
  end
  local function key_in(where: string, relative: string): string
    local s = spec()
    return key_of(tmp .. "/" .. where .. "/root", { ...s, effective = { ...s.effective, parent = { relative } } })
  end
  assert(key_in("one", "up.txt") == key_in("two", "up.txt"), "the place moved the key")
  assert(key_in("one", "up.txt") ~= key_of(tmp .. "/one/root"), "the grant left the key")
  assert(Fs.write(tmp .. "/one/up.txt", "changed\n"))
  assert(key_in("one", "up.txt") ~= key_in("two", "up.txt"), "the contents left the key")
  assert(key_in("two", "up.txt") ~= key_in("two", "absent.txt"), "a missing file keyed as one there")
end

--- A file of the tree nothing declares, and the host's caches, are no
--- part of it.
local function test_an_undeclared_file_does_not_move_it(tmp: string)
  tree(tmp)
  local before = key_of(tmp)
  assert(Fs.write(tmp .. "/suite/unrelated.txt", "changed\n"))
  assert(Fs.write(tmp .. "/elsewhere.txt", "new\n"))
  local s = spec()
  s.effective.cache_paths = { tmp .. "/cache" }
  assert(Fs.mkdirs(tmp .. "/cache"))
  assert(Fs.write(tmp .. "/cache/entry", "x"))
  assert(key_of(tmp, s) == before)
end

--- A module that declares `lua` starts a sealed database of its closure in the
--- program's place (internal.build.test_key's `sealed_for`), so its key holds the program as
--- a module that declares neither `lua` nor `tool` does: by the closure's
--- store and the runtime, not by what the program carries -- an edit to a
--- module the program carries outside its closure, which moves `program`
--- and o/bin, leaves it -- while the closure's store, which holds each of
--- `lua_loads`, moves it.
local function test_a_lua_module_is_keyed_by_its_closure_not_the_program(tmp: string)
  tree(tmp)
  assert(Fs.mkdirs(support.build_dir(tmp) .. "/bin"))
  assert(Fs.write(support.build_dir(tmp) .. "/bin/cosmic", "one program"))
  local function lua_spec(program: string, store: string): declared_key.Spec
    local s = spec()
    return { ...s, effective = { ...s.effective, lua = true }, declaration = s.declaration .. "\nlua true",
      program = program, closure_store = store }
  end
  local before = key_of(tmp, lua_spec("one program", "one store"))
  assert(Fs.write(support.build_dir(tmp) .. "/bin/cosmic", "another program"))
  assert(key_of(tmp, lua_spec("another program", "one store")) == before)
  assert(key_of(tmp, lua_spec("one program", "another store")) ~= before)
  -- A module that declares `tool` is keyed by the program, as ever.
  local s = lua_spec("one program", "one store")
  s.effective.lua, s.effective.tool = false, true
  local tool_before = key_of(tmp, s)
  assert(key_of(tmp, { ...s, program = "another program" }) ~= tool_before)
end

--- A module that declares `lua` is keyed with what `cosmic -e` loads
--- (internal.build.test_inputs' `lua_loads`, and the checker the chunk runs
--- through, `standalone_loads`), as a module that requires
--- internal.build.standalone is: an edit to the standalone runner moves both keys.
local function test_a_chunk_module_is_keyed_with_what_dash_e_loads(tmp: string)
  tree(tmp)
  local by_path: mut {string:positions.Module} = {}
  for _, list in ipairs({ test_inputs.lua_loads, test_inputs.standalone_loads }) do
    for _, name in ipairs(list) do
      local file = name:gsub("%.", "/") .. ".tl"
      assert(Fs.mkdirs(tmp .. "/" .. assert(file:match("^(.*)/"), file .. " is in a directory")))
      assert(Fs.write(tmp .. "/" .. file, "return {} -- " .. name .. "\n"))
      by_path[name] = { path = name, file = file, kind = "lib", source = "", source_hash = "",
        requires = {}, tests = {}, inputs = nil }
    end
  end
  local needed: mut {string} = {}
  for _, name in ipairs(test_inputs.standalone_loads) do
    if name ~= "internal.build.standalone" then needed[#needed + 1] = name end
  end
  assert(by_path["internal.build.standalone"]).requires = needed
  local function key_declaring(standalone: boolean): string
    local declared: PolicyRules.Declared = { line = 1, reads = {}, host = {}, env = {},
      network = {}, tool = false, lua = true, nests = false, noexec = false,
      store = false, system = false, caches = {}, requires = {} }
    local m: positions.Module = { path = "suite.t_test", file = "suite/t_test.tl",
      kind = "test", source = "", source_hash = "",
      requires = if standalone then { "suite.lib", "internal.build.standalone" } else { "suite.lib" } end,
      tests = { "test_t" }, inputs = declared }
    by_path[m.path] = m
    by_path["suite.lib"] = { path = "suite.lib", file = "suite/lib.tl", kind = "lib",
      source = "", source_hash = "", requires = {}, tests = {}, inputs = nil }
    return key_of(tmp, { ...spec(), effective = test_inputs.effective(m, by_path, {}),
      declaration = test_inputs.canonical(declared) })
  end
  local chunk, both = key_declaring(false), key_declaring(true)
  assert(Fs.write(tmp .. "/internal/build/standalone.tl", "return {} -- the standalone runner, edited\n"))
  assert(key_declaring(false) ~= chunk, "a standalone runner edit left a chunk module's key")
  assert(key_declaring(true) ~= both, "a standalone runner edit left a standalone module's key")
  local chunk_after, both_after = key_declaring(false), key_declaring(true)
  assert(Fs.write(tmp .. "/cmd/cosmic/dispatch.tl", "return {} -- dispatch, edited\n"))
  assert(key_declaring(false) ~= chunk_after and key_declaring(true) ~= both_after)
end

--- A module the closure reaches only through a `local type` require
--- loads nothing when its importer runs, so an edit to it leaves the
--- key; one reached by a value require moves it, and so does one the
--- test itself requires by type, which a snippet it type-checks may need.
local function test_a_type_only_module_is_no_part_of_the_key(tmp: string)
  tree(tmp)
  for _, name in ipairs({ "typed", "valued", "named" }) do
    assert(Fs.write(tmp .. "/suite/" .. name .. ".tl", "return {} -- " .. name .. "\n"))
  end
  local function key_with(type_only: {string:{string:boolean}}): string
    local lib: positions.Module = { path = "suite.lib", file = "suite/lib.tl", kind = "module",
      source = "", source_hash = "", requires = { "suite.typed", "suite.valued" }, tests = {}, inputs = nil }
    local by_path: mut {string:positions.Module} = { ["suite.lib"] = lib }
    for _, name in ipairs({ "typed", "valued", "named" }) do
      local path = "suite." .. name
      by_path[path] = { path = path, file = "suite/" .. name .. ".tl", kind = "module",
        source = "", source_hash = "", requires = {}, tests = {}, inputs = nil }
    end
    local m: positions.Module = { path = "suite.t_test", file = "suite/t_test.tl",
      kind = "test", source = "", source_hash = "", requires = { "suite.lib", "suite.named" },
      tests = { "test_t" }, inputs = nil }
    by_path[m.path] = m
    return key_of(tmp, { ...spec(), effective = test_inputs.effective(m, by_path, {}, type_only) })
  end
  local by_type = { ["suite.lib"] = { ["suite.typed"] = true } }
  local before, whole = key_with(by_type), key_with({})
  assert(before ~= whole, "a type-only edge was followed")
  assert(Fs.write(tmp .. "/suite/typed.tl", "return {} -- typed, edited\n"))
  assert(key_with(by_type) == before, "an edit to a type-only module moved the key")
  assert(key_with({}) ~= whole, "the same edit left the key of a closure that follows it")
  assert(Fs.write(tmp .. "/suite/valued.tl", "return {} -- valued, edited\n"))
  assert(key_with(by_type) ~= before, "an edit to a value-required module left the key")
  local edited = key_with(by_type)
  assert(Fs.write(tmp .. "/suite/named.tl", "return {} -- named, edited\n"))
  assert(key_with(by_type) ~= edited, "an edit to a module the test requires itself left the key")
end

--- Each thing it is a digest of moves it: a declared file's contents,
--- one added beneath a declared directory, a file's mode, a module of
--- the closure, the declaration, a variable's value, the runtime (the
--- core), the compiler, the module's key and the test's name.
local function test_each_input_moves_it(tmp: string)
  tree(tmp)
  local seen: mut {string:string} = {}
  local function differs(what: string, s?: declared_key.Spec)
    local key = key_of(tmp, s)
    assert(seen[key] == nil, what .. " keys as " .. tostring(seen[key]) .. " did")
    seen[key] = what
  end
  differs("the start")
  assert(Fs.write(tmp .. "/suite/data/deeper/b.txt", "B\n"))
  differs("a declared file's contents")
  assert(Fs.write(tmp .. "/suite/data/c.txt", ""))
  differs("a file added beneath a declared directory")
  assert(sys.chmod(tmp .. "/suite/data/c.txt", 493)) -- 0o755
  differs("a declared file's mode")
  assert(Fs.symlink("a.txt", tmp .. "/suite/data/link"))
  differs("a link beneath a declared directory")
  assert(Fs.symlink("../../lib.tl", tmp .. "/suite/data/deeper/up"))
  differs("a link beneath a declared directory to a file of the tree")
  assert(Fs.write(tmp .. "/suite/lib.tl", "return { changed = true }\n"))
  differs("a module of the closure")
  local base = spec()
  differs("the declaration", { ...base, declaration = base.declaration .. "\ntool true" })
  differs("a variable's value", spec({ DECLARED = "e", TMPDIR = "/tmp" }))
  differs("a variable given", spec({ DECLARED = "d", TMPDIR = "/tmp", OTHER = "" }))
  differs("the runtime", { ...base, runtime = "another core sandboxed" })
  differs("the compiler", { ...base, compiler = "another compiler" })
  differs("the host", { ...base, host = "another host" })
  differs("the harness's epoch", { ...base, epoch = "2-00000000" })
  -- Two bumps from one count, as two branches make: each draws its own
  -- token, and the two keys differ (internal/build/harness_epoch.tl).
  differs("another bump's token", { ...base, epoch = "1-3f9c2a1b" })
  differs("the timeout its worker runs under", { ...base, timeout_ns = Clock.seconds(60) })
  -- A worker that may run the program undeclared keys it as declared.
  differs("the tool, run where it could not be refused", { ...base, runs_tool = true })
  differs("the program that runs, for one that runs the tool",
    { ...base, runs_tool = true, program = "another program" })
  differs("the store of the closure, given", { ...base, closure_store = "one store's digest" })
  differs("the store of the closure's bytes", { ...base, closure_store = "another store's digest" })
  differs("the module's key", { ...base, module_key = "another module" })
  differs("the test's name", { ...base, id = "suite.t_test test_u" })
  local s = spec()
  s.effective.host = { tmp .. "/host.txt" }
  differs("a host path, missing", s)
  assert(Fs.write(tmp .. "/host.txt", "h\n"))
  differs("a host file, there", s)
  assert(Fs.write(tmp .. "/host.txt", "H\n"))
  differs("a host file's contents", s)
  assert(Fs.remove(tmp .. "/suite/lib.tl"))
  differs("a module of the closure gone")
end

--- The fields of `record`, a record `module` declares (`Spec`,
--- `Effective`), as the build's catalog of its docs lists them
--- ([`internal.build.syntax_analyzer`], which fills o/cosmic.db's `docs`), in the order
--- the source declares them: read off the module's file, so a field
--- added to the record is listed here with no edit to this test. A
--- field whose type is a record (or a map of them) the walk does not
--- enter gets one coarse change, not one per field of its own: walk
--- such a record here as `Effective` is.
local function fields_of(module: string, record: string): {string}
  local source = assert(Fs.read((module:gsub("%.", "/")) .. ".tl"))
  local analysis = assert(Analyzer.analyze(source, module))
  local out: mut {string} = {}
  for _, entry in ipairs(analysis.docs) do
    local name = entry.symbol:match("^" .. record:gsub("%.", "%%.") .. "%.([%w_]+)$")
    if name ~= nil and entry.kind == "field" then out[#out + 1] = name end
  end
  assert(#out > 0, module .. " declares no fields of " .. record)
  return out
end

--- A change to one field of a populated value, which must move the key.
--- `from`, where given, first sets what the field is keyed only under
--- (`closure_store` only where the module does not declare `store`).
local record Change<T>
  from?: function(T)
  change: function(T)
end

--- Each takes a table with no entry: a text no value here is stands for none.
local EMPTY <const> = Shape.map(Shape.one_of("\0"))
local EMPTY_LIST <const> = Shape.list(Shape.one_of("\0"))

--- Whether `value` holds something: not nil, false, "" or empty.
local function populated(value: any): boolean
  if value == nil or value == false or value == "" then return false end
  return Shape.into(value, EMPTY) == nil and Shape.into(value, EMPTY_LIST) == nil
end

--- Every field `fields` lists, of the record `holder` finds in a value,
--- is either in `changes` or in `unkeyed`. Each entry of `changes` must
--- move `key` from the value `make` builds, which populates every field.
--- Each entry of `unkeyed` gives the reason no key needs that field.
--- Neither table may name a field the record does not declare. `what`
--- names the record in what fails.
local function each_field_moves<T>(what: string, fields: {string}, make: function(): T,
                                   holder: function(T): any, key: function(T): string,
                                   changes: {string:Change<T>}, unkeyed: {string:string})
  local declared: mut {string:boolean} = {}
  for _, name in ipairs(fields) do
    declared[name] = true
    local full = holder(make()) as {string:any} -- checked: cast_refused
    assert(populated(full[name]), what .. "." .. name .. " is not populated: set it in " ..
        "the populated value, to a value other than its default")
    local change = changes[name]
    if change == nil then
      assert(unkeyed[name] ~= nil, what .. "." .. name .. " is neither changed nor named " ..
          "unkeyed: add a change of it that must move the key, or, where a key need not " ..
          "hold it, say why in `unkeyed`")
    else
      assert(unkeyed[name] == nil, what .. "." .. name .. " is both changed and unkeyed")
      local value = make()
      if change.from ~= nil then change.from(value) end
      local before = key(value)
      assert(key(value) == before, what .. "'s key is not the same twice")
      change.change(value)
      assert(key(value) ~= before, "a change to " .. what .. "." .. name ..
          " left the key: a field of the record that the key leaves out")
    end
  end
  for name in pairs(changes) do
    assert(declared[name] == true, what .. " declares no field " .. name .. " that a change names")
  end
  for name in pairs(unkeyed) do
    assert(declared[name] == true, what .. " declares no field " .. name .. " that unkeyed names")
  end
end

--- A spec each field of which, and of its `effective`, holds something,
--- of a test in a tree as `tree` writes it: its module runs the tool,
--- declares `store` and the system, and names a host file in `hostdir`,
--- outside the tree.
local function full_spec(hostdir: string): declared_key.Spec
  assert(Fs.mkdirs(hostdir))
  assert(Fs.write(hostdir .. "/host.txt", "h\n"))
  local effective: test_inputs.Effective = {
    files = { ["suite/t_test.tl"] = true, ["suite/lib.tl"] = true },
    reads = { "suite/data/" }, runs = { "suite/data/" }, host = { hostdir .. "/host.txt" },
    env = { DECLARED = true }, network = { ["127.0.0.1"] = true },
    tool = true, lua = true, nests = true, setid = true, noexec = true,
    noexec_ready = true, noexec_trouble = "no reason", store = true, system = true,
    cpu_features = true, store_text = true, pure = true, bare = true,
    caches = { "zig" }, cache_paths = { hostdir .. "/cache" }, parent = { "absent.txt" },
    unresolved = "no reason",
  }
  return {
    id = "suite.t_test test_t", group = "suite.t_test", module_key = "module",
    runtime = "runtime sandboxed", library = "library", compiler = "compiler", epoch = "1-00000000", timeout_ns = Clock.seconds(30),
    program = "program", host = "host", cpu = "cpu", system = "system", launcher = "launcher",
    declaration = 'reads "suite/data/"\nenv "DECLARED"', effective = effective,
    requires = { proc = "mounted", ["program:jq"] = "sha256:jq" },
    environment = { DECLARED = "d", TMPDIR = "/tmp" },
    runs_tool = true, closure_store = "address", tree = "/checkout",
    checks = "checks format\0harness digest", projection_file = "cosmic.checked.db", program_rest = true,
  }
end

--- Every field of a spec ([`declared_key.Spec`]), and of its effective
--- inputs ([`test_inputs.Effective`]), moves the key, but those named
--- with why no key needs them: the fields are the records' own, as the
--- catalog lists them, so a field added to either and left out of the
--- key fails here.
local function test_every_field_of_a_spec_moves_it(tmp: string)
  local root, hostdir = tmp .. "/tree", tmp .. "/hostdir"
  tree(root)
  local function key(s: declared_key.Spec): string return key_of(root, s) end
  -- The projection a checked worker is given, and one a changed `projection_file` names.
  assert(support.build_dir(root))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.checked.db", "checked one"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.checked.dbx", "checked another"))
  local function append(field: string): Change<declared_key.Spec>
    return { change = function(s: declared_key.Spec)
      local t = s as {string:any} -- checked: cast_refused
      t[field] = (t[field] as string) .. "x" -- checked: cast_refused
    end }
  end
  local spec_changes: {string:Change<declared_key.Spec>} = {
    id = append("id"), module_key = append("module_key"), runtime = append("runtime"),
    compiler = append("compiler"), host = append("host"),
    epoch = { change = function(s: declared_key.Spec) s.epoch = s.epoch .. "0" end }, -- checked: field_fixed
    timeout_ns = { change = function(s: declared_key.Spec)
      s.timeout_ns = s.timeout_ns + Clock.seconds(1) -- checked: field_fixed
    end },
    launcher = append("launcher"), declaration = append("declaration"), library = append("library"),
    -- Each present result, by name and by what it holds.
    requires = { change = function(s: declared_key.Spec)
      local answers = assert(s.requires)
      answers["program:jq"] = "sha256:other"
    end },
    -- Keyed only for an unsandboxed worker, which sees the tree there.
    tree = append("tree"),
    -- Keyed only for a module given the system's paths.
    system = append("system"),
    -- Keyed only for a module that declares `cpu_features`.
    cpu = append("cpu"),
    -- Keyed only for a test that runs the tool.
    program = append("program"),
    -- Keyed only where the module does not declare `store`.
    closure_store = { from = function(s: declared_key.Spec) s.effective.store = false end,
      change = function(s: declared_key.Spec) s.closure_store = "another" end }, -- checked: field_fixed
    -- Either it or the module's `tool` keys the tool.
    runs_tool = { from = function(s: declared_key.Spec) s.effective.tool = false end,
      change = function(s: declared_key.Spec) s.runs_tool = false end }, -- checked: field_fixed
    environment = { change = function(s: declared_key.Spec) s.environment.DECLARED = "e" end }, -- checked: map_field
    -- Keyed only for a checked run, which sets it; an ordinary run's key holds no such part.
    checks = append("checks"),
    -- Keyed only where the module declares `store`, as the file under o/cosmic.db that its worker is given
    -- (held by test_a_store_modules_checked_key_holds_the_checked_projection).
    projection_file = append("projection_file"),
    -- Each of its own fields is held below.
    effective = { change = function(s: declared_key.Spec)
      s.effective.files["suite/data/a.txt"] = true
    end },
  }
  each_field_moves("Spec", fields_of("internal.build.declared_key", "Spec"),
    function(): declared_key.Spec return full_spec(hostdir) end,
    function(s: declared_key.Spec): any return s end, key, spec_changes, { -- checked: any_use
      group = "names the tests whose specs are the same but for `id`, which `compute` " ..
        "digests the rest of once for: no input",
      program_rest = "says how `program` and o/bin's programs are keyed, which a key holds by what each " ..
        "digests to (`program_parts`'s `rest`): no input of its own",
    })
  local effective_changes: {string:Change<declared_key.Spec>} = {
    noexec = { change = function(s: declared_key.Spec) s.effective.noexec = false end },
    noexec_ready = { change = function(s: declared_key.Spec) s.effective.noexec_ready = false end },
    files = { change = function(s: declared_key.Spec)
      s.effective.files["suite/data/a.txt"] = true
    end },
    reads = { change = function(s: declared_key.Spec)
      table.insert(s.effective.reads, "suite/unrelated.txt")
    end },
    host = { change = function(s: declared_key.Spec)
      table.insert(s.effective.host, hostdir .. "/elsewhere")
    end },
    tool = { from = function(s: declared_key.Spec) s.runs_tool = false end, -- checked: field_fixed
      change = function(s: declared_key.Spec) s.effective.tool = false end },
    store = { change = function(s: declared_key.Spec) s.effective.store = false end },
    system = { change = function(s: declared_key.Spec) s.effective.system = false end },
    parent = { change = function(s: declared_key.Spec)
      table.insert(assert(s.effective.parent), "up.txt") -- checked: overload_none
    end },
  }
  local declaration = "what the module declares, which `declaration` keys as " ..
    "`test_inputs.canonical` spells it"
  each_field_moves("Effective", fields_of("internal.build.test_inputs", "Effective"),
    function(): declared_key.Spec return full_spec(hostdir) end,
    function(s: declared_key.Spec): any return s.effective end, key, effective_changes, { -- checked: any_use
      noexec_trouble = "diagnostic only: the noexec grant itself is keyed, and no pass is " ..
        "kept when it is unavailable",
      store_text = declaration .. ": which store the worker is given is keyed by " ..
        "`closure_store`, and `pure` by `files` and `module_key` (internal.build.test_key's `declared_of`)",
      pure = "which files and store the worker is given, each keyed as it is (`files`, " ..
        "`closure_store`, `module_key`)",
      bare = "which store the worker is given, keyed by the digest of its bytes (`closure_store`)",
      cpu_features = declaration .. ", and the spec's `cpu`, the features themselves, which a " ..
        "module that declares it alone holds (internal.build.test_key's `declared_of`)",
      env = declaration .. ", and `environment` by what the worker is given",
      runs = declaration .. ": the paths of `reads` granted \"rx\", each keyed by its " ..
        "contents as a read",
      network = declaration .. ": loopback addresses alone (`cosmic.test`), which an " ..
        "offline worker's own loopback answers",
      lua = declaration .. ", and what it adds to the closure (`lua_loads`) by `files` " ..
        "and `closure_store`: every process it starts runs a sealed database of that " ..
        "closure (internal.build.test_key's `sealed_for`)",
      nests = declaration .. ", and, where the module neither declares `tool` nor runs " ..
        "on a sealed database, `runs_tool` (internal.build.test_key's `tool_use`)",
      setid = declaration .. ": a promise of the worker's filter, which every key under a " ..
        "policy holds by the declaration",
      caches = "content-addressed, which never changes a result (internal.build.caches)",
      cache_paths = "where the host keeps its caches: content-addressed, which never " ..
        "changes a result (internal.build.caches)",
      unresolved = "a module with a host path that cannot be given runs no test to key " ..
        "(`internal.build.test_key`'s `unresolved`)",
    })
end

--- Every field of where the host's identity looks (`HostSources`)
--- moves what a key holds of the host, `host_identity` and
--- `system_identity`: the fields are the record's own, as the catalog
--- lists them.
local function test_every_field_of_the_host_sources_moves_the_host(tmp: string)
  local function write(name: string, text: string): string
    assert(Fs.write(tmp .. "/" .. name, text))
    return tmp .. "/" .. name
  end
  write("packages2", "p2")
  write("os2", "o2")
  write("status2", "Name: x\nCapEff: 1\nUid: 1 1 1 1\n")
  local function make(): declared_key.HostSources
    return {
      packages = { write("packages", "p1") },
      system = { write("os", "o1"), write("release", "r1"), write("version", "v1") },
      sysname = "Linux", system_id = "s1",
      cpu_features = { "aes", "pclmulqdq", "asimd" }, machine = "x86_64",
      status = write("status", "Name: x\nCapEff: 0\nUid: 1 1 1 1\nGid: 1 1 1 1\n"),
      own_proc = true, landlock = 3, host_id = "h1", uid = 1, gid = 1, groups = { 1, 20 },
    }
  end
  -- A host with no /proc/self/status, as macOS is, whose groups the
  -- bindings give.
  local function without_status(s: declared_key.HostSources)
    s.status = tmp .. "/no-status"
  end
  local function key(sources: declared_key.HostSources): string
    local digests = declared_key.digests(tmp)
    return declared_key.host_identity(digests, sources) .. " " ..
      declared_key.system_identity(digests, sources) .. " " .. declared_key.host_cpu(sources)
  end
  local function set(field: string, value: any): Change<declared_key.HostSources>
    return { change = function(s: declared_key.HostSources)
      (s as {string:any})[field] = value -- checked: cast_refused
    end }
  end
  local changes: {string:Change<declared_key.HostSources>} = {
    packages = set("packages", { tmp .. "/packages2" }),
    system = { change = function(s: declared_key.HostSources)
      assert(s.system)[1] = tmp .. "/os2"
    end },
    -- Read only where `system` names none, to choose where to look.
    sysname = { from = function(s: declared_key.HostSources) s.system = nil end,
      change = function(s: declared_key.HostSources) s.sysname = "Darwin" end },
    system_id = set("system_id", "s2"), cpu_features = set("cpu_features", { "aes" }),
    machine = set("machine", "aarch64"),
    status = set("status", tmp .. "/status2"),
    own_proc = set("own_proc", false), landlock = set("landlock", 4), host_id = set("host_id", "h2"),
    uid = set("uid", 2),
    gid = { from = without_status, change = set("gid", 2).change },
    groups = { from = without_status, change = set("groups", { 1 }).change },
  }
  each_field_moves("HostSources", fields_of("internal.build.declared_key", "HostSources"), make,
    function(s: declared_key.HostSources): any return s end, key, changes, {}) -- checked: any_use
end

--- Where there is no /proc/self/status (macOS), the key holds the group
--- and the supplementary groups the bindings give, each group once,
--- in any order the system lists them. Where there is one, its lines are
--- the key's and these move nothing, so a Linux key holds its status
--- file's lines alone.
local function test_the_groups_key_a_host_with_no_status(tmp: string)
  assert(Fs.write(tmp .. "/status", "Name:\tx\nUid:\t1\t1\t1\t1\nGid:\t1\t1\t1\t1\n" ..
      "Groups:\t1 20 \n"))
  local function host(status: string, gid?: integer, groups?: {integer}): string
    return declared_key.host_identity(declared_key.digests(tmp), {
      system = { "", "", "" }, cpu_features = { "aes" }, machine = "arm64",
      own_proc = false, host_id = "h", uid = 501, status = tmp .. "/" .. status,
      gid = gid, groups = groups,
    })
  end
  local base = host("none", 20, { 20, 12, 61 })
  assert(base == host("none", 20, { 61, 12, 20, 12 }), "the order or a repeat moved it")
  assert(base ~= host("none", 20, { 12, 61 }), "a group left out")
  assert(base ~= host("none", 12, { 20, 12, 61 }), "another group")
  assert(host("status", 20, { 20 }) == host("status", 12, { 61 }),
    "a host with a status read the bindings")
  -- This host's own, read where none are given.
  assert(#host("none", nil, nil) == 64)
end

--- A file is read once to be hashed: a later look, in the same run or,
--- through what `kept` returns, in another, whose `lstat` says the same
--- reads nothing; one rewritten is read again.
local function test_a_file_hashed_once_is_not_read_again(tmp: string)
  tree(tmp)
  -- Settled, as a file must be for a run to remember its digest: a
  -- rewrite of a newer one could fall within its timestamp's tick and
  -- go unseen.
  for _, file in ipairs({ "suite/t_test.tl", "suite/lib.tl", "suite/data/a.txt",
      "suite/data/deeper/b.txt" }) do
    assert(sys.utimensat(tmp .. "/" .. file, 1000000000, 0, 1000000000, 0))
  end
  local digests = declared_key.digests(tmp)
  local first = declared_key.compute(digests, spec())
  assert(digests.read == 4, tostring(digests.read))
  assert(declared_key.compute(digests, spec()) == first)
  assert(digests.read == 4, tostring(digests.read))
  local later = declared_key.digests(tmp, declared_key.kept(digests))
  assert(declared_key.compute(later, spec()) == first)
  assert(later.read == 0, tostring(later.read))
  assert(Fs.write(tmp .. "/suite/lib.tl", "return 1\n"))
  assert(declared_key.compute(later, spec()) ~= first)
  assert(later.read == 1, tostring(later.read))
end

--- A file rewritten in place, its size and modification time set back
--- as they were (`touch -r`, `cp -p`), is read again: its change time
--- moved, which no write can set back.
local function test_a_rewrite_with_its_time_set_back_is_read_again(tmp: string)
  tree(tmp)
  local file = tmp .. "/suite/data/a.txt"
  assert(sys.utimensat(file, 1000000000, 0, 1000000000, 0))
  local digests = declared_key.digests(tmp)
  local first = declared_key.compute(digests, spec())
  local later = declared_key.digests(tmp, declared_key.kept(digests))
  local fd = assert(sys.open(file, sys.O_WRONLY))
  assert(sys.write(fd, "b\n") == 2)
  assert(sys.close(fd))
  assert(sys.utimensat(file, 1000000000, 0, 1000000000, 0))
  assert(declared_key.compute(later, spec()) ~= first, "a stale digest answered")
end

--- A link beneath a declared directory that leads out of the tree --
--- where a sandbox finds what it leads to, if it was given that -- has
--- no key: its test runs every time, and why is said. One that leads
--- within the tree, or nowhere out of it, is keyed.
local function test_a_link_out_of_the_tree_has_no_key(tmp: string)
  tree(tmp .. "/root")
  local root = tmp .. "/root"
  assert(Fs.write(tmp .. "/outside.txt", "o\n"))
  assert(Fs.symlink("../../../../outside.txt", root .. "/suite/data/deeper/out"))
  local key, why = declared_key.compute(declared_key.digests(root), spec())
  assert(key == nil and why:find("leads out of the tree", 1, true) ~= nil, why)
  assert(Fs.remove(root .. "/suite/data/deeper/out"))
  assert(Fs.symlink("/etc/passwd", root .. "/suite/data/abs"))
  key, why = declared_key.compute(declared_key.digests(root), spec())
  assert(key == nil and why:find("/etc/passwd", 1, true) ~= nil, why)
  -- Dangling, and absolute: out of the tree by what it says.
  assert(Fs.remove(root .. "/suite/data/abs"))
  assert(Fs.symlink("/nowhere/at/all", root .. "/suite/data/abs"))
  key, why = declared_key.compute(declared_key.digests(root), spec())
  assert(key == nil and why:find("/nowhere/at/all", 1, true) ~= nil, why)
  assert(Fs.remove(root .. "/suite/data/abs"))
  assert(Fs.symlink("../../lib.tl", root .. "/suite/data/deeper/in"))
  assert(key_of(root) ~= nil) -- checked: compare_disjoint
end

--- A `host` file is keyed by what it holds: a change to its contents moves
--- the key, as does one to what a link declared leads to. A directory there
--- is refused before any key is made: no key walks what a host directory
--- holds.
local function test_a_host_path_is_keyed_by_what_it_holds(tmp: string)
  local root = tmp .. "/root"
  tree(root)
  local base = assert(Fs.absolute(tmp))
  local function product(where: string, contents: string): string
    local dir = base .. "/" .. where
    assert(Fs.mkdirs(support.build_dir(dir) .. "/bin"))
    assert(Fs.write(support.build_dir(dir) .. "/bin/cosmic", contents))
    return dir
  end
  local function resolved(declared: string): declared_key.Spec
    local s = spec({ DECLARED = "d", TMPDIR = "/tmp" })
    s.effective.host = { declared }
    test_inputs.resolve(s.effective, { root })
    return { ...s, declaration = s.declaration .. "\nhost " .. string.format("%q", declared) }
  end
  local function key_at(declared: string): string
    local s = resolved(declared)
    assert(s.effective.unresolved == "", s.effective.unresolved)
    return key_of(root, s)
  end
  local one, two = product("one", "cosmic\n"), product("two", "cosmic\n")
  local file = support.build_dir(one) .. "/bin/cosmic"
  local before = key_at(file)
  assert(key_at(file) == before)
  assert(Fs.write(file, "another cosmic\n"))
  assert(key_at(file) ~= before, "the file's contents")
  -- A link declared is held by what it leads to, wherever that is.
  assert(Fs.symlink(support.build_dir(two) .. "/bin/cosmic", support.build_dir(one) .. "/linked"))
  local linked = key_at(support.build_dir(one) .. "/linked")
  assert(Fs.write(support.build_dir(two) .. "/bin/cosmic", "a third cosmic\n"))
  assert(key_at(support.build_dir(one) .. "/linked") ~= linked, "what the link leads to")
  -- A directory is refused; /proc, which no key could hold by what it
  -- holds, and what is beneath it, are given.
  for _, declared in ipairs({ one, support.build_dir(one) }) do
    local refused = assert(resolved(declared).effective.unresolved)
    assert(refused:find(string.format("Test.policy grant of the host path %q: ", declared), 1, true) and
        refused:find(" is a directory; a grant of the host names files, or /proc", 1, true), refused)
  end
  local proc = spec()
  proc.effective.host = { "/proc", "/proc/self" }
  test_inputs.resolve(proc.effective, { root })
  assert(proc.effective.unresolved == "", proc.effective.unresolved)
end

--- The host's identity is the same from one look to the next, and says
--- something: at least the user and the kernel.
local function test_the_host_identity_is_stable(tmp: string)
  local digests = declared_key.digests(tmp)
  local one = declared_key.host_identity(digests)
  assert(#one == 64 and one == declared_key.host_identity(digests), one)
end

--- While frozen, a run's keys look at each input once, for every test
--- of its selection; thawed, a key looks again, so one computed after
--- a test ran sees what changed while it did.
local function test_a_frozen_run_looks_once_and_a_thawed_one_again(tmp: string)
  tree(tmp)
  local digests = declared_key.digests(tmp)
  declared_key.freeze(digests)
  local before = declared_key.compute(digests, spec())
  assert(Fs.write(tmp .. "/suite/data/a.txt", "changed while it ran\n"))
  assert(declared_key.compute(digests, spec()) == before)
  declared_key.thaw(digests)
  assert(declared_key.compute(digests, spec()) ~= before)
end

--- Under one snapshot, the keys of one test under two hosts differ: the
--- module's inputs a run remembers hold the host, so a lookup under
--- another host's key (internal/build/test_key.tl's `lookup`) must not get the
--- first host's.
local function test_a_frozen_run_keys_each_host_apart(tmp: string)
  tree(tmp)
  local digests = declared_key.digests(tmp)
  declared_key.freeze(digests)
  local other = spec(nil, "another host")
  local first = declared_key.compute(digests, spec())
  local second = declared_key.compute(digests, other)
  assert(first ~= nil and second ~= nil and first ~= second, "two hosts, one key")
  assert(declared_key.compute(digests, spec()) == first, "the first host's key moved")
  assert(declared_key.compute(digests, other) == second, "the second host's key moved")
end

--- A digest of named modules ([`declared_key.harness`]: the harness's,
--- over each module's source, and the closure store's salt, over its
--- source and bytecode) holds each module it names by what `sources`
--- says it is, and nothing else: a change to either word moves it, and
--- a module it does not name does not, whatever requires it.
local function test_a_named_module_moves_the_digest()
  local sources: mut {string:string} = {
    ["internal.build.test_worker"] = "w wb", ["internal.build.test_sandbox"] = "s sb", ["internal.build.caches"] = "c cb",
    ["cosmic.fs"] = "f fb", ["internal.build.docs"] = "d db",
  }
  local names = { "internal.build.test_worker", "internal.build.test_sandbox", "internal.build.caches", "cosmic.fs" }
  local before = declared_key.harness(names, sources)
  sources["internal.build.docs"] = "d2 db2"
  assert(declared_key.harness(names, sources) == before, "a module it does not name")
  for _, name in ipairs(names) do
    local was = assert(sources[name], name .. " has a source")
    local source, bytecode = was:match("^(%S+) (%S+)$")
    assert(source ~= nil and bytecode ~= nil, name .. "'s source and bytecode: " .. was)
    sources[name] = source .. "2 " .. bytecode
    assert(declared_key.harness(names, sources) ~= before, name .. "'s source")
    sources[name] = source .. " " .. bytecode .. "2"
    assert(declared_key.harness(names, sources) ~= before, name .. "'s bytecode")
    sources[name] = was
  end
  -- Its order is no part of it.
  assert(declared_key.harness({ "cosmic.fs", "internal.build.caches", "internal.build.test_sandbox",
    "internal.build.test_worker" }, sources) == before)
end

--- A key holds the compiler's identity only where the test's closure
--- holds a module that reads it: two runs of a test whose closure reads
--- none, under compilers of two identities that made the same bytecode
--- -- the same store, the same harness -- share a key.
local function test_only_a_closure_that_reads_the_compiler_is_keyed_by_it(tmp: string)
  local reader = support.nth(assert(key_parts.meta_group("compiler")).readers, 1)
  assert(declared_key.reads_compiler({ "suite.lib", reader, "suite.t_test" }))
  assert(not declared_key.reads_compiler({ "suite.lib", "suite.t_test" }))
  assert(not declared_key.reads_compiler({}))
  tree(tmp)
  local function run_under(compiler: string, closure: {string}): string
    return key_of(tmp, { ...spec(), closure_store = "the same store",
      compiler = if declared_key.reads_compiler(closure) then compiler else "" end })
  end
  local plain = { "suite.lib", "suite.t_test" }
  assert(run_under("one compiler", plain) == run_under("another compiler", plain))
  local reading = { reader, "suite.t_test" }
  assert(run_under("one compiler", reading) ~= run_under("another compiler", reading))
end

--- Each part of the host's identity moves it: its kernel's series (not
--- its build or version string) and Landlock ABI, the status of this
--- process, the user, which /proc a sandbox gets, and what the host says
--- of itself; the processor's features move none of it. Its package database and the system it says it is
--- move what it has installed (`system_identity`) instead, and not it.
local function test_each_part_of_the_host_moves_its_identity(tmp: string)
  local function write(name: string, text: string): string
    assert(Fs.write(tmp .. "/" .. name, text))
    return tmp .. "/" .. name
  end
  local sources: declared_key.HostSources = {
    packages = { write("packages", "p1") },
    system = { write("os", "o1"), write("release", "r1"), write("version", "v1") },
    cpu_features = { "aes", "fma", "fma", "aes" }, machine = "x86_64",
    status = write("status", "Name: x\nCapEff: 0\nUid: 1 1 1 1\n"),
    sysname = "Linux", landlock = 3, own_proc = true, host_id = "h1", uid = 1,
  }
  local function identity(): string
    return declared_key.host_identity(declared_key.digests(tmp), sources)
  end
  local seen: mut {string:string} = {}
  local function differs(what: string)
    local id = identity()
    assert(seen[id] == nil, what .. " identifies as " .. tostring(seen[id]) .. " did")
    seen[id] = what
  end
  differs("the start")
  assert(identity() == identity(), "the same host")
  sources.cpu_features = { "fma", "aes", "avx512bw" }
  assert(seen[identity()] == "the start", "each feature is counted once, if a core reads it")
  sources.cpu_features = { "aes", "pclmulqdq" }
  assert(seen[identity()] == "the start", "the processor's features are no part of the identity")
  local installed = declared_key.system_identity(declared_key.digests(tmp), sources)
  write("packages", "p2")
  write("os", "o2")
  assert(seen[identity()] == "the start", "what the host has installed moved it")
  local now = declared_key.system_identity(declared_key.digests(tmp), sources)
  assert(now ~= installed, "the packages and the system moved nothing installed")
  write("packages", "p3")
  assert(declared_key.system_identity(declared_key.digests(tmp), sources) ~= now, "the packages")
  write("release", "r2")
  differs("the kernel's release")
  write("version", "v2")
  assert(seen[identity()] == "the kernel's release", "the kernel's version string")
  write("release", "7.0.0-1014-aws\n")
  differs("the kernel's series")
  write("release", "7.0.0-1017-azure\n")
  assert(seen[identity()] == "the kernel's series", "another build of the series")
  write("release", "7.1.0-1001-azure\n")
  differs("another series")
  sources.cpu_features = { "aes", "fma", "pclmulqdq" }
  assert(seen[identity()] == "another series", "a feature of the processor")
  sources.landlock = 0
  differs("no Landlock")
  sources.landlock = 999
  differs("another Landlock ABI")
  write("status", "Name: x\nCapEff: 1\nUid: 1 1 1 1\n")
  differs("the capabilities")
  write("status", "Name: y\nCapEff: 1\nUid: 1 1 1 1\n")
  assert(seen[identity()] == "the capabilities", "a field it does not key")
  sources.own_proc = false
  differs("which /proc a sandbox gets")
  sources.host_id = "h2"
  differs("what the host says of itself")
  sources.uid = 2
  differs("the user")
end

--- On macOS, which has no /proc, no /etc/os-release and no package
--- database, the system volume's SystemVersion.plist names both the
--- kernel and the system ([`declared_key.system_sources`]): an update of
--- it moves the host's identity and what it has installed alike. What
--- the host names of what it has installed beyond that volume
--- (COSMIC_SYSTEM_ID: Xcode, Homebrew) moves only what it has
--- installed, which only a module given the system's paths is keyed by.
local function test_a_macos_host_is_keyed_by_its_system_version(tmp: string)
  local darwin = declared_key.system_sources("Darwin")
  local plist = "/System/Library/CoreServices/SystemVersion.plist"
  local cryptex_plist = "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist"
  assert(darwin[1] == plist and darwin[2] == plist and darwin[3] == "" and darwin[4] == cryptex_plist,
    table.concat(darwin, " "))
  assert(declared_key.system_sources("Linux")[2] == "/proc/sys/kernel/osrelease")
  local fake = tmp .. "/SystemVersion.plist"
  local cryptex = tmp .. "/cryptex/SystemVersion.plist"
  local system: mut {string} = { fake, fake, "", cryptex }
  local sources: declared_key.HostSources = {
    packages = { tmp .. "/no-packages" }, system = system, status = tmp .. "/no-status",
    cpu_features = {}, machine = "arm64", own_proc = false, sysname = "Darwin",
    host_id = "macos-15", system_id = "macos15 20250901.1", uid = 501,
  }
  local function both(): string, string
    return declared_key.host_identity(declared_key.digests(tmp), sources),
      declared_key.system_identity(declared_key.digests(tmp), sources)
  end
  assert(Fs.write(fake, "<key>ProductBuildVersion</key><string>24G84</string>\n"))
  local host, installed = both()
  assert(Fs.write(fake, "<key>ProductBuildVersion</key><string>24G90</string>\n"))
  local updated_host, updated = both()
  assert(updated_host ~= host, "an update of the system moved no host")
  assert(updated ~= installed, "an update of the system moved nothing installed")
  sources.system_id = "macos15 20250908.1"
  local same_host, other = both()
  assert(same_host == updated_host, "what is installed beyond the system moved the host")
  assert(other ~= updated, "what is installed beyond the system moved nothing installed")
  -- A Rapid Security Response names itself only in the OS cryptex's plist: it moves the host, and its kernel.
  local kernel = declared_key.host_kernel(sources)
  assert(Fs.mkdirs(tmp .. "/cryptex"))
  assert(Fs.write(cryptex, "<key>ProductVersionExtra</key><string>(a)</string>\n"))
  local responded_host, responded = both()
  assert(responded_host ~= same_host, "a Rapid Security Response moved no host")
  assert(responded == other, "a Rapid Security Response moved what is installed beyond the system")
  assert(declared_key.host_kernel(sources) ~= kernel, "a Rapid Security Response moved no kernel")
  -- An empty or missing cryptex plist keys as the volume's alone.
  assert(Fs.write(cryptex, ""))
  assert(declared_key.host_kernel(sources) == kernel, "an empty cryptex plist moved the kernel")
  assert(Fs.remove(cryptex))
  assert(declared_key.host_kernel(sources) == kernel, "a missing cryptex plist moved the kernel")
end

--- Two hosts that differ only in what they have installed -- their
--- package databases and the systems they say they are -- key a test
--- alike where its module is given none of the system's paths, and
--- where it names a file of the host's, keyed by its contents; apart
--- where it declares `system`, whose paths stand on what is installed.
local function test_only_a_module_given_the_system_is_keyed_by_what_is_installed(tmp: string)
  tree(tmp .. "/tree")
  assert(Fs.mkdirs(tmp .. "/host"))
  assert(Fs.write(tmp .. "/host/file", "f\n"))
  local function installed(packages: string, release: string): string
    assert(Fs.write(tmp .. "/packages", packages))
    assert(Fs.write(tmp .. "/os-release", release))
    return declared_key.system_identity(declared_key.digests(tmp), {
      packages = { tmp .. "/packages" }, system = { tmp .. "/os-release" },
    })
  end
  local one = installed("dpkg one\n", "ID=one\n")
  local other = installed("dpkg other\n", "ID=other\n")
  assert(one ~= other)
  local function key_on(system: string, declares_system: boolean, host: mut {string}): string
    local s = spec()
    s.effective.system = declares_system
    s.effective.host = host
    return key_of(tmp .. "/tree", { ...s, system = system })
  end
  assert(key_on(one, false, {}) == key_on(other, false, {}), "a module not given the system")
  local file = { tmp .. "/host/file" }
  assert(key_on(one, false, file) == key_on(other, false, file), "a module given a file of the host's")
  assert(key_on(one, false, { "/proc/" }) == key_on(other, false, { "/proc/" }),
    "a module given /proc, which no package installs")
  assert(key_on(one, true, {}) ~= key_on(other, true, {}), "a module given the system")
  assert(key_on(one, true, {}) ~= key_on(one, false, {}), "declaring the system")
end

--- What the system's paths hold beneath them is not walked: a file
--- added under /usr, outside every package, moves nothing, so a fresh
--- CI runner, whose image holds millions of them, keys a module given
--- them in no time. What is installed moves by the package database,
--- the system the host says it is, and COSMIC_SYSTEM_ID alone.
local function test_a_file_outside_a_package_moves_nothing(tmp: string)
  assert(Fs.mkdirs(tmp .. "/usr/bin"))
  local function installed(): string
    return declared_key.system_identity(declared_key.digests(tmp), {
      packages = { tmp .. "/no-packages" }, system = { tmp .. "/no-os-release" }, system_id = "",
    })
  end
  local before = installed()
  assert(Fs.write(tmp .. "/usr/bin/tool", "from source\n"))
  assert(installed() == before, "a file outside a package moved what is installed")
end

--- The program's identity is its files' contents, but for the stamp
--- that says its core was verified, which a first run makes.
local function test_the_program_is_keyed_by_its_contents(tmp: string)
  assert(Fs.write(tmp .. "/program", "one"))
  local digests = declared_key.digests(tmp)
  local before = declared_key.program_identity(digests, { tmp .. "/program" })
  assert(Fs.write(tmp .. "/program", "two"))
  local now = declared_key.program_identity(digests, { tmp .. "/program" })
  assert(now ~= before)
  assert(Fs.write(tmp .. "/.verified-core", "stamp"))
  assert(declared_key.program_identity(digests, { tmp .. "/program", tmp .. "/.verified-core" }) ==
      now, "the stamp moved it")
end

--- A program as an artifact lays it out ([`artifact.host_program`]),
--- written to `path`: `core` ahead of a database carrying `meta` and
--- one module, `cosmic.thing`, whose bytecode is `bytecode`.
local function program_at(path: string, core: string, meta: {string:string}, bytecode: string, also?: string)
  local db_path = path .. ".db"
  local _, _ = Fs.remove(db_path)
  local db = assert(Sqlite.open(db_path, { writable = true }))
  assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID; " ..
      "CREATE TABLE modules (path TEXT PRIMARY KEY, bytecode BLOB NOT NULL)"))
  local keys: mut {string} = {}
  for key in pairs(meta) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)",
      { { text = key }, { text = meta[key] } }))
  end
  assert(db:run("INSERT INTO modules (path, bytecode) VALUES ('cosmic.thing', ?1)",
    { { blob = bytecode } }))
  if also ~= nil then
    assert(db:run("INSERT INTO modules (path, bytecode) VALUES (?1, 'b')", { { text = also } }))
  end
  assert(db:close())
  local database = assert(Fs.read(db_path))
  assert(Fs.remove(db_path))
  local bytes = assert(artifact.host_program({ bytes = core, target_id = 1,
    configuration_id = 1, digest = Hash.sha256(core) }, database))
  local _, _ = Fs.remove(path)
  assert(Fs.write(path, bytes))
  assert(sys.chmod(path, 493)) -- 0o755
end

--- A program in two parts (`program_parts`): what every run of it reads, and the rest by the names a process tells a
--- read of it by. An edit to a module moves that module's rows and nothing another name holds, nor does the compile key
--- each row carries; a module added moves the list of them, and not the rows of a module after it, whose rowid moves; a
--- meta row that moves with the tool's code moves under its own name and meta's; any other row of meta, and the core,
--- move the rest. A file that is no artifact has no parts.
local function test_a_program_splits_into_what_a_process_tells_by_name(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-portable"
  local function parts_of(core: string, meta: {string:string}, bytecode: string, also?: string): declared_key.ProgramParts
    program_at(path, core, meta, bytecode, also)
    return (assert(declared_key.program_parts(declared_key.digests(root), path)))
  end
  local one = parts_of("core", { writer = "w", main = "m", stamp_of = "one" }, "bytecode one")
  assert(one.rows["cosmic.thing"] ~= nil, "a module has no rows")
  --- Whether nothing told by `name` moved from `one` to `now`.
  local function same(now: declared_key.ProgramParts, name: string): boolean
    return declared_key.names_digest(now, { name }) == declared_key.names_digest(one, { name })
  end
  local edited = parts_of("core", { writer = "w", main = "m", stamp_of = "two" }, "bytecode two")
  assert(edited.rest == one.rest, "an edit to a module moved the rest")
  assert(not same(edited, "cosmic.thing"), "an edit to a module left its rows")
  assert(same(edited, "cosmic.other") and same(edited, "list modules"), "an edit to a module moved another name")
  assert(not same(edited, "meta stamp_of") and not same(edited, "table meta"), "a stamp moved under no name")
  local written = parts_of("core", { writer = "x", main = "m", stamp_of = "one" }, "bytecode one")
  assert(written.rest == one.rest and same(written, "meta stamp_of"), "the writer moved more than its own row")
  assert(not same(written, "meta writer") and not same(written, "table meta"), "the writer moved under no name")
  assert(parts_of("core", { writer = "w", main = "m" }, "bytecode one").rest ~= one.rest,
    "a program without its stamps is held as one with them")
  local another = parts_of("core", { writer = "w", main = "n", stamp_of = "one" }, "bytecode one")
  assert(another.rest ~= one.rest, "a row of meta that no list names left the rest")
  assert(parts_of("another core", { writer = "w", main = "m", stamp_of = "one" }, "bytecode one").rest ~= one.rest,
    "a core moved nothing")
  local added = parts_of("core", { writer = "w", main = "m", stamp_of = "one" }, "bytecode one", "cosmic.also")
  assert(added.rest == one.rest and same(added, "cosmic.thing"), "a module added moved more than the list of them")
  assert(not same(added, "list modules") and not same(added, "cosmic.also"), "a module added left the list of them")
  assert(Fs.write(root .. "/plain", "no artifact"))
  local none, why = declared_key.program_parts(declared_key.digests(root), root .. "/plain")
  assert(none == nil and why:find("no artifact", 1, true) ~= nil, why)
  -- A line of the kept parts is a name's, so a program that carries one of two lines has none.
  program_at(path, "core", { writer = "w", main = "m" }, "bytecode one", "cosmic.two\nlines")
  local split, split_why = declared_key.program_parts(declared_key.digests(root), path)
  assert(split == nil and split_why:find("holds a newline", 1, true) ~= nil, split_why)
end

--- The parts of a program are worked out once: a later run takes them from what this one keeps (`kept`), since an
--- edit to a test alone leaves the program; a run that only keys the program hands them on too; and a program rewritten
--- is read again.
local function test_a_programs_parts_are_kept_from_run_to_run(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-portable"
  program_at(path, "core", { main = "m", stamp_of = "one" }, "bytecode one", "cosmic.also")
  -- Settled, so that a run remembers it.
  assert(sys.utimensat(path, 1000000000, 0, 1000000000, 0))
  local digests = declared_key.digests(root)
  local first = assert(declared_key.program_parts(digests, path))
  local program = declared_key.program_identity(digests, { path })
  assert(digests.read == 1, "the program and its parts read it " .. tostring(digests.read) .. " times")
  local later = declared_key.digests(root, declared_key.kept(digests))
  assert(declared_key.program_identity(later, { path }) == program)
  local last = declared_key.digests(root, declared_key.kept(later))
  local again = assert(declared_key.program_parts(last, path))
  assert(later.read == 0 and last.read == 0, "a remembered program was read")
  assert(again.rest == first.rest, "the rest was not kept")
  local names: mut {string} = {}
  for name in pairs(first.rows) do
    names[#names + 1] = name
    assert(again.rows[name] == first.rows[name], name .. " was not kept")
  end
  for name in pairs(again.rows) do
    assert(first.rows[name] ~= nil, name .. " is no part of the program")
  end
  assert(#names > 5, "a program of few parts")
  program_at(path, "core", { main = "m", stamp_of = "one" }, "bytecode two", "cosmic.also")
  local moved = assert(declared_key.program_parts(last, path))
  assert(last.read == 1 and moved.rows["cosmic.thing"] ~= first.rows["cosmic.thing"], "a stale digest answered")
end

--- Each table the program carries has a name a process tells a read of it by, a virtual one its shadow tables' rows;
--- a module's compile key, which moves with the compiler, is in no module's rows. The program's identity moves with
--- every one of them, the compile key too.
local function test_every_table_of_the_program_is_held_by_a_name(tmp: string)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/program"
  local identities: mut {string} = {}
  local function parts_of(statements: string): declared_key.ProgramParts
    local _, _ = Fs.remove(path .. ".db")
    local db = assert(Sqlite.open(path .. ".db", { writable = true }))
    assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID; " ..
        "CREATE TABLE modules (path TEXT PRIMARY KEY, key BLOB NOT NULL, bytecode BLOB NOT NULL); " ..
        "CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL, PRIMARY KEY (path, requires)) WITHOUT ROWID; " ..
        "CREATE TABLE docs (id INTEGER PRIMARY KEY, text TEXT NOT NULL); " ..
        "CREATE VIRTUAL TABLE docs_fts USING fts5(text, content='docs', content_rowid='id'); " .. statements))
    assert(db:close())
    local bytes = assert(artifact.host_program({ bytes = "core", target_id = 1, configuration_id = 1,
      digest = Hash.sha256("core") }, assert(Fs.read(path .. ".db"))))
    assert(Fs.write(path, bytes))
    local identity = declared_key.program_identity(declared_key.digests(root), { path })
    identities[#identities + 1] = identity
    return (assert(declared_key.program_parts(declared_key.digests(root), path)))
  end
  local rows = "INSERT INTO modules VALUES ('a', 'k', 'b'); INSERT INTO imports VALUES ('a', 'x');"
  local one = parts_of(rows)
  local keyed = parts_of((rows:gsub("'k'", "'l'")))
  assert(keyed.rows["a"] == one.rows["a"], "a compile key moved its module's rows")
  local required = parts_of((rows:gsub("'x'", "'y'")))
  assert(required.rows["a"] ~= one.rows["a"] and required.rows["table imports"] ~= one.rows["table imports"],
    "what a module requires moved under no name")
  local documented = parts_of(rows .. "INSERT INTO docs VALUES (1, 'word');")
  assert(documented.rows["table docs"] ~= one.rows["table docs"], "a row of docs moved under no name")
  assert(documented.rows["table docs_fts"] == one.rows["table docs_fts"], "docs moved an index it is not in")
  local indexed = parts_of(rows .. "INSERT INTO docs_fts (rowid, text) VALUES (1, 'word');")
  assert(indexed.rows["table docs_fts"] ~= one.rows["table docs_fts"], "an index's rows moved under no name")
  assert(declared_key.unheld(one, { "a", "table docs", "table docs_fts", "table sqlite_master", "meta main" }) == nil)
  assert(declared_key.unheld(one, { "a", "table other" }) == "table other", "a table nothing holds is not told")
  for _, moved in ipairs({ keyed, required, documented, indexed }) do
    assert(moved.rest == one.rest, "a table a process tells a read of moved the rest")
  end
  assert(#identities == 5)
  for i = 2, #identities do
    assert(identities[i] ~= identities[1], "change " .. tostring(i - 1) .. " left the program's identity")
  end
end

--- A program is keyed by what it runs as: its image and the rows it
--- carries. The `meta` rows that every edit of the tree moves are left
--- out: `boot_hash`, over every file of the tool's trees but their
--- tests, `projected`, over the whole projection, and `released_as`, the name
--- a release was published under. So a tool written
--- again for an edit that changes nothing it carries (a boot after a
--- comment in a test) keeps its key, both as the running program and in
--- o/bin, while a carried module or the core moves it.
local function test_a_program_is_keyed_by_what_it_runs_as(tmp: string)
  tree(tmp)
  assert(Fs.mkdirs(support.build_dir(tmp) .. "/bin"))
  local root = assert(Fs.absolute(tmp))
  local tool = support.build_dir(root) .. "/bin/cosmic"
  local s = spec()
  s.effective.tool = true
  local function keys(): string, string
    local program = declared_key.program_identity(declared_key.digests(root), { tool })
    return program, key_of(root, { ...s, program = program })
  end
  local meta: mut {string:string} = { boot_hash = "one", projected = "one", writer = "w", compiler = "c" }
  program_at(tool, "core one", meta, "bytecode one")
  local program, key = keys()
  -- Rebuilt for an edit no binary carries: its bytes move, not its key.
  local bytes = assert(Fs.read(tool))
  meta["boot_hash"], meta["projected"] = "two", "two"
  -- And published: the name a release carries is no part of it.
  meta["released_as"] = "20261221-" .. ("a"):rep(40)
  program_at(tool, "core one", meta, "bytecode one")
  assert(assert(Fs.read(tool)) ~= bytes, "the rebuilt program's bytes did not move")
  local rebuilt_program, rebuilt_key = keys()
  assert(rebuilt_program == program, "boot_hash, projected or released_as moved the program")
  assert(rebuilt_key == key, "boot_hash, projected or released_as moved the key")
  -- Any other row of its meta does.
  meta["writer"] = "another writer"
  program_at(tool, "core one", meta, "bytecode one")
  local writer_program, writer_key = keys()
  assert(writer_program ~= program and writer_key ~= key, "the writer left the key")
  meta["writer"] = "w"
  -- A carried module.
  program_at(tool, "core one", meta, "bytecode two")
  local module_program, module_key = keys()
  assert(module_program ~= program and module_program ~= writer_program,
    "a carried module left the program")
  assert(module_key ~= key and module_key ~= writer_key, "a carried module left the key")
  -- The image: the core ahead of the database.
  program_at(tool, "core two", meta, "bytecode one")
  local image_program, image_key = keys()
  assert(image_program ~= program and image_program ~= module_program,
    "the image left the program")
  assert(image_key ~= key and image_key ~= module_key, "the image left the key")
  -- A text's bytes after a NUL, where SQLite's quote() would end it.
  meta["note"] = "a\0one"
  program_at(tool, "core one", meta, "bytecode one")
  local one_program = keys()
  meta["note"] = "a\0two"
  program_at(tool, "core one", meta, "bytecode one")
  assert(keys() ~= one_program, "a text's bytes after a NUL left the program")
  -- And a long one's, which is spelled by its digest.
  meta["note"] = ("a"):rep(100) .. "\0one"
  program_at(tool, "core one", meta, "bytecode one")
  local long_program = keys()
  meta["note"] = ("a"):rep(100) .. "\0two"
  program_at(tool, "core one", meta, "bytecode one")
  assert(keys() ~= long_program, "a long text's last bytes left the program")
  meta["note"] = nil
  -- A file in o/bin that is no artifact is keyed by its contents.
  program_at(tool, "core one", meta, "bytecode one")
  assert(select(2, keys()) == key)
  assert(Fs.write(support.build_dir(root) .. "/bin/other", "one"))
  local other = select(2, keys()) as string -- checked: cast_refused
  assert(other ~= key, "a file added to o/bin left the key")
  assert(Fs.write(support.build_dir(root) .. "/bin/other", "two"))
  assert(select(2, keys()) ~= other, "a file of o/bin's contents left the key")
end

--- The path a tool was built at is no part of what it runs as: CI places each commit's checkout at a path of its
--- own, and a sandboxed worker sees the tree at /tree, never that path. The exception is "/tree" itself, the one
--- value a worker's own root can equal (internal.build.tree's `standing_of`), which the key keeps.
local function test_a_program_built_at_another_path_keys_the_same(tmp: string)
  tree(tmp)
  assert(Fs.mkdirs(support.build_dir(tmp) .. "/bin"))
  local root = assert(Fs.absolute(tmp))
  local tool = support.build_dir(root) .. "/bin/cosmic"
  local s = spec()
  s.effective.tool = true
  local function keys(): string, string
    local program = declared_key.program_identity(declared_key.digests(root), { tool })
    return program, key_of(root, { ...s, program = program })
  end
  local meta: mut {string:string} = { boot_hash = "one", writer = "w", built_from = "/ci/one/checkout" }
  program_at(tool, "core one", meta, "bytecode one")
  local program, key = keys()
  local bytes = assert(Fs.read(tool))
  meta["built_from"] = "/ci/another/place/entirely"
  program_at(tool, "core one", meta, "bytecode one")
  assert(assert(Fs.read(tool)) ~= bytes, "the tool's bytes did not move")
  local moved_program, moved_key = keys()
  assert(moved_program == program, "the path the tool was built at moved the program")
  assert(moved_key == key, "the path the tool was built at moved the key")
  -- A worker's own root is the one path that is not left out.
  meta["built_from"] = "/tree"
  program_at(tool, "core one", meta, "bytecode one")
  local own_program, own_key = keys()
  assert(own_program ~= program and own_key ~= key, "built at /tree left the key")
  -- And the path is the only row left out: a carried module still moves it.
  meta["built_from"] = "/ci/another/place/entirely"
  program_at(tool, "core one", meta, "bytecode two")
  assert(keys() ~= program, "a carried module left the program")
end

--- What runs an artifact's core is keyed for every test of a run the
--- artifact starts, whether it runs the program or not: a launcher,
--- manifest or core ahead of the database moves a key that declares no
--- `tool`, while a carried row, which such a test's key holds by its
--- own closure, does not; a host program's run holds none.
local function test_an_artifacts_launcher_moves_every_key(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-portable"
  local meta: {string:string} = { writer = "w", compiler = "c" }
  local function launcher(): string
    return declared_key.launcher_identity(declared_key.digests(root), path)
  end
  program_at(path, "launcher and core one", meta, "bytecode one")
  local one = launcher()
  program_at(path, "launcher and core one", meta, "bytecode two")
  assert(launcher() == one, "a carried row moved the launcher")
  program_at(path, "launcher and core two", meta, "bytecode one")
  local two = launcher()
  assert(two ~= one, "the head left the launcher")
  local s = spec()
  assert(not s.effective.tool)
  local native = key_of(root, s)
  local first = key_of(root, { ...s, launcher = one })
  local second = key_of(root, { ...s, launcher = two })
  assert(first ~= native and second ~= first, "the launcher left a key without `tool`")
  assert(declared_key.launcher_identity(declared_key.digests(root), root .. "/nowhere") ==
      "missing")
end

--- A run seeded with how the run that started it keyed the launcher
--- (`launcher_seed`) keys it so again reading none of it, at any path
--- `lstat` says the same of, as a sandboxed worker reaches it; one
--- rewritten since is read again, and a seed of any other shape is ignored.
local function test_a_seeded_run_keys_the_launcher_reading_none_of_it(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-portable"
  local meta: {string:string} = { writer = "w", compiler = "c" }
  program_at(path, "launcher and core one", meta, "bytecode one")
  local parent = declared_key.digests(root)
  assert(declared_key.launcher_seed(parent, path) == nil, "a seed of a launcher not yet keyed")
  local one = declared_key.launcher_identity(parent, path)
  local seed = assert(declared_key.launcher_seed(parent, path))
  local child = declared_key.digests(root)
  declared_key.seed_launcher(child, seed)
  assert(declared_key.launcher_identity(child, path) == one, "the seed gave another identity")
  assert(child.read == 0, "a seeded run read the launcher")
  local linked = root .. "/linked-portable"
  assert(Fs.symlink(path, linked))
  assert(declared_key.launcher_identity(child, linked) == one and child.read == 0,
    "a seeded run read the launcher at another path")
  assert(child.used["launcher-v2\0" .. path] == true, "a seeded run kept no row of the launcher")
  local copy = root .. "/copied-portable"
  program_at(copy, "launcher and core one", meta, "bytecode one")
  local elsewhere = declared_key.digests(root)
  declared_key.seed_launcher(elsewhere, seed)
  assert(declared_key.launcher_identity(elsewhere, copy) == one and elsewhere.read == 1,
    "a seed was taken for another file of the same size")
  for _, bad in ipairs({ "", "junk", seed .. " /a/path", (seed:gsub("^%d+", "x")), seed:sub(1, -2),
      seed .. "0" }) do
    local other = declared_key.digests(root)
    declared_key.seed_launcher(other, bad)
    assert(declared_key.launcher_identity(other, path) == one)
    assert(other.read == 1, "a malformed seed was taken: " .. bad)
  end
  program_at(path, "launcher and a core of another size", meta, "bytecode one")
  local rewritten = declared_key.digests(root)
  declared_key.seed_launcher(rewritten, seed)
  local two = declared_key.launcher_identity(rewritten, path)
  assert(two ~= one and rewritten.read == 1, "a seed outlived a rewrite of its launcher")
end

--- A seed taken after the run keyed the program whole holds its program
--- identity too, so a run it starts keys the program reading none of it
--- (the carried database is not digested again); a seed taken before
--- holds the launcher alone, and one whose program identity was keyed
--- under another `lstat` is not handed on.
local function test_a_seeded_run_keys_the_program_reading_none_of_it(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-portable"
  local meta: {string:string} = { writer = "w", compiler = "c" }
  program_at(path, "launcher and core one", meta, "bytecode one")
  local parent = declared_key.digests(root)
  local _ = declared_key.launcher_identity(parent, path)
  local launcher_only = assert(declared_key.launcher_seed(parent, path))
  local whole = declared_key.program_identity(parent, { path })
  local seed = assert(declared_key.launcher_seed(parent, path))
  assert(seed ~= launcher_only and seed:sub(1, #launcher_only + 1) == launcher_only .. " ",
    "a seed after the program was keyed holds no program identity")
  local child = declared_key.digests(root)
  declared_key.seed_launcher(child, seed)
  assert(declared_key.program_identity(child, { path }) == whole, "the seed gave another program identity")
  assert(child.read == 0, "a seeded run read the program")
  assert(child.used["program-v5\0" .. path] == true, "a seeded run kept no row of the program")
  for _, bad in ipairs({ seed .. "0", seed:sub(1, -2), seed .. " " .. ("a"):rep(64), launcher_only .. " junk" }) do
    local other = declared_key.digests(root)
    declared_key.seed_launcher(other, bad)
    assert(declared_key.program_identity(other, { path }) == whole and other.read == 1,
      "a malformed seed stood for the program: " .. bad)
  end
  local copy = root .. "/copied-portable"
  program_at(copy, "launcher and core one", meta, "bytecode one")
  local elsewhere = declared_key.digests(root)
  declared_key.seed_launcher(elsewhere, seed)
  assert(declared_key.program_identity(elsewhere, { copy }) == whole and elsewhere.read == 1,
    "a seed was taken for another file of the same bytes")
  local linked = root .. "/linked-portable"
  assert(Fs.symlink(path, linked))
  local real_parent = declared_key.digests(root)
  local _ = declared_key.launcher_identity(real_parent, linked)
  local _ = declared_key.program_identity(real_parent, { path })
  assert(declared_key.launcher_seed(real_parent, linked, path) ~= nil and
      #assert(declared_key.launcher_seed(real_parent, linked, path)) > #assert(declared_key.launcher_seed(real_parent, linked)),
    "a program keyed at its real path was not handed on with a launcher keyed at a link")
  local partial = declared_key.digests(root)
  declared_key.seed_launcher(partial, launcher_only)
  assert(declared_key.program_identity(partial, { path }) == whole and partial.read == 1,
    "a seed of the launcher alone stood for the program")
  program_at(path, "launcher and a core of another size", meta, "bytecode two")
  local rewritten = declared_key.digests(root)
  declared_key.seed_launcher(rewritten, seed)
  local two = declared_key.program_identity(rewritten, { path })
  assert(two ~= whole and rewritten.read == 1, "a seed outlived a rewrite of its program")
  -- The launcher keyed under one `lstat`, the program under another: no
  -- program identity is handed on.
  local mixed = declared_key.digests(root)
  local _ = declared_key.program_identity(mixed, { path })
  local said, launcher = seed:match("^(%d+ %d+ %d+ %d+ %d+) (%x+)")
  mixed.this_run["launcher-v2\0" .. path] = assert(said) .. "\0" .. assert(launcher)
  local handed = assert(declared_key.launcher_seed(mixed, path))
  assert(handed == said .. " " .. launcher, "a program identity keyed under another lstat was handed on")
end

--- A core that carries DWARF, as the checked core does, is keyed by its
--- image wherever a key holds it -- the launcher an artifact runs, the
--- program a test runs, the core that program extracts -- so a rebuild
--- whose DWARF names another checkout's directory, as musl's does,
--- moves none of them, and one whose code moved moves each.
local function test_a_core_carrying_dwarf_is_keyed_by_its_image(tmp: string)
  tree(tmp)
  local root = assert(Fs.absolute(tmp))
  local path = root .. "/cosmic-checked"
  local core_path = root .. "/core-checked"
  local meta: {string:string} = { writer = "w", compiler = "c" }
  local function identities(core: string): {string}
    program_at(path, core, meta, "bytecode")
    assert(Fs.write(core_path, core))
    local digests = declared_key.digests(root)
    return { declared_key.launcher_identity(digests, path),
      declared_key.program_identity(digests, { path }),
      declared_key.program_identity(digests, { core_path }) }
  end
  local one = identities(fixture.elf("code", "DW_AT_comp_dir /home/runner/work/cosmic"))
  local other = identities(fixture.elf("code", "DW_AT_comp_dir /__w/elsewhere/cosmic/cosmic"))
  local moved = identities(fixture.elf("edoc", "DW_AT_comp_dir /home/runner/work/cosmic"))
  for i, what in ipairs({ "launcher", "program", "extracted core" }) do
    assert(one[i] == other[i], "the DWARF moved the " .. what)
    assert(one[i] ~= moved[i], "the code left the " .. what)
  end
end

--- The running core's runtime identity is remembered by the digest of
--- its bytes: a run on a core an earlier one keyed by its image keys it
--- so again without reading it, one keyed whole keys as the binary
--- names it, and one the running core is not keys as named too.
local function test_the_runtime_identity_is_remembered_by_the_core(tmp: string)
  local digests = declared_key.digests(tmp)
  local image = ("ab"):rep(32)
  local core = ("cd"):rep(32)
  digests.hashed["runtime-image\0" .. core] = "image 1 2\0" .. image
  assert(declared_key.runtime_identity(digests, "raw", core, "basis") ==
      core_image.runtime(image, 1, 2, "basis"))
  assert(digests.used["runtime-image\0" .. core] == true)
  digests.hashed["runtime-image\0" .. core] = "whole\0" .. core
  assert(declared_key.runtime_identity(digests, "raw", core, "basis") == "raw")
  -- Not the running core, whose bytes this cannot read: as named.
  assert(declared_key.runtime_identity(digests, "raw", ("ef"):rep(32), "basis") == "raw")
end

--- The store a worker is given at o/cosmic.db: the whole projection by
--- its contents where the module declares `store`, and the store of its
--- closure by its address where it does not -- so a projection moved by
--- an edit outside the closure moves only the first.
local function test_the_store_given_is_keyed_as_it_is_given(tmp: string)
  tree(tmp)
  assert(support.build_dir(tmp))
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.db", "one"))
  local closed = { ...spec(), closure_store = "address" }
  local whole = spec()
  whole.effective.store = true
  whole = { ...whole, closure_store = "address" }
  local closed_before, whole_before = key_of(tmp, closed), key_of(tmp, whole)
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.db", "two"))
  assert(key_of(tmp, closed) == closed_before, "the projection moved a closure store's key")
  assert(key_of(tmp, whole) ~= whole_before, "the projection left a declared store's key")
end

--- The spec of `suite/t_test.tl`'s `test_t`, as `spec` makes it, of a module that declares `store`, with the
--- `checks` and `projection_file` of a checked run where they are given.
local function stored(checks: string?, projection_file: string?): declared_key.Spec
  local effective: test_inputs.Effective = {
    files = { ["suite/t_test.tl"] = true, ["suite/lib.tl"] = true },
    reads = { "suite/data/" }, host = {}, env = { DECLARED = true }, network = {},
    tool = false, store = true, caches = {}, cache_paths = {},
  }
  return {
    id = "suite.t_test test_t", group = "suite.t_test", module_key = "module",
    runtime = "runtime sandboxed", library = "library", compiler = "compiler", host = "host",
    epoch = "1-00000000", timeout_ns = Clock.seconds(30),
    declaration = 'reads "suite/data/"\nenv "DECLARED"', effective = effective,
    environment = { DECLARED = "d", TMPDIR = "/tmp" },
    checks = checks, projection_file = projection_file,
  }
end

--- A projection at `path` holding `meta` and one module, `cosmic.thing`, whose source is `source`.
local function projection_at(path: string, meta: {string:string}, source: string)
  local _, _ = Fs.remove(path)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL); " ..
      "CREATE TABLE modules (path TEXT PRIMARY KEY, source BLOB NOT NULL)"))
  local keys: mut {string} = {}
  for key in pairs(meta) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, ?2)", { { text = key }, { text = meta[key] } }))
  end
  assert(db:run("INSERT INTO modules (path, source) VALUES ('cosmic.thing', ?1)", { { blob = source } }))
  assert(db:close())
end

--- The projection a `store` worker is given holds the path of the checkout it was written in (`built_from`).
--- The same tree written at another path keys the same, as a tool built at another path does, while any other
--- row moves it. A worker whose own root is "/tree" is the exception, as for a tool.
local function test_a_projection_written_at_another_path_keys_the_same(tmp: string)
  tree(tmp)
  assert(support.build_dir(tmp))
  local projection = support.build_dir(tmp) .. "/cosmic.db"
  local whole = stored(nil, nil)
  local meta: mut {string:string} = { boot_hash = "one", writer = "w", built_from = "/ci/one/checkout" }
  projection_at(projection, meta, "return 1")
  local before = key_of(tmp, whole)
  local bytes = assert(Fs.read(projection))
  meta["built_from"] = "/ci/another/place/entirely"
  projection_at(projection, meta, "return 1")
  assert(assert(Fs.read(projection)) ~= bytes, "the projection's bytes did not move")
  assert(key_of(tmp, whole) == before, "the path the projection was written at moved a store worker's key")
  meta["built_from"] = "/tree"
  projection_at(projection, meta, "return 1")
  assert(key_of(tmp, whole) ~= before, "a projection written at /tree left the key")
  meta["built_from"] = "/ci/another/place/entirely"
  projection_at(projection, meta, "return 2")
  assert(key_of(tmp, whole) ~= before, "a module's source left the key")
  meta["writer"] = "another writer"
  projection_at(projection, meta, "return 1")
  assert(key_of(tmp, whole) ~= before, "another row of the meta left the key")
end

--- A projection written again for an edit that moved nothing it holds but the rows that move with the whole tree --
--- `boot_hash`, and its signatures `projected` and `projected_code` -- keys the same, as a tool rebuilt so does
--- ([`internal.build.meta_keys`]).
local function test_a_projection_written_again_for_an_edit_it_does_not_hold_keys_the_same(tmp: string)
  tree(tmp)
  assert(support.build_dir(tmp))
  local projection = support.build_dir(tmp) .. "/cosmic.db"
  local whole = stored(nil, nil)
  local meta: mut {string:string} = { boot_hash = "one", projected = "one", projected_code = "one", writer = "w" }
  projection_at(projection, meta, "return 1")
  local before = key_of(tmp, whole)
  local bytes = assert(Fs.read(projection))
  meta["boot_hash"], meta["projected"], meta["projected_code"] = "two", "two", "two"
  projection_at(projection, meta, "return 1")
  assert(assert(Fs.read(projection)) ~= bytes, "the projection's bytes did not move")
  assert(key_of(tmp, whole) == before, "boot_hash and the projection's signatures moved a store worker's key")
  meta["writer"] = "another writer"
  projection_at(projection, meta, "return 1")
  assert(key_of(tmp, whole) ~= before, "another row of the meta left the key")
end

--- A checked run's key holds the file its worker is given at o/cosmic.db, where its module declares `store`:
--- a checked worker is given `cosmic.checked.db`, so a key that digested `cosmic.db` would describe bytes it
--- never reads.
local function test_a_store_modules_checked_key_holds_the_checked_projection(tmp: string)
  tree(tmp)
  assert(support.build_dir(tmp))
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.db", "ordinary one"))
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.checked.db", "checked one"))
  local ordinary = stored(nil, nil)
  local checked = stored("format", "cosmic.checked.db")
  local ordinary_before, checked_before = key_of(tmp, ordinary), key_of(tmp, checked)
  assert(ordinary_before ~= checked_before, "a checked key was an ordinary one")
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.db", "ordinary two"))
  assert(key_of(tmp, checked) == checked_before, "the ordinary projection moved a checked key")
  assert(key_of(tmp, ordinary) ~= ordinary_before, "the ordinary projection left an ordinary key")
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.checked.db", "checked two"))
  assert(key_of(tmp, checked) ~= checked_before, "the checked projection left a checked key")
end

--- The fields a checked run adds leave an ordinary run's key as it was, and a spec that names the tree's own
--- projection, `cosmic.db`, makes the same key: a moved ordinary key would run every ordinary suite again.
local function test_an_ordinary_key_is_unchanged_by_the_checked_fields(tmp: string)
  tree(tmp)
  assert(support.build_dir(tmp))
  assert(Fs.write(support.build_dir(tmp) .. "/cosmic.db", "projection"))
  local plain = key_of(tmp, stored(nil, nil))
  assert(plain == key_of(tmp, stored(nil, "cosmic.db")), "naming the tree's own projection moved the key")
  assert(plain ~= key_of(tmp, stored("format", nil)), "the checks part moved nothing")
  assert(plain == "d8b28381875fb036d8a849a1370a0606c623c1fedb1a156fbe2446f63fdc0485", "the ordinary key moved: " .. plain)
end

--- `key_part` hex-encodes both the path and `answer`; these literals
--- pin the encoding for the bytes most likely to break a lookup-table
--- rewrite of it: NUL, newline, DEL, and 0xff, plus a multibyte UTF-8
--- path, none of which are ASCII letters or digits.
local function test_key_part_matches_known_hex_for_edge_bytes()
  local edges = string.char(0x00, 0x0a, 0x7f, 0xff)
  assert(key_parts.key_part("s", edges, "") == "s 000a7fff ")
  assert(key_parts.key_part("o", "", edges) == "o  000a7fff")
  assert(key_parts.key_part("d", "caf\xc3\xa9", "x") == "d 636166c3a9 78")
end

--- A closure store is keyed by its bytes ([`declared_key.store_digest`]):
--- the same bytes at another path -- another address -- digest alike,
--- other bytes do not, and a store rewritten in place is read again.
local function test_a_store_is_digested_by_its_bytes(tmp: string)
  local digests = declared_key.digests(tmp)
  assert(Fs.write(tmp .. "/one.db", "rows"))
  assert(Fs.write(tmp .. "/two.db", "rows"))
  assert(Fs.write(tmp .. "/three.db", "other rows"))
  local one = declared_key.store_digest(digests, tmp .. "/one.db")
  assert(one == Hash.hex_sha256("rows"), one)
  assert(declared_key.store_digest(digests, tmp .. "/two.db") == one)
  assert(declared_key.store_digest(digests, tmp .. "/three.db") ~= one)
  assert(declared_key.store_digest(digests, tmp .. "/none.db") == "missing")
  assert(Fs.write(tmp .. "/one.db", "rewritten rows"))
  assert(declared_key.store_digest(digests, tmp .. "/one.db") == Hash.hex_sha256("rewritten rows"))
end

--- A file an earlier run kept a hash of, rewritten since, is read once
--- in a run however many keys hold it: the hash this run took stands
--- ahead of the earlier run's, which no longer matches what `lstat`
--- says. Only the reads move; each result is the file's hash either way.
local function test_a_file_rewritten_since_an_earlier_run_is_read_once(tmp: string)
  local path = tmp .. "/store.db"
  assert(Fs.write(path, "rows"))
  local digests = declared_key.digests(tmp, { { "store\0" .. path, "an earlier lstat",
    Hash.hex_sha256("earlier rows") } })
  for _ = 1, 3 do
    assert(declared_key.store_digest(digests, path) == Hash.hex_sha256("rows"))
  end
  assert(digests.read == 1, "read " .. tostring(digests.read) .. " times")
end

--- The rest of the host's identity (`host_split`) moves with everything
--- of it but its kernel: the kernel's release and Landlock ABI move the
--- identity and not the rest, its version neither, while the user, the sandbox's /proc and
--- what the host says of itself move both, and the processor's features
--- move neither. A gathering run takes the verdicts of a host of another
--- kernel by this (internal/build/shared_verdicts.tl's `hosts_like`).
local function test_the_rest_of_a_hosts_identity_leaves_out_its_kernel(tmp: string)
  local function write(name: string, text: string): string
    assert(Fs.write(tmp .. "/" .. name, text))
    return tmp .. "/" .. name
  end
  local release = write("release", "r1")
  local version = write("version", "v1")
  local status = write("status", "Name: x\nCapEff: 0\nUid: 1 1 1 1\n")
  local packages = write("packages", "p1")
  local os_release = write("os", "o1")
  local function split(cpu: {string}, host_id: string, own_proc: boolean, uid: integer): declared_key.Split
    return declared_key.host_split(declared_key.digests(tmp), {
      packages = { packages }, system = { os_release, release, version },
      cpu_features = cpu, machine = "x86_64", status = status,
      own_proc = own_proc, host_id = host_id, uid = uid,
    })
  end
  local function start(): declared_key.Split return split({ "aes", "pclmulqdq" }, "h1", true, 1) end
  local first = start()
  assert(first.identity == declared_key.host_identity(declared_key.digests(tmp), {
    packages = { packages }, system = { os_release, release, version },
    cpu_features = { "aes", "pclmulqdq" }, machine = "x86_64", status = status,
    own_proc = true, host_id = "h1", uid = 1,
  }), "host_identity is the split's identity")
  assert(first.rest ~= first.identity)
  assert(Fs.write(release, "r2"))
  local kernel = start()
  assert(kernel.identity ~= first.identity and kernel.rest == first.rest, "a kernel's release")
  assert(Fs.write(version, "v2"))
  assert(start().rest == first.rest, "a kernel's version")
  local abi = declared_key.host_split(declared_key.digests(tmp), {
    packages = { packages }, system = { os_release, release, version },
    cpu_features = { "aes", "pclmulqdq" }, machine = "x86_64", status = status,
    own_proc = true, landlock = 999, host_id = "h1", uid = 1,
  })
  assert(abi.identity ~= start().identity and abi.rest == first.rest, "a kernel's Landlock ABI")
  local features = split({ "aes", "ssse3" }, "h1", true, 1)
  assert(features.identity == start().identity and features.rest == first.rest, "a feature")
  assert(Fs.write(release, "r1"))
  assert(Fs.write(version, "v1"))
  assert(start().identity == first.identity, "put back")
  assert(split({ "aes", "pclmulqdq" }, "h2", true, 1).rest ~= first.rest, "what the host says of itself")
  assert(split({ "aes", "pclmulqdq" }, "h1", false, 1).rest ~= first.rest, "a /proc of the sandbox's own")
  assert(split({ "aes", "pclmulqdq" }, "h1", true, 2).rest ~= first.rest, "the user")
end

--- A verdict earned on a host of other processor features stands for a
--- test whose module does not declare `cpu_features`, and not for one
--- that does: the key holds the features a core chooses code by
--- ([`declared_key.host_cpu`]) in the second alone, and no feature a core
--- chooses no code by in either. The kernel moves both keys.
local function test_a_key_holds_the_processors_features_only_where_declared(tmp: string)
  tree(tmp)
  assert(Fs.write(tmp .. "/version", "v1"))
  local function host(cpu: {string}, release: string): declared_key.HostSources
    assert(Fs.write(tmp .. "/release-" .. release, release))
    return {
      packages = {}, system = { tmp .. "/os", tmp .. "/release-" .. release, tmp .. "/version" },
      sysname = "Linux", cpu_features = cpu, machine = "x86_64", status = tmp .. "/status",
      own_proc = true, host_id = "h", uid = 1,
    }
  end
  -- The key of the test of a host, as internal/build/test_key.tl's `declared_of` keys it.
  local function key(sources: declared_key.HostSources, declares: boolean): string
    local s = spec(nil, declared_key.host_identity(declared_key.digests(tmp), sources))
    if declares then
      s.cpu = declared_key.host_cpu(sources)
      s.effective.cpu_features = true
    end
    return key_of(tmp, s)
  end
  local here = host({ "aes", "sse4_1", "ssse3", "avx512er" }, "r1")
  -- Another processor: one dispatched feature fewer.
  local elsewhere = host({ "aes", "ssse3", "avx512er" }, "r1")
  assert(key(here, false) == key(elsewhere, false), "an undeclared test's key holds the processor")
  assert(key(here, true) ~= key(elsewhere, true), "a declared test's key lacks the processor")
  assert(key(here, true) ~= key(here, false))
  -- A feature no core chooses code by names no other processor.
  local lesser = host({ "aes", "sse4_1", "ssse3" }, "r1")
  assert(key(here, true) == key(lesser, true), "a feature no core reads split the verdicts")
  -- The kernel moves both.
  local newer = host({ "aes", "sse4_1", "ssse3", "avx512er" }, "r2")
  assert(key(here, false) ~= key(newer, false), "a kernel moved no undeclared key")
  assert(key(here, true) ~= key(newer, true), "a kernel moved no declared key")
  assert(declared_key.host_cpu(here) == declared_key.host_cpu(lesser))
  assert(declared_key.host_cpu(here) ~= declared_key.host_cpu(elsewhere))
end
