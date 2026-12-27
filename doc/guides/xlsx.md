# reading a spreadsheet

An `.xlsx` file is a zip of XML parts:

- The workbook lists its sheets.
- A relationships part says where each one is.
- A shared strings part holds the text of the cells.
- Each sheet holds its rows.

This guide reads an `.xlsx` file in about 130 lines, including dates,
using [`cosmic.zip`], [`cosmic.xml`], [`cosmic.url`] and
[`cosmic.time`]. It also shows where a fuller reader goes from there.

## a workbook to read

The examples build a small workbook in memory, cut to the parts read
here, so they run anywhere. A real file is read the same way from
[`Zip.open`]. The names in each part are in a namespace, which the reader
drops with `local_names`.

```teal
local Csv = require("cosmic.csv")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")
local Url = require("cosmic.url")
local Xml = require("cosmic.xml")
local Zip = require("cosmic.zip")

local main = 'xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"'
local rel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
local parts: {{string}} = {
  { "_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' ..
    '<Relationship Id="rId1" Type="' .. rel .. '/officeDocument" Target="xl/workbook.xml"/></Relationships>' },
  { "xl/Workbook.xml", "<workbook " .. main .. ' xmlns:r="' .. rel .. '"><sheets>' ..
    '<sheet name="Sales" sheetId="1" r:id="rId1"/></sheets></workbook>' },
  { "xl/_rels/workbook.xml.rels",
    '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' ..
    '<Relationship Id="rId1" Type="' .. rel .. '/worksheet" Target="worksheets/sheet1.xml"/>' ..
    '<Relationship Id="rId2" Type="' .. rel .. '/sharedStrings" Target="sharedStrings.xml"/>' ..
    '<Relationship Id="rId3" Type="' .. rel .. '/styles" Target="styles.xml"/>' ..
    '<Relationship Id="rId4" Type="' .. rel .. '/hyperlink" Target="https://example.com/" TargetMode="External"/>' ..
    "</Relationships>" },
  { "xl/sharedStrings.xml", "<sst " .. main .. "><si><t>Region</t></si><si><t>Total</t></si>" ..
    "<si><r><t>North</t></r><r><t> East</t></r>" ..
    '<rPh sb="0" eb="5"><t>nosu</t></rPh></si>' ..
    '<si><t>Fish, "fresh"\ndaily</t></si></sst>' },
  { "xl/styles.xml", "<styleSheet " .. main .. '><numFmts><numFmt numFmtId="164" formatCode="yyyy-mm-dd hh:mm"/>' ..
    '<numFmt numFmtId="165" formatCode="[h]:mm"/></numFmts><cellXfs><xf numFmtId="0"/><xf numFmtId="14"/>' ..
    '<xf numFmtId="164"/><xf numFmtId="165"/></cellXfs></styleSheet>' },
  { "xl/worksheets/sheet1.xml", "<worksheet " .. main .. "><sheetData>" ..
    '<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>' ..
    '<row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>1250.5</v></c><c r="D2" t="b"><v>1</v></c><c><v>7</v></c></row>' ..
    '<row r="4"><c r="A4" s="1"><v>45658</v></c><c r="B4" s="2"><v>45658.5</v></c>' ..
    '<c r="C4" s="1" t="e"><v>#N/A</v></c><c r="D4" s="3"><v>1.5</v></c>' ..
    '<c r="E4" s="1"><v>1</v></c><c r="F4" s="1"><v>60</v></c><c r="G4" s="2"><v>60.5</v></c>' ..
    '<c r="H4" s="1"><v>0.5</v></c><c r="I4" s="1"><v>-1</v></c></row>' ..
    '<row r="5"><c r="A5" t="s"><v>3</v></c><c r="B5"><v>3</v></c></row><row r="6"/>' ..
    "</sheetData></worksheet>" },
}
local out = Stream.collect()
local w = Zip.writer(out)
for _, p in ipairs(parts) do assert(w:add_file(assert(p[1]), assert(p[2]))) end
assert(w:close())
local book = assert(Zip.open_string(out:result()))
```

