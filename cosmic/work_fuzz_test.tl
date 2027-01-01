--- Fuzz properties for the readers of text and bytes that a peer may send: the work grows in proportion to the input. The
--- instruction budget of a property does not count work in C, and a small input shows no square, so here an input is a
--- pattern of a few pieces, some of them repeated, that is read at one size, at 4 times it, and again at 4 times that. A
--- cost that grows with the square is 16 times as much at each step.
---
--- The time is that of the thread ([`Clock.cpu_ns`]), and a step fails only at more than 8 times, both when it is first
--- timed and when it is timed again, at three steps in turn, or fewer once a step takes long: load on the machine and a
--- cache that is full do not do that.
---
--- [`cosmic.html.tree`] is not here: HTML's own rules take the square of the tags for some texts, and the reader counts its
--- steps and refuses a text that takes too many.
---
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Array = require("cosmic.array")
local Cbor = require("cosmic.cbor")
local Clock = require("cosmic.clock")
local Csv = require("cosmic.csv")
local Diff = require("cosmic.diff")
local Dns = require("cosmic.dns")
local Fields = require("cosmic.http.fields")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local Markdown = require("cosmic.markdown")
local Mime = require("cosmic.mime")
local Plist = require("cosmic.plist")
local Protobuf = require("cosmic.protobuf")
local Regex = require("cosmic.regex")
local Shell = require("cosmic.shell")
local Sse = require("cosmic.http.sse")
local Template = require("cosmic.template")
local Test = require("cosmic.test")
local Url = require("cosmic.url")
local Xml = require("cosmic.xml")
local Yaml = require("cosmic.yaml")

-- A cost that grows with the square is timed again and made smaller, and must still have the time to be told.
Test.policy{ timeout = 60 }

--- A reader, and what its input is made of. In a piece that is repeated, "%d" is the number of the repeat, so that names
--- differ.
local record Reader
  name: string
  read: function(string)
  tokens: {string}
  --- What stands before, between and after the two repeated pieces, for a cost that needs a rare order of tokens.
  frames?: {{string}}
end

local XML <const> = { "<a>", "</a>", "<a/>", "<", "&amp;", "&#65;", "x", " ", "\n", "<!--", "-->", "<![CDATA[", "]]>", "<a b='c'/>", "<n:a xmlns:n='u'>", "</n:a>", "<?p q?>", "'", "\"", "<!DOCTYPE a [", "]>", "<!ENTITY e 'v'>", "<!ATTLIST a b CDATA 'zzzz'>", "xmlns='uuuuuuuuuuuuuuuu'", "&e;", "]", "<r>", "</r>", "<a%d='1'/>" }
--- A long value that each of many elements takes: a default, a namespace, an entity.
local XML_FRAMES <const> = {
  { "<!DOCTYPE r [<!ATTLIST a b CDATA '", "'>]><r>", "</r>" },
  { "<r xmlns='", "'>", "</r>" },
  { "<!DOCTYPE r [<!ENTITY e '", "'>]><r>", "</r>" },
}
local MARKDOWN <const> = { "# ", "## a ", "`", "```\n", "*", "**", "_", "[", "]", "(", ")", "](u)", "<", "&", "\\", "> ", "- ", "1. ", "\n", "\n\n", "| a |", "|", "---", "|---|", "    ", "\t", " ", "a", "!", "~~~\n", "#", " #", "http://a.b", "<a>", "=", "\n  " }

local MARKUP <const>: {Reader} = {
  { name = "markdown.html", read = function(s: string) local _ = Markdown.html(s) end, tokens = MARKDOWN },
  { name = "markdown.inline", read = function(s: string) local _ = Markdown.inline(s) end, tokens = MARKDOWN },
  { name = "xml.events", read = function(s: string) local _ = Xml.events(s)! end, tokens = XML, frames = XML_FRAMES },
  { name = "xml.tree", read = function(s: string) local _ = Xml.tree(s)! end, tokens = XML, frames = XML_FRAMES },
  { name = "template", read = function(s: string) local _ = Template.compile(s, "t")! end, tokens = { "{{", "}}", "{{x}}", "<a>", "</a>", "<", ">", "\"", "'", " ", "\n", "{{if x}}", "{{end}}", "{{range x}}", "a", "=", "<script>", "</script>", "`", "<!--", "-->", "href=\"" } },
  { name = "plist", read = function(s: string)
    local _ = Plist.decode("<plist><array>" .. s .. "</array></plist>")!
  end, tokens = { "<dict>", "</dict>", "<key>a%d</key>", "<string>a</string>", "<integer>1</integer>", "<array>", "</array>", "<data>AAAA</data>", " ", "\n", "a", "<true/>", "<dict><key>a</key><true/></dict>", "AAAA" } },
}

