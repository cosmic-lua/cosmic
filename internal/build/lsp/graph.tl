--- Checks a document's `require` targets in `cosmic lsp` ([`internal.build.lsp.check`]) against the modules listed in
--- the working database ([`source.View`]). It reports a `require` of a module private to another directory, a
--- `require` of `internal/build/` or a test in cosmic's own tree ([`positions.check`]), and an import cycle through
--- the document ([`plans.ordered`]). Each runs the build's own check, keeps the build's wording, and is placed at the
--- document's `require`.
---
--- The document uses the requires from its editor text, other open documents use those from their last check, and all
--- other modules use the stage's `requires` rows.

local AnalysisSchema = require("lang.analysis_schema")
local Store = require("cosmic.store")
local plans = require("internal.build.plans")
local plan = require("internal.build.lsp.plan")
local positions = require("lang.positions")
local source = require("internal.build.lsp.source")
local library_record = require("lang.library_record")
local type build_module = require("internal.build.module")

local record graph
end

local type Module = build_module.Plan
local type Require = plan.Site
local type Refusal = plan.Refusal

--- Returns a module record for `path`, `file`, `kind`, and `requires`, in the form the build's checks expect.
local function module_of(path: string, file: string, kind: string, requires: {string}): Module
  return { path = path, file = file, kind = kind, source = "", source_hash = "",
    requires = requires, tests = {}, inputs = nil }
end

