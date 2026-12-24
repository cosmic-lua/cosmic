local Array = require("cosmic.array")
local CsvFixture = require("internal.build.csv_fixture")
--- Fuzz properties for [`cosmic.csv`], which reads untrusted bytes: what
--- [`Csv.encode`] writes `decode` reads back, in any of the delimiters;
--- `decode` and `table` are total on any bytes, and what they read is a fixed point
--- of writing and reading again; and a defect put into well-formed text is
--- refused naming the line and column it was put at; and `table` reports
--- the line each row was written to begin on; `records` refuses what `decode`
--- refuses, reads its records, and puts each at the line `table` gives its row;
--- and `load`, reading through a virtual table, copies what `table` reads.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Csv = require("cosmic.csv")
local CsvFile = require("cosmic.csv.file")
local Fuzz = require("cosmic.fuzz")

local DELIMITERS <const> = { ",", "\t", ";", "|", "\xa7" }

local BOM <const> = "\xEF\xBB\xBF"

--- `records` as [`Csv.encode`] writes them, with `delimiter`: its
--- writing is what these properties read back.
local function encode(records: {{string}}, delimiter: string): string
  return Csv.encode(records, { delimiter = delimiter })
end

local rows_of = CsvFixture.rows

--- Fields that need care, drawn more often than chance would.
local FIELDS <const> = { "", "a", "1", " ", "a b", ",", "\t", ";", '"', '""', 'a"b', "\n", "\r\n", "\r", "a\nb",
  ',"', "\xEF\xBB\xBF", "\xEF\xBB\xBFx", "\0", "\xff", "\xc3\xa9", "007", "-1.5e3", "|" }

--- One field of a drawn record: now and then one longer than the 64 bytes
--- the core's scans read at once.
local function field(src: Fuzz.Source): string
  local kind = src:int(0, 31)
  if kind < 8 then return Fuzz.bytes(src, 6) end
  if kind == 31 then return Fuzz.bytes(src, 160) end
  return Fuzz.pick(src, FIELDS)
end

