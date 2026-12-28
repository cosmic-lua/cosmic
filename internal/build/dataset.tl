--- Loads data files as SQLite tables for `cosmic sql` ([`cmd/cosmic/sql.tl`]).
---
--- A format is a reader that turns a file's text into rows, and `load` builds one table from any rows. A question
--- about a data file (such as summing balances by type) becomes a SQL statement over a table rather than a script:
---
---     local rows = assert(dataset.read("json", '[{"id": 1, "type": "a"}, {"id": 2}]'))
---     local db = assert(Sqlite.memory())
---     local table = assert(dataset.load(db, "accounts", rows))
---     -- columns id, type, _json; the second row's type is NULL
---
--- A row is an object: a table from column name to value, matching the shape
--- `Json.decode(text, { null_value = Json.null })` returns for an object. The table `load` makes has:
---
--- - one column per key present in any row, with no declared type, so SQLite keeps each value as stored. A row
---   missing a key holds NULL in that column. Columns follow the order in [`Rows.columns`] (such as a CSV header),
---   and any other keys follow in byte order. Rows with no column order use byte order throughout.
--- - from the JSON formats, a `_json` column last: the whole row as compact JSON text with sorted keys, so
---   `json_extract(_json, '$.a.b')` reaches any field. A csv or tsv has no nesting and no `_json` column; its table
---   has only the file's columns.
--- - scalars stored as SQLite values: a JSON integer as INTEGER, a number with a fraction or exponent as REAL, a
---   string as TEXT, [`Json.null`] as NULL, and a boolean as the integer 0 or 1 (SQLite has no boolean; `WHERE flag`
---   and `WHERE flag = 1` both match `true`). A number outside 64 bits is REAL.
--- - a nested object or array stored as its JSON text, which `json_extract` and `json_each` read. It is TEXT, so
---   `typeof(col) = 'text'` cannot distinguish it from a string. Use `json_valid` and `json_type` instead.
---
--- A key that cannot be used as a column name as written is renamed, and [`Table.renamed`] records the mapping:
---
--- - SQLite folds ASCII case in names, so a key matching an earlier column in lower case (`A` after `a`) gets `_2`
---   (`A_2`), `_3`, and so on.
--- - The empty key becomes `_`.
--- - A NUL byte in a key (which SQL text cannot hold) becomes `_`.
--- - `rowid`, `oid` and `_rowid_` would shadow SQLite's row id, so they are renamed the same way (`rowid_2`).
--- - `_json` is renamed the same way if the table has a `_json` column.
---
--- Column names are quoted (`"` doubled), so spaces, dots and SQL keywords work when written in double quotes.
---
--- The `csv` and `tsv` formats (read by [`cosmic.csv`]) make a row from each record after the header, using the
--- header names as columns. A cell that is plainly a number loads as INTEGER or REAL: an optional `-`, digits and an
--- optional fraction or exponent, with no `+`, no leading zeros (`0` and `0.5` only) and no spaces. Values such as
--- `007`, `+1`, ` 1`, `1e5x`, `.5` and `1.` stay text. A number outside 64 bits is REAL, as in JSON, and a number too
--- large for a real (`1e999`) stays text. An empty cell is NULL, not `''`, so `WHERE x IS NULL` finds it and `x = ''`
--- does not. With `raw`, every cell stays text as written and an empty cell is `''`. `-0` loads as the integer 0 and
--- `-0.0` as the real 0.0, with no sign visible in SQL. Columns follow the header's order, so `SELECT *` reads the
--- file's columns left to right. The JSON formats carry no column order and sort columns in byte order. A file with a
--- header and no rows still has its columns (all empty). A file with no header, or that is not UTF-8, is refused.
---
--- [`dataset.load_text`], used by `cosmic sql`, builds the same table from a csv or tsv by copying it through
--- [`CsvFile.load`] in C, which is about 3 times faster than loading a row at a time.
---
--- Formats are registered in a table in this module, with one entry per format (a name, its file extensions, and a
--- reader from text to rows). Adding a format takes one entry, and `cosmic sql` accepts it by name and by extension
--- with no other change.

local Csv = require("cosmic.csv")
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local quoted = Sqlite.identifier
local Failure = require("cosmic.failure")
local plural = require("lang.plural")

--- Returns nil and `why` prefixed with the module's name, as this module's functions do on failure.
local function refuse(why: string): nil, string
  return nil, "dataset: " .. why
end

