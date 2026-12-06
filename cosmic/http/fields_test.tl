local Fields = require("cosmic.http.fields")

--- A token is one or more of RFC 9110's tchar; nothing else is, a
--- non-string included.
local function test_a_token_is_tchar_only()
  for _, text in ipairs({ "gzip", "x-gzip", "GET", "!#$%&'*+-.^_`|~09az" }) do
    assert(Fields.token(text), text)
  end
  for _, text in ipairs({ "", "a b", "a;b", "a,b", "a=b", '"a"', "a\0", "é", "a/b" }) do
    assert(not Fields.token(text), text)
  end
  assert(not Fields.token(nil) and not Fields.token(7))
  assert(("text/html"):match("^(" .. Fields.TOKEN .. ")/(" .. Fields.TOKEN .. ")$") == "text")
end

--- Trim takes spaces and tabs from both ends of the whole text or of a
--- span of it, never other whitespace, in time linear in a run of them.
local function test_trim_takes_spaces_and_tabs_from_both_ends()
  assert(Fields.trim(" \t a b \t ") == "a b")
  assert(Fields.trim("") == "" and Fields.trim(" \t ") == "")
  assert(Fields.trim("\na\r") == "\na\r")
  assert(Fields.trim("x, y ,z", 3, 5) == "y")
  local run = (" "):rep(200000)
  assert(Fields.trim(run .. "a" .. run .. "b" .. run) == "a" .. run .. "b")
end

--- A qvalue is 0 to 1 with three decimals at most, in thousandths.
local function test_qvalue_reads_rfc_9110_weights()
  local cases: {string:integer} = { ["0"] = 0, ["0."] = 0, ["0.5"] = 500, ["0.05"] = 50, ["0.001"] = 1,
    ["0.000"] = 0, ["1"] = 1000, ["1."] = 1000, ["1.000"] = 1000 }
  for text, want in pairs(cases) do
    assert(Fields.qvalue(text) == want, text)
  end
  for _, text in ipairs({ "", "10", "1.5", "1.001", "0.0001", "2", ".5", "00", "-0", "0.5 ", "1e0", "+1" }) do
    assert(Fields.qvalue(text) == nil, text)
  end
end

--- The token class is exactly RFC 9110's tchar, byte by byte.
local function test_the_token_class_is_tchar_byte_by_byte()
  local tchar = "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  for b = 0, 255 do
    local c = string.char(b)
    assert(Fields.token(c) == (tchar:find(c, 1, true) ~= nil), ("byte %d"):format(b))
  end
end

--- A span past the text's end stops at its end, and an empty span is "".
local function test_trim_holds_a_span_to_the_text()
  assert(Fields.trim("text/html ", 1, 99) == "text/html")
  assert(Fields.trim("abc", 3, 2) == "")
  assert(Fields.ows(32) and Fields.ows(9) and not Fields.ows(10) and not Fields.ows(nil))
end
