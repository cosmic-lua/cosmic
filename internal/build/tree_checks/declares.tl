--- Tree checks for module declarations: every quieted method is declared by a module, restricted members are used
--- only by allowed files, and every declaration's requires are declared.

local closure_store = require("internal.build.closure_store")
local ContractRules = require("lang.contract_rules")
local LibraryNames = require("internal.cosmic.library_names")
local _ = require("internal.build.reads.all")
local type build_schema = require("internal.build.schema")
local type Build = build_schema.Build

local record tree_declares
end

--- Returns each `<module> <symbol>` entry in `names` (defaulting to `quiet_entries` in [`lang.contract_rules`]) that
--- no module in `db` declares.
function tree_declares.quieted(db: Build, names?: {string}): {string}
  local out: mut {string} = {}
  for _, name in ipairs(names or ContractRules.quieted_names()) do
    local module, symbol = name:match("^(%S+) (%S+)$")
    local rows, trouble = db:rows(
      "SELECT 1 FROM docs WHERE module = ?1 AND symbol = ?2 LIMIT 1",
      { { text = module or "" }, { text = symbol or "" } })
    if rows == nil then
      return { "reading the docs: " .. tostring(trouble) }
    end
    if #rows == 0 then
      out[#out + 1] = name .. " is quieted in lang/contract_rules.tl, but no module " ..
        "declares it; remove it"
    end
  end
  return out
end

--- A member only some files may refer to.
local record Restriction
  --- The files, by path, that may use it.
  files: {string}
  --- What a file outside them does instead.
  why: string
end

--- Members restricted to specific files, keyed by `<module> <member>`. A test that checks whether this platform has a
--- sandbox instead of declaring `requires` or ending with [`Test.skip`] would branch on what it was written to test,
--- and pass without checking anything if the branch goes the other way.
local restricted: {string: Restriction} = {
  ["cosmic.test passed_unchecked"] = {
    files = { "cosmic/fuzz.tl" },
    why = "only the fuzz runner may say a pass did not check on purpose: a test that " ..
      "cannot check what it is about skips or declares `requires`, and one that checks " ..
      "asserts",
  },
  ["internal.build.confine sandbox_platform"] = {
    files = { "internal/build/confine.tl", "internal/build/host_requires.tl",
      "internal/build/test_sandbox_probe.tl" },
    why = "only the probe of what the host has asks it: a test declares `requires` " ..
      "(internal/build/host_names.tl) or, where no name stands for what it needs, ends itself " ..
      "with `Test.skip(reason)`",
  },
}

--- Returns each use in `db` of a member in `rules` (defaulting to [`restricted`]) from a file not listed in its rule,
--- formatted as `<file>:<line>: <module> <member> ...`. By default, also includes each module that requires a
--- restricted module ([`tree_declares.requirers`]).
function tree_declares.restricted(db: Build, rules?: {string: Restriction}): {string}
  local out: mut {string} = {}
  local names: mut {string} = {}
  for name in pairs(rules or restricted) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local rule = assert((rules or restricted)[name], "a name listed is one of the rules")
    local module, symbol = name:match("^(%S+) (%S+)$")
    local rows, trouble = db:rows(
      "SELECT from_file, line FROM uses WHERE module = ?1 AND symbol = ?2 " ..
        "ORDER BY from_file, line",
      { { text = module or "" }, { text = symbol or "" } })
    if rows == nil then
      return { "reading the uses: " .. tostring(trouble) }
    end
    local allowed_here: mut {string: boolean} = {}
    for _, file in ipairs(rule.files) do
      allowed_here[file] = true
    end
    for _, row in ipairs(rows) do
      if allowed_here[row:text(1)] ~= true then
        out[#out + 1] = row:text(1) .. ":" .. tostring(row:integer(2)) .. ": " .. name .. " is used outside " ..
          table.concat(rule.files, ", ") .. ": " .. rule.why
      end
    end
  end
  if rules == nil then
    for _, line in ipairs(tree_declares.requirers(db)) do
      out[#out + 1] = line
    end
  end
  return out
end

--- Modules restricted to specific requirers, keyed by module name. Loading a module by a runtime name creates no
--- build edge, so a module that holds the loader can load code that no key, closure, or carried program includes. The
--- restriction is on who may require the module, not who calls it, so an alias of it in another module has no effect.
local requirers: {string: Restriction} = {
  ["internal.build.load_module"] = {
    files = { "cmd.cosmic.dispatch", "internal.build.test_worker", "internal.build.load_module_test" },
    why = "only the tool's entry and the test worker load a module by a name they get at run " ..
      "time, which is no edge of the build: any other module requires what it needs by a " ..
      "literal name, `require(\"cosmic.fs\")`, or picks from a table of such requires",
  },
  ["internal.cosmic.compiled"] = {
    files = { "internal.build.lua_tail", "cmd.cosmic.sandbox", "internal.build.repl", "internal.build.standalone", "internal.build.test_worker", "internal.build.fact_hook_test",
      "core.body_on_demand_checked_test", "core.body_on_demand_test", "core.class_form_test", "core.surface_test", "lang.check_programs", "lang.codegen_test", "internal.build.lua_tail_test", "internal.build.pipeline_test", "internal.cosmic.own_require",
      "cosmic.coverage_test", "internal.build.load_module", "internal.build.child_policy_database_fixture", "internal.build.coverage.syntax_lines_test",
      "test.coverage_cache_test", "test.coverage_name_test" },
    why = "only the modules that load the Lua the compiler wrote read the class forms of patch/lua/, whose `@v` " ..
      "returns a metatable whatever `__metatable` says, and only those that check bytecode the tree dumped load it " ..
      "(`load_binary`), which Lua does not check, and only those that run a program call it from C: any other module loads " ..
      "text with `load`, which refuses both",
  },
  ["internal.cosmic.globals"] = {
    files = { "cosmic.fuzz", "internal.build.load_module",
      "cmd.cosmic.sandbox", "internal.build.link_resolve", "internal.build.repl", "internal.build.sealed_worker_test", "internal.build.standalone",
      "internal.build.test_closure_diagnostic_test", "internal.build.test_closure_test", "internal.build.test_worker_test", "core.load_env_test", "core.surface_test",
      "cosmic.coverage_test", "cosmic.flags_test", "internal.cosmic.own_require", "lang.stdlib_test", "test.coverage_cache_test" },
    why = "only the modules that run a program or a hook as a chunk of Lua text take the globals whole, as its " ..
      "environment: it holds `require`, which lets a chunk load modules the build does not see; any other module " ..
      "passes the chunk the few names it needs. The links read them for the names Lua has",
  },
}

--- Returns each module in `db` (from `decl_imports`, which also includes core module names) that requires a module in
--- `rules` (defaulting to [`requirers`]) without being listed in that rule, formatted as
--- `<module>: requires <name>, which only <modules> may require: <why>`.
function tree_declares.requirers(db: Build, rules?: {string: Restriction}): {string}
  local out: mut {string} = {}
  for name, rule in pairs(rules or requirers) do
    local rows, trouble = db:rows(
      "SELECT path FROM decl_imports WHERE requires = ?1 ORDER BY path", { { text = name } })
    if rows == nil then
      return { "reading the imports: " .. tostring(trouble) }
    end
    local allowed_here: mut {string: boolean} = {}
    for _, module in ipairs(rule.files) do
      allowed_here[module] = true
    end
    for _, row in ipairs(rows) do
      if allowed_here[row:text(1)] ~= true then
        out[#out + 1] = row:text(1) .. ": requires " .. name .. ", which only " .. table.concat(rule.files, ", ") ..
          " may require: " .. rule.why
      end
    end
  end
  table.sort(out)
  return out
end

--- Returns each standard library module that a program can load and that requires a module in `db` outside the
--- library (including for its types), formatted as `<module>: requires <name>: <why>`. The tool holds both, so a test
--- of the module passes, but a program that `cosmic build` writes carries only the library and its checker
--- ([`LibraryNames.carried`]). Such a program cannot load the module, and checking it cannot find the types.
function tree_declares.library(db: Build): {string}
  local rows, trouble = db:rows(
    "WITH RECURSIVE reached(path) AS (SELECT path FROM public_modules " ..
      "UNION SELECT i.requires FROM imports i JOIN reached r ON i.path = r.path) " ..
      "SELECT i.path, i.requires FROM imports i WHERE i.path IN (SELECT path FROM reached) AND " ..
      LibraryNames.carried("i.path") .. " AND NOT " .. LibraryNames.carried("i.requires") ..
      " AND i.requires IN (SELECT path FROM modules) ORDER BY i.path, i.requires")
  if rows == nil then
    return { "reading the imports: " .. tostring(trouble) }
  end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row:text(1) .. ": requires " .. row:text(2) .. ", which no program that `cosmic build` writes holds: " ..
      "a module of the standard library requires only `cosmic.*`, `internal.cosmic.*` and `lang.*`, so move what it needs there"
  end
  return out
end

--- Returns each declaration in `db` that requires a name not covered by any declaration or module in `db`, as
--- `<declaration> requires <name>`. A closure store follows a declaration's requires among declarations
--- ([`internal.build.closure_store`]'s `declared`). A test closure that holds a declaration holds the modules it
--- requires ([`internal.build.test_inputs`]'s `declared_modules`). A name covered by neither would be neither carried
--- nor in the store's address.
function tree_declares.declarations(db: Build): {string}
  local rows, trouble = db:rows(
    "SELECT path, CAST(inflate(source) AS TEXT) FROM decls ORDER BY path")
  if rows == nil then
    return { "reading the declarations: " .. tostring(trouble) }
  end
  local covered: mut {string:boolean} = {}
  for _, row in ipairs(rows) do
    covered[row:text(1)] = true
  end
  local modules, modules_trouble = db:rows("SELECT path FROM modules WHERE kind NOT IN ('test', 'example')")
  if modules == nil then
    return { "reading the modules: " .. tostring(modules_trouble) }
  end
  for _, row in ipairs(modules) do
    covered[row:text(1)] = true
  end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    for _, name in ipairs(closure_store.required_by(row:text(2))) do
      if covered[name] ~= true then
        out[#out + 1] = row:text(1) .. " requires " .. name .. ", which is no declaration or module of the tree: " ..
          "a test closure carries a declaration's requires only where the tree has them " ..
          "(internal/build/test_inputs.tl's `declared_modules`), so require a declaration or module of the tree"
      end
    end
  end
  return out
end

return tree_declares