## parts and relationships

A part's path starts from the package's root, such as
`/xl/workbook.xml`. [`Zip.Reader`]'s `entry` opens it without the
leading `/` and ignores case, because part names match
case-insensitively. Here the workbook is stored as `xl/Workbook.xml`.
Small parts are read whole with [`Xml.tree`].

A part's relationships sit beside it, in `_rels/<name>.rels`. Each gives
a target relative to the part, which [`Url.resolve`] resolves as a link
is followed from a page. This code stores them in two maps. One maps by
id, which a sheet references, and the other maps by the last word of the
type, which finds the workbook and the shared strings part. A
relationship with `TargetMode="External"` points to a URL outside the
package, such as a hyperlink, and is left out. The package's own
relationships, at `/_rels/.rels`, say where the workbook is.

```teal continue
local function part(name: string): Xml.Element
  local entry = assert(book:entry(name:sub(2), { ignore_case = true }))
  local text = assert(Stream.read_all((assert(entry:open()))))
  return (assert(Xml.tree(text, { local_names = true })))
end

local record Relationships
  by_id: {string: string}
  by_type: {string: string}
end

local function relationships(name: string): Relationships
  local dir, file = name:match("^(.*/)([^/]*)$")
  local by_id: mut {string: string} = {}
  local by_type: mut {string: string} = {}
  for _, r in ipairs(Xml.children(part(assert(dir) .. "_rels/" .. assert(file) .. ".rels"), "Relationship")) do
    if r.attributes["TargetMode"] ~= "External" then
      local target = Url.resolve(name, assert(r.attributes["Target"]))
      by_id[assert(r.attributes["Id"])] = target
      by_type[assert(assert(r.attributes["Type"]):match("[^/]*$"))] = target
    end
  end
  return { by_id = by_id, by_type = by_type }
end

local workbook_path = assert(relationships("/").by_type["officeDocument"])
local rels = relationships(workbook_path)
```

## shared strings

A cell of text holds the index of its string in the shared strings part,
counted from 0. A string is one `t`, or runs of formatting, each `r`
holding a `t`. A string may also carry a phonetic reading in `rPh`,
which is not part of its text. The code joins the `t` elements by hand
instead of using [`Xml.text`], which would include the reading and any
whitespace between runs. A workbook with no text in its cells has no
shared strings part.

```teal continue
local function string_of(si: Xml.Element): string
  local t = Xml.child(si, "t")
  if t ~= nil then return Xml.text(t) end
  local runs: mut {string} = {}
  for _, run in ipairs(Xml.children(si, "r")) do
    local text = Xml.text(assert(Xml.child(run, "t")))
    runs[#runs + 1] = text
  end
  return table.concat(runs)
end

local strings: mut {string} = {}
local shared = rels.by_type["sharedStrings"]
if shared ~= nil then
  for _, si in ipairs(Xml.children(part(shared), "si")) do
    local text = string_of(si)
    strings[#strings + 1] = text
  end
end
```

## dates

A date is a number, the days since 1899-12-30, with the time of day as
its fraction. Only a cell's style says it is a date. A cell's `s`
indexes the `xf` elements of `cellXfs` in the styles part, and each
`xf`'s `numFmtId` identifies its number format. Built-in formats 14 to
22, 45 and 47 are dates and times, or the id can refer to one of the
part's own `numFmt`s. A custom format is a date when its code holds `d`,
`m`, `y`, `h` or `s` outside quoted text, escaped (`\d`) and padding
(`_d`, `*d`) characters, and `[...]` sections. A format with `[h]`,
`[m]` or `[s]`, like built-in 46, shows elapsed time, which is a
duration and not a date. A cell is read as a date only when it holds a
number. An error such as `#N/A`, or a formula's text, is written as it
is. The time of day has no zone, so it is written without one.

