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

--- One parameter reader: tokens and quoted strings, OWS around `;` and
--- `=`, names lowercased; escapes only where asked.
local function test_params_read_tokens_and_quoted_strings()
  local params = assert(Fields.params('text/plain ; Charset = "utf-8" ;q=0.5', 11))
  assert(params["charset"] == "utf-8" and params["q"] == "0.5", tostring(params["charset"]))
  local escaped = assert(Fields.params('; a="x\\"y\\\\z"', 1, { escapes = true }))
  assert(escaped["a"] == 'x"y\\z', escaped["a"])
  local raw = assert(Fields.params('; filename="C:\\dir\\a.txt"', 1, { strict = true }))
  assert(raw["filename"] == "C:\\dir\\a.txt", raw["filename"])
  local spaced = assert(Fields.params("; name = a b ; x=1"))
  assert(spaced["name"] == "a b" and spaced["x"] == "1")
  assert(next(assert(Fields.params(""))) == nil)
end

--- Lenient reading skips what it cannot read and keeps the last of a
--- name; strict reading refuses both, and an open quote.
local function test_params_lenient_and_strict()
  local kept = assert(Fields.params("; a=1; ; level; b=2 junk;c"))
  assert(kept["a"] == "1" and kept["b"] == "2 junk" and kept["c"] == nil)
  local after_quote = assert(Fields.params('; a="x" y; b=2'))
  assert(after_quote["a"] == "x" and after_quote["b"] == "2")
  local last = assert(Fields.params("; a=1; a=3"))
  assert(last["a"] == "3")
  local open = assert(Fields.params('; a="never closed'))
  assert(open["a"] == "never closed")
  local cases: {string: string} = {
    ["; a=1; a=2"] = "names a twice", ['; a="x'] = "not closed",
    ["; =1"] = "malformed", ['; a="x" y'] = "malformed",
  }
  for text, want in pairs(cases) do
    local got, why = Fields.params(text, 1, { strict = true })
    assert(got == nil and tostring(why):find(want, 1, true) ~= nil, text .. ": " .. tostring(why))
  end
end

local function test_media_type_reads_the_essence_and_the_parameters()
  local media = Fields.media_type(' Text/HTML ; Charset="UTF-\\8" ;x=1')
  assert(media.essence == "text/html" and media.params["charset"] == "UTF-8" and media.params["x"] == "1")
  assert(Fields.media_type(nil).essence == "" and next(Fields.media_type(nil).params) == nil)
  assert(Fields.media_type("application/json;;q").essence == "application/json")
end

--- Linear time: a long run of escapes or of blanks does not retry.
local function test_params_are_linear()
  local long = '; a="' .. ('\\x'):rep(200000) .. '"'
  local params = assert(Fields.params(long, 1, { escapes = true }))
  assert(#assert(params["a"]) == 200000)
  local blanks = assert(Fields.params(";" .. (" "):rep(200000) .. "a=1"))
  assert(blanks["a"] == "1")
end

--- The one Vary merge: every line in any case folds into one, a name is
--- listed once, and `*` stands alone.
local function test_vary_merges_into_one_line()
  local h: mut {string: string | {string}} = {}
  Fields.vary(h, "Accept-Encoding")
  assert(h["Vary"] == "Accept-Encoding")
  local two: mut {string: string | {string}} = { vary = { "Cookie", "accept-encoding" }, VARY = "Origin" }
  Fields.vary(two, "Accept-Encoding, Accept")
  assert(two["VARY"] == "Origin, Cookie, accept-encoding, Accept" and two["vary"] == nil, tostring(two["VARY"]))
  local same: mut {string: string | {string}} = { Vary = "Cookie" }
  Fields.vary(same, "cookie")
  assert(same["Vary"] == "Cookie")
  local star: mut {string: string | {string}} = { Vary = "Cookie" }
  Fields.vary(star, "*")
  assert(star["Vary"] == "*")
  Fields.vary(star, "Origin")
  assert(star["Vary"] == "*")
  assert(Fields.joined({ A = "1", a = { "2", "3" } }, "a") == "1, 2, 3")
end

local function test_sendable_takes_a_token_and_a_value_without_control_bytes()
  assert(Fields.sendable("X-Id", "a b\tc"))
  assert(Fields.sendable("X-Id", { "a", "b" }))
  for _, name in ipairs({ "", "X Id", "X:Id", "X\rId", "X\nId", "X\0Id", "X\"Id" }) do
    local fine, why = Fields.sendable(name, "v")
    assert(not fine and tostring(why):find("its name is not a token", 1, true) ~= nil, name)
  end
  for _, value in ipairs({ "a\r\nX-Evil: 1", "a\nb", "a\rb", "a\0b", "a\1b", "a\127b", "a\31b" }) do
    local fine, why = Fields.sendable("X-Id", value)
    assert(not fine and tostring(why) == "header X-Id: its value holds a control byte", value)
    assert(not Fields.sendable("X-Id", { "ok", value }), value)
  end
end

local function test_escaped_leaves_what_a_url_may_hold_and_escapes_the_rest()
  local plain = "/a/%41;b=1,2?q=~*'()!$&+@:[]#f"
  assert(Fields.escaped(plain) == plain)
  assert(Fields.escaped("/a b\1\xe9?\"<>\\^`{|}") == "/a%20b%01%E9?%22%3C%3E%5C%5E%60%7B%7C%7D")
  assert(Fields.escaped("%%4%zz%4a%") == "%25%254%25zz%4a%25")
end

local function test_join_lists_values_but_cookie_pairs()
  assert(Fields.join("accept", { "a", "b" }) == "a, b")
  assert(Fields.join("cookie", { "a=1", "b=2" }) == "a=1; b=2")
  assert(Fields.join("x-one", { "v" }) == "v")
end

local function test_length_reads_digits_of_at_most_18()
  assert(Fields.length("0") == 0 and Fields.length("000") == 0 and Fields.length("0042") == 42)
  assert(Fields.length(("9"):rep(18)) == 999999999999999999)
  assert(Fields.length("0" .. ("9"):rep(18)) == 999999999999999999)
  for _, bad in ipairs({ "", " 1", "1 ", "+1", "-1", "1.0", "0x10", "1, 1", ("9"):rep(19) }) do
    assert(Fields.length(bad) == nil, bad)
  end
end

local function test_a_length_past_18_digits_is_over_every_limit()
  assert(Fields.length_or_most("0042") == 42 and Fields.length_or_most(("9"):rep(18)) == 999999999999999999)
  assert(Fields.length_or_most("1" .. ("0"):rep(18)) == math.maxinteger)
  assert(Fields.length_or_most(("9"):rep(40)) == math.maxinteger)
  for _, bad in ipairs({ "", " 1", "-1", "0x10", "1e3", "1, 1" }) do
    assert(Fields.length_or_most(bad) == nil, bad)
  end
end