local record dataset
  --- One row: a table mapping each column name to its value. A value is a string, a number, a boolean, [`Json.null`],
  --- or a table (a nested object or array, stored as JSON text).
  type Row = {string: Json.Value}

  --- The rows produced by a reader, along with their column order if the format defines one (such as a CSV header).
  --- `load` creates columns in that order.
  record Rows is mut {dataset.Row}
    --- The column names, in the order the format gives them. Set by a
    --- format of flat records, whose table gets no `_json` column.
    mut columns?: {string}
  end

  --- Options for a format reader.
  record ReadOptions
    --- Path to the rows in the document, as [`Json.Steps`] (for example, `{ "a", "rows", 1 }` is
    --- `$['a']['rows'][0]`). Defaults to the whole document if nil. Only a format that reads a document (`json`)
    --- accepts `at`; other formats refuse it.
    at?: Json.Steps
    --- Keeps every cell as text as written: numbers are not parsed and empty cells are `''` instead of NULL. Only
    --- text-cell formats (`csv`, `tsv`) accept `raw`; the JSON formats, which are typed by their syntax, refuse it.
    raw?: boolean
  end

  --- A table `load` made.
  record Table
    --- The table's name, as passed to `load`.
    name: string
    --- The number of rows loaded.
    count: integer
    --- The columns in order: each key's column, followed by `_json` if `whole_rows` is true.
    columns: {string}
    --- Whether the last column is `_json` (the whole row as JSON text) rather than a column from a row key.
    whole_rows: boolean
    --- Maps each column whose name differs from its key to that key (see the module comment). Absent for a column
    --- whose name matches its key.
    renamed: {string:string}
    --- Whether [`dataset.load_text`] copied the table through [`CsvFile.load`].
    copied?: boolean
  end

  --- A format that `read` looks up by name.
  record Format
    --- A description of the format for messages.
    about: string
    --- The format's file extensions, in lower case, without the dot.
    extensions: {string}
    --- Returns the rows in `text` and `""`. Returns nil and an error message if `text` is not in this format or an
    --- option does not apply.
    read: function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
  end
end

--- Returns a row for one JSON value. An object becomes the row; anything else (a number, a string, or a nested array)
--- becomes a row with one column, `value`. Copies the value once. Returns nil and an error message if any part of
--- `element` cannot be represented as JSON.
local function row_of(element: any): dataset.Row?, string
  local row, _ = Json.to_object(element)
  if row ~= nil then
    return row, ""
  end
  local value, why = Json.to_value(element)
  if value == nil then
    return nil, tostring(why)
  end
  return { value = value }, ""
end

--- The elements of an array, as [`Json.select`] finds them.
local ELEMENTS <const> = assert(Json.query("$[*]"))

