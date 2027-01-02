--- The spelling of a type in the grammar's own words, as an error prints it ([`lang.types`]'s `display`).

local Lexer = require("lang.lexer")
local type TypeForms = require("lang.type_forms")
local type Union = TypeForms.Union
local type Fn = TypeForms.Fn
local type Type = TypeForms.Type
local type Decl = TypeForms.Decl
local type Alt = TypeForms.Alt
local TypeFacts = require("lang.type_facts")

-- Display ----------------------------------------------------------------------

--- What display carries down a type: the names of the type parameters in scope, outermost
--- binder first.
local record Names
  binders: mut {{string}}
  --- Remaining number of types display writes before replacing the rest with `...`.
  mut budget: integer
  --- The root of the display, and the names of the declarations in it, which a type parameter
  --- does not take. Found when the first type parameter is named.
  root: Type
  mut taken?: {string: boolean}
  --- Maps a generic function's type id to the names it was declared with, which are shown if they do not clash with a
  --- name already in use.
  fns?: {integer: {string}}
  --- The names of the parameters of `root`, a function type, as its declaration wrote them.
  params?: {string}
  --- The names that two declarations of the text share ([`Types.clashing`]), written with their modules before them.
  qualify?: {string: boolean}
end

--- Forward declaration for the type writer, called by the part writers defined before it.
local record Show
end

local record Ranked
  rank: integer
  text: string
end

local record SortedAlt
  text: string
  order: string
end

local record TypeShow
end

--- The maximum number of types display writes before ending the rest with `...`.
local DISPLAY_BUDGET <const> = 5000

local NAME_LETTERS <const> = "TUVWXYZABCDEFGHIJKLMNOPQRS"

