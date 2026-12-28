--- Writes what a page imports: for each module of the library a file of JavaScript and one of types for TypeScript.
---
--- The JavaScript has the names of cosmic: `Key.generate("p256")`, `key.sign(message)`. Bytes are a `Uint8Array`, and a `Failure` is raised as a
--- `CosmicError`.

local Glue = require("js.glue")
local Json = require("cosmic.json")
local Types = require("js.types")

local record Page
  --- A module's two files.
  record Files
    js: string
    types: string
  end
end

--- Words that no parameter of JavaScript may be called.
local TAKEN <const>: {string: boolean} = {
  ["function"] = true, ["default"] = true, ["new"] = true, ["class"] = true, ["this"] = true, ["with"] = true, ["in"] = true, ["var"] = true, ["case"] = true,
  ["delete"] = true, ["enum"] = true, ["export"] = true, ["import"] = true, ["super"] = true, ["switch"] = true, ["void"] = true, ["package"] = true,
  ["interface"] = true, ["static"] = true, ["public"] = true, ["private"] = true, ["protected"] = true, ["let"] = true, ["yield"] = true, ["arguments"] = true,
}

--- What `core.js` calls a type that needs no words of its own.
local PLAIN <const>: {Types.TypeKind: string} = {
  text = "T.string", bytes = "T.bytes", integer = "T.integer", wide = "T.wide", number = "T.number", boolean = "T.boolean", json = "T.json", param = "T.param", row = "T.row",
}

