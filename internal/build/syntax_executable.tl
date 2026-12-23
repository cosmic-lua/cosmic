--- Which lines of a module's own source could ever run: the denominator of a coverage percentage. It reads the
--- syntax tree, which tells a statement from a blank line, a comment or a bare `end`, where a scan of the text cannot.
--- A parse writes its result ([`internal.build.syntax_derivation`]), and coverage reads it ([`internal.build.coverage.syntax_lines`]).
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Node = require("internal.build.syntax_node")
local type Scopes = require("lang.scopes")

local record Executable
  --- The set of executable lines of `chunk`: the line each statement of a block starts on, at any depth (a block
  --- inside a function, an `if` or a loop counts, not only the chunk's own), except a type declaration the code
  --- generator writes no Lua for. `scoped` is the scopes of `chunk` ([`Node.scope`]), which say what reads a name.
  of_chunk: function(chunk: Ast.Chunk, scoped: Scopes.Scoped): {integer: boolean}

  --- [`Executable.of_chunk`] of `source`, a file named `name`; nil and why where the source does not parse.
  of_source: function(source: string, name: string): {integer: boolean}?, string

  --- `lines` as the `executable` table holds them: ascending, joined by single spaces.
  joined: function(lines: {integer: boolean}): string
end

--- Whether [`lang.codegen`] writes Lua for `stat`: a class always, a record, an integer enum and a `local type` import
--- where the program reads or assigns the name as a value, an alias, an interface and an enum of strings never. The
--- generator is not asked, since every parse would then be keyed by its code.
local function writes_lua(stat: Ast.Stat, scoped: Scopes.Scoped): boolean
  if stat.kind == "Alias" or stat.kind == "Interface" then return false end
  if (stat.kind == "Enum") and stat.numeric ~= true then return false end
  if (stat.kind == "Record") or (stat.kind == "Enum") or (stat.kind == "Import") then
    local var = scoped.vars[stat.name.id]
    return var ~= nil and (#var.reads > 0 or #var.writes > 0)
  end
  return true
end

function Executable.of_chunk(chunk: Ast.Chunk, scoped: Scopes.Scoped): {integer: boolean}
  local out: mut {integer: boolean} = {}
  Node.walk(chunk, function(node: Ast.Node)
    if (node.kind == "Block") then
      for _, stat in ipairs(node.stats) do
        if writes_lua(stat, scoped) then
          local base = Node.base(stat)
          local y = assert(chunk.tokens.y[base.first], "every token has a line")
          -- Lua attributes a closure to the line its body ends on, and a `local function` is nothing but that closure:
          -- its own first line never runs. (`function M.f` is pinned to its first line by the assignment Lua fixes
          -- there.)
          if (stat.kind == "LocalFunction") then
            y = Lexer.yend(chunk.tokens, base.last)
          end
          out[y] = true
        end
      end
    end
  end)
  return out
end

function Executable.of_source(source: string, name: string): {integer: boolean}?, string
  local chunk, why = Node.parse(source, name)
  if chunk == nil then
    return nil, why
  end
  return Executable.of_chunk(chunk, Node.scope(chunk, name)), ""
end

function Executable.joined(lines: {integer: boolean}): string
  local numbers: mut {integer} = {}
  for line in pairs(lines) do
    numbers[#numbers + 1] = line
  end
  table.sort(numbers)
  local texts: mut {string} = {}
  for i, line in ipairs(numbers) do
    texts[i] = tostring(line)
  end
  return table.concat(texts, " ")
end

return Executable
