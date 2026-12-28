--- Computes the digest of a node and everything it leads to, even when nodes form cycles: for example, a module and
--- what it requires ([`internal.build.plans`]), or a part of a module and what it names
--- ([`internal.build.compile_reads`]). Each node is digested from its own text and the digests of what it leads to,
--- so digesting a whole graph takes one walk.
local Hash = require("cosmic.hash")

local record GraphDigest
  record Node
    --- The node's own text. It names each node it leads to by something in that node's text too, so which node leads
    --- to which is not lost when [`GraphDigest.of`] computes the digests of a circle.
    mut text: string
    --- Function that returns the nodes this node leads to when the node is walked.
    mut leads?: function(): {Node}?, string
    --- The nodes `leads` found.
    mut to: {Node}
    --- The digest of this node and all nodes it leads to, once computed.
    mut digest?: string
    --- The node's position in the walk and the lowest position it leads back to. Both are 0 before the node is
    --- walked.
    mut place: integer
    mut low: integer
  end

  --- Returns a node with `text` that leads nowhere until its `leads` or `to` field is set.
  node: function(text: string): Node

  --- Returns the digest of `root` and all nodes it leads to, storing the digest on each walked node. Nodes that lead
  --- back to each other are grouped together (Tarjan's strongly connected components) and share one digest. That
  --- digest combines their texts and the digests of nodes they lead to outside the group, each as a sorted set, so
  --- the result is the same regardless of which node the walk starts from. Returns nil and an error message if
  --- `leads` fails.
  of: function(root: Node): string?, string
end

function GraphDigest.node(text: string): GraphDigest.Node
  return { text = text, to = {}, place = 0, low = 0 }
end

function GraphDigest.of(root: GraphDigest.Node): string?, string
  local count = 0
  local stack: mut {GraphDigest.Node} = {}
  local function visit(node: GraphDigest.Node): boolean, string
    count = count + 1
    node.place, node.low = count, count
    stack[#stack + 1] = node
    local leads = node.leads
    if leads ~= nil then
      local found, trouble = leads()
      if found == nil then return false, trouble end
      node.to = found
    end
    for _, to in ipairs(node.to) do
      if to.digest == nil then
        if to.place == 0 then
          local ok, why = visit(to)
          if not ok then return false, why end
          node.low = math.min(node.low, to.low)
        else
          node.low = math.min(node.low, to.place)
        end
      end
    end
    if node.low < node.place then return true, "" end
    -- `node` is the first visited node of a circle, usually a single node. The circle is `node` and every node above
    -- it on the stack.
    local circle: mut {GraphDigest.Node} = {}
    local texts: mut {string} = {}
    local digests: mut {string} = {}
    local listed: mut {string: boolean} = {}
    local member: GraphDigest.Node
    repeat
      member = assert(table.remove(stack))
      circle[#circle + 1] = member
      texts[#texts + 1] = member.text
      for _, to in ipairs(member.to) do
        local made = to.digest
        if made ~= nil and listed[made] == nil then
          listed[made] = true
          digests[#digests + 1] = made
        end
      end
    until member == node
    table.sort(texts)
    table.sort(digests)
    local digest = Hash.hex_sha256(table.concat(texts, "\0\n") .. "\0\0\n" .. table.concat(digests, "\n"))
    for _, one in ipairs(circle) do
      one.digest = digest
      -- Everything `one` leads to is now in its digest, so nothing walks it again.
      one.leads, one.to = nil, {}
    end
    return true, ""
  end
  if root.digest == nil then
    local ok, why = visit(root)
    if not ok then return nil, why end
  end
  return root.digest, ""
end

return GraphDigest
