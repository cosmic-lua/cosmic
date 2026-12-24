--- CSV and TSV text as records and rows: an RFC 4180 reader, and a
--- writer of what it reads.
---
---     local records = assert(Csv.decode('id,name\n1,"Smith, Ann"\n2,"say ""hi"""\n'))
---     -- { {"id", "name"}, {"1", "Smith, Ann"}, {"2", 'say "hi"'} }
---     local made = assert(Csv.table('id,name\n1,Ann\n'))
---     -- made.columns is { "id", "name" }, made.rows is { { id = "1", name = "Ann" } }
---     local found = assert(Csv.records('a,b\n\n"x\ny"\n'))
---     -- { {fields = {"a", "b"}, line = 1}, {fields = {"x\ny"}, line = 3} }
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
--- - A line with nothing on it, outside quotes, is no record to `decode`:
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
--- `cosmic sql` names the columns of a data file by the same rule.
---
--- `table` also returns the line of the text each row's record began on,
--- in `lines`, so a caller that refuses a row can say where it is.
--- `records` returns each record of `decode` with its line, for a caller
--- that skips a ragged record rather than refusing the file.
---
--- A line counts as the refusals above count it: a quoted line break
--- starts a line, so a record that spans two pushes every later one down,
--- and a skipped blank line is still a line.
---
--- `encode` writes records so that `decode`, with the same delimiter,
--- reads them back as they were: a field is quoted only where it must be.
--- [`encode_field`] writes one field by the same rule.
---
--- This module only computes. [`cosmic.csv.file`] reads a file of CSV, and
--- copies one into a table of a database.
--- @computes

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
    --- The record's fields, all strings, as `decode` returns them.
    fields: {string}
    --- The line of the text the record began on, from 1.
    line: integer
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

local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
local CsvDelimiter = require("internal.cosmic.csv_delimiter")
local raw = require("internal.cosmic.csv")

--- The failure of a text the core refused, by its fault, line and column,
--- and for a "width" the record's fields and the header's.
local function refused(fault: raw.Fault, line: integer, column: integer, fields: integer, width: integer): nil, Failure
  if fault == "unclosed" then
    return nil, Failure.at("csv: unclosed quote opened", line, column)
  elseif fault == "stray" then
    return nil, Failure.at("csv: a quote inside an unquoted field", line, column)
  elseif fault == "after" then
    return nil, Failure.at("csv: after a closing quote, expected the delimiter or the end of the line", line, column)
  end
  return nil, Failure.at("csv: the record has " .. tostring(fields) .. (if fields == 1 then " field" else " fields" end) ..
      ", the header " .. tostring(width), line, column)
end

--- The records of `text`: each a list of its fields, all strings. Nil
--- and why (with its `line N, column M`) for a quote in an unquoted
--- field, text after a closing quote, or a quote never closed. Raises
--- when `opts.delimiter` is not one byte or is a quote or a line break.
--- Records may differ in length here: only `table` holds them to a
--- header. Blank lines are left out of the records. For each record's
--- line, which counts the lines inside quoted fields, use [`Csv.records`].
--- Text with no records is `{}`.
function Csv.decode(text: string, opts?: Csv.Options): ({{string}}) | (nil, Failure)
  local records, fault, line, column = raw.records(text, CsvDelimiter.of(opts and opts.delimiter))
  if records == nil then
    return refused(fault, line, column, 0, 0)
  end
  return records
end

--- The records of `text` as [`Csv.decode`] reads them, each with the line
--- it began on: a record is `{ fields = ..., line = ... }`, in the text's
--- order, with blank lines left out and a line counted as the module comment
--- says. Records may differ in length, so a caller can skip a ragged one by
--- its `line` where `table` would refuse the file. Nil and why, and a raise,
--- exactly as `decode`.
---
---     local found = assert(Csv.records('id,name\n1\n2,Bob\n'))
---     assert(#found[2]!.fields == 1 and found[3]!.line == 3)
function Csv.records(text: string, opts?: Csv.Options): ({Csv.Record}) | (nil, Failure)
  local records, lines, line, column = raw.records(text, CsvDelimiter.of(opts and opts.delimiter))
  if records == nil then
    return refused(lines, line, column, 0, 0)
  end
  local found: mut {Csv.Record} = {}
  for number, fields in ipairs(records) do
    -- The core gives one line for each record.
    found[number] = { fields = fields, line = Array.at(lines, number) }
  end
  return found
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
  local delimiter = CsvDelimiter.of(opts and opts.delimiter)
  if type(field) ~= "string" then
    error("csv: a field is a string, not a " .. type(field), 2)
  end
  return raw.encode_field(field, delimiter, opts ~= nil and opts.quote_empty == true)
end

--- `records` as CSV text that [`Csv.decode`], with the same
--- `opts.delimiter`, reads back as they were: each record's fields joined
--- by the delimiter, each record ended by `opts.line_end`, the last one
--- too. A field is quoted only where it must be: when it holds the
--- delimiter, a quote or a line break, begins with the UTF-8 byte order
--- mark, or is the empty only field of its record. No records is `""`.
--- The lists are read raw: no metamethod is asked. Raises for a record that
--- is not a list or has no fields, which text cannot hold (a blank line is
--- no record), a field that is not a string, a delimiter `decode`
--- raises for, and a `line_end` that is not LF or CRLF.
---
---     local text = Csv.encode({ { "id", "note" }, { "1", 'say "hi", twice' } })
---     assert(text == 'id,note\n1,"say ""hi"", twice"\n')
function Csv.encode(records: {{string}}, opts?: Csv.Options): string
  local delimiter = CsvDelimiter.of(opts and opts.delimiter)
  local line_end: Csv.LineEnd = "\n"
  if opts ~= nil and opts.line_end ~= nil then
    line_end = opts.line_end
  end
  if line_end ~= "\n" and line_end ~= "\r\n" then
    error("csv: encode ends a record with LF or CRLF, not " .. string.format("%q", tostring(line_end)), 2)
  end
  local text, why = raw.encode(records, delimiter, line_end)
  if text == nil then
    error("csv: " .. why, 2)
  end
  return text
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
--- `decode` refuses, and for a record whose field count is not the
--- header's, naming the line it began on and both counts; raises for a
--- delimiter `decode` does. Of several faults it names the first in the text.
--- Text with no records has no columns, and a header alone has columns and
--- no rows.
function Csv.table(text: string, opts?: Csv.Options): (Csv.Table) | (nil, Failure)
  local delimiter = CsvDelimiter.of(opts and opts.delimiter)
  local head, fault, line, column = raw.records(text, delimiter, 1)
  if head == nil then
    return refused(fault, line, column, 0, 0)
  end
  local header = head[1]
  if header == nil then
    return { columns = {}, rows = {}, lines = {} }
  end
  local names = Csv.column_names(header)
  local rows, lines, bad_line, bad_column, fields = raw.rows(text, delimiter, names)
  if rows == nil then
    return refused(lines, bad_line, bad_column, fields, #names)
  end
  return { columns = names, rows = rows, lines = lines }
end

return Csv
