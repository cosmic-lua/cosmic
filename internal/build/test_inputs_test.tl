local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local test_inputs = require("internal.build.test_inputs")
local key_parts = require("internal.build.key_parts")
local type PolicyRules = require("internal.build.policy_rules")
local type declared_inputs = require("internal.build.inputs")
local type positions = require("internal.build.positions")

local type Module = positions.Module

--- A module of a small tree: its path, file, what it requires, and what
--- it declares.
local function module(path: string, file: string, requires: {string},
                      inputs?: PolicyRules.Declared): Module
  return { path = path, file = file, kind = "test", source = "", source_hash = "",
    requires = requires, tests = { "test_one", "test_two" }, inputs = inputs }
end

--- What [`declaring`] takes of a declaration: the fields a test names.
local record Fields
  reads?: mut {string}
  host?: mut {string}
  env?: mut {string}
  network?: mut {string}
  tool?: boolean
  lua?: boolean
  noexec?: boolean
  store?: boolean
  store_text?: boolean
  setid?: boolean
end

--- A declaration of what `fields` names, the rest left out.
local function declaring(fields: Fields): PolicyRules.Declared
  return { line = 1, reads = fields.reads or {}, host = fields.host or {},
    env = fields.env or {}, network = fields.network or {},
    tool = fields.tool == true, lua = fields.lua == true, nests = false,
    noexec = fields.noexec == true, store = fields.store == true,
    system = false, caches = {}, requires = {}, store_text = fields.store_text == true,
    setid = fields.setid == true }
end