local DATA <const>: {Reader} = {
  { name = "csv.table", read = function(s: string) local _ = Csv.table(s)! end, tokens = { "a", ",", "\"", "\"\"", "\n", "\r\n", " ", "\"a\"", "a%d", "a,b\n" } },
  { name = "csv.decode", read = function(s: string) local _ = Csv.decode(s)! end, tokens = { "a", ",", "\"", "\"\"", "\n", "\r\n", " ", "\"a\"", "a%d" } },
  { name = "json.decode", read = function(s: string) local _ = Json.decode(s)! end, tokens = { "{", "}", "[", "]", "\"", "a", ":", ",", "\\", "\"a\"", "\"a%d\":1,", "1", "-", "e", ".", "null", "\\u00e9", " ", "[1],", "{\"a\":1}," } },
  { name = "yaml", read = function(s: string) local _ = Yaml.decode(s)! end, tokens = { "a: 1\n", "- a\n", "- ", "a%d: b\n", "a", "\"", "'", "{", "}", "[", "]", ",", " ", "\n", "#", "|\n", ">\n", ":", "  ", "? ", "&a", "*a", "---\n", "\\" } },
  { name = "diff.parse", read = function(s: string) local _ = Diff.parse(s)! end, tokens = { "--- a/x\n", "+++ b/x\n", "@@ -1 +1 @@\n", "-a\n", "+b\n", " c\n", "\n", "diff --git a/x b/x\n", "@@ -%d +%d @@\n", "\\ No newline at end of file\n", "a", "\"", "\t" } },
  { name = "shell.split", read = function(s: string) local _ = Shell.split(s) end, tokens = { "a", " ", "\n", "\t", "\"", "'" } },
  { name = "regex.compile", read = function(s: string) local _ = Regex.compile(s)! end, tokens = { "a", "(", ")", "[a-z]", "|", "*", "+", "?", "{2,9}", "\\w", "\\S", "(?i)", ".", "^", "$", "[", "(a)", "(?:a)", "\\b" } },
  { name = "regex.match", read = function(s: string)
    local _ = assert(Regex.compile("(?i)(a|b*)*c|x+y$|^[ ]*([a-z]+)[ ]*=")):find_all(s)
  end, tokens = { "a", "b", "c", "x", "y", " ", "=", "\n", "A" } },
  { name = "protobuf", read = function(s: string) local _ = Protobuf.describe(s)! end, tokens = { "\x0a\x01a", "\x08\x01", "\x0a", "\x01", "a", "\x80", "\x0b", "\x0c", "\x12\x02\x08\x01" } },
  { name = "cbor", read = function(s: string) local _ = Cbor.decode(s)! end, tokens = { "\x81", "\xa1", "\x61a", "\x01", "\x9f", "\xff", "\xbf", "\x5f", "\x41a", "\xc1", "\x00" } },
}

local HTTP <const>: {Reader} = {
  { name = "url.resolve", read = function(s: string) local _ = Url.resolve("http://a/b/c", s) end, tokens = { "/", "..", ".", "../", "./", "a", "a/", "?", "#", "%2e", "//", "%", "@", ":" } },
  { name = "url.query", read = function(s: string) local _ = Url.decode_query(s)! end, tokens = { "a", "=", "&", "%41", "+", "a=b&", ";", "a%d=1&", "%" } },
  { name = "mime.sniff", read = function(s: string) local _ = Mime.sniff(s) end, tokens = { "<", "!", "--", " ", "\n", "a", "<!--", "-->", "<svg", "<?xml", "?>" } },
  { name = "fields.members", read = function(s: string) local _ = Fields.members(s) end, tokens = { "a", ",", "\"", " ", "\\", "\t", "a=b", ";" } },
  { name = "fields.media", read = function(s: string) local _ = Fields.media_type(s) end, tokens = { "a", "/", ",", "\"", " ", "\\", "\t", "a=b", ";", "a%d=b;", "=" } },
  { name = "fields.params", read = function(s: string) local _ = Fields.params(s)! end, tokens = { "a", "/", ",", "\"", " ", "\\", "\t", "a=b", ";", "a%d=b;", "=" } },
  { name = "fields.trim", read = function(s: string) local _ = Fields.trim(s) end, tokens = { "a", " ", "\t" } },
  { name = "sse.events", read = function(s: string) local _ = Sse.events(s) end, tokens = { "data: a\n", "data", "\n", "\r", "\r\n", ":", " ", "id: 1\n", "a" } },
  { name = "dns.labels", read = function(s: string) local _ = Dns.labels(s)! end, tokens = { "a", ".", "\\" } },
}

--- `unit` over and over, to `bytes` or a little more.
local function repeated(unit: string, bytes: integer): string
  if unit == "" then return "" end
  local times = bytes // #unit + 1
  if unit:find("%d", 1, true) == nil then return unit:rep(times) end
  local out: mut {string} = {}
  for i = 1, times do
    out[i] = (unit:gsub("%%d", tostring(i)))
  end
  return table.concat(out)
end

