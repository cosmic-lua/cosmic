--- CSV files: the records of one in one call ([`CsvFile.read`]), and a copy of one into a table of a database
--- ([`CsvFile.load`]), which reads a text as well. [`cosmic.csv`] reads and writes the text, and touches no file.
---
---     local people = CsvFile.read("people.csv")!
---     local loaded = CsvFile.load(db, "people", { path = "people.csv" })!
--- @public

local Csv = require("cosmic.csv")

local record CsvFile
  --- Where [`CsvFile.load`] reads CSV from: `path` or `text`, one of them.
  record Source
    --- A file to read, a part at a time as the rows are copied.
    mut path?: string
    --- The CSV itself. It may not hold a NUL byte.
    mut text?: string
    --- Keep every cell as the text it is, the empty one `''`.
    raw?: boolean
    --- The one byte between fields, as [`Csv.Options`] says (default `,`);
    --- it may not be NUL either.
    delimiter?: string
    --- Names a column may not have, beside `rowid`, `oid` and `_rowid_`,
    --- compared with case folded: a header field that is one gets `_2`
    --- after it, as [`Csv.column_names`] renames.
    reserved?: {string}
  end

  --- What [`CsvFile.load`] made.
  record Loaded
    --- The rows copied.
    count: integer
    --- The header's names as [`Csv.table`] gives them, a row's keys.
    keys: {string}
    --- The table's columns of cells, in order: each key, renamed when it
    --- is reserved.
    columns: {string}
  end
end

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local CsvDelimiter = require("internal.cosmic.csv_delimiter")

--- What a function returns for a failure of this module: nil and a
--- [`Failure`] under the module's name, about `path` when one is given.
local refuse <const> = Failure.refuser("csv")

--- The records of the CSV at `path`, as [`Csv.decode`] reads its text, in
--- one call. Nil and a [`Failure`] where it cannot be read or is not CSV;
--- the message names `path`. Where the first record is a header,
--- [`Csv.table`] of the text (`Csv.table(Fs.read(path)!)`) names the
--- columns.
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

--- An SQL expression for `column`'s cell, typed as `cosmic sql`
--- types a CSV's cells (internal/build/dataset.tl): NULL when empty, an INTEGER or
--- REAL when it is plainly a number, and its text otherwise. `toreal`
--- returns NULL for a number that underflows, which `cosmic sql` reads as
--- 0.0, or overflows, which it keeps as text; adding 0.0 makes -0.0 the
--- 0.0 it reads.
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

--- The copy [`CsvFile.load`] makes, through a `csv` table in temp named `own` and made with the arguments `parameter`.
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

--- Copies CSV, from a file or text, into a new table `name` in the main
--- schema of `handle`, through the `csv` virtual table, which gives SQLite
--- the cells with no Lua value made for any. It reads what `table` reads,
--- with `source.delimiter` between fields, and refuses what `table` refuses
--- in the same words: its header names the columns as `table` names them,
--- then `rowid`, `oid`, `_rowid_` and `source.reserved` are renamed as
--- [`Csv.column_names`] renames, each with no declared type, and blank
--- lines are read by the header's width. A cell is typed as
--- `cosmic sql` types one: NULL when empty, an INTEGER or REAL when
--- plainly a number (`-`, digits with no leading zero, an optional
--- fraction and exponent), and TEXT otherwise; with `source.raw` every
--- cell is the text `table` reads. Returns what it made, or nil and why:
--- for what `table` refuses, a table `name` the main schema already
--- holds, a file that cannot be opened or read, a NUL byte, CSV with no
--- header, or a header wider than SQLite's 2000 columns. Nothing is left
--- behind on a failure. Raises unless exactly one of `path` and `text` is
--- given, and for a delimiter `table` would raise for, or NUL. A `path` is
--- read more than once, so it names a regular file that stays as it is
--- while it loads, not a pipe.
function CsvFile.load(handle: Sqlite.Handle, name: string, source: CsvFile.Source): (CsvFile.Loaded) | (nil, Failure)
  if (source.path == nil) == (source.text == nil) then
    error("csv: load reads a path or a text, one of them", 2)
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
    error("csv: load reads a path or a text, one of them", 2)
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
  -- The text is let go however the copy ends, and first: it takes no
  -- memory, where the rest may raise for want of it.
  if text ~= nil then assert(handle.connection:csv_text(own)) end
  if not called then
    -- The copy raised between its steps, so its savepoint may still stand.
    local _, _ = handle.connection:exec("ROLLBACK TO cosmic_csv_load; RELEASE cosmic_csv_load")
    error(made, 0)
  end
  if made == nil then return nil, (assert(why, "a load that made nothing says why")) end
  return made
end

return CsvFile
