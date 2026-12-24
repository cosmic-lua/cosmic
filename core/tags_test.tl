--- The tokens the core finds in HTML (core/tags.c, core/tags.wuffs), held to html5lib's tokenizer tests, and to the rules
--- any text keeps to.
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Html = require("cosmic.html")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local raw = require("internal.cosmic.tags")

local DIRECTORY <const> = "vendor/html5lib-tokenizer/tokenizer"

Test.policy{ grants = { { path = "vendor/html5lib-tokenizer/tokenizer", letters = "r" } } }

--- The modes by the names the tests give the states a case starts in.
local MODES <const>: {string: raw.Mode} = {
  ["Data state"] = "data", ["PLAINTEXT state"] = "plaintext", ["RCDATA state"] = "rcdata", ["RAWTEXT state"] = "rawtext",
  ["Script data state"] = "script", ["CDATA section state"] = "cdata",
}

--- One test case. A token of `output` is an array of its kind and its parts, which [`Json.get`] reads.
local record Case
  description: string
  input: string
  output: {any}
  initialStates?: {string}
  lastStartTag?: string
  doubleEscaped?: boolean
end

--- A file of cases. xmlViolation.test holds others, which are not run.
local record Suite tests?: {Case} end

local SUITE <const> = Shape.record_of("Suite")

--- `text`, its `\uXXXX` read where the case is `double` escaped.
local function unescaped(text: string, double: boolean): string
  if not double then return text end
  local quoted = text:gsub("[%c\"]", function(c: string): string return ("\\u%04x"):format(c:byte()!) end)
  return Json.string_of(Json.decode_array("[\"" .. quoted .. "\"]", { lone_surrogates = true })![1])!
end

