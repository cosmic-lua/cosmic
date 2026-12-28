--- Sources and patterns that must parse. Test support.

local Ast = require("lang.ast")
local Node = require("lang.syntax_node")
local Match = require("lang.syntax_match")

local record syntax_fixture
end

--- Parses `source` and returns its syntax tree; raises if `source` does not parse.
function syntax_fixture.parsed(source: string): Ast.Chunk
  local chunk, why = Node.parse(source, "t.tl")
  return (assert(chunk, why))
end

--- Compiles `source` and returns its pattern; raises if compilation fails.
function syntax_fixture.pattern(source: string): Match.Pattern
  local pattern, why = Match.compile(source)
  return (assert(pattern, why))
end

return syntax_fixture
