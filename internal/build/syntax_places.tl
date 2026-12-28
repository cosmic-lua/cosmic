--- Finds where a source file declares types and type members that another module can name, reading them from the
--- syntax tree. This produces the `places` rows ([`internal.build.work`]) that `cosmic lsp` go-to-definition queries
--- ([`internal.build.lsp.source`]'s `places`) instead of re-reading the module, and also reads from an open
--- document's text when it differs from the staged file ([`internal.build.lsp.definition`]).
---
--- A symbol is the dotted path from the top of the module: a type `R`, a nested type `R.Inner`, a field or method
--- `R.f`, an enum value `Color.red`, or a `function R.f` statement that adds to `R` outside its declaration. A type
--- declared in a `do` block of the module uses the path from that block. Declared members come before `function`
--- statements, so the first place for a symbol is its declaration rather than an addition to it.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Node = require("lang.syntax_node")

local record Places
  --- What a place declares.
  enum Form
    "type"
    "field"
    "method"
    "function"
    "value"
  end

  --- A declaration: its dotted `symbol`, and its name token in the chunk at 1-based `line` and byte `column`
  --- (matching [`lang.lexer`]), `length` bytes long.
  record Found
    symbol: string
    kind: Form
    token: integer
    line: integer
    column: integer
    length: integer
    --- True if the name's protocol character ([`internal.build.lsp.lines`]) equals its byte column minus one in
    --- either encoding: its line holds only ASCII, and no line break before it is counted as two by the protocol and
    --- one by the lexer (an "\n" followed by a "\r"). Always false if `found` received no text.
    plain: boolean
  end

  --- Returns every declaration in `chunk` (the syntax tree of `text`), in lookup order so the first entry for a
  --- symbol wins. Without `text`, no place is `plain`.
  found: function(chunk: Ast.Chunk, text?: string): {Found}

  --- Returns the declarations of the type declared by the node with id `id` anywhere in `chunk` (including inside a
  --- function body), with symbols rooted at the type's own name (`R`, `R.f`). This matches the type that lowering
  --- names with the module, `@`, and `id` ([`lang.declarations`]) to distinguish it from another type of the same
  --- name. Returns an empty list if no such type exists. No place is `plain`: the tree is the document's own, and its
  --- positions are the checker's.
  within: function(chunk: Ast.Chunk, id: integer): {Found}
end

local type Declared = Node.Declared

--- Returns the places collected from `chunk`, an `add` function, and a function that adds the type `held` at `symbol`
--- (its name, members, enum values, and nested types). Places are `plain` ([`Places.Found`]) only when `text` is
--- given.
local function collector(chunk: Ast.Chunk, text?: string): {Places.Found}, function(string, Places.Form, integer),
    function(Declared, string)
  local tokens = chunk.tokens
  local out: mut {Places.Found} = {}
  -- The first byte of the first "\n\r": a line that starts after it is numbered differently by the protocol.
  local doubled = 0
  if text ~= nil then doubled = text:find("\n\r", 1, true) or (#text + 1) end
  local ascii: mut {integer:boolean} = {}
  --- Returns true if line `y` is plain ([`Places.Found`]'s `plain`).
  local function plain_line(y: integer): boolean
    if text == nil then return false end
    local held = ascii[y]
    if held ~= nil then return held end
    local start = tokens.line[y]
    local stop = tokens.line[y + 1]
    local result = start ~= nil and start <= doubled
    if result and start ~= nil then
      local last = #text
      if stop ~= nil then last = stop - 1 end
      result = text:sub(start, last):find("[\128-\255]") == nil
    end
    ascii[y] = result
    return result
  end
  --- Adds the declaration of `symbol` whose name is the token `token`.
  local function add(symbol: string, kind: Places.Form, token: integer)
    local found: Places.Found = { symbol = symbol, kind = kind, token = token, line = Lexer.y(tokens, token),
      column = Lexer.x(tokens, token), length = Lexer.length(tokens, token), plain = plain_line(Lexer.y(tokens, token)) }
    out[#out + 1] = found
  end
  local function add_type(held: Declared, symbol: string)
    add(symbol, "type", held.name.first)
    for _, value in ipairs(held.values) do
      add(symbol .. "." .. value.value, "value", value.first)
    end
    for _, member in ipairs(held.members) do
      if member.kind == "FieldDecl" then
        add(symbol .. "." .. member.name.name, "field", member.name.first)
      elseif member.kind == "Method" then
        add(symbol .. "." .. member.name.name, "method", member.name.first)
      else
        local nested = Node.declared(member)
        if nested ~= nil then add_type(nested, symbol .. "." .. nested.name.name) end
      end
    end
  end
  return out, add, add_type
end

function Places.found(chunk: Ast.Chunk, text?: string): {Places.Found}
  local out, add, add_type = collector(chunk, text)
  --- Adds the types of `stats`, and of the `do` blocks in them.
  local function add_types(stats: {Ast.Stat})
    for _, stat in ipairs(stats) do
      if stat.kind == "Do" then
        add_types(stat.body.stats)
      else
        local held = Node.declared(stat)
        if held ~= nil then add_type(held, held.name.name) end
      end
    end
  end
  --- Adds the `function R.f` statements of `stats`, and of the `do` blocks in them. A bare `function f` declares no
  --- member, and a longer path does not parse.
  local function add_functions(stats: {Ast.Stat})
    for _, stat in ipairs(stats) do
      if stat.kind == "Function" and #stat.path >= 2 then
        local names: mut {string} = {}
        for _, part in ipairs(stat.path) do
          names[#names + 1] = part.text
        end
        local last = stat.path[#stat.path]
        if last ~= nil then add(table.concat(names, "."), "function", last.first) end
      elseif stat.kind == "Do" then
        add_functions(stat.body.stats)
      end
    end
  end
  add_types(chunk.body.stats)
  add_functions(chunk.body.stats)
  return out
end

function Places.within(chunk: Ast.Chunk, id: integer): {Places.Found}
  local out, add, add_type = collector(chunk)
  Ast.any(chunk, function(node: Ast.Node): boolean
    if node.kind == "Block" then
      for _, stat in ipairs(node.stats) do
        local held = Node.declared(stat)
        if held ~= nil and stat.id == id then
          add_type(held, held.name.name)
          -- `function R.f` statements in the same block as the type add to it, as at the top of a module.
          for _, other in ipairs(node.stats) do
            if other.kind == "Function" and #other.path >= 2 then
              local names: mut {string} = {}
              for _, part in ipairs(other.path) do
                names[#names + 1] = part.text
              end
              local last = other.path[#other.path]
              if names[1] == held.name.name and last ~= nil then
                add(table.concat(names, "."), "function", last.first)
              end
            end
          end
          return true
        end
      end
    end
    return false
  end)
  return out
end

return Places
