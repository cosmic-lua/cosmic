--- What a resolver of a call that names a record needs, whichever call it completes: [`internal.build.syntax_shape_specs`]
--- completes `Shape.record_of("Module.Record")` with a check written from the record's declaration. A resolver finds its calls, reads the record each names ([`resolve_name`]),
--- writes Teal that names the record's types as the calling module spells them ([`spelling`]), and puts that text into
--- the compile's input ([`spliced`]). What it writes is its own.
local Ast = require("lang.ast")
local Declarations = require("lang.declarations")
local Driver = require("internal.build.driver")
local Node = require("internal.build.syntax_node")
local Rewrite = require("lang.rewrite")
local Scopes = require("lang.scopes")
local Types = require("lang.types")

local type Type = Types.Type

local record RecordCalls
  --- One call's resolution: `text` goes after byte `at` of the source.
  record Splice
    at: integer
    text: string
  end

  --- What a call's name stands for.
  record Target
    type: Type
    --- How the calling module spells the type: the name itself for a record it declares, through the alias it requires
    --- the module by otherwise.
    spelled: string
  end

  --- Where a call stands, for [`spelling`]: what the calling module can name there.
  record Namer
    program: Declarations.Program
    --- The module the call is in, and the modules it requires at its top level by the name each is bound to.
    module: string
    aliases: {string: string}
    --- The names in scope where the call is.
    visible: {string: boolean}
    --- The record the call names, and how the calling module spells it.
    target: Types.Decl
    spelled: string
  end

  --- The modules the chunk requires at its top level, each by the name it binds (`local Fs = require("cosmic.fs")`,
  --- or `local type Fs = ...`). A module bound twice gives its first name.
  required: function(chunk: Ast.Chunk): {string: string}

  --- `name`, read as a record, or nil and why it is none. `at` is the token of the call, for the names in scope there,
  --- and `required_by` what [`required`] returns for the call's chunk.
  resolve_name: function(build: Driver.Build, outcome: Driver.Outcome, name: string, at: integer,
    required_by: {string: string}): Target?, string

  --- The names in scope at the token `at` of the module `outcome` holds.
  visible: function(outcome: Driver.Outcome, at: integer): {string: boolean}

  --- How the calling module spells the declaration `decl`, or nil: the record the call names, a type declared inside
  --- it, a type of the calling module that is in scope where the call is, or one inside the record a module it requires
  --- returns.
  spelling: function(n: Namer, t: Type, decl: Types.Decl): string?

  --- A use of a member of a module that the build does not complete.
  record Stray
    member: string
    line: integer
  end

  --- The first use in `chunk` of a member `members` names of the module `module` that the build does not complete, or
  --- nil. `alias` is the name the chunk binds the module to at its top level, if
  --- any, and `source` the chunk's text. Followed, per file and not per scope: a name that is `alias` (or an alias already
  --- found), or `require("<module>")`, bound by `local A = ...`, `local A, B = ..., ...` or `A = ...` to a bare name or a
  --- literal `require`. A use is the member not called (`local f = Shape.record_of`), the method form, the member read
  --- through such a name (`Alias.record_of`, `require("cosmic.shape").record_of`), or through an index
  --- (`Shape["record_of"]`). A use whose first line ends in the comment `marker` is left, as one that means to fail when
  --- it runs.
  ---
  --- Not followed, and failing at run time as any uncompleted call does (no check, so it raises): a wrapped alias
  --- (`(Shape)`, `Shape or x`, `assert(Shape)`), a field target (`M.s = Shape`), the module passed as an argument,
  --- `pcall(require, ...)` and `local R = require`, a function's result, `select`, a table and a computed key.
  stray_use: function(chunk: Ast.Chunk, source: string, module: string, alias: string?, members: {string: boolean},
    marker: string): Stray?

  --- `source`'s lines, in order.
  lines: function(source: string): {string}

  --- Whether the line `text` ends in the comment `marker`, exactly (no more text after it, not inside a string).
  marked: function(text: string, marker: string): boolean

  --- `source` with each of `splices` put in. They come ordered by `at`, the greatest first, which the caller sorts; of
  --- two at one byte, the later in the list comes first in the text.
  spliced: function(source: string, splices: {Splice}): string

  --- The byte of `source` that the byte `offset` of `spliced(source, splices)` was, from 1; nil where the byte is one a
  --- splice put there. A place the build tells in the spliced text is the source's so. `splices` come ordered as
  --- [`RecordCalls.spliced`] takes them, the greatest `at` first.
  unspliced: function(splices: {Splice}, offset: integer): integer?

  --- `edits` of `spliced(source, splices)`, moved to their places in `source`, each with the line and column it is on
  --- there. An edit that touches a byte a splice put in is left out: the text it was about is not the source's.
  unspliced_edits: function(source: string, edits: {Rewrite.Edit}, splices: {Splice}): {Rewrite.Edit}
