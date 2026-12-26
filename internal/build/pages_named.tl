--- What a program names by a string alone: the modules that its sources give the `pages` of a [`Flags.Documented`], and the
--- programs that they give the `program` of a [`Cloudflare.Worker`]. Such a name reaches what it names by no `require`, so
--- [`internal.build.embed`]'s `database` carries it beside the closure of main.
---
--- The value is followed through what the sources write: a local, a field of a table, a module a `require` of a literal
--- name reaches, either side of an `or`, the last of an `and`, an arm of an `if`, and any chain of these
--- (`require("names").pages`, `Names.a.b`, a field a module takes from a third). A name is told by its spelling alone: a
--- local is every value a local of that name is given in the file, and a field every value that a table or an assignment
--- in its module gives a field of that name. So the build may carry a module that the program never names, since it does
--- not know which value a name holds where it is read. Nothing else is followed: not what a function is given or
--- returns (but for `!`, `must` and `assert`), what a module returns before its last statement, what a loop steps
--- through, an index that is no written string, or a string made of others.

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
  --- The values its locals are given.
  locals: mut {string: mut {Ast.Exp}}
  --- The values its table literals and assignments give a field.
  fields: mut {string: mut {Ast.Exp}}
  --- The records it declares, each of which may be the table a field is assigned to.
  records: mut {string: boolean}
  --- The values it gives the field asked for in a table literal: the fields of the records that have one are fixed, so no
  --- assignment gives one.
  starts: mut {Ast.Exp}
  --- What its last statement returns as a module, where it returns a value.
  mut returned?: Ast.Exp
end

--- An expression reached, and what it may be: strings, and tables, each told by the file whose fields it has.
local record Reached
  --- The file the expression is written in.
  at: Bound
  strings: mut {string: boolean}
  tables: mut {Bound: boolean}
  --- The expressions that are whatever this one is.
  passes: mut {Reached}
  --- The expressions that read a field of this one, and the field of each.
  readers: mut {Reader}
end

--- An expression that reads `field` of another.
local record Reader
  field: string
  reached: Reached
end

--- One thing `reached` was found to be, not yet told to what depends on it: a string or a table.
local record News
  reached: Reached
  text?: string
  place?: Bound
end