--- Puts `line` at the end of `lines`.
local function add(lines: mut {string}, line: string)
  lines[#lines + 1] = line
end

local function called(name: string): string
  return if TAKEN[name] == true then name .. "_" else name end
end

local function quoted(text: string): string
  return assert(Json.encode(text))
end

--- The name of the descriptor of a type in its module, and in the modules that import it.
local function descriptor(t: Types.Type): string
  return "$" .. t.teal:gsub("%.", "_")
end

--- A file as it is written: what it takes from the others, by their file.
local record Out
  module: Types.Module
  lines: mut {string}
  imports: mut {string: mut {string: boolean}}
  --- The number by which a function that cosmic gave is called, by the number of its type.
  invoked: {integer: integer}
end

--- The name of the class of an object, which no module has: `Provider_` for the record that a module itself is.
local function class_of(t: Types.Type): string
  local name = descriptor(t):sub(2)
  return if name:find("_", 1, true) == nil then name .. "_" else name end
end

--- The JavaScript that says what `t` is, to `core.js`.
local function describes(out: Out, files: {string: string}, t: Types.Type): string
  local plain, of, key = PLAIN[t.kind], t.of, t.key
  if plain ~= nil then return plain end
  if t.name ~= nil then
    local home = t.module or ""
    local name = descriptor(t)
    if home ~= out.module.path then
      local file = files[home] or ""
      local had = out.imports[file]
      local names = had or {}
      names[name] = true
      out.imports[file] = names
    end
    -- Two modules may name each other, and a type itself, so a name is looked up at its first use.
    return ("T.later(() => %s)"):format(name)
  end
  if t.kind == "optional" and of ~= nil then
    return ("T.optional(%s)"):format(describes(out, files, of))
  end
  if t.kind == "list" and of ~= nil then return ("T.list(%s)"):format(describes(out, files, of)) end
  if t.kind == "map" and of ~= nil and key ~= nil then
    return ("T.map(%s, %s)"):format(describes(out, files, key), describes(out, files, of))
  end
  if t.kind == "enum" then
    local values: mut {string} = {}
    for _, value in ipairs(t.values or {}) do
      add(values, quoted(value))
    end
    return ("T.enum([%s])"):format(table.concat(values, ", "))
  end
  local calls = t.calls
  if calls ~= nil then
    local takes: mut {string} = {}
    local gives: mut {string} = {}
    for _, param in ipairs(calls.params) do
      add(takes, describes(out, files, param.type))
    end
    for _, result in ipairs(calls.results) do
      add(gives, describes(out, files, result))
    end
    local at = out.invoked[t.id]
    return ("T.function([%s], [%s]%s)"):format(table.concat(takes, ", "), table.concat(gives, ", "),
      if at == nil then "" else (", %d, %s, %s"):format(at, tostring(Types.walks(calls)), tostring(out.module.waits)) end)
  end
  local members: mut {string} = {}
  for _, member in ipairs(t.members or {}) do
    add(members, describes(out, files, member))
  end
  return ("T.union([%s])"):format(table.concat(members, ", "))
end

--- A type that has a name, without it, so that [`describes`] says what it is.
local function unnamed(t: Types.Type): Types.Type
  return { kind = t.kind, id = t.id, teal = t.teal, ts = t.ts, of = t.of, key = t.key, values = t.values, members = t.members }
end

--- The doc comment of `text`, after `pad`. A link to a symbol is its name.
local function comment(lines: mut {string}, text: string, pad: string)
  if text == "" then return end
  add(lines, pad .. "/**")
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local plain = line:gsub("%[`([^`]*)`%]", "`%1`"):gsub("%*/", "* /")
    add(lines, ((pad .. " * " .. plain):gsub(" +$", "")))
  end
  add(lines, pad .. " */")
end

--- The functions that call each other here. `waits` is whether the module whose types they show is one that may wait: what it gives comes by a
--- promise, and a function of the page that it takes may give one.
local record Shown
end

--- `name: T, more?: U`, where a parameter that may be left out has only such ones after it. `into` cosmic is where they go.
function Shown.parameters(one: Types.Function, into: boolean, waits: boolean): string
  local out: mut {string} = {}
  for i, param in ipairs(one.params) do
    local t, of = param.type, param.type.of
    local free = true
    for at, other in ipairs(one.params) do
      if at >= i and other.type.kind ~= "optional" and other.rest ~= true then free = false end
    end
    if param.rest == true then
      add(out, ("...%s: %s"):format(called(param.name), t.ts))
    elseif into and free and t.kind == "optional" and of ~= nil then
      add(out, ("%s?: %s"):format(called(param.name), Shown.type_of(of, into, waits)))
    else
      add(out, ("%s: %s"):format(called(param.name), Shown.type_of(t, into, waits)))
    end
  end
  return table.concat(out, ", ")
end

--- What a field is set to, which has no place to be left out.
function Shown.given_to(one: Types.Function, waits: boolean): string
  local param = one.params[1]
  return if param == nil then "" else ("%s: %s"):format(param.name, Shown.type_of(param.type, true, waits)) end
end

--- What a function gives: nothing, a value, or an array of several.
function Shown.results(all: {Types.Type}, into: boolean, waits: boolean): string
  local first = all[1]
  if first == nil then return "void" end
  if #all == 1 then return Shown.type_of(first, into, waits) end
  local out: mut {string} = {}
  for _, one in ipairs(all) do
    add(out, Shown.type_of(one, into, waits))
  end
  return "[" .. table.concat(out, ", ") .. "]"
end

--- The name of a method in TypeScript, where `new` alone is how a class is called.
function Shown.method(name: string): string
  return if name == "new" then "\"new\"" else name end
end

--- What a call of cosmic gives, or one that it makes, `into` cosmic.
function Shown.given(all: {Types.Type}, into: boolean, waits: boolean): string
  local plain = Shown.results(all, into, waits)
  if not waits then return plain end
  return (if into then plain .. " | " else "" end) .. "Promise<" .. plain .. ">"
end

--- How TypeScript spells a `t` that cosmic gives, or that goes `into` cosmic, which takes more than it gives.
function Shown.type_of(t: Types.Type, into: boolean, waits: boolean): string
  local of, calls = t.of, t.calls
  if calls ~= nil then
    local first = calls.results[1]
    local step = if first ~= nil then first.of else nil end
    if not into and Types.walks(calls) and step ~= nil then
      local each: mut {Types.Type} = { step }
      for i, result in ipairs(calls.results) do
        if i > 1 then each[#each + 1] = result end
      end
      return "IterableIterator<" .. Shown.results(each, false, waits) .. ">"
    end
    -- What a function of the page takes comes from cosmic, and what it gives goes there.
    return ("(%s) => %s"):format(Shown.parameters(calls, not into, waits), Shown.given(calls.results, into, waits))
  end
  if t.kind == "optional" and of ~= nil then
    local shown = Shown.type_of(of, into, waits)
    return (if of.kind == "function" then "(" .. shown .. ")" else shown end) .. " | null"
  end
  if not into then return t.ts end
  if t.kind == "text" or t.kind == "bytes" then return "Data" end
  if t.kind == "integer" or t.kind == "wide" then return "number | bigint" end
  if t.kind ~= "union" or t.name ~= nil then return t.ts end
  local forms: mut {string} = {}
  for _, member in ipairs(t.members or {}) do
    add(forms, Shown.type_of(member, true, waits))
  end
  return table.concat(forms, " | ")
end

--- The parameters as JavaScript declares them, or as it hands them on.
local function given(one: Types.Function, declared: boolean): string
  local out: mut {string} = {}
  for _, param in ipairs(one.params) do
    add(out, (if declared and param.rest == true then "..." else "" end) .. called(param.name))
  end
  return table.concat(out, ", ")
end

--- The files of each module of `library`, by the module's file.
function Page.write(library: Types.Library): {string: Page.Files}
  local files: mut {string: string} = {}
  local waits: mut {string: boolean} = {}
  for _, module in ipairs(library.modules) do
    files[module.path] = module.file
    waits[module.path] = module.waits
  end
  --- The body of the function that asks for the `at`th thing.
  local function calls(out: Out, one: Types.Function, at: integer, of?: Types.Type): string
    local takes: mut {string} = {}
    local gives: mut {string} = {}
    if of ~= nil then takes[#takes + 1] = "T.self" end
    for _, param in ipairs(one.params) do
      local each = param.type.of
      add(takes, if param.rest == true and each ~= nil then ("T.rest(%s)"):format(describes(out, files, each)) else describes(out, files, param.type) end)
    end
    for _, result in ipairs(one.results) do
      add(gives, describes(out, files, result))
    end
    local args = given(one, false)
    local name = if of ~= nil then of.teal .. ":" .. one.name else out.module.name .. "." .. one.name end
    return ("return %s(%d, %s, [%s], [%s], [%s]);"):format(if out.module.waits and not one.value and one.sets ~= true then "wait" else "call" end, at - 1, quoted(name), table.concat(takes, ", "), table.concat(gives, ", "),
      if of == nil then args elseif args == "" then "this" else "this, " .. args end)
  end
  local made: mut {string: Page.Files} = {}
  local asks = Glue.asks(library)
  local invoked: mut {integer: integer} = {}
  for at, ask in ipairs(asks) do
    local of = ask.of
    if ask.does == "invokes" and of ~= nil then invoked[of.id] = at - 1 end
  end
  for _, module in ipairs(library.modules) do
    local out: Out = { module = module, lines = {}, imports = {}, invoked = invoked }
    local js = out.lines
    local ts: mut {string} = {}
    comment(js, module.doc, "")
    add(js, ("export const %s = {"):format(module.name))
    local values: mut {string} = {}
    for at, ask in ipairs(asks) do
      local one = ask.calls
      if ask.module == module and ask.of == nil and one ~= nil then
        add(js, if one.value then ("  get %s() { %s },"):format(one.name, calls(out, one, at)) else ("  %s(%s) { %s },"):format(one.name, given(one, true), calls(out, one, at)) end)
        comment(values, one.doc, "  ")
        add(values, if one.value then ("  readonly %s: %s;"):format(one.name, Shown.results(one.results, false, module.waits)) else ("  %s(%s): %s;"):format(Shown.method(one.name), Shown.parameters(one, true, module.waits), Shown.given(one.results, false, module.waits)) end)
      end
    end
    add(js, "};")
    for _, t in ipairs(module.types) do
      local name = t.name or ""
      local short = name:match("[^.]+$") or name
      local around = name:match("^(.*)%.[^.]+$")
      local space = module.name .. (if around ~= nil then "." .. around else "" end)
      add(ts, ("export namespace %s {"):format(space))
      comment(ts, t.doc or "", "  ")
      if t.kind == "held" then
        local ends = "close"
        for _, one in ipairs(t.methods or {}) do
          if one.name == "abort" then ends = "abort" end
        end
        local is: mut {string} = {}
        for _, kind in ipairs(Types.kinds(t)) do
          add(is, quoted(kind.teal))
        end
        local extends: mut {string} = {}
        for _, super in ipairs(t.supers or {}) do
          -- One that gives promises has other types than one that does not.
          if (waits[super.module or ""] == true) == module.waits then add(extends, super.ts) end
        end
        add(js, ("class %s extends %s {"):format(class_of(t), if module.waits then "Waiting" else "Held" end))
        add(js, ("  static is = [%s];"):format(table.concat(is, ", ")))
        add(ts, ("  interface %s extends %s {"):format(short, if #extends == 0 then (if module.waits then "AsyncDisposable" else "Disposable" end) else table.concat(extends, ", ") end))
        for at, ask in ipairs(asks) do
          local one = ask.calls
          if ask.of == t then
            if one ~= nil then
              -- One that gives something, as `close` of a writer of Protobuf ends a part of it, does not let the object go. One that can be
              -- given up (`abort`) is so, as its `close` keeps what was written: after a `close` that does nothing.
              if one.name == ends and #one.params == 0 and #one.results == 0 then
                add(js, ("  static ends = %s;"):format(quoted(ends)))
              end
              add(js, if one.value then ("  get %s() { %s }"):format(one.name, calls(out, one, at, t))
                elseif one.sets == true then ("  set %s(value) { %s }"):format(one.name, (calls(out, one, at, t):gsub("^return ", "")))
                else ("  %s(%s) { %s }"):format(one.name, given(one, true), calls(out, one, at, t)) end)
              comment(ts, one.doc, "    ")
              add(ts, if one.value then ("    get %s(): %s;"):format(one.name, Shown.results(one.results, false, module.waits))
                elseif one.sets == true then ("    set %s(%s);"):format(one.name, Shown.given_to(one, module.waits)) else ("    %s(%s): %s;"):format(Shown.method(one.name), Shown.parameters(one, true, module.waits), Shown.given(one.results, false, module.waits)) end)
            elseif ask.does == "spells" then
              add(js, ("  toString() { return call(%d, %s, [T.self], [T.string], [this]); }"):format(at - 1, quoted(t.teal)))
              add(ts, "    toString(): string;")
            else
              add(js, ("  static release = %d;"):format(at - 1))
            end
          end
        end
        add(js, "}")
        add(js, ("export const %s = T.held(%s, %s);"):format(descriptor(t), class_of(t), quoted(t.teal)))
        add(ts, "  }")
      elseif t.kind == "record" then
        local fields: mut {string} = {}
        add(ts, ("  interface %s {"):format(short))
        for _, field in ipairs(t.fields or {}) do
          local of = field.type.of
          local maybe = field.type.kind == "optional" and of ~= nil
          local held = if maybe and of ~= nil then of else field.type end
          add(fields, ("%s: %s"):format(field.name, describes(out, files, field.type)))
          comment(ts, field.doc, "    ")
          add(ts, ("    %s%s: %s;"):format(field.name, if maybe then "?" else "" end,
            -- A function in a record is the page's: cosmic calls it.
            Shown.type_of(held, held.kind == "function", module.waits)))
        end
        add(ts, "  }")
        add(js, ("export const %s = T.record(%s, {%s});"):format(descriptor(t), quoted(t.teal), table.concat(fields, ", ")))
      else
        add(js, ("export const %s = %s;"):format(descriptor(t), describes(out, files, unnamed(t))))
        local forms: mut {string} = {}
        for _, value in ipairs(t.values or {}) do
          add(forms, quoted(value))
        end
        for _, member in ipairs(t.members or {}) do
          add(forms, member.ts)
        end
        add(ts, ("  type %s = %s;"):format(short, table.concat(forms, " | ")))
      end
      add(ts, "}")
    end
    comment(ts, module.doc, "")
    add(ts, ("export declare const %s: {"):format(module.name))
    for _, line in ipairs(values) do
      add(ts, line)
    end
    add(ts, "};")
    local head: mut {string} = { ("// %s for JavaScript. Written by js/generate.tl."):format(module.path), "import {T, call, wait, Held, Waiting} from './core.js';" }
    local others: mut {string} = {}
    for file in pairs(out.imports) do
      add(others, file)
    end
    table.sort(others)
    for _, file in ipairs(others) do
      local names: mut {string} = {}
      for name in pairs(out.imports[file] or {}) do
        add(names, name)
      end
      table.sort(names)
      add(head, ("import {%s} from './%s.js';"):format(table.concat(names, ", "), file))
    end
    -- What the types name of another module.
    local body = table.concat(ts, "\n")
    local top: mut {string} = { ("// %s for TypeScript. Written by js/generate.tl."):format(module.path), "import type {Data, JsonValue, SqlValue} from './core.js';" }
    for _, other in ipairs(library.modules) do
      if other ~= module and body:find("%f[%w_]" .. other.name .. "%.%u") ~= nil then
        top[#top + 1] = ("import type {%s} from './%s.js';"):format(other.name, other.file)
      end
    end
    made[module.file] = { js = table.concat(head, "\n") .. "\n\n" .. table.concat(js, "\n") .. "\n", types = table.concat(top, "\n") .. "\n\n" .. body .. "\n" }
  end
  return made
end

return Page