The days count from 1899-12-30, or from 1904-01-01 when the workbook's
`workbookPr` says `date1904`. [`Time.parse_date`] gives the first moment
of either. Excel counts 1900 as a leap year, as Lotus 1-2-3 did. Because
of that, a serial before 60 counts from a day later, and 60 itself is a
February 29 that never was, which is written as Excel shows it. A serial
under 1 is a time of day with no date and is written as the time alone.
A serial under 0 is not a date and is written as its number. Excel shows
neither as a date.

```teal continue
local date_styles: mut {integer: boolean} = {}
local styles = rels.by_type["styles"]
if styles ~= nil then
  local sheet = part(styles)
  local custom: mut {string: boolean} = {}
  for _, f in ipairs(Xml.children(Xml.child(sheet, "numFmts") or sheet, "numFmt")) do
    local code = assert(f.attributes["formatCode"]):lower()
    local shown = (code:gsub('"[^"]*"', ""):gsub("\\.", ""):gsub("[_*].", ""):gsub("%[[^%]]*%]", ""))
    custom[assert(f.attributes["numFmtId"])] = code:find("%[[hms]+%]") == nil and shown:find("[dmyhs]") ~= nil
  end
  for i, xf in ipairs(Xml.children(Xml.child(sheet, "cellXfs") or sheet, "xf")) do
    local id = xf.attributes["numFmtId"] or "0"
    local n = math.tointeger(id) or 0
    date_styles[i - 1] = (n >= 14 and n <= 22) or n == 45 or n == 47 or custom[id] == true
  end
end

local workbook = part(workbook_path)
local pr = Xml.child(workbook, "workbookPr")
local flag = if pr ~= nil then pr.attributes["date1904"] else nil end
local date1904 = flag == "1" or flag == "true"
local function clock(fraction: number): string
  local seconds = math.floor(fraction * 86400 + 0.5)
  return string.format("%02d:%02d:%02d", seconds // 3600, (seconds // 60) % 60, seconds % 60)
end

local function date(serial: number, from1904: boolean): string
  local epoch = assert(Time.parse_date(if from1904 then "1904-01-01" else "1899-12-30" end))
  -- cosmic.time ends in the year 2262: a later day is shown as its number.
  if serial < 0 or epoch + (serial + 1) * 86400e9 >= 2 ^ 63 then return tostring(serial) end
  local days = serial
  if not from1904 then
    if serial < 1 then return clock(serial) end
    if math.floor(serial) == 60 then
      local time = serial - 60
      return "1900-02-29" .. (if time == 0 then "" else "T" .. clock(time) end)
    end
    if serial < 60 then days = serial + 1 end
  end
  local ns = (epoch // 1000000000 + math.floor(days * 86400 + 0.5)) * 1000000000
  if days == math.floor(days) then return Time.format_date(ns) end
  return (Time.format_rfc3339(ns):gsub("Z$", ""))
end
assert(date(0, true) == "1904-01-01" and date(1.5, true) == "1904-01-02T12:00:00")
assert(date(132000, false) == "2261-05-26" and date(2958465, false) == "2958465")
```

## cells

A cell's `r` gives its place, such as `B2`, where the letters are the
column. Its `t` says what the cell holds:

- `s`: an index into the shared strings in `v`.
- `b`: a boolean in `v`, as 0 or 1.
- `inlineStr`: text in an `is` element.
- No `t`: a number in `v`, which its style may say is a date.

Empty cells are left out of their row, so the reader fills each row up
to the cell's column. A writer may also leave out `r`, in which case the
cell is in the column after the previous one.

```teal continue
local function column(ref: string): integer
  local n = 0
  for letter in ref:gmatch("%u") do n = n * 26 + assert(letter:byte()) - 64 end
  return n
end

local function value(c: Xml.Element): string
  local t = c.attributes["t"]
  if t == "inlineStr" then return string_of(assert(Xml.child(c, "is"))) end
  local v = Xml.child(c, "v")
  if v == nil then return "" end
  local raw = Xml.text(v)
  if t == "s" then return assert(strings[assert(math.tointeger(raw)) + 1]) end
  if t == "b" then return if raw == "1" then "TRUE" else "FALSE" end end
  local style = math.tointeger(c.attributes["s"] or "0")
  local number = if t == nil or t == "n" then tonumber(raw) else nil end
  if number ~= nil and style ~= nil and date_styles[style] == true then return date(number, date1904) end
  return raw
end
```

