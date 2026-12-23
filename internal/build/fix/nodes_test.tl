--- [`internal.build.fix.nodes`] over tiny sources: every node of the tree once, each after its parent, with its children.
local Ast = require("lang.ast")
local Lexer = require("lang.lexer")
local Nodes = require("internal.build.fix.nodes")
local Parser = require("lang.parser")
local Test = require("cosmic.test")

Test.policy{}

--- The nodes of `source`, listed, and its chunk.
local function listed_of(source: string): Nodes.Listed, Ast.Chunk
  local parsed = Parser.parse(Lexer.lex(source, "f.tl"), "f.tl", "tl")
  assert(#parsed.errors == 0, source)
  return Nodes.of(parsed.chunk), parsed.chunk
end

local function test_the_list_holds_every_node_once_with_its_children()
  for _, source in ipairs({
      "", "x = 1", "local record R\n  a: {string: integer}\n  record I b: function(x: T): (A, B) end\nend",
      "local x = if a then { 1, k = f{ b } } else function(c: integer) return c end end",
      "match f() do | A a then g(a)\n| B b then for i = 1, 2 do h(i) end end",
  }) do
    local listed, chunk = listed_of(source)
    assert(listed.nodes[1] == chunk and listed.parents[1] == 0)
    -- The children of each node are the next places of the list, so none is listed twice.
    local next_place = 2
    for at, node in ipairs(listed.nodes) do
      assert(listed.firsts[at] == next_place, node.kind .. ": the place of its first child")
      local k = 0
      Ast.children(node, function(child: Ast.Node)
        k = k + 1
        assert(listed.nodes[next_place] == child and listed.kids[at]![k] == child and listed.parents[next_place] == at,
          "child " .. tostring(k) .. " of " .. node.kind)
        next_place = next_place + 1
      end)
      assert(#listed.kids[at]! == k, node.kind .. " has another child")
    end
    assert(next_place == #listed.nodes + 1, source)
  end
end
