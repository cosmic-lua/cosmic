--- Data files as SQLite tables: the loader behind `cosmic sql --from`
--- ([`cmd/cosmic/sql.tl`]).
---
--- A format is a reader that turns a file's text into rows, and `load`
--- builds one table from any rows, so a question about a data file -- sum
--- the balances by type -- is a SQL statement over a table rather than a
--- script:
---
---     local rows = assert(dataset.read("json", '[{"id": 1, "type": "a"}, {"id": 2}]'))
---     local db = assert(Sqlite.memory())
---     local table = assert(dataset.load(db, "accounts", rows))
---     -- columns id, type, _json; the second row's type is NULL
---
--- A row is an object: a table from column name to value, the shape
--- `Json.decode(text, { null_value = Json.null })` gives an object. The
--- table `load` makes has:
---
--- - one column per key any row has, with no declared type, so SQLite
---   keeps each value as it was stored. A row without a key holds NULL
---   there. The order is the one the rows carry ([`Rows.columns`], a CSV's
---   header), and any other key follows in byte order: rows with no order
---   are in byte order throughout.
--- - from the JSON formats, a `_json` column last: the whole row as compact
---   JSON text, keys sorted, so `json_extract(_json, '$.a.b')` reaches
---   anything. A csv or tsv nests nothing and has no such column: its
---   table is the file's columns alone.
--- - scalars stored as SQLite values: a JSON integer as INTEGER, a
---   number with a fraction or exponent as REAL, a string as TEXT,
---   [`Json.null`] as NULL, and a boolean as the integer 0 or 1 (SQLite has
---   no boolean; `WHERE flag` and `WHERE flag = 1` both read a `true`).
---   A number outside 64 bits is REAL.
--- - a nested object or array stored as its JSON text, which
---   `json_extract` and `json_each` read. It is TEXT, so
---   `typeof(col) = 'text'` cannot tell it from a string: `json_valid`
---   and `json_type` can.
---
--- A key that cannot be a column name as it is gets another, and
--- [`Table.renamed`] says which: SQLite folds ASCII case in names, so a key
--- whose lower case an earlier column has (`A` after `a`) gets `_2` after
--- it (`A_2`), or `_3` and on; the empty key is `_`; a NUL byte in a key,
--- which SQL text cannot hold, is `_`; a key `rowid`, `oid` or `_rowid_`,
--- which would otherwise shadow SQLite's own row id, is renamed the same
--- way (`rowid_2`); and so is `_json` where the row's own `_json` column is
--- there.
--- Names are quoted (`"` doubled), so a space, a dot or a keyword in a key
--- is no trouble in the statement either, written in double quotes.
---
--- The `csv` and `tsv` formats ([`cosmic.csv`] reads them) make a row of each
--- record after the header, its columns the header's names. A cell that is
--- plainly a number is INTEGER or REAL: an optional `-`, digits and an
--- optional fraction or exponent, with no `+`, no leading zeros (`0` and
--- `0.5` only) and no spaces, so `007`, `+1`, ` 1`, `1e5x`, `.5` and `1.`
--- stay text; a number past 64 bits is REAL, as in JSON, and one too large
--- for a real (`1e999`) stays text. An empty cell is NULL, not `''`, as a
--- file's missing value is: `WHERE x IS NULL` finds it and `x = ''` does
--- not. With `raw` every cell is text as written, the empty one `''`.
--- `-0` is a plain number and loads as the integer 0, and `-0.0` as the
--- real 0.0: no sign shows through SQL. The columns follow the header's
--- order, so `SELECT *` reads the file's own columns left to right; the
--- JSON formats' rows carry no order and their columns are in byte order.
--- A file whose header has no rows still has its columns (all of them
--- empty); one with no header, or that is not UTF-8, is refused.
---
--- [`dataset.load_text`], which `cosmic sql --from` loads with, makes the
--- same table from a csv or tsv by copying it through [`Csv.load`], in C:
--- a million rows in seconds rather than half a minute.
---
--- The formats are a table kept here, one entry each -- a name, the
--- file extensions it goes by, and a reader from text to rows -- so a
--- format is added as one entry and `cosmic sql --from` takes it by name
--- and by extension with no other change.