--- A tree of four modules: a test requiring a helper, which requires a
--- module of its own and one only a declaration file covers, and a
--- module nothing requires. The helper runs fuzz properties when
--- `fuzzes` says so.
local function tree(inputs?: PolicyRules.Declared, fuzzes?: boolean): Module, mut {string:Module}
  local helper_requires = { "lib.deep", "lib.declared" }
  if fuzzes == true then helper_requires[#helper_requires + 1] = "cosmic.fuzz" end
  local helper = module("lib.helper", "lib/helper.tl", helper_requires)
  local deep = module("lib.deep", "lib/deep/init.tl", {})
  local other = module("lib.other", "lib/other.tl", {})
  local m = module("lib.thing_test", "lib/thing_test.tl", { "lib.helper", "cosmic.fs" }, inputs)
  return m, { [m.path] = m, [helper.path] = helper, [deep.path] = deep, [other.path] = other }
end

--- The tree's declaration files, by import path, as the build's
--- `inputs` view names them.
local staged: {string:string} = { ["lib.declared"] = "lib/declared.d.tl" }

--- An edge `type_only` names is no part of the closure: the module it
--- reaches, and what only it reaches, are left out, and one reached
--- another way stays. A test module's own requires are all followed.
local function test_a_type_only_edge_is_no_part_of_the_closure()
  local m, by_path = tree()
  local type_only = { ["lib.helper"] = { ["lib.deep"] = true, ["lib.declared"] = true } }
  assert(table.concat(test_inputs.modules(m, by_path, staged, type_only), " ") ==
      "lib.helper lib.thing_test")
  local files: mut {string} = {}
  for file in pairs(test_inputs.effective(m, by_path, staged, type_only).files) do
    files[#files + 1] = file
  end
  table.sort(files)
  assert(table.concat(files, " ") == "lib/helper.tl lib/thing_test.tl", table.concat(files, " "))
  local direct = module("lib.direct_test", "lib/direct_test.tl", { "lib.helper", "lib.deep" })
  by_path[direct.path] = direct
  assert(table.concat(test_inputs.modules(direct, by_path, staged, type_only), " ") ==
      "lib.deep lib.direct_test lib.helper")
  local lone = module("lib.lone_test", "lib/lone_test.tl", { "lib.helper" })
  by_path[lone.path] = lone
  local other = { ["lib.lone_test"] = { ["lib.helper"] = true } }
  assert(table.concat(test_inputs.modules(lone, by_path, staged, other), " ") ==
      "lib.lone_test")
end

--- A closure that holds a declaration holds the modules it requires (`declared_modules`), and what those require: the
--- checker types the declaration by them. One that does not hold it holds neither.
local function test_a_declaration_brings_the_modules_it_requires()
  local m, by_path = tree()
  local failure = module("lib.failure", "lib/failure.tl", { "lib.other" })
  by_path[failure.path] = failure
  local declared_modules = { ["lib.declared"] = { "lib.failure" } }
  assert(table.concat(test_inputs.modules(m, by_path, staged, nil, declared_modules), " ") ==
      "lib.declared lib.deep lib.failure lib.helper lib.other lib.thing_test",
    table.concat(test_inputs.modules(m, by_path, staged, nil, declared_modules), " "))
  local files: mut {string} = {}
  for file in pairs(test_inputs.effective(m, by_path, staged, nil, false, declared_modules).files) do
    files[#files + 1] = file
  end
  table.sort(files)
  assert(table.concat(files, " ") ==
      "lib/declared.d.tl lib/deep/init.tl lib/failure.tl lib/helper.tl lib/other.tl lib/thing_test.tl", table.concat(files, " "))
  local type_only = { ["lib.helper"] = { ["lib.declared"] = true } }
  assert(table.concat(test_inputs.modules(m, by_path, staged, type_only, declared_modules), " ") ==
      "lib.deep lib.helper lib.thing_test")
end

--- A test's default inputs are its module's import closure, as files --
--- a declaration file for a module only it covers included, and a
--- module the binary carries left out -- the pinned environment, and
--- nothing else of the tree, the host, the network or processes.
local function test_the_default_inputs_are_the_closure_and_the_pinned_environment()
  local m, by_path = tree()
  local effective = test_inputs.effective(m, by_path, staged)
  local files: mut {string} = {}
  for file in pairs(effective.files) do
    files[#files + 1] = file
  end
  table.sort(files)
  assert(table.concat(files, " ") ==
      "lib/declared.d.tl lib/deep/init.tl lib/helper.tl lib/thing_test.tl", table.concat(files, " "))
  assert(#effective.reads == 0 and #effective.host == 0)
  assert(effective.env.TMPDIR and effective.env.HOME and effective.env.FUZZ_SEED and effective.env["FUZZ_SECONDS"]) -- checked: map_field*3
  -- How a test of the sandbox itself confines what it starts.
  assert(effective.env.COSMIC_SANDBOX) -- checked: map_field
  assert(not effective.env.USER) -- checked: map_field
  assert(next(effective.network) == nil)
  assert(not effective.tool and not effective.store)
end

--- PATH is pinned for a run that is not sandboxed, as the runner has it.
--- A sandboxed worker has one only where its module declares it.
local function test_a_sandboxed_run_pins_no_path()
  local m, by_path = tree()
  assert(test_inputs.effective(m, by_path, staged).env["PATH"] == true)
  local sandboxed = test_inputs.effective(m, by_path, staged, nil, true)
  assert(sandboxed.env["PATH"] == nil and sandboxed.env["HOME"] == true)
  local declaring_path, declared_by_path = tree(declaring({ env = { "PATH" } }))
  assert(test_inputs.effective(declaring_path, declared_by_path, staged, nil, true).env["PATH"] == true)
end

--- The modules a worker lets a test `require` of the tree are the
--- closure's by name: the module itself, what it requires directly or
--- not, and one only a declaration covers, but neither a module
--- it never reaches nor one the binary carries.
local function test_the_closure_names_its_modules()
  local m, by_path = tree()
  assert(table.concat(test_inputs.modules(m, by_path, staged), " ") ==
      "lib.declared lib.deep lib.helper lib.thing_test")
end

--- A module's declaration adds to its defaults.
local function test_a_declaration_adds_to_the_defaults()
  local m, by_path = tree(declaring({ reads = { "data/" }, host = { "/etc/localtime" },
    env = { "FLAVOUR" }, network = { "127.0.0.1" }, tool = true, store = true }))
  local effective = test_inputs.effective(m, by_path, staged)
  assert(table.concat(effective.reads, " ") == "data/", table.concat(effective.reads, " "))
  assert(table.concat(effective.host, " ") == "/etc/localtime")
  assert(effective.env.FLAVOUR and effective.env.TMPDIR) -- checked: map_field*2
  assert(effective.network["127.0.0.1"] == true and next(effective.network, "127.0.0.1") == nil)
  assert(effective.tool and effective.store)
end

--- Every fuzz corpus is a default input of a test whose closure runs
--- properties, where [`cosmic.fuzz`] looks for one -- a property's name
--- may be computed -- and of no other test.
local function test_a_fuzz_tests_corpora_are_default_inputs(tmp: string)
  local m, by_path = tree(nil, true)
  local effective = test_inputs.effective(m, by_path, staged)
  local name = "Keep " .. string.rep("me", 1) .. "!"
  -- [`cosmic.fuzz`] names the directory it looks in, in its report of a
  -- failure.
  local ok, report = pcall(Fuzz.run, {
    name = name, dir = tmp, iters = 1,
    gen = function(_: Fuzz.Source): string return "x" end,
    check = function(_: string): boolean, string return false, "no" end,
  })
  local corpus = tostring(report):match("mkdir %-p (%S+) ")
  assert(not ok and corpus ~= nil, tostring(report))
  local reads = table.concat(effective.reads, " ")
  assert(reads == "testdata/fuzz/", reads)
  assert(test_inputs.plain(corpus):sub(1, #reads) == reads, corpus)
  local plain, plain_by_path = tree()
  assert(#test_inputs.effective(plain, plain_by_path, staged).reads == 0)
end

--- A `host` path a worker cannot be given fails its module's tests,
--- naming the declaration and why: a path that is the tree's, or holds it,
--- as written or where a link leads.
local function test_a_host_path_that_cannot_be_given_is_named()
  local function trouble(host: mut {string}): string
    local m, by_path = tree(declaring({ host = host }))
    local effective = test_inputs.effective(m, by_path, staged)
    test_inputs.resolve(effective, { "/fixture/tree", "/real/tree" })
    return assert(effective.unresolved)
  end
  local said = "Test.policy grant of the host path "
  local record Want
    host: string
    says: string
  end
  local wants: {Want} = {
    { host = "/fixture/tree/x", says = said .. '"/fixture/tree/x": /fixture/tree/x is the tree\'s' },
    { host = "/fixture/tree", says = said .. '"/fixture/tree": /fixture/tree is the tree\'s' },
    { host = "/real/tree/sub/f", says = "/real/tree/sub/f is the tree's" },
    { host = "/fixture", says = "/fixture holds the tree" },
    { host = "/", says = "/ holds the tree" },
  }
  for _, want in ipairs(wants) do
    local why = trouble({ "/fixture/written", want.host })
    assert(why:find(want.says, 1, true), want.host .. ": " .. why)
  end
  assert(trouble({ "/fixture/written", "/fixture/product/f", "/proc" }) == "")
end

--- A `host` path that is a directory where the host has it fails its
--- module's tests, naming the declaration: a key holds a host path by
--- what the file holds, and none walks a directory. A path that is not there is given, as a file
--- of another platform's is (/proc, which no key could hold by what it
--- holds: internal/build/declared_key_test.tl, which declares it).
local function test_a_host_directory_is_refused_but_proc(tmp: string)
  local dir = assert(Fs.absolute(tmp)) .. "/dir"
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/f", "f"))
  local function trouble(host: mut {string}): string
    local m, by_path = tree(declaring({ host = host }))
    local effective = test_inputs.effective(m, by_path, staged)
    test_inputs.resolve(effective, { "/fixture/tree" })
    return assert(effective.unresolved)
  end
  local said = trouble({ dir .. "/f", dir })
  assert(said == string.format("Test.policy grant of the host path %q: %s is a directory; " ..
      "a grant of the host names files, or /proc: grant the files the tests read", dir, dir), said)
  assert(trouble({ dir .. "/f", dir .. "/missing" }) == "")
end

--- A path as a declaration spells it.
local function test_a_path_is_spelled_plainly()
  assert(test_inputs.plain("./not/there/") == "not/there")
  assert(test_inputs.plain("not/../gone/./x") == "gone/x")
  assert(test_inputs.plain("a/..") == ".")
  assert(test_inputs.plain("../up") == "../up")
  assert(test_inputs.plain("//etc//x/") == "/etc/x")
  assert(test_inputs.plain("/../top") == "/top")
end

--- A declaration's canonical text is one for each declaration: what the
--- build reads and what a policy stands for agree on a flag `false` and
--- none, an empty list and none; the literal's order and its duplicates
--- are kept; and a value is quoted, so no two declarations share a text.
local function test_canonical_text_names_one_declaration()
  local function of(needs: declared_inputs.Needs?): string
    return test_inputs.canonical(test_inputs.as_declared(needs))
  end
  assert(test_inputs.canonical(nil) == "" and of(nil) == "")
  assert(of({}) == "" and of({ reads = {}, tool = false, network = {} }) == "")
  assert(of({ network = { "127.0.0.1" } }) ==
      test_inputs.canonical(declaring({ network = { "127.0.0.1" } })))
  assert(of({ reads = { "a", "b" } }) ~= of({ reads = { "b", "a" } }))
  assert(of({ reads = { "a", "a" } }) ~= of({ reads = { "a" } }))
  assert(of({ reads = { "a\nreads \"b\"" } }) ~= of({ reads = { "a", "b" } }))
  assert(of({ reads = { "a b" } }) ~= of({ reads = { "a", "b" } }))
  assert(of({ env = { "A" } }) ~= of({ host = { "A" } }))
  assert(of({ reads = { "x" }, tool = true, store = true }) ==
      'reads "x"\ntool true\nstore true', of({ reads = { "x" }, tool = true, store = true }))
  assert(of({ tool = true }) == test_inputs.canonical(declaring({ tool = true })))
  assert(of({ lua = true }) == "lua true" and
      of({ lua = true }) == test_inputs.canonical(declaring({ lua = true })))
end

--- A module that declares `lua` holds in its closure each module of the
--- tree `cosmic -e` loads (`lua_loads`), as its files and by name, so
--- its key holds them and every process it starts may load them -- but
--- not what one of them requires only inside a function, as dispatch
--- requires each verb's modules: an edit to those runs its tests no more
--- than an edit to any module outside its closure does.
local function test_a_lua_closure_holds_what_e_loads_and_no_more()
  local m, by_path = tree(declaring({ lua = true }))
  for _, name in ipairs(test_inputs.lua_loads) do
    by_path[name] = module(name, name:gsub("%.", "/") .. ".tl",
      if name == "cmd.cosmic.dispatch" then { "internal.build.importer", "internal.build.exit_status" } else {} end)
  end
  by_path["internal.build.importer"] = module("internal.build.importer", "internal/build/importer.tl", {})
  local names = test_inputs.modules(m, by_path, staged)
  local held: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    held[name] = true
  end
  for _, name in ipairs(test_inputs.lua_loads) do
    assert(held[name] == true, name)
  end
  assert(held["internal.build.importer"] ~= true, "what dispatch requires lazily is out")
  assert(held["lib.helper"] == true and held["lib.deep"] == true, "the module's own closure is in")
  local effective = test_inputs.effective(m, by_path, staged)
  assert(effective.lua == true and effective.files["cmd/cosmic/dispatch.tl"] == true)
  assert(effective.files["internal/build/importer.tl"] ~= true)
  -- Without it, none of them.
  local plain, plain_by_path = tree()
  for name, one in pairs(by_path) do
    plain_by_path[name] = plain_by_path[name] or one
  end
  local without = table.concat(test_inputs.modules(plain, plain_by_path, staged), " ")
  assert(not without:find("cmd.cosmic.dispatch", 1, true), without)
end

--- A module that declares `lua` holds what the checker `-e` runs loads (`standalone_loads`), as one that requires
--- internal.build.standalone does, through what that requires: an edit to the checker runs its tests, and its children may
--- load it. One that does not declare `lua` and does not require internal.build.standalone holds none of them.
local function test_a_lua_closure_holds_what_the_checker_loads()
  local function names_of(declared: PolicyRules.Declared, standalone: boolean): {string:boolean}, test_inputs.Effective
    local m, by_path = tree(declared)
    for _, list in ipairs({ test_inputs.lua_loads, test_inputs.standalone_loads }) do
      for _, name in ipairs(list) do
        by_path[name] = module(name, name:gsub("%.", "/") .. ".tl", {})
      end
    end
    local needed: mut {string} = {}
    for _, name in ipairs(test_inputs.standalone_loads) do
      if name ~= "internal.build.standalone" then needed[#needed + 1] = name end
    end
    assert(by_path["internal.build.standalone"]).requires = needed
    if standalone then
      local requires: mut {string} = {}
      for _, name in ipairs(m.requires) do
        requires[#requires + 1] = name
      end
      requires[#requires + 1] = "internal.build.standalone"
      m.requires = requires
    end
    local held: mut {string:boolean} = {}
    for _, name in ipairs(test_inputs.modules(m, by_path, staged)) do
      held[name] = true
    end
    return held, test_inputs.effective(m, by_path, staged)
  end
  local chunk, chunk_effective = names_of(declaring({ lua = true }), false)
  local both, both_effective = names_of(declaring({ lua = true }), true)
  for _, name in ipairs(test_inputs.lua_loads) do
    assert(chunk[name] == true and both[name] == true, name)
  end
  for _, name in ipairs(test_inputs.standalone_loads) do
    assert(chunk[name] == true and both[name] == true, name)
  end
  assert(chunk_effective.files["internal/build/standalone.tl"] == true and both_effective.files["internal/build/standalone.tl"] == true)
  local plain, plain_effective = names_of(declaring({}), false)
  for _, name in ipairs(test_inputs.standalone_loads) do
    assert(plain[name] == nil, name .. " is held by a module that declares no lua")
  end
  assert(plain_effective.files["internal/build/standalone.tl"] == nil)
  -- No module is on both ways' lists: each is held by the narrowest.
  local on_e: mut {string:boolean} = {}
  for _, name in ipairs(test_inputs.lua_loads) do
    on_e[name] = true
  end
  for _, name in ipairs(test_inputs.standalone_loads) do
    assert(on_e[name] == nil, name)
  end
end

--- What `lua` adds to a closure is no reader of the compiler's identity
--- (`compiler_sought`): cmd.cosmic.dispatch reaches it only through
--- internal.build.run_stamp ([`run_stamp.own_tool`]), so an edit to the compiler
--- runs a module that declares `lua` no more; a reader of its own
--- closure, internal.build.run_stamp, still keys it, whether it declares `lua` or not.
local function test_what_lua_adds_reads_no_compiler()
  local closure = { "lib.thing_test" }
  for _, name in ipairs(test_inputs.lua_loads) do
    closure[#closure + 1] = name
  end
  for _, name in ipairs(test_inputs.standalone_loads) do
    closure[#closure + 1] = name
  end
  assert(not key_parts.reads_compiler(test_inputs.compiler_sought(closure, true)))
  assert(not key_parts.reads_compiler(test_inputs.compiler_sought(closure, false)))
  closure[#closure + 1] = "internal.build.run_stamp"
  assert(key_parts.reads_compiler(test_inputs.compiler_sought(closure, true)))
  assert(key_parts.reads_compiler(test_inputs.compiler_sought(closure, false)))
end

--- A test that reads its store's text holds the tree's public guides, which no module requires, and their files;
--- a guide under `doc/guides/internal/` is not one, and a test that declares no `store_text` holds none.
local function test_a_store_text_test_holds_the_public_guides()
  local function with_guides(inputs?: PolicyRules.Declared): (Module, {string:Module})
    local m, by_path = tree(inputs)
    by_path["doc.guides.pairing"] = module("doc.guides.pairing", "doc/guides/pairing.md", { "cosmic.fs" })
    by_path["doc.guides.internal.notes"] = module("doc.guides.internal.notes", "doc/guides/internal/notes.md", {})
    return m, by_path
  end
  local m, by_path = with_guides(declaring({ store_text = true }))
  assert(table.concat(test_inputs.modules(m, by_path, staged), " ") ==
      "doc.guides.pairing lib.declared lib.deep lib.helper lib.thing_test")
  assert(test_inputs.effective(m, by_path, staged).files["doc/guides/pairing.md"] == true)
  local plain, plain_by_path = with_guides()
  assert(table.concat(test_inputs.modules(plain, plain_by_path, staged), " ") ==
      "lib.declared lib.deep lib.helper lib.thing_test")
end

local function test_noexec_is_requested_but_not_granted_by_a_declaration()
  local m, by_path = tree(declaring({ noexec = true }))
  local effective = test_inputs.effective(m, by_path, staged)
  assert(effective.noexec == true and effective.noexec_ready ~= true)
  assert(test_inputs.canonical(m.inputs) == "noexec true")
  assert(test_inputs.canonical(test_inputs.as_declared({ noexec = true })) == "noexec true")
  assert(test_inputs.canonical(test_inputs.as_declared({ noexec = false })) == "")
end

--- A test the run gives the pure store is given, and its key holds, the
--- source file of its own module and the declarations it requires, not
--- the source files of the modules it imports: a comment in one of them
--- moves none of it. `store` and `store_text` each keep the closure's
--- files, as does a run that holds no pure store.
local function test_a_pure_test_is_given_only_its_own_source_file()
  local function files_of(inputs?: PolicyRules.Declared, pure?: boolean): string
    local m, by_path = tree(inputs)
    local effective = test_inputs.effective(m, by_path, staged, nil, pure)
    local files: mut {string} = {}
    for file in pairs(effective.files) do
      files[#files + 1] = file
    end
    table.sort(files)
    return table.concat(files, " ")
  end
  assert(files_of(nil, true) == "lib/declared.d.tl lib/thing_test.tl", files_of(nil, true))
  local all = "lib/declared.d.tl lib/deep/init.tl lib/helper.tl lib/thing_test.tl"
  assert(files_of(nil, false) == all and files_of(nil) == all)
  assert(files_of(declaring({ store_text = true }), true) == all)
  assert(files_of(declaring({ store = true }), true) == all)
  assert(files_of(declaring({ lua = true }), true):find("lib/helper.tl", 1, true) ~= nil, "lua is pure")
  assert(files_of(declaring({ tool = true }), true):find("lib/helper.tl", 1, true) ~= nil, "tool is pure")
  -- Its closure's names are the same, pure or not: what it may `require`.
  local m, by_path = tree()
  assert(table.concat(test_inputs.modules(m, by_path, staged), " ") ==
      "lib.declared lib.deep lib.helper lib.thing_test")
end

--- A test whose closure holds a module that declares it reads any text (requires [`internal.build.reads.all`]) is given the full
--- store, as one that declares `store_text` is: the test says nothing, and its imports say what they read. A module that
--- declares a narrower read leaves the test pure.
local function test_a_module_declaring_it_reads_all_text_makes_its_importers_not_pure()
  local function pure_with(marker: string): boolean
    local m, by_path = tree()
    local reader = module("lib.reader", "lib/reader.tl", { marker })
    by_path[reader.path] = reader
    by_path[marker] = module(marker, "internal/build/reads/x.tl", {})
    local helper = assert(by_path["lib.helper"])
    helper.requires = { "lib.deep", "lib.declared", "lib.reader" }
    return test_inputs.effective(m, by_path, staged, nil, true).pure == true
  end
  assert(pure_with("internal.build.reads.all") == false, "a reader of all text is given the full store")
  assert(pure_with("internal.build.reads.pipeline") == true, "a reader of a walk is given the pure store")
  assert(pure_with("internal.build.reads.declarations") == true)
  local plain, plain_by_path = tree()
  assert(test_inputs.effective(plain, plain_by_path, staged, nil, true).pure == true)
end

--- A test that is not pure is given its closure's store without the text-derived rows (`bare`) unless it declares
--- `store` or `store_text`, or its closure reads all text; a run that is not sandboxed gives the full store.
local function test_a_test_that_starts_the_program_is_given_its_store_without_text()
  local function bare_of(declared: PolicyRules.Declared?, sandboxed: boolean, marker?: string): boolean
    local m, by_path = tree(declared)
    if marker ~= nil then
      local reader = module("lib.reader", "lib/reader.tl", { marker })
      by_path[reader.path] = reader
      by_path[marker] = module(marker, "internal/build/reads/x.tl", {})
      assert(by_path["lib.helper"]).requires = { "lib.deep", "lib.declared", "lib.reader" }
    end
    return test_inputs.effective(m, by_path, staged, nil, sandboxed).bare == true
  end
  assert(bare_of(declaring({ tool = true }), true), "a tool test is given the text")
  assert(bare_of(declaring({ lua = true }), true), "a lua test is given the text")
  assert(not bare_of(nil, true), "a pure test is bare")
  assert(not bare_of(declaring({ tool = true, store_text = true }), true), "store_text is withheld the text")
  assert(not bare_of(declaring({ store = true }), true), "store is withheld the text")
  assert(not bare_of(declaring({ tool = true }), false), "a run that is not sandboxed withholds the text")
  assert(not bare_of(declaring({ tool = true }), true, "internal.build.reads.all"), "a reader of all text is withheld it")
end

--- `store_text` is a part of a declaration's canonical text, so a test
--- that declares it is keyed apart from one that does not.
local function test_store_text_is_part_of_the_canonical_text()
  local function of(needs: declared_inputs.Needs?): string
    return test_inputs.canonical(test_inputs.as_declared(needs))
  end
  assert(of({ store_text = true }) == "store_text true", of({ store_text = true }))
  assert(of({ store_text = false }) == "")
  assert(of({ store_text = true }) == test_inputs.canonical(declaring({ store_text = true })))
  assert(of({ store_text = true }) ~= of({ store = true }))
end

--- `setid` is a part of the canonical text too, and of what a worker of a
--- module that declares it is: a promise its filter holds.
local function test_setid_is_part_of_the_canonical_text_and_the_effective()
  local function of(needs: declared_inputs.Needs?): string
    return test_inputs.canonical(test_inputs.as_declared(needs))
  end
  assert(of({ setid = true }) == "setid true", of({ setid = true }))
  assert(of({ setid = false }) == "")
  assert(of({ setid = true }) == test_inputs.canonical(declaring({ setid = true })))
  local m, by_path = tree(declaring({ setid = true }))
  assert(test_inputs.effective(m, by_path, {}).setid == true)
  local plain, plain_by_path = tree(declaring({}))
  assert(test_inputs.effective(plain, plain_by_path, {}).setid == false)
end