## rows

A sheet can hold many rows, so the reader processes it a row at a time.
It reads the sheet's body in chunks, and [`Xml.subtrees`] returns each
`row` whole as the parser reaches its end.

Each row is written as CSV with [`Csv.encode`], which quotes any cell
that holds a comma, a quote or a line break (Alt-Enter puts one in a
cell) so the columns stay aligned. [`Csv.encode`] ends each record with
a line break, which `print` would double, so that line break is
stripped.

Empty rows are left out like empty cells, so each record starts with the
row's number (`r`). Rows left out in between, or holding no cells,
become records of their number alone. A row without an `r` follows the
previous row. A row numbered at or before the previous row is refused,
because a sheet's rows ascend.

```teal continue
for _, sheet in ipairs(Xml.children(assert(Xml.child(workbook, "sheets")), "sheet")) do
  print(sheet.attributes["name"])
  local path = assert(rels.by_id[assert(sheet.attributes["id"])])
  local body = assert(assert(book:entry(path:sub(2), { ignore_case = true })):open())
  local last = 0
  local p <close> = assert(Xml.parser({ local_names = true }))
  local rows = Xml.subtrees("worksheet/sheetData/row")
  local function show(events: {Xml.Event})
    for _, row in ipairs(rows:take(events)) do
      local number = math.tointeger(row.attributes["r"] or "") or (last + 1)
      assert(number > last, "row " .. tostring(number) .. " follows row " .. tostring(last))
      for skipped = last + 1, number - 1 do print(tostring(skipped)) end
      last = number
      local cells: mut {string} = {}
      for _, c in ipairs(Xml.children(row, "c")) do
        local ref = c.attributes["r"]
        local at = if ref ~= nil then column(ref) else #cells + 1 end
        while #cells < at - 1 do cells[#cells + 1] = "" end
        local text = value(c)
        cells[#cells + 1] = text
      end
      local record: mut {string} = { tostring(number) }
      for _, text in ipairs(cells) do record[#record + 1] = text end
      print((Csv.encode({ record }):gsub("\n$", "")))
    end
  end
  while true do
    local chunk, trouble = body:read(64 * 1024)
    if chunk == nil then error(tostring(trouble)) end
    if chunk == false then break end
    show((assert(p:feed(chunk))))
  end
  show((assert(p:finish())))
end
assert(book:close())
```

```output
Sales
1,Region,Total
2,North East,1250.5,,TRUE,7
3
4,2025-01-01,2025-01-01T12:00:00,#N/A,1.5,1900-01-01,1900-02-29,1900-02-29T12:00:00,12:00:00,-1
5,"Fish, ""fresh""
daily",3
6
```

## going further

What this leaves out is the spreadsheet's own business, not the file's:

- The built-in formats 27 to 36 and 50 to 58, East Asian dates, are left
  out.
- A formula's cell holds an `f` beside the `v` it last computed.
- A sheet's `mergeCells` and `hyperlinks`, and the workbook's defined
  names, are each a few lines more of the same.

[`cosmic.time`]: ../../cosmic/time.tl
[`cosmic.url`]: ../../cosmic/url.tl
[`cosmic.xml`]: ../../cosmic/xml.tl
[`cosmic.zip`]: ../../cosmic/zip.tl
[`Csv.encode`]: ../../cosmic/csv.tl
[`Time.parse_date`]: ../../cosmic/time.tl
[`Url.resolve`]: ../../cosmic/url.tl
[`Xml.subtrees`]: ../../cosmic/xml.tl
[`Xml.text`]: ../../cosmic/xml.tl
[`Xml.tree`]: ../../cosmic/xml.tl
[`Zip.open`]: ../../cosmic/zip.tl
[`Zip.Reader`]: ../../cosmic/zip.tl