--- Returns the rows of a JSON value. Each element of an array becomes a row through [`row_of`]; a value that is not
--- an array becomes one row. Copies each element once and does not copy the array. If an element cannot be
--- represented as JSON, checks the whole value so the error message names the location from the top.
local function rows_of(value: any): dataset.Rows?, string
  local rows: dataset.Rows = {}
  if Json.is_array(value) then
    local found, why = Json.select(value, ELEMENTS)
    if found == nil then
      return nil, tostring(why)
    end
    for index, hit in ipairs(found) do
      local row, _ = row_of(hit.value)
      -- A step that does not match `index` means there is a hole before it.
      if row == nil or hit.steps[1] ~= index then
        local _, trouble = Json.to_array(value)
        return nil, tostring(trouble)
      end
      rows[#rows + 1] = row
    end
    return rows, ""
  end
  local row, why = row_of(value)
  if row == nil then
    return nil, why
  end
  rows[#rows + 1] = row
  return rows, ""
end

--- Returns the value of one CSV cell: an integer or a real if `text` is plainly a number (see the module comment),
--- [`Json.null`] if empty, and `text` otherwise.
local function cell_of(text: string): Json.Value
  if text == "" then
    return Json.null
  end
  local at = if text:byte(1) == 45 then 2 else 1 end
  local first = text:byte(at)
  if first == 48 then
    at = at + 1
  elseif first ~= nil and first >= 49 and first <= 57 then
    at = text:find("%D", at) or (#text + 1)
  else
    return text
  end
  local plain = true
  if text:byte(at) == 46 then
    local digits = text:match("^%d+", at + 1)
    if digits == nil then
      return text
    end
    at = at + 1 + #digits
    plain = false
  end
  local mark = text:byte(at)
  if mark == 101 or mark == 69 then
    local digits = text:match("^[+-]?%d+", at + 1)
    if digits == nil then
      return text
    end
    at = at + 1 + #digits
    plain = false
  end
  if at <= #text then
    return text
  end
  local value = tonumber(text)
  if value == nil or value ~= value or value == math.huge or value == -math.huge then
    return text
  end
  if plain and math.type(value) == "integer" then
    return value
  end
  return value + 0.0
end

--- Returns a reader for text that `Csv` parses with `delimiter`.
local function delimited(name: string, delimiter: string): function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
  return function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
    if opts.at ~= nil then
      return refuse("the " .. name .. " format takes no path: each record is a row")
    end
    local length, bad = utf8.len(text)
    if length == nil then
      local _, breaks = text:sub(1, bad):gsub("\n", "")
      return refuse("the " .. name .. " is not UTF-8 at line " .. tostring(breaks + 1))
    end
    local made, trouble = Csv.table(text, { delimiter = delimiter })
    if made == nil then
      return nil, tostring(trouble)
    end
    if #made.columns == 0 then
      return refuse("the " .. name .. " has no header line to name its columns")
    end
    local rows: dataset.Rows = {}
    rows.columns = made.columns
    for _, record in ipairs(made.rows) do
      local row: mut {string: Json.Value} = {}
      for key, cell in pairs(record) do
        row[key] = if opts.raw == true then cell else cell_of(cell) end
      end
      rows[#rows + 1] = row
    end
    return rows, ""
  end
end

local formats: {string:dataset.Format} = {
  json = {
    about = "one JSON document: an array of objects is a table of them, an array " ..
      "of anything else a `value` column, and any other value one row",
    extensions = { "json" },
    read = function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
      if opts.raw == true then
        return refuse("the json format has no raw cells: its values are typed by JSON")
      end
      local document, trouble = Json.decode(text, { null_value = Json.null })
      if trouble ~= nil then
        return nil, tostring(trouble)
      end
      local value, missing = Json.get(document, opts.at or {})
      if missing ~= nil then
        return nil, tostring(missing)
      end
      return rows_of(value)
    end,
  },
  ndjson = {
    about = "JSON Lines: one JSON value to a line, an object a row and anything else a `value`",
    extensions = { "ndjson", "jsonl" },
    read = function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
      if opts.at ~= nil then
        return refuse("the ndjson format takes no path: each line is a row")
      end
      if opts.raw == true then
        return refuse("the ndjson format has no raw cells: its values are typed by JSON")
      end
      local values, trouble = Json.decode_lines(text, { null_value = Json.null })
      if values == nil then
        return nil, tostring(trouble)
      end
      return rows_of(values)
    end,
  },
  csv = {
    about = "comma-separated values: a header line names the columns, each later line is a row",
    extensions = { "csv" },
    read = delimited("csv", ","),
  },
  tsv = {
    about = "tab-separated values: a header line names the columns, each later line is a row",
    extensions = { "tsv", "tab" },
    read = delimited("tsv", "\t"),
  },
}

--- Returns the sorted names of the available formats: `csv`, `json`, `ndjson`, `tsv`.
function dataset.names(): {string}
  local names: mut {string} = {}
  for name in pairs(formats) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- Returns the description of format `name` for messages, or nil if no such format exists.
function dataset.about(name: string): string?
  local format = formats[name]
  return format and format.about
end

--- Returns the format matching the extension of `path`, ignoring case (`json` for `a.json`, `ndjson` for `a.jsonl`
--- and `a.ndjson`, `tsv` for `a.tab`). Returns nil and an error message listing the known extensions if `path` has no
--- extension or an unknown one.
function dataset.format_of(path: string): string?, string
  local extension = path:match("%.([^./]+)$")
  local known: mut {string} = {}
  for _, name in ipairs(dataset.names()) do
    local format = assert(formats[name], "names lists only formats that exist")
    for _, each in ipairs(format.extensions) do
      if extension ~= nil and extension:lower() == each then
        return name, ""
      end
      known[#known + 1] = "." .. each
    end
  end
  table.sort(known)
  return refuse((if extension then "unknown extension ." .. extension else "no extension" end) ..
      " (known: " .. table.concat(known, ", ") .. ")")
end

--- Returns the rows parsed from `text` in format `name`, and `""`. Returns nil and an error message if `name` is
--- unknown (listing the known formats), `text` is not valid for that format, or `opts.at` or `opts.raw` is passed to
--- a format that does not accept it.
function dataset.read(name: string, text: string, opts?: dataset.ReadOptions): dataset.Rows?, string
  local format = formats[name]
  if format == nil then
    return refuse("no format " .. name .. " (known: " .. table.concat(dataset.names(), ", ") .. ")")
  end
  return format.read(text, opts or {})
end

--- Returns `value` as a bound parameter, or nil and an error message if it cannot be bound.
local function bound(value: Json.Value?): Sqlite.Value?, string
  if value == Json.null or value == nil then
    return {}, ""
  elseif value is string then
    return { text = value }, ""
  elseif value is boolean then
    return { integer = if value then 1 else 0 end }, ""
  elseif value is integer then
    return { integer = value }, ""
  elseif value is number then
    return { number = value }, ""
  else
    local text, trouble = Json.encode_any(value)
    if text == nil then
      return nil, tostring(trouble)
    end
    return { text = text }, ""
  end
end

--- The row id's three spellings, which SQLite would otherwise take for itself.
local ROW_ID <const>: {string} = { "rowid", "oid", "_rowid_" }

--- The three row id spellings and the row's own `_json` column.
local ROW_ID_AND_JSON <const>: {string} = { "_json", "rowid", "oid", "_rowid_" }

--- Returns the column names for the keys in `rows`, a map from each column to its key, and a map from each renamed
--- column to its original key. Keys in `first` come first, followed by the remaining keys in byte order. Each column
--- is named as described in the module comment ([`Csv.column_names`]), avoiding any name in `reserved`.
local function columns_of(rows: {dataset.Row}, first: {string}?,
                          reserved: {string}): {string}, {string:string}, {string:string}
  local seen: mut {string:boolean} = {}
  local keys: mut {string} = {}
  for _, key in ipairs(first or {}) do
    if seen[key] ~= true then
      seen[key] = true
      keys[#keys + 1] = key
    end
  end
  local rest: mut {string} = {}
  for _, row in ipairs(rows) do
    for key in pairs(row) do
      if seen[key] ~= true then
        seen[key] = true
        rest[#rest + 1] = key
      end
    end
  end
  table.sort(rest)
  for _, key in ipairs(rest) do
    keys[#keys + 1] = key
  end
  local names = Csv.column_names(keys, reserved)
  local key_of: mut {string:string} = {}
  local renamed: mut {string:string} = {}
  for index, name in ipairs(names) do
    local key = assert(keys[index], "a column name is made for each key")
    key_of[name] = key
    if name ~= key then
      renamed[name] = key
    end
  end
  return names, key_of, renamed
end

--- SQLite's default limit on the columns of a table.
local max_columns <const> = 2000

--- Creates table `name` on `handle` from `rows` and inserts the rows in one transaction, so a failure leaves no
--- table. Column naming and value storage follow the module comment. `name` is written into SQL text, so it cannot
--- contain a NUL byte.
---
--- Returns the created table. Returns nil and an error message if:
---
--- - `name` is empty or contains a NUL byte;
--- - there are more keys than SQLite's 2000-column limit (including `_json` if present);
--- - SQLite refuses the table (it already exists or `name` is reserved) or a row;
--- - a row holds a value with no SQLite representation;
--- - a nested value cannot be encoded.
function dataset.load(handle: Sqlite.Handle, name: string, rows: dataset.Rows): dataset.Table?, string
  if name == "" then
    return refuse("a table needs a name")
  end
  if name:find("\0", 1, true) then
    return refuse("a table name cannot hold a NUL byte")
  end
  local whole_rows = rows.columns == nil
  local names, key_of, renamed = columns_of(rows, rows.columns, if whole_rows then ROW_ID_AND_JSON else ROW_ID end)
  if #names + (if whole_rows then 1 else 0 end) > max_columns then
    return refuse("too many columns: " .. plural.count(#names, "distinct key") ..
        ", and SQLite holds at most " .. plural.count(max_columns, "column") ..
        " in a table" .. (if whole_rows then " (one is `_json`)" else "" end))
  end
  local declared: mut {string} = {}
  local marks: mut {string} = {}
  for index, column in ipairs(names) do
    local spelled = quoted(column)
    declared[#declared + 1] = spelled
    marks[#marks + 1] = "?" .. tostring(index)
  end
  if whole_rows then
    local json_column = quoted("_json")
    declared[#declared + 1] = json_column
    marks[#marks + 1] = "?" .. tostring((#names + 1))
  end
  local insert = "INSERT INTO " .. quoted(name) .. " VALUES (" .. table.concat(marks, ", ") .. ")"
  local ok, trouble = handle:transact(function(): (true) | (nil, Failure)
    local created, why = handle:exec("CREATE TABLE " .. quoted(name) ..
        " (" .. table.concat(declared, ", ") .. ")")
    if not created then
      return nil, Failure.new(tostring(why))
    end
    for number, row in ipairs(rows) do
      local values: mut {Sqlite.Value} = {}
      for index, column in ipairs(names) do
        local key = key_of[column]
        if key == nil then
          return nil, Failure.new("column " .. column .. " has no key")
        end
        local value, bad = bound(row[key])
        if value == nil then
          return nil, Failure.new("row " .. tostring(number) .. ", " .. column .. ": " .. bad)
        end
        values[index] = value
      end
      if whole_rows then
        local text, bad = Json.encode_any(row)
        if text == nil then
          return nil, Failure.new("row " .. tostring(number) .. ": " .. tostring(bad))
        end
        values[#values + 1] = { text = text }
      end
      local inserted, insert_bad = handle:run(insert, values)
      if not inserted then
        return nil, Failure.new("row " .. tostring(number) .. ": " .. tostring(insert_bad))
      end
    end
    return true
  end)
  if not ok then
    return refuse(tostring(trouble))
  end
  local columns: mut {string} = {}
  for _, column in ipairs(names) do
    columns[#columns + 1] = column
  end
  if whole_rows then
    columns[#columns + 1] = "_json"
  end
  return { name = name, count = #rows, columns = columns, whole_rows = whole_rows, renamed = renamed }, ""
end

--- The byte between a delimited format's fields.
local DELIMITERS <const>: {string:string} = { csv = ",", tsv = "\t" }

--- Copies CSV or TSV `text` into table `name` through [`CsvFile.load`], which reads it in C. Reads from `path` if it
--- is a regular file with the same size as `text`; otherwise reads from `text`, of which SQLite holds a copy while
--- loading. Returns the created table, or nil and an error message for anything `load` refuses.
local function copied(handle: Sqlite.Handle, name: string, format: string, text: string,
                      raw: boolean, path: string?): dataset.Table?, string
  local source: CsvFile.Source = { raw = raw, delimiter = DELIMITERS[format] }
  -- A path that cannot be inspected is read from `text`, as a pipe is.
  local st: sys.Stat? = nil
  if path ~= nil then
    local got, _ = Fs.stat(path)
    st = got
  end
  if path ~= nil and st ~= nil and st.kind == "file" and st.size == #text then
    source.path = path
  else
    source.text = text
  end
  local loaded, why = CsvFile.load(handle, name, source)
  if loaded == nil then
    return nil, tostring(why)
  end
  local renamed: mut {string:string} = {}
  local columns: mut {string} = {}
  for index, column in ipairs(loaded.columns) do
    columns[index] = column
    local key = loaded.keys[index]
    if key == nil then
      return nil, "column " .. column .. " has no key"
    end
    if column ~= key then
      renamed[column] = key
    end
  end
  return { name = name, count = loaded.count, columns = columns, whole_rows = false, renamed = renamed,
    copied = true }, ""
end

--- Creates and returns table `name` on `handle` from `text` in `format` with `opts`, matching [`dataset.read`]
--- followed by [`dataset.load`].
---
--- For CSV or TSV, copies through [`CsvFile.load`], which reads in C (about 3 times faster on a million rows than
--- reading a row at a time here). Its columns and cells match `load`. If the copy refuses the input, falls back to
--- `read` and `load` so the table or error matches theirs. That keeps a NUL byte (which [`CsvFile.load`] refuses) as
--- text and refuses non-UTF-8 text. If given, `path` is the unchanged file that `text` was read from, so the copy can
--- read it directly.
function dataset.load_text(handle: Sqlite.Handle, name: string, format: string, text: string,
                           opts?: dataset.ReadOptions, path?: string): dataset.Table?, string
  local options = opts or {}
  -- SQLite would copy text that is not UTF-8 as it is; the reader refuses it.
  if DELIMITERS[format] ~= nil and options.at == nil and name ~= "" and not name:find("\0", 1, true) and
      utf8.len(text) ~= nil then
    -- If the fast path refuses the input, the fallback below reads it and accepts NUL bytes.
    local made, _ = copied(handle, name, format, text, options.raw == true, path)
    if made ~= nil then
      return made, ""
    end
  end
  local rows, trouble = dataset.read(format, text, options)
  if rows == nil then
    return nil, trouble
  end
  return dataset.load(handle, name, rows)
end

return dataset
