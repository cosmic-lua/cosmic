--- Finds what a program names by string alone: the modules its sources pass to `pages` in [`Flags.Documented`], and
--- the programs they pass to `program` in [`Cloudflare.Worker`]. Because those names are not reached through
--- `require`, [`internal.build.embed`]'s `database` includes them beside the closure of main.
---
--- Values are followed through what the sources write: a local, a table field, a module reached by `require` with a
--- literal name, either side of an `or`, the last operand of an `and`, any branch of an `if`, and any chain of these
--- (`require("names").pages`, `Names.a.b`, or a field a module takes from a third). Names are matched by spelling
--- alone: a local collects every value assigned to a local of that name in the file, and a field collects every value
--- given to a field of that name by a table or assignment in its module. The build may therefore include a module
--- that the program never names, because it does not know which value a name holds where it is read. Nothing else is
--- followed: function arguments or return values (except `!`, `must` and `assert`), values a module returns before
--- its last statement, what a loop steps through, an index that is not a string literal, or a string built from other
--- strings.

local Ast = require("lang.ast")
local SyntaxNode = require("lang.syntax_node")

local record PagesNamed
  --- A module's file and its text.
  record Source
    file: string
    text: string
  end
  --- Returns the source of a project module by name, or nil if the project has no such module.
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
  --- The values given to the requested field in table literals. The fields of records that have it are fixed, so no
  --- assignment sets it.
  starts: mut {Ast.Exp}
  --- What the file's last statement returns as a module, if it returns a value.
  mut returned?: Ast.Exp
end

--- A reached expression and what it may evaluate to: strings, and tables identified by the file whose fields they
--- have.
local record Reached
  --- The file the expression is written in.
  at: Bound
  strings: mut {string: boolean}
  tables: mut {Bound: boolean}
  --- The expressions that receive whatever values this expression has.
  passes: mut {Reached}
  --- The expressions that read a field of this expression, paired with the field each reads.
  readers: mut {Reader}
end

--- An expression that reads `field` of another.
local record Reader
  field: string
  reached: Reached
end

--- A string or table that `reached` was found to hold, not yet propagated to the expressions that depend on it.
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

--- Returns what `source` from `file` binds for the requested `field`, or empty bindings if `source` does not parse.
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

--- Returns the unique, sorted strings that `source` (from `file`) gives to the field `key`, which defaults to
--- `pages`. `read` returns the sources of modules reached while following names.
function PagesNamed.of(source: string, file: string, read: PagesNamed.Read, key?: string): {string}
  local asked = key or "pages"
  local modules: mut {string: Bound} = {}
  --- Returns what the module `name` binds, or empty bindings if the project has no such module.
  local function module_named(name: string): Bound
    local known = modules[name]
    if known ~= nil then return known end
    local found = read(name)
    local made = if found ~= nil then bound_in(found.text, found.file, asked) else bound_in("", name, asked) end
    modules[name] = made
    return made
  end
  -- Each value found for an expression is propagated once to each dependent, so cyclic bindings terminate and the
  -- work is bounded by what there is to propagate.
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
  --- Returns the tracking record for `value` in the file bound by `at`, queueing it to be inspected later if it is
  --- new.
  local function reach(value: Ast.Exp, at: Bound): Reached
    local base = SyntaxNode.base(value)
    local held = known[base]
    if held ~= nil then return held end
    local made: Reached = { at = at, strings = {}, tables = {}, passes = {}, readers = {} }
    known[base] = made
    unread[#unread + 1] = { value }
    return made
  end
  --- Propagates all current and future values of `from` to `to`.
  local function pass(from: Reached, to: Reached)
    from.passes[#from.passes + 1] = to
    for name in pairs(from.strings) do
      hold_text(to, name)
    end
    for place in pairs(from.tables) do
      hold_table(to, place)
    end
  end
  --- Returns the shared record for the values given to `name` in the file bound by `at`. Because every read of `name`
  --- shares this record, a file that assigns `name` many values and reads it many times costs their sum rather than
  --- their product.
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
  --- Propagates the values of `field` on `object` to `to`.
  local function follow_field(to: Reached, object: Ast.Exp, field: string)
    local from = reach(object, to.at)
    from.readers[#from.readers + 1] = { field = field, reached = to }
    for place in pairs(from.tables) do
      pass(named(fields, place.fields, field, place), to)
    end
  end
  --- Inspects a newly reached expression `value` and records its results in `reached`.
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
        -- The fields written in the module's own file, plus those of its return value, which another module may have
        -- created.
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
