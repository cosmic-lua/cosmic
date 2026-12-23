--- What [`CsvFile.load`] copies: CSV, from text or a file, into a table through
--- the `csv` virtual table (core/csv.c), and what that table reads.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Csv = require("cosmic.csv")
local CsvFile = require("cosmic.csv.file")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

--- `sql`'s rows on `handle` as text: each row's cells joined by `|`, the
--- rows by `;`.
local function quoted(handle: Sqlite.Handle, sql: string): string
  local rows = assert(handle:rows(sql))
  local out: mut {string} = {}
  for index, row in ipairs(rows) do
    out[index] = table.concat(row:as_texts(), "|")
  end
  return table.concat(out, ";")
end

local function test_load_types_cells_as_cosmic_sql_does()
  local db = assert(Sqlite.memory())
  local loaded = assert(CsvFile.load(db, "t",
    { text = "id,n,x\n1,007,\n-0,1e999,2.5\n12345678901234567890,-3,\"a, \"\"b\"\"\"\n" }))
  assert(loaded.count == 3, tostring(loaded.count))
  local got = quoted(db, "SELECT quote(id), quote(n), quote(x) FROM t ORDER BY rowid")
  assert(got == "1|'007'|NULL;0|'1e999'|2.5;1.2345678901234567e+19|-3|'a, \"b\"'", got)
  assert(quoted(db, "SELECT count(*) FROM t WHERE id > 0") == "2")
  assert(db:close())
end

local function test_load_keeps_text_as_written_when_raw()
  local db = assert(Sqlite.memory())
  assert(assert(CsvFile.load(db, "t", { text = "a,b\n1,\n", raw = true })).count == 1)
  local got = quoted(db, "SELECT quote(a), quote(b) FROM t")
  assert(got == "'1'|''", got)
  assert(db:close())
end

--- A `csv` table's first row is the header, its rowids are lines, and a blank line is a row only under one column.
local function test_a_csv_tables_rowids_are_the_texts_lines()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE VIRTUAL TABLE temp.c USING csv(data='\n\na,b\n1,\"x\ny\"\n\n2,\n\n')"))
  local got = quoted(db, "SELECT rowid, quote(c0), quote(c1) FROM temp.c")
  assert(got == "3|'a'|'b';4|'1'|'x\ny';7|'2'|''", got)
  assert(db:exec("CREATE VIRTUAL TABLE temp.d USING csv(data='a\n1\n\n\r\n2\n\n')"))
  got = quoted(db, "SELECT rowid, quote(c0) FROM temp.d")
  assert(got == "1|'a';2|'1';3|'';4|'';5|'2'", got)
  assert(db:close())
end

--- What `load` refuses it refuses as `table` does, in the same words, from text and from a file.
local function test_load_refuses_in_tables_words(tmp: string)
  local db = assert(Sqlite.memory())
  local path = tmp .. "/bad.csv"
  for _, text in ipairs({ "a,b\n1\n", "a,b\n1,2\n3,4,5\n", 'a\n"x', 'a,b\n1,"x"y\n', 'a,b\n\n1,x"y\n', 'a"\n' }) do
    local _, expected = Csv.table(text)
    local _, from_text = CsvFile.load(db, "t", { text = text })
    assert(tostring(from_text) == tostring(expected), tostring(from_text))
    assert(Fs.write(path, text))
    local _, from_path = CsvFile.load(db, "t", { path = path })
    assert(tostring(from_path):find(tostring(expected), 1, true), tostring(from_path))
  end
  assert(db:close())
end

