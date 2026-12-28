--- Formats parse rows for test comparisons: every row of every table a parse fills ([`lang.analysis_schema`]'s
--- `tables`), and the rows a query finds in a database on disk, one per line. Provides test support for
--- internal/build/shared_parses_test.tl, internal/build/shared_parses_tool_test.tl (comparing what two builds or
--- boots parsed), and internal/build/shared_compiles_tool_test.tl.
---
--- Rows are encoded with [`cosmic.csv.encode`], using a tab between fields and a line break between rows. Any field
--- containing a tab, a quote or a line break is quoted so its text never runs into the next field (see [`dump`] for
--- other cases it distinguishes). The parse tables hold text, such as source code, that contains all of those
--- characters, and tests compare dumps with `==`. Plain fields come out as they are.

local Csv = require("cosmic.csv")
local Sqlite = require("cosmic.sqlite")
local analysis_schema = require("lang.analysis_schema")

local record parses_fixture
end

--- Returns `records` encoded as tab-separated lines without a trailing newline.
local function written(records: {{string}}): string
  local text = Csv.encode(records, { delimiter = "\t" })
  return (text:gsub("\n$", ""))
end

--- Returns `field` formatted for a dump. NULL is written as bare `\N`, and text that is exactly `\N` is quoted to
--- distinguish it from NULL. An empty string is quoted when `alone` is true (the only field in its record), because
--- an unquoted empty field would produce a blank line instead of a record.
local function dumped_field(field: string?, alone: boolean): string
  if field == nil then return "\\N" end
  if field == "\\N" then return '"\\N"' end
  return Csv.encode_field(field, { delimiter = "\t", quote_empty = alone })
end

--- Returns every row `sql` finds in the database at `path`, one per line: fields are joined by tabs and lines by line
--- feeds, with no trailing line feed.
---
--- NULL, an empty string and zero rows produce distinct output. Each field is formatted with [`Csv.encode_field`]
--- using a tab delimiter, except that NULL is written as bare `\N` (as `cosmic sql` writes it) and text that is
--- exactly `\N` is quoted as `"\N"`. An empty string is quoted as `""` when it is the only field of a row, so a
--- single empty-string row is distinct from zero rows and from a single NULL row. Every other cell is written as text
--- via [`Sqlite.Row.as_text`] with no type marker: the integer 1 and the text '1' dump identically, as do a blob and
--- text with the same bytes.
---
--- Rows are read in one pass, so a query with no ORDER BY that returns rows in a different order on each run still
--- dumps each NULL on its own row. A failing query raises and leaves the database open.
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

--- Returns every row of every parse table in the working database `db`.
function parses_fixture.rows(db: Sqlite.Handle): string
  local out: mut {{string}} = {}
  for _, name in ipairs(analysis_schema.tables) do
    local rows = assert(db:rows("SELECT * FROM " .. name .. " ORDER BY 1, 2"))
    out[#out + 1] = { name .. " " .. tostring(#rows) }
    for _, row in ipairs(rows) do
      -- A parse table holds both integers and text; every cell is converted to text here.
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
