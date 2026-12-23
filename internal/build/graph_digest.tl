--- The digest of a thing and of all it leads to, where things may lead to one another in circles: a module and what it
--- requires ([`internal.build.plans`]), or a part of one and what it names ([`internal.build.compile_reads`]). Each is
--- digested from its own text and the digests of what it leads to, so the digests of a whole graph cost one walk of it.
local Hash = require("cosmic.hash")

local record GraphDigest
  record Node
    --- What it is itself. It names each node it leads to by something that node's text has too, so that which leads to which
    --- is not lost where the digests of a circle are made ([`GraphDigest.of`]).
    mut text: string
    --- What it leads to, found when it is walked.
    mut leads?: function(): {Node}?, string
    --- What `leads` found.
    mut to: {Node}
    --- The digest of it and all it leads to, once made.
    mut digest?: string
    --- Its place in the walk, and the least place it leads back to; 0 before it is walked.
    mut place: integer
    mut low: integer
  end

  --- A node of `text` that leads nowhere until its `leads` or `to` is set.
  node: function(text: string): Node

  --- The digest of `root` and all it leads to, kept in each node walked. Nodes that lead back to each other are found
  --- together (Tarjan's strongly connected components) and share one digest: of their own texts and the digests of what they
  --- lead to outside, each as a sorted set, which says the same from whichever the walk begins. Nil and why where `leads`
  --- says why.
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
    -- `node` is the first met of a circle, most often of one: it and all above it on the stack.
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
      -- What it leads to is in the digest: nothing walks it again.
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
