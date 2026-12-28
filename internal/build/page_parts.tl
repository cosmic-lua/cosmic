--- Splits a program's database into parts so a web page can start the program before all parts have arrived
--- (`cosmic pack --page`, `PartedBytes` in core/wasm/host.mjs).
---
--- Data read at startup comes first: the schema, the module index, the bytecode of the main module, and the bytecode
--- of every module it requires while loading. Modules required later inside functions follow, nearest first, and then
--- everything else. Ordering operates on SQLite pages, and SQLite's `dbstat` identifies which page holds what, so the
--- program does not need to run to compute the layout. A wrong guess costs only time, because any missing part is
--- fetched when one of its pages is read.

local Array = require("cosmic.array")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")

local record PageParts
  record Laid
    --- The files by name: `index.json` and the parts `0.wasm` onward. They are named that way because web hosts
    --- compress files of that type.
    files: {string:string}
    --- The total number of parts, and the number of parts a start waits for.
    parts: integer
    start: integer
  end
end

--- The size of one page in bytes, as cosmic writes its databases, and the number of pages per part.
local PAGE <const>, PER <const> = 4096, 64

--- The minimum bytes of a row that stay on its leaf page when the rest overflows, and the bytes one overflow page
--- holds. Both are from the SQLite file format for 4096-byte pages.
local LEAST_LOCAL <const>, OVERFLOW <const> = 489, 4092

--- More than the size of the lengths and types before the first column of a row.
local ROW_HEAD <const> = 64

--- What the checker reads in full from the library when a start loads it.
local CHECKER <const>: {string:boolean} = { decls = true, public_modules = true }

--- A module: the pages that hold its bytecode, and what it requires as it loads and later.
local record Held
  pages: mut {integer}
  loads: mut {string}
  later: mut {string}
end

--- Returns the modules that `source` requires when it loads: on a line with no indent, or on the line that ends its
--- `=`, except `local type`, which Teal erases. An extra name costs a start some pages.
local function loads(source: string): {string:boolean}
  local out: mut {string:boolean} = {}
  local open = false
  for line in source:gmatch("[^\n]+") do
    local at_once = open
    if line:find("^%s") == nil then
      at_once = line:find("^%-%-") == nil and line:find("^local type ") == nil
    end
    if at_once then
      for name in line:gmatch("require%s*%(?%s*[\"']([%w_.]+)[\"']") do
        out[name] = true
      end
    end
    open = at_once and line:find("=%s*$") ~= nil
  end
  return out
end

--- The pages of the database by use: `head`, which every start reads, `checker`, and the modules by name.
local record Read
  head: {integer}
  checker: {integer}
  modules: {string:Held}
  main: string
end

