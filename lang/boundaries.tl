--- Maps a checker type to the Lua kinds its value may have. A run-time check of a declared boundary (a parameter, a
--- return value, a written field or a local) holds the value to these kinds.
---
--- [`Boundaries.kinds`] returns the kinds. [`Boundaries.spec`] formats them as the worker's `__cosmic_tc` reads them
--- ([`internal.build.test_worker`]): `type` names joined by "|", with "integer" for a number that `math.type` reports
--- as an integer. The mapping:
---
--- * `integer`: "integer"; `number`: "number"
--- * `string`: "string"; an enum: "string", with its values in `strings`
--- * an integer enum: "integer", with its members' integers in `integers`; its table of members (a declaration used
---   as a value): "table"
--- * `boolean`, `true`, `false`: "boolean"
--- * `nil`, and a union that holds `nil`: "nil"
--- * an array, a map, a record, a declaration used as a value: "table"
--- * an interface: "table" and "userdata", because a userdata record may implement one
--- * a class instance: "table", with its declaration in `classes` (except a `schema` class, whose values are database
---   handles: "table" only)
--- * a userdata record: "userdata"
--- * a function: "function"
--- * a union: the kinds of its members
--- * `any`, a type variable, `invalid`, a union with one of them, and the stdlib's `Coroutine` (a thread at run
---   time): no check
--- * `never`: no kind at all, because no value has the type
---
--- `nil` is a kind only where the type admits it. A recursive alias is read one level, as
--- [`Types.unfold`] does: `type Json = string | {Json}` is "string" or "table", and the
--- elements of the array go unchecked.

local Types = require("lang.types")

local record Boundaries
  --- What a value of a type may be.
  record Kinds
    --- The kinds in a fixed order, regardless of the type: any of integer, number, string, boolean, table, function,
    --- userdata and nil. "integer" is omitted when "number" is present.
    list: {string}
    --- The sorted enum values when every string the type admits comes from an enum. Nil when the type admits any
    --- string, or no strings.
    strings: {string}?
    --- The sorted member integers when every integer the type admits comes from an integer enum. Nil when the type
    --- admits any integer (or any number), or no integers.
    integers: {integer}?
    --- The classes when every table the type admits is an instance of one of them; [`lang.boundary_checks`] checks
    --- values against their metatables. Nil when the type admits any other table, such as a record or an interface.
    classes: {Types.Decl}?
  end

  --- Returns the kinds a value of `t` may have, or nil when `t` does not constrain the value (`any`, a type variable,
  --- `invalid`, a union containing one of them, or an alias with no body yet) and no check is made.
  kinds: function(t: Types.Type): Kinds?

  --- Formats `kinds` as the worker reads a declared type: its kinds joined by "|", or "-" when nothing is checked.
  --- When `integers` lists the admitted integers, "integer" is written as "integer:<n>,<n>,...". When `classes` is
  --- present, "table" is written as "class <name>" for each class, using [`Boundaries.class_name`].
  spec: function(kinds: Kinds?): string

  --- Returns the name a checked run uses for the class `decl`: its module name and its own name, with "," replacing
  --- any character that ends a word of a spec.
  class_name: function(decl: Types.Decl): string
end

local ORDER <const>: {string} = { "integer", "number", "string", "boolean", "table", "function", "userdata", "nil" }

-- Userdata records in lang/stdlib.d.tl that are not userdata at run time: a coroutine is a thread. There is no kind
-- for threads, so a boundary typed with one is not checked.
local THREADS <const>: {string: boolean} = { Coroutine = true }

--- What the members of a type admit as it is read.
local record Seen
  found: mut {string: boolean}
  strings: mut {string}
  -- Whether a string of any text, or a table of any kind, is admitted.
  mut any_string: boolean
  integers: mut {integer}
  mut any_integer: boolean
  mut other_table: boolean
  classes: mut {Types.Decl}
  mut unchecked: boolean
  -- The aliases read, by path, so that aliases that reach each other through their unions are read once.
  visited: mut {string: boolean}
end