local function put(lists: mut {string: mut {Ast.Exp}}, name: string, value: Ast.Exp)
  local list: mut {Ast.Exp} = lists[name] or {}
  list[#list + 1] = value
  lists[name] = list
end

--- What the text `source` of `file` binds, `field` the one asked for; nothing where it does not parse.
local function bound_in(source: string, file: string, field: string): Bound
  local out: Bound = { locals = {}, fields = {}, records = {}, starts = {} }
  local chunk, _ = SyntaxNode.parse(source, file, "tl")
  if chunk == nil then return out end
  local last = chunk.body.stats[#chunk.body.stats]
  if last ~= nil and last.kind == "Return" then out.returned = last.values[1] end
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
      if node.name == field then out.starts[#out.starts + 1] = node.value end
    elseif node.kind == "Keyed" and node.key.kind == "String" then
      put(out.fields, node.key.value, node.value)
      if node.key.value == field then out.starts[#out.starts + 1] = node.value end
    elseif node.kind == "Assign" then
      for index, target in ipairs(node.targets) do
        local value = node.values[index]
        if value ~= nil and target.kind == "Field" then
          put(out.fields, target.name, value)
        elseif value ~= nil and target.kind == "Index" and target.key.kind == "String" then
          put(out.fields, target.key.value, value)
        elseif value ~= nil and target.kind == "Name" then
          put(out.locals, target.text, value)
        end
      end
    end
  end)
  return out
end

--- The strings the module file `file`, of text `source`, gives the field `key`, `pages` when nil, each once, sorted.
--- `read` gives the sources of the modules it reaches a name through.
function PagesNamed.of(source: string, file: string, read: PagesNamed.Read, key?: string): {string}
  local asked = key or "pages"
  local modules: mut {string: Bound} = {}
  --- What the module `name` binds: nothing where the project has no such module.
  local function module_named(name: string): Bound
    local known = modules[name]
    if known ~= nil then return known end
    local found = read(name)
    local made = if found ~= nil then bound_in(found.text, found.file, asked) else bound_in("", name, asked) end
    modules[name] = made
    return made
  end
  -- Each thing an expression is found to be is told once to each that depends on it, so names bound in a circle end,
  -- and the work is bounded by what there is to tell.
  local known: mut {Ast.Base: Reached} = {}
  local unread: mut {{Ast.Exp}} = {}
  local untold: mut {News} = {}
  local function hold_text(reached: Reached, name: string)
    if reached.strings[name] == nil then
      reached.strings[name] = true
      untold[#untold + 1] = { reached = reached, text = name }
    end
  end
  local function hold_table(reached: Reached, place: Bound)
    if reached.tables[place] == nil then
      reached.tables[place] = true
      untold[#untold + 1] = { reached = reached, place = place }
    end
  end
  --- The record of `value`, written in the file that binds `at`, which is read later where it is new.
  local function reach(value: Ast.Exp, at: Bound): Reached
    local base = SyntaxNode.base(value)
    local held = known[base]
    if held ~= nil then return held end
    local made: Reached = { at = at, strings = {}, tables = {}, passes = {}, readers = {} }
    known[base] = made
    unread[#unread + 1] = { value }
    return made
  end
  --- Makes `to` whatever `from` is or is found to be.
  local function pass(from: Reached, to: Reached)
    from.passes[#from.passes + 1] = to
    for name in pairs(from.strings) do
      hold_text(to, name)
    end
    for place in pairs(from.tables) do
      hold_table(to, place)
    end
  end
  --- What the values given to the name `name` of the file that binds `at` may be, one for every place that reads the
  --- name: a file that gives a name many values and reads it many times costs their sum and not their product.
  local function named(held: mut {Bound: mut {string: Reached}}, lists: {string: {Ast.Exp}}, name: string,
                       at: Bound): Reached
    local of_file: mut {string: Reached} = held[at] or {}
    held[at] = of_file
    local found = of_file[name]
    if found ~= nil then return found end
    local made: Reached = { at = at, strings = {}, tables = {}, passes = {}, readers = {} }
    of_file[name] = made
    for _, value in ipairs(lists[name] or {}) do
      pass(reach(value, at), made)
    end
    return made
  end
  local locals: mut {Bound: mut {string: Reached}} = {}
  local fields: mut {Bound: mut {string: Reached}} = {}
  --- Makes `to` whatever the field `field` of `object` is.
  local function follow_field(to: Reached, object: Ast.Exp, field: string)
    local from = reach(object, to.at)
    from.readers[#from.readers + 1] = { field = field, reached = to }
    for place in pairs(from.tables) do
      pass(named(fields, place.fields, field, place), to)
    end
  end
  --- Reads `value`, new, into `reached`.
  local function look(value: Ast.Exp, reached: Reached)
    local at = reached.at
    if value.kind == "String" then
      hold_text(reached, value.value)
    elseif value.kind == "Paren" then
      pass(reach(value.inner, at), reached)
    elseif value.kind == "Binary" and value.op == "or" then
      pass(reach(value.left, at), reached)
      pass(reach(value.right, at), reached)
    elseif value.kind == "Binary" and value.op == "and" then
      pass(reach(value.right, at), reached)
    elseif value.kind == "IfExp" then
      for _, arm in ipairs(value.arms) do
        pass(reach(arm.value, at), reached)
      end
      pass(reach(value.else_value, at), reached)
    elseif value.kind == "Table" then
      hold_table(reached, at)
      for _, item in ipairs(value.items) do
        if item.kind == "Spread" then pass(reach(item.value, at), reached) end
      end
    elseif value.kind == "Name" then
      pass(named(locals, at.locals, value.text, at), reached)
      if at.records[value.text] == true then hold_table(reached, at) end
    elseif value.kind == "Field" then
      follow_field(reached, value.object, value.name)
    elseif value.kind == "Index" and value.key.kind == "String" then
      follow_field(reached, value.object, value.key.value)
    elseif value.kind == "Call" and value.callee.kind == "Name" then
      local called, given = value.callee.text, value.args[1]
      if called == "require" and given ~= nil and given.kind == "String" then
        -- The fields the module's own file writes, and those of what it returns, which another module may have made.
        local place = module_named(given.value)
        hold_table(reached, place)
        local returned = place.returned
        if returned ~= nil then pass(reach(returned, place), reached) end
      elseif (called == "must" or called == "assert") and given ~= nil then
        -- Each returns what it is given; the parser reads `x!` as `must(x)`.
        pass(reach(given, at), reached)
      end
    end
  end
  local start = bound_in(source, file, asked)
  local answer: Reached = { at = start, strings = {}, tables = {}, passes = {}, readers = {} }
  for _, value in ipairs(start.starts) do
    pass(reach(value, start), answer)
  end
  while #unread > 0 or #untold > 0 do
    local next_one = table.remove(unread)
    if next_one ~= nil then
      local value = next_one[1]!
      look(value, known[SyntaxNode.base(value)]!)
    end
    local news = table.remove(untold)
    if news ~= nil then
      local name, place = news.text, news.place
      for _, to in ipairs(news.reached.passes) do
        if name ~= nil then hold_text(to, name) end
        if place ~= nil then hold_table(to, place) end
      end
      if place ~= nil then
        for _, reader in ipairs(news.reached.readers) do
          pass(named(fields, place.fields, reader.field, place), reader.reached)
        end
      end
    end
  end
  local out: mut {string} = {}
  for name in pairs(answer.strings) do
    out[#out + 1] = name
  end
  table.sort(out)
  return out
end

return PagesNamed