--- Returns the names of the declarations in `root`.
local function declared_names(root: Type): {string: boolean}
  local taken: mut {string: boolean} = {}
  local seen: mut {integer: boolean} = {}
  local stack: mut {Type} = { root }
  while #stack > 0 do
    local t = stack[#stack]
    stack[#stack] = nil
    if seen[t.id] ~= true then
      seen[t.id] = true
      if (t.tag == "named") then
        -- The first segment of a dotted name is what the text writes first.
        local first = t.decl.names[1]
        if first ~= nil then
          taken[first] = true
        end
      end
      for _, part in ipairs(TypeFacts.parts_of(t)) do
        stack[#stack + 1] = part
      end
    end
  end
  return taken
end

--- Returns the name display gives the type parameter at `index` of the binder with `level` outer binders: a letter,
--- followed by `_` and `level` from the second binder on. Appends `_` while a declaration in the type uses that name
--- (or its first name), so a type variable is never taken for a type. The letters have no `_`, so no two variables
--- get the same name.
local function parameter_name(names: Names, level: integer, index: integer): string
  local name = "P" .. tostring(index) .. (if level == 0 then "" else "_" .. tostring(level) end)
  if index < #NAME_LETTERS then
    local letter = NAME_LETTERS:sub(index + 1, index + 1)
    name = if level == 0 then letter else (letter .. "_" .. tostring(level)) end
  end
  local taken: {string: boolean} = names.taken or declared_names(names.root)
  names.taken = taken
  while taken[name] == true do
    name = name .. "_"
  end
  return name
end

function TypeShow.letter_of(index: integer): string
  if index < #NAME_LETTERS then
    return NAME_LETTERS:sub(index + 1, index + 1)
  end
  return "P" .. tostring(index)
end

--- Sort order for union members when written: atoms in the order of this table, then named types, collections,
--- variables and functions.
local ATOM_RANK <const>: {string: integer} = {
  integer = 1, number = 2, string = 3, boolean = 4, ["true"] = 5, ["false"] = 6, ["nil"] = 7,
  never = 8, any = 9, invalid = 10, Ordered = 11, Numeric = 12, Key = 13,
}

local function rank(t: Type): integer
  if (t.atom == true) then
    local atom_rank = assert(ATOM_RANK[t.tag], "every atom has a rank")
    return atom_rank
  elseif (t.tag == "named") then
    return 20
  elseif (t.tag == "array") or (t.tag == "map") then
    return 30
  elseif (t.tag == "var") then
    return 40
  end
  return 50
end

--- Returns `t` formatted as a list element. A function type is parenthesized unless `last` is true, so following
--- types are not taken for its returns.
local function show_element(t: Type, names: Names, last: boolean): string
  return Show.show(t, names, not last and (t.tag == "fn"))
end

--- Returns `types` written in order, as `show` writes them in a list of type arguments.
local function show_list(types: {Type}, names: Names): {string}
  local out: mut {string} = {}
  for i, t in ipairs(types) do
    out[i] = show_element(t, names, i == #types)
  end
  return out
end

--- Returns the members of `u` formatted as a union without `nil`, in the order that reads best and depends on the
--- types alone.
local function show_members(u: Union, names: Names): string
  local items: mut {Ranked} = {}
  for i, m in ipairs(u.members) do
    items[i] = { rank = rank(m), text = Show.show(m, names, true) }
  end
  table.sort(items, function(a: Ranked, b: Ranked): boolean
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.text < b.text
  end)
  local out: mut {string} = {}
  for i, item in ipairs(items) do
    out[i] = item.text
  end
  return table.concat(out, " | ")
end

--- Returns `t` formatted without `nil`, as `T` is written in an optional parameter `name?: T`.
local function show_without_nil(t: Type, names: Names, last: boolean): string
  if (t.tag == "union") then
    local u: Union = t
    if u.nilable then
      if #u.members == 1 then
        return show_element(u.members[1], names, last)
      end
      return show_members(u, names)
    end
  end
  return show_element(t, names, last)
end

--- Returns `t` formatted as a return item, parenthesizing a function type so it does not take the rest of the list as
--- its own returns.
local function show_item(t: Type, names: Names): string
  if (t.tag == "fn") then
    return "(" .. Show.show(t, names, false) .. ")"
  end
  return Show.show(t, names, false)
end

local function show_alt(alt: Alt, names: Names): string
  local parts: mut {string} = {}
  for _, item in ipairs(alt.items) do
    parts[#parts + 1] = show_item(item, names)
  end
  local tail = alt.tail
  if tail ~= nil then
    parts[#parts + 1] = show_item(tail, names) .. "..."
  end
  return table.concat(parts, ", ")
end

--- Returns the sort key for a function's return alternatives: ordered by item ranks, so that `(true, R)` comes before
--- `(false, E)`, and then by `text`.
local function alt_order(alt: Alt, text: string): string
  local ranks: mut {string} = {}
  for i, item in ipairs(alt.items) do
    ranks[i] = string.format("%02d", rank(item))
  end
  return table.concat(ranks) .. "|" .. text
end

--- Returns the formatted return types of `f` prefixed with `: `, or "" if `f` returns nothing.
local function show_rets(f: Fn, names: Names): string
  local alts: mut {SortedAlt} = {}
  for _, alt in ipairs(f.rets) do
    local text = show_alt(alt, names)
    alts[#alts + 1] = { text = text, order = alt_order(alt, text) }
  end
  if #alts == 0 then
    return ": never"
  end
  if #alts == 1 then
    local text = alts[1].text
    -- A list that begins with a parenthesis and goes on would be read as a parenthesized list
    -- that has ended. So would a union of function types, whose members would be read as
    -- parenthesized lists joined by `|`.
    local alt = f.rets[1]
    assert(alt ~= nil, "one alternative was shown, so the function has one")
    local only = alt.items[1]
    local union_of_functions = only ~= nil and (only.tag == "union") and not only.nilable
    if text:sub(1, 1) == "(" and (#alt.items > 1 or alt.tail ~= nil or union_of_functions) then
      text = "(" .. text .. ")"
    end
    return if text == "" then "" else ": " .. text end
  end
  table.sort(alts, function(a: SortedAlt, b: SortedAlt): boolean
    return a.order < b.order
  end)
  -- Wrap each alternative in parentheses (an empty alternative as `()`, and one with a tail as `(A, T...)`), matching
  -- how the grammar reads them back.
  local out: mut {string} = {}
  for i, alt in ipairs(alts) do
    out[i] = "(" .. alt.text .. ")"
  end
  return ": " .. table.concat(out, " | ")
end

--- Returns true if `given` can be used to show a function's own type parameters: each name is distinct, and none is
--- the name of a type parameter in scope or of a declaration in the type shown, so no name is read as another.
local function free_names(names: Names, given: {string}): boolean
  local taken: {string: boolean} = names.taken or declared_names(names.root)
  names.taken = taken
  local seen: mut {string: boolean} = {}
  for _, b in ipairs(names.binders) do
    for _, n in ipairs(b) do
      seen[n] = true
    end
  end
  for _, n in ipairs(given) do
    if n == "" or seen[n] == true or taken[n] == true then
      return false
    end
    seen[n] = true
  end
  return true
end

local function show_fn(f: Fn, names: Names): string
  local generic = #f.tparams > 0
  local header = "function"
  if generic then
    local letters: mut {string} = {}
    for i = 1, #f.tparams do
      letters[i] = parameter_name(names, #names.binders, i - 1)
    end
    local own: {string} = letters
    local fns = names.fns
    local declared_as = if fns ~= nil then fns[f.id] else nil end
    if declared_as ~= nil and #declared_as == #f.tparams and free_names(names, declared_as) then
      own = declared_as
    end
    names.binders[#names.binders + 1] = own
    local declared: mut {string} = {}
    for i, tp in ipairs(f.tparams) do
      local bound = tp.bound
      declared[i] = assert(own[i]) .. (if bound ~= nil then " is " .. Show.show(bound, names, false) else "" end)
    end
    header = header .. "<" .. table.concat(declared, ", ") .. ">"
  end
  -- An optional parameter, which the type must name, is written `p<position>`.
  local params: mut {string} = {}
  local rest = f.rest
  local given_names = if f == names.root then names.params else nil end
  for i, p in ipairs(f.params) do
    local last = rest == nil and i == #f.params
    local given = if given_names ~= nil then given_names[i] or "" else "" end
    local name = if given ~= "" then given else "p" .. tostring(i) end
    if p.omittable == true then
      params[#params + 1] = name .. "?: " .. show_without_nil(p.type, names, last)
    elseif given ~= "" then
      params[#params + 1] = name .. ": " .. show_element(p.type, names, last)
    else
      params[#params + 1] = show_element(p.type, names, last)
    end
  end
  if rest ~= nil then
    params[#params + 1] = "...: " .. Show.show(rest, names, false)
  end
  local text = header .. "(" .. table.concat(params, ", ") .. ")" .. show_rets(f, names)
  if generic then
    names.binders[#names.binders] = nil
  end
  return text
end

--- Returns the module containing a block declaration (`m@12`), or `module` itself.
local function base_module(module: string): string
  local at = module:find("@", 1, true)
  return if at ~= nil then module:sub(1, at - 1) else module end
end

--- Returns the name of `decl`, prefixed with its module if `qualify` holds the name ([`Types.clashing`]). A
--- declaration in a block is written with the module it is in.
function TypeShow.spelled(decl: Decl, qualify?: {string: boolean}): string
  if qualify == nil or qualify[decl.name] ~= true then
    return decl.name
  end
  return base_module(decl.module) .. "." .. decl.name
end

--- Returns `t` in the grammar's spelling. `parenthesized` is true when a union or a function type would take the text
--- beside it for its own: as a member of a union and under `?`.
function Show.show(t: Type, names: Names, parenthesized: boolean): string
  names.budget = names.budget - 1
  if names.budget < 0 then
    return "..."
  end
  if (t.atom == true) then
    return t.tag
  elseif (t.tag == "named") then
    -- When two declarations in one text share a name, each is written with its module before it.
    local text = TypeShow.spelled(t.decl, names.qualify)
    local body = t.decl.body
    local literal = TypeFacts.literal_value(t)
    if literal ~= nil then
      text = Lexer.lua_string(literal)
      if utf8.len(literal) == nil then
        -- Bytes that are not UTF-8 are written as Lua escapes, so a message is text.
        text = text:gsub("[\128-\255]", function(c: string): string
          return "\\" .. tostring(c:byte())
        end)
      end
    elseif body ~= nil and (TypeFacts.inferred_record(t.decl) or TypeFacts.shape_record(t.decl)) then
      local fields: mut {string} = {}
      for _, f in ipairs(body.fields) do
        local shown_type = Show.show(f.type, names, false)
        if f.omittable == true and shown_type:sub(-1) == "?" then
          -- An omittable field may be nil, which the `?` after its name already shows.
          shown_type = shown_type:sub(1, -2)
        end
        fields[#fields + 1] = (if f.mut == true then "mut " else "" end) .. f.name ..
          (if f.omittable == true then "?" else "" end) .. ": " .. shown_type
      end
      text = "{ " .. table.concat(fields, ", ") .. " }"
    end
    if #t.args > 0 then
      text = text .. "<" .. table.concat(show_list(t.args, names), ", ") .. ">"
    end
    if t.value then
      text = text .. " (declaration)"
    end
    return text
  elseif (t.tag == "array") then
    return (if t.mut then "mut " else "" end) .. "{" .. Show.show(t.element, names, false) .. "}"
  elseif (t.tag == "map") then
    -- A function type as a key is parenthesized: its returns would take the `:` for their own.
    local key = t.key
    return (if t.mut then "mut " else "" end) .. "{" .. Show.show(key, names, (key.tag == "fn")) .. ": " .. Show.show(t.value, names, false) .. "}"
  elseif (t.tag == "union") then
    local u: Union = t
    if u.nilable then
      if #u.members == 1 then
        return Show.show(u.members[1], names, true) .. "?"
      end
      return "(" .. show_members(u, names) .. ")?"
    end
    local text = show_members(u, names)
    return if parenthesized then "(" .. text .. ")" else text end
  elseif (t.tag == "var") then
    local binder = names.binders[#names.binders - t.depth]
    local name = if binder ~= nil then binder[t.index + 1] else nil end
    return name or ("?" .. tostring(t.depth) .. "." .. tostring(t.index))
  elseif (t.tag == "fn") then
    local text = show_fn(t, names)
    return if parenthesized then "(" .. text .. ")" else text end
  end
  return ""
end

--- Returns the names shared by two declarations from different modules in `types` (such as `Request` from two
--- modules), or nil if none clash. A single text that shows all of `types` writes those names with their modules
--- ([`Types.display`]'s `qualify`). Literal types and records shown by their fields are not names, though the fields
--- of those records are inspected.
function TypeShow.clashing(types: {Type}): {string: boolean}?
  local seen: mut {string: Decl} = {}
  local visited: mut {integer: boolean} = {}
  local out: mut {string: boolean} = {}
  local any = false
  local function walk(t: Type)
    if visited[t.id] == true then
      return
    end
    visited[t.id] = true
    if (t.tag == "named") then
      local decl = t.decl
      local body = decl.body
      if body ~= nil and (TypeFacts.inferred_record(decl) or TypeFacts.shape_record(decl)) then
        for _, f in ipairs(body.fields) do
          walk(f.type)
        end
      elseif TypeFacts.literal_value(t) == nil then
        local held = seen[decl.name]
        if held == nil then
          seen[decl.name] = decl
        elseif base_module(held.module) ~= base_module(decl.module) then
          -- Two declarations in one module (a block's own beside the top level's) would read alike even with the
          -- module prefix.
          out[decl.name] = true
          any = true
        end
      end
    end
    for _, part in ipairs(TypeFacts.parts_of(t)) do
      walk(part)
    end
  end
  for _, t in ipairs(types) do
    walk(t)
  end
  return if any then out else nil end
end

function TypeShow.display(t: Type, binders?: {{string}}, fns?: {integer: {string}}, params?: {string},
                          qualify?: {string: boolean}): string
  -- The names belong to the function an optional type holds.
  local root = t
  if t.tag == "union" and t.nilable and #t.members == 1 then
    root = t.members[1]
  end
  local names: Names = { binders = {}, budget = DISPLAY_BUDGET, root = root, fns = fns, params = params, qualify = qualify }
  for _, b in ipairs(binders or {}) do
    names.binders[#names.binders + 1] = b
  end
  return Show.show(t, names, false)
end

function TypeShow.decl_name(decl: Decl): string
  local body = decl.body
  if body == nil or not TypeFacts.shape_record(decl) then
    return decl.name
  end
  local fields: mut {string} = {}
  for _, f in ipairs(body.fields) do
    local shown_type = TypeShow.display(f.type)
    if f.omittable == true and shown_type:sub(-1) == "?" then
      shown_type = shown_type:sub(1, -2)
    end
    fields[#fields + 1] = f.name .. (if f.omittable == true then "?" else "" end) .. ": " .. shown_type
  end
  return "{ " .. table.concat(fields, ", ") .. " }"
end

return TypeShow
