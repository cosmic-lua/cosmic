--- Builds `__fact` calls that check [`lang.check`]'s conclusions about reads at run time, passed as `wraps` to
--- [`lang.codegen`]. Each read of a place narrowed by a test ([`Check.Narrowed`]) is written as
--- `__fact(v, taken, place, strings, classes, tag, tags, at)`, after a definition on the first line of the chunk that
--- returns `v` when no hook is defined:
---
--- * `taken` is the value kinds (`type`'s words) the checker excluded for the read, joined by ",".
--- * `place` is the place as written in the program.
--- * `strings`, `classes`, and `tag` and `tags` hold what the checker concluded about an enum, classes (their tables,
---   whose metatable a value there has), and the field and values that distinguish a union's members. Each is nil if
---   nothing was concluded (`tags` is the values joined by ",", a string constant a hook keeps the set of). If no tag
---   distinguishes the members but each has a unique field, `tag` is "" and `tags` lists those fields; a table there
---   has one of them.
--- * `at` is `<file>:<line>:<column>` of the read. The location cannot be found from the call itself because a read
---   in a `return` is a tail call, which leaves no stack frame to inspect.
---
--- A narrowing is checked once, not at every read ([`FactWraps.once`]). Later reads of the same narrowing of the same
--- place carry no `__fact` call when the checked read dominates their region and no call, write or loop comes between
--- them. Reading a tag (`x.kind`) counts as a read of a narrowed place, except in a test against a string, which does
--- not rely on the narrowing. A read that runs a metamethod (`__index`) does not count as a call to the walk, so a
--- second read through one that returns a different value is not checked again.
---
--- The hook returns `v`, or raises when the conclusion is false for `v`. [`internal.build.test_worker`]'s
--- `install_checks` defines a hook for a checked run, and [`lang.check_programs`] defines another for the checker's
--- tests. On its first line, a chunk with wraps defines a fallback hook that returns `v` when none is set
--- ([`lang.codegen`]). Wrapped code that runs before the worker installs the hook (the worker's own libraries) or in
--- a process without one (a relay, or a process a test starts) still gets `v`.
--
-- A wrapped read is the result of a call, so a Lua error at that read does not name the place. For a wrapped `x`,
-- `x + 1` says "attempt to perform arithmetic on a nil value" without "(local 'x')". When a hook is installed, it
-- raises first and names the place for any value that breaks its check. No test in the suite checks for the place
-- name in an error from any other value.
--
-- [`lang.boundary_checks`] handles checks of parameters, return values and record fields.
local Ast = require("lang.ast")
local Check = require("lang.check")
local Lexer = require("lang.lexer")

local record FactWraps
  --- Returns the arguments after the value in the `__fact` call that wraps the read `n` at `at`.
  arguments: function(n: Check.Narrowed, at: string): string

  --- Returns the wrap arguments for each read in `narrowed` (from the module `file`), keyed by the read node's id,
  --- for the `wraps` argument of [`lang.codegen`]'s `generate`.
  of: function(narrowed: {Check.Narrowed}, file: string, chunk?: Ast.Chunk): {integer: string}

  --- Returns the reads in `narrowed` (from `chunk`) that a run checks. Keeps only the first read of a narrowing when
  --- nothing between reads can have changed the value it holds.
  once: function(narrowed: {Check.Narrowed}, chunk: Ast.Chunk): {Check.Narrowed}
end

local quoted = Lexer.lua_string

--- Returns `list` formatted as a Lua table of string literals.
local function lua_strings(list: {string}): string
  local out = ""
  for i, v in ipairs(list) do
    if i > 1 then
      out = out .. ", "
    end
    out = out .. quoted(v)
  end
  return "{" .. out .. "}"
end

--- Returns the Lua text of `list`, or `nil` when `list` is nil.
local function strings_or_nil(list: {string}?): string
  if list == nil then
    return "nil"
  end
  return lua_strings(list)
end

--- Returns the values of `list` joined by "," as a Lua string literal, or `nil` when `list` is nil. A hook looks up a
--- set by this string, avoiding the allocation and scan a table at each read would cost. Values contain no ",".
local function joined_or_nil(list: {string}?): string
  if list == nil then
    return "nil"
  end
  return quoted(table.concat(list, ","))
end

--- Returns the Lua text of `text`, or `nil` when `text` is nil.
local function quoted_or_nil(text: string?): string
  if text == nil then
    return "nil"
  end
  return quoted(text)
end

-- What the walk of [`FactWraps.once`] keeps.
local record Walk
  --- The narrowed reads by read node id, and the key text naming each read's narrowing and place.
  want: {integer: Check.Narrowed}
  mut keys: {integer: string}
  --- Count of writes and calls the walk has passed. A narrowing noted at one count holds only at that same count.
  mut epoch: integer
  --- The count at which each narrowing was last noted as checked.
  marks: mut {string: integer}
  --- The narrowings noted in each enclosing region, innermost last. A region's code may not run, so its notes are
  --- dropped when the walk leaves it.
  log: mut {mut {string}}
  --- Reads that are the object of a tag read tested against a string (`x.kind == "a"`). The test does not rely on the
  --- narrowing, and every read that does is checked. Excludes reads narrowed to a single member.
  mut exempt: mut {integer: boolean}
  --- The reads that an earlier read in the same run covers.
  skip: mut {integer: boolean}
end

local function enter(w: Walk)
  w.log[#w.log + 1] = {}
end

local function leave(w: Walk)
  local noted = table.remove(w.log)
  if noted ~= nil then
    for _, key in ipairs(noted) do
      w.marks[key] = nil
    end
  end
end

--- Handles the read `id`: skips it if the same narrowing of the same place was already checked in an enclosing region
--- since the last write or call, and notes it otherwise.
local function read(w: Walk, id: integer)
  local key = w.keys[id]
  if key == nil then
    return
  end
  if w.exempt[id] == true then
    w.skip[id] = true
    return
  end
  local at = w.epoch
  if w.marks[key] == at then
    w.skip[id] = true
    return
  end
  w.marks[key] = at
  local noted = w.log[#w.log]
  if noted ~= nil then
    noted[#noted + 1] = key
  end
end

--- The Lua of a place's identity: the variable it starts at, and the text of the place.
local function root_of(n: Ast.Node): integer
  local at: Ast.Node = n
  while true do
    if (at.kind == "Field") then
      at = at.object
    elseif (at.kind == "Index") then
      at = at.object
    elseif (at.kind == "Paren") then
      at = at.inner
    else
      break
    end
  end
  if (at.kind == "Name") then
    return at.binding or 0
  end
  return -1
end

local function walk_node(w: Walk, n: Ast.Node)
  if (n.kind == "Block") then
    enter(w)
    for _, each in ipairs(n.stats) do
      walk_node(w, each)
    end
    leave(w)
  elseif (n.kind == "Call") then
    walk_node(w, n.callee)
    for _, each in ipairs(n.args) do
      walk_node(w, each)
    end
    w.epoch = w.epoch + 1
  elseif (n.kind == "MethodCall") then
    walk_node(w, n.object)
    for _, each in ipairs(n.args) do
      walk_node(w, each)
    end
    w.epoch = w.epoch + 1
  elseif (n.kind == "Binary") and (n.op == "and" or n.op == "or") then
    -- `a and b and c` runs `c` only when `a` and `b` ran, and `or` works the same way. The operands after the first
    -- form one region.
    local rest: mut {Ast.Node} = {}
    local at: Ast.Node = n
    while (at.kind == "Binary") and at.op == n.op do
      rest[#rest + 1] = at.right
      at = at.left
    end
    walk_node(w, at)
    enter(w)
    for i = #rest, 1, -1 do
      walk_node(w, assert(rest[i]))
    end
    leave(w)
  elseif (n.kind == "Binary") and (n.op == "==" or n.op == "~=") then
    -- Testing a narrowed place's tag against a string (such as `if x.kind == "a" ... elseif x.kind == "b"`) uses only
    -- the tag, regardless of what `x` was narrowed to. The narrowing is checked where code relies on it: at a read
    -- that stores the tag or reads a field of `x`.
    local sides: {Ast.Exp} = { n.left, n.right }
    for i = 1, 2 do
      local side = assert(sides[i])
      local other = assert(sides[3 - i])
      if (side.kind == "Field") and (other.kind == "String") then
        local object = w.want[side.object.id]
        -- A narrowing to one member is the last test in a chain, with an empty false branch. The checker relies on
        -- that (a function ending there returns on every path), and nothing else reads the place.
        if object ~= nil and object.tag == side.name and #object.taken == 0 and object.strings == nil and
            object.classes == nil and #(object.tags or {}) > 1 then
          w.exempt[side.object.id] = true
        end
      end
    end
    walk_node(w, n.left)
    walk_node(w, n.right)
  elseif (n.kind == "IfExp") then
    for i, arm in ipairs(n.arms) do
      if i == 1 then
        walk_node(w, arm.cond)
        enter(w)
        walk_node(w, arm.value)
        leave(w)
      else
        enter(w)
        walk_node(w, arm.cond)
        walk_node(w, arm.value)
        leave(w)
      end
    end
    enter(w)
    walk_node(w, n.else_value)
    leave(w)
  elseif (n.kind == "If") then
    for i, arm in ipairs(n.arms) do
      if i == 1 then
        walk_node(w, arm.cond)
        walk_node(w, arm.body)
      else
        enter(w)
        walk_node(w, arm.cond)
        walk_node(w, arm.body)
        leave(w)
      end
    end
    if n.else_body ~= nil then
      walk_node(w, n.else_body)
    end
  elseif (n.kind == "While") then
    -- A loop runs again: nothing known before it holds in it, nor after it.
    w.epoch = w.epoch + 1
    enter(w)
    walk_node(w, n.cond)
    walk_node(w, n.body)
    leave(w)
    w.epoch = w.epoch + 1
  elseif (n.kind == "Repeat") then
    w.epoch = w.epoch + 1
    enter(w)
    walk_node(w, n.body)
    walk_node(w, n.cond)
    leave(w)
    w.epoch = w.epoch + 1
  elseif (n.kind == "ForNum") then
    walk_node(w, n.from)
    walk_node(w, n.to)
    if n.step ~= nil then
      walk_node(w, n.step)
    end
    w.epoch = w.epoch + 1
    enter(w)
    walk_node(w, n.body)
    leave(w)
    w.epoch = w.epoch + 1
  elseif (n.kind == "ForIn") then
    for _, each in ipairs(n.iterators) do
      walk_node(w, each)
    end
    w.epoch = w.epoch + 1
    enter(w)
    walk_node(w, n.body)
    leave(w)
    w.epoch = w.epoch + 1
  elseif (n.kind == "Assign") then
    for _, each in ipairs(n.values) do
      walk_node(w, each)
    end
    for _, each in ipairs(n.targets) do
      walk_node(w, each)
    end
    w.epoch = w.epoch + 1
  elseif (n.kind == "Fn") or (n.kind == "Method") then
    -- The body runs when the function is called, which may be anywhere.
    w.epoch = w.epoch + 1
    walk_node(w, n.body)
    w.epoch = w.epoch + 1
  else
    Ast.children(n, function(child: Ast.Node)
      walk_node(w, child)
    end)
  end
  read(w, n.id)
end

function FactWraps.once(narrowed: {Check.Narrowed}, chunk: Ast.Chunk): {Check.Narrowed}
  local want: mut {integer: Check.Narrowed} = {}
  for _, n in ipairs(narrowed) do
    want[n.id] = n
  end
  local roots: mut {integer: integer} = {}
  local w: Walk = { want = want, keys = {}, exempt = {}, epoch = 0, marks = {}, log = {}, skip = {} }
  -- Each read's place is identified by its root variable, so the same name bound to another variable is a different
  -- place.
  Ast.walk(chunk, function(n: Ast.Node): boolean
    if want[n.id] ~= nil then
      roots[n.id] = root_of(n)
    end
    return true
  end)
  local keys: mut {integer: string} = {}
  for id, n in pairs(want) do
    local root = roots[id]
    if root ~= nil and root >= 0 then
      keys[id] = table.concat({
        tostring(root), n.text, table.concat(n.taken, ","), table.concat(n.strings or {}, ","),
        table.concat(n.classes or {}, ","), n.tag or "", table.concat(n.tags or n.present or {}, ","),
      }, "\0")
    end
  end
  w.keys = keys
  enter(w)
  walk_node(w, chunk)
  leave(w)
  local out: mut {Check.Narrowed} = {}
  for _, n in ipairs(narrowed) do
    if w.skip[n.id] ~= true then
      out[#out + 1] = n
    end
  end
  return out
end

function FactWraps.arguments(n: Check.Narrowed, at: string): string
  local classes = n.classes
  local table_classes = "nil"
  if classes ~= nil then
    table_classes = "{" .. table.concat(classes, ", ") .. "}"
  end
  local tag, tags = n.tag, n.tags
  if n.present ~= nil then
    tag, tags = "", n.present
  end
  return table.concat({
    quoted(table.concat(n.taken, ",")), quoted(n.text), strings_or_nil(n.strings), table_classes, quoted_or_nil(tag),
    joined_or_nil(tags), quoted(at),
  }, ", ")
end

function FactWraps.of(narrowed: {Check.Narrowed}, file: string, chunk?: Ast.Chunk): {integer: string}
  local wraps: mut {integer: string} = {}
  if chunk ~= nil then
    narrowed = FactWraps.once(narrowed, chunk)
  end
  for _, n in ipairs(narrowed) do
    wraps[n.id] = FactWraps.arguments(n, file .. ":" .. tostring(n.y) .. ":" .. tostring(n.x))
  end
  return wraps
end

return FactWraps
