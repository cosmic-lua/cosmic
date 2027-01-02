--- Reads the canonical text of a type or a declaration into a store ([`lang.types`]'s `decode` and
--- `decode_declaration`).

local type TypeForms = require("lang.type_forms")
local type Type = TypeForms.Type
local type Store = TypeForms.Store
local type Decl = TypeForms.Decl
local type Alt = TypeForms.Alt
local type Param = TypeForms.Param
local type TParam = TypeForms.TParam
local type Body = TypeForms.Body
local type DeclParam = TypeForms.DeclParam
local TypeFacts = require("lang.type_facts")
local TypeText = require("lang.type_text")
local TypeIntern = require("lang.type_intern")

-- Decoding ---------------------------------------------------------------------------

local record Reader
  text: string
  mut at: integer
  store: Store
end

local record TypeReader
  type Reader = Reader
end

local DECL_KINDS <const>: {string: TypeForms.DeclKind} = {
  record = "record", class = "class", interface = "interface", enum = "enum", integer_enum = "integer_enum",
  userdata = "userdata", alias = "alias",
}

function TypeReader.fail(r: Reader, message: string): never
  error("types: " .. message .. " (at byte " .. tostring(r.at) .. ")", 0)
end

function TypeReader.skip(r: Reader)
  r.at = r.text:find("%S", r.at) or (#r.text + 1)
end

--- Returns what comes next: "(", ")", a quote, "a" for an atom, or "" at the end.
local function peek(r: Reader): string
  TypeReader.skip(r)
  local c = r.text:sub(r.at, r.at)
  if c == "(" or c == ")" or c == '"' or c == "" then
    return c
  end
  return "a"
end

local function open(r: Reader)
  if peek(r) ~= "(" then
    TypeReader.fail(r, "expected (")
  end
  r.at = r.at + 1
end

local function close(r: Reader)
  if peek(r) ~= ")" then
    TypeReader.fail(r, "expected )")
  end
  r.at = r.at + 1
end

local function atom(r: Reader): string
  TypeReader.skip(r)
  local word = r.text:match("^[%w_%.]+", r.at)
  if word == nil then
    TypeReader.fail(r, "expected a word")
  end
  r.at = r.at + #word
  return word
end

local function integer(r: Reader): integer
  local word = atom(r)
  local n = if word:match("^%d+$") ~= nil and #word < 10 then math.tointeger(tonumber(word)) else nil end
  if n == nil then
    TypeReader.fail(r, "expected a number, not " .. word)
  end
  return n
end

local function string_of(r: Reader): string
  if peek(r) ~= '"' then
    TypeReader.fail(r, "expected a string")
  end
  local text = r.text
  local out: mut {string} = {}
  local from = r.at + 1
  while true do
    local stop = text:find('["\\]', from)
    if stop == nil then
      TypeReader.fail(r, "unclosed string")
    end
    out[#out + 1] = text:sub(from, stop - 1)
    if text:sub(stop, stop) == '"' then
      r.at = stop + 1
      return table.concat(out)
    end
    local digits = text:match("^%d%d%d", stop + 1)
    local byte = if digits ~= nil then math.tointeger(tonumber(digits)) else nil end
    if byte == nil or byte > 255 then
      TypeReader.fail(r, "a string has a bad escape")
    end
    out[#out + 1] = string.char(byte)
    from = stop + 4
  end
end

--- Returns the word after the next `(` without reading it, or "" if the next token is not `(`.
local function head(r: Reader): string
  TypeReader.skip(r)
  return r.text:match("^%(%s*([%w_%.]+)", r.at) or ""
end

local function expect(r: Reader, word: string)
  open(r)
  local found = atom(r)
  if found ~= word then
    TypeReader.fail(r, "(" .. word .. " expected, not (" .. found)
  end
end

--- Enters one more level of nesting, failing if depth exceeds [`TypeIntern.MAX_DEPTH`].
local function descend(r: Reader)
  local store = r.store
  store.depth = store.depth + 1
  if store.depth > TypeIntern.MAX_DEPTH then
    TypeReader.fail(r, "text nests deeper than " .. tostring(TypeIntern.MAX_DEPTH))
  end
end

--- Returns the declaration at `module` and `name`, from the store or the loader.
local function resolve(r: Reader, module: string, name: string): Decl
  local store = r.store
  local found = store:find(module, name)
  if found ~= nil then
    -- A declaration that is not being read must have a body. A declaration with no body was declared and never
    -- defined.
    if found.body == nil and store.building[TypeIntern.path_key(module, name)] ~= true then
      TypeReader.fail(r, "the declaration " .. module .. " " .. name .. " has no body")
    end
    return found
  end
  local fields = if module == TypeFacts.SHAPES then TypeFacts.shape_of_name(name) else nil end
  if fields ~= nil then
    -- A shape's declaration is read from its name, in any store.
    return TypeReader.read_declaration(store, "(decl record " .. TypeText.quote(module) .. " " .. TypeText.quote(name) .. " (tparams) (supers) (fields" ..
        fields .. ") (elements) (methods) (values))", module, name)
  end
  local literal = if module == TypeFacts.LITERALS then TypeFacts.literal_of_name(name) else nil end
  if literal ~= nil then
    -- A literal type's declaration is made from its name, in any store.
    local t = TypeIntern.literal_of(store, literal)
    return if (t.tag == "named") then t.decl else TypeReader.fail(r, "a literal type is an enum") end
  end
  local loader = store.loader
  if loader ~= nil then
    local text = loader(module, name)
    if text ~= nil then
      return TypeReader.read_declaration(store, text, module, name)
    end
  end
  return TypeReader.fail(r, "there is no declaration " .. module .. " " .. name)
end

--- Reads a parameter or field type and whether `(opt T)` marks it omittable.
local function read_slot(r: Reader): Type, boolean
  if head(r) == "opt" then
    expect(r, "opt")
    local t = TypeReader.read_type(r)
    close(r)
    return t, true
  end
  return TypeReader.read_type(r), false
end

--- Reads the names inside ` (params ...)` if `r` is at one, or returns nil otherwise.
local function read_params(r: Reader): {string}?
  if peek(r) ~= "(" or head(r) ~= "params" then return nil end
  expect(r, "params")
  local names: mut {string} = {}
  while peek(r) ~= ")" do names[#names + 1] = string_of(r) end
  close(r)
  return names
end

local function read_types(r: Reader): mut {Type}
  local out: mut {Type} = {}
  while peek(r) ~= ")" do
    out[#out + 1] = TypeReader.read_type(r)
  end
  return out
end

local function read_alt(r: Reader): Alt
  open(r)
  local items: mut {Type} = {}
  local tail: Type?
  while peek(r) ~= ")" do
    local word = head(r)
    if word == "..." then
      expect(r, "...")
      tail = TypeReader.read_type(r)
      close(r)
    else
      items[#items + 1] = TypeReader.read_type(r)
    end
  end
  close(r)
  return { items = items, tail = tail }
end

local function read_fn(r: Reader): Type
  expect(r, "tp")
  local tparams: mut {TParam} = {}
  while peek(r) ~= ")" do
    TypeReader.skip(r)
    if r.text:match("^_%f[^%w_%.]", r.at) ~= nil then
      atom(r)
      tparams[#tparams + 1] = {}
    else
      tparams[#tparams + 1] = { bound = TypeReader.read_type(r) }
    end
  end
  close(r)
  open(r)
  local params: mut {Param} = {}
  local rest: Type?
  while peek(r) ~= ")" do
    if head(r) == "rest" then
      expect(r, "rest")
      rest = TypeReader.read_type(r)
      close(r)
    else
      local t, omittable = read_slot(r)
      params[#params + 1] = { type = t, omittable = omittable }
    end
  end
  close(r)
  expect(r, "rets")
  local rets: mut {Alt} = {}
  while peek(r) ~= ")" do
    rets[#rets + 1] = read_alt(r)
  end
  close(r)
  return r.store:fn({ tparams = tparams, params = params, rest = rest, rets = rets })
end

function TypeReader.read_type(r: Reader): Type
  descend(r)
  local store = r.store
  local result: Type = store.invalid
  local c = peek(r)
  if c == "a" then
    local word = atom(r)
    local found = store.atoms[word]
    if found == nil then
      TypeReader.fail(r, "there is no type " .. word)
    end
    result = found
  elseif c == "(" then
    open(r)
    local word = atom(r)
    if word == "array" or word == "marray" then
      result = store:array(TypeReader.read_type(r), word == "marray")
    elseif word == "map" or word == "mmap" then
      local key = TypeReader.read_type(r)
      result = store:map(key, TypeReader.read_type(r), word == "mmap")
    elseif word == "union" then
      result = store:union(read_types(r))
    elseif word == "ref" or word == "val" then
      local module = string_of(r)
      local name = string_of(r)
      local decl = resolve(r, module, name)
      result = store:named(decl, read_types(r), word == "val")
    elseif word == "var" then
      local depth = integer(r)
      result = store:var(depth, integer(r))
    elseif word == "fn" then
      result = read_fn(r)
    else
      TypeReader.fail(r, "there is no form " .. word)
    end
    close(r)
  else
    TypeReader.fail(r, "expected a type")
  end
  store.depth = store.depth - 1
  return result
end

local function read_field_names(name: string): {string}
  local names: mut {string} = {}
  for part in (name .. "."):gmatch("([^.]*)%.") do
    names[#names + 1] = part
  end
  return names
end

--- Fails unless `r`'s text is UTF-8, which the text of every module and name is.
function TypeReader.check_utf8(r: Reader)
  if utf8.len(r.text) == nil then
    TypeReader.fail(r, "text is not UTF-8")
  end
end

--- Reads the body of `decl` from `r`, after `(decl`, the kind, the path, and `(tparams` have been read.
local function read_body(r: Reader, decl: Decl): Body
  local store = r.store
  local body: Body = { tparams = {}, supers = {}, fields = {}, methods = {}, values = {} }
  while peek(r) ~= ")" do
    expect(r, "tparam")
    local param: DeclParam = { name = string_of(r) }
    if peek(r) ~= ")" then
      param.bound = TypeReader.read_type(r)
    end
    close(r)
    body.tparams[#body.tparams + 1] = param
  end
  close(r)
  -- Declare the arity before reading the rest of the body, which may use `decl`.
  store:declare(decl.kind, decl.module, decl.names, #body.tparams)
  expect(r, "supers")
  body.supers = read_types(r)
  close(r)
  expect(r, "fields")
  while peek(r) ~= ")" do
    expect(r, "field")
    local field_name = string_of(r)
    local mutable = false
    TypeReader.skip(r)
    if r.text:match("^mut%f[^%w_%.]", r.at) ~= nil then
      atom(r)
      mutable = true
    end
    local t, omittable = read_slot(r)
    local params = read_params(r)
    close(r)
    body.fields[#body.fields + 1] = { name = field_name, type = t, mut = mutable, omittable = omittable, params = params }
  end
  close(r)
  expect(r, "elements")
  TypeReader.skip(r)
  local array_mut = r.text:match("^mut%f[^%w_%.]", r.at) ~= nil
  if array_mut then
    atom(r)
  end
  if peek(r) ~= ")" then
    body.array = TypeReader.read_type(r)
    body.array_mut = array_mut
  elseif array_mut then
    TypeReader.fail(r, "`mut` with no array part")
  end
  close(r)
  expect(r, "methods")
  while peek(r) ~= ")" do
    expect(r, "method")
    local method_name = string_of(r)
    local method_type = TypeReader.read_type(r)
    table.insert(body.methods, { name = method_name, type = method_type, params = read_params(r) })
    close(r)
  end
  close(r)
  expect(r, "values")
  while peek(r) ~= ")" do
    table.insert(body.values, string_of(r))
  end
  close(r)
  if head(r) == "numbers" then
    expect(r, "numbers")
    local numbers: mut {integer} = {}
    while peek(r) ~= ")" do
      local text = string_of(r)
      local n = if text:match("^%-?%d+$") ~= nil and #text < 21 then math.tointeger(tonumber(text)) else nil end
      if n == nil then
        TypeReader.fail(r, "expected an integer, not " .. text)
      end
      numbers[#numbers + 1] = n
    end
    close(r)
    body.numbers = numbers
  end
  TypeReader.skip(r)
  if r.text:match("^%(alias%f[^%w_]", r.at) ~= nil then
    expect(r, "alias")
    body.alias = TypeReader.read_type(r)
    close(r)
  end
  if peek(r) == "(" then
    expect(r, "schema")
    body.schema = string_of(r)
    close(r)
  end
  return body
end

--- Reads the declaration that `text` spells, with path `module` and `name` if given. Defines it in `store`, or checks
--- that `store` already defines it the same way.
function TypeReader.read_declaration(store: Store, text: string, module: string?, name: string?): Decl
  local r: Reader = { text = text, at = 1, store = store }
  TypeReader.check_utf8(r)
  descend(r)
  expect(r, "decl")
  local kind = atom(r)
  local decl_kind = DECL_KINDS[kind]
  if decl_kind == nil then
    TypeReader.fail(r, "there is no declaration kind " .. kind)
  end
  local path_module = string_of(r)
  local path_name = string_of(r)
  if (module ~= nil and module ~= path_module) or (name ~= nil and name ~= path_name) then
    TypeReader.fail(r, "the declaration " .. path_module .. " " .. path_name .. " answers for " .. tostring(module) .. " " .. tostring(name))
  end
  local decl = store:declare(decl_kind, path_module, read_field_names(path_name))
  local key = TypeIntern.path_key(path_module, path_name)
  local first = store.building[key] ~= true
  if first then
    store.building[key] = true
    store.building_order[#store.building_order + 1] = key
  end
  expect(r, "tparams")
  local body = read_body(r, decl)
  close(r)
  TypeReader.skip(r)
  if r.at <= #text then
    TypeReader.fail(r, "text follows the declaration")
  end
  local made = TypeIntern.normal_body(store, decl, body)
  local held = decl.body
  if held ~= nil then
    if TypeText.declaration_text(decl, made) ~= TypeText.declaration_text(decl, held) then
      TypeReader.fail(r, "the text differs from the declaration " .. decl.name .. " the store holds")
    end
  else
    TypeIntern.give_body(store, decl, made)
  end
  if first then
    store.building[key] = nil
    store.building_order[#store.building_order] = nil
  end
  store.depth = store.depth - 1
  return decl
end

return TypeReader