local Csv = require("cosmic.csv")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local quoted = Sqlite.identifier
local Failure = require("cosmic.failure")
local plural = require("internal.build.plural")

--- What this module's functions return on a failure: nil and `why`
--- under the module's name.
local function refuse(why: string): nil, string
  return nil, "dataset: " .. why
end

local record dataset
  --- One row: a column name's key to its value. A value is a string, a
  --- number, a boolean, [`Json.null`], or a table (a nested object or
  --- array, stored as JSON text).
  type Row = {string: Json.Value}

  --- The rows a reader made, and the order of their keys when the format
  --- has one (a CSV's header): `load` puts the columns in it.
  record Rows is {dataset.Row}
    --- The column names, in the order the format gives them. Set by a
    --- format of flat records, whose table gets no `_json` column.
    mut columns?: {string}
  end

  --- What a reader may be told.
  record ReadOptions
    --- Where in the document the rows are, as [`Json.Steps`]:
    --- `{ "a", "rows", 1 }` is `$['a']['rows'][0]`; the whole document
    --- when nil. Only a format that reads a document takes one
    --- (`json`); the others refuse it.
    at?: Json.Steps
    --- Keep every cell as the text it is: no number is read and an empty
    --- cell is `''`, not NULL. Only a format of text cells (`csv`,
    --- `tsv`) takes it; the JSON formats, typed by their syntax, refuse it.
    raw?: boolean
  end

  --- A table `load` made.
  record Table
    --- The table's name, as `load` was given it.
    name: string
    --- The rows loaded.
    count: integer
    --- The columns, in order: each key's column, then `_json` where
    --- `whole_rows` is true.
    columns: {string}
    --- Whether the last column is `_json`, the whole row as JSON text,
    --- rather than a key's.
    whole_rows: boolean
    --- A column that is not its key as written, to that key: see the
    --- module comment. Absent for a column named as its key.
    renamed: {string:string}
    --- Whether [`dataset.load_text`] copied it through [`Csv.load`].
    copied?: boolean
  end

  --- One format: what `read` looks up by name.
  record Format
    --- What it is, for a message.
    about: string
    --- The file extensions it goes by, lower case, without the dot.
    extensions: {string}
    --- The rows text holds, and ""; nil and why when it is not the
    --- format or an option does not apply.
    read: function(text: string, opts: dataset.ReadOptions): dataset.Rows?, string
  end
end

--- A row for one JSON value: an object is the row; anything else (a
--- number, a string, a nested array) is a row of one column, `value`. The
--- value is copied once. nil and why when a part of it is none JSON can
--- say.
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

--- The rows of a JSON value: each element of an array is a row as
--- [`row_of`] makes it; a value that is not an array is one row. Each
--- element is copied once, and the array not at all. When one is none JSON
--- can say, the whole value is checked for the message, so it names the
--- place from the top.
local function rows_of(value: any): dataset.Rows?, string
  local rows: dataset.Rows = {}
  if Json.is_array(value) then
    local found, why = Json.select(value, ELEMENTS)
    if found == nil then
      return nil, tostring(why)
    end
    for index, hit in ipairs(found) do
      local row, _ = row_of(hit.value)
      -- A step that is not the position counted is a hole before it.
      if row == nil or hit.steps[1] ~= index then
        local _, trouble = Json.to_array(value)
        return nil, tostring(trouble)
      end
      rows[index] = row -- checked: view_written
    end
    return rows, ""
  end
  local row, why = row_of(value)
  if row == nil then
    return nil, why
  end
  rows[1] = row -- checked: view_written
  return rows, ""
end

--- The value of one CSV cell: an integer or a real when it is plainly a
--- number (see the module comment), [`Json.null`] when empty, and the text
--- otherwise.
local function cell_of(text: string): Json.Value
  if text == "" then
    return Json.null
  end
  local at = if text:byte(1) == 45 then 2 else 1 end
  local first = text:byte(at)
  if first == 48 then
    at = at + 1
  elseif first ~= nil and first >= 49 and first <= 57 then
    at = text:find("%D", at) or #text + 1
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

--- A reader of the delimited text `Csv` reads with `delimiter`.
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
    for index, record in ipairs(made.rows) do
      local row: dataset.Row = {}
      for key, cell in pairs(record) do
        row[key] = if opts.raw == true then cell else cell_of(cell) end -- checked: view_written
      end
      rows[index] = row -- checked: view_written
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

--- The names of the formats there are, sorted: `csv`, `json`, `ndjson`, `tsv`.
function dataset.names(): {string}
  local names: mut {string} = {}
  for name in pairs(formats) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

--- What the format `name` is, for a message: nil when there is none.
function dataset.about(name: string): string?
  local format = formats[name]
  return format and format.about
end

--- The format a file name's extension names, case aside -- `json` for
--- `a.json`, `ndjson` for `a.jsonl` and `a.ndjson`, `tsv` for `a.tab` --
--- or nil and why (the extensions there are) when it has none or an
--- unknown one.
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

--- The rows `text` holds in the format `name`, and ""; nil and why when
--- there is no such format (the ones there are), the text is not that
--- format, or `opts.at` or `opts.raw` is given to a format that takes none.
function dataset.read(name: string, text: string, opts?: dataset.ReadOptions): dataset.Rows?, string
  local format = formats[name]
  if format == nil then
    return refuse("no format " .. name .. " (known: " .. table.concat(dataset.names(), ", ") .. ")")
  end
  return format.read(text, opts or {})
end

--- One value as a bound parameter, or nil and why.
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

--- Those and the row's own `_json` column.
local ROW_ID_AND_JSON <const>: {string} = { "_json", "rowid", "oid", "_rowid_" }

--- The columns for `rows`' keys: those of `first`, then the rest in byte
--- order, each named as the module comment says ([`Csv.column_names`]),
--- none of them one of `reserved`.
--- Also the key each column holds, and the key each renamed column was.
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

--- Makes the table `name` on `handle` from `rows` and inserts them, in
--- one transaction, so a failure leaves no table. The columns and how a
--- value is stored are the module comment's. Returns the table it made;
--- nil and why when `name` is empty, there are more keys than SQLite holds
--- columns (2000, any `_json` among them), SQLite refuses the table (it
--- exists, or `name` is reserved) or a row, a row holds a value with
--- no SQLite one, or a nested value cannot be encoded.
--- `name` is written into SQL text, so it holds no NUL byte.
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

--- `text`, a csv or tsv, copied into the table `name` through
--- [`Csv.load`], which reads it in C, from `path` when it is a regular file
--- of `text`'s size, which SQLite then reads at C's pace, and else from
--- `text`, which it reads as SQL text first. Nil and why for anything `load` refuses.
local function copied(handle: Sqlite.Handle, name: string, format: string, text: string,
                      raw: boolean, path: string?): dataset.Table?, string
  local source: Csv.Source = { raw = raw, delimiter = DELIMITERS[format] }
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
  local loaded, why = Csv.load(handle, name, source)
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

--- The table `name` on `handle` made from `text` in the format `format`,
--- as [`dataset.read`] and [`dataset.load`] make it, with `opts`. A csv or
--- tsv is copied through [`Csv.load`], which reads it in C, about 15 times
--- faster on a million rows than reading it here a row at a time: its
--- columns and cells are `load`'s. When the copy refuses it, it is
--- read here, so the table, or the reason there is none, is the one `read`
--- and `load` give: a fault's line and column, a NUL byte, which SQLite's
--- CSV table cannot read, kept as text, and text that is not UTF-8
--- refused. `path` is the file `text` was read
--- from, unchanged since, which SQLite then reads itself.
function dataset.load_text(handle: Sqlite.Handle, name: string, format: string, text: string,
                           opts?: dataset.ReadOptions, path?: string): dataset.Table?, string
  local options = opts or {}
  -- SQLite would copy text that is not UTF-8 as it is; the reader refuses it.
  if DELIMITERS[format] ~= nil and options.at == nil and name ~= "" and not name:find("\0", 1, true) and
      utf8.len(text) ~= nil then
    -- Why it refused is read again below, where the reader names the place.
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
