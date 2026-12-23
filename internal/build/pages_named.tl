--- The modules a program names as its pages: the strings its sources give the `pages` of a [`Flags.Documented`]. Such a
--- name reaches its module by no `require`, so [`internal.build.embed`]'s `database` carries and documents it beside the
--- closure of main.
---
--- The value is followed through what the sources write: a local, a field of a table, a module a `require` of a literal
--- name reaches, and any chain of these (`require("names").pages`, `Names.a.b`, a field a module takes from a third). A
--- field is told by its name alone: in the module it is read from, each value any table literal or assignment gives a
--- field of that name counts, and so does each value any local of a name is bound to, whatever its scope. So a name may
--- be found that the program never gives, which carries a module more, and none that it writes is missed. A value made at
--- run time (a call's, an operator's) names nothing: it is not known before the program runs.

local Ast = require("lang.ast")
local SyntaxNode = require("internal.build.syntax_node")

local record PagesNamed
  --- A module's file and its text.
  record Source
    file: string
    text: string
  end
  --- The source of a module of the project by its name, or nil where the project has none.
  type Read = function(module: string): Source?
end

--- What a file binds, by name.
local record Bound
  --- The values its locals are bound to.
  locals: mut {string: mut {Ast.Exp}}
  --- The values its table literals and assignments give a field.
  fields: mut {string: mut {Ast.Exp}}
  --- The records it declares, each of which may be the table a field is assigned to.
  records: mut {string: boolean}
end

--- What an expression may be: strings, and tables, each told by the file whose fields it has.
local record Held
  --- The file the expression is written in.
  at: Bound
  strings: mut {string: boolean}
  tables: mut {Bound: boolean}
end

--- Adds `value` to the list of `name` in `lists`.
local function put(lists: mut {string: mut {Ast.Exp}}, name: string, value: Ast.Exp)
  local list: mut {Ast.Exp} = lists[name] or {}
  list[#list + 1] = value
  lists[name] = list
end

--- What the text `source` of `file` binds; nothing where it does not parse.
local function bound_in(source: string, file: string): Bound
  local out: Bound = { locals = {}, fields = {}, records = {} }
  local chunk, _ = SyntaxNode.parse(source, file, "tl")
  if chunk == nil then return out end
  SyntaxNode.walk(chunk, function(node: Ast.Node)
    if node.kind == "Local" then
      for index, binding in ipairs(node.bindings) do
        local value = node.values[index]
        if value ~= nil then put(out.locals, binding.name, value) end
      end
    elseif node.kind == "Record" then
      out.records[node.name.name] = true
    elseif node.kind == "Named" then
      put(out.fields, node.name, node.value)
    elseif node.kind == "Keyed" and node.key.kind == "String" then
      put(out.fields, node.key.value, node.value)
    elseif node.kind == "Assign" then
      for index, target in ipairs(node.targets) do
        local value = node.values[index]
        if value ~= nil and target.kind == "Field" then put(out.fields, target.name, value) end
      end
    end
  end)
  return out
end

--- The strings the module file `file`, of text `source`, names as `pages`, each once, sorted. `read` gives the
--- sources of the modules it reaches a name through.
function PagesNamed.of(source: string, file: string, read: PagesNamed.Read): {string}
  local start = bound_in(source, file)
  local modules: mut {string: Bound} = {}
  --- What the module `name` binds: nothing where the project has no such module.
  local function module_named(name: string): Bound
    local known = modules[name]
    if known ~= nil then return known end
    local found = read(name)
    local made: Bound = if found ~= nil then bound_in(found.text, found.file) else
      { locals = {}, fields = {}, records = {} } end
    modules[name] = made
    return made
  end
  -- Each expression reached and what it may be, which only grows: every one is read again until none has grown, so a
  -- local bound to itself, or two modules that take a field from each other, end as any other does.
  local reached: mut {Ast.Exp} = {}
  local holds: mut {Ast.Base: Held} = {}
  local grew = false
  --- What `value`, written in the file that binds `at`, is known to be so far.
  local function held_of(value: Ast.Exp, at: Bound): Held
    local known = holds[SyntaxNode.base(value)]
    if known ~= nil then return known end
    local made: Held = { at = at, strings = {}, tables = {} }
    holds[SyntaxNode.base(value)] = made
    reached[#reached + 1] = value
    grew = true
    return made
  end
  --- Adds to `held` what each of `values`, written in the file that binds `at`, is known to be.
  local function take(held: Held, values: {Ast.Exp}?, at: Bound)
    for _, value in ipairs(values or {}) do
      local from = held_of(value, at)
      for name in pairs(from.strings) do
        if held.strings[name] == nil then
          held.strings[name] = true
          grew = true
        end
      end
      for place in pairs(from.tables) do
        if held.tables[place] == nil then
          held.tables[place] = true
          grew = true
        end
      end
    end
  end
  --- Adds to `held` the fields of `place`, a file, as a table.
  local function put_table(held: Held, place: Bound)
    if held.tables[place] == nil then
      held.tables[place] = true
      grew = true
    end
  end
  local starts = start.fields["pages"]
  local answer: Held = { at = start, strings = {}, tables = {} }
  take(answer, starts, start)
  while grew do
    grew = false
    local index = 1
    while index <= #reached do
      local value = reached[index]!
      local held = holds[SyntaxNode.base(value)]!
      local at = held.at
      if value.kind == "String" then
        if held.strings[value.value] == nil then
          held.strings[value.value] = true
          grew = true
        end
      elseif value.kind == "Paren" then
        take(held, { value.inner }, at)
      elseif value.kind == "Table" then
        put_table(held, at)
      elseif value.kind == "Name" then
        take(held, at.locals[value.text], at)
        if at.records[value.text] == true then put_table(held, at) end
      elseif value.kind == "Field" then
        local places: mut {Bound} = {}
        for place in pairs(held_of(value.object, at).tables) do
          places[#places + 1] = place
        end
        for _, place in ipairs(places) do
          take(held, place.fields[value.name], place)
        end
      elseif value.kind == "Call" and value.callee.kind == "Name" and value.callee.text == "require" then
        local name = value.args[1]
        if name ~= nil and name.kind == "String" then put_table(held, module_named(name.value)) end
      end
      index = index + 1
    end
    take(answer, starts, start)
  end
  local out: mut {string} = {}
  for name in pairs(answer.strings) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

return PagesNamed
