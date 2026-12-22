--- CSV and TSV text as records and rows: an RFC 4180 reader, and a
--- writer of what it reads.
---
---     local records = assert(Csv.parse('id,name\n1,"Smith, Ann"\n2,"say ""hi"""\n'))
---     -- { {"id", "name"}, {"1", "Smith, Ann"}, {"2", 'say "hi"'} }
---     local made = assert(Csv.table('id,name\n1,Ann\n'))
---     -- made.columns is { "id", "name" }, made.rows is { { id = "1", name = "Ann" } }
---     local found = assert(Csv.records('a,b\n\n"x\ny"\n'))
---     -- { {fields = {"a", "b"}, line = 1}, {fields = {"x\ny"}, line = 3} }
---     local records = Csv.read("people.csv")! -- a file, as `parse` reads it
---     local text = Csv.encode({ { "id", "name" }, { "1", "Smith, Ann" } })
---     -- 'id,name\n1,"Smith, Ann"\n'
---     local field = Csv.encode_field("Smith, Ann")
---     -- '"Smith, Ann"'
---
--- What is read:
---
--- - A field is quoted with `"` (a `""` inside is one quote) or not. A
---   quoted field holds the delimiter, quotes and line breaks as they are.
--- - A record ends at LF or CRLF; the last needs no line break. A lone
---   CR is data. Every value is a string: nothing here reads a number.
--- - The delimiter is one byte, `,` unless `opts.delimiter` says another
---   (`"\t"` for TSV, `";"`); a delimiter that is not one byte, or is a
---   quote or a line break, raises. TSV is read as CSV with a tab, so a
---   field that begins with `"` is quoted there too, and a stray `"` in
---   one is as much a fault as in CSV.
--- - A UTF-8 byte order mark at the start of the text is dropped.
--- - A line with nothing on it, outside quotes, is no record to `parse`:
---   it is skipped, so `a,b\n\n1,2\n` holds two. `table` reads it by
---   the header's width: with two or more columns it is
---   skipped, but a one-column file writes an empty cell as an empty
---   line (as pandas and spreadsheets do), so there an interior blank
---   line is a row of one empty field, and only the blank lines at the
---   end of the file are dropped (`a\n1\n\n3\n\n` has rows 1, "", 3), so
---   a final empty cell must be written `""` to be kept.
---   Blank lines before the header are skipped either way.
--- - A trailing delimiter is an empty last field: `a,b,\n` holds three.
---
--- What is refused, each naming its `line N, column M` (a line counts
--- from 1, and a column is a byte in it, from 1): a quote in the middle
--- of an unquoted field, anything but a delimiter or a line end after a
--- closing quote, and a quote never closed (where it was opened). `table`
--- also refuses, strictly, a record whose field count is not the
--- header's: a short or long row is a file whose columns are not what
--- they seem, and padding it would give a query a wrong result without a
--- word. It names the line the record began on.
---
--- `table` turns each header field into a column name, so a row can be a
--- table keyed by the names ([`Csv.column_names`] makes them):
---
--- - The empty name, and a NUL byte inside a name, become `_`.
--- - SQLite folds ASCII case in column names, so a name whose lower case
---   an earlier one already has gets `_2` after it, then `_3` and on:
---   `a`, `A` become `a`, `A_2`.
--- - Renaming applies to the result too: the empty name twice becomes
---   `_`, `__2`.
---
--- `cosmic sql --from` names the columns of a data file by the same rule.
---
--- `table` also returns the line of the text each row's record began on,
--- in `lines`, so a caller that refuses a row can say where it is.
--- `records` returns each record of `parse` with its line, for a caller
--- that skips a ragged record rather than refusing the file.
---
--- A line counts as the refusals above count it: a quoted line break
--- starts a line, so a record that spans two pushes every later one down,
--- and a skipped blank line is still a line.
---
--- `encode` writes records so that `parse`, with the same delimiter,
--- reads them back as they were: a field is quoted only where it must be.
--- [`encode_field`] writes one field by the same rule.

--- What `read` found: the records, and the line each began on.
local record Scan
  records: {{string}}
  lines: {integer}
end

