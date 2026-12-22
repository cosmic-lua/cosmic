--- Sources and patterns that must parse. Test support.

local Ast = require("lang.ast")
local Node = require("internal.build.syntax_node")
local Match = require("internal.build.syntax_match")

local record syntax_fixture
end

--- The syntax tree of `source`, which must parse.
function syntax_fixture.parsed(source: string): Ast.Chunk
  local chunk, why = Node.parse(source, "t.tl")
  return (assert(chunk, why))
end

--- The pattern `source` compiles to, which must.
function syntax_fixture.pattern(source: string): Match.Pattern
  local pattern, why = Match.compile(source)
  return (assert(pattern, why))
end

return syntax_fixture
