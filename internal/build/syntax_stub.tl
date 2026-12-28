--- Builds a stub for a standard-library module, which a project's checker reads instead of the module's source to
--- type a `require` of it.
---
--- A stub is the module's source with every function body omitted. Each kept token stays at its original line and
--- column, so locations the checker reports match the source. Kept requires, types, records, and top-level statements
--- stay as written. Comments and the space between tokens are dropped because the checker reads neither, and lexing
--- them is a large part of what a module costs the checker.
---
--- Omitting a body cannot change the module's type. A function's type comes from its signature, or for a function
--- literal, from its surrounding context. A literal with no return list takes what its context expects, and nothing
--- in its signature states that type, so its body is kept. A function declared `: never` must not reach its end, so
--- its stub body is `error()`.
---
--- If a module returns a name whose last top-level declaration spells its type (a record or other type it declares, a
--- local function, or a local with a written type), the stub also keeps only the statements that type needs: what its
--- declaration and function signatures name, transitively, along with the requires they reach. The rest is code only
--- bodies read, whose requires would make a project's checker load modules that no visible type names ([`unneeded`]).
--- Any other module keeps every statement, which cosmic's own build refuses for a standard-library module
--- ([`Stub.Made`]'s `pruned`).
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Declarations = require("lang.declarations")
local Node = require("lang.syntax_node")
local Types = require("lang.types")

local record Stub
  --- A stub ([`Stub.made`]).
  record Made
    text: string
    --- True if the stub is declaration-only. A stub is declaration-only when the module returns a name whose last
    --- top-level declaration spells its type, so the stub leaves out every statement that type does not need.
    --- Cosmic's own build refuses a standard-library module whose stub is not declaration-only, because a
    --- project's checker would read every statement in the stub and load every module it requires.
    pruned: boolean
  end

  --- Returns the stub for the module in `chunk`. When `every` is true, every top-level statement is kept and only
  --- bodies are left out, as for a module that returns no name whose declaration spells its type. What is kept of a
  --- statement is the same either way, and `cosmic lsp` reads its top-level calls ([`internal.build.lsp.check`]).
  --- With `every`, the returned stub is never `pruned`.
  mut made: function(chunk: Ast.Chunk, every?: boolean): Made

  --- Compares the types of `module` in `source` (a program that read its source) and `stubbed` (a program that read
  --- its stub). Returns nil if the stub types `module` the same as its source, or a line naming the first declaration
  --- that differs and how. Only declarations reachable from the module's value are compared: the record it returns,
  --- or the type of the value it returns, and every declaration of `module` that those name through their fields,
  --- methods, listings and type arguments. A declaration that the module keeps to itself and nothing reaches is not
  --- part of its type. Two declarations match when their canonical text ([`Types.encode_declaration`]) is equal. That
  --- text names every other module's declaration by its path, so a module whose stub differs is reported in its own
  --- comparison and not in each module that names it.
  difference: function(source: Declarations.Program, stubbed: Declarations.Program, module: string): string?
end

--- Replacement body for a `: never` function.
local NEVER_BODY <const> = "error()"

--- Current write position in the stub.
local record Cursor
  mut y: integer
  mut x: integer
end

--- Range of omitted tokens from `first` to `last`, with optional replacement text at `first`.
local record Span
  first: integer
  last: integer
  instead: string?
end

--- Returns true if `rets` is the single type `never`.
local function is_never(rets: Ast.Rets?): boolean
  if rets == nil or #rets.lists ~= 1 then
    return false
  end
  local list = rets.lists[1]
  local only = list[1]
  return #list == 1 and only ~= nil and (only.kind == "TypeName") and #only.path == 1 and only.path[1] == "never"
end

--- Returns the span to omit for `body` in a function with return list `rets`, or nil if the body is kept. A body is
--- kept if it is empty, if it is a `: never` body on a single line too short to hold [`NEVER_BODY`], or if it is a
--- function literal with no return list.
local function body_span(chunk: Ast.Chunk, body: Ast.Block, rets: Ast.Rets?, literal: boolean): Span?
  if #body.stats == 0 or (literal and rets == nil) then
    return nil
  end
  local tokens = chunk.tokens
  local never = is_never(rets)
  local opener, closer = body.first, body.close
  if never and Lexer.y(tokens, opener) >= Lexer.y(tokens, closer) and
      Lexer.x(tokens, closer) - Lexer.x(tokens, opener) <= #NEVER_BODY then
    return nil
  end
  return { first = opener, last = closer - 1, instead = if never then NEVER_BODY else nil end }
end

--- Collects the omitted function bodies of `stat` into `found`, in source order. Does not walk inside an omitted
--- body.
local function bodies_of(chunk: Ast.Chunk, stat: Ast.Stat, found: mut {Span})
  Ast.walk(stat, function(node: Ast.Node): boolean
    local span: Span? = nil
    if (node.kind == "LocalFunction") then
      span = body_span(chunk, node.fn.body, node.fn.rets, false)
    elseif (node.kind == "Function") then
      span = body_span(chunk, node.fn.body, node.fn.rets, false)
    elseif (node.kind == "FunctionLit") then
      span = body_span(chunk, node.fn.body, node.fn.rets, true)
    elseif (node.kind == "Method") then
      span = body_span(chunk, node.body, node.rets, false)
    end
    if span ~= nil then
      found[#found + 1] = span
      return false
    end
    return true
  end)
end

--- Returns true if `s` may be left out of a declaration-only stub: a declaration, an assignment, a call, a block or a
--- loop. None of these changes the type of a declared record apart from what its declared names do; an assignment
--- adds no field to a record. Three things could change types:
--- - An assignment to a name declared as a value with no type written infers that value's type, but `unneeded` prunes
---   only a module whose returned name's last declaration spells its type.
--- - An `if`, an `assert` or an assignment may narrow a local's written union, which a build refuses.
--- - A require of a module that declares a global would bring in a type under no name the stub spells, but a build
---   refuses a module that declares a global.
---
--- Any other kind of statement is always kept.
local function droppable(s: Ast.Stat): boolean
  local declared = Node.declared(s)
  if (s.kind == "Local") then
    return s.scope == "local"
  elseif (s.kind == "Function") then
    return #s.path >= 2
  elseif declared ~= nil then
    return declared.scope == "local"
  end
  return (s.kind == "LocalFunction") or (s.kind == "Assign") or (s.kind == "CallStat") or (s.kind == "If") or (s.kind == "ForNum") or
    (s.kind == "ForIn") or (s.kind == "While") or (s.kind == "Repeat") or (s.kind == "Do")
end

--- Returns the names declared by the top-level statement `s` and, for `function M.f`, the name it adds a field to (""
--- for any other statement).
local function names_of(s: Ast.Stat): {string}, string
  local declared: mut {string} = {}
  local type_declared = Node.declared(s)
  if (s.kind == "Local") and s.scope == "local" then
    for _, b in ipairs(s.bindings) do
      declared[#declared + 1] = b.name
    end
  elseif (s.kind == "LocalFunction") then
    declared[1] = s.name.name
  elseif type_declared ~= nil and type_declared.scope == "local" then
    declared[1] = type_declared.name.name
  elseif (s.kind == "Function") and #s.path >= 2 then
    return declared, assert(s.path[1]).text
  end
  return declared, ""
end

--- Returns the plain names written by the top-level assignment `s` (`feed = function() ... end`).
local function written_names(s: Ast.Stat): {string}
  local written: mut {string} = {}
  if (s.kind == "Assign") then
    for _, target in ipairs(s.targets) do
      if (target.kind == "Name") then
        written[#written + 1] = target.text
      end
    end
  end
  return written
end

--- Returns the value span of top-level statement `s` with `error()` in its place if `s` assigns fields (`M.f = v`) of
--- names in `wanted`. Returns nil for any other statement. The checker of a program that requires the module reads
--- that a statement sets the field ([`Declarations.Program.absent`]), not what value it sets.
local function given_value(s: Ast.Stat, wanted: {string: boolean}): Span?
  if not (s.kind == "Assign") then return nil end
  local first, last = s.values[1], s.values[#s.values]
  if first == nil or last == nil then return nil end
  for _, target in ipairs(s.targets) do
    if not (target.kind == "Field") then return nil end
    local object = target.object
    if not (object.kind == "Name") or wanted[object.text] ~= true then return nil end
  end
  return { first = Node.base(first).first, last = Node.base(last).last, instead = "error()" }
end

--- Returns true if the top-level statement `s` declares one name with a type that no later statement can change: a
--- type declaration, a local function (whose type is its signature), or a local with a written type. None of these is
--- inferred from later statements, though a later statement may narrow a local's union (see [`droppable`]).
local function spells_its_type(s: Ast.Stat): boolean
  local declared = Node.declared(s)
  if (s.kind == "LocalFunction") then
    return true
  elseif declared ~= nil then
    return declared.scope == "local"
  end
  return (s.kind == "Local") and s.scope == "local" and #s.bindings == 1 and #s.types == 1
end

--- Returns spans for the top-level statements of `chunk` that the module's declarations do not need, when the module
--- returns a name whose last top-level declaration spells its type ([`spells_its_type`]). Returns nil for any other
--- module, whose stub keeps every statement. Such a module's type comes from that declaration plus each
--- `function M.f` added to it. The stub keeps the `return` and then grows the kept set to a fixed point: the
--- declaration of each name appearing in a kept statement's tokens (outside any body omitted in `bodies`), and each
--- `function M.f` whose `M` is kept. For an assignment `M.f = v` on a kept `M`, it keeps everything except the value
--- ([`given_value`]). Every occurrence of a name counts as a reference, including as a field name, which at worst
--- keeps a statement.
local function unneeded(chunk: Ast.Chunk, bodies: {Span}): {Span}?
  local statements = chunk.body.stats
  local tokens = chunk.tokens
  local last = statements[#statements]
  local value: Ast.Exp? = nil
  if last ~= nil and (last.kind == "Return") and #last.values == 1 then
    value = last.values[1]
  end
  local returned: string? = nil
  if value ~= nil and (value.kind == "Name") then
    returned = value.text
  end
  if returned == nil then
    return nil
  end
  local declares: mut {{string}} = {}
  local writes: mut {{string}} = {}
  local owners: mut {string} = {}
  local typed = false
  for i, s in ipairs(statements) do
    local declared, owner = names_of(s)
    declares[i], owners[i] = declared, owner
    writes[i] = written_names(s)
    -- The returned name's last top-level declaration decides what it is.
    for _, name in ipairs(declared) do
      if name == returned then
        typed = spells_its_type(s)
      end
    end
  end
  if not typed then
    return nil
  end
  local left_out: mut {integer: boolean} = {}
  for _, span in ipairs(bodies) do
    for k = span.first, span.last do
      left_out[k] = true
    end
  end
  -- Names appearing in each statement's tokens outside omitted bodies.
  local spelt: mut {{string: boolean}} = {}
  for i, s in ipairs(statements) do
    local names: mut {string: boolean} = {}
    for k = Node.base(s).first, Node.base(s).last do
      if tokens.kind[k] == "identifier" and left_out[k] ~= true then
        names[Lexer.text(tokens, k)] = true
      end
    end
    spelt[i] = names
  end
  local kept: mut {integer: boolean} = { [#statements] = true }
  local wanted: mut {string: boolean} = {}
  local grew = true
  while grew do
    grew = false
    for i in pairs(kept) do
      for name in pairs((assert(spelt[i], "a kept statement was spelt"))) do
        wanted[name] = true
      end
    end
    for i, s in ipairs(statements) do
      if kept[i] == nil then
        local owner = assert(owners[i], "every statement has its owner")
        local keep = not droppable(s) or wanted[owner] == true
        for _, name in ipairs((assert(declares[i], "every statement has its declarations"))) do
          keep = keep or wanted[name] == true
        end
        -- Keep assignments to any name referenced by a kept statement. A local declared with no value is read in the
        -- stub only if the stub assigns it, as the source does.
        for _, name in ipairs((assert(writes[i], "every statement has its writes"))) do
          keep = keep or wanted[name] == true
        end
        if keep then
          kept[i], grew = true, true
        end
      end
    end
  end
  local out: mut {Span} = {}
  for i = 1, #statements - 1 do
    if kept[i] == nil then
      local statement = assert(statements[i], "i is within statements")
      local base = Node.base(statement)
      out[#out + 1] = given_value(statement, wanted) or { first = base.first, last = base.last, instead = nil }
    end
  end
  return out
end

function Stub.made(chunk: Ast.Chunk, every?: boolean): Stub.Made
  local tokens = chunk.tokens
  local bodies: mut {Span} = {}
  for _, s in ipairs(chunk.body.stats) do
    bodies_of(chunk, s, bodies)
  end
  local spans: mut {Span} = {}
  for _, span in ipairs(bodies) do
    spans[#spans + 1] = span
  end
  local dropped: {Span}? = nil
  if every ~= true then dropped = unneeded(chunk, bodies) end
  for _, span in ipairs(dropped or {}) do
    spans[#spans + 1] = span
  end
  -- Mark every token in a span as omitted, and record any replacement text at the span's first token.
  local out_of: mut {integer: boolean} = {}
  local instead: mut {integer: string} = {}
  for _, span in ipairs(spans) do
    for k = span.first, span.last do
      out_of[k] = true
      instead[k] = nil -- of a body within a statement left out
    end
    if span.instead ~= nil then
      instead[span.first] = span.instead
    end
  end
  local out: mut {string} = {}
  local cursor: Cursor = { y = 1, x = 1 }
  local function put(at_y: integer, at_x: integer, text: string)
    if at_y > cursor.y then
      table.insert(out, ("\n"):rep(at_y - cursor.y))
      cursor.y, cursor.x = at_y, 1
    end
    if at_x > cursor.x then
      table.insert(out, (" "):rep(at_x - cursor.x))
    end
    out[#out + 1] = text
    -- A long string may span lines.
    local last = 0
    for at in text:gmatch("()\n") do
      cursor.y = cursor.y + 1
      last = math.tointeger(at) or 0
    end
    cursor.x = if last > 0 then #text - last + 1 else at_x + #text end
  end
  for k, kind in ipairs(tokens.kind) do
    if kind == "$EOF$" then
      break
    end
    local replacement = instead[k]
    if out_of[k] ~= true then
      put(Lexer.y(tokens, k), Lexer.x(tokens, k), Lexer.text(tokens, k))
    elseif replacement ~= nil then
      put(Lexer.y(tokens, k), Lexer.x(tokens, k), replacement)
    end
  end
  return { text = table.concat(out) .. "\n", pruned = dropped ~= nil }
end

--- Declarations of `module` reachable from its value in `program`, indexed by name and listed in discovery order.
--- `value` holds the canonical text of the returned value's type when it is not a declaration.
local record Reached
  decls: mut {string: Types.Decl}
  order: mut {string}
  mut value: string
  --- Canonical type text of each function written `function M.f(...)`, indexed by declaration and then by name. These
  --- functions are members of the declaration used as a value, and the declaration's own text
  --- ([`Types.encode_declaration`]) does not include them.
  statics: mut {string: {string: string}}
end

local function reached(program: Declarations.Program, module: string): Reached
  local out: Reached = { decls = {}, order = {}, value = "", statics = {} }
  local seen: mut {integer: boolean} = {}
  --- Records `d` if it belongs to `module` and is not yet recorded, and returns its constituent types in order.
  local function add(d: Types.Decl): {Types.Type}
    local made: mut {Types.Type} = {}
    if d.module ~= module or out.decls[d.name] ~= nil then
      return made
    end
    out.decls[d.name] = d
    out.order[#out.order + 1] = d.name
    local body = d.body
    if body == nil then
      return made
    end
    for _, super in ipairs(body.supers) do
      made[#made + 1] = super
    end
    for _, field in ipairs(body.fields) do
      made[#made + 1] = field.type
    end
    for _, method in ipairs(body.methods) do
      made[#made + 1] = method.type
    end
    local array = body.array
    if array ~= nil then
      made[#made + 1] = array
    end
    local named = body.alias
    if named ~= nil then
      made[#made + 1] = named
    end
    for _, param in ipairs(body.tparams) do
      local bound = param.bound
      if bound ~= nil then
        made[#made + 1] = bound
      end
    end
    -- The functions written `function R.f(...)` are members of the declaration used as a value.
    local statics = program.statics[d] or {}
    local names: mut {string} = {}
    for name in pairs(statics) do
      names[#names + 1] = name
    end
    table.sort(names)
    local texts: mut {string: string} = {}
    for _, name in ipairs(names) do
      local static = assert(statics[name], "the names are the keys of statics")
      made[#made + 1] = static.type
      texts[name] = Types.encode(static.type)
    end
    out.statics[d.name] = texts
    return made
  end
  local function walk(t: Types.Type)
    if seen[t.id] == true then
      return
    end
    seen[t.id] = true
    if (t.tag == "named") then
      for _, part in ipairs(add(t.decl)) do
        walk(part)
      end
    end
    for _, part in ipairs(Types.parts(t)) do
      walk(part)
    end
  end
  local known = program.modules[module]
  if known ~= nil then
    local export = known.export
    if export ~= nil then
      local root = export.decl
      if root ~= nil then
        for _, part in ipairs(add(root)) do
          walk(part)
        end
      end
    end
    local value = known.value
    if value ~= nil then
      walk(value)
      out.value = Types.encode(value)
    end
  end
  return out
end

--- Returns the first difference between `a` and `b`, with a few surrounding characters from each.
local function first_difference(a: string, b: string): string
  local at = 1
  while at <= #a and at <= #b and a:byte(at) == b:byte(at) do
    at = at + 1
  end
  local from = math.max(1, at - 20)
  return "`" .. a:sub(from, at + 30) .. "` in the source, `" .. b:sub(from, at + 30) .. "` in the stub"
end

function Stub.difference(source: Declarations.Program, stubbed: Declarations.Program, module: string): string?
  local a, b = reached(source, module), reached(stubbed, module)
  local names: mut {string} = {}
  local listed: mut {string: boolean} = {}
  for _, list in ipairs({ a.order, b.order }) do
    for _, name in ipairs(list) do
      if listed[name] ~= true then
        listed[name] = true
        names[#names + 1] = name
      end
    end
  end
  for _, name in ipairs(names) do
    local from, to = a.decls[name], b.decls[name]
    if to == nil then
      return name .. ": declared by the source and not by the stub"
    elseif from == nil then
      return name .. ": declared by the stub and not by the source"
    elseif (from.body == nil) ~= (to.body == nil) then
      return name .. ": defined by the " .. (if from.body == nil then "stub" else "source" end) .. " only"
    elseif from.body ~= nil then
      local text, stubbed_text = Types.encode_declaration(from), Types.encode_declaration(to)
      if text ~= stubbed_text then
        return name .. ": " .. first_difference(text, stubbed_text)
      end
      local ours, theirs = a.statics[name] or {}, b.statics[name] or {}
      local static_names: mut {string} = {}
      for static in pairs(ours) do
        static_names[#static_names + 1] = static
      end
      for static in pairs(theirs) do
        if ours[static] == nil then
          static_names[#static_names + 1] = static
        end
      end
      table.sort(static_names)
      for _, static in ipairs(static_names) do
        local source_text, stub_text = theirs[static], ours[static]
        if source_text == nil then
          return name .. "." .. static .. ": a function of the source and not of the stub"
        elseif stub_text == nil then
          return name .. "." .. static .. ": a function of the stub and not of the source"
        elseif stub_text ~= source_text then
          return name .. "." .. static .. ": " .. first_difference(stub_text, source_text)
        end
      end
    end
  end
  if a.value ~= b.value then
    return "the value it returns: " .. first_difference(a.value, b.value)
  end
  return nil
end

return Stub
