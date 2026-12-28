--- Reads a CSV file in one call ([`CsvFile.read`]) or copies CSV from a file or text into a database table
--- ([`CsvFile.load`]). [`cosmic.csv`] reads and writes CSV text without touching files.
---
---     local people = CsvFile.read("people.csv")!
---     local loaded = CsvFile.load(db, "people", { path = "people.csv" })!
--- @public

local Csv = require("cosmic.csv")

local record CsvFile
  --- Input for [`CsvFile.load`]. Set exactly one of `path` or `text`.
  record Source
    --- Path to a file, read incrementally as rows are copied.
    mut path?: string
    --- The CSV itself. It may not hold a NUL byte.
    mut text?: string
    --- When true, keep every cell as text, with empty cells as `''`.
    raw?: boolean
    --- Single-byte field separator, as in [`Csv.Options`] (default `,`). Must not be NUL.
    delimiter?: string
    --- Extra reserved column names, in addition to `rowid`, `oid` and `_rowid_` (matched case-insensitively).
    --- Matching header fields are renamed with a `_2` suffix, as in [`Csv.column_names`].
    reserved?: {string}
  end

  --- Result of [`CsvFile.load`].
  record Loaded
    --- Number of rows copied.
    count: integer
    --- Header names as returned by [`Csv.table`], used as row keys.
    keys: {string}
    --- Column names in the created table, in order. Each is the corresponding key, renamed if reserved.
    columns: {string}
  end
end

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local CsvDelimiter = require("internal.cosmic.csv_delimiter")

--- Returns nil and a [`Failure`] prefixed with the module name, including `path` when given.
local refuse <const> = Failure.refuser("csv")

--- Reads `path` and decodes its CSV records with [`Csv.decode`]. Returns nil and a [`Failure`] naming `path` if the
--- file cannot be read or is not valid CSV. When the first record is a header, use `Csv.table(Fs.read(path)!)`
--- ([`Csv.table`]) to get named columns.
---
---     for _, record in ipairs(CsvFile.read("people.csv")!) do print(record[1]) end
function CsvFile.read(path: string, opts?: Csv.Options): ({{string}}) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local records, bad = Csv.decode(text, opts)
  if records == nil then return nil, Failure.within(bad, path) end
  return records
end

local literal, identifier = Sqlite.literal, Sqlite.identifier

--- Returns an SQL expression for `column` typed as `cosmic sql` types CSV cells (internal/build/dataset.tl): NULL
--- when empty, INTEGER or REAL when plainly a number, and text otherwise. `toreal` returns NULL on underflow (which
--- `cosmic sql` reads as 0.0) or overflow (which it keeps as text). Adding 0.0 normalizes -0.0 to 0.0.
local function typed(column: string): string
  return (([[CASE WHEN @ = '' THEN NULL
WHEN @ GLOB '*[^0-9.eE+-]*' THEN @
WHEN @ REGEXP '^-?(0|[1-9][0-9]*)$' THEN coalesce(tointeger(@), toreal(@), @)
WHEN @ REGEXP '^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$'
  THEN coalesce(toreal(@) + 0.0, CASE WHEN CAST(@ AS REAL) = 0.0 THEN 0.0 END, @)
ELSE @ END]]):gsub("@", function(): string return column end))
end

--- A name no other load on the handle holds, for its CSV table in temp.
local counts: integer = 0