end

local function required_name(call: Ast.Exp?): string?
  if call ~= nil and (call.kind == "Call") then
    local callee = call.callee
    local only = call.args[1]
    if (callee.kind == "Name") and callee.text == "require" and #call.args == 1 and only ~= nil and (only.kind == "String") then
      return only.value
    end
  end
  return nil
end

local function required(chunk: Ast.Chunk): {string: string}
  local out: mut {string: string} = {}
  for _, statement in ipairs(chunk.body.stats) do
    local name: string? = nil
    local alias: string? = nil
    if (statement.kind == "Local") then
      if #statement.bindings == 1 and #statement.values == 1 then
        alias = assert(statement.bindings[1]).name
        name = required_name(statement.values[1])
      end
    elseif (statement.kind == "Import") then
      alias, name = statement.name.name, statement.module
    end
    if name ~= nil and alias ~= nil and out[name] == nil then
      out[name] = alias
    end
  end
  return out
end

local type Target = RecordCalls.Target

--- The target for what `entry` stands for, a declaration or an alias, spelled `spelled`; nil and why where it is generic,
--- and a type of it needs arguments, or an alias is not lowered.
local function entry_target(store: Types.Store, entry: Declarations.Entry, spelled: string): Target?, string
  local decl = entry.decl
  if decl ~= nil then
    if (decl.arity or 0) > 0 then
      return nil, ("it is a generic %s, not a record"):format(decl.kind)
    end
    return { type = store:named(decl), spelled = spelled }, ""
  end
  local alias = entry.alias
  local aliased = if alias ~= nil then alias.type else nil end
  if aliased == nil then
    return nil, "an alias the checker did not resolve"
  end
  return { type = aliased, spelled = spelled }, ""
end

--- The entry for the declaration or alias at `names` below `module`, then `rest` (a dotted path inside it, or "").
local function entry_at(program: Declarations.Program, module: string, names: {string}, rest: string):
    Declarations.Entry?
  local path = table.concat(names, ".")
  if rest ~= "" then
    path = path .. "." .. rest
  end
  return program.entries[module .. "\0" .. path]
end

