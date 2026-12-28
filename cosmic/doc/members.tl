--- Member lookups for [`cosmic.doc`]: in full, by last name, through an alias, and their uses. Use [`cosmic.doc`]
--- directly; this module is separate only to keep [`cosmic.doc`] smaller.

local type Failure = require("cosmic.failure")
local Removed = require("cosmic.removed")
local Sqlite = require("cosmic.sqlite")
local alias_members = require("internal.cosmic.alias_members")
local symbols = require("internal.cosmic.symbols")
local Types = require("cosmic.doc.types")
local Examples = require("cosmic.doc.examples")
local Search = require("cosmic.doc.search")
local Usage = require("cosmic.doc.usage")
local Pages = require("cosmic.doc.pages")
local type View = Types.View
local type Entry = Types.Entry
local type Taking = Types.Taking
local type Use = Types.Use
local across = Usage.across
local calling_module = Usage.calling_module
local columns = Examples.columns
local linked_module = Usage.linked_module
local database_of = Usage.database_of
local entries_of = Examples.entries_of
local entry_module = Usage.entry_module
local has_links = Search.has_links
local named = Search.named
local text = Examples.text
local type_source = Pages.type_source
local used_as = Usage.used_as
local uses_of = Usage.uses_of
local value_record = Usage.value_record

--- Member lookups declared on one record so they can call one another before definition: dotted queries through a
--- type alias, in full, or from a module's last name, and removed names.
local record Members
  type Entry = Entry
  type Taking = Taking
  type Use = Use
  type View = View
end