--- Copies CSV data for [`CsvFile.load`] through a `csv` temp table named `own`, created with `parameter`.
local function copy_through(handle: Sqlite.Handle, name: string, source: CsvFile.Source, own: string,
                            parameter: string): (CsvFile.Loaded) | (nil, Failure)
  local path = source.path
  local scratch = "temp." .. identifier(own)
  local ok, trouble = handle:exec("SAVEPOINT cosmic_csv_load")
  if not ok then
    return refuse(tostring(trouble), path)
  end
  local function undone(why: string): nil, Failure
    local _, _ = handle:exec("ROLLBACK TO cosmic_csv_load; RELEASE cosmic_csv_load")
    return refuse(why, path)
  end
  ok, trouble = handle:exec("CREATE VIRTUAL TABLE " .. scratch .. " USING csv(" .. parameter .. ")")
  if not ok then
    return undone(tostring(trouble))
  end
  -- The table's first row is the header, and it has the header's width.
  local first, why = handle:one("SELECT * FROM " .. scratch .. " LIMIT 1")
  if first == nil then
    return undone(tostring(why))
  end
  local header: mut {string} = {}
  for index = 1, first:count() do
    header[index] = first:as_text(index) or ""
  end
  local keys = Csv.column_names(header)
  local reserved = { "rowid", "oid", "_rowid_" }
  for _, each in ipairs(source.reserved or {}) do
    reserved[#reserved + 1] = each
  end
  local names = Csv.column_names(keys, reserved)
  local declared, cells: mut {string}, mut {string} = {}, {}
  for index, column in ipairs(names) do
    declared[index] = identifier(column)
    local cell = identifier("c" .. tostring((index - 1)))
    cells[index] = if source.raw == true then cell else typed(cell) end
  end
  ok, trouble = handle:exec("CREATE TABLE main." .. identifier(name) .. " (" .. table.concat(declared, ", ") .. ")")
  if not ok then
    return undone(tostring(trouble))
  end
  ok, trouble = handle:exec("INSERT INTO main." .. identifier(name) .. " SELECT " .. table.concat(cells, ", ") ..
      " FROM " .. scratch .. " WHERE rowid > (SELECT rowid FROM " .. scratch .. " LIMIT 1)")
  if not ok then
    return undone(tostring(trouble))
  end
  local copied = handle:changes()
  ok, trouble = handle:exec("DROP TABLE " .. scratch .. "; RELEASE cosmic_csv_load")
  if not ok then
    return undone(tostring(trouble))
  end
  return { count = copied, keys = keys, columns = names }
end

--- Copies CSV from a file or text into a new table `name` in the main schema of `handle`. Uses the `csv` virtual
--- table so SQLite reads cells without creating Lua values.
---
--- Reads what `table` reads with `source.delimiter` between fields, and refuses what `table` refuses with the same
--- messages. The header names the columns as `table` names them; `rowid`, `oid`, `_rowid_` and `source.reserved` are
--- then renamed as in [`Csv.column_names`]. Columns have no declared type, and blank lines are read at the header's
--- width.
---
--- Cells are typed as `cosmic sql` types them: NULL when empty, INTEGER or REAL when plainly a number (optional `-`,
--- digits with no leading zero, optional fraction and exponent), and TEXT otherwise. With `source.raw`, every cell is
--- kept as the text `table` reads.
---
--- Returns the loaded summary, or nil and a Failure if `table` refuses the input, `name` already exists in the main
--- schema, the file cannot be opened or read, a NUL byte appears, the CSV has no header, or the header exceeds
--- SQLite's 2000 columns. Leaves nothing behind on failure.
---
--- Raises unless exactly one of `path` and `text` is set, or if the delimiter is NUL or invalid for `table`. `path`
--- is read more than once, so it must be a regular file that stays unchanged while loading, not a pipe.
function CsvFile.load(handle: Sqlite.Handle, name: string, source: CsvFile.Source): (CsvFile.Loaded) | (nil, Failure)
  if (source.path == nil) == (source.text == nil) then
    error("csv: load requires either path or text, not both", 2)
  end
  local delimiter = CsvDelimiter.of(source.delimiter)
  if delimiter == "\0" then
    error("csv: load's delimiter cannot be NUL, which SQL text cannot hold", 2)
  end
  if name:find("\0", 1, true) ~= nil then
    return refuse("the table name holds a NUL byte")
  end
  counts = counts + 1
  local own = "cosmic_csv_load_" .. tostring(counts)
  local parameter: string
  local text, path = source.text, source.path
  if text ~= nil then
    local nul = text:find("\0", 1, true)
    if nul ~= nil then
      return refuse("the CSV text holds a NUL byte at byte " .. tostring(nul))
    end
    -- The handle holds the text, so SQLite neither parses it as SQL nor
    -- keeps it in the temp schema.
    parameter = "held=" .. own
  elseif path ~= nil then
    if path:find("\0", 1, true) ~= nil then
      return refuse("the path holds a NUL byte")
    end
    parameter = "filename=" .. literal(path)
  else
    error("csv: load requires either path or text, not both", 2)
  end
  parameter = parameter .. ", delimiter=" .. literal(delimiter)
  local function copied(): (CsvFile.Loaded?, Failure?)
    local loaded, trouble = copy_through(handle, name, source, own, parameter)
    return loaded, trouble
  end
  if text ~= nil then
    local held, short = handle.connection:csv_text(own, text)
    if not held then
      return refuse(short)
    end
  end
  local called, made, why = pcall(copied)
  -- Release the text first regardless of how the copy ended: freeing it needs no memory, whereas the steps below may
  -- raise on out-of-memory.
  if text ~= nil then assert(handle.connection:csv_text(own)) end
  if not called then
    -- The copy raised between its steps, so its savepoint may still stand.
    local _, _ = handle:exec("ROLLBACK TO cosmic_csv_load; RELEASE cosmic_csv_load")
    error(made, 0)
  end
  if made == nil then return nil, (assert(why, "a load that made nothing says why")) end
  return made
end

return CsvFile
