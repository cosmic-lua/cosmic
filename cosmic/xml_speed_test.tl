--- The speed of [`cosmic.xml`], held to a ratio: four times
--- the input costs about four times as much, read whole or in small chunks, a
--- long token or a long run of text, an element at a time or written back. A
--- limit of eight (twelve for a whole document on the checked core,
--- `WHOLE_LIMIT`) catches a form that is quadratic (sixteen). Two hold a known
--- one off: reading a token a chunk left open again at every chunk (an eager
--- parser fails the long token's at about fourteen times), and a run of text
--- held back in a buffer that grew by a fixed step. The rest hold the reader
--- whole, subtrees and the writer to linear as they change. The reader is C, so its CPU
--- time is held ([`lang.cpu_time`]); subtrees and the writer are held to a
--- count ([`lang.speed`]), at most six times.
local CpuTime = require("lang.cpu_time")
local Speed = require("lang.speed")
local Test = require("cosmic.test")
local Xml = require("cosmic.xml")
local testing = require("internal.cosmic.testing")

Test.policy{}

--- The limit of a test that works through a whole document's events. The
--- checked core, the sanitized build, makes an allocation cost more as the heap
--- grows, so four times the rows cost more than four times the time there (a
--- queue run of the whole document's read took 8.8 times; about 4 elsewhere).
--- A quadratic form costs about 16 times, and the sanitizer raises its ratio
--- too, so 12 still catches one there; the release core keeps 8.
local WHOLE_LIMIT <const> = if testing.configuration == "sanitized" then 12 else 8 end

--- A table of `rows` rows of three cells.
local function table_of(rows: integer): string
  local out: mut {string} = { "<table>" }
  for i = 1, rows do
    out[#out + 1] = string.format('<row n="%d"><c>a</c><c>%d</c><c>x &amp; y</c></row>', i, i)
  end
  out[#out + 1] = "</table>"
  return table.concat(out)
end

--- Every event of `text` fed in chunks of `size` bytes to a parser made with `opts`.
local function feed(text: string, size: integer, opts?: Xml.Options): integer
  local p <close> = assert(Xml.parser(opts))
  local count = 0
  for at = 1, #text, size do
    count = count + #(assert(p:feed(text:sub(at, at + size - 1))))
  end
  return count + #(assert(p:finish()))
end

--- On loaded CI runners 2000 rows were read at half speed while 500 were read at full speed, so a
--- linear read took over eight times. The events of 2000 rows hold about 4 MB, most likely more than
--- the caches hold there. So this compares 125 with 500, which catches a little less: a quadratic
--- part must be over half the cost of the 125 rows to pass the limit.
local function test_a_document_reads_in_linear_time()
  local small, large = table_of(125), table_of(500)
  local ok, why = CpuTime.within(function()
    assert(Xml.events(small))
  end, function()
    assert(Xml.events(large))
  end, WHOLE_LIMIT)
  assert(ok, "four times the rows cost more than " .. tostring(WHOLE_LIMIT) .. " times the time: " .. why)
end

--- A token far longer than a chunk is read again only as the text it holds
--- doubles, so feeding it in small chunks stays linear.
local function test_a_long_token_in_small_chunks_reads_in_linear_time()
  local small = '<r a="' .. string.rep("v", 20000) .. '"/>'
  local large = '<r a="' .. string.rep("v", 80000) .. '"/>'
  local ok, why = CpuTime.within(function()
    assert(feed(small, 64) == 2)
  end, function()
    assert(feed(large, 64) == 2)
  end, 8)
  assert(ok, "four times the token cost more than eight times the time: " .. why)
end

--- A run of text fed in small chunks is held back whole, in a buffer that
--- grows by doubling.
local function test_a_long_text_run_in_small_chunks_reads_in_linear_time()
  local small = "<r>" .. string.rep("text ", 20000) .. "</r>"
  local large = "<r>" .. string.rep("text ", 80000) .. "</r>"
  local ok, why = CpuTime.within(function()
    assert(feed(small, 64) == 3)
  end, function()
    assert(feed(large, 64) == 3)
  end, 8)
  assert(ok, "four times the text cost more than eight times the time: " .. why)
end

--- A section is read as it comes, also by a parser that reads an open token again at every chunk.
local function test_a_long_section_in_small_chunks_reads_in_linear_time()
  local small = "<r><![CDATA[" .. string.rep("text]", 20000) .. "]]></r>"
  local large = "<r><![CDATA[" .. string.rep("text]", 80000) .. "]]></r>"
  local ok, why = CpuTime.within(function()
    assert(feed(small, 64, { eager = true }) == 3)
  end, function()
    assert(feed(large, 64, { eager = true }) == 3)
  end, 8)
  assert(ok, "four times the section cost more than eight times the time: " .. why)
end

local function test_subtrees_read_in_linear_time()
  local small = assert(Xml.events(table_of(500)))
  local large = assert(Xml.events(table_of(2000)))
  local ok, why = Speed.within(function()
    assert(#Xml.subtrees("table/row"):take(small) == 500)
  end, function()
    assert(#Xml.subtrees("table/row"):take(large) == 2000)
  end, 6)
  assert(ok, "four times the rows cost more than six times as much: " .. why)
end

local function test_write_is_linear()
  local small = assert(Xml.events(table_of(500)))
  local large = assert(Xml.events(table_of(2000)))
  local ok, why = Speed.within(function()
    assert(Xml.write(small))
  end, function()
    assert(Xml.write(large))
  end, 6)
  assert(ok, "four times the rows cost more than six times as much: " .. why)
end

--- A name finds its namespace's prefix without a walk through the elements that hold it.
local function test_write_is_linear_in_depth()
  local function nested(depth: integer): {Xml.Event}
    return assert(Xml.events('<r xmlns="urn:d">' .. ("<a>"):rep(depth) .. ("</a>"):rep(depth) .. "</r>", { namespaces = true }))
  end
  local small, large = nested(2000), nested(8000)
  local ok, why = Speed.within(function()
    assert(Xml.write(small))
  end, function()
    assert(Xml.write(large))
  end, WHOLE_LIMIT)
  assert(ok, "four times the depth cost more than " .. tostring(WHOLE_LIMIT) .. " times the time: " .. why)
end