local function add(seen: Seen, t: Types.Type)
  local current = t
  if (current.tag == "named") and current.decl.kind == "alias" then
    if seen.visited[current.decl.text] == true then
      return
    end
    seen.visited[current.decl.text] = true
    local body = Types.unfold(current)
    if body == current then
      -- An alias with no body yet.
      seen.unchecked = true
    else
      add(seen, body)
    end
    return
  end
  if (current.tag == "union") then
    for _, member in ipairs(current.members) do
      add(seen, member)
    end
    if current.nilable then
      seen.found["nil"] = true
    end
  elseif current.tag == "integer" then
    seen.found["integer"] = true
    seen.any_integer = true
  elseif current.tag == "number" then
    seen.found["number"] = true
  elseif current.tag == "string" then
    seen.found["string"] = true
    seen.any_string = true
  elseif current.tag == "boolean" or current.tag == "true" or current.tag == "false" then
    seen.found["boolean"] = true
  elseif current.tag == "nil" then
    seen.found["nil"] = true
  elseif current.tag == "fn" then
    seen.found["function"] = true
  elseif current.tag == "array" or current.tag == "map" then
    seen.found["table"] = true
    seen.other_table = true
  elseif (current.tag == "named") then
    local kind = current.decl.kind
    if kind == "enum" then
      seen.found["string"] = true
      local body = current.decl.body
      if body == nil then
        seen.any_string = true
      else
        for _, value in ipairs(body.values) do
          seen.strings[#seen.strings + 1] = value
        end
      end
    elseif kind == "integer_enum" and not current.value then
      -- A member is one of the enum's integers, so untyped code cannot pass 99 as a `State` and have [`lang.parser.State.name`]
      -- return nil.
      seen.found["integer"] = true
      local body = current.decl.body
      local numbers = if body ~= nil then body.numbers else nil end
      if numbers == nil then
        seen.any_integer = true
      else
        for _, n in ipairs(numbers) do
          seen.integers[#seen.integers + 1] = n
        end
      end
    elseif kind == "userdata" and not current.value and #current.decl.names == 1 and
        THREADS[current.decl.name] == true then
      seen.unchecked = true
    elseif kind == "userdata" and not current.value then
      seen.found["userdata"] = true
    else
      seen.found["table"] = true
      -- A userdata record may implement an interface, so a value of one is also a userdata.
      if kind == "interface" then
        seen.found["userdata"] = true
      end
      local body = current.decl.body
      if kind == "class" and not current.value and (body == nil or body.schema == nil) then
        seen.classes[#seen.classes + 1] = current.decl
      else
        seen.other_table = true
      end
    end
  elseif current.tag == "never" then
    -- No value has the type, so it admits no kind.
    return
  else
    -- `any`, a variable or `invalid`.
    seen.unchecked = true
  end
end

function Boundaries.kinds(t: Types.Type): Boundaries.Kinds?
  local seen: Seen = { found = {}, strings = {}, any_string = false, integers = {}, any_integer = false, other_table = false, classes = {}, unchecked = false, visited = {} }
  add(seen, t)
  if seen.unchecked then
    return nil
  end
  local list: mut {string} = {}
  for _, kind in ipairs(ORDER) do
    if seen.found[kind] == true and not (kind == "integer" and seen.found["number"] == true) then
      list[#list + 1] = kind
    end
  end
  local strings: {string}? = nil
  local integers: {integer}? = nil
  local classes: {Types.Decl}? = nil
  if seen.found["integer"] == true and seen.found["number"] ~= true and not seen.any_integer then
    local members: mut {integer} = {}
    local once: mut {integer: boolean} = {}
    for _, n in ipairs(seen.integers) do
      if once[n] ~= true then
        once[n] = true
        members[#members + 1] = n
      end
    end
    table.sort(members)
    integers = members
  end
  if seen.found["string"] == true and not seen.any_string then
    local values: mut {string} = {}
    local once: mut {string: boolean} = {}
    for _, value in ipairs(seen.strings) do
      if once[value] ~= true then
        once[value] = true
        values[#values + 1] = value
      end
    end
    table.sort(values)
    strings = values
  end
  if seen.found["table"] == true and not seen.other_table then
    local decls: mut {Types.Decl} = {}
    local once: mut {string: boolean} = {}
    for _, decl in ipairs(seen.classes) do
      if once[decl.text] ~= true then
        once[decl.text] = true
        decls[#decls + 1] = decl
      end
    end
    -- Union members are not in source order.
    table.sort(decls, function(a: Types.Decl, b: Types.Decl): boolean
      return Boundaries.class_name(a) < Boundaries.class_name(b)
    end)
    classes = decls
  end
  return { list = list, strings = strings, integers = integers, classes = classes }
end

function Boundaries.class_name(decl: Types.Decl): string
  return (decl.module:gsub("[;|]", ",")) .. "." .. decl.name
end

function Boundaries.spec(kinds: Boundaries.Kinds?): string
  if kinds == nil then
    return "-"
  end
  local integers, classes = kinds.integers, kinds.classes
  local words: mut {string} = {}
  for _, kind in ipairs(kinds.list) do
    if kind == "integer" and integers ~= nil then
      local numbers: mut {string} = {}
      for _, n in ipairs(integers) do
        numbers[#numbers + 1] = tostring(n)
      end
      words[#words + 1] = "integer:" .. table.concat(numbers, ",")
    elseif kind == "table" and classes ~= nil then
      for _, class in ipairs(classes) do
        words[#words + 1] = "class " .. Boundaries.class_name(class)
      end
    else
      words[#words + 1] = kind
    end
  end
  return table.concat(words, "|")
end

-- TODO: give `Coroutine` a kind of its own ("thread") once [`lang.boundary_checks`] and the worker's hook test for one: it
-- is declared a userdata record and is a thread at run time, so a boundary typed with it is not checked.

return Boundaries