--- A delimiter and records as packed strings: the delimiter first, then
--- `r` to start a record and `f<text>` to add a field to it. Drawn with
--- [`Fuzz.more`], so shrinking can cut any record or field.
local function gen_records(src: Fuzz.Source): string
  local parts: mut {string} = { Fuzz.pick(src, DELIMITERS) }
  local records = 0
  while Fuzz.more(src, records, 6) do
    records = records + 1
    parts[#parts + 1] = "r"
    local count = 0
    while Fuzz.more(src, count, 5) do
      count = count + 1
      parts[#parts + 1] = "f" .. field(src)
    end
  end
  return Fuzz.pack(parts)
end

--- The delimiter and the records [`gen_records`] packed; a record with no
--- field is dropped, as text cannot hold it.
local function records_from(input: string): string, {{string}}
  local parts = Fuzz.unpack(input)
  local records: mut {{string}} = {}
  local current: mut {string} = {}
  local started = false
  for index = 2, #parts do
    if parts[index] == "r" then
      started = false
    elseif Array.at(parts, index):sub(1, 1) == "f" then
      if not started then
        current = {}
        records[#records + 1] = current
        started = true
      end
      table.insert(current, Array.at(parts, index):sub(2))
    end
  end
  return parts[1] or ",", records
end

local function same(a: {{string}}, b: {{string}}): boolean
  if #a ~= #b then return false end
  for number, record in ipairs(a) do
    if #record ~= #Array.at(b, number) then return false end
    for index, value in ipairs(record) do
      if value ~= Array.at(Array.at(b, number), index) then return false end
    end
  end
  return true
end

-- Whatever the fields hold, decode(encode(records)) is the records.
local function fuzz_what_is_written_decode_reads_back(): Fuzz.Target
  return Fuzz.target({
    name = "csv round trip",
    gen = gen_records,
    requires = { "quoted", "plain", "multiline", "empty field", "no records" },
    shares = { quoted = 0.3, multiline = 0.1 },
    check = function(input: string): boolean, string
      local delimiter, records = records_from(input)
      local text = encode(records, delimiter)
      local back, trouble = Csv.decode(text, { delimiter = delimiter })
      if back == nil then return false, "decode refused its own text: " .. tostring(trouble) end
      if not same(back, records) then return false, "read back differently from " .. text end
      if #records == 0 then Fuzz.label("no records") end
      if text:find('"', 1, true) then Fuzz.label("quoted") else Fuzz.label("plain") end
      if text:find("\n.", 1, false) and text:find('"[^"]*\n', 1, false) then
        Fuzz.label("multiline")
      end
      for _, record in ipairs(records) do
        for _, value in ipairs(record) do
          if value == "" then Fuzz.label("empty field") end
        end
      end
      return true, ""
    end,
  })
end

local SAMPLES <const> = {
  "", "a", "a,b\n1,2\n", "a,b\r\n1,2\r\n", '"a,b","c""d","e\nf"\n', '\xEF\xBB\xBFid,name\n1,"x"\n',
  "a,b,\n,,\n", 'a"b\n', '"a"b\n', '"never closed', "a\rb\n", "\n\n\n", '""\n', "a\tb\n1\t2\n",
}

local TOKENS <const> = { ",", '"', "\n", "\r\n", "\r", "\t", ";", "|", "\xa7", "a", "1", " ", '""', "\0", "\xff",
  "\xEF\xBB\xBF" }

local function gen_text(src: Fuzz.Source): string
  local text: string
  if src:int(0, 3) == 0 then
    local parts: mut {string} = {}
    while Fuzz.more(src, #parts, 24) do
      parts[#parts + 1] = if src:int(0, 3) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, TOKENS) end
    end
    text = table.concat(parts)
  else
    text = Fuzz.mutate(src, Fuzz.pick(src, SAMPLES), if src:int(0, 1) == 0 then 0 else 4 end)
  end
  return Fuzz.pack({ Fuzz.pick(src, DELIMITERS), text })
end

-- Any bytes are records or a message that names a place, never a raise;
-- what is read writes and reads back the same; `table` agrees with `decode`.
local function fuzz_decode_and_table_are_total_on_any_bytes(): Fuzz.Target
  return Fuzz.target({
    name = "csv total",
    gen = gen_text,
    requires = { "read", "refused", "ragged" },
    shares = { read = 0.2, refused = 0.1 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local options: Csv.Options = { delimiter = fields[1] }
      local ok, records, why = pcall(Csv.decode, fields[2], options) -- checked: overload_none
      if not ok then return false, "decode raised: " .. tostring(records) end
      local rows_ok, rows, rows_why = pcall(rows_of, fields[2], options) -- checked: overload_none
      if not rows_ok then return false, "table raised: " .. tostring(rows) end
      if records == nil then
        Fuzz.label("refused")
        if why.line == nil or why.column == nil then
          return false, "no place in: " .. tostring(why)
        end
        if rows ~= nil then return false, "table read what decode refused" end
        local none_ok, none, none_why = pcall(Csv.records, fields[2], options) -- checked: overload_none
        if not none_ok then return false, "records raised: " .. tostring(none) end
        if none ~= nil or tostring(none_why) ~= tostring(why) then
          return false, "records said " .. tostring(none_why) .. ", not " .. tostring(why)
        end
        return true, ""
      end
      Fuzz.label("read")
      local located, _ = Csv.records(Array.at(fields, 2), options)
      local made, _ = Csv.table(Array.at(fields, 2), options)
      if located == nil or #located ~= #records then
        return false, "records disagrees with decode"
      end
      for index, row in ipairs(located) do
        if not same({ row.fields }, { Array.at(records, index) }) or (index > 1 and row.line <= Array.at(located, index - 1).line) then
          return false, "records differs from decode at record " .. tostring(index)
        end
      end
      -- Where table reads a header of two or more columns, its row i is
      -- the record after the header's and begins on the same line.
      if made ~= nil and #located > 0 and #located[1].fields > 1 then
        if #made.lines ~= #located - 1 then
          return false, "table has " .. tostring(#made.lines) .. " rows"
        end
        for index, began in ipairs(made.lines) do
          if Array.at(located, index + 1).line ~= began then
            return false, "record " .. tostring(index + 1) .. " at line " .. tostring(Array.at(located, index + 1).line) .. ", table's " .. tostring(began)
          end
        end
      end
      local text = encode(records, Array.at(fields, 1))
      local again, _ = Csv.decode(text, options)
      if again == nil or not same(again, records) then
        return false, "not a fixed point: " .. text
      end
      if rows == nil then
        Fuzz.label("ragged")
        if not tostring(rows_why):find("^csv: the record has .* at line %d+, column 1$") then
          return false, "table said: " .. tostring(rows_why)
        end
      elseif (records[1] == nil or #records[1] > 1) and #rows ~= math.max(#records - 1, 0) then
        return false, tostring(#rows) .. " rows for " .. tostring(#records) .. " records"
      end
      return true, ""
    end,
  })
end

--- A well-formed table of `rows` lines of two fields drawn from a small
--- alphabet, a defect kind, and where to put it, packed.
local function gen_defect(src: Fuzz.Source): string
  local lines = src:int(1, 8)
  return Fuzz.pack({
    tostring(lines),
    tostring(src:int(1, lines)),
    tostring(src:int(1, 3)),
    (Fuzz.bytes(src, 3):gsub('[",\r\n]', "x")),
  })
end

-- A quote put in an unquoted field, a quote left open and a record of
-- another length are each refused at the line (and column) they were put.
local function fuzz_a_defect_is_refused_at_the_place_it_was_put(): Fuzz.Target
  return Fuzz.target({
    name = "csv malformed",
    gen = gen_defect,
    requires = { "stray", "unclosed", "ragged" },
    shares = { stray = 0.15, unclosed = 0.15, ragged = 0.15 },
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local lines = math.tointeger(tonumber(fields[1])) or 1
      local where = math.tointeger(tonumber(fields[2])) or 1
      local kind = math.tointeger(tonumber(fields[3])) or 1
      local filler = fields[4] or ""
      local out: mut {string} = {}
      for line = 1, lines do
        local text = "k" .. tostring(line) .. "," .. filler .. "v"
        if line == where then
          if kind == 1 then
            text = "k" .. tostring(line) .. "," .. filler .. 'v"w'
          elseif kind == 2 then
            text = "k" .. tostring(line) .. ',"' .. filler .. "v"
          else
            text = "k" .. tostring(line) .. "," .. filler .. "v,extra"
          end
        end
        out[line] = text
      end
      local text = table.concat(out, "\n") .. "\n"
      if kind == 3 then
        Fuzz.label("ragged")
        local rows, why = rows_of("h1,h2\n" .. text)
        local expected = "csv: the record has 3 fields, the header 2 at line " .. tostring((where + 1)) .. ", column 1"
        if rows ~= nil or why ~= expected then
          return false, "rows said " .. tostring(why) .. ", not " .. expected
        end
        local records, _ = Csv.decode("h1,h2\n" .. text)
        if records == nil or #records ~= lines + 1 then
          return false, "decode refused a ragged table"
        end
        return true, ""
      end
      local column = #("k" .. tostring(where) .. "," .. filler .. "v") - (if kind == 1 then 0 else #filler + 1 end)
      local expected: string
      if kind == 1 then
        Fuzz.label("stray")
        expected = "csv: a quote inside an unquoted field at line " .. tostring(where) .. ", column " .. tostring((column + 1))
      else
        Fuzz.label("unclosed")
        expected = "csv: unclosed quote opened at line " .. tostring(where) .. ", column " .. tostring((#("k" .. tostring(where)) + 2))
      end
      local records, why = Csv.decode(text)
      if records ~= nil or tostring(why) ~= expected then
        return false, "decode said " .. tostring(why) .. ", not " .. expected
      end
      return true, ""
    end,
  })
end

--- One-column records, as packed strings: each field empty or drawn.
local function gen_column(src: Fuzz.Source): string
  local parts: mut {string} = {}
  while Fuzz.more(src, #parts, 8) do
    parts[#parts + 1] = if src:int(0, 2) == 0 then "" else field(src) end
  end
  return Fuzz.pack(parts)
end

-- A one-column file the writer wrote gives back exactly the records after
-- the header, in order, an empty one included, `""` keeping a last one.
local function fuzz_a_one_column_file_reads_back_its_rows(): Fuzz.Target
  return Fuzz.target({
    name = "csv one column",
    gen = gen_column,
    requires = { "empty row", "last empty", "rows", "no rows" },
    shares = { ["empty row"] = 0.2, ["last empty"] = 0.05 },
    check = function(input: string): boolean, string
      local values = Fuzz.unpack(input)
      local records: mut {{string}} = { { "h" } }
      for _, value in ipairs(values) do
        records[#records + 1] = { value }
      end
      local text = encode(records, ",")
      local rows, why = rows_of(text)
      if rows == nil then return false, "rows refused its own text: " .. why end
      if #rows ~= #values then
        return false, tostring(#rows) .. " rows for " .. tostring(#values) .. " in " .. text
      end
      for index, value in ipairs(values) do
        if Array.at(rows, index).h ~= value then -- checked: map_field
          return false, "row " .. tostring(index) .. " differs in " .. text
        end
        if value == "" then Fuzz.label("empty row") end
      end
      if #values == 0 then Fuzz.label("no rows") else Fuzz.label("rows") end
      if values[#values] == "" then Fuzz.label("last empty") end
      return true, ""
    end,
  })
end

--- Raw one-column lines, each blank or `x`, packed after the header.
local function gen_lines(src: Fuzz.Source): string
  local parts: mut {string} = {}
  while Fuzz.more(src, #parts, 12) do
    parts[#parts + 1] = if src:int(0, 1) == 0 then "" else "x" end
  end
  return Fuzz.pack(parts)
end

-- Interior and trailing blank lines: the rows are the lines up to the last
-- nonblank one, blanks among them empty; a two-column header skips them.
local function fuzz_blank_lines_count_by_the_headers_width(): Fuzz.Target
  return Fuzz.target({
    name = "csv blank lines",
    gen = gen_lines,
    requires = { "interior", "trailing", "wide" },
    shares = { interior = 0.2, trailing = 0.2 },
    check = function(input: string): boolean, string
      local lines = Fuzz.unpack(input)
      local last = 0
      local blanks = 0
      for index, line in ipairs(lines) do
        if line ~= "" then last = index else blanks = blanks + 1 end
      end
      local text = "h\n" .. table.concat(lines, "\n") .. (if #lines > 0 then "\n" else "" end)
      local rows = rows_of(text)
      if rows == nil or #rows ~= last then
        return false, "one column: " .. (if rows ~= nil then tostring(#rows) else "refused" end) .. " rows, not " .. tostring(last)
      end
      if last > 0 and blanks - (#lines - last) > 0 then Fuzz.label("interior") end
      if #lines > last then Fuzz.label("trailing") end
      local wide: mut {string} = {}
      for index, line in ipairs(lines) do
        wide[index] = if line == "" then "" else "x,y" end
      end
      local two = rows_of("h,g\n" .. table.concat(wide, "\n") .. (if #lines > 0 then "\n" else "" end))
      if two == nil or #two ~= #lines - blanks then
        return false, "two columns did not skip the blanks"
      end
      Fuzz.label("wide")
      return true, ""
    end,
  })
end

--- A table as packed strings: the delimiter, `b` or `-` for a byte order
--- mark or none, then per record `r` and what ends it (`n` LF, `c` CRLF,
--- `b` LF and a blank line), and `f<text>` per field. The first record
--- with a field is the header; the check fits each after it to its width.
local function gen_located(src: Fuzz.Source): string
  local parts: mut {string} = { Fuzz.pick(src, DELIMITERS), if src:int(0, 3) == 0 then "b" else "-" end }
  local records = 0
  while Fuzz.more(src, records, 6) do
    records = records + 1
    parts[#parts + 1] = "r" .. Fuzz.pick(src, { "n", "c", "b" })
    local count = 0
    while Fuzz.more(src, count, 4) do
      count = count + 1
      parts[#parts + 1] = "f" .. field(src)
    end
  end
  return Fuzz.pack(parts)
end

-- Each row's line is the one its record was written to begin on, counting
-- the line breaks quoted in the fields before it, CRLF and blank lines
-- alike; so the lines rise, and each holds the start of its first field.
local function fuzz_each_row_is_at_the_line_its_record_was_written_on(): Fuzz.Target
  return Fuzz.target({
    name = "csv lines",
    gen = gen_located,
    requires = { "rows", "quoted break", "blank", "crlf" },
    shares = { rows = 0.2, ["quoted break"] = 0.03 },
    check = function(input: string): boolean, string
      local parts = Fuzz.unpack(input)
      local delimiter = parts[1] or ","
      local out: mut {string} = { if parts[2] == "b" then BOM else "" end }
      local width = 0
      local written: mut {string} = {}
      local expected: mut {integer} = {}
      local line = 1
      local index = 3
      while index <= #parts do
        local ending = Array.at(parts, index):sub(2)
        local fields: mut {string} = {}
        index = index + 1
        while index <= #parts and Array.at(parts, index):sub(1, 1) == "f" do
          fields[#fields + 1] = Array.at(parts, index):sub(2)
          index = index + 1
        end
        if #fields > 0 then
          if width == 0 then width = #fields end
          local texts: mut {string} = {}
          local options: Csv.FieldOptions = { delimiter = delimiter, quote_empty = width == 1 }
          for at = 1, width do
            texts[at] = Csv.encode_field(fields[at] or "", options)
          end
          local record = table.concat(texts, delimiter)
          if #out > 1 then
            expected[#expected + 1] = line
            written[#written + 1] = Array.at(texts, 1)
          end
          -- A blank line in a one-column file is a row, not a gap.
          local blank = ending == "b" and width > 1
          out[#out + 1] = record .. (if ending == "c" then "\r\n" else "\n" end) .. (if blank then "\n" else "" end)
          local _, breaks = record:gsub("\n", "")
          if breaks > 0 and #out > 2 then Fuzz.label("quoted break") end
          if blank then Fuzz.label("blank") end
          if ending == "c" then Fuzz.label("crlf") end
          line = line + 1 + breaks + (if blank then 1 else 0 end)
        end
      end
      local text = table.concat(out)
      local made, why = Csv.table(text, { delimiter = delimiter })
      if made == nil then return false, "table refused its own text: " .. tostring(why) end
      if #made.lines ~= #made.rows or #made.rows ~= #expected then
        return false, tostring(#made.lines) .. " lines, " .. tostring(#made.rows) .. " rows, " .. tostring(#expected) .. " written"
      end
      local starts: mut {integer} = { #Array.at(out, 1) + 1 }
      for at in text:gmatch("\n()") do
        starts[#starts + 1] = at
      end
      local previous: integer? = nil
      for number, began in ipairs(made.lines) do
        if began ~= expected[number] then
          return false, "row " .. tostring(number) .. " at line " .. tostring(began) .. ", written at " .. tostring(Array.at(expected, number))
        end
        if previous ~= nil and began <= previous then return false, "lines do not rise" end
        previous = began
        -- `written` and `expected` grow together, and `#made.rows == #expected`.
        local first = Array.at(written, number)
        local start = Array.at(starts, began)
        if text:sub(start, start + #first - 1) ~= first then
          return false, "line " .. tostring(began) .. " does not begin with row " .. tostring(number) .. "'s first field"
        end
      end
      if #expected > 0 then Fuzz.label("rows") end
      return true, ""
    end,
  })
end

--- Text for [`CsvFile.load`], read as text or from a file, with one of the
--- delimiters: some padded so
--- what follows lands where a file is read past the core's window of
--- 64 KiB (core/csv.c).
local function gen_load(src: Fuzz.Source): string
  local fields = Fuzz.unpack(gen_text(src))
  -- [`gen_text`] packs a delimiter, then the text.
  local text = Array.at(fields, 2)
  if src:int(0, 3) == 0 then
    text = "a\n" .. string.rep("b", src:int(65520, 65534)) .. "\n" .. text
  end
  return Fuzz.pack({ if src:int(0, 1) == 0 then "text" else "path" end, text, Array.at(fields, 1) })
end

--- What [`CsvFile.load`] copies with `raw` is what [`Csv.table`] reads, row for
--- row and cell for cell, and it refuses what `table` refuses, for the same
--- reason. Text holding a NUL, which SQL text cannot, it refuses.
local function fuzz_load_reads_what_table_reads(tmp: string): Fuzz.Target
  local Sqlite = require("cosmic.sqlite")
  local Fs = require("cosmic.fs")
  local db = assert(Sqlite.memory())
  local path = tmp .. "/load.csv"
  return Fuzz.target({
    name = "csv load agrees with table",
    gen = gen_load,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      -- [`gen_load`] packs the way, the text and the delimiter; an input kept
      -- before inputs held a delimiter has the first two.
      local how, text = Array.at(fields, 1), Array.at(fields, 2)
      -- An input kept before inputs held a delimiter reads with a comma.
      local delimiter = fields[3] or ","
      local source: CsvFile.Source = { raw = true, delimiter = delimiter }
      if how == "text" then
        source.text = text
      else
        assert(Fs.write(path, text))
        source.path = path
      end
      local made, refused = Csv.table(text, { delimiter = delimiter })
      local loaded, why = CsvFile.load(db, "loaded", source)
      local copied = loaded and loaded.count
      local cells: Sqlite.Rows = {}
      if copied ~= nil then
        cells = assert(db:rows("SELECT * FROM loaded ORDER BY rowid"))
      end
      local _, _ = db:exec("DROP TABLE IF EXISTS loaded")
      local temps = assert(db:rows("SELECT count(*) FROM sqlite_temp_schema"))
      if Array.at(temps, 1):integer(1) ~= 0 then return false, "load left its csv table behind" end
      if text:find("\0", 1, true) ~= nil then
        Fuzz.label("a NUL")
        if copied ~= nil then
          return false, string.format("load read %q, which holds a NUL", text)
        end
        return true, ""
      end
      if made == nil or #made.columns == 0 then
        Fuzz.label("refused")
        if copied ~= nil then
          return false, string.format("load read %q, which table refuses: %s", text, refused)
        end
        if made == nil and tostring(why):gsub("^.*csv: ", "") ~= tostring(refused):gsub("^csv: ", "") then
          return false, string.format("load refused %q for %s, table for %s", text, why, refused)
        end
        return true, ""
      end
      if copied == nil then
        return false, string.format("load refused %q, which table reads: %s", text, why)
      end
      Fuzz.label("read")
      if copied ~= #made.rows then
        return false, string.format("load copied %d rows of %q, table read %d", copied, text, #made.rows)
      end
      for number, row in ipairs(made.rows) do
        for index, column in ipairs(made.columns) do
          if Array.at(cells, number):text(index) ~= row[column] then
            return false, string.format("load read row %d column %d of %q as %q, table as %q",
              number, index, text, tostring(Array.at(cells, number):text(index)), row[column])
          end
        end
      end
      if how == "path" then Fuzz.label("from a file") end
      if delimiter ~= "," then Fuzz.label("another delimiter") end
      return true, ""
    end,
    requires = { "read", "refused", "a NUL", "from a file", "another delimiter" },
  })
end
