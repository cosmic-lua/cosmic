--- A parse's rows as a test compares them: every row of every table a
--- parse fills ([`internal.build.analysis_schema`]'s `tables`), and the rows a
--- query finds in a database on disk, a line each. Test support for
--- internal/build/shared_parses_test.tl and internal/build/shared_parses_tool_test.tl,
--- which compare what one build or boot parsed with another's, and for internal/build/shared_compiles_tool_test.tl.
---
--- The rows are written with [`cosmic.csv.encode`], a tab between fields
--- and a line between rows, so a field that holds a tab, a quote or a line
--- break is quoted, so no field's text runs into the next (see [`dump`] for
--- what else it tells apart): the parse tables hold text, such as a source,
--- that has all of them, and the tests compare dumps with `==`. Plain fields
--- come out as they are.

local Csv = require("cosmic.csv")
local Sqlite = require("cosmic.sqlite")
local analysis_schema = require("internal.build.analysis_schema")

local record parses_fixture
end

--- `records` as text, a line each, the last line without its end.
local function written(records: {{string}}): string
  local text = Csv.encode(records, { delimiter = "\t" })
  return (text:gsub("\n$", ""))
end

--- `field` as a dump writes it. NULL is the bare `\N`, and a text that is
--- exactly `\N` is quoted so it is no NULL. An empty text is quoted when
--- `alone`, the only field of its record: unquoted, the record would be a
--- blank line, no record.
local function dumped_field(field: string?, alone: boolean): string
  if field == nil then return "\\N" end
  if field == "\\N" then return '"\\N"' end
  return Csv.encode_field(field, { delimiter = "\t", quote_empty = alone })
end

--- Every row `sql` finds in the database at `path`, a line each: fields
--- joined by a tab, lines by a line feed, the last without its end.
---
--- NULL, an empty text and no rows dump apart. A field is written as
--- [`Csv.encode_field`] writes it with a tab delimiter, except that NULL is
--- the bare `\N` (as `cosmic sql` writes it), and a text that is exactly `\N`
--- is quoted, `"\N"`. An empty text is quoted, `""`, when it is the only field
--- of a row, so a row of one empty text is not no rows, and a row of one NULL
--- is neither. Every other cell is written as its text, as
--- [`Sqlite.Row.as_text`] returns it, with no mark of its type: the integer 1
--- and the text '1' dump alike, as a blob and the text of the same bytes do.
---
--- The rows are read in one pass, so a query with no ORDER BY that gives its
--- rows in another order on each run still dumps each NULL on its own row. A
--- query that fails raises, as a test fixture should, leaving the database
--- open.
function parses_fixture.dump(path: string, sql: string): string
  local db = assert(Sqlite.open(path))
  local statement = assert(db:prepare(sql))
  local width = #statement:names()
  local lines: mut {string} = {}
  for _, row in ipairs(assert(statement:rows())) do
    local record: mut {string} = {}
    for i = 1, width do
      record[#record + 1] = dumped_field(row:as_text(i), width == 1)
    end
    lines[#lines + 1] = table.concat(record, "\t")
  end
  statement:close()
  assert(db:close())
  return table.concat(lines, "\n")
end

--- Every row of every parse table of the working database `db`.
function parses_fixture.rows(db: Sqlite.Handle): string
  local out: mut {{string}} = {}
  for _, name in ipairs(analysis_schema.tables) do
    local rows = assert(db:rows("SELECT * FROM " .. name .. " ORDER BY 1, 2"))
    out[#out + 1] = { name .. " " .. tostring(#rows) }
    for _, row in ipairs(rows) do
      -- A parse table holds integers beside its texts, each said as text here.
      local cells: mut {string} = {}
      for i = 1, row:count() do
        cells[i] = row:as_text(i) or ""
      end
      out[#out + 1] = cells
    end
  end
  return written(out)
end

return parses_fixture
