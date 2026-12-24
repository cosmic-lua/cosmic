--- The members a declaration hands out by standing for another type:
--- `type Connection = raw_sqlite.Handle` hands out the fields and methods of
--- the record it names, as [`Sqlite.Connection.exec_result`] reads, and `record
--- Options is raw_http.Options` those of its base. One rule for
--- `cosmic docs` ([`cosmic.doc`]), which reads it off a database, and
--- for the links `cosmic fix` checks and the build indexes
--- ([`internal.build.symbol_index`]), which read it off rows held in memory: each
--- gives the rule its rows through a [`Source`].

local record alias_members
  --- What the rule reads of a row of `docs` ([`internal.build.schema`]).
  interface Declared
    mut module: string
    mut symbol: string
    mut source_symbol: string
    kind: string
    signature: string
  end

  --- Where the rule finds the rows it follows a declaration through.
  --- Each returns nil and why only when its rows cannot be read; nil beside an empty reason is none.
  record Source<T>
    --- The first record, interface, enum or `type X = Y` of `module`
    --- that its source spells `name`, or nil for none.
    declared: function(module: string, name: string): T?, string
    --- The first record, interface, enum or `type X = Y` that `module`
    --- exports as `name`, or nil for none.
    exported: function(module: string, name: string): T?, string
    --- The module that `module`'s own block binds `name` to
    --- ([`internal.build.syntax_analyzer`]'s `Bound`), or nil for none.
    bound: function(module: string, name: string): string?, string
    --- What is declared directly under `target`, its nested types among
    --- them, less any named `_...` that is no metamethod: what it hands to
    --- a declaration that stands for it.
    under: function(target: T): {T}?, string
    --- `member`, a member of the type `owner` stands for, as `owner`'s
    --- own member named `name`. `alias` is set for a type nested in the
    --- one `owner` stands for: the signature of the alias `owner` hands it
    --- out as (`type Tag = items.Item.Tag`), which `owner`'s module
    --- resolves, and no signature of the member's own module does.
    as_member: function(owner: T, member: T, name: string, alias?: string): T
  end

  --- A type a reference hands members from, and what that type declares itself.
  record Handed<T>
    target: T
    members: {T}
  end
end

--- The types `declared` stands for, each as its module spelled it less
--- its type arguments (`Holds` for `Holds<string>`): one
--- for an alias, the bases of a record or interface that extends any
--- (comma separated), less an array part among them, none otherwise.
--- [`internal.cosmic.symbols`]'s `named_types` reads the same in SQL.
function alias_members.references(declared: alias_members.Declared): {string}
  local out: mut {string} = {}
  local signature = declared.signature:gsub("%b<>", ""):gsub("%b{}", "")
  local alias = signature:match("^type [%w_]+ = ([%w_%.]+)$")
  if alias ~= nil then
    out[1] = alias
    return out
  end
  -- One written on one line is given whole, so the list is the declaration's own only right after its name.
  local keyword, bases = signature:gsub("^local ", ""):gsub("^global ", ""):match("^(%a+) [%w_]+ is ([%w_%.,%s]+)$")
  if keyword ~= "record" and keyword ~= "interface" then return out end
  if bases ~= nil then
    for base in bases:gmatch("[%w_%.]+") do
      out[#out + 1] = base
    end
  end
  return out
end

--- The record a module's value is typed as, read off the signature of
--- the module's own row, which [`internal.build.syntax_analyzer`] writes as the value's
--- declaration (`local module: Module`) when the module returns a name
--- other than that record; nil for any other signature. The value's
--- members are that record's: `order` of cmd.cosmic.cli is the row
--- `Module.order`.
function alias_members.value_record(signature: string): string?
  return signature:match("^local [%a_][%w_]*: ([%a_][%w_]*)$")
end

--- How many aliases of aliases a reference is followed through.
local DEPTH <const> = 4

--- Whether `row` is a record, interface or enum: a type with members of
--- its own, where following a reference ends.
local function concrete(row: alias_members.Declared): boolean
  return row.kind == "record" or row.kind == "interface" or row.kind == "enum"
end

--- The type `reference`, written in `module` as `name.Member`, names
--- through the module `module` binds `name` to: the one that module
--- exports as `Member`. Nil and "" when it names none, or nil and why.
local function bound_type<T is alias_members.Declared>(source: alias_members.Source<T>,
                                                       module: string,
                                                       reference: string): T?, string
  local stem, rest = reference:match("^([%w_]+)%.([%w_%.]+)$")
  if stem == nil or rest == nil then
    return nil, ""
  end
  local other, other_trouble = source.bound(module, stem)
  if other == nil then
    -- Nil beside an empty reason: the module binds the name to none.
    return nil, other_trouble
  end
  return source.exported(other, rest)
end

--- Whether `row` declares a type: a record, interface or enum, or another name for one (`type X = Y`).
function alias_members.is_type(row: alias_members.Declared): boolean
  return concrete(row) or row.signature:match("^type [%w_]+ = ") ~= nil
end

--- An alias a reference goes on through (`holder`), and what the reference names under it (`rest`, `.Tag`).
local record Held<T>
  holder?: T
  rest: string
end

--- The alias that `reference`, written in `module`, goes on through when what it names in full is no row of its
--- own: of `items.Item.Tag`, where the module bound to `items` exports `Item` as another name for a type, that
--- `Item`, and `.Tag` under it. No `holder` for none; nil and why when `source` cannot be read.
local function bound_holder<T is alias_members.Declared>(source: alias_members.Source<T>, module: string,
                                                         reference: string): Held<T>?, string
  local stem, path = reference:match("^([%w_]+)%.([%w_%.]+)$")
  if stem == nil or path == nil then return { rest = "" }, "" end
  local other, other_trouble = source.bound(module, stem)
  if other == nil then
    if other_trouble ~= "" then return nil, other_trouble end
    return { rest = "" }, ""
  end
  local prefix, rest = path:match("^(.*)(%.[^.]*)$")
  while prefix ~= nil and rest ~= nil do
    local held, held_trouble = source.exported(other, prefix)
    if held ~= nil then return { holder = held, rest = rest }, "" end
    if held_trouble ~= "" then return nil, held_trouble end
    local shorter, last = prefix:match("^(.*)(%.[^.]*)$")
    if shorter == nil or last == nil then break end
    prefix, rest = shorter, last .. rest
  end
  return { rest = "" }, ""
end

--- What a reference names of the types its module declares
--- ([`scoped`]): the type itself (`found`), or the type its first name
--- is (`holder`), which hides any module the file binds that name to.
local record Scoped<T>
  found?: T
  holder?: T
end

--- What `reference`, written in the declaration of `module` whose
--- source symbol is `written`, names of the types the module declares,
--- as Teal scopes a type's name: under each record that encloses it,
--- innermost first, then at the top. Neither field set when it names
--- none; nil and why when `source` cannot be read.
local function scoped<T is alias_members.Declared>(source: alias_members.Source<T>,
                                                   module: string, written: string,
                                                   reference: string): Scoped<T>?, string
  local stem = reference:match("^([%w_]+)%.")
  local scope = written:match("^(.*)%.[^.]*$") or ""
  while true do
    local prefix = if scope ~= "" then scope .. "." else "" end
    local found, trouble = source.declared(module, prefix .. reference)
    if found == nil and trouble ~= "" then
      return nil, trouble
    end
    -- A declaration does not name itself: `type Options = Options` in a
    -- record names the `Options` outside it.
    if found ~= nil and found.source_symbol ~= written then
      return { found = found }, ""
    end
    if stem ~= nil then
      local holder, holder_trouble = source.declared(module, prefix .. stem)
      if holder_trouble ~= "" then
        return nil, holder_trouble
      end
      if holder ~= nil and holder.source_symbol ~= written then
        return { holder = holder }, ""
      end
    end
    if scope == "" then
      return {}, ""
    end
    scope = scope:match("^(.*)%.[^.]*$") or ""
  end
end

--- The record, interface or enum that `reference`, written in the
--- declaration `from`, names: one its module declares, as Teal scopes
--- the name ([`scoped`]), or one another module exports under the name
--- its qualifier is bound to there ([`Stream.ArchiveEntry`] of
--- [`cosmic.archive`], where `local Stream = require("cosmic.stream")`;
--- `raw_sqlite.Handle`, [`sqlite.Handle`] of [`internal.cosmic.sqlite`]),
--- followed on through each alias it meets ([`Compress.Stream`]), in any
--- module. Nil and "" when it names none, or past `DEPTH` aliases, which a
--- cycle of them reaches; nil and why when `source` cannot be read.
function alias_members.resolved<T is alias_members.Declared>(source: alias_members.Source<T>,
                                                             from: T,
                                                             reference: string): T?, string
  local depth = 0
  while true do
    local named, named_trouble = scoped(source, from.module, from.source_symbol, reference)
    if named == nil then
      return nil, named_trouble
    end
    local found, found_trouble, holder = named.found, "", named.holder
    if holder ~= nil then
      -- The first name is a type of the module's own: `Stream.X` under
      -- `type Stream = Y` is `Y.X`.
      local onward = if not concrete(holder) then alias_members.references(holder)[1] else nil end
      local tail = reference:match("%..*$")
      if onward == nil or tail == nil or depth >= DEPTH then
        return nil, ""
      end
      from, reference, depth = holder, onward .. tail, depth + 1
    else
      if found == nil then
        found, found_trouble = bound_type(source, from.module, reference)
      end
      local rest = ""
      if found == nil then
        if found_trouble ~= "" then return nil, found_trouble end
        local held, held_trouble = bound_holder(source, from.module, reference)
        if held == nil then return nil, held_trouble end
        found, rest = held.holder, held.rest
      end
      if found == nil then
        -- Nil beside an empty reason: the reference names none.
        return nil, ""
      end
      if concrete(found) then
        return if rest == "" then found else nil end, ""
      end
      local onward = alias_members.references(found)[1]
      if onward == nil or depth >= DEPTH then
        return nil, ""
      end
      from, reference, depth = found, onward .. rest, depth + 1
    end
  end
end

--- Whether `row` is a field that is called: its type a function, a generic or an optional one too (`into: function<T>(...)`,
--- `f?: function()`), or a name, of its module or another's, for one (`f: Fn` of `type Fn = function()`). Nil and why
--- when `source` cannot be read.
function alias_members.is_call<T is alias_members.Declared>(source: alias_members.Source<T>, row: T): boolean?, string
  if row.kind ~= "field" then return false, "" end
  local signature = row.signature:gsub("^mut ", "")
  if signature:match("^[%w_]+%??: function[<(]") ~= nil then return true, "" end
  local from = row
  local reference = signature:match("^[%w_]+%??: ([%w_%.]+)%??$")
  for _ = 1, DEPTH do
    if reference == nil then return false, "" end
    local named, trouble = scoped(source, from.module, from.source_symbol, reference)
    if named == nil then return nil, trouble end
    local found = named.found
    if found == nil and named.holder == nil then
      local other, other_trouble = bound_type(source, from.module, reference)
      if other == nil and other_trouble ~= "" then return nil, other_trouble end
      found = other
    end
    if found == nil or concrete(found) then return false, "" end
    if found.signature:match("^type [%w_]+ = function[<(]") ~= nil then return true, "" end
    from, reference = found, alias_members.references(found)[1]
  end
  return false, ""
end

--- The types whose members `reference`, written in the declaration `from`, hands to it: the one it names
--- ([`alias_members.resolved`]) and, after each, its bases. A member of an earlier one stands for one of the same
--- name in a later. Empty when it names none; nil and why when `source` cannot be read.
function alias_members.handed<T is alias_members.Declared>(source: alias_members.Source<T>, from: T,
                                                           reference: string): {alias_members.Handed<T>}?, string
  local out: mut {alias_members.Handed<T>} = {}
  local seen: mut {string: boolean} = {}
  local function add(declaring: T, named: string): boolean, string
    local target, target_trouble = alias_members.resolved(source, declaring, named)
    if target == nil then
      if target_trouble ~= "" then return false, target_trouble end
      return true, ""
    end
    local key = target.module .. "\n" .. target.source_symbol
    if seen[key] == true then return true, "" end
    seen[key] = true
    local members, members_trouble = source.under(target)
    if members == nil then return false, members_trouble end
    out[#out + 1] = { target = target, members = members }
    for _, base in ipairs(alias_members.references(target)) do
      local ok, trouble = add(target, base)
      if not ok then return false, trouble end
    end
    return true, ""
  end
  local ok, trouble = add(from, reference)
  if not ok then return nil, trouble end
  return out, ""
end

--- The members named `name` of the types `owners` stand for, or of their
--- bases, each as the owner's own member ([`Handle.close`] of
--- [`cosmic.sqlite`] for the `close` of the record its `Handle`
--- aliases). Where several types hand an owner that name, the first of
--- them does: each base in the order written, with its own bases before
--- the next.
function alias_members.named<T is alias_members.Declared>(source: alias_members.Source<T>,
                                                          owners: {T}, name: string): {T}?, string
  local out: mut {T} = {}
  for _, owner in ipairs(owners) do
    local found = false
    for _, reference in ipairs(alias_members.references(owner)) do
      if found then break end
      local handed, trouble = alias_members.handed(source, owner, reference)
      if handed == nil then
        return nil, trouble
      end
      for _, from in ipairs(handed) do
        if found then break end
        for _, member in ipairs(from.members) do
          if member.source_symbol:match("([^.:]*)$") == name then
            found = true
            out[#out + 1] = source.as_member(owner, member, name,
              if alias_members.is_type(member) then "type " .. name .. " = " .. reference .. "." .. name else nil end)
          end
        end
      end
    end
  end
  return out, ""
end

return alias_members
