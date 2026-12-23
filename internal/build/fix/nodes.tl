--- The nodes of a parsed source in one list, for the layers of the Teal formatter that read the tree
--- ([`internal.build.fix.roles`], [`internal.build.fix.blocks`], [`internal.build.fix.continuation`] and
--- [`internal.build.fix.breaks`]): the tree is walked once ([`Ast.children`]) and each layer reads the list.
---
--- The list is breadth first: a node comes after its parent, and the children of a node are neighbours, in source order.
local Ast = require("lang.ast")

local record Nodes
  record Listed
    chunk: Ast.Chunk
    --- The nodes, the chunk first.
    nodes: {Ast.Node}
    --- For each node, the place of its parent in `nodes`: 0 for the chunk.
    parents: {integer}
    --- For each node, its children. Nodes with none share one empty list.
    kids: {{Ast.Node}}
    --- For each node, the place its first child has in `nodes`, or would have: child `k` is at `firsts[at] + k - 1`.
    firsts: {integer}
  end

  --- The nodes of `chunk`.
  of: function(chunk: Ast.Chunk): Listed
end

--- The children of a node that has none.
local NONE <const>: {Ast.Node} = {}

function Nodes.of(chunk: Ast.Chunk): Nodes.Listed
  local nodes: mut {Ast.Node} = { chunk }
  local parents: mut {integer} = { 0 }
  local kids: mut {{Ast.Node}} = {}
  local firsts: mut {integer} = {}
  local parent = 0
  local found: mut {Ast.Node}? = nil
  local function take(child: Ast.Node)
    local list = found
    if list == nil then
      found = { child }
    else
      list[#list + 1] = child
    end
    nodes[#nodes + 1] = child
    parents[#parents + 1] = parent
  end
  -- The list grows as it is read, until the last node adds no child.
  for at, node in ipairs(nodes) do
    parent, found = at, nil
    firsts[at] = #nodes + 1
    Ast.children(node, take)
    kids[at] = found or NONE
  end
  return { chunk = chunk, nodes = nodes, parents = parents, kids = kids, firsts = firsts }
end

return Nodes
