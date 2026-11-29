--- Where a source declares the types and the members of types that another module can name, read off its syntax tree: the
--- rows of `places` ([`build.work`]), which `cosmic lsp`'s go to definition looks a declaration up in
--- ([`build.lsp.source`]'s `places`) in place of reading the module again, and which it reads off the text of an open
--- document that differs from the staged file ([`build.lsp.definition`]).
---
--- A symbol is the dotted path from the top of the module: a type `R`, one nested in it `R.Inner`, a field or method `R.f`, an
--- enum's value [`Color.red`], and a `function R.f` statement, which adds to the type `R` outside its declaration. A type
--- declared in a `do` block of the module has the path from that block. Declared members come before the `function` statements, so that the first of
--- a symbol's places is the one a declaration gives and not an addition to it.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")

local record Places
  --- What a place declares.
  enum Form
    "type"
    "field"
    "method"
    "function"
    "value"
  end

  --- One declaration: its dotted `symbol`, and its name's token in the chunk, at `line` and `column` (1-based, a column
  --- counts bytes, as [`lang.lexer`] does) and `length` bytes long.
  record Found
    symbol: string
    kind: Form
    token: integer
    line: integer
    column: integer
    length: integer
    --- Whether the name's protocol character ([`build.lsp.lines`]) is its byte column less one, in the units of either
    --- encoding: its line holds only ASCII, and no break before it is counted as two by the protocol and as one by the lexer
    --- (an "\n" followed by a "\r"). Always false where `found` was given no text.
    plain: boolean
  end

  --- Every declaration of `chunk`, the tree of `text`, in the order they are looked up in: the first of a symbol is the one
  --- that stands. Without the `text` no place is `plain`.
  found: function(chunk: Ast.Chunk, text?: string): {Found}

  --- The declarations of the type that the node with id `id` declares, wherever it stands in `chunk` (inside a function
  --- body too), with symbols from the type's own name (`R`, `R.f`): the type the lowering names by the module and `@` and
  --- that id ([`lang.declarations`]), which tells it from another of its name. Empty where no such type stands. No place is
  --- `plain`: the tree is the document's own, whose positions are the checker's.
  within: function(chunk: Ast.Chunk, id: integer): {Found}
end

--- What a type declaration holds that a symbol is made of: its name and its members.
local record Declared
  name: Ast.Binding
  members: {Ast.Member}
  values: {Ast.EnumValue}
end

--- What the node `n` declares if it declares a type, nil for anything else.
local function declared(n: Ast.Node): Declared?
  if n.kind == "Record" then
    return { name = n.name, members = n.members, values = {} }
  elseif n.kind == "Interface" then
    return { name = n.name, members = n.members, values = {} }
  elseif n.kind == "Class" then
    return { name = n.name, members = n.members, values = {} }
  elseif n.kind == "Enum" then
    return { name = n.name, members = {}, values = n.values }
  elseif n.kind == "Alias" then
    return { name = n.name, members = {}, values = {} }
  elseif n.kind == "Import" then
    return { name = n.name, members = {}, values = {} }
  end
  return nil
end

--- The places read off `chunk` so far, and the function that adds the type `held` at `symbol` to them: its name, its
--- members and enum values, and the types nested in it. Places are `plain` ([`Places.Found`]) where the `text` of the tree is given.
local function collector(chunk: Ast.Chunk, text?: string): {Places.Found}, function(string, Places.Form, integer),
    function(Declared, string)
  local tokens = chunk.tokens
  local out: mut {Places.Found} = {}
  -- The first byte of the first "\n\r": a line that starts after it is numbered differently by the protocol.
  local doubled = 0
  if text ~= nil then doubled = text:find("\n\r", 1, true) or #text + 1 end
  local ascii: mut {integer:boolean} = {}
  --- Whether line `y` is plain ([`Places.Found`]'s `plain`).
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
        local nested = declared(member)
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
        local held = declared(stat)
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
  local pending: mut {Ast.Node} = { chunk }
  while #pending > 0 do
    local node = assert(pending[#pending])
    pending[#pending] = nil
    if node.kind == "Block" then
      for _, stat in ipairs(node.stats) do
        local held = declared(stat)
        if held ~= nil and stat.id == id then
          add_type(held, held.name.name)
          -- The `function R.f` statements of the block the type is declared in add to it, as at the top of a module.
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
          return out
        end
      end
    end
    Ast.children(node, function(child: Ast.Node) pending[#pending + 1] = child end)
  end
  return out
end

return Places
