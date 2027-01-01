--- Writes the Teal between the wire and the library: for each type a function that reads it and one that writes it, and for each function of the
--- library one that reads what it takes, calls it and writes what it gives. The checker sees all of it as it sees any other source.

local Types = require("js.types")

local record Glue
  --- The files of this tree that the program has as they are.
  TAKES: {string}
end

Glue.TAKES = { "js/answer.tl", "js/wire.tl" }

--- What a primitive is called in [`js/wire.tl`].
local ON_WIRE <const>: {Types.TypeKind: string} = {
  text = "string", bytes = "string", integer = "integer", wide = "integer", number = "number", boolean = "boolean", json = "json", param = "param",
}

local function quoted(text: string): string
  return (("%q"):format(text):gsub("\\\n", "\\n"))
end

--- An expression that reads a `t`, from `r` or the reader of that name.
local function reads(t: Types.Type, from?: string): string
  local r = from or "r"
  local named = ON_WIRE[t.kind]
  if t.teal == "true" then return "Wire.yes(" .. r .. ")" end
  if named ~= nil then return "Wire." .. named .. "(" .. r .. ")" end
  local of = t.of
  if t.kind == "optional" and of ~= nil then
    return "if Wire.boolean(" .. r .. ") then " .. reads(of, r) .. " else " .. (if t.falsy == true then "false" else "nil" end) .. " end"
  end
  return ("Glue.read_%d(%s)"):format(t.id, r)
end