local function resolve_name(build: Driver.Build, outcome: Driver.Outcome, name: string, at: integer,
                            required_by: {string: string}): Target?, string
  local program = build.program
  local first = name:match("^[^.]+")
  if first == nil then
    return nil, "the name must start with a module or record name"
  end
  local rest = name:sub(#first + 2)
  local lowered = outcome.lowered
  local here = Scopes.in_scope(outcome.scoped, at)[first]
  local entry: Declarations.Entry? = nil
  if here ~= nil and lowered ~= nil then entry = lowered.entries[here.id] end
  if entry ~= nil then
    local found: Declarations.Entry? = entry
    if rest ~= "" then
      found = entry_at(program, entry.module, entry.names, rest)
    end
    if found == nil then
      return nil, ("%q has no field %q"):format(first, rest)
    end
    return entry_target(program.store, found, name)
  end
  local longest = ""
  for module in pairs(required_by) do
    if name:sub(1, #module + 1) == module .. "." and #module > #longest then
      longest = module
    end
  end
  if longest == "" then
    return nil, "it names no record declared above it, and no module it requires at its top level " ..
      "(`local X = require(\"the.module\")`)"
  end
  local inside = name:sub(#longest + 2)
  local held = program.modules[longest]
  local export = if held ~= nil then held.export else nil end
  local found: Declarations.Entry? = nil
  if export ~= nil then found = entry_at(program, export.module, export.names, inside) end
  if found == nil then
    return nil, ("module %q declares no record %q"):format(longest, inside)
  end
  local module_name = assert(required_by[longest], "the module found is one the file requires")
  return entry_target(program.store, found, module_name .. "." .. inside)
end

function RecordCalls.spelling(n: RecordCalls.Namer, t: Type, decl: Types.Decl): string?
  if decl == n.target then return n.spelled end
  local names = decl.names
  local path = table.concat(names, ".")
  local mine = n.target.names
  if decl.module == n.target.module and #names > #mine then
    local inside = true
    for i, name in ipairs(mine) do
      if names[i] ~= name then inside = false end
    end
    if inside then return n.spelled .. "." .. table.concat(names, ".", #mine + 1) end
  end
  local first = names[1]
  if decl.module == n.module and first ~= nil and n.visible[first] == true then return path end
  local alias = n.aliases[decl.module]
  local held = n.program.modules[decl.module]
  local export = if held ~= nil then held.export else nil end
  if alias ~= nil and export ~= nil then
    local inside = table.concat(export.names, ".")
    if path:sub(1, #inside + 1) == inside .. "." then
      return alias .. "." .. path:sub(#inside + 2)
    end
  end
  -- A type a module required at the top level spells by an alias of its own (`type Grant = rules.Grant`).
  for _, entry in pairs(n.program.entries) do
    local aliased = entry.alias
    local home = n.aliases[entry.module]
    local owner = n.program.modules[entry.module]
    local exported = if owner ~= nil then owner.export else nil end
    if aliased ~= nil and aliased.type == t and home ~= nil and exported ~= nil then
      local inside = table.concat(exported.names, ".")
      local there = table.concat(entry.names, ".")
      if there:sub(1, #inside + 1) == inside .. "." then
        return home .. "." .. there:sub(#inside + 2)
      end
    end
  end
  return nil
end

--- Whether the line `text` ends in the comment `marker`, exactly: the comment is the text from the first `--` outside a
--- string, so the marker inside a string, in a `---` doc comment, or followed by more text is not one.
local function marked(text: string, marker: string): boolean
  local quote: string? = nil
  local i = 1
  while i <= #text do
    local c = text:sub(i, i)
    if quote ~= nil then
      if c == "\\" then
        i = i + 1
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" then
      quote = c
    elseif c == "-" and text:sub(i, i + 1) == "--" then
      return (text:sub(i):gsub("%s+$", "")) == marker
    end
    i = i + 1
  end
  return false
end

function RecordCalls.lines(source: string): {string}
  local lines: mut {string} = {}
  for text in (source .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = text
  end
  return lines
end

function RecordCalls.stray_use(chunk: Ast.Chunk, source: string, module: string, alias: string?, members: {string: boolean},
                               marker: string): RecordCalls.Stray?
  local function requires_it(e: Ast.Exp): boolean
    return required_name(e) == module
  end
  local names: mut {string: boolean} = {}
  if alias ~= nil then names[alias] = true end
  local called: mut {integer: boolean} = {}
  Node.walk(chunk, function(node: Ast.Node)
    if node.kind == "Call" then
      called[node.callee.last] = true
    elseif node.kind == "Local" then
      for i, binding in ipairs(node.bindings) do
        local value = node.values[i]
        if value ~= nil and ((value.kind == "Name" and names[value.text] == true) or requires_it(value)) then
          names[binding.name] = true
        end
      end
    elseif node.kind == "Assign" then
      for i, target in ipairs(node.targets) do
        local value = node.values[i]
        if target.kind == "Name" and value ~= nil and
            ((value.kind == "Name" and names[value.text] == true) or requires_it(value)) then
          names[target.text] = true
        end
      end
    end
  end)
  local lines = RecordCalls.lines(source)
  local found: RecordCalls.Stray? = nil
  Node.walk(chunk, function(node: Ast.Node)
    if found ~= nil then return end
    local object: Ast.Exp? = nil
    local name = ""
    if node.kind == "Field" and members[node.name] == true then
      object, name = node.object, node.name
    elseif node.kind == "MethodCall" and members[node.name] == true then
      object, name = node.object, node.name
    elseif node.kind == "Index" and node.key.kind == "String" and members[node.key.value] == true then
      object, name = node.object, node.key.value
    end
    if object == nil then return end
    local direct = object.kind == "Name" and object.text == alias
    local other = (object.kind == "Name" and object.text ~= alias and names[object.text] == true) or requires_it(object)
    if not (direct or other) then return end
    -- A call of `Alias.member(...)` is the build's to complete or leave; any other way of reading it is not.
    if direct and node.kind == "Field" and called[node.last] == true then return end
    local at = Node.span(chunk, node).y
    if marked(lines[at] or "", marker) then return end
    found = { member = name, line = at }
  end)
  return found
end

RecordCalls.required = required
RecordCalls.marked = marked
RecordCalls.resolve_name = resolve_name

function RecordCalls.visible(outcome: Driver.Outcome, at: integer): {string: boolean}
  local visible: mut {string: boolean} = {}
  for name in pairs(Scopes.in_scope(outcome.scoped, at)) do
    visible[name] = true
  end
  return visible
end

function RecordCalls.unspliced(splices: {RecordCalls.Splice}, offset: integer): integer?
  -- From the first splice in the source, the last in the list: each moves every byte after it by its length.
  local moved = 0
  for i = #splices, 1, -1 do
    local splice = splices[i]!
    -- The first byte the splice put in the spliced text.
    local first = splice.at + moved + 1
    if offset < first then
      return offset - moved
    elseif offset < first + #splice.text then
      return nil
    end
    moved = moved + #splice.text
  end
  return offset - moved
end

function RecordCalls.unspliced_edits(source: string, edits: {Rewrite.Edit}, splices: {RecordCalls.Splice}): {Rewrite.Edit}
  if #splices == 0 then return edits end
  local out: mut {Rewrite.Edit} = {}
  for _, e in ipairs(edits) do
    local first = RecordCalls.unspliced(splices, e.offset)
    -- The last byte of the place (for an empty place, the byte at it) must be the source's too, and as far from the
    -- first: no splice put in between. An edit whose place holds a splice is left out even where it keeps the text.
    local last = if e.length > 0 then RecordCalls.unspliced(splices, e.offset + e.length - 1) else first end
    if first ~= nil and last ~= nil and (e.length == 0 or last - first == e.length - 1) then
      local before = source:sub(1, first - 1)
      local _, breaks = before:gsub("\n", "")
      local line_start = (before:match(".*()\n") or 0) + 1
      out[#out + 1] = { code = e.code, y = breaks + 1, x = first - line_start + 1, offset = first, length = e.length,
        before = e.before, after = e.after, text = e.text }
    end
  end
  return out
end

function RecordCalls.spliced(source: string, splices: {RecordCalls.Splice}): string
  -- In the order of the text, the list is read from its end.
  local ordered: mut {Rewrite.Splice} = {}
  for i = #splices, 1, -1 do
    local splice = splices[i]!
    ordered[#ordered + 1] = { offset = splice.at + 1, length = 0, text = splice.text }
  end
  return Rewrite.splice(source, ordered)
end

return RecordCalls
