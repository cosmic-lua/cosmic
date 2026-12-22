--- What the compile of a module reads of the modules it requires, as a digest: the parts of them its source names, what
--- those parts name in turn, and nothing else. A module's compile is keyed by it ([`internal.build.plans`]), so a
--- function added to a module that a thousand others require, or the type of one that few of them call, compiles again the
--- modules that name it and not the thousand.
---
--- What names what is read from the tokens and the syntax of each source alone ([`ShapeKey.reads`]), before anything is
--- checked, and errs toward reading more:
---
--- - `M.f`, where `M` is bound to a `require`, reads the part `f` of the module; a name that is no part of it (one from an
---   interface its record lists, or one it lacks) and any other use of `M` read the whole module. So a record a module
---   returns is read whole wherever it is the type of a value, whose every field a relation may read.
--- - A part reads the parts of its own module that its declaration names, by the name alone, and the parts of others as a
---   source does. A name none has leads nowhere; a part given that name later is read from then on. Where a name is
---   declared twice, which declarations come before the part is in its digest.
--- - A module the source requires is read for its first part whether or not the source names it.
--- - The first part, the head of the record a module returns, its metamethods and the statements that declare no name, is
---   read with any other.
---
--- The order in which a source requires modules is not read: modules that require one another, as declaration files may, are
--- lowered in one order whichever is asked for first ([`internal.build.driver`]). The sources of all of them are read with
--- any part of one.
---
--- A declaration file, a module of the program's own standard library and a source that did not parse are read whole, with
--- the whole of every module they require.
local Hash = require("cosmic.hash")

local record CompileReads
  --- A source, as the walk needs it.
  record Source
    --- What stands for its whole text: its slot, its kind and its hash.
    line: string
    requires: {string}
    --- [`ShapeKey.reads`]'s text; one with no line `u`, or "", for a source that is read whole.
    reads: string
  end

  --- The source a slot names, by the name it was written as; nil and "" where there is none, nil and why where it cannot be
  --- read.
  type Resolve = function(slot: string, name: string): Source?, string

  --- What gives the digest of the module at a slot: its own source and all it reads. What it makes of a part is kept for
  --- the next module, so the digests of a tree cost one walk of it.
  over: function(resolve: Resolve): function(slot: string, name: string): string?, string
end

--- The modules whose `fill` the build writes into a call of a function that takes a template
--- ([`internal.build.template_lower`]), which the source with the call does not name. The type of the function's parameter is
--- a member of one of them, so what reads any member of one reads the whole of it.
---
--- Each has the parts of other modules, as `module member` or `module *`, that the function written there may name
--- ([`cosmic.template.codegen`]), which the source does not name either.
local FILLS: {string: {string}} = {
  ["cosmic.template"] = { "cosmic.html filled" },
  ["cosmic.template.html"] = { "cosmic.template.slots *", "cosmic.html SafeHtml", "cosmic.html SafeAttr", "cosmic.html SafeUrl",
    "cosmic.html SafeUrlPart", "cosmic.html SafeJson", "cosmic.html SafeSelector", "cosmic.html SafeTrigger",
    "cosmic.html SafeResourceUrl" },
}

--- A thing a compile reads: a part of a module, or the whole of one.
local record Node
  --- What it is itself, less what it leads to.
  text: string
  --- What it leads to, found when it is walked.
  mut leads?: function(): {Node}?, string
  --- What `leads` found.
  mut to: {Node}
  --- The digest of it and all it leads to, once made.
  mut digest?: string
  --- Its place in the walk, and the least place it leads back to ([`digest_of`]); 0 before it is walked.
  mut place: integer
  mut low: integer
end

--- A module as the walk holds it.
local record Held
  --- The whole of it.
  whole: Node
  --- What is read of it with anything else: its first part, or the whole where it is read whole.
  head: Node
  --- Its parts, by each name; none for a module that is read whole.
  named: mut {string: mut {Node}}
end

local function node_of(text: string): Node
  return { text = text, to = {}, place = 0, low = 0 }
end

