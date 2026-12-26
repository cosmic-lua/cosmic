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
  return "$" .. (t.name or ""):gsub("%.", "_")
end

--- A file as it is written: what it takes from the others, by their file.
local record Out
  module: Types.Module
  lines: mut {string}
  imports: mut {string: mut {string: boolean}}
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

--- `name: T, more?: U`, where a parameter that may be left out has only such ones after it.
local function parameters(one: Types.Function): string
  local out: mut {string} = {}
  for i, param in ipairs(one.params) do
    local free = true
    for at, other in ipairs(one.params) do
      if at >= i and other.type.kind ~= "optional" then free = false end
    end
    local of = param.type.of
    local t = if param.type.kind == "optional" and of ~= nil then of else param.type end
    local spelled = if t.kind == "text" or t.kind == "bytes" then "Data" elseif t.kind == "integer" or t.kind == "wide" then "number | bigint" else t.ts end
    add(out, called(param.name) .. (if free then "?: " else ": " end) .. spelled .. (if param.type.kind == "optional" and not free then " | null" else "" end))
  end
  return table.concat(out, ", ")
end

local function given(one: Types.Function): string
  local out: mut {string} = {}
  for _, param in ipairs(one.params) do
    add(out, called(param.name))
  end
  return table.concat(out, ", ")
end

local function returned(one: Types.Function): string
  local first = one.results[1]
  if first == nil then return "void" end
  if #one.results == 1 then return first.ts end
  local all: mut {string} = {}
  for _, result in ipairs(one.results) do
    add(all, result.ts)
  end
  return "[" .. table.concat(all, ", ") .. "]"
end

--- The files of each module of `library`, by the module's file.
function Page.write(library: Types.Library): {string: Page.Files}
  local files: mut {string: string} = {}
  for _, module in ipairs(library.modules) do
    files[module.path] = module.file
  end
  --- The body of the function that asks for the `at`th thing.
  local function calls(out: Out, one: Types.Function, at: integer, of?: Types.Type): string
    local takes: mut {string} = {}
    local gives: mut {string} = {}
    if of ~= nil then takes[#takes + 1] = "T.self" end
    for _, param in ipairs(one.params) do
      add(takes, describes(out, files, param.type))
    end
    for _, result in ipairs(one.results) do
      add(gives, describes(out, files, result))
    end
    local args = given(one)
    local name = if of ~= nil then of.teal .. ":" .. one.name else out.module.name .. "." .. one.name end
    return ("return call(%d, %s, [%s], [%s], [%s]);"):format(at - 1, quoted(name), table.concat(takes, ", "), table.concat(gives, ", "),
      if of == nil then args elseif args == "" then "this" else "this, " .. args end)
  end
  local made: mut {string: Page.Files} = {}
  local asks = Glue.asks(library)
  for _, module in ipairs(library.modules) do
    local out: Out = { module = module, lines = {}, imports = {} }
    local js = out.lines
    local ts: mut {string} = {}
    comment(js, module.doc, "")
    add(js, ("export const %s = {"):format(module.name))
    local values: mut {string} = {}
    for at, ask in ipairs(asks) do
      local one = ask.calls
      if ask.module == module and ask.of == nil and one ~= nil then
        add(js, if one.value then ("  get %s() { %s },"):format(one.name, calls(out, one, at)) else ("  %s(%s) { %s },"):format(one.name, given(one), calls(out, one, at)) end)
        comment(values, one.doc, "  ")
        add(values, if one.value then ("  readonly %s: %s;"):format(one.name, returned(one)) else ("  %s(%s): %s;"):format(one.name, parameters(one), returned(one)) end)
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
        add(js, ("class %s extends Held {"):format(descriptor(t):sub(2)))
        add(ts, ("  interface %s extends Disposable {"):format(short))
        for at, ask in ipairs(asks) do
          local one = ask.calls
          if ask.of == t then
            if one ~= nil then
              -- One that gives something, as that of a writer of Protobuf ends a part of it, does not let the object go.
              if one.name == "close" and #one.params == 0 and #one.results == 0 then
                add(js, "  static closes = true;")
              end
              add(js, if one.value then ("  get %s() { %s }"):format(one.name, calls(out, one, at, t))
                else ("  %s(%s) { %s }"):format(one.name, given(one), calls(out, one, at, t)) end)
              comment(ts, one.doc, "    ")
              add(ts, if one.value then ("    readonly %s: %s;"):format(one.name, returned(one)) else ("    %s(%s): %s;"):format(one.name, parameters(one), returned(one)) end)
            elseif ask.does == "spells" then
              add(js, ("  toString() { return call(%d, %s, [T.self], [T.string], [this]); }"):format(at - 1, quoted(t.teal)))
              add(ts, "    toString(): string;")
            else
              add(js, ("  static release = %d;"):format(at - 1))
            end
          end
        end
        add(js, "}")
        add(js, ("export const %s = T.held(%s, %s);"):format(descriptor(t), descriptor(t):sub(2), quoted(t.teal)))
        add(ts, "  }")
      elseif t.kind == "record" then
        local fields: mut {string} = {}
        add(ts, ("  interface %s {"):format(short))
        for _, field in ipairs(t.fields or {}) do
          local of = field.type.of
          local maybe = field.type.kind == "optional" and of ~= nil
          add(fields, ("%s: %s"):format(field.name, describes(out, files, field.type)))
          comment(ts, field.doc, "    ")
          add(ts, ("    %s%s: %s;"):format(field.name, if maybe then "?" else "" end, if maybe and of ~= nil then of.ts else field.type.ts end))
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
    local head: mut {string} = { ("// %s for JavaScript. Written by js/generate.tl."):format(module.path), "import {T, call, Held} from './core.js';" }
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
