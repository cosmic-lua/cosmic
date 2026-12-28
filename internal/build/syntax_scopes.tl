--- Exposes chunk scopes from [`lang.scopes`] for [`internal.build.syntax_analyzer`] (references through an alias) and
--- [`internal.cosmic.link_text`] (names visible to a comment). It provides the resolved bindings with their scope
--- ranges, and each `alias.member` whose `alias` is still the module bound by a direct `require`.
---
--- [`lang.scopes`] decides what a name refers to. This module only puts that result into the two shapes those readers
--- need, so the scope builder is the single place that decides. It requires nothing from the analyzer, so what
--- reaches link_text (the writer's identity, [`internal.build.work`]) does not reach the analyzer.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Node = require("lang.syntax_node")
local Resolved = require("lang.scopes")

local record Lexical
  --- A name a block binds and the range where it is in scope, from [`position`] `from` to `to`. Scope starts after
  --- the declaring statement and runs to the end of the binding block (`math.maxinteger` for the chunk's own block).
  --- For a function or type, whose own body sees it, scope starts at its name. For a parameter or loop variable,
  --- scope starts at the binding itself.
  record Binding
    name: string
    --- The module bound by `local name = require("m")`, or "" for any other binding.
    module: string
    from: integer
    to: integer
    --- The start of the line of the declaring statement, where a doc comment above that statement stands
    --- ([`in_scope`]'s `heading`), or 0 for a parameter or loop variable.
    head: integer
    --- Whether the chunk's own block binds it.
    top: boolean
    --- Whether the declaration gives the binding its own type (`local B: T = require("m")`). If true, a type written
    --- `B.X` refers to that type instead of the module's.
    annotated: boolean
  end

  --- Returns a source position (`y`, `x`) as one integer, preserving source order. Columns stay below 2^20.
  position: function(y: integer, x: integer): integer

  --- Returns every name bound in `chunk` that `scoped` resolved: each local, local function, type declaration,
  --- parameter, and loop variable at any depth, with its scope start and end, in the order the scope builder declared
  --- them. Call this once per file, then call [`Lexical.in_scope`] on the result for each position.
  bindings_of: function(chunk: Ast.Chunk, scoped: Resolved.Scoped): {Binding}

  --- Returns the same bindings as [`Lexical.bindings_of`]. If `member` is given, calls it with the module, field
  --- name, and line for each `alias.member` whose `alias` still resolves to a lexical direct-require binding, and for
  --- each `require("module").member` while `require` is not shadowed. An assignment to the alias stops counting reads
  --- from the end of that statement, wherever the assignment appears.
  walk: function(chunk: Ast.Chunk, scoped: Resolved.Scoped,
                 member: (function(module: string, name: string, line: integer))?): {Binding}

  --- Returns the names from `bindings` in scope at line `y`, column `x`, mapping each to the module it aliases or "".
  --- Each name resolves to its innermost binding, as Lua reads it there. If `heading` is true, the position is a doc
  --- comment above a statement starting on line `y`, which also sees the names that statement declares.
  in_scope: function(bindings: {Binding}, y: integer, x: integer, heading: boolean): {string: string}
end

function Lexical.position(y: integer, x: integer): integer
  return y * 1048576 + x
end

--- Returns true if `v` is a name bound by a block. A type parameter, a nested type, and a global in a declaration
--- file are not block bindings.
local function counted(v: Resolved.Var): boolean
  return v.kind ~= "typeparam" and not v.nested and not v.exported
end

--- Statement details for a declared binding.
local record Declared
  head: integer
  annotated: boolean
end

local function declared_by(chunk: Ast.Chunk): {integer: Declared}
  local out: mut {integer: Declared} = {}
  Node.walk(chunk, function(node: Ast.Node)
    local function head_of(): integer
      return Lexical.position(Lexer.y(chunk.tokens, Node.base(node).first), 0)
    end
    if (node.kind == "Local") then
      for i, b in ipairs(node.bindings) do
        out[Node.base(b).id] = { head = head_of(), annotated = node.types[i] ~= nil }
      end
    elseif (node.kind == "LocalFunction") then
      out[Node.base(node.name).id] = { head = head_of(), annotated = false }
    else
      local declared = Node.declared(node)
      if declared ~= nil then
        out[Node.base(declared.name).id] = { head = head_of(), annotated = false }
      end
    end
  end)
  return out
end

function Lexical.bindings_of(chunk: Ast.Chunk, scoped: Resolved.Scoped): {Lexical.Binding}
  local declared = declared_by(chunk)
  local tokens = chunk.tokens
  local out: mut {Lexical.Binding} = {}
  for _, v in ipairs(scoped.list) do
    if counted(v) then
      -- A loop's variable is in scope from its own name, as a parameter is: the header's iterators see it.
      local from = if v.kind == "loop" then v.declared else v.from end
      local here = declared[v.id]
      local limit = math.maxinteger
      if not v.top then
        limit = Lexical.position(Lexer.yend(tokens, v.to), Lexer.xend(tokens, v.to))
      end
      local start = Lexical.position(Lexer.y(tokens, from), Lexer.x(tokens, from))
      if v.kind == "local" and (v.from == v.to or tokens.kind[from] == "$EOF$") then
        -- The last local of a block is in scope from the end of the word that closes the block, and the chunk's last
        -- local is never in scope.
        start = if tokens.kind[from] == "$EOF$" then math.maxinteger else
          Lexical.position(Lexer.yend(tokens, from), Lexer.xend(tokens, from)) end
      end
      out[#out + 1] = {
        name = v.name, module = v.module, from = start, to = limit,
        head = if here ~= nil then here.head else 0 end, top = v.top, annotated = here ~= nil and here.annotated,
      }
    end
  end
  return out
end

--- A recorded `object.name` read, resolved once every assignment is known.
local record Read
  var: integer
  module: string
  name: string
  line: integer
  token: integer
end

function Lexical.walk(chunk: Ast.Chunk, scoped: Resolved.Scoped,
                      member: (function(module: string, name: string, line: integer))?): {Lexical.Binding}
  local bindings = Lexical.bindings_of(chunk, scoped)
  if member == nil then
    return bindings
  end
  local reads: mut {Read} = {}
  -- The end token of the first assignment to each variable.
  local ends: mut {integer: integer} = {}
  -- Assignment targets are written, not read: `Fs.stderr = fd` is not a reference to `stderr`.
  local written: mut {integer: boolean} = {}
  Node.walk(chunk, function(node: Ast.Node)
    if (node.kind == "Assign") then
      for _, target in ipairs(node.targets) do
        Node.walk(target, function(under: Ast.Node)
          written[Node.base(under).id] = true
        end)
        if (target.kind == "Name") then
          local bound = target.binding
          if bound ~= nil then
            local held = ends[bound]
            local last = Node.base(node).last
            if held == nil or last < held then
              ends[bound] = last
            end
          end
        end
      end
    elseif (node.kind == "Field") and written[Node.base(node).id] ~= true then
      local object = node.object
      local line = assert(chunk.tokens.y[Node.base(object).first])
      if (object.kind == "Name") then
        local bound = object.binding
        local v = if bound ~= nil then scoped.vars[bound] else nil end
        if v ~= nil and v.module ~= "" then
          table.insert(reads, { var = v.id, module = v.module, name = node.name, line = line, token = Node.base(node).first })
        end
      elseif (object.kind == "Call") then
        local callee = object.callee
        local only = object.args[1]
        if (callee.kind == "Name") and callee.text == "require" and callee.binding == nil and #object.args == 1 and
            only ~= nil and (only.kind == "String") then
          table.insert(reads, { var = 0, module = only.value, name = node.name, line = line, token = Node.base(node).first })
        end
      end
    end
  end)
  for _, read in ipairs(reads) do
    local ended = ends[read.var]
    if read.var == 0 or ended == nil or read.token <= ended then
      member(read.module, read.name, read.line)
    end
  end
  return bindings
end

function Lexical.in_scope(bindings: {Lexical.Binding}, y: integer, x: integer, heading: boolean): {string: string}
  local at = Lexical.position(y, x)
  local line = Lexical.position(y, 0)
  local out: mut {string: string} = {}
  local from: mut {string: integer} = {}
  for _, each in ipairs(bindings) do
    local seen = each.from <= at or (heading and each.head == line)
    local prior = from[each.name]
    if seen and at <= each.to and (prior == nil or each.from >= prior) then
      out[each.name] = each.module
      from[each.name] = each.from
    end
  end
  return out
end

return Lexical