local record Csv
  --- What [`Csv.encode`] ends a record with: LF or CRLF.
  enum LineEnd
    "\n"
    "\r\n"
  end

  --- What a reader or [`Csv.encode`] may be told.
  record Options
    --- The one byte between fields (default `,`). It may not be `"`, CR
    --- or LF: the readers and `encode` raise for one that is.
    delimiter?: string
    --- What `encode` ends each record with: `"\n"` (the default) or
    --- `"\r\n"`, which RFC 4180 names. The readers take either and
    --- ignore this.
    line_end?: Csv.LineEnd
  end

  --- What [`Csv.encode_field`] may be told.
  record FieldOptions
    --- The one byte between fields (default `,`), as [`Csv.Options`] says:
    --- the field is quoted when it holds it, and [`Csv.encode_field`] raises
    --- for one that is not one byte or is a quote or a line break.
    delimiter?: string
    --- Quote the empty field (default false). An empty only field of a
    --- record would be a blank line, which is no record, so [`Csv.encode`]
    --- sets it there. A caller can also set it to tell an empty field from
    --- an absent one, as `cosmic sql --to csv` does for '' against NULL.
    quote_empty?: boolean
  end

  --- A record `records` read: its fields and the line it began on.
  record Record
    --- The record's fields, all strings, as `parse` returns them.
    fields: {string}
    --- The line of the text the record began on, from 1.
    line: integer
  end

  --- Where [`Csv.load`] reads CSV from: `path` or `text`, one of them.
  record Source
    --- A file to read, by SQLite's CSV table as it copies the rows.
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
    --- A column of this name, after the rest, holds each row as a JSON
    --- object of its cells, keyed by [`Loaded.keys`] in byte order, as
    --- text; the name is reserved as `reserved`'s are. It is generated
    --- from the row as it is read, by SQLite's json_object, which writes a
    --- real as SQLite does (`1.0e+300`): the copy writes no JSON, and a
    --- query that reads it makes it again. A header of more than 500
    --- fields, past json_object's 1000 arguments, is refused before a row
    --- is copied. Text that is not UTF-8 makes JSON that is not valid.
    json?: string
  end

  --- What [`Csv.load`] made.
  record Loaded
    --- The rows copied.
    count: integer
    --- The header's names as [`Csv.table`] gives them, a row's keys.
    keys: {string}
    --- The table's columns of cells, in order: each key, renamed when it
    --- is reserved. A `json` column follows them.
    columns: {string}
  end

  --- What `table` read: the column names in the header's order, and a
  --- row per record after it with the line it began on.
  record Table
    --- The names the header's fields became, in the header's order.
    columns: {string}
    --- One table per record after the header, from column name to field.
    rows: {{string:string}}
    --- The line of the text each row's record began on, from 1: `lines[i]`
    --- is where `rows[i]` starts.
    lines: {integer}
  end
end

local BOM <const> = "\xEF\xBB\xBF"

local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")

--- What a function returns for a failure of this module: nil and a
--- [`Failure`] under the module's name, about `path` when one is given.
local refuse <const> = Failure.refuser("csv")