--- The modules that the checker reads for `source`: those it requires, and those its templates' stages name, which the build
--- writes a `require` of.
local function led_to(source: CompileReads.Source): {string}
  local line = ("\n" .. source.reads):match("\ns\t([^\n]*)")
  if line == nil then return source.requires end
  local out: mut {string} = {}
  for _, name in ipairs(source.requires) do
    out[#out + 1] = name
  end
  for name in line:gmatch("[^\t]+") do
    out[#out + 1] = name
  end
  return out
end

--- The words of `text` between tabs, from the field `from`.
local function fields_of(text: string): {string}
  local out: mut {string} = {}
  for field in (text .. "\t"):gmatch("([^\t]*)\t") do
    out[#out + 1] = field
  end
  return out
end

--- The digest of `root` and all it leads to. Parts name one another in circles (a record whose field is a function that
--- takes one), so the nodes that lead back to each other are found together (Tarjan's strongly connected components) and
--- share one digest: of their own texts and the digests of what they lead to outside, each as a sorted set, which says the
--- same from whichever the walk begins. Which node leads to which is not lost in the sets: a node's text names what it leads
--- to ([`CompileReads.over`]'s `read`), and what it leads to has that name in its own. Nil and why where a module cannot be read.
local function digest_of(root: Node): string?, string
  local count = 0
  local stack: mut {Node} = {}
  local function visit(node: Node): boolean, string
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
    -- `node` is the first met of a circle: it and all above it on the stack.
    local circle: mut {Node} = {}
    local texts: mut {string} = {}
    local member: Node
    repeat
      member = assert(table.remove(stack))
      circle[#circle + 1] = member
      texts[#texts + 1] = member.text
    until member == node
    local outside: mut {string: boolean} = {}
    for _, one in ipairs(circle) do
      for _, to in ipairs(one.to) do
        local made = to.digest
        if made ~= nil then outside[made] = true end
      end
    end
    local digests: mut {string} = {}
    for digest in pairs(outside) do
      digests[#digests + 1] = digest
    end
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

function CompileReads.over(resolve: CompileReads.Resolve): function(slot: string, name: string): string?, string
  local modules: mut {string: Held} = {}
  --- The module a name stands for, once `held` is made.
  local record Reading
    mut held: function(name: string): Held?, string
  end
  local reading: Reading = { held = function(_: string): Held?, string return nil, "" end }

  --- What the circle each module is in adds to its nodes, by its name.
  local circles: mut {string: string} = {}
  local places: mut {string: integer} = {}
  local stack: mut {string} = {}
  local count = 0
  --- Finds the circles of `name` and all it requires (Tarjan's), and gives the least place of the stack it leads back to;
  --- nil where its circle is found.
  local function find_circles(name: string): integer?
    if circles[name] ~= nil then return nil end
    local met = places[name]
    if met ~= nil then return met end
    count = count + 1
    local own = count
    local low = own
    places[name] = own
    stack[#stack + 1] = name
    -- One that cannot be read is refused where it is read.
    local source, _ = resolve(name, name)
    if source ~= nil then
      for _, required in ipairs(led_to(source)) do
        low = math.min(low, find_circles(required) or low)
      end
    end
    if low == own then
      local members: mut {string} = {}
      local member: string
      repeat
        member = assert(table.remove(stack))
        members[#members + 1] = member
      until member == name
      table.sort(members)
      local text = ""
      if #members > 1 then
        local lines: mut {string} = { "circle" }
        for _, one in ipairs(members) do
          local held, _ = resolve(one, one)
          lines[#lines + 1] = if held ~= nil then held.line else one end
        end
        text = table.concat(lines, "\n") .. "\n"
      end
      for _, one in ipairs(members) do
        circles[one] = text
      end
    end
    return low
  end

  --- The sources of the modules that the module `name` requires and that require it, and its own; "" for none. Such modules
  --- are lowered together, in the order of their names ([`internal.build.driver`]), and an alias of one is lowered where the
  --- first of them names it, in a body too, which decides what an alias that is too deep or reaches itself is. So the whole
  --- of each is read with any part of one.
  local function circle_of(name: string): string
    local _ = find_circles(name)
    return circles[name] or ""
  end

  --- The nodes `reads` names, each `module member` or `module *`.
  local function outside(reads: {string}, from: integer, out: mut {Node}): boolean, string
    for i = from, #reads do
      local module, member = assert(reads[i]):match("^(%S+) (%S+)$")
      if module ~= nil and member ~= nil then
        local held, trouble = reading.held(module)
        if held == nil then return false, trouble end
        for _, node in ipairs(held.named[member] or { held.whole }) do
          out[#out + 1] = node
        end
      end
    end
    return true, ""
  end

  --- The whole of each module `requires` names.
  local function wholes(requires: {string}): mut {Node}?, string
    local out: mut {Node} = {}
    for _, name in ipairs(requires) do
      local held, trouble = reading.held(name)
      if held == nil then return nil, trouble end
      out[#out + 1] = held.whole
    end
    return out, ""
  end

  local function read(name: string): Held?, string
    local source, trouble = resolve(name, name)
    if source == nil then
      -- A module there is none of is held as that, so that one added is read.
      if trouble ~= "" then return nil, trouble end
      local none = node_of("none\n" .. name)
      return { whole = none, head = none, named = {} }, ""
    end
    local requires = led_to(source)
    local circle = circle_of(name)
    if source.reads:sub(1, 2) ~= "u\t" then
      local whole = node_of(circle .. source.line)
      whole.leads = function(): {Node}?, string return wholes(requires) end
      return { whole = whole, head = whole, named = {} }, ""
    end
    local parts: mut {Node} = {}
    local ordered: mut {string} = {}
    for names in ("\n" .. source.reads):gmatch("\np\t([^\t\n]*)") do
      ordered[#ordered + 1] = names
    end
    -- Its parts are what it leads to, a set, so their order is in its text.
    local whole = node_of(circle .. "whole\n" .. name .. "\n" .. table.concat(ordered, "\n"))
    local named: mut {string: mut {Node}} = {}
    local by_member = false
    local first: Node? = nil
    for line in source.reads:gmatch("[^\n]+") do
      local fields = fields_of(line)
      local kind = fields[1]
      if kind == "r" then
        by_member = true
      elseif kind == "p" then
        local names, inside = fields[2] or "", fields[4] or ""
        local node = node_of(circle .. "part\n" .. name .. "\n" .. line)
        parts[#parts + 1] = node
        for one in names:gmatch("%S+") do
          local list = named[one] or {}
          named[one] = list
          list[#list + 1] = node
        end
        local head = first
        first = first or node
        node.leads = function(): {Node}?, string
          local out: mut {Node} = {}
          if head ~= nil then out[1] = head end
          for one in inside:gmatch("%S+") do
            if one == "*" then
              out[#out + 1] = whole
            else
              for _, other in ipairs(named[one] or {}) do
                out[#out + 1] = other
              end
            end
          end
          local ok, why = outside(fields, 5, out)
          if not ok then return nil, why end
          return out, ""
        end
      end
    end
    local fills = FILLS[name]
    if fills ~= nil then
      local written = node_of("fills")
      written.leads = function(): {Node}?, string
        local out: mut {Node} = {}
        local ok, why = outside(fills, 1, out)
        if not ok then return nil, why end
        return out, ""
      end
      parts[#parts + 1] = written
    end
    whole.to = parts
    return { whole = whole, head = first or whole, named = if by_member and fills == nil then named else {} end }, ""
  end

  reading.held = function(name: string): Held?, string
    local held = modules[name]
    if held ~= nil then return held, "" end
    local made, trouble = read(name)
    if made == nil then return nil, trouble end
    modules[name] = made
    return made, ""
  end

  return function(slot: string, name: string): string?, string
    local source, trouble = resolve(slot, name)
    if source == nil then
      return nil, if trouble ~= "" then trouble else "there is no module " .. name end
    end
    local requires = led_to(source)
    local uses = source.reads:match("^u\t([^\n]*)")
    local root = node_of(circle_of(name) .. source.line)
    root.leads = function(): {Node}?, string
      if uses == nil then
        local all, whole_trouble = wholes(requires)
        if all == nil then return nil, whole_trouble end
        return all, ""
      end
      local out: mut {Node} = {}
      local ok, why = outside(fields_of(uses), 1, out)
      if not ok then return nil, why end
      -- A module it requires and never names is still one there must be.
      for _, required in ipairs(requires) do
        local held, held_trouble = reading.held(required)
        if held == nil then return nil, held_trouble end
        out[#out + 1] = held.head
      end
      return out, ""
    end
    return digest_of(root)
  end
end

return CompileReads
