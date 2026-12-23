--- What the checker takes on trust in a file and in each module it requires, for `cosmic check --trusted`
--- ([`cmd/cosmic/check.tl`]): the declarations of C functions, which nothing holds to the C code, and the markers that hold
--- a finding in place ([`internal.build.markers`]), casts among them. Read from the databases a lookup reads
--- ([`internal.build.docs`]), so it judges no source of its own.

local Markers = require("internal.build.markers")
local Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local narrow = require("internal.build.narrow")
local text = bind.text

local record trusted
  --- A database to read, and whether the markers of its modules hold findings: they do in cosmic's own modules, and in a
  --- project they are only comments, each finding there being refused.
  record Source
    handle: Sqlite.Handle
    marked: boolean
  end

  --- A declaration of the C code's that the modules use.
  record Declared
    --- The module of the declarations ([`internal.cosmic.hash`]), and the member ([`Hasher.digest`]), "" for the module in
    --- whole: one required with no use of a member seen.
    module: string
    symbol: string
    --- Where it is declared, "" and 0 where no database says.
    mut file: string
    mut line: integer
    --- The lines that use it, and the first of them (`cosmic/hash.tl:179`), 0 and the file that requires it for a module
    --- in whole.
    mut uses: integer
    first: string
  end

  --- The findings of one code that a line's marker holds.
  record Held
    file: string
    line: integer
    stage: string
    code: string
    count: integer
  end

  --- What some files reach.
  record Reach
    --- How many modules, the files' own counted, the declarations of C functions not.
    modules: integer
    --- By module, then line.
    declared: {Declared}
    --- By file, then line.
    held: {Held}
  end

  --- What the modules whose files are among `paths` (each a file, or a directory with all below it, relative to the root)
  --- reach through each `require`, wherever in the file it is. A module is read from the first of `sources` that holds it.
  --- Nil and why where a database cannot be read or a path holds no module of the first.
  reach: function(sources: {Source}, paths: {string}): Reach?, string
end

--- A row found of a module: the database it is in, and its first column.
local record Found
  source: trusted.Source
  value: string
end

--- The first of `sources` where `statement`, given `module`, finds a row, as a list of that one row, empty where none does.
--- Nil and why where one cannot be read.
local function holder(sources: {trusted.Source}, statement: string, module: string): {Found}?, string
  for _, source in ipairs(sources) do
    local rows, trouble = source.handle:rows(statement, { text(module) })
    if rows == nil then return nil, tostring(trouble) end
    local row = rows[1]
    if row ~= nil then return { { source = source, value = row:text(1) } }, "" end
  end
  return {}, ""
end

--- Adds to `out` the uses of the members of `module`, a declaration of C functions, that `from` (in `file`) makes.
local function add_uses(source: trusted.Source, module: string, from: string, file: string,
                        out: mut {string: trusted.Declared}): boolean, string
  local rows, trouble = source.handle:rows(
    "SELECT symbol, line FROM uses WHERE module = ?1 AND from_module = ?2 ORDER BY symbol, line",
    { text(module), text(from) })
  if rows == nil then return false, tostring(trouble) end
  if #rows == 0 then
    local key = module .. " "
    if out[key] == nil then
      out[key] = { module = module, symbol = "", file = "", line = 0, uses = 0, first = file }
    end
  end
  for _, row in ipairs(rows) do
    local symbol = row:text(1)
    local key = module .. " " .. symbol
    local found = out[key]
    if found == nil then
      out[key] = { module = module, symbol = symbol, file = "", line = 0, uses = 1,
        first = file .. ":" .. tostring(row:integer(2)) }
    else
      found.uses = found.uses + 1
    end
  end
  return true, ""
end

