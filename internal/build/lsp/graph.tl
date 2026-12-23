--- What a build refuses of where a document's `require`s reach, as
--- `cosmic lsp` ([`internal.build.lsp.check`]) finds it among the modules the
--- working database lists ([`source.View`]): a `require` of a module
--- private to a directory the document is not in, or, in cosmic's own
--- tree, of `internal/build/` or a test ([`positions.check`]); and a cycle of
--- imports through the document ([`plans.ordered`]). Each is the
--- build's own check, worded as a build words it, put at the document's
--- `require`.
---
--- The document's requires are its text's, as the editor holds it; an
--- open document's are those of its last check; every other module's are
--- the stage's (the `requires` rows).

local AnalysisSchema = require("internal.build.analysis_schema")
local Store = require("cosmic.store")
local plans = require("internal.build.plans")
local plan = require("internal.build.lsp.plan")
local positions = require("internal.build.positions")
local source = require("internal.build.lsp.source")
local library_record = require("internal.build.library_record")
local type build_module = require("internal.build.module")

local record graph
end

local type Module = build_module.Plan
local type Require = plan.Site
local type Refusal = plan.Refusal

--- The module `path`, the file `file` of `kind`, requiring `requires`, as
--- the build's checks read one.
local function module_of(path: string, file: string, kind: string, requires: {string}): Module
  return { path = path, file = file, kind = kind, source = "", source_hash = "",
    requires = requires, tests = {}, inputs = nil }
end

--- The modules a build checks the positions and order of: every one the
--- database lists but a declaration, which a build's `collect` leaves
--- out, each with no requires, made once a stage.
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

--- `modules` with each module `names` names holding its text, which is all that says it is open to every importer (`--- @public`):
--- the others hold none, since a text is read of the database.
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

--- Whether the running binary carries a row of the module `name`, as a
--- build asks it of a `internal.cosmic.*` name ([`positions.check`]).
local function carried(name: string): boolean
  local bytecode, _ = Store.bytecode(name)
  return bytecode ~= nil
end

--- What the binary records of the library as [`library_of`] last read it; `read` once it has been asked.
local record Binary
  mut read: boolean
  mut library: positions.Library?
end

local binary: Binary = { read = false, library = nil }

--- What the running binary records of the library's modules, as a build asks it of one a project requires
--- ([`positions.check`]), read once: nil for cosmic's own tree (`own`), which is held to none of it.
local function library_of(own: boolean): positions.Library?
  if own then return nil end
  if not binary.read then
    binary.library = library_record.read()
    binary.read = true
  end
  return binary.library
end

--- The refusal `said` at `at`.
local function placed(said: string, at: Require): Refusal
  return { line = at.line, column = at.column, message = plan.refusal_of(said).message }
end

--- The modules every module requires, by import path: `subject` its
--- `requires`, an open document its last check's (`opened`, by file),
--- every other the stage's.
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

--- Every module that reaches `target` through `edges`: `target` too
--- where it reaches itself.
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

--- The cycle of imports through `subject`, at the first of `requires`
--- that closes it; nil where there is none. It is worded as the build
--- words it, whichever document is checked: the build's own
--- [`plans.ordered`] over every module, in the build's order, by
--- import path ([`plans.collect`]).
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

--- The open documents, by file, that require the module the file
--- `file` is, or a module that does, and so on; none where the stage
--- lists no module of `file`. `opened` is what each open document
--- required at its last check, by file; every other module's requires
--- are the stage's.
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

--- What a `require` of `name` in the document `file` that names no module may have meant, as "`b.m` (b/m.tl)" each: the modules
--- the stage lists that end in `.name` and that `file` may require, by the rules a build holds a `require` to ([`positions.permits`]).
--- `open` gives the open documents.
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

--- What a build refuses of the `require`s `requires` of the document
--- `file`, the module `path` of `kind`: each that reaches where position
--- closes to it, or else the cycle of imports through it. `opened` is
--- what each other open document required at its last check, by file;
--- `open` gives the open documents.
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
  -- The build's check names what each breach requires but not where the
  -- require is written: where it refuses any, each is asked alone, to
  -- place its message at that require. The first asking knows no module
  -- as public, which refuses the most and reads no text; where it
  -- refuses any, the modules required are asked again with their texts.
  local all: mut {string} = {}
  for _, at in ipairs(requires) do
    all[#all + 1] = at.name
  end
  checked.requires = all
  local told: {Module} = modules
  local fine, _ = positions.check(told, standing, carried, library)
  if not fine then
    -- `checked` itself stays in the list, for each asking alone sets its requires.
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
