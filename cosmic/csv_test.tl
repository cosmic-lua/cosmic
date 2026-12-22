local Array = require("cosmic.array")
local Csv = require("cosmic.csv")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")

--- Records as text, to compare: fields joined by `|`, records by `;`.
local function show(records: {{string}}): string
  local out: mut {string} = {}
  for index, record in ipairs(records) do
    out[index] = table.concat(record, "|")
  end
  return table.concat(out, ";")
end

--- The rows [`Csv.table`] reads, or nil and why.
local function rows_of(text: string, opts?: Csv.Options): {{string:string}}?, string
  local made, why = Csv.table(text, opts)
  if made == nil then
    return nil, tostring(why)
  end
  return made.rows, ""
end

local function parsed(text: string, opts?: Csv.Options): string
  local records, why = Csv.decode(text, opts)
  assert(records ~= nil, why)
  return show(records)
end

local function refused(text: string, opts?: Csv.Options): string
  local records, why = Csv.decode(text, opts)
  assert(records == nil, "parsed as " .. show(records or {}))
  return tostring(why)
end

local function test_plain_records_with_lf_crlf_and_no_final_newline()
  assert(parsed("a,b\n1,2\n") == "a|b;1|2")
  assert(parsed("a,b\r\n1,2\r\n") == "a|b;1|2")
  assert(parsed("a,b\n1,2") == "a|b;1|2")
  assert(parsed("a,b\r\n1,2") == "a|b;1|2")
  assert(parsed("a\r\n\r\nb") == "a;b", "a blank line is no record")
  assert(#assert(Csv.decode("")) == 0 and #assert(Csv.decode("\n\r\n\n")) == 0)
end

local function test_quotes_escape_and_hold_commas_and_line_breaks()
  local records = assert(Csv.decode('"a,b","say ""hi""","line\none\r\ntwo",plain\n"",x\n'))
  assert(Array.at(Array.at(records, 1), 1) == "a,b" and Array.at(Array.at(records, 1), 2) == 'say "hi"' and Array.at(Array.at(records, 1), 3) == "line\none\r\ntwo")
  assert(Array.at(Array.at(records, 1), 4) == "plain" and Array.at(Array.at(records, 2), 1) == "" and Array.at(Array.at(records, 2), 2) == "x")
  assert(parsed('"""",""""""\n') == '"|""')
  assert(parsed('"a"\r\n"b"') == "a;b")
end

local function test_empty_fields_and_a_trailing_delimiter()
  assert(parsed("a,,c\n") == "a||c")
  assert(parsed("a,b,\n") == "a|b|")
  assert(parsed("a,b,") == "a|b|")
  assert(parsed(",\n") == "|")
  assert(#Array.at(assert(Csv.decode("a,b,\n")), 1) == 3)
  assert(parsed('a,""\n') == "a|")
end

local function test_a_byte_order_mark_is_dropped_only_at_the_start()
  assert(parsed("\xEF\xBB\xBFid,b\n1,2\n") == "id|b;1|2")
  assert(parsed('\xEF\xBB\xBF"id",b\n') == "id|b")
  assert(parsed("a\n\xEF\xBB\xBFb\n") == "a;\xEF\xBB\xBFb")
end

local function test_delimiters_tab_and_semicolon()
  assert(parsed("a\tb,c\n1\t2\n", { delimiter = "\t" }) == "a|b,c;1|2")
  assert(parsed('a;"b;c";d\n', { delimiter = ";" }) == "a|b;c|d")
  assert(parsed("a,b\n", { delimiter = ";" }) == "a,b")
  assert(parsed("a|b\n", { delimiter = "|" }) == "a|b" and #Array.at(assert(Csv.decode("a|b\n", { delimiter = "|" })), 1) == 2)
  assert(parsed("a.b\n", { delimiter = "." }) == "a|b")
  assert(parsed("a1b\n", { delimiter = "1" }) == "a|b")
  -- Not a tail call, which would leave no frame here to name.
  local readers: {function(text: string, opts: Csv.Options): any} = {
    function(text: string, opts: Csv.Options): any
      local records, _ = Csv.decode(text, opts)
      return records -- checked: any_use
    end,
    function(text: string, opts: Csv.Options): any
      local made, _ = Csv.table(text, opts)
      return made -- checked: any_use
    end,
  }
  for _, bad in ipairs({ "", ",,", '"', "\n", "\r" }) do
    for _, read in ipairs(readers) do
      local ok, message = pcall(read, "a", { delimiter = bad })
      assert(not ok and tostring(message):find("csv: the delimiter", 1, true) ~= nil, tostring(message))
      assert(tostring(message):find("csv_test", 1, true), "named where it was called: " .. tostring(message))
    end
  end
end

local function test_a_lone_carriage_return_is_data()
  assert(parsed("a\rb,c\n") == "a\rb|c")
end

local function test_an_unclosed_quote_names_where_it_opened()
  assert(refused('a,"b') == "csv: unclosed quote opened at line 1, column 3")
  assert(refused('a,b\n1,2\n"never closed,x\n3\n') == "csv: unclosed quote opened at line 3, column 1")
  assert(refused('"a\nb\nc",d\ne,"f\n') == "csv: unclosed quote opened at line 4, column 3")
  assert(refused('"a""') == "csv: unclosed quote opened at line 1, column 1")
end

local function test_a_stray_quote_is_refused_with_its_place()
  assert(refused('a,b"c\n') == "csv: a quote inside an unquoted field at line 1, column 4")
  assert(refused('a\nb\nxy"z') == "csv: a quote inside an unquoted field at line 3, column 3")
  assert(refused('"x\ny"\nab"') == "csv: a quote inside an unquoted field at line 3, column 3")
  assert(refused('"a"b\n'):find("after a closing quote, expected the delimiter or the end of the line at line 1, column 4", 1, true))
  assert(refused('"a"\rb\n'):find("line 1, column 4", 1, true))
  assert(refused('1,2\n"a" ,b\n'):find("line 2, column 4", 1, true))
end

local function test_rows_key_each_record_by_the_header()
  local rows = assert(rows_of("id,name\r\n1,Ann\r\n2,\"B, b\"\r\n"))
  assert(#rows == 2 and rows[1].id == "1" and rows[1].name == "Ann" and rows[2].name == "B, b") -- checked: map_field*3
  assert(#assert(rows_of("id,name\n")) == 0 and #assert(rows_of("")) == 0)
  local tabs = assert(rows_of("a\tb\n1\t2\n", { delimiter = "\t" }))
  assert(Array.at(tabs, 1).b == "2") -- checked: map_field
end

local function test_a_ragged_record_is_refused_strictly_naming_its_line()
  local none, why = rows_of("a,b\n1,2\n3\n")
  assert(none == nil and why == "csv: the record has 1 field, the header 2 at line 3, column 1", why)
  none, why = rows_of("a,b\n1,2,3\n")
  assert(none == nil and why == "csv: the record has 3 fields, the header 2 at line 2, column 1", why)
  -- The line is where the record began, after a quoted line break.
  none, why = rows_of('a,b\n"x\ny",1\n\n7\n')
  assert(none == nil and why == "csv: the record has 1 field, the header 2 at line 5, column 1", why)
  -- A trailing delimiter is a field, so it must be in the header too.
  none, why = rows_of("a,b\n1,2,\n")
  assert(none == nil, "a trailing delimiter makes a third field")
  assert(rows_of("a,b,\n1,2,\n") ~= nil)
  -- `decode` alone keeps them.
  assert(parsed("a,b\n1\n") == "a|b;1")
  local bad_quote, quote_why = rows_of('a\n"x\n')
  assert(bad_quote == nil and quote_why:find("unclosed quote", 1, true) ~= nil, quote_why)
end

local function lines_of(text: string, opts?: Csv.Options): string
  local made = assert(Csv.table(text, opts))
  assert(#made.lines == #made.rows, tostring(#made.lines) .. " lines for " .. tostring(#made.rows) .. " rows")
  local out: mut {string} = {}
  for index, line in ipairs(made.lines) do
    out[index] = tostring(line)
  end
  return table.concat(out, ",")
end

local function test_each_row_carries_the_line_its_record_began_on()
  assert(lines_of("a,b\n1,2\n3,4\n") == "2,3")
  assert(lines_of("a,b\r\n1,2\r\n3,4") == "2,3")
  -- A quoted line break, LF or CRLF, pushes every later record down.
  assert(lines_of('a,b\n1,"x\ny"\n3,4\n') == "2,4")
  assert(lines_of('a,b\r\n1,"x\r\ny\r\nz"\r\n3,4\r\n') == "2,5")
  -- So does one in the header, and blank lines, skipped, still count.
  assert(lines_of('"a\nA",b\n1,2\n') == "3")
  assert(lines_of("\n\na,b\n\n1,2\n\r\n3,4\n") == "5,7")
  -- A one-column file's interior blank line is a row on its own line.
  assert(lines_of("h\n1\n\n3\n\n") == "2,3,4")
  -- A byte order mark is no line, and a lone CR, data inside a field,
  -- does not end one.
  assert(lines_of("\xEF\xBB\xBFa,b\n1,2\n") == "2")
  assert(lines_of("a,b\n1\r2,3\n4,5\n") == "2,3")
  assert(lines_of("a\tb\n1\t\"\n\"\n3\t4\n", { delimiter = "\t" }) == "2,4")
  assert(lines_of("") == "" and lines_of("a,b\n") == "")
end

--- Records as `line:fields` text, to compare: records joined by `;`.
local function records_text(text: string, opts?: Csv.Options): string
  local rows, why = Csv.records(text, opts)
  assert(rows ~= nil, why)
  local out: mut {string} = {}
  for index, row in ipairs(rows) do
    out[index] = tostring(row.line) .. ":" .. table.concat(row.fields, "|")
  end
  return table.concat(out, ";")
end

local function test_records_answer_each_record_with_its_line()
  assert(records_text("a,b\n1,2\n") == "1:a|b;2:1|2")
  assert(records_text("a,b\r\n1,2\r\n3,4") == "1:a|b;2:1|2;3:3|4")
  -- A quoted line break, LF or CRLF, pushes every later record down.
  assert(records_text('a,b\n1,"x\ny"\n3,4\n') == "1:a|b;2:1|x\ny;4:3|4")
  assert(records_text('a\r\n"x\r\ny"\r\nb\r\n') == "1:a;2:x\r\ny;4:b")
  -- Blank lines are no record but still count as lines.
  assert(records_text("\n\na,b\n\n1,2\n\r\n3,4\n") == "3:a|b;5:1|2;7:3|4")
  -- A ragged record is kept, with its line, where table refuses it.
  assert(records_text("a,b\n1\n2,3,4\n") == "1:a|b;2:1;3:2|3|4")
  assert(rows_of("a,b\n1\n") == nil)
  assert(records_text("") == "" and records_text("\n\n") == "")
  assert(records_text("\xEF\xBB\xBFa\n1\n") == "1:a;2:1")
  assert(records_text("a\tb\n1\t\"\n\"\n", { delimiter = "\t" }) == "1:a|b;2:1|\n")
end

local function test_records_agree_with_decode_and_table_and_refuse_as_decode_does()
  local text = 'h,g\n1,"x\ny"\n\n3,4\n'
  local rows = assert(Csv.records(text))
  local records = assert(Csv.decode(text))
  local made = assert(Csv.table(text))
  assert(#rows == #records)
  for index, row in ipairs(rows) do
    assert(show({ row.fields }) == show({ Array.at(records, index) }))
    if index > 1 then assert(row.line == made.lines[index - 1]) end
  end
  local none, why = Csv.records('a\n"x\n')
  assert(none == nil and tostring(why) == refused('a\n"x\n'), why)
  Test.raises(function() local _, _ = Csv.records("a", { delimiter = "ab" }) end)
end

local function test_headers_are_renamed_deterministically()
  local rows = assert(rows_of("a,a,A,,,a_2,a\n1,2,3,4,5,6,7\n"))
  local row = Array.at(rows, 1)
  -- a, a_2 (from the second a), A_3 (a and a_2 are taken), _, __2, then a_2 is
  -- taken so the sixth `a_2` is `a_2_2`, and the last `a` is a_4.
  assert(row.a == "1" and row.a_2 == "2" and row.A_3 == "3" and row._ == "4" and row.__2 == "5", "renamed") -- checked: map_field*5
  assert(row.a_2_2 == "6" and row.a_4 == "7") -- checked: map_field*2
  local nul = assert(rows_of("x\0y,b\n1,2\n"))
  assert(Array.at(nul, 1)["x\0y"] == nil and Array.at(nul, 1).x_y == "1", "a NUL in a name is _") -- checked: map_field
end

local function test_a_long_quoted_field_keeps_its_line_breaks()
  local size = 2000
  for _, field in ipairs({ ("x"):rep(size), "\n" .. ("x"):rep(size), ("x"):rep(size) .. "\n" }) do
    assert(parsed('a\n"' .. field .. '"\n') == "a;" .. field)
  end
end

--- Each repeat of a name takes up the count where the last left it: the budget is 100 instructions a name, and
--- counting from 2 at each of them would take several million in all.
local function test_repeated_header_names_are_not_counted_from_the_start()
  local count = 2000
  local ok, why = Fuzz.replay({
    name = "repeated header names",
    budget = 100 * count,
    gen = function(_src: Fuzz.Source): string return "" end,
    check = function(name: string): boolean, string
      local header: mut {string} = {}
      for i = 1, count do
        header[i] = if i % 2 == 0 then name else name:upper() end
      end
      local names = Csv.column_names(header)
      return names[count] == name .. "_" .. tostring(count), "the last name is " .. tostring(names[count])
    end,
  }, "a")
  assert(ok, why)
end

local function test_a_large_file_reads_in_full()
  local lines: mut {string} = { "id,name,note" }
  for index = 1, 60000 do
    lines[#lines + 1] = tostring(index) .. ',name ' .. tostring(index) .. ',"note, ""' .. tostring(index) .. '"" \nmore"'
  end
  local text = table.concat(lines, "\r\n") .. "\r\n"
  local rows = assert(rows_of(text))
  assert(#rows == 60000 and Array.at(rows, 60000).id == "60000" and Array.at(rows, 1).note == 'note, "1" \nmore') -- checked: map_field*2
  -- A fault at the end is placed by the line count, quoted breaks included.
  local none, why = rows_of(text .. "9,x")
  assert(none == nil and why == "csv: the record has 2 fields, the header 3 at line 120002, column 1", why)
  local big = '"' .. string.rep("line\n", 200000) .. '"x'
  local _, big_why = Csv.decode(big)
  assert(tostring(big_why) == "csv: after a closing quote, expected the delimiter or the end of the line at line 200001, column 2",
    big_why)
end

local function test_a_one_column_file_reads_an_interior_blank_line_as_an_empty_field()
  local rows = assert(rows_of("a\n1\n\n3\n"))
  assert(#rows == 3 and rows[1].a == "1" and rows[2].a == "" and rows[3].a == "3", tostring(#rows) .. " rows") -- checked: map_field*3
  -- Blank lines at the end are the file's end, however many, LF or CRLF.
  assert(#assert(rows_of("a\n1\n\n3\n\n\n")) == 3)
  assert(#assert(rows_of("a\r\n1\r\n\r\n3\r\n\r\n")) == 3)
  assert(#assert(rows_of("a\n1\n\n\n3")) == 4)
  assert(#assert(rows_of("a\n\n\n")) == 0 and #assert(rows_of("a\n")) == 0)
  -- Blank lines before the header are skipped.
  local lead = assert(rows_of("\n\na\n1\n"))
  assert(#lead == 1 and lead[1].a == "1") -- checked: map_field
  -- decode alone never yields a record of no fields.
  assert(parsed("a\n1\n\n3\n") == "a;1;3")
end

local function test_a_file_of_two_columns_skips_blank_lines()
  local rows = assert(rows_of("a,b\n1,2\n\n3,4\n\n\n"))
  assert(#rows == 2 and rows[2].a == "3") -- checked: map_field
  assert(#assert(rows_of("\na,b\r\n\r\n1,2\r\n")) == 1)
  local none, why = rows_of("a,b\n1,2\n\n3\n")
  assert(none == nil and why == "csv: the record has 1 field, the header 2 at line 4, column 1", why)
end

local function test_table_keeps_the_headers_order()
  local made = assert(Csv.table("z,a,m\n1,2,3\n"))
  assert(table.concat(made.columns, ",") == "z,a,m" and #made.rows == 1)
  local header_only = assert(Csv.table("z,a\n"))
  assert(table.concat(header_only.columns, ",") == "z,a" and #header_only.rows == 0)
  assert(#assert(Csv.table("")).columns == 0)
end

local function test_a_lone_carriage_return_at_the_end_is_data()
  assert(parsed("1,2\r") == "1|2\r")
  local rows = assert(rows_of("a,b\n1,2\r"))
  assert(Array.at(rows, 1).b == "2\r") -- checked: map_field
  assert(parsed("1,2\r\n") == "1|2")
end

local function test_a_blank_line_inside_quotes_is_data_in_a_one_column_file()
  local rows = assert(rows_of('a\n"x\n\ny"\n1\n'))
  assert(#rows == 2 and rows[1].a == "x\n\ny" and rows[2].a == "1") -- checked: map_field*2
  -- A final empty cell written "" is kept; a bare blank line there is not.
  assert(#assert(rows_of('a\n1\n""\n')) == 2)
  assert(#assert(rows_of("a\n1\n\n")) == 1)
end

local function test_a_lone_delimiter_is_a_record_of_two_empty_fields()
  local rows = assert(rows_of("a,b\n,\n1,2\n"))
  assert(#rows == 2 and rows[1].a == "" and rows[1].b == "" and rows[2].a == "1") -- checked: map_field*3
  assert(parsed(",\n") == "|")
end

local function test_column_names_follow_the_header_and_avoid_what_is_reserved()
  local function names(header: {string}, reserved?: {string}): string
    return table.concat(Csv.column_names(header, reserved), ",")
  end
  assert(names({ "a", "A", "", "", "a_2", "a" }) == "a,A_2,_,__2,a_2_2,a_3")
  assert(names({}) == "")
  assert(names({ "id", "rowid", "OID" }, { "rowid", "oid" }) == "id,rowid_2,OID_2")
  assert(names({ "x\0y", "x_y" }) == "x_y,x_y_2")
  assert(names({ "_json" }, { "_json" }) == "_json_2")
  assert(names({ "rowid" }) == "rowid", "nothing is reserved by default")
end

local function test_encode_quotes_only_what_must_be_quoted()
  assert(Csv.encode({ { "a", "b" }, { "1", "" } }) == "a,b\n1,\n")
  assert(Csv.encode({ { "a,b", 'say "hi"', "x\ny", "x\ry", "plain" } }) ==
      '"a,b","say ""hi""","x\ny","x\ry",plain\n')
  assert(Csv.encode({}) == "")
  assert(Csv.encode({ { "a", "b" } }, { line_end = "\r\n" }) == "a,b\r\n")
end

local function test_encode_uses_the_delimiter_it_is_given()
  assert(Csv.encode({ { "a,b", "c\td" } }, { delimiter = "\t" }) == 'a,b\t"c\td"\n')
  assert(Csv.encode({ { "a;b", "c" } }, { delimiter = ";" }) == '"a;b";c\n')
  assert(Csv.encode({ { "a.b", "c%d" } }, { delimiter = "." }) == '"a.b".c%d\n')
end

--- A field `decode` would read otherwise: an empty only field would be a
--- blank line, a leading byte order mark would be dropped, and a CR
--- before the line end would go with it.
local function test_encode_quotes_what_decode_would_otherwise_misread()
  assert(Csv.encode({ { "h" }, { "" }, { "x" } }) == 'h\n""\nx\n')
  assert(Csv.encode({ { "\xEF\xBB\xBFid", "b" } }) == '"\xEF\xBB\xBFid",b\n')
  assert(Csv.encode({ { "a\r" } }) == '"a\r"\n')
  local records = { { "\xEF\xBB\xBFid", "" }, { "" }, { "a\r", '"', "\r\n" } }
  local ends: {Csv.LineEnd} = { "\n", "\r\n" }
  for _, line_end in ipairs(ends) do
    local back = assert(Csv.decode(Csv.encode(records, { line_end = line_end })))
    assert(show(back) == show(records), show(back))
    assert(#back == 3 and #back[2] == 1)
  end
end

local function test_encode_raises_for_what_text_cannot_hold()
  local ok, why = pcall(Csv.encode, { { "a" }, {} })
  assert(not ok and tostring(why):find("csv: record 2 has no fields, which CSV cannot hold", 1, true) ~= nil, tostring(why))
  -- Lua, as Teal takes no number for a field.
  local attempt = assert(load('local encode = ...\nreturn pcall(encode, { { "a" }, { "b", 1 } })'))
  local mixed, mixed_why = attempt(Csv.encode)
  assert(mixed == false and tostring(mixed_why):find("csv: record 2, field 2 is a number, not a string", 1, true) ~= nil, tostring(mixed_why))
  local flat = assert(load('local encode = ...\nreturn pcall(encode, { "a" })'))
  mixed, mixed_why = flat(Csv.encode)
  assert(mixed == false and tostring(mixed_why):find("csv: record 1 is a string, not a list of fields", 1, true) ~= nil, tostring(mixed_why))
  ok, why = pcall(Csv.encode, { { "a" } }, { delimiter = '"' })
  assert(not ok and tostring(why):find("cannot be a quote", 1, true) ~= nil, tostring(why))
end

local function test_encode_field_leaves_a_plain_field_alone()
  assert(Csv.encode_field("plain") == "plain")
  assert(Csv.encode_field("a b\tc;d") == "a b\tc;d")
  assert(Csv.encode_field("x\xEF\xBB\xBF") == "x\xEF\xBB\xBF", "a BOM past the start is data")
  assert(Csv.encode_field("") == "")
end

local function test_encode_field_quotes_each_reason_and_doubles_quotes()
  assert(Csv.encode_field("a,b") == '"a,b"')
  assert(Csv.encode_field('say "hi"') == '"say ""hi"""')
  assert(Csv.encode_field('"') == '""""')
  assert(Csv.encode_field("x\ny") == '"x\ny"')
  assert(Csv.encode_field("x\ry") == '"x\ry"')
  assert(Csv.encode_field("\xEF\xBB\xBF") == '"\xEF\xBB\xBF"')
  assert(Csv.encode_field("\xEF\xBB\xBFid") == '"\xEF\xBB\xBFid"')
end

local function test_encode_field_quotes_by_the_delimiter_it_is_given()
  assert(Csv.encode_field("a,b", { delimiter = "\t" }) == "a,b")
  assert(Csv.encode_field("a\tb", { delimiter = "\t" }) == '"a\tb"')
  assert(Csv.encode_field("a;b", { delimiter = ";" }) == '"a;b"')
  assert(Csv.encode_field("a.b", { delimiter = "." }) == '"a.b"')
  assert(Csv.encode_field("a%b", { delimiter = "%" }) == '"a%b"')
  local ok, why = pcall(Csv.encode_field, "a", { delimiter = "ab" })
  assert(not ok and tostring(why):find("the delimiter is one byte", 1, true) ~= nil, tostring(why))
  ok, why = pcall(Csv.encode_field, "a", { delimiter = '"' })
  assert(not ok and tostring(why):find("cannot be a quote", 1, true) ~= nil, tostring(why))
end

local function test_encode_field_quotes_the_empty_field_only_when_asked()
  assert(Csv.encode_field("") == "")
  assert(Csv.encode_field("", {}) == "")
  assert(Csv.encode_field("", { quote_empty = false }) == "")
  assert(Csv.encode_field("", { quote_empty = true }) == '""')
  assert(Csv.encode_field("a", { quote_empty = true }) == "a", "only the empty field is affected")
end

--- The fault nearest the start of the text is the one named, whichever kind it is.
local function test_table_names_the_first_fault()
  local _, ragged = rows_of('a,b\n1\n2,"x')
  assert(ragged == "csv: the record has 1 field, the header 2 at line 2, column 1", ragged)
  local _, stray = rows_of('a,b\n1,2"\n3\n')
  assert(stray == "csv: a quote inside an unquoted field at line 2, column 4", stray)
end

--- Records past the fields the core holds before it makes their table (64), and either side of it.
local function test_wide_records_read_in_full()
  for _, width in ipairs({ 1, 63, 64, 65, 129, 3000 }) do
    local fields: mut {string} = {}
    for index = 1, width do
      fields[index] = if index % 3 == 0 then 'say ""' .. tostring(index) .. '"' else tostring(index) end
    end
    local text = Csv.encode({ fields, { "x" }, fields })
    local records = assert(Csv.decode(text))
    assert(show(records) == show({ fields, { "x" }, fields }), "at width " .. tostring(width))
    local made = assert(Csv.table(Csv.encode({ fields, fields })))
    for index, name in ipairs(made.columns) do
      assert(Array.at(made.rows, 1)[name] == fields[index])
    end
    local none, why = Csv.decode(text .. (","):rep(width) .. 'x"')
    assert(none == nil and tostring(why):find("column " .. tostring(width + 2), 1, true) ~= nil, tostring(why))
  end
end

--- A special byte at each place of the 32 the core reads at a step, and near the end of the text.
local function test_a_special_byte_is_found_at_any_place()
  for size = 0, 70 do
    local field = ("\xa2"):rep(size)
    for _, rest in ipairs({ "", "y", ("y"):rep(40) }) do
      assert(parsed(field .. "," .. rest .. "\nz") == field .. "|" .. rest .. ";z")
      assert(parsed(field .. "x\r\n" .. rest .. "z") == field .. "x;" .. rest .. "z")
      assert(refused("x" .. field .. '"' .. rest) == "csv: a quote inside an unquoted field at line 1, column " ..
          tostring(size + 2))
      local text = Csv.encode({ { field .. '"' .. rest, "" } })
      assert(text == '"' .. field .. '""' .. rest .. '",\n', text)
      assert(parsed(text) == field .. '"' .. rest .. "|")
    end
  end
end

--- Bench: 1000 rows of three fields, two of them quoted, one with doubled quotes and one with a line break.
local function bench_table_1000_quoted_rows(b: Bench.B)
  local rows: mut {{string}} = { { "id", "note", "address" } }
  for i = 1, 1000 do
    rows[#rows + 1] = { tostring(i), 'a "quoted" note, ' .. tostring(i), "line\nbreak " .. tostring(i) }
  end
  local text = Csv.encode(rows)
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(#assert(Csv.table(text)).rows == 1000)
  end
end

--- Bench: 1000 rows of five fields, one of them quoted.
local function bench_decode_1000_rows(b: Bench.B)
  local rows: mut {string} = { "id,name,email,score,note" }
  for i = 1, 1000 do
    rows[#rows + 1] = tostring(i) .. ",user" .. tostring(i) .. ",u@example.com," .. tostring(i / 7) .. ',"a, b"'
  end
  local text = table.concat(rows, "\n") .. "\n"
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(#assert(Csv.decode(text)) == 1001)
  end
end

--- Bench: 1000 rows of five fields written, one of them quoted.
local function bench_encode_1000_rows(b: Bench.B)
  local rows: mut {{string}} = {}
  for i = 1, 1000 do
    local row = { tostring(i), "user" .. tostring(i), "u@example.com", "a, \"quoted\" field", tostring(i / 7) }
    rows[#rows + 1] = row
  end
  b.reset()
  for _ = 1, b.n do
    local _ = Csv.encode(rows)
  end
end