--- Finds where each of `declared` is, in the first of `sources` whose docs say.
local function place(sources: {trusted.Source}, declared: {trusted.Declared}): boolean, string
  for _, one in ipairs(declared) do
    for _, source in ipairs(sources) do
      local rows, trouble = source.handle:rows(
        "SELECT file, line FROM docs WHERE module = ?1 AND (symbol = ?2 OR ?2 = '') ORDER BY line LIMIT 1",
        { text(one.module), text(one.symbol) })
      if rows == nil then return false, tostring(trouble) end
      local row = rows[1]
      if row ~= nil then
        one.file, one.line = row:text(1), row:integer(2)
        break
      end
    end
  end
  return true, ""
end

function trusted.reach(sources: {trusted.Source}, paths: {string}): trusted.Reach?, string
  -- A module's edges are those the checker follows (`decl_imports`), which alone name the declarations of C functions.
  local own = sources[1]
  if own == nil then return nil, "no database to read" end
  local rows, trouble = own.handle:rows("SELECT path, file FROM modules ORDER BY path", {})
  if rows == nil then return nil, tostring(trouble) end
  local queue: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, path in ipairs(paths) do
    local any = false
    for _, row in ipairs(rows) do
      if narrow.holds({ path }, row:text(2)) then
        any = true
        local module = row:text(1)
        if seen[module] ~= true then
          seen[module] = true
          queue[#queue + 1] = module
        end
      end
    end
    if not any then return nil, path .. ": no module of the tree's build" end
  end
  local by_name: mut {string: trusted.Declared} = {}
  local held: mut {trusted.Held} = {}
  local modules = 0
  local at = 1
  while true do
    local module = queue[at]
    if module == nil then break end
    at = at + 1
    local holds, holds_trouble = holder(sources, "SELECT file FROM modules WHERE path = ?1", module)
    if holds == nil then return nil, holds_trouble end
    local held_by = holds[1]
    if held_by ~= nil then
      local source, file = held_by.source, held_by.value
      modules = modules + 1
      if source.marked then
        local read, read_trouble = source.handle:rows(
          "SELECT CAST(inflate(source) AS TEXT) FROM modules WHERE path = ?1 AND length(source) > 0", { text(module) })
        if read == nil then return nil, tostring(read_trouble) end
        local row = read[1]
        if row == nil then return nil, file .. ": its build holds no source of it" end
        for _, mark in ipairs(Markers.read(row:text(1), file).marks) do
          for _, segment in ipairs(mark.segments) do
            for _, code in ipairs(segment.codes) do
              held[#held + 1] = { file = file, line = mark.line, stage = segment.stage, code = code,
                count = segment.counts[code] or 0 }
            end
          end
        end
      end
      local edges, edge_trouble = source.handle:rows(
        "SELECT requires FROM decl_imports WHERE path = ?1 AND requires <> '' ORDER BY requires", { text(module) })
      if edges == nil then return nil, tostring(edge_trouble) end
      for _, edge in ipairs(edges) do
        local required = edge:text(1)
        local declares, declares_trouble = holder(sources, "SELECT path FROM decls WHERE path = ?1", required)
        if declares == nil then return nil, declares_trouble end
        if #declares > 0 then
          local added, add_trouble = add_uses(source, required, module, file, by_name)
          if not added then return nil, add_trouble end
        elseif seen[required] ~= true then
          seen[required] = true
          queue[#queue + 1] = required
        end
      end
    end
  end
  local declared: mut {trusted.Declared} = {}
  for _, one in pairs(by_name) do
    declared[#declared + 1] = one
  end
  local placed, place_trouble = place(sources, declared)
  if not placed then return nil, place_trouble end
  table.sort(declared, function(a: trusted.Declared, b: trusted.Declared): boolean
    if a.module ~= b.module then return a.module < b.module end
    if a.line ~= b.line then return a.line < b.line end
    return a.symbol < b.symbol
  end)
  table.sort(held, function(a: trusted.Held, b: trusted.Held): boolean
    if a.file ~= b.file then return a.file < b.file end
    if a.line ~= b.line then return a.line < b.line end
    if a.stage ~= b.stage then return a.stage < b.stage end
    return a.code < b.code
  end)
  return { modules = modules, declared = declared, held = held }, ""
end

return trusted