--- The delimiter an option names, `,` for nil. Raises, naming the caller of
--- the function that calls this, when it is not one byte or is a quote or a
--- line break.
local function delimiter_of(named: string?): string
  if named == nil then
    return ","
  end
  if #named ~= 1 then
    error("csv: the delimiter is one byte, not a string of length " .. tostring(#named), 3)
  end
  if named == '"' or named == "\r" or named == "\n" then
    error("csv: the delimiter cannot be a quote or a line break", 3)
  end
  return named
end

--- The records of `text` and the line each began on, or nil and why.
local function read(text: string, delimiter: string): (Scan) | (nil, Failure)
  local records: mut {{string}} = {}
  local lines: mut {integer} = {}
  local size = #text
  local pos = if text:sub(1, 3) == BOM then 4 else 1 end
  local line = 1
  local line_start = pos
  local delimiter_byte = delimiter:byte()
  local class = "[" .. (delimiter:find("^%w") and delimiter or "%" .. delimiter) .. '\n"]'
  while pos <= size do
    local first = text:byte(pos)
    if first == 10 or (first == 13 and text:byte(pos + 1) == 10) then
      -- A blank line: a record of no fields, which `parse` leaves out and
      -- `table` reads by the header's width.
      records[#records + 1] = {}
      lines[#lines + 1] = line
      pos = pos + (if first == 10 then 1 else 2 end)
      line = line + 1
      line_start = pos
    else
      local fields: mut {string} = {}
      lines[#lines + 1] = line
      local ended = false
      local broke = false
      while not ended do
        if text:byte(pos) == 34 then
          local opened = pos
          local parts: mut {string} = {}
          local from = pos + 1
          local close: integer
          while true do
            local quote = text:find('"', from, true)
            if quote == nil then
              return nil, Failure.at("csv: unclosed quote opened", line, opened - line_start + 1)
            end
            parts[#parts + 1] = text:sub(from, quote - 1)
            if text:byte(quote + 1) == 34 then
              parts[#parts + 1] = '"'
              from = quote + 2
            else
              close = quote
              break
            end
          end
          fields[#fields + 1] = table.concat(parts)
          local skipped = text:sub(opened, close)
          -- Anchored: without the `^`, a field with no line break is searched
          -- again from each of its bytes.
          local after_break = skipped:match("^.*\n()")
          if after_break ~= nil then
            local _, breaks = skipped:gsub("\n", "")
            line = line + breaks
            line_start = opened + after_break - 1
          end
          pos = close + 1
          local after = text:byte(pos)
          if after == nil then
            ended = true
          elseif after == delimiter_byte then
            pos = pos + 1
          elseif after == 10 then
            pos = pos + 1
            ended, broke = true, true
          elseif after == 13 and text:byte(pos + 1) == 10 then
            pos = pos + 2
            ended, broke = true, true
          else
            return nil, Failure.at("csv: after a closing quote, expected the delimiter or the end of the line",
              line, pos - line_start + 1)
          end
        else
          local stop = text:find(class, pos)
          if stop == nil then
            fields[#fields + 1] = text:sub(pos)
            pos = size + 1
            ended = true
          else
            local found = text:byte(stop)
            if found == 34 then
              return nil, Failure.at("csv: a quote inside an unquoted field", line, stop - line_start + 1)
            end
            local value = text:sub(pos, stop - 1)
            if found == 10 then
              if value:byte(-1) == 13 then
                value = value:sub(1, -2)
              end
              ended, broke = true, true
            end
            fields[#fields + 1] = value
            pos = stop + 1
          end
        end
      end
      records[#records + 1] = fields
      if broke then
        line = line + 1
        line_start = pos
      end
    end
  end
  return { records = records, lines = lines }
end

--- The records of `text` with the line each began on, blank lines left
--- out: the one home of that rule, for `parse` and `records`.
local function located(text: string, delimiter: string): ({Csv.Record}) | (nil, Failure)
  local scan, trouble = read(text, delimiter)
  if scan == nil then
    return nil, trouble
  end
  local found: mut {Csv.Record} = {}
  for number, record in ipairs(scan.records) do
    if #record > 0 then
      -- `read` pushes one line for each record it pushes.
      found[#found + 1] = { fields = record, line = Array.at(scan.lines, number) }
    end
  end
  return found
end

--- The records of `text`: each a list of its fields, all strings. Nil
--- and why (with its `line N, column M`) for a quote in an unquoted
--- field, text after a closing quote, or a quote never closed. Raises
--- when `opts.delimiter` is not one byte or is a quote or a line break.
--- Records may differ in length here: only `table` holds them to a
--- header. Blank lines are left out of the records. For each record's
--- line, which counts the lines inside quoted fields, use [`Csv.records`].
--- Text with no records is `{}`.
function Csv.parse(text: string, opts?: Csv.Options): ({{string}}) | (nil, Failure)
  local found, trouble = located(text, delimiter_of(opts and opts.delimiter))
  if found == nil then
    return nil, trouble
  end
  local records: mut {{string}} = {}
  for index, record in ipairs(found) do
    records[index] = record.fields
  end
  return records
end

--- The records of the CSV at `path`, as [`Csv.parse`] reads its text, in
--- one call. Nil and a [`Failure`] where it cannot be read or is not CSV;
--- the message names `path`. Where the first record is a header,
--- [`Csv.table`] of the text (`Csv.table(Fs.read(path)!)`) names the
--- columns.
---
---     for _, record in ipairs(Csv.read("people.csv")!) do print(record[1]) end
function Csv.read(path: string, opts?: Csv.Options): ({{string}}) | (nil, Failure)
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local records, bad = Csv.parse(text, opts)
  if records == nil then return nil, Failure.within(bad, path) end
  return records
end

--- The records of `text` as [`Csv.parse`] reads them, each with the line
--- it began on: a record is `{ fields = ..., line = ... }`, in the text's
--- order, with blank lines left out and a line counted as the module comment
--- says. Records may differ in length, so a caller can skip a ragged one by
--- its `line` where `table` would refuse the file. Nil and why, and a raise,
--- exactly as `parse`.
---
---     local found = assert(Csv.records('id,name\n1\n2,Bob\n'))
---     assert(#found[2].fields == 1 and found[3].line == 3)
function Csv.records(text: string, opts?: Csv.Options): ({Csv.Record}) | (nil, Failure)
  return located(text, delimiter_of(opts and opts.delimiter))
end

--- `field` in quotes, each quote doubled, when it needs them (see
--- [`Csv.encode_field`]), else as it is. `delimiter` is already checked.
local function quoted(field: string, delimiter: string, quote_empty: boolean): string
  if field:find(delimiter, 1, true) ~= nil or field:find('["\r\n]') ~= nil or field:sub(1, 3) == BOM or
      (quote_empty and field == "") then
    return '"' .. field:gsub('"', '""') .. '"'
  end
  return field
end

--- `field` as [`Csv.encode`] writes it, in quotes with each quote doubled
--- when a reader would otherwise misread it, and as it is otherwise. It is
--- quoted when it:
---
--- - holds the delimiter, which would split it in two;
--- - holds a quote, which would end or open a quoted field;
--- - holds CR or LF, which would end the record (and a reader drops a CR
---   before the line end from an unquoted field);
--- - begins with the UTF-8 byte order mark, which a reader drops from the
---   start of the text unless a quote comes first;
--- - is empty and `opts.quote_empty` is true. `encode` sets it for the
---   only field of a record, which unquoted would be a blank line, no
---   record. A caller may set it to tell an empty field from an absent
---   one.
---
--- Raises when `opts.delimiter` is not one byte or is a quote or a line
--- break, or `field` is not a string.
---
---     assert(Csv.encode_field("plain") == "plain")
---     assert(Csv.encode_field('say "hi"') == '"say ""hi"""')
---     assert(Csv.encode_field("a;b", { delimiter = ";" }) == '"a;b"')
---     assert(Csv.encode_field("", { quote_empty = true }) == '""')
function Csv.encode_field(field: string, opts?: Csv.FieldOptions): string
  local delimiter = delimiter_of(opts and opts.delimiter)
  if type(field) ~= "string" then
    error("csv: a field is a string, not a " .. type(field), 2)
  end
  return quoted(field, delimiter, opts ~= nil and opts.quote_empty == true)
end

--- `records` as CSV text that [`Csv.parse`], with the same
--- `opts.delimiter`, reads back as they were: each record's fields joined
--- by the delimiter, each record ended by `opts.line_end`, the last one
--- too. A field is quoted only where it must be: when it holds the
--- delimiter, a quote or a line break, begins with the UTF-8 byte order
--- mark, or is the empty only field of its record. No records is `""`.
--- Raises for a record with no fields, which text cannot hold (a blank
--- line is no record), a field that is not a string, a delimiter `parse`
--- raises for, and a `line_end` that is not LF or CRLF.
---
---     local text = Csv.encode({ { "id", "note" }, { "1", 'say "hi", twice' } })
---     assert(text == 'id,note\n1,"say ""hi"", twice"\n')
function Csv.encode(records: {{string}}, opts?: Csv.Options): string
  local delimiter = delimiter_of(opts and opts.delimiter)
  local line_end: Csv.LineEnd = "\n"
  if opts ~= nil and opts.line_end ~= nil then
    line_end = opts.line_end
  end
  if line_end ~= "\n" and line_end ~= "\r\n" then
    error("csv: encode ends a record with LF or CRLF, not " .. string.format("%q", tostring(line_end)), 2)
  end
  local lines: mut {string} = {}
  for number, record in ipairs(records) do
    if #record == 0 then
      error("csv: record " .. tostring(number) .. " has no fields, which CSV cannot hold", 2)
    end
    local parts: mut {string} = {}
    for index, field in ipairs(record) do
      if type(field) ~= "string" then
        error("csv: record " .. tostring(number) .. ", field " .. tostring(index) .. " is a " .. type(field) ..
            ", not a string", 2)
      end
      parts[index] = quoted(field, delimiter, #record == 1)
    end
    lines[#lines + 1] = table.concat(parts, delimiter) .. line_end
  end
  return table.concat(lines)
end

--- The column names for `header`'s fields, one to a field and in its
--- order, by the rules in the module comment: the empty name and a NUL
--- byte become `_`, and a name whose lower case an earlier one has, or
--- one of `reserved` has, gets `_2` after it, then `_3` and on.
--- `reserved` lists names the caller holds for itself, compared with
--- case folded; none by default. Nothing in `header` need be unique.
---
---     local names = Csv.column_names({ "a", "A", "" }, { "rowid" })
---     assert(table.concat(names, ",") == "a,A_2,_")
function Csv.column_names(header: {string}, reserved?: {string}): {string}
  local taken: mut {string:boolean} = {}
  for _, name in ipairs(reserved or {}) do
    taken[name:lower()] = true
  end
  -- The last number tried after each name, by its lower case: `taken` only
  -- grows, so a repeat goes on from there and never counts up from 2 again.
  local tried: mut {string:integer} = {}
  local names: mut {string} = {}
  for index, field in ipairs(header) do
    local name = if field == "" then "_" else (field:gsub("\0", "_")) end
    local candidate = name
    local folded = name:lower()
    local number = tried[folded] or 1
    while taken[candidate:lower()] == true do
      number = number + 1
      candidate = name .. "_" .. tostring(number)
    end
    tried[folded] = number
    taken[candidate:lower()] = true
    names[index] = candidate
  end
  return names
end

--- The header's names and the rows of `text`, with the line each row
--- began on in `lines`; names, blank lines and lines are as the module
--- comment says. Its first record names the columns, and each record
--- after it is a table from column name to field. Nil and why for what
--- `parse` refuses, and for a record whose field count is not the
--- header's, naming the line it began on and both counts; raises for a
--- delimiter `parse` does. Text with no records has no columns, and a
--- header alone has columns and no rows.
function Csv.table(text: string, opts?: Csv.Options): (Csv.Table) | (nil, Failure)
  local delimiter = delimiter_of(opts and opts.delimiter)
  local scan, trouble = read(text, delimiter)
  if scan == nil then
    return nil, trouble
  end
  local records, lines = scan.records, scan.lines
  local first = 1
  while records[first] ~= nil and #records[first] == 0 do
    first = first + 1
  end
  local rows: mut {{string:string}} = {}
  local began: mut {integer} = {}
  if records[first] == nil then
    return { columns = {}, rows = rows, lines = began }
  end
  local names = Csv.column_names(records[first])
  local last = #records
  if #names == 1 then
    -- Blank lines after the last record are the file's end.
    -- `first < last <= #records` here.
    while last > first and #Array.at(records, last) == 0 do
      last = last - 1
    end
  end
  for number = first + 1, last do
    -- `first < number <= last <= #records`, and `read` pushes one line for
    -- each record it pushes.
    local record = Array.at(records, number)
    local began_at = Array.at(lines, number)
    if #record == 0 then
      if #names == 1 then
        record = { "" }
      end
    elseif #record ~= #names then
      return nil, Failure.at("csv: the record has " .. tostring(#record) ..
          (if #record == 1 then " field" else " fields" end) .. ", the header " .. tostring(#names), began_at, 1)
    end
    if #record > 0 then
      local row: mut {string:string} = {}
      for index, name in ipairs(names) do
        -- Here `#record == #names`.
        row[name] = Array.at(record, index)
      end
      rows[#rows + 1] = row
      began[#began + 1] = began_at
    end
  end
  return { columns = names, rows = rows, lines = began }
end

local literal, identifier = Sqlite.literal, Sqlite.identifier

--- An SQL expression for `column`'s cell, typed as `cosmic sql --from`
--- types a CSV's cells (internal/build/dataset.tl): NULL when empty, an INTEGER or
--- REAL when it is plainly a number, and its text otherwise. `toreal`
--- returns NULL for a number that underflows, which `--from` reads as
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

--- Copies CSV, from a file or text, into a new table `name` in the main
--- schema of `handle`, through SQLite's CSV table, which reads it in C: a
--- million rows in seconds, where [`Csv.table`] and an insert per row take
--- a minute. It reads what `table` reads, with `source.delimiter` between
--- fields, as `table` reads it: its header names the columns as `table`
--- names them, then `rowid`, `oid`, `_rowid_` and `source.reserved` are
--- renamed as [`Csv.column_names`] renames, each with no declared type,
--- and blank lines are read by the header's width. A cell is typed as
--- `cosmic sql --from` types one: NULL when empty, an INTEGER or REAL when
--- plainly a number (`-`, digits with no leading zero, an optional
--- fraction and exponent), and TEXT otherwise; with `source.raw` every
--- cell is the text `table` reads. Returns what it made, or nil and why:
--- for what `table` refuses, a table `name` the main schema already
--- holds, a file SQLite cannot open or read, a NUL byte, CSV with no
--- header, or a header wider than SQLite's 2000 columns. Nothing is left
--- behind on a failure. Raises unless exactly one of `path` and `text` is
--- given, and for a delimiter `table` would raise for, NUL, or a byte of
--- the UTF-8 byte order mark. A `path` is
--- read more than once, so it names a regular file that stays as it is
--- while it loads, not a pipe.
function Csv.load(handle: Sqlite.Handle, name: string, source: Csv.Source): (Csv.Loaded) | (nil, Failure)
  if (source.path == nil) == (source.text == nil) then
    error("csv: load reads a path or a text, one of them", 2)
  end
  local delimiter = delimiter_of(source.delimiter)
  if delimiter == "\0" then
    error("csv: load's delimiter cannot be NUL, which SQL text cannot hold", 2)
  end
  if delimiter == "\xEF" or delimiter == "\xBB" or delimiter == "\xBF" then
    error("csv: load's delimiter cannot be a byte of the UTF-8 byte order mark, " ..
        "which SQLite's CSV table reads as one", 2)
  end
  if name:find("\0", 1, true) ~= nil then
    return refuse("the table name holds a NUL byte")
  end
  if source.json ~= nil and source.json:find("\0", 1, true) ~= nil then
    return refuse("the JSON column's name holds a NUL byte")
  end
  local parameter: string
  local text, path = source.text, source.path
  if text ~= nil then
    local nul = text:find("\0", 1, true)
    if nul ~= nil then
      return refuse("the CSV text holds a NUL byte at byte " .. tostring(nul))
    end
    parameter = "data=" .. literal(text)
  elseif path ~= nil then
    if path:find("\0", 1, true) ~= nil then
      return refuse("the path holds a NUL byte")
    end
    parameter = "filename=" .. literal(path)
  else
    error("csv: load reads a path or a text, one of them", 2)
  end
  counts = counts + 1
  local scratch = "temp." .. identifier("cosmic_csv_load_" .. tostring(counts))
  local ok, trouble = handle:exec("SAVEPOINT cosmic_csv_load")
  if not ok then
    return refuse(tostring(trouble), path)
  end
  local function undone(why: string): nil, Failure
    local _, _ = handle:exec("ROLLBACK TO cosmic_csv_load; RELEASE cosmic_csv_load")
    return refuse(why, path)
  end
  if delimiter ~= "," then
    -- SQLite's CSV table reads a quoted one-byte value; a single quote
    -- goes in double quotes.
    parameter = parameter .. ", delimiter=" .. (if delimiter == "'" then '"\'"' else "'" .. delimiter .. "'" end)
  end
  ok, trouble = handle:exec("CREATE VIRTUAL TABLE " .. scratch .. " USING csv(" .. parameter .. ")")
  if not ok then
    return undone(tostring(trouble))
  end
  -- SQLite's CSV table, as patch/sqlite-ext/ has it, reads a blank line
  -- as a row of NULLs, a field a record lacks as NULL, and an empty
  -- field as ''. The header is the first record past any blank lines.
  local first, why = handle:rows("SELECT rowid, * FROM " .. scratch ..
      " WHERE c0 IS NOT NULL LIMIT 1")
  if first == nil then
    return undone(tostring(why))
  end
  local head = first[1]
  if head == nil then
    return undone("the CSV holds no header")
  end
  local header: mut {string} = {}
  for index = 2, head:count() do
    header[#header + 1] = head:as_text(index) or ""
  end
  local keys = Csv.column_names(header)
  local reserved = { "rowid", "oid", "_rowid_" }
  for _, each in ipairs(source.reserved or {}) do
    reserved[#reserved + 1] = each
  end
  local json = source.json
  if json ~= nil then
    reserved[#reserved + 1] = json
    if #keys > 500 then
      return undone("a JSON column takes at most 500 fields, and the header has " .. tostring(#keys))
    end
  end
  local names = Csv.column_names(keys, reserved)
  local declared, cells: mut {string}, mut {string} = {}, {}
  for index, column in ipairs(names) do
    declared[index] = identifier(column)
    local cell = identifier("c" .. tostring((index - 1)))
    -- A one-column file writes an empty cell as a blank line.
    if #names == 1 then
      cell = "coalesce(" .. cell .. ", '')"
    end
    local entry = if source.raw == true then cell else typed(cell) end
    cells[#cells + 1] = entry
  end
  -- Blank lines are read as `table` reads them, and a record short of the
  -- header's fields is refused, as `table` refuses one, so no row is
  -- padded past what the input holds; patch/sqlite-ext/ refuses a longer
  -- one.
  local kept = "rowid > " .. tostring(head:integer(1))
  if #names == 1 then
    -- Only the blank lines after the last record are the file's end.
    kept = kept .. " AND rowid <= (SELECT max(rowid) FROM " .. scratch .. " WHERE c0 IS NOT NULL)"
  else
    kept = kept .. " AND c0 IS NOT NULL"
    local short, failed = handle:rows("SELECT rowid FROM " .. scratch .. " WHERE " .. kept ..
        " AND " .. identifier("c" .. tostring((#names - 1))) .. " IS NULL LIMIT 1")
    if short == nil then
      return undone(tostring(failed))
    end
    if #short > 0 then
      return undone("record " .. tostring(short[1]:integer(1)) .. " has fewer fields than the header's " .. tostring(#names))
    end
  end
  ok, trouble = handle:exec("CREATE TABLE main." .. identifier(name) .. " (" .. table.concat(declared, ", ") .. ")")
  if not ok then
    return undone(tostring(trouble))
  end
  ok, trouble = handle:exec("INSERT INTO main." .. identifier(name) .. " SELECT " .. table.concat(cells, ", ") ..
      " FROM " .. scratch .. " WHERE " .. kept)
  if not ok then
    return undone(tostring(trouble))
  end
  local copied = handle:changes()
  if json ~= nil then
    local order: mut {integer} = {}
    for index in ipairs(keys) do
      order[index] = index
    end
    table.sort(order, function(a: integer, b: integer): boolean
      -- `order` holds the indexes of `keys`.
      return Array.at(keys, a) < Array.at(keys, b)
    end)
    local members: mut {string} = {}
    for _, index in ipairs(order) do
      -- [`Csv.column_names`] returns one name for each of its entries, so
      -- `names` is as long as `keys`.
      members[#members + 1] = literal(Array.at(keys, index)) .. ", " .. identifier(Array.at(names, index))
    end
    -- Appending '' leaves plain text: json_object's own result is marked
    -- JSON, which another JSON function would nest as an object.
    ok, trouble = handle:exec("ALTER TABLE main." .. identifier(name) .. " ADD COLUMN " .. identifier(json) ..
        " AS (json_object(" .. table.concat(members, ", ") .. ") || '') VIRTUAL")
    if not ok then
      return undone(tostring(trouble))
    end
  end
  ok, trouble = handle:exec("DROP TABLE " .. scratch .. "; RELEASE cosmic_csv_load")
  if not ok then
    return undone(tostring(trouble))
  end
  return { count = copied, keys = keys, columns = names }
end

return Csv