--- The lines that write the local `v`, a `t`, each after `pad`, to `out` or the list of that name.
local function writes(lines: mut {string}, t: Types.Type, v: string, pad: string, into?: string)
  local out = into or "out"
  local named, of = ON_WIRE[t.kind], t.of
  if named ~= nil then
    lines[#lines + 1] = ("%sWire.put_%s(%s, %s)"):format(pad, named, out, v)
  elseif t.kind == "row" then
    lines[#lines + 1] = ("%sWire.put_row(%s, %s)"):format(pad, out, v)
  elseif t.kind == "optional" and of ~= nil then
    lines[#lines + 1] = ("%sif %s == %s then"):format(pad, v, if t.falsy == true then "false" else "nil" end)
    lines[#lines + 1] = ("%s  Wire.put_boolean(%s, false)"):format(pad, out)
    lines[#lines + 1] = pad .. "else"
    lines[#lines + 1] = ("%s  Wire.put_boolean(%s, true)"):format(pad, out)
    writes(lines, of, v, pad .. "  ", out)
    lines[#lines + 1] = pad .. "end"
  else
    lines[#lines + 1] = ("%sGlue.put_%d(%s, %s)"):format(pad, t.id, out, v)
  end
end

--- What `is` asks of a member of a union.
local function tested(t: Types.Type): string
  local word = Types.says(t)
  if word ~= nil then return ("value.kind == %q"):format(word) end
  if t.kind == "text" or t.kind == "bytes" or t.kind == "enum" then return "value is string" end
  return "value is " .. t.teal
end

--- How the glue spells `t` where it fills it.
local function changing(t: Types.Type): string
  return if t.teal:sub(1, 4) == "mut " then t.teal else "mut " .. t.teal end
end

--- How the type of a function that takes what `calls` does begins.
local function taken(calls: Types.Function): string
  local takes: mut {string} = {}
  for i, param in ipairs(calls.params) do
    takes[i] = param.type.teal
  end
  return "function(" .. table.concat(takes, ", ") .. ")"
end

local function read_function(lines: mut {string}, t: Types.Type)
  local function add(text: string)
    lines[#lines + 1] = text
  end
  local of, key, calls = t.of, t.key, t.calls
  add(("function Glue.read_%d(r: Wire.Reader): %s"):format(t.id, t.teal))
  if t.kind == "enum" then
    add("  local word = Wire.string(r)")
    for _, value in ipairs(t.values or {}) do
      add(("  if word == %s then return %s end"):format(quoted(value), quoted(value)))
    end
    add(("  error(%s .. word .. %s)"):format(quoted("no " .. t.teal .. " is \""), quoted("\"")))
  elseif t.kind == "list" and of ~= nil then
    add(("  local list: %s = {}"):format(changing(t)))
    add("  for _ = 1, Wire.count(r) do")
    add("    local value = " .. reads(of))
    add("    list[#list + 1] = value")
    add("  end")
    add("  return list")
  elseif t.kind == "map" and of ~= nil and key ~= nil then
    add(("  local map: %s = {}"):format(changing(t)))
    add("  for _ = 1, Wire.count(r) do")
    add("    local key = " .. reads(key))
    add("    map[key] = " .. reads(of))
    add("  end")
    add("  return map")
  elseif t.kind == "record" then
    local given: mut {string} = {}
    for i, field in ipairs(t.fields or {}) do
      add(("  local f%d = %s"):format(i, reads(field.type)))
      given[#given + 1] = ("%s = f%d"):format(field.name, i)
    end
    add(("  local made: %s = { %s }"):format(t.maker or t.teal, table.concat(given, ", ")))
    add("  return made")
  elseif t.kind == "held" then
    add(("  local value = Glue.held_%d[Wire.integer(r)]"):format(t.id))
    add(("  if value == nil then error(%s) end"):format(quoted("this " .. t.teal .. " is released")))
    add("  return value")
  elseif t.kind == "function" and calls ~= nil then
    local params: mut {string} = {}
    local back: mut {string} = {}
    for i, param in ipairs(calls.params) do
      params[#params + 1] = ("p%d: %s"):format(i, param.type.teal)
    end
    for i = 1, #calls.results do
      back[#back + 1] = ("v%d"):format(i)
    end
    add("  local lent = Answer.lent(Wire.integer(r))")
    add(("  return function(%s)%s"):format(table.concat(params, ", "), t.teal:sub(#taken(calls) + 1)))
    add("    local given: mut {string} = {}")
    for i, param in ipairs(calls.params) do
      writes(lines, param.type, ("p%d"):format(i), "    ", "given")
    end
    add(("    local back = Answer.ask(lent, given, %s)"):format(tostring(#calls.results == 0)))
    for i, result in ipairs(calls.results) do
      add(("    local v%d: %s = %s"):format(i, result.teal, reads(result, "back")))
    end
    add("    Wire.finish(back)")
    if #back > 0 or calls.fails then
      add("    return " .. (if #back > 0 then table.concat(back, ", ") else "true" end))
    end
    add("  end")
  elseif t.kind == "union" then
    local members = t.members or {}
    add(if #members == 1 then "  local _ = Wire.byte(r)" else "  local form = Wire.byte(r)" end)
    for i, member in ipairs(members) do
      if i < #members then
        add(("  if form == %d then return %s end"):format(i - 1, reads(member)))
      else
        add("  return " .. reads(member))
      end
    end
  end
  add("end")
  add("")
end

local function put_function(lines: mut {string}, t: Types.Type)
  local function add(text: string)
    lines[#lines + 1] = text
  end
  local of, key = t.of, t.key
  add(("function Glue.put_%d(out: mut {string}, value: %s)"):format(t.id, t.teal))
  if t.kind == "enum" then
    add("  Wire.put_string(out, value)")
  elseif t.kind == "list" and of ~= nil then
    add("  Wire.put_count(out, #value)")
    add("  for _, one in ipairs(value) do")
    writes(lines, of, "one", "    ")
    add("  end")
  elseif t.kind == "map" and of ~= nil and key ~= nil then
    add("  local count = 0")
    add("  for _ in pairs(value) do")
    add("    count = count + 1")
    add("  end")
    add("  Wire.put_count(out, count)")
    add("  for key, one in pairs(value) do")
    writes(lines, key, "key", "    ")
    writes(lines, of, "one", "    ")
    add("  end")
  elseif t.kind == "record" then
    for i, field in ipairs(t.fields or {}) do
      add(("  local f%d = value.%s"):format(i, field.name))
      writes(lines, field.type, ("f%d"):format(i), "  ")
    end
  elseif t.kind == "held" or t.kind == "function" then
    add("  Glue.last = Glue.last + 1")
    -- A function that takes one of its interfaces looks for it there.
    for _, kind in ipairs(Types.kinds(t)) do
      add(("  Glue.held_%d[Glue.last] = value"):format(kind.id))
    end
    add("  Wire.put_integer(out, Glue.last)")
  elseif t.kind == "union" then
    local members = t.members or {}
    for i, member in ipairs(members) do
      if i == #members then
        add("  else")
      else
        add(("  %s %s then"):format(if i == 1 then "if" else "elseif" end, tested(member)))
      end
      add(("    Wire.put_byte(out, %d)"):format(i - 1))
      writes(lines, member, "value", "    ")
    end
    add("  end")
  end
  add("end")
  add("")
end

--- What a program needs beside the functions that it calls.
local record Needs
  read: mut {integer: boolean}
  put: mut {integer: boolean}
end

local function need(needs: Needs, t: Types.Type, into: boolean)
  local seen = if into then needs.read else needs.put end
  if seen[t.id] == true then return end
  seen[t.id] = true
  local of, key = t.of, t.key
  if of ~= nil then need(needs, of, into) end
  if key ~= nil then need(needs, key, into) end
  for _, member in ipairs(t.members or {}) do
    need(needs, member, into)
  end
  for _, field in ipairs(t.fields or {}) do
    need(needs, field.type, into)
  end
  local calls = t.calls
  if calls ~= nil then
    for _, param in ipairs(calls.params) do
      need(needs, param.type, not into)
    end
    for _, result in ipairs(calls.results) do
      need(needs, result, into)
    end
  end
end

--- One thing that JavaScript asks for, at the number that is its place in the list.
local enum Does
  "calls"
  "releases"
  "spells"
  --- Calls a function that cosmic gave, which `of` is the type of.
  "invokes"
end

local record Ask
  does: Does
  module: Types.Module
  --- The object whose method it is.
  of?: Types.Type
  calls?: Types.Function
end

--- What reading and writing for `asks` needs.
local function needed(asks: {Ask}): Needs
  local needs: Needs = { read = {}, put = {} }
  for _, ask in ipairs(asks) do
    local of, one = ask.of, ask.calls
    if of ~= nil and ask.does ~= "releases" and of.kind == "held" then need(needs, of, true) end
    if one ~= nil then
      for _, param in ipairs(one.params) do
        need(needs, param.type, true)
      end
      for _, result in ipairs(one.results) do
        need(needs, result, false)
      end
    end
  end
  return needs
end

--- What JavaScript can ask for: the functions of each module, then the methods of its types, with the end of each object and its words, and
--- last the functions that cosmic gives, each with its end after it.
function Glue.asks(library: Types.Library): {Ask}
  local asks: mut {Ask} = {}
  for _, module in ipairs(library.modules) do
    for _, one in ipairs(module.functions) do
      asks[#asks + 1] = { does = "calls", module = module, calls = one }
    end
    for _, t in ipairs(module.types) do
      if t.kind == "held" then
        for _, one in ipairs(t.methods or {}) do
          asks[#asks + 1] = { does = "calls", module = module, of = t, calls = one }
        end
        if t.spells == true then asks[#asks + 1] = { does = "spells", module = module, of = t } end
        asks[#asks + 1] = { does = "releases", module = module, of = t }
      end
    end
  end
  local put, first = needed(asks).put, library.modules[1]
  for _, t in ipairs(library.types) do
    if t.kind == "function" and put[t.id] == true and first ~= nil then
      asks[#asks + 1] = { does = "invokes", module = first, of = t }
      asks[#asks + 1] = { does = "releases", module = first, of = t }
    end
  end
  return asks
end

--- The lines of the function that does `ask`, the `at`th.
local function call_function(lines: mut {string}, ask: Ask, at: integer)
  local function add(text: string)
    lines[#lines + 1] = text
  end
  local of = ask.of
  local one = if ask.does == "invokes" and of ~= nil then of.calls else ask.calls end
  if of ~= nil and ask.does == "releases" then
    add(("function Glue.call_%d(r: Wire.Reader, _: mut {string}): Failure?"):format(at))
    add("  local id = Wire.integer(r)")
    for _, kind in ipairs(Types.kinds(of)) do
      add(("  Glue.held_%d[id] = nil"):format(kind.id))
    end
    add("  return nil")
  elseif of ~= nil and ask.does == "spells" then
    add(("function Glue.call_%d(r: Wire.Reader, out: mut {string}): Failure?"):format(at))
    add(("  Wire.put_string(out, tostring(Glue.read_%d(r)))"):format(of.id))
    add("  return nil")
  elseif one ~= nil then
    local name = if ask.does == "invokes" and of ~= nil then of.teal elseif of ~= nil then of.teal .. ":" .. one.name else ask.module.name .. "." .. one.name end
    add("-- " .. name)
    add(("function Glue.call_%d(r: Wire.Reader, %s: mut {string}): Failure?"):format(at, if #one.results > 0 then "out" else "_out" end))
    local target = ask.module.name
    if of ~= nil then
      if ask.does == "invokes" then
        add(("  local own = Glue.held_%d[Wire.integer(r)]"):format(of.id))
        add("  if own == nil then error(\"this function is released\") end")
      else
        add(("  local own = Glue.read_%d(r)"):format(of.id))
      end
      target = "own"
    end
    local given: mut {string} = {}
    for i, param in ipairs(one.params) do
      add(("  local a%d: %s = %s"):format(i, param.type.teal, reads(param.type)))
      given[#given + 1] = (if param.rest == true then "spread(a%d)" else "a%d" end):format(i)
    end
    add("  Wire.finish(r)")
    local set = one.sets == true
    local call = if set then ("own.%s = a1"):format(one.name) elseif ask.does == "invokes" then ("own(%s)"):format(table.concat(given, ", ")) elseif one.value then target .. "." .. one.name
      else ("%s%s%s(%s)"):format(target, if of ~= nil then ":" else "." end, one.name, table.concat(given, ", ")) end
    local got: mut {string} = {}
    for i = 1, #one.results do
      got[#got + 1] = ("v%d"):format(i)
    end
    local first = one.results[1]
    if one.fails then
      if first == nil then got[#got + 1] = "v1" end
      if #got < 2 then got[#got + 1] = "why" end
      add(("  local %s = %s"):format(table.concat(got, ", "), call))
      local why = got[2] or "why"
      if first ~= nil and first.kind == "optional" and first.falsy ~= true then
        add(("  if v1 == nil and %s ~= nil then return %s end"):format(why, why))
      else
        add(("  if v1 == nil then return %s end"):format(why))
      end
    elseif first ~= nil then
      add(("  local %s = %s"):format(table.concat(got, ", "), call))
    else
      add("  " .. call)
    end
    for i, result in ipairs(one.results) do
      writes(lines, result, ("v%d"):format(i), "  ")
      -- After the last step of a loop the other values are nil, whatever their types say.
      if i == 1 and ask.does == "invokes" and Types.walks(one) then
        add("  if v1 == nil then return nil end")
      end
    end
    add("  return nil")
  end
  add("end")
  add("")
end

local SPREAD <const> = [[

--- The values of `list` from `at` on, for a function that takes any number of them.
local function spread<A>(list: {A}, at?: integer): A...
  local from = at or 1
  local a, b, c, d = list[from], list[from + 1], list[from + 2], list[from + 3]
  if a == nil then return end
  if b == nil then return a end
  if c == nil then return a, b end
  if d == nil then return a, b, c end
  return a, b, c, d, spread(list, from + 4)
end]]

--- Whether the program keeps the values of `t`, of which JavaScript has a number.
local function keeps(t: Types.Type, needs: Needs): boolean
  return t.kind == "held" or (t.kind == "function" and needs.put[t.id] == true)
end

--- The Teal of the module `js.calls`: a list of functions, one for each of [`Glue.asks`].
function Glue.write(library: Types.Library): string
  local asks = Glue.asks(library)
  local needs = needed(asks)
  local body: mut {string} = {}
  local fields: mut {string} = {}
  for _, t in ipairs(library.types) do
    local simple = ON_WIRE[t.kind] ~= nil or t.kind == "optional" or t.kind == "row"
    if keeps(t, needs) then
      fields[#fields + 1] = ("  held_%d: mut {integer: %s}"):format(t.id, t.teal)
    end
    if not simple and needs.read[t.id] == true then read_function(body, t) end
    if not simple and needs.put[t.id] == true then put_function(body, t) end
  end
  local names: mut {string} = {}
  for i, ask in ipairs(asks) do
    call_function(body, ask, i)
    names[#names + 1] = ("  Glue.call_%d,"):format(i)
  end
  local text = table.concat(body, "\n")
  local head: mut {string} = { "--- What JavaScript calls, by its place in `calls`. Written by js/generate.tl.", "" }
  for _, module in ipairs(library.modules) do
    -- Only what is used: a module that has no function and no type here is not named.
    if text:find("%f[%w_]" .. module.name .. "%.") ~= nil or table.concat(fields, "\n"):find("%f[%w_]" .. module.name .. "%.") ~= nil then
      head[#head + 1] = ("local %s = require(%s)"):format(module.name, quoted(module.path))
    end
  end
  for _, line in ipairs({ "local Failure = require(\"cosmic.failure\")", "local Answer = require(\"js.answer\")", "local Wire = require(\"js.wire\")", "", "local record Glue",
      "  calls: {function(Wire.Reader, mut {string}): Failure?}", "  --- The number of the last object that stayed here.", "  mut last: integer" }) do
    head[#head + 1] = line
  end
  for _, field in ipairs(fields) do
    head[#head + 1] = field
  end
  head[#head + 1] = "end\n\nGlue.last = 0"
  for _, t in ipairs(library.types) do
    if keeps(t, needs) then head[#head + 1] = ("Glue.held_%d = {}"):format(t.id) end
  end
  head[#head + 1] = SPREAD
  return table.concat(head, "\n") .. "\n\n" .. text .. "\nGlue.calls = {\n" .. table.concat(names, "\n") .. "\n}\n\nreturn Glue\n"
end

local MAIN <const> = [[
--- The library, as a page calls it.
local Answer = require("js.answer")
local Calls = require("js.calls")

local function main(_: {string}): integer
  Answer.serve(Calls.calls)
  return 0
end

return main
]]

--- The files of the program that answers, by their path in a tree of its own, but for the modules that it takes from this one: [`Glue.TAKES`].
function Glue.files(library: Types.Library): {string: string}
  return { ["js/calls.tl"] = Glue.write(library), ["cmd/js/main.tl"] = MAIN }
end

return Glue
