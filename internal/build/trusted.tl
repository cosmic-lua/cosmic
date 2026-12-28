--- Reports what the checker takes on trust in a file and in each module it requires, for `cosmic check --trusted`
--- ([`cmd/cosmic/check.tl`]). This covers declarations of C functions, which nothing checks against the C code, and
--- markers that hold a finding in place ([`lang.markers`]), including casts. It reads from the lookup databases
--- ([`internal.build.docs`]), so it does not inspect source files itself.

local Markers = require("lang.markers")
local Sqlite = require("cosmic.sqlite")
local bind = require("internal.build.bind")
local narrow = require("internal.build.narrow")
local text = bind.text

local record trusted
  --- A database to read, and whether its modules' markers hold findings. Markers hold findings in cosmic's own
  --- modules, but in a project they are only comments and every finding there is refused.
  record Source
    handle: Sqlite.Handle
    marked: boolean
  end

  --- A C declaration that the modules use.
  record Declared
    --- The declaration module ([`internal.cosmic.hash`]) and member ([`Hasher.digest`]). `symbol` is "" for the whole
    --- module, meaning a module requires it with no member use recorded.
    module: string
    symbol: string
    --- Where the declaration is defined, or "" and 0 if no database records it.
    mut file: string
    mut line: integer
    --- The number of lines that use it, and the first of those locations (`cosmic/hash.tl:179`). For a whole module,
    --- `uses` is 0 and `first` is the file that requires it.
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
    --- The number of modules, including the files' own modules and excluding C function declarations.
    modules: integer
    --- By module, then line.
    declared: {Declared}
    --- By file, then line.
    held: {Held}
  end

  --- Returns what the modules in `paths` reach through `require`, anywhere in a file. Each path is a file, or a
  --- directory and everything below it, relative to the root. Each module is read from the first source in `sources`
  --- that holds it. Returns nil and an error message if a database cannot be read or a path holds no module from the
  --- first source.
  reach: function(sources: {Source}, paths: {string}): Reach?, string
end

--- The source database and file path of a module from the first source in `sources` that holds it. `file` is "" for a
--- C function declaration, which has no code.
local record Holding
  source: trusted.Source
  file: string
end

--- Returns each module in `sources`, keyed by module name. Returns nil and an error message if a database cannot be
--- read.
local function holdings(sources: {trusted.Source}): {string: Holding}?, string
  local out: mut {string: Holding} = {}
  for _, source in ipairs(sources) do
    local rows, trouble = source.handle:rows("SELECT path, file FROM modules UNION ALL SELECT path, '' FROM decls", {})
    if rows == nil then return nil, tostring(trouble) end
    for _, row in ipairs(rows) do
      local module = row:text(1)
      if out[module] == nil then out[module] = { source = source, file = row:text(2) } end
    end
  end
  return out, ""
end

--- A line that uses a member of a C function declaration.
local record Use
  module: string
  symbol: string
  line: integer
end

--- Returns the uses each module in `holding` makes of C function declarations, whether it requires the declarations
--- directly or gets the value from another module that does. A `require` alone (with no symbol) is not included.
--- Queried once for all modules because no index on `uses` starts with the using module. Returns nil and an error
--- message if a database cannot be read.
local function uses_by_module(sources: {trusted.Source}, holding: {string: Holding}): {string: {Use}}?, string
  local names: mut {string} = {}
  for module, by in pairs(holding) do
    if by.file == "" then names[#names + 1] = module end
  end
  local out: mut {string: mut {Use}} = {}
  for _, source in ipairs(sources) do
    local rows, trouble = source.handle:rows("SELECT from_module, module, symbol, line FROM uses " ..
        "WHERE module IN carray(?1) AND symbol <> '' ORDER BY from_module, module, symbol, line", { { texts = names } })
    if rows == nil then return nil, tostring(trouble) end
    for _, row in ipairs(rows) do
      local from = row:text(1)
      local by = holding[from]
      if by ~= nil and by.source == source then
        local list = out[from] or {}
        out[from] = list
        local use: Use = { module = row:text(2), symbol = row:text(3), line = row:integer(4) }
        list[#list + 1] = use
      end
    end
  end
  return out, ""
end

--- Adds to `out`, by module and symbol, the `uses` that `file` makes.
local function add_uses(uses: {Use}, file: string, out: mut {string: trusted.Declared})
  for _, use in ipairs(uses) do
    local key = use.module .. " " .. use.symbol
    local found = out[key]
    if found == nil then
      out[key] = { module = use.module, symbol = use.symbol, file = "", line = 0, uses = 1,
        first = file .. ":" .. tostring(use.line) }
    else
      found.uses = found.uses + 1
    end
  end
end

--- Returns true if any entry in `uses` references `module`.
local function names_module(uses: {Use}, module: string): boolean
  for _, use in ipairs(uses) do
    if use.module == module then return true end
  end
  return false
end

--- Fills in the file and line for each entry in `declared` from the first source in `sources` whose docs record it.
--- Returns false and an error message if a database cannot be read.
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
  local holding, trouble = holdings(sources)
  if holding == nil then return nil, trouble end
  local uses, uses_trouble = uses_by_module(sources, holding)
  if uses == nil then return nil, uses_trouble end
  local names: mut {string} = {}
  for module, by in pairs(holding) do
    if by.source == sources[1] and by.file ~= "" then names[#names + 1] = module end
  end
  table.sort(names)
  local queue: mut {string} = {}
  local seen: mut {string: boolean} = {}
  for _, path in ipairs(paths) do
    local any = false
    for _, module in ipairs(names) do
      if narrow.holds({ path }, holding[module]!.file) then
        any = true
        if seen[module] ~= true then
          seen[module] = true
          queue[#queue + 1] = module
        end
      end
    end
    if not any then
      return nil, path .. ": no module of the tree's build" .. (if path:sub(-5) == ".d.tl" then " (a .d.tl file only declares: name a file that requires it)" else "" end)
    end
  end
  local by_name: mut {string: trusted.Declared} = {}
  local held: mut {trusted.Held} = {}
  local modules = 0
  local at = 1
  while true do
    local module = queue[at]
    if module == nil then break end
    at = at + 1
    local by = holding[module]
    if by == nil then return nil, module .. ": no build holds it" end
    local handle, file = by.source.handle, by.file
    if file ~= "" then
      modules = modules + 1
      if by.source.marked then
        local read, read_trouble = handle:rows(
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
      add_uses(uses[module] or {}, file, by_name)
    end
    -- Query `decl_imports` (what the checker follows), because `imports` holds no C function declarations.
    local edges, edge_trouble = handle:rows(
      "SELECT requires FROM decl_imports WHERE path = ?1 AND requires <> '' ORDER BY requires", { text(module) })
    if edges == nil then return nil, tostring(edge_trouble) end
    for _, edge in ipairs(edges) do
      local required = edge:text(1)
      -- A module that requires a declaration module with no recorded member use is treated as depending on the whole
      -- declaration module, regardless of what other files use. This also applies when another declaration module
      -- (which has no code) requires it.
      local whole = required .. " "
      local to = holding[required]
      if to ~= nil and to.file == "" and by_name[whole] == nil and not names_module(uses[module] or {}, required) then
        by_name[whole] = { module = required, symbol = "", file = "", line = 0, uses = 0, first = if file == "" then module else file end }
      end
      if seen[required] ~= true then
        seen[required] = true
        queue[#queue + 1] = required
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
