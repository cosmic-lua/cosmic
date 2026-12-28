--- Computes a digest of what compiling a module reads from the modules it requires: the parts its source names, what
--- those parts name in turn, and nothing else. A module's compile is keyed by this digest ([`internal.build.plans`]).
--- Adding a function to a module that a thousand others require, or changing the type of a function few of them call,
--- recompiles only the modules that name it and not all thousand.
---
--- Which names reference which parts is read from the tokens and syntax of each source alone ([`ShapeKey.reads`]),
--- before checking, and errs toward reading more:
---
--- - `M.f`, where `M` is bound to a `require`, reads part `f` of that module. A name that is not a part of the module
---   (a name from an interface its record lists, or a name it lacks) and any other use of `M` read the whole module.
---   So a record a module returns is read whole wherever it is the type of a value, whose every field a relation may
---   read.
--- - A part reads the parts of its own module that its declaration names (by name alone), and the parts of other
---   modules in the same way a source does. A name no part has leads nowhere; if a part is given that name later, it
---   is read from then on. If a name is declared twice, which declarations come before the part is included in its
---   digest.
--- - A module the source requires is read for its first part whether or not the source names it.
--- - The first part (the head of the record a module returns, its metamethods, and statements that declare no name)
---   is read whenever any other part is read.
---
--- The order in which a source requires modules is not read. Modules that require one another, as declaration files
--- may, are lowered in one order regardless of which is requested first ([`lang.driver`]). Reading any part of one of
--- those modules reads the sources of all of them.
---
--- A declaration file, a module of the program's own standard library and a source that did not parse are read whole,
--- with the whole of every module they require.
local GraphDigest = require("internal.build.graph_digest")

local record CompileReads
  --- Source data for a module that the checker can load by one name, as the walk needs it.
  record Source
    --- Represents the module's whole text: its name, and the kind and hash of each source for the name (two if a
    --- module has a declaration beside it).
    line: string
    requires: {string}
    --- The text from [`ShapeKey.reads`], or "" for a source that is read whole.
    reads: string
  end

  --- Returns the source for `name`. Returns nil and "" if none exists, or nil and an error message if it cannot be
  --- read.
  type Resolve = function(name: string): Source?, string

  --- Returns a function that computes the digest of a module by name from its own source and everything it reads.
  --- Intermediate results for each part are cached for later modules, so digesting a tree takes one walk.
  over: function(resolve: Resolve): function(name: string): string?, string
end

--- Modules whose `fill` the build injects into calls to functions taking a template ([`lang.template_lower`]), even
--- though the calling source does not name them. The function's parameter type is a member of one of these modules,
--- so anything that reads any member of one reads the whole module.
---
--- Each value lists the tab-separated parts of other modules (`module member` or `module *`) that the injected
--- function may reference ([`cosmic.template.codegen`]), which the calling source does not name either.
local FILLS: {string: string} = {
  ["cosmic.template"] = "cosmic.template.slots filled",
  ["cosmic.template.html"] = table.concat({ "cosmic.template.slots *", "cosmic.html SafeHtml", "cosmic.html SafeAttr", "cosmic.html SafeUrl", "cosmic.html SafeUrlPart", "cosmic.html SafeJson", "cosmic.html SafeSelector", "cosmic.html SafeTrigger", "cosmic.html SafeResourceUrl" }, "\t"),
}

local type Node = GraphDigest.Node
local node_of = GraphDigest.node

--- A module as the walk holds it.
local record Held
  --- The whole module.
  whole: Node
  --- The node read whenever anything from this module is read: its first part, or the whole module if it is read
  --- whole.
  head: Node
  --- The module's parts keyed by name; empty for a module that is read whole.
  named: mut {string: mut {Node}}
end