--- The modules whose positions and order a build checks: every module listed in the database except declarations
--- (which the build's `collect` omits), each with no requires, built once per stage.
local record Held
  mut files: {string:source.Module}?
  mut modules: {Module}
end

local held: Held = { files = nil, modules = {} }

local function listed(src: source.View): {Module}
  if held.files == src.files then return held.modules end
  local out: mut {Module} = {}
  for file, m in pairs(src.files) do
    if not AnalysisSchema.is_declaration(m.kind) and m.kind ~= "vendor" then
      out[#out + 1] = module_of(m.path, file, m.kind, {})
    end
  end
  table.sort(out, function(a: Module, b: Module): boolean return a.file < b.file end)
  held.files, held.modules = src.files, out
  return out
end

--- Returns `modules` with source text populated only for the modules listed in `names`, which is all that can declare
--- them open to every importer (`--- @public`). Other modules keep empty text, because reading text fetches from the
--- database.
local function telling(src: source.View, modules: {Module}, names: {string}, open: source.Open): {Module}
  local named: mut {string:boolean} = {}
  for _, name in ipairs(names) do
    named[name] = true
  end
  local out: mut {Module} = {}
  for _, m in ipairs(modules) do
    if named[m.path] == true then
      out[#out + 1] = { path = m.path, file = m.file, kind = m.kind, source = source.text_of(src, m.file, open) or "",
        source_hash = "", requires = m.requires, tests = {}, inputs = nil }
    else
      out[#out + 1] = m
    end
  end
  return out
end

--- Returns true if the running binary carries a row for module `name`, as a build checks for `internal.cosmic.*`
--- modules ([`positions.check`]).
local function carried(name: string): boolean
  local bytecode, _ = Store.bytecode(name)
  return bytecode ~= nil
end

--- Cached library record read from the binary by [`library_of`]; `read` is true once it has been loaded.
local record Binary
  mut read: boolean
  mut library: positions.Library?
end

local binary: Binary = { read = false, library = nil }

--- Returns the library's module record from the running binary, read once, as a build checks for modules a project
--- requires ([`positions.check`]). Returns nil for cosmic's own tree (`own`), which is not subject to it.
local function library_of(own: boolean): positions.Library?
  if own then return nil end
  if not binary.read then
    binary.library = library_record.read()
    binary.read = true
  end
  return binary.library
end

--- Returns the refusal `said` placed at `at`.
local function placed(said: string, at: Require): Refusal
  return { line = at.line, column = at.column, message = plan.refusal_of(said).message }
end

--- Returns each module's required modules by import path: `subject` uses its `requires`, open documents use their
--- last check's requires (`opened`, by file), and all other modules use the stage's.
local function edges_of(src: source.View, subject: Module, opened: {string:{string}}): {string:{string}}
  local out: mut {string:{string}} = {}
  for file, m in pairs(src.files) do
    if not AnalysisSchema.is_declaration(m.kind) and m.kind ~= "vendor" then
      out[m.path] = opened[file] or src.requires[m.source_hash] or {}
    end
  end
  out[subject.path] = subject.requires
  return out
end

--- Returns every module that reaches `target` through `edges`, including `target` if it reaches itself.
local function reaching(edges: {string:{string}}, target: string): {string:boolean}
  local into: mut {string:mut {string}} = {}
  for from, names in pairs(edges) do
    for _, name in ipairs(names) do
      local list = into[name] or {}
      into[name] = list
      list[#list + 1] = from
    end
  end
  local seen: mut {string:boolean} = {}
  local stack: mut {string} = { target }
  while #stack > 0 do
    local at = assert(table.remove(stack), "the stack is not empty")
    for _, from in ipairs(into[at] or {}) do
      if seen[from] == nil then
        seen[from] = true
        stack[#stack + 1] = from
      end
    end
  end
  return seen
end

--- Returns the import cycle through `subject`, placed at the first entry in `requires` that closes it, or nil if
--- there is no cycle. The wording matches the build regardless of which document is checked, using the build's
--- [`plans.ordered`] over all modules in import-path order ([`plans.collect`]).
local function cycle(src: source.View, subject: Module, requires: {Require},
                     opened: {string:{string}}): Refusal?
  local edges = edges_of(src, subject, opened)
  local back = reaching(edges, subject.path)
  for _, at in ipairs(requires) do
    if back[at.name] == true then
      local names: mut {string} = {}
      for name in pairs(edges) do
        names[#names + 1] = name
      end
      table.sort(names)
      local members: mut {Module} = {}
      for _, name in ipairs(names) do
        local named = edges[name]
        if named ~= nil then members[#members + 1] = module_of(name, name, "module", named) end
      end
      local _, why = plans.ordered(members)
      return placed(why, at)
    end
  end
  return nil
end

--- Returns the open documents, by file, that directly or transitively require the module for `file`, or an empty list
--- if the stage lists no module for `file`. `opened` maps each open document file to the modules it required at its
--- last check; all other modules use the stage's requires.
function graph.dependents(src: source.View, file: string, opened: {string:{string}}): {string}
  local subject = src.files[file]
  if subject == nil then return {} end
  local target = subject.path
  local back = reaching(edges_of(src, module_of(target, file, subject.kind,
    opened[file] or src.requires[subject.source_hash] or {}), opened), target)
  local out: mut {string} = {}
  for other, requires in pairs(opened) do
    local found = src.files[other]
    local reaches = found ~= nil and found.path ~= target and back[found.path] == true
    if found == nil then
      for _, name in ipairs(requires) do
        if name == target or back[name] == true then reaches = true end
      end
    end
    if reaches then out[#out + 1] = other end
  end
  table.sort(out)
  return out
end

--- Returns suggestions for a `require` of `name` in `file` that names no module, each formatted as "`b.m` (b/m.tl)".
--- Includes the modules listed by the stage that end in `.name` and that `file` may require under the build's
--- `require` rules ([`positions.permits`]). `open` gives the open documents.
function graph.meant(src: source.View, file: string, name: string, open: source.Open): {string}
  local modules = listed(src)
  local mine = src.files[file]
  local kind = "module"
  if mine ~= nil then
    kind = mine.kind
  end
  local standing = source.standing(src)
  local library = library_of(standing.own)
  local tail = "." .. name
  local found: mut {Module} = {}
  for _, m in ipairs(modules) do
    if m.file ~= file and #m.path > #tail and m.path:sub(-#tail) == tail and
        positions.permits(telling(src, modules, { m.path }, open), file, kind, m.path, standing, carried, library) then
      found[#found + 1] = m
    end
  end
  table.sort(found, function(a: Module, b: Module): boolean return a.path < b.path end)
  local out: mut {string} = {}
  for _, m in ipairs(found) do
    out[#out + 1] = "`" .. m.path .. "` (" .. m.file .. ")"
  end
  return out
end

--- Returns a build's refusals of the `require`s in `requires` for document `file` (module `path` of `kind`): one for
--- each `require` that reaches a module closed to it by position, or else one for the import cycle through it.
--- `opened` maps each other open document's file to what it required at its last check. `open` gives the open
--- documents.
function graph.refusals(src: source.View, file: string, path: string, kind: string,
                        requires: {Require}, opened: {string:{string}}, open: source.Open): {Refusal}
  local out: mut {Refusal} = {}
  local others = listed(src)
  local names: mut {string} = {}
  for _, at in ipairs(requires) do
    names[#names + 1] = at.name
  end
  local subject = module_of(path, file, kind, names)
  local modules: mut {Module} = {}
  for _, m in ipairs(others) do
    if m.file ~= file then modules[#modules + 1] = m end
  end
  local checked = module_of(path, file, kind, {})
  modules[#modules + 1] = checked
  local standing = source.standing(src)
  local library = library_of(standing.own)
  -- The build's check names the required module for each breach, not where the `require` is written. If the check
  -- refuses any `require`, each `require` is checked alone to place its message at that `require`. The first check
  -- treats no module as public, which refuses the most and reads no text. If it refuses any, the required modules are
  -- checked again with their texts.
  local all: mut {string} = {}
  for _, at in ipairs(requires) do
    all[#all + 1] = at.name
  end
  checked.requires = all
  local told: {Module} = modules
  local fine, _ = positions.check(told, standing, carried, library)
  if not fine then
    -- `checked` itself stays in the list, because each individual check sets its `requires`.
    local asked: mut {string} = {}
    for _, name in ipairs(all) do
      if name ~= path then asked[#asked + 1] = name end
    end
    told = telling(src, modules, asked, open)
    fine, _ = positions.check(told, standing, carried, library)
  end
  if not fine then
    for _, at in ipairs(requires) do
      checked.requires = { at.name }
      local ok, why = positions.check(told, standing, carried, library)
      if not ok then out[#out + 1] = placed(why, at) end
    end
  end
  if #out > 0 then return out end
  local closed = cycle(src, subject, requires, opened)
  if closed ~= nil then out[1] = closed end
  return out
end

return graph