--- The time `reader` takes for `text`, in nanoseconds. A refusal is an answer too, but the raise of a spent budget goes on
--- to the property: it is raised once, and what runs after it has no bound.
local function cost(reader: Reader, text: string): integer
  local began = Clock.cpu_ns()
  local read, why = pcall(reader.read, text)
  local took = Clock.cpu_ns() - began
  if not read and tostring(why):find("instruction budget exceeded", 1, true) ~= nil then
    error(why, 0)
  end
  return took
end

--- How many times the work may grow where the input grows 4 times.
local MOST <const> = 8
--- A step whose larger side takes less is not judged: what is measured there is the start of a call.
local LEAST_NS <const> = 400000
--- Past this the next size is not read, as a square would take seconds there. A step of at most `NEAR` times is timed `AGAIN`
--- times more in its place: a busy machine made one of 4 times look like 8.7 twice. A square is known without that.
local LONG_NS <const> = 100000000
local AGAIN <const>, NEAR <const> = 3, 12
--- The sizes an input may start at, in bytes. A quick scan in C shows its square only among the larger ones.
local SIZES <const> = { "2048", "2048", "8192", "32768" }
--- A step of more than this many times is no square (16 times): the smaller input was refused at its start, or the larger
--- read by other code, and the next step begins at the larger.
local JUMP <const> = 40
--- How many steps in turn must fail where they are short.
local STEPS <const> = 3

--- Why the work of `reader` grows faster than the input that `build` makes at a size, from `size` bytes on, or nil.
local function outgrows(reader: Reader, build: function(integer): string, size: integer): string?
  local text = build(size)
  local least = cost(reader, text)
  local said = ("%s takes %d us for %d bytes"):format(reader.name, least // 1000, #text)
  for step = 1, STEPS do
    local larger = build(size << (2 * step))
    local most = cost(reader, larger)
    if most < LEAST_NS or most <= MOST * least then return nil end
    least, most = math.min(least, cost(reader, text)), math.min(most, cost(reader, larger))
    if most <= MOST * least or (most > JUMP * least and most >= LONG_NS) then return nil end
    for _ = 1, if most >= LONG_NS and most <= NEAR * least then AGAIN else 0 end do
      least, most = math.min(least, cost(reader, text)), math.min(most, cost(reader, larger))
      if most <= MOST * least then return nil end
    end
    said = said .. (", %d us for %d"):format(most // 1000, #larger)
    if most >= LONG_NS then break end
    text, least = larger, most
  end
  return said
end

--- Up to `most` tokens of `reader`, `least` at the fewest.
local function drawn(src: Fuzz.Source, reader: Reader, least: integer, most: integer): string
  local out: mut {string} = {}
  while #out < least or Fuzz.more(src, #out, most) do
    out[#out + 1] = Fuzz.pick(src, reader.tokens)
  end
  return table.concat(out)
end

--- The property of `readers`. An input is the reader's place, the size it starts at, and the five pieces of the pattern.
local function in_proportion(name: string, readers: {Reader}): Fuzz.Target
  return Fuzz.target({
    name = name,
    cost = 5,
    -- The readers in Teal read some 700 KB for an input that is judged at every size, and more where a long step is timed again.
    budget = 1000000000,
    gen = function(src: Fuzz.Source): string
      local at = src:int(1, #readers)
      local reader = Array.at(readers, at)
      local frames = reader.frames
      local frame: {string} = if frames ~= nil and src:int(0, 1) == 1 then Fuzz.pick(src, frames)
        else { drawn(src, reader, 0, 2), drawn(src, reader, 0, 2), drawn(src, reader, 0, 2) } end
      local first = drawn(src, reader, 1, 3)
      local second = if src:int(0, 2) == 0 then drawn(src, reader, 1, 3) else "" end
      return Fuzz.pack({ tostring(at), Fuzz.pick(src, SIZES), Array.at(frame, 1), first,
        Array.at(frame, 2), second, Array.at(frame, 3) })
    end,
    check = function(input: string): boolean, string
      local fields = Fuzz.unpack(input)
      local reader = Array.at(readers, assert(math.tointeger(tonumber(fields[1]))))
      local size = assert(math.tointeger(tonumber(fields[2])))
      local before, first, middle, second, after = Array.at(fields, 3), Array.at(fields, 4), Array.at(fields, 5),
        Array.at(fields, 6), Array.at(fields, 7)
      local why = outgrows(reader, function(bytes: integer): string
        return before .. repeated(first, bytes) .. middle .. repeated(second, bytes) .. after
      end, size)
      if why == nil then return true, "" end
      return false, ("%s: %q, %q repeated, %q, %q repeated, %q"):format(why, before, first, middle, second, after)
    end,
  })
end

local function fuzz_the_work_of_a_markup_reader_is_in_proportion_to_its_input(): Fuzz.Target
  return in_proportion("work of markup readers", MARKUP)
end

local function fuzz_the_work_of_a_data_reader_is_in_proportion_to_its_input(): Fuzz.Target
  return in_proportion("work of data readers", DATA)
end

local function fuzz_the_work_of_a_reader_of_http_text_is_in_proportion_to_its_input(): Fuzz.Target
  return in_proportion("work of http text readers", HTTP)
end