function CompileReads.over(resolve: CompileReads.Resolve): function(name: string): string?, string
  local modules: mut {string: Held} = {}
  --- Holds the lookup function for a module by name, set once `held` is defined.
  local record Reading
    mut held: function(name: string): Held?, string
  end
  local reading: Reading = { held = function(_: string): Held?, string return nil, "" end }

  --- The text each module's circle adds to its nodes, keyed by module name.
  local circles: mut {string: string} = {}
  local places: mut {string: integer} = {}
  local stack: mut {string} = {}
  local count = 0
  --- Finds the circles of `name` and every module it requires using Tarjan's algorithm. Returns the lowest stack
  --- index `name` can reach, or nil once its circle is found.
  local function find_circles(name: string): integer?
    if circles[name] ~= nil then return nil end
    local met = places[name]
    if met ~= nil then return met end
    count = count + 1
    local own = count
    local low = own
    places[name] = own
    stack[#stack + 1] = name
    -- A module that cannot be read is refused when it is read.
    local source, _ = resolve(name)
    if source ~= nil then
      for _, required in ipairs(source.requires) do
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
          local held, _ = resolve(one)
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

  --- Returns the sources of `name` and every module that both requires `name` and is required by it, or "" if there
  --- are none. Such modules are lowered together in name order ([`lang.driver`]). An alias in one of them is lowered
  --- where the first module in that order names it, including inside a body, which determines when an alias is too
  --- deep or reaches itself. Because of this, reading any part of one module reads the whole of each.
  local function circle_of(name: string): string
    local _ = find_circles(name)
    return circles[name] or ""
  end

  --- The nodes read by each `module member` or `module *` entry seen so far.
  local pointed: mut {string: {Node}} = {}
  --- Adds to `out` the nodes named in `reads`, which is a tab-separated list of `module member` or `module *`
  --- entries.
  local function outside(reads: string, out: mut {Node}): boolean, string
    for one in reads:gmatch("[^\t]+") do
      local nodes = pointed[one]
      if nodes == nil then
        local module, member = one:match("^(%S+) (%S+)$")
        if module == nil or member == nil then
          nodes = {}
        else
          local held, trouble = reading.held(module)
          if held == nil then return false, trouble end
          nodes = held.named[member] or { held.whole }
        end
        pointed[one] = nodes
      end
      for _, node in ipairs(nodes) do
        out[#out + 1] = node
      end
    end
    return true, ""
  end

  --- Returns the whole node of each module named in `requires`, or nil and an error message if any cannot be read.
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
    local source, trouble = resolve(name)
    if source == nil then
      -- Hold a missing module as absent so that adding it later is read.
      if trouble ~= "" then return nil, trouble end
      local none = node_of("none\n" .. name)
      return { whole = none, head = none, named = {} }, ""
    end
    local requires = source.requires
    local circle = circle_of(name)
    if source.reads:sub(1, 2) ~= "u\t" then
      local whole = node_of(circle .. source.line)
      whole.leads = function(): {Node}?, string return wholes(requires) end
      return { whole = whole, head = whole, named = {} }, ""
    end
    local parts: mut {Node} = {}
    local ordered: mut {string} = {}
    local named: mut {string: mut {Node}} = {}
    local by_member = false
    local first: Node? = nil
    local whole = node_of("")
    local before = circle .. "part\n" .. name .. "\n"
    for line in source.reads:gmatch("[^\n]+") do
      local names = line:match("^p\t([^\t]*)")
      if line == "r" then
        by_member = true
      elseif names ~= nil then
        local node = node_of(before .. line)
        parts[#parts + 1] = node
        ordered[#ordered + 1] = names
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
          local inside, reads = line:match("^p\t[^\t]*\t[^\t]*\t?([^\t]*)\t?(.*)$")
          for one in (inside or ""):gmatch("%S+") do
            if one == "*" then
              out[#out + 1] = whole
            else
              for _, other in ipairs(named[one] or {}) do
                out[#out + 1] = other
              end
            end
          end
          local ok, why = outside(reads or "", out)
          if not ok then return nil, why end
          return out, ""
        end
      end
    end
    -- The parts it leads to form a set, so their order is recorded in its text.
    whole.text = circle .. "whole\n" .. name .. "\n" .. table.concat(ordered, "\n")
    local fills = FILLS[name]
    if fills ~= nil then
      local written = node_of("fills")
      written.leads = function(): {Node}?, string
        local out: mut {Node} = {}
        local ok, why = outside(fills, out)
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

  return function(name: string): string?, string
    local source, trouble = resolve(name)
    if source == nil then
      return nil, if trouble ~= "" then trouble else "there is no module " .. name end
    end
    local requires = source.requires
    local uses = source.reads:match("^u\t([^\n]*)")
    local root = node_of(circle_of(name) .. source.line)
    root.leads = function(): {Node}?, string
      if uses == nil then
        local all, whole_trouble = wholes(requires)
        if all == nil then return nil, whole_trouble end
        return all, ""
      end
      local out: mut {Node} = {}
      local ok, why = outside(uses, out)
      if not ok then return nil, why end
      -- A required module that is never referenced must still exist.
      for _, required in ipairs(requires) do
        local held, held_trouble = reading.held(required)
        if held == nil then return nil, held_trouble end
        out[#out + 1] = held.head
      end
      return out, ""
    end
    return GraphDigest.of(root)
  end
end

return CompileReads
