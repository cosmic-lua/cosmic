--- Extracts the members declared for each type in a source from its syntax tree. These form the rows of `members`
--- ([`internal.build.work`]), which `cosmic lsp` completion uses to offer another module's members
--- ([`internal.build.lsp.completion`]) instead of the checker's declarations from the module's stub.
---
--- Each row is one member of a type, or the type itself (`name` ""). Its `owner` is the dotted symbol of the type
--- from the top of the module, as [`internal.build.syntax_places`] spells it (`R`, `R.Inner`). Because the tree has
--- no resolved types, a member's `type` is written as it appears in source, on one line and without comments. For a
--- function, `type` is `function(`, its parameters, `)`, and `: ` followed by its returns as written; a method's
--- parameters begin with `self`. A type named in the text ([`Ast.Node`]) is not looked up.
---
--- The `scope` says where the member is offered, matching how the checker resolves member reads: "instance" for a
--- value of the type, "value" for the type used as a value (the table of its functions), or "both". These belong to
--- the instance alone:
---
--- - a class's fields
--- - a record's function fields that take a value of the record first, when no `function R.m` or `R.m = ` statement
---   in the module gives the table of its functions that name
---
--- A class's `function R.f` belongs to the type used as a value. When the class takes no type parameters, it has a
--- second row as a method of the instance, because the class table is the metatable of its values. Whether `v:m()`
--- calls a record's `function R.m` that takes a value of the record first ([`lang.check.members`]) is not
--- recorded as a row, because that depends on the checker's types.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Node = require("lang.syntax_node")

local record Members
  --- A member of a type, or the type itself (`name` is ""). For a type, `kind` is "record", "class", "interface" or
  --- "enum", and `type` is the interfaces it lists, joined by ", ". For a member, `kind` is "field", "method"
  --- (declared in a class), "function" (a `function R.f` statement of the module, which adds to `R`) or "value" (an
  --- enum value, with no `type`).
  record Found
    owner: string
    name: string
    kind: string
    scope: string
    type: string
  end

  --- Returns every type `chunk` declares at its top level and in its `do` blocks, together with nested types and
  --- their members. Functions from `function R.f` statements come last, so a field or method of the same name comes
  --- before them.
  found: function(chunk: Ast.Chunk): {Found}
end

local type Declared = Node.Declared

--- Returns what `n` declares if it declares a type with members or values of its own, or nil otherwise.
local function typed(n: Ast.Node): Declared?
  local held = Node.declared(n)
  if held == nil or held.kind == "alias" or held.kind == "import" then return nil end
  return held
end