local function read(db: Sqlite.Handle): Read
  local head, checker: mut {integer}, mut {integer} = { 0 }, {}
  -- The leaf pages of `modules` in row order, and the overflow pages of each row by its path.
  local leaves: mut {{page: integer, path: string, rows: integer}} = {}
  local more: mut {string: mut {integer}} = {}
  for _, row in ipairs(db:rows("SELECT name, path, pageno - 1, pagetype, ncell FROM dbstat ORDER BY name, path")!) do
    local name, path, page, kind = row:text(1), row:text(2), row:integer(3), row:text(4)
    if name == "modules" and kind == "leaf" then
      leaves[#leaves + 1] = { page = page, path = path, rows = row:integer(5) }
    elseif name == "modules" and kind == "overflow" then
      local at = path:match("^[^+]+")!
      local pages: mut {integer} = more[at] or {}
      pages[#pages + 1] = page
      more[at] = pages
    elseif CHECKER[name] == true then
      checker[#checker + 1] = page
    elseif name == "modules" or name == "sqlite_schema" or name == "sqlite_autoindex_modules_1" or name == "meta" then
      -- `meta` includes its overflow pages: a lookup of one key can read the long value of another (`stamp_extras`).
      head[#head + 1] = page
    end
  end
  local imports: mut {string: mut {string}} = {}
  for _, row in ipairs(db:rows("SELECT path, requires FROM imports ORDER BY path, requires")!) do
    local from, name = row:text(1), row:text(2)
    local names: mut {string} = imports[from] or {}
    names[#names + 1] = name
    imports[from] = names
  end
  local modules: mut {string:Held} = {}
  local leaf, cell = 1, 0
  for _, row in ipairs(db:rows("SELECT path, length(path) + length(file) + length(kind) + length(source_hash) + length(key) + length(bytecode), " ..
        "CASE WHEN length(source) > 0 THEN inflate(source) END FROM modules ORDER BY rowid")!) do
    while cell >= Array.at(leaves, leaf).rows do
      leaf, cell = leaf + 1, 0
    end
    local at = Array.at(leaves, leaf)
    local held: Held = { pages = { at.page }, loads = {}, later = {} }
    local past = (ROW_HEAD + row:integer(2) - LEAST_LOCAL + OVERFLOW - 1) // OVERFLOW
    for i, page in ipairs(more[("%s%03x"):format(at.path, cell)] or {}) do
      if i <= past then held.pages[#held.pages + 1] = page end
    end
    cell = cell + 1
    -- A module kept without its source may load all that it requires.
    local first = if row:null(3) then nil else loads(row:bytes(3)) end
    for _, name in ipairs(imports[row:text(1)] or {}) do
      local at_once = if first == nil then true else first[name] == true end
      table.insert(if at_once then held.loads else held.later end, name)
    end
    modules[row:text(1)] = held
  end
  local main = db:one("SELECT value FROM meta WHERE key = 'main'")!
  return { head = head, checker = checker, modules = modules, main = main:as_text(1) or "" }
end

--- Lays out `database`, placing the modules in `named` beside its main module in the parts a start waits for. Returns
--- nil and an error message if it fails.
function PageParts.lay(database: string, named: {string}): PageParts.Laid?, string
  if #database % PAGE ~= 0 or #database < PAGE or string.unpack(">I2", database, 17) ~= PAGE then
    return nil, "its database does not use 4096-byte pages"
  end
  local dir, undone = Fs.mkdtemp("cosmic-page-")
  if dir == nil then return nil, tostring(undone) end
  local _ <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  local wrote, why = Fs.write(dir .. "/program.db", database)
  if wrote == nil then return nil, tostring(why) end
  local db, unopened = Sqlite.open(dir .. "/program.db")
  if db == nil then return nil, tostring(unopened) end
  local _ <close> = db
  local known = read(db)
  -- The pages in their new order by their file page numbers, and the modules already placed.
  local first: mut {integer} = {}
  local placed: mut {integer:boolean} = {}
  local seen: mut {string:boolean} = {}
  local function place(pages: {integer})
    for _, page in ipairs(pages) do
      if placed[page] ~= true then
        placed[page] = true
        first[#first + 1] = page
      end
    end
  end
  -- Places the modules in `names` along with everything they load, and returns the modules they may require later.
  local function place_all(names: {string}): {string}
    local later: mut {string} = {}
    local stack: mut {string} = {}
    for i = #names, 1, -1 do
      stack[#stack + 1] = Array.at(names, i)
    end
    while true do
      local name = table.remove(stack)
      if name == nil then return later end
      local held = known.modules[name]
      if held ~= nil and seen[name] ~= true then
        seen[name] = true
        place(held.pages)
        for i = #held.loads, 1, -1 do
          stack[#stack + 1] = Array.at(held.loads, i)
        end
        for _, one in ipairs(held.later) do
          later[#later + 1] = one
        end
      end
    end
  end
  local begins: mut {string} = { known.main }
  for _, name in ipairs(named) do
    if known.modules[name] == nil then return nil, "it carries no module " .. name end
    begins[#begins + 1] = name
  end
  place(known.head)
  local later = place_all(begins)
  if seen["lang.check"] == true then place(known.checker) end
  local start = (#first + PER - 1) // PER
  while #later > 0 do
    later = place_all(later)
  end

  -- The pages past these follow in the order of the file, so the index does not name them.
  local named_pages: mut {integer} = {}
  for i, page in ipairs(first) do
    named_pages[i] = page
  end
  local count = #database // PAGE
  for page = 0, count - 1 do
    if placed[page] ~= true then first[#first + 1] = page end
  end
  local files: mut {string:string} = {}
  local digests: mut {string} = {}
  local parts = 0
  for from = 1, count, PER do
    local pages: mut {string} = {}
    for i = from, math.min(from + PER - 1, count) do
      local at = first[i]! * PAGE
      pages[#pages + 1] = database:sub(at + 1, at + PAGE)
    end
    local part = table.concat(pages)
    files[("%d.wasm"):format(parts)] = part
    digests[#digests + 1] = Hash.hex_sha256(part)
    parts = parts + 1
  end
  files["index.json"] = Json.encode({ size = #database, page = PAGE, per = PER, start = start, first = named_pages, sha256 = Hash.hex_sha256(database),
    digests = digests })!
  return { files = files, parts = parts, start = start }, ""
end

return PageParts
