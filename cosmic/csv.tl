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
--- - A field is quoted with `"` (a `""` inside is one quote) or not. A quoted field holds the delimiter, quotes and
---   line breaks as they are.
--- - A record ends at LF or CRLF; the last needs no line break. A lone CR is data. Every value is a string: nothing
---   here reads a number.
--- - The delimiter is one byte, `,` by default or `opts.delimiter` (`"\t"` for TSV, `";"`). A delimiter that is not
---   one byte, or is a quote or line break, raises. TSV is read as CSV with a tab. A field that begins with `"` is
---   quoted there too, and a stray `"` is a fault just as in CSV.
--- - A UTF-8 byte order mark at the start of the text is dropped.
--- - Outside quotes, `decode` skips blank lines, so `a,b\n\n1,2\n` holds two records. `table` handles blank lines by
---   the header's width. With two or more columns, it skips them. In a one-column file, an empty cell is an empty
---   line (as in pandas and spreadsheets), so an interior blank line is a row with one empty field. Trailing blank
---   lines are still dropped (`a\n1\n\n3\n\n` has rows 1, "", 3), so a final empty cell must be written `""` to be
---   kept. Blank lines before the header are skipped either way.
--- - A trailing delimiter is an empty last field: `a,b,\n` holds three.
---
--- What is refused, each reporting `line N, column M` (lines and byte columns count from 1):
---
--- - A quote in the middle of an unquoted field.
--- - Anything other than a delimiter or line end after a closing quote.
--- - An unclosed quote (reported where it was opened).
---
--- `table` also refuses any record whose field count differs from the header's, naming the line the record began on.
--- A short or long row means the columns are not what they seem, and padding it would give a query a silent wrong
--- result.
---
--- `table` turns each header field into a column name, so a row can be a table keyed by the names
--- ([`Csv.column_names`] makes them):
---
--- - An empty name, and any NUL byte inside a name, become `_`.
--- - SQLite folds ASCII case in column names. When a name matches an earlier name in lower case, it gets `_2`, then
---   `_3`, and so on: `a`, `A` become `a`, `A_2`.
--- - Renaming applies to the result too: two empty names become `_`, `__2`.
---
--- `cosmic sql` names the columns of a data file by the same rule.
---
--- `table` also returns the starting line of each row's record in `lines`, so a caller that refuses a row can report
--- where it is. `records` returns each record of `decode` with its line, for a caller that skips a ragged record
--- rather than refusing the file.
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

  --- Options for a reader or [`Csv.encode`].
  record Options
    --- The one byte between fields (default `,`). It may not be `"`, CR
    --- or LF: the readers and `encode` raise for one that is.
    delimiter?: string
    --- What `encode` ends each record with: `"\n"` (the default) or
    --- `"\r\n"`, which RFC 4180 names. The readers take either and
    --- ignore this.
    line_end?: Csv.LineEnd
  end

  --- Options for [`Csv.encode_field`].
  record FieldOptions
    --- The byte between fields (default `,`), as in [`Csv.Options`]. A field is quoted when it holds the delimiter.
    --- [`Csv.encode_field`] raises if the delimiter is not one byte, or is a quote or a line break.
    delimiter?: string
    --- Whether to quote an empty field (default false). A record whose only field is empty would be a blank line,
    --- which is not a record, so [`Csv.encode`] sets this option there. A caller can also set it to tell an empty
    --- field from an absent one, as `cosmic sql --to csv` does for '' against NULL.
    quote_empty?: boolean
  end

  --- A record `records` read: its fields and the line it began on.
  record Record
    --- The record's fields, all strings, as `decode` returns them.
    fields: {string}
    --- The line of the text the record began on, from 1.
    line: integer
  end

  --- The result of `table`: the column names in the header's order, and one row per record after the header with the
  --- line each record began on.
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

--- Returns a failure for text the core refused, using `fault`, `line` and `column`. For "width", `fields` and `width`
--- give the record's field count and the header's field count.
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

--- Returns the records of `text`, each as a list of string fields, or `{}` when `text` has no records. Returns nil
--- and a failure (with `line N, column M`) for a quote in an unquoted field, text after a closing quote, or an
--- unclosed quote. Raises if `opts.delimiter` is not one byte, or is a quote or a line break.
---
--- Records may differ in length; only `table` holds them to a header. Blank lines are omitted. To get each record's
--- starting line (counting lines inside quoted fields), use [`Csv.records`].
function Csv.decode(text: string, opts?: Csv.Options): ({{string}}) | (nil, Failure)
  local records, fault, line, column = raw.records(text, CsvDelimiter.of(opts and opts.delimiter))
  if records == nil then
    return refused(fault, line, column, 0, 0)
  end
  return records
end

--- Returns the records of `text` as [`Csv.decode`] reads them, each with the line it began on
--- (`{ fields = ..., line = ... }`). Records are in the text's order, with blank lines omitted and line numbers
--- counted as the module comment says. Records may differ in length, so a caller can skip a ragged record by its
--- `line` where `table` would refuse the file. Fails and raises in the same cases as `decode`.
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

--- Returns `field` formatted as [`Csv.encode`] writes it, wrapped in quotes with internal quotes doubled when needed,
--- or unchanged otherwise. A field is quoted when it:
---
--- - holds the delimiter, which would split it in two;
--- - holds a quote, which would end or open a quoted field;
--- - holds CR or LF, which would end the record (and a reader drops a CR before the line end from an unquoted field);
--- - begins with the UTF-8 byte order mark, which a reader drops from the start of the text unless a quote comes
---   first;
--- - is empty and `opts.quote_empty` is true. `encode` sets this option for a record's only field, which unquoted
---   would be a blank line and not a record. A caller may also set it to tell an empty field from an absent one.
---
--- Raises if `opts.delimiter` is not one byte, is a quote, or is a line break, or if `field` is not a string.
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

--- Returns `records` as CSV text that [`Csv.decode`] with the same `opts.delimiter` reads back unchanged. Joins each
--- record's fields with the delimiter and ends every record, including the last, with `opts.line_end`. Quotes a field
--- only when it holds the delimiter, a quote or a line break, starts with the UTF-8 byte order mark, or is the only
--- field in its record and empty. Returns `""` for no records. Reads the lists raw, without calling metamethods.
--- Raises for a record that is not a list or has no fields, a field that is not a string, a delimiter `decode` raises
--- for, or a `line_end` other than LF or CRLF. CSV text cannot hold a record with no fields because a blank line is
--- no record.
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

--- Returns one column name for each field in `header`, in order, using the rules in the module comment. Empty names
--- and NUL bytes become `_`. If a name matches an earlier name or an entry in `reserved` (case-insensitively), it
--- gets `_2`, then `_3`, and so on. `reserved` lists names the caller holds for itself (none by default), compared
--- case-insensitively. Fields in `header` need not be unique.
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

--- Returns the column names and rows of `text`, with each row's starting line in `lines`. Column naming, blank lines,
--- and line numbers follow the module comment. The first record gives the column names, and each later record becomes
--- a table from column name to field.
---
--- Returns nil and a failure for anything `decode` refuses, and for any record whose field count differs from the
--- header's (giving its starting line and both counts). When there are several faults, it reports the first in the
--- text. Raises for the same delimiters as `decode`. Text with no records has no columns, and a header alone has
--- columns and no rows.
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