--- Returns what a dotted query names through a type alias, or else as a module's member written in full
--- ([`cosmic.fs.read`], [`cosmic.flags.help`]), as a link names one.
function Members.in_full(view: View, query: string): ({Entry}) | (nil, Failure)
  local through, through_trouble = Members.through_alias(view, query)
  if through == nil then
    return nil, through_trouble
  end
  if #through > 0 then
    return through
  end
  local out: mut {Entry} = {}
  local at = 1
  while true do
    local dot = query:find(".", at, true)
    if dot == nil then break end
    local module = query:sub(1, dot - 1)
    if view.owners[module] ~= nil then
      local members, trouble = Members.member_of(view, module, query:sub(dot + 1))
      if members == nil then
        return nil, trouble
      end
      for _, entry in ipairs(members) do
        out[#out + 1] = entry
      end
    end
    at = dot + 1
  end
  return out
end

--- Returns the entries for `Q.name` when `Q` is the last name of a module in either case (`Cli.order`, `fs.read`).
--- Each entry is that module's member `name`, as a caller that requires the module under `Q` reads it.
function Members.by_last_name(view: View, query: string): ({Entry}) | (nil, Failure)
  local out: mut {Entry} = {}
  local qualifier, name = query:match("^([%w_]+)%.(.+)$")
  if qualifier == nil or name == nil then
    return out
  end
  local modules: mut {string} = {}
  for module in pairs(view.owners) do
    local tail = module:match("[^.]+$")
    if tail ~= nil and tail:lower() == qualifier:lower() and module ~= qualifier and
        module:sub(1, 16) ~= "internal.cosmic." and module:sub(-5) ~= "_test" and
        module:sub(-8) ~= "_example" then
      modules[#modules + 1] = module
    end
  end
  table.sort(modules)
  for _, module in ipairs(modules) do
    local members, trouble = Members.member_of(view, module, name)
    if members == nil then
      return nil, trouble
    end
    for _, entry in ipairs(members) do
      out[#out + 1] = entry
    end
  end
  return out
end

--- Returns an entry of kind `removed` when `query` is a name withheld by [`cosmic.removed`]: a field of a withheld
--- global (`os.getenv`) or a withheld field of `package` (`package.path`). Its text uses the same message raised at
--- run time to say what to write instead. Returns nil for any other name.
function Members.removed_by(query: string): Entry?
  local qualifier, name = query:match("^([%w_]+)%.([%w_]+)$")
  if qualifier == nil or (Removed.names[qualifier] == nil and Removed.replacements[query] == nil) then
    return nil
  end
  return {
    module = "cosmic.removed", symbol = query,
    source_symbol = query, exported = true, kind = "removed", signature = "",
    text = Removed.message(qualifier, name), file = "cosmic/removed.tl", line = 0,
    uses = 0, links = 0, examples = 0, related = {},
  }
end

--- Returns the uses of `module`'s member recorded as `used`, and the links to its row `symbol`, in `db`.
local function member_uses(db: Sqlite.Handle, public: boolean, module: string, symbol: string,
                           used: string): ({Use}) | (nil, Failure)
  local out: mut {Use} = {}
  local rows, trouble = db:rows(
    "SELECT from_module, from_file, line FROM uses WHERE module = ?1 AND symbol = ?2 AND " ..
      symbols.public_only("module", public) .. " AND " ..
      symbols.public_callers("from_module", public), { text(module), text(used) })
  if rows == nil then
    return nil, trouble
  end
  for _, row in ipairs(rows) do
    out[#out + 1] = { module = module, symbol = used, from_module = row:text(1), from_file = row:text(2),
      line = row:integer(3), link = false, path = "", anchor = "" }
  end
  local linked, linked_trouble = has_links(db)
  if linked == nil then
    return nil, linked_trouble
  end
  if not linked then
    return out
  end
  local links, links_trouble = db:rows(
    "SELECT from_module, from_file, line FROM links WHERE kind = 'symbol' AND module = ?1 " ..
      "AND symbol = ?2 AND " .. symbols.public_only("module", public) .. " AND " ..
      symbols.public_callers("from_module", public) .. " ORDER BY from_file, line, column",
    { text(module), text(symbol) })
  if links == nil then
    return nil, links_trouble
  end
  for _, row in ipairs(links) do
    out[#out + 1] = { module = module, symbol = symbol, from_module = row:text(1), from_file = row:text(2),
      line = row:integer(3), link = true, path = "", anchor = "" }
  end
  return out
end

-- [`Doc.uses`].
function Members.uses(view: View, query: string): ({Use}) | (nil, Failure)
  local found, trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Use}) | (nil, Failure)
      return uses_of(db, public, query)
    end, calling_module, linked_module)
  if found == nil then
    return nil, trouble
  end
  local members: mut {Entry} = {}
  for _, look in ipairs({ Members.in_full, Members.by_last_name }) do
    local answered, answered_trouble = look(view, query)
    if answered == nil then
      return nil, answered_trouble
    end
    for _, entry in ipairs(answered) do
      members[#members + 1] = entry
    end
  end
  for _, entry in ipairs(members) do
    local used, used_trouble = used_as(view, entry)
    if used == nil then
      return nil, used_trouble
    end
    local more, more_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Use}) | (nil, Failure)
        return member_uses(db, public, entry.module, entry.symbol, if used ~= false then used else entry.symbol end)
      end, calling_module, linked_module)
    if more == nil then
      return nil, more_trouble
    end
    for _, use in ipairs(more) do
      found[#found + 1] = use
    end
  end
  local out: mut {Use} = {}
  local seen: mut {string: boolean} = {}
  for _, use in ipairs(found) do
    local key = use.module .. "\n" .. use.symbol .. "\n" .. use.from_module ..
      "\n" .. use.from_file .. "\n" .. tostring(use.line) .. "\n" .. tostring(use.link) ..
      "\n" .. use.path .. "\n" .. use.anchor
    if seen[key] ~= true then
      seen[key] = true
      out[#out + 1] = use
    end
  end
  -- Uses and links together, by where they are; at one place, a use
  -- before a link.
  table.sort(out, function(a: Use, b: Use): boolean
    if a.from_file ~= b.from_file then return a.from_file < b.from_file end
    if a.line ~= b.line then return a.line < b.line end
    if a.link ~= b.link then return b.link end
    if a.module ~= b.module then return a.module < b.module end
    if a.symbol ~= b.symbol then return a.symbol < b.symbol end
    if a.path ~= b.path then return a.path < b.path end
    return a.anchor < b.anchor
  end)
  return out
end

--- Returns true when `signature` has a parameter named `word` in its own parameter list, ignoring any function type
--- inside a parameter.
local function takes_name(signature: string, word: string): boolean
  local open = signature:find("(", 1, true)
  if open == nil then return false end
  local depth = 0
  local start = open + 1
  for i = open + 1, #signature do
    local c = signature:sub(i, i)
    if c == "(" or c == "{" or c == "<" then
      depth = depth + 1
    elseif depth > 0 and (c == ")" or c == "}" or c == ">") then
      depth = depth - 1
    elseif depth == 0 and (c == "," or c == ")") then
      local name = signature:sub(start, i - 1):match("^%s*([%w_]+)%??:")
      if name == word then return true end
      if c == ")" then return false end
      start = i + 1
    end
  end
  return false
end

--- Returns the exported functions in `db` whose signature has a parameter named `word` (such as `path` in
--- `Fs.basename(path: string)`).
function Members.taking_of(db: Sqlite.Handle, public: boolean, word: string): ({Taking}) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT module, symbol, signature FROM docs WHERE kind = 'function' AND exported = 1 AND " ..
      symbols.public_only("module", public) .. " AND (" ..
      "instr(signature, '(' || ?1 || ':') > 0 OR instr(signature, '(' || ?1 || '?:') > 0 OR " ..
      "instr(signature, ', ' || ?1 || ':') > 0 OR instr(signature, ', ' || ?1 || '?:') > 0) ORDER BY module, symbol",
    { text(word) })
  if rows == nil then
    return nil, trouble
  end
  local out: mut {Taking} = {}
  for _, row in ipairs(rows) do
    if takes_name(row:text(3), word) then
      out[#out + 1] = { module = row:text(1), symbol = row:text(2) }
    end
  end
  return out
end

--- Returns the members named `name` of the types that `owners` stand for, each as the owner's own member (such as
--- [`Handle.close`] of [`cosmic.sqlite`] for the `close` of the record its `Handle` aliases).
function Members.aliased_members(view: View, owners: {Entry},
                                 name: string): ({Entry}) | (nil, Failure)
  return alias_members.named(type_source(view), owners, name)
end

--- Returns what a dotted query names through a type alias or an inherited record: [`Child.Options.fds`],
--- [`Sqlite.Handle.exec`], a method by its class alone when the class belongs to the module ([`Handle.close`]), or a
--- member of a type nested inside an aliased type (`Shop.Item.Tag.name`).
function Members.through_alias(view: View, query: string): ({Entry}) | (nil, Failure)
  local prefix, name = query:match("^([%w_][%w_%.]*)%.([%w_]+)$")
  if prefix == nil or name == nil then
    return {}
  end
  local owners, owners_trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      return named(db, public, prefix)
    end, entry_module)
  if owners == nil then
    return nil, owners_trouble
  end
  if #owners == 0 then
    local nested, nested_trouble = Members.through_alias(view, prefix)
    if nested == nil then
      return nil, nested_trouble
    end
    return Members.aliased_members(view, nested, name)
  end
  return Members.aliased_members(view, owners, name)