function Members.found(chunk: Ast.Chunk): {Members.Found}
  local tokens = chunk.tokens
  local out: mut {Members.Found} = {}

  --- Returns tokens `first` to `last` on one line, with a single space between two tokens if the source had space
  --- between them, and no space if it had none.
  local function spell(first: integer, last: integer): string
    local parts: mut {string} = {}
    local stopped: integer? = nil
    for at = first, last do
      local gap = stopped
      if gap ~= nil and Lexer.offset(tokens, at) > gap then parts[#parts + 1] = " " end
      parts[#parts + 1] = Lexer.text(tokens, at)
      stopped = Lexer.stop(tokens, at)
    end
    return table.concat(parts)
  end

  --- Returns a function's type from its parameters and return types, as written.
  local function function_type(params: {Ast.Param}, rets: Ast.Rets?): string
    local first, last = params[1], params[#params]
    local head = "function(" .. (if first ~= nil and last ~= nil then spell(first.first, last.last) else "" end) .. ")"
    if rets ~= nil then return head .. ": " .. spell(rets.first, rets.last) end
    return head
  end

  --- Member names assigned to a type's function table by top-level `function R.m` and `R.m = ` statements, keyed by
  --- type name.
  local given: mut {string: mut {string: boolean}} = {}
  --- The top-level types by name, and how many top-level declarations (of a type, an alias, an import or a local) each name has.
  local tops: mut {string: Declared} = {}
  local counts: mut {string: integer} = {}
  for _, stat in ipairs(chunk.body.stats) do
    local held = typed(stat)
    if held ~= nil then tops[held.name.name] = held end
    -- A `local R` or `local function R` rebinds the name. The checker resolves `R.f` to the nearest binding, so
    -- statements using the type's name are not known to refer to the type.
    if stat.kind == "Local" then
      for _, binding in ipairs(stat.bindings) do
        counts[binding.name] = (counts[binding.name] or 0) + 1
      end
    elseif stat.kind == "LocalFunction" then
      counts[stat.name.name] = (counts[stat.name.name] or 0) + 1
    end
    local taken: string? = nil
    if held ~= nil then
      taken = held.name.name
    elseif stat.kind == "Alias" or stat.kind == "Import" then
      taken = stat.name.name
    end
    if taken ~= nil then counts[taken] = (counts[taken] or 0) + 1 end
    local head: string? = nil
    local member: string? = nil
    if stat.kind == "Function" and #stat.path == 2 then
      head, member = stat.path[1].text, stat.path[2].text
    elseif stat.kind == "Assign" and #stat.targets == 1 then
      local target = stat.targets[1]
      if target.kind == "Field" and target.object.kind == "Name" then
        head, member = target.object.text, target.name
      end
    end
    if head ~= nil and member ~= nil then
      local names = given[head] or {}
      given[head] = names
      names[member] = true
    end
  end

  --- Returns true if `member` of record `held` at `symbol` is held by every value: a function that takes a value of
  --- the record as its first parameter and is not defined in the module's function table.
  local function held_by_values(held: Declared, symbol: string, member: Ast.FieldDecl): boolean
    local t = member.type
    if held.kind ~= "record" or t.kind ~= "TypeFunction" then return false end
    local receiver = t.params[1]
    if receiver == nil or receiver.type.kind ~= "TypeName" then return false end
    local path = table.concat(receiver.type.path, ".")
    if path ~= symbol and path ~= held.name.name then return false end
    -- Only the module's own statements about a type declared at its top level are known.
    local names = given[held.name.name]
    if symbol ~= held.name.name or names == nil then return true end
    return names[member.name.name] ~= true
  end

  --- Adds a row.
  local function add(owner: string, name: string, kind: string, scope: string, text: string)
    out[#out + 1] = { owner = owner, name = name, kind = kind, scope = scope, type = text }
  end

  --- Symbols of types already added, and the member names recorded for each type so each member name has at most one
  --- row.
  local added: mut {string: boolean} = {}
  local named: mut {string: mut {string: boolean}} = {}

  --- Adds the type `held` at `symbol`, its members, and the types nested in it.
  local function add_type(held: Declared, symbol: string)
    if added[symbol] == true then return end
    added[symbol] = true
    local names = named[symbol] or {}
    named[symbol] = names
    local supers: mut {string} = {}
    for _, super in ipairs(held.supers) do
      supers[#supers + 1] = spell(super.first, super.last)
    end
    add(symbol, "", held.kind, "both", table.concat(supers, ", "))
    for _, member in ipairs(held.members) do
      if member.kind == "FieldDecl" then
        local scope = "both"
        if held.kind == "class" or held_by_values(held, symbol, member) then scope = "instance" end
        names[member.name.name] = true
        add(symbol, member.name.name, "field", scope, spell(member.type.first, member.type.last))
      elseif member.kind == "Method" then
        names[member.name.name] = true
        add(symbol, member.name.name, "method", "both", function_type(member.params, member.rets))
      else
        local nested = typed(member)
        if nested ~= nil then add_type(nested, symbol .. "." .. nested.name.name) end
      end
    end
    for _, value in ipairs(held.values) do
      add(symbol, value.value, "value", "value", "")
    end
  end

  --- Adds top-level types whose name is unique in the module. For a duplicate top-level type (`R` twice) or a type in
  --- a block, the checker names it with an id from its own tree ([`lang.declarations`]' `module@id`), which a stub's
  --- tree does not share. Those types get no rows, so reads of them fall back to the checker.
  for _, stat in ipairs(chunk.body.stats) do
    local held = typed(stat)
    if held ~= nil and counts[held.name.name] == 1 then add_type(held, held.name.name) end
  end

  --- Adds `function R.f` statements for a type's function table, matching the checker's rules: only the first
  --- function of each name, skipping names already used by a field or method of the type, and skipping class
  --- metamethods (which the checker refuses).
  for _, stat in ipairs(chunk.body.stats) do
    if stat.kind == "Function" and #stat.path == 2 then
      local object, name = stat.path[1], stat.path[2]
      local held = tops[object.text]
      local names = named[object.text]
      if held ~= nil and names ~= nil and counts[object.text] == 1 and names[name.text] ~= true and
          (held.kind == "record" or held.kind == "class") and
          not (held.kind == "class" and name.text:sub(1, 2) == "__") then
        names[name.text] = true
        local text = function_type(stat.fn.params, stat.fn.rets)
        add(object.text, name.text, "function", "value", text)
        if held.kind == "class" and held.arity == 0 then
          add(object.text, name.text, "method", "instance", text)
        end
      end
    end
  end
  return out
end

return Members