--- A file is read through a window of 64 KiB, which a record longer than it grows. A record, a quote and a line end
--- that straddle its end read as they do elsewhere.
local function test_load_reads_records_across_its_window(tmp: string)
  local db = assert(Sqlite.memory())
  local path = tmp .. "/long.csv"
  for _, size in ipairs({ 65525, 65526, 65527, 65528, 65529, 65530, 65531, 65532, 65533, 300000 }) do
    local text = "\xEF\xBB\xBFh\n" .. ("b"):rep(size) .. '\r\n\r\n"x""y\n"\r\n' .. ("z"):rep(70000) .. "\n\n"
    assert(Fs.write(path, text))
    local made = assert(Csv.table(text))
    assert(assert(CsvFile.load(db, "t", { path = path, raw = true })).count == #made.rows and #made.rows == 4)
    local rows = assert(db:rows("SELECT h FROM t ORDER BY rowid"))
    for index, row in ipairs(rows) do
      assert(row:text(1) == Array.at(made.rows, index)["h"], "row " .. tostring(index) .. " at size " .. tostring(size))
    end
    assert(db:exec("DROP TABLE t"))
  end
  assert(db:close())
end

--- Two cursors on one table read apart.
local function test_a_csv_table_joins_itself()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE VIRTUAL TABLE temp.c USING csv(data='a\n1\n2\n')"))
  assert(quoted(db, "SELECT count(*), group_concat(x.c0 || y.c0, ' ') FROM temp.c x, temp.c y") ==
      "9|aa a1 a2 1a 11 12 2a 21 22")
  assert(db:close())
end

local function test_a_csv_table_refuses_what_it_is_not_given(tmp: string)
  local db = assert(Sqlite.memory())
  local cases: {{string}} = {
    { "", "give filename= or data=" },
    { "data='a', filename='b'", "give filename= or data=" },
    { "data='a', data='b'", "given twice" },
    { "held=a", "no text is held as 'a'" },
    { "held=" .. ("a"):rep(60), "no text is held as 'a" },
    { "data='a', held=a", "'held=a' is given twice" },
    { "data='a', header=yes", "'header=yes' is not filename=, data= or delimiter=" },
    { "data='a', delimiter='ab'", "the delimiter is one byte" },
    { "data='a', delimiter=''", "the delimiter is one byte" },
    { "data='a', delimiter='\"'", "the delimiter is one byte" },
    { "data='a' b", "data= takes one quoted value" },
    { "data=''", "holds no header" },
    { "filename='" .. tmp .. "'", "cannot read the file" },
    { "data='" .. (","):rep(2000) .. "'", "the header has 2001 fields, and a table at most 2000 columns" },
  }
  for _, case in ipairs(cases) do
    local ok, why = db:exec("CREATE VIRTUAL TABLE temp.x USING csv(" .. Array.at(case, 1) .. ")")
    assert(not ok and tostring(why):find(Array.at(case, 2), 1, true) ~= nil, tostring(why))
  end
  assert(db:exec("CREATE VIRTUAL TABLE temp.w USING csv(\n  data\t=\n'a'\n,\n  delimiter\n=\n|\n)"))
  assert(quoted(db, "SELECT c0 FROM temp.w") == "a")
  assert(db:exec("CREATE VIRTUAL TABLE temp.x USING csv( data = \"\"\"a'\"\"|c\" , delimiter = |)"), "spaces, and quotes of either kind")
  assert(quoted(db, "SELECT c0, c1 FROM temp.x") == "a'|c")
  assert(db:close())
end

--- `load` has the connection hold its text, which a table made anew finds: here because another connection changed the
--- file's schema, which has SQLite read the temp schema again too.
local function test_a_csv_table_made_anew_reads_its_held_text(tmp: string)
  local path = tmp .. "/held.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db.connection:csv_text("t", "a,b\n1,2\n"))
  assert(db:exec("CREATE VIRTUAL TABLE temp.x USING csv(held=t)"))
  local other = assert(Sqlite.open(path, { writable = true }))
  assert(other:exec("CREATE TABLE more (a)"))
  assert(quoted(db, "SELECT count(*) FROM main.more") == "0")
  assert(quoted(db, "SELECT c0, c1 FROM temp.x") == "a|b;1|2")
  assert(db.connection:csv_text("t"))
  assert(quoted(db, "SELECT c0, c1 FROM temp.x") == "a|b;1|2")
  local ok, why = db:exec("CREATE VIRTUAL TABLE temp.y USING csv(held=t)")
  assert(not ok and tostring(why):find("no text is held as 't'", 1, true) ~= nil, tostring(why))
  Test.raises(function() local _ = db.connection:csv_text("t", "a\0") end, "no NUL")
  assert(db.connection:csv_text(("t"):rep(52), "a"))
  Test.raises(function() local _ = db.connection:csv_text(("t"):rep(53), "a") end, "at most 52 bytes")
  assert(other:close())
  assert(db:close())
end

--- A text loads whatever length of SQL the handle takes, and the handle holds none once a load has ended, well or not.
local function test_load_lets_go_of_its_text()
  local db = assert(Sqlite.memory())
  local _ = db:limit("sql_length", 2000)
  local text = "a,b\n" .. ("1,2\n"):rep(2000)
  assert(assert(CsvFile.load(db, "t", { text = text })).count == 2000)
  assert(CsvFile.load(db, "u", { text = text .. "3\n" }) == nil)
  -- Each test runs in a process of its own, so its loads are the first.
  for n = 1, 100 do
    local held = "cosmic_csv_load_" .. tostring(n)
    local ok, why = db:exec("CREATE VIRTUAL TABLE temp.x USING csv(held=" .. held .. ")")
    assert(not ok and tostring(why):find("no text is held as '" .. held .. "'", 1, true) ~= nil, tostring(why))
  end
  assert(db:close())
end

--- Blank lines, a long field and a record of many fields are read within one step of a statement, which still stops at
--- the handle's time limit, from a file and from text, and where the step is the table's making.
local function test_a_long_step_stops_at_the_time_limit(tmp: string)
  local db = assert(Sqlite.memory())
  local path = tmp .. "/long.csv"
  for _, rest in ipairs({ ("\n"):rep(20000000), '"' .. ("x"):rep(60000000) }) do
    assert(Fs.write(path, "a,b\n" .. rest))
    db:time_limit(nil)
    assert(db:exec("CREATE VIRTUAL TABLE temp.x USING csv(filename='" .. path .. "')"))
    db:time_limit(Clock.ms(1))
    local rows, why = db:rows("SELECT count(*) FROM temp.x WHERE c0 IS NULL")
    assert(rows == nil and tostring(why):find("ran past its time limit", 1, true) ~= nil, tostring(why))
    db:time_limit(nil)
    assert(db:exec("DROP TABLE temp.x"))
  end
  db:time_limit(Clock.ms(1))
  local ok, why = db:exec("CREATE VIRTUAL TABLE temp.x USING csv(data='" .. (","):rep(10000000) .. "')")
  assert(not ok and tostring(why):find("ran past its time limit", 1, true) ~= nil, tostring(why))
  db:time_limit(nil)
  assert(quoted(db, "SELECT count(*) FROM sqlite_temp_schema") == "0")
  assert(db:close())
end

--- A header as wide as SQLite's tables may be is loaded.
local function test_load_takes_the_widest_header()
  local db = assert(Sqlite.memory())
  local line = ("1,"):rep(1999) .. "1\n"
  assert(assert(CsvFile.load(db, "t", { text = line .. line })).count == 1)
  assert(db:close())
end

local function test_load_names_columns_as_csv_table_does()
  local db = assert(Sqlite.memory())
  assert(assert(CsvFile.load(db, "t", { text = "\xEF\xBB\xBFa,A,,rowid\n1,2,3,4\n" })).count == 1)
  local got = quoted(db, "SELECT group_concat(name, ',') FROM pragma_table_info('t')")
  assert(got == "a,A_2,_,rowid_2", got)
  assert(db:close())
end

local function test_load_reads_a_file(tmp: string)
  local path = tmp .. "/rows.csv"
  assert(Fs.write(path, "id,city\n1,\"Lagos, Nigeria\"\n2,Paris\n"))
  local db = assert(Sqlite.memory())
  assert(assert(CsvFile.load(db, "rows", { path = path })).count == 2)
  assert(quoted(db, "SELECT city FROM rows WHERE id = 1") == "Lagos, Nigeria")
  assert(db:close())
end

--- A failed load returns why and leaves neither the table nor the `csv`
--- table behind.
local function test_load_failures_leave_nothing(tmp: string)
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE taken (a)"))
  local record Case
    table: string
    source: CsvFile.Source
    why: string
  end
  local cases: {Case} = {
    { table = "taken", source = { text = "a\n1\n" }, why = "already exists" },
    { table = "fresh", source = { text = "" }, why = "holds no header" },
    { table = "fresh", source = { text = "a\0b\n" }, why = "holds a NUL byte at byte 2" },
    { table = "fresh", source = { path = tmp .. "/absent.csv" }, why = "cannot open" },
  }
  for _, case in ipairs(cases) do
    local copied, why = CsvFile.load(db, case.table, case.source)
    assert(copied == nil and tostring(why):find(case.why, 1, true) ~= nil, why)
  end
  assert(quoted(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'fresh'") == "0")
  assert(quoted(db, "SELECT count(*) FROM sqlite_temp_schema") == "0")
  Test.raises(function() local _, _ = CsvFile.load(db, "t", {}) end, "one of them")
  assert(db:close())
end

--- A `csv` table may not be made in a database file's schema, where
--- the file would choose what it reads.
local function test_a_csv_table_is_only_made_in_temp()
  local db = assert(Sqlite.memory())
  local ok, why = db:exec("CREATE VIRTUAL TABLE main.x USING csv(data='a,b')")
  assert(not ok and tostring(why):find("must be in the temp schema", 1, true) ~= nil, why)
  assert(db:exec("CREATE VIRTUAL TABLE temp.x USING csv(data='a,b')"))
  assert(db:close())
end

--- A `csv` table fails a query on what the reader refuses, rather than
--- reading the rest of the text into other fields.
local function test_a_csv_table_refuses_a_malformed_record()
  local db = assert(Sqlite.memory())
  assert(db:exec([[CREATE VIRTUAL TABLE temp.x USING csv(data='a,b
"q"z,1
')]]))
  local rows, why = db:rows("SELECT * FROM temp.x")
  assert(rows == nil and tostring(why):find("at line 2, column 4", 1, true) ~= nil, why)
  assert(db:close())
end

--- A temp table of the same name does not catch the rows.
local function test_load_writes_the_main_schema()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TEMP TABLE t (x, y)"))
  assert(assert(CsvFile.load(db, "t", { text = "a,b\n1,2\n" })).count == 1)
  assert(quoted(db, "SELECT count(*) FROM temp.t") == "0")
  assert(quoted(db, "SELECT a, b FROM main.t") == "1|2")
  assert(db:close())
end

--- A fault inside a record is reported as itself, not as what the reader
--- would make of the rest of the record.
local function test_a_quote_fault_mid_record_is_named()
  local db = assert(Sqlite.memory())
  local copied, why = CsvFile.load(db, "t", { text = 'a,b,c\n1,"x"y,2\n' })
  assert(copied == nil and tostring(why):find("after a closing quote, expected the delimiter or the end of the line at line 2, column 6", 1, true) ~= nil, why)
  assert(db:close())
end

--- A number too small for a real is 0.0, and -0.0 is 0.0, as `cosmic
--- sql` reads them; one too large stays text. `atan2` tells -0.0 from 0.0.
local function test_load_types_underflow_and_negative_zero_as_sql_does()
  local db = assert(Sqlite.memory())
  assert(assert(CsvFile.load(db, "t", { text = "a,b,c\n1e-400,-0.0,1e400\n" })).count == 1)
  local got = quoted(db, "SELECT typeof(a), a, atan2(b, -1) > 0, typeof(c) FROM t")
  assert(got == "real|0.0|1|text", got)
  assert(db:close())
end

--- Another delimiter reads as `table` reads it, and a reserved name is
--- renamed while the keys stay the header's.
local function test_load_takes_a_delimiter_and_reserved_names()
  local db = assert(Sqlite.memory())
  local loaded = assert(CsvFile.load(db, "t", { text = "a\t_json\tc,d\n1\t\"x\ty\"\t2,3\n", delimiter = "\t",
    reserved = { "_json" } }))
  assert(loaded.count == 1)
  assert(table.concat(loaded.keys, " ") == "a _json c,d", table.concat(loaded.keys, " "))
  assert(table.concat(loaded.columns, " ") == "a _json_2 c,d", table.concat(loaded.columns, " "))
  assert(quoted(db, "SELECT a, _json_2, \"c,d\" FROM t") == "1|x\ty|2,3")
  assert(assert(CsvFile.load(db, "q", { text = "a'b\n1'2\n", delimiter = "'" })).count == 1)
  assert(quoted(db, "SELECT a + b FROM q") == "3")
  Test.raises(function() local _, _ = CsvFile.load(db, "z", { text = "a\n", delimiter = "\0" }) end, "NUL")
  assert(db:close())
end

--- A delimiter of 0x80 or above, which C may hold as a negative char, is
--- read as `table` reads it, a byte of the byte order mark too.
local function test_load_reads_a_high_byte_delimiter()
  local db = assert(Sqlite.memory())
  for index, delimiter in ipairs({ "\xa7", "\xff", "\x80", "\xEF", "\xBB", "\xBF" }) do
    local text = "x" .. delimiter .. "y\n1" .. delimiter .. '"2' .. delimiter .. '3"\n'
    local made = assert(Csv.table(text, { delimiter = delimiter }))
    local loaded = assert(CsvFile.load(db, "t" .. tostring(index), { text = text, delimiter = delimiter, raw = true }))
    assert(table.concat(loaded.columns, ",") == table.concat(made.columns, ","), table.concat(loaded.columns, ","))
    assert(quoted(db, "SELECT x, y FROM t" .. tostring(index)) == "1|2" .. delimiter .. "3")
  end
  assert(db:close())
end