end

--- Returns the rows of `module` whose symbol is `name`, matching either the symbol column (`read`, [`Writer.write`])
--- or the source spelling ([`Fs.read`]), with `:` treated as `.`. If none match, it returns the exported member
--- `name` of the record typing the module's value (such as `Module.order` of cmd.cosmic.cli, whose value is
--- `local module: Module`). Otherwise, as [`Doc.exact`] does, it returns the member of a type that an alias of the
--- module stands for ([`Handle.close`] of [`cosmic.sqlite`]). Returns an empty table when the view holds no such
--- module. Reads only the database that owns the module.
function Members.member_of(view: View, module: string, name: string): ({Entry}) | (nil, Failure)
  local owner = view.owners[module]
  if owner == nil then
    return {}
  end
  local db = database_of(view, owner)
  local shown = symbols.shown_in(db, "d", view.public[owner] == true)
  local dotted = name:gsub(":", ".")
  local rows, trouble = db:rows(
    "SELECT " .. columns .. " FROM docs d WHERE " .. symbols.member_where("d") .. " AND " ..
      shown .. " ORDER BY d.id", { text(module), text(dotted) })
  if rows == nil then
    return nil, trouble
  end
  local found = entries_of(rows)
  if #found > 0 then
    return found
  end
  local record, record_trouble = value_record(db, module)
  if record == nil then
    return nil, record_trouble
  end
  if record ~= false then
    local typed, typed_trouble = db:rows(
      "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND d.exported = 1 AND " ..
        "replace(d.source_symbol, ':', '.') = ?2 AND " .. shown .. " ORDER BY d.id",
      { text(module), text(record .. "." .. dotted) })
    if typed == nil then
      return nil, typed_trouble
    end
    found = entries_of(typed)
    if #found > 0 then
      return found
    end
  end
  local prefix, last = dotted:match("^(.+)%.([%w_]+)$")
  if prefix == nil or last == nil then
    return found
  end
  local owners, owners_trouble = Members.member_of(view, module, prefix)
  if owners == nil then
    return nil, owners_trouble
  end
  return Members.aliased_members(view, owners, last)
end

return Members