--- A tag as a line: its name and its attributes by name.
local function tag_line(kind: string, name: string, attributes: {string: string}, closed: boolean): string
  local parts: mut {string} = {}
  for key, value in pairs(attributes) do parts[#parts + 1] = ("%q=%q"):format(key, value) end
  table.sort(parts)
  return ("%s %q %s%s"):format(kind, name, table.concat(parts, " "), if closed then "/" else "" end)
end

--- The lines of the tokens of `text`, texts joined.
local function lines_of(text: string, first: raw.Mode, tag: string): {string}
  local out: mut {string} = {}
  local chars = ""
  local mode = first
  local at = 1
  local function flush()
    if chars ~= "" then out[#out + 1] = ("text %q"):format(chars) end
    chars = ""
  end
  while true do
    local kind, after, name, flag, attributes, public, system = raw.next(text, at, mode, tag)
    if kind == nil then break end
    assert(after > at and after <= #text + 1, "each token takes some of the text")
    at = after
    if kind == "text" then
      chars = chars .. name!
      if mode == "cdata" then mode = "data" end
    else
      flush()
      local line: string
      if kind == "start" then
        line = tag_line("start", name!, attributes!, flag!)
      elseif kind == "end" then
        line = tag_line("end", name!, {}, false)
        mode = "data"
      elseif kind == "doctype" then
        line = ("doctype %s %s %s %s"):format(tostring(name), tostring(public), tostring(system), tostring(flag))
      else
        line = ("%s %q %s"):format(kind, name, tostring(public))
      end
      out[#out + 1] = line
    end
  end
  flush()
  return out
end

--- The lines of the tokens a case expects.
local function expected(case: Case): {string}
  local double = case.doubleEscaped == true
  local out: mut {string} = {}
  local chars = ""
  local function flush()
    if chars ~= "" then out[#out + 1] = ("text %q"):format(chars) end
    chars = ""
  end
  for _, token in ipairs(case.output) do
    local function text_at(at: integer): string?
      local value, _ = Json.get(token, { at })
      return if value is string then unescaped(value, double) else nil end
    end
    local kind = text_at(1)
    if kind == "Character" then
      chars = chars .. text_at(2)!
    else
      flush()
      local flag, _ = Json.get(token, { if kind == "DOCTYPE" then 5 else 4 end })
      local line: string
      if kind == "StartTag" then
        local attributes: mut {string: string} = {}
        local given, _ = Json.get(token, { 3 })
        for key, value in pairs(Json.to_object(given)!) do
          assert(value is string, "an attribute is a string")
          attributes[unescaped(key, double)] = unescaped(value, double)
        end
        line = tag_line("start", text_at(2)!, attributes, flag == true)
      elseif kind == "EndTag" then
        line = tag_line("end", text_at(2)!, {}, false)
      elseif kind == "DOCTYPE" then
        line = ("doctype %s %s %s %s"):format(tostring(text_at(2)), tostring(text_at(3)), tostring(text_at(4)),
          tostring(flag ~= true))
      else
        local named = if kind == "Comment" then "comment" else "instruction" end
        line = ("%s %q %s"):format(named, text_at(2), tostring(text_at(3)))
      end
      out[#out + 1] = line
    end
  end
  flush()
  return out
end

--- Every case of html5lib's tokenizer tests, those of every named character reference among them.
local function test_the_tokens_are_those_of_html5lib()
  local cases = 0
  for _, name in ipairs(assert(Fs.list(DIRECTORY))) do
    local suite = assert(SUITE:decode_into(assert(Fs.read(DIRECTORY .. "/" .. name)), { lone_surrogates = true }))
    local cases_here: {Case} = suite.tests or {}
    for _, case in ipairs(cases_here) do
      local want = table.concat(expected(case), "\n")
      for _, state in ipairs(case.initialStates or { "Data state" }) do
        local mode = assert(MODES[state], "MODES has the state " .. state)
        local got = table.concat(lines_of(unescaped(case.input, case.doubleEscaped == true), mode, case.lastStartTag or ""), "\n")
        assert(got == want, ("%s: %s, %s\nwant %s\ngot  %s"):format(name, case.description, state, want, got))
        cases = cases + 1
      end
    end
  end
  assert(cases > 7000, "the cases are there: " .. tostring(cases))
end

--- A part a long text is decoded through a buffer that grows, and a short one on the stack: both hold each byte.
local function test_a_text_of_any_length_is_read_whole()
  for _, piece in ipairs({ "a", "\0", "&nLt;", "&#0;&", "\r\n", "\u{e9}&eacute;" }) do
    local _, _, once = raw.next(piece, 1, "rcdata", "title")
    for _, count in ipairs({ 1, 15, 16, 17, 82, 83, 84, 85, 500, 20000 }) do
      local _, after, text = raw.next(piece:rep(count), 1, "rcdata", "title")
      assert(after == #piece * count + 1 and text == once!:rep(count), ("%q %d times"):format(piece, count))
    end
  end
end

--- An end tag that is not the element's is its text, and in a script `<!--` and `<script` put off the end.
local function test_only_its_own_end_tag_ends_raw_text()
  local function text_of(text: string, mode: raw.Mode, tag: string): string
    local _, _, read = raw.next(text, 1, mode, tag)
    return read!
  end
  assert(text_of("a</b></titles></TITLE >", "rcdata", "title") == "a</b></titles>")
  assert(text_of("a</title>", "rawtext", "") == "a</title>", "no element, no end")
  assert(text_of("<!--<script></script>--></script>", "script", "script") == "<!--<script></script>-->")
  assert(text_of("<!--<script></script></script>", "script", "script") == "<!--<script></script>")
  assert(raw.next("", 1, "data", "") == nil and raw.next("a", 2, "data", "") == nil and raw.next("a", 9, "data", "") == nil)
end

--- What html5lib's cases do not hold: the text of foreign elements, a NUL in an instruction, and the two targets that no
--- instruction has, "xml" and "xml-stylesheet".
local function test_sections_and_instructions()
  local function read(text: string, mode: raw.Mode): string
    local kind, after, name, _, _, data = raw.next(text, 1, mode, "")
    if kind == nil then return "nothing" end
    return ("%s %d %q %s"):format(kind, after, name, tostring(data))
  end
  local cases: {{string}} = {
    { "<![CDATA[a&amp;\0b]]>c", "foreign", 'text 21 "a&amp;\\0b" nil' },
    { "<![CDATA[a]]", "foreign", 'text 13 "a]]" nil' },
    { "<![CDATA[]]>", "foreign", 'text 13 "" nil' },
    { "<![cdata[x]]>", "foreign", 'comment 14 "[cdata[x]]" nil' },
    { "<![CDATA[x]]>", "data", 'comment 14 "[CDATA[x]]" nil' },
    { "a\0b", "foreign", 'text 4 "a\\0b" nil' },
    { "</>a", "data", 'text 4 "" nil' },
    { "<?a x\0y>", "data", 'instruction 9 "a" x\0y' },
    { "<?xml a?>", "data", 'comment 10 "?xml a?" nil' },
    { "<?XML-StyleSheet a?>", "data", 'comment 21 "?XML-StyleSheet a?" nil' },
    { "<?xml-stylesheet a?>", "data", 'comment 21 "?xml-stylesheet a?" nil' },
    { "<?xml-stylesheets a?>", "data", 'instruction 22 "xml-stylesheets" a' },
    { "<?a", "data", "nothing" },
  }
  for _, case in ipairs(cases) do
    local got = read(case[1]!, if case[2] == "data" then "data" else "foreign" end)
    assert(got == case[3], ("%q: %s"):format(case[1], got))
  end
end

--- Pieces of HTML, whole and damaged.
local PIECES <const>: {string} = {
  "<", "</", ">", "/>", "<a b=c>", "<!--", "-->", "--!>", "-", "!", "<!DOCTYPE html PUBLIC \"", "\"", "'", "=", "&", "&amp",
  "&notit;", "&#x80;", "&#9999999999;", ";", "<script", "</script>", "</title>", "<?", "<?xml?>", "<?a b?>", "<![CDATA[", "]]>",
  "\0", "\r", "\n", " ", "x", "B", "\u{e9}", "\xff",
}

local MODE_LIST <const>: {raw.Mode} = { "data", "foreign", "rcdata", "rawtext", "script", "plaintext", "cdata" }

--- Any text is read to its end, a token at a time, whatever the modes; its names are in lower case and hold no NUL, nor
--- does a value.
local function fuzz_any_text_is_read_to_its_end(): Fuzz.Target
  return Fuzz.target({
    name = "html tokens of any text",
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = { string.char(src:int(0, #MODE_LIST - 1)) }
      while Fuzz.more(src, #parts - 1, 40) do
        parts[#parts + 1] = if src:int(0, 9) == 0 then Fuzz.bytes(src, 4) else Fuzz.pick(src, PIECES) end
      end
      return table.concat(parts)
    end,
    check = function(input: string): boolean, string
      local mode = MODE_LIST[(input:byte(1) or 0) % #MODE_LIST + 1]!
      local text = input:sub(2)
      local at = 1
      while true do
        local kind, after, name, _, attributes = raw.next(text, at, mode, if mode == "script" then "script" else "title" end)
        if kind == nil then return true, "" end
        if after <= at or after > #text + 1 then return false, ("from %d to %d"):format(at, after) end
        at = after
        Fuzz.label(kind)
        if kind == "start" then
          if name!:find("[A-Z%z \t\r\n\f]") ~= nil then return false, "the name " .. name! end
          for key, value in pairs(attributes!) do
            if key:find("[A-Z%z \t\r\n\f/>]") ~= nil or value:find("%z") ~= nil then return false, key .. "=" .. value end
          end
        end
        if kind == "end" then mode = "data" end
      end
    end,
    requires = { "text", "start", "end", "comment", "doctype", "instruction" },
  })
end

--- What [`cosmic.html`] escapes reads back as it was, in an element and in a quoted attribute.
local function fuzz_escaped_text_reads_back(): Fuzz.Target
  return Fuzz.target({
    name = "html tokens of escaped text",
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      while Fuzz.more(src, #parts, 20) do parts[#parts + 1] = Fuzz.pick(src, PIECES) end
      -- A parser writes a CR as LF, and U+FFFD for a NUL.
      return (table.concat(parts):gsub("[\r%z]", ""))
    end,
    check = function(input: string): boolean, string
      local _, _, text = raw.next(Html.raw(Html.escape(input)) .. "<p>", 1, "data", "")
      if input ~= "" and text ~= input then return false, ("text %q"):format(text) end
      local tag = "<p a=\"" .. Html.raw_attr(Html.escape_attr(input)) .. "\">"
      local _, after, _, _, attributes = raw.next(tag, 1, "data", "")
      if after ~= #tag + 1 or attributes!["a"] ~= input then return false, tag end
      return true, ""
    end,
  })
end

--- The tokens of a page of 250 KB.
local function bench_a_page_of_250_kb(b: Bench.B)
  local page = ("<li class=\"post\" id=\"p12\"><a href=\"/posts/12?a=1&amp;b=2\" title=\"A &quot;title&quot;\">Some words &amp; more" ..
    "</a><p>A paragraph of plain text with <b>bold</b> words, about as long as those of a news page are.</p></li>\n"):rep(1200)
  b.bytes = #page
  for _ = 1, b.n do
    local at = 1
    while true do
      local kind, after = raw.next(page, at, "data", "")
      if kind == nil then break end
      at = after
    end
    assert(at == #page + 1)
  end
end
