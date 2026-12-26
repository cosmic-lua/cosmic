--- [`cosmic.html`]'s safe values: what each escaper makes of the bytes
--- that matter, that a safe value is opaque at run time and refused by
--- the type checker in another's place, and that `raw` and `concat`
--- hold to their types.
local Html = require("cosmic.html")
local Slots = require("cosmic.template.slots")
local Snippet = require("internal.build.snippet_fixture")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local Url = require("cosmic.url")
local Untyped = require("internal.build.untyped_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

-- A fixture reads the `cosmic.*` modules it requires out of the store,
-- which holds a test to its import closure.
local type _html = require("cosmic.html")
local Bench = require("cosmic.bench")

local type Call = function(...: any): any...

--- `value` with its type forgotten, as the checker would not let it be.
local function untyped(value: any): any
  return value
end

local function metatable_of(value: any): any
  return getmetatable(value) -- checked: any_use
end

--- Calls `f` with `...` as the checker would not allow: whatever it is
--- declared to take.
local function attempt(f: any, ...: any): boolean, any
  return pcall(f as Call, ...) -- cast: a function of the core's, called past its declaration -- checked: cast_refused
end

--- Runs the Lua `body` on `...`, for an operator the checker refuses.
local function lua(body: string, ...: any): boolean, any
  local chunk = assert(load(body))
  return pcall(chunk as Call, ...) -- cast: the chunk is untyped Lua -- checked: cast_refused
end

local function test_escape_replaces_the_five_characters()
  assert(Html.raw(Html.escape("<a href=\"x\" title='y'>&</a>")) ==
      "&lt;a href=&quot;x&quot; title=&#39;y&#39;&gt;&amp;&lt;/a&gt;")
  assert(Html.raw(Html.escape("")) == "")
  assert(Html.raw(Html.escape("plain text, 1 < 2")) == "plain text, 1 &lt; 2")
end

local function test_escape_keeps_every_other_byte()
  local kept = "plain \0\1\127 \xc3\xa9\xe2\x82\xac \xff` =/\n"
  assert(Html.raw(Html.escape(kept)) == kept)
  -- An entity already there is escaped like any text: `&` is not special
  -- by what follows it.
  assert(Html.raw(Html.escape("&amp;")) == "&amp;amp;")
end

--- Each byte `escape` and `escape_attr` change, alone at every place of a text longer than two of the
--- 32-byte steps the core scans plain text in, and two of them in one step, are found where they are.
local function test_escapes_find_each_byte_at_every_place_of_a_long_text()
  local cases: {{string}} = {
    { "&", "&amp;", "&amp;" }, { "<", "&lt;", "&lt;" }, { ">", "&gt;", "&gt;" }, { '"', "&quot;", "&quot;" },
    { "'", "&#39;", "&#39;" }, { "`", "`", "&#96;" }, { "\0", "\0", "&#0;" }, { "\31", "\31", "&#31;" },
    { "\127", "\127", "&#127;" },
  }
  for _, case in ipairs(cases) do
    local c, text, attr = case[1], case[2], case[3]
    for at = 1, 80 do
      local before, after = ("a"):rep(at - 1), ("\xc3\xa9"):rep(20)
      local s = before .. c! .. after
      assert(Html.raw(Html.escape(s)) == before .. text! .. after, "escape finds byte " .. tostring(c!:byte()) .. " at " ..
          tostring(at))
      assert(Html.raw_attr(Html.escape_attr(s)) == before .. attr! .. after, "escape_attr finds byte " ..
          tostring(c!:byte()) .. " at " .. tostring(at))
      local twice = before .. c! .. "b" .. c! .. after
      assert(Html.raw_attr(Html.escape_attr(twice)) == before .. attr! .. "b" .. attr! .. after, "two at " .. tostring(at))
      assert(Html.raw(Html.escape(twice)) == before .. text! .. "b" .. text! .. after, "two in text at " .. tostring(at))
    end
  end
  -- A long text of bytes either side of what is changed (space, `~`, `=`, `?`) comes back as it was.
  local plain = (" ~=?/;%@!#$()*+,-.:[]^_{|}\x80\xff"):rep(4)
  assert(#plain > 64 and Html.raw(Html.escape(plain)) == plain and Html.raw_attr(Html.escape_attr(plain)) == plain)
end

--- The references `escape_attr` writes for an ASCII byte: the five of
--- [`Html.escape`], the backtick, and the controls. Every other ASCII byte
--- is kept.
local ATTR_REFERENCES: {string: string} = {
  ["&"] = "&amp;", ['"'] = "&quot;", ["'"] = "&#39;", ["<"] = "&lt;", [">"] = "&gt;", ["`"] = "&#96;",
}

local function test_escape_attr_references_quotes_ampersand_brackets_backtick_and_controls()
  for byte = 0, 127 do
    local c = string.char(byte)
    local out = Html.raw_attr(Html.escape_attr(c))
    local expected = ATTR_REFERENCES[c]
    if expected == nil and (byte < 32 or byte == 127) then
      expected = "&#" .. tostring(byte) .. ";"
    end
    assert(out == (expected or c), tostring(byte) .. " became " .. out)
  end
  assert(Html.raw_attr(Html.escape_attr("a b\"c'd=e<f>g`h&i")) ==
      "a b&quot;c&#39;d=e&lt;f&gt;g&#96;h&amp;i")
  assert(Html.raw_attr(Html.escape_attr("tab\tnl\ncr\r\0")) == "tab&#9;nl&#10;cr&#13;&#0;")
end

--- A value with no byte to escape is its own escape: a path or a URL
--- reads as it is.
local function test_escape_attr_keeps_a_url_readable()
  for _, url in ipairs({ "/images/sputters.jpg", "https://example.com/a/b?c=d#e", "mailto:a@b.c", "a b",
      "x=1;y=2", "50%", "\\h" }) do
    assert(Html.raw_attr(Html.escape_attr(url)) == url, url)
  end
  assert(Html.raw_attr(Html.escape_attr("/a?b=c&d=e")) == "/a?b=c&amp;d=e")
  -- An entity already there is escaped like any text.
  assert(Html.raw_attr(Html.escape_attr("&amp;&#47;")) == "&amp;amp;&amp;#47;")
end

--- A byte of 0x80 or more passes, so a UTF-8 character is not made into
--- the characters its bytes would be as code points.
local function test_escape_attr_keeps_utf8_whole()
  local text = "caf\xc3\xa9 \xe2\x82\xac"
  assert(Html.raw_attr(Html.escape_attr(text)) == text)
  assert(Html.raw_attr(Html.escape_attr("\xff\xfe")) == "\xff\xfe")
end

local function test_trust_keeps_the_string_as_it_is()
  assert(Html.raw(Html.trust("<b>x</b>")) == "<b>x</b>")
  assert(Html.raw_attr(Html.trust_attr("a b\"")) == "a b\"")
  assert(Html.raw(Html.trust("")) == "")
end

local function test_concat_joins_in_order()
  local parts = { Html.trust("<p>"), Html.escape("a < b"), Html.trust("</p>") }
  assert(Html.raw(Html.concat(parts)) == "<p>a &lt; b</p>")
  assert(Html.raw(Html.concat({})) == "")
  local many: mut {Html.SafeHtml} = {}
  for i = 1, 500 do
    many[i] = Html.trust(tostring(i) .. ",")
  end
  assert(Html.raw(Html.concat(many)):sub(1, 8) == "1,2,3,4,")
  assert(#Html.raw(Html.concat(many)) == 1892)
end

--- Nothing but `raw` reaches the string: a safe value has no operator.
--- A table of the values given, as a sequence, with its type forgotten.
local function table_of(...: any): mut {any: any} -- declared: key_type
  local out: mut {any: any} = {} -- declared: key_type
  for index, value in ipairs({ ... }) do
    out[index] = value
  end
  return out
end

--- A table that is no sequence is refused, not read as far as `#` happens
--- to reach: a hole would drop the parts after it.
local function test_concat_refuses_a_table_that_is_no_sequence()
  local a, b = Html.trust("a"), Html.trust("b")
  local holes = table_of(a)
  holes[3] = b
  local extra = table_of(a, b)
  extra["note"] = a
  local sparse = table_of(a)
  sparse[5] = b
  local negative = table_of(a)
  negative[-1] = b
  local float = table_of(a)
  float[1.5] = b
  for name, parts in pairs({ holes = holes, extra = extra, sparse = sparse,
      negative = negative, float = float }) do
    local ok, why = attempt(Html.concat, parts)
    assert(not ok and tostring(why):find("parts is not a sequence", 1, true) ~= nil, name .. ": " .. tostring(why))
  end
  assert(Html.raw(Html.concat({ a, b })) == "ab")
end

local function test_a_safe_value_has_no_string_behavior()
  local html = untyped(Html.escape("x"))
  local attr = untyped(Html.escape_attr("x"))
  local url = untyped(Html.trust_url("x"))
  for _, value in ipairs({ html, attr, url }) do
    assert(type(value) == "userdata")
    assert(not lua("return ... .. 'y'", value))
    assert(not lua("return 'y' .. ...", value))
    assert(not lua("return #...", value))
    assert(not lua("return (...).x", value))
    assert(not lua("return (...).raw", value))
    assert(not lua("return (...) < (...)", value))
    assert(lua("return (...) == 'x'", value) and not select(2, lua("return (...) == 'x'", value))) -- checked: any_use
    assert(tostring(value):find("^cosmic%.html%.Safe%w+: ") ~= nil, tostring(value))
  end
  -- The metatable is hidden, so no program adds an operator to every value.
  assert(metatable_of(html) == false and metatable_of(attr) == false and metatable_of(url) == false)
  assert(not attempt(setmetatable, html, {})) -- checked: literal_needs_type
end

--- The raw functions and `concat` refuse a value of a type they were not
--- made for, whatever the checker saw.
local function test_the_functions_refuse_what_is_not_theirs()
  local attr = untyped(Html.escape_attr("x"))
  local html = untyped(Html.escape("x"))
  local ok, why = attempt(Html.raw, attr)
  assert(not ok and tostring(why):find("SafeHtml expected", 1, true) ~= nil, tostring(why))
  ok, why = attempt(Html.raw_attr, html)
  assert(not ok and tostring(why):find("SafeAttr expected", 1, true) ~= nil, tostring(why))
  local plains: {any} = { "x", {}, 1 } -- checked: any_use*2, literal_needs_type
  for _, plain in ipairs(plains) do
    assert(not attempt(Html.raw, plain))
    assert(not attempt(Html.raw_attr, plain))
  end
  local mixed: {any} = { Html.trust("a"), attr } -- checked: any_use
  ok, why = attempt(Html.concat, mixed)
  assert(not ok and tostring(why):find("element 2 is not a SafeHtml", 1, true) ~= nil, tostring(why))
  ok, why = attempt(Html.concat, { "a" })
  assert(not ok and tostring(why):find("element 1 is not a SafeHtml", 1, true) ~= nil, tostring(why))
  assert(not attempt(Html.concat, "a"))
  assert(not attempt(Html.trust, 1))
  assert(not attempt(Html.trust_attr, {})) -- checked: literal_needs_type
  local url = untyped(Html.trust_url("x"))
  for _, other in ipairs({ html, attr }) do
    ok, why = attempt(Html.raw_url, other)
    assert(not ok and tostring(why):find("SafeUrl expected", 1, true) ~= nil, tostring(why))
  end
  assert(not attempt(Html.raw, url) and not attempt(Html.raw_attr, url))
  local urls: {any} = { Html.trust("a"), url } -- checked: any_use
  assert(not attempt(Html.concat, urls))
  assert(not attempt(Html.raw_url, "x"))
  assert(not attempt(Html.href, {})) -- checked: literal_needs_type
  assert(not attempt(Html.trust_url, {})) -- checked: literal_needs_type
end

--- A resource URL is a type of its own: a SafeUrl, which `href` makes from
--- data, is not one, and its raw function takes nothing else.
local function test_a_resource_url_is_made_by_trust_resource_url_alone()
  local resource = Html.trust_resource_url("/static/app.js")
  assert(Html.raw_resource_url(resource) == "/static/app.js")
  local url = untyped(Html.href("https://example.com/x.js"))
  local ok, why = attempt(Html.raw_resource_url, url)
  assert(not ok and tostring(why):find("SafeResourceUrl expected", 1, true) ~= nil, tostring(why))
  assert(not attempt(Html.raw_url, untyped(resource)))
  assert(not attempt(Html.raw_resource_url, "x"))
  local table_value: {string} = {}
  assert(not attempt(Html.trust_resource_url, table_value))
  assert(metatable_of(untyped(resource)) == false)
end

--- A selector and a trigger are types of their own, and a trigger has no public door.
local function test_a_selector_and_a_trigger_are_types_of_their_own()
  local selector = Html.trust_selector("closest tr")
  assert(Html.raw_selector(selector) == "closest tr")
  assert(not attempt(Html.raw_trigger, untyped(selector)) and not attempt(Html.raw_attr, untyped(selector)))
  assert(not attempt(Html.raw_selector, untyped(Html.trust_attr("p"))) and not attempt(Html.raw_selector, "p"))
  assert(metatable_of(untyped(selector)) == false)
  assert(Slots.filled(selector) and not Slots.filled(Html.trust_selector("")))
end

--- Each slot function writes what the escapers it stands for write, over every byte and the values they judge whole.
local function test_a_slot_function_is_its_escapers_with_no_safe_value_between()
  local values: mut {string} = { "", ".", "..", "javascript:x", "//h", "/a?b=c&d", "https://h/`'", "mailto:a@b", " /a",
    "caf\u{e9}\u{a0}", ("a<b "):rep(40), "-", "-1", "12" }
  for byte = 0, 255 do
    values[#values + 1] = string.char(byte)
    values[#values + 1] = "x" .. string.char(byte) .. "y"
  end
  for _, v in ipairs(values) do
    local text, attr = Html.raw(Html.escape(v)), Html.raw_attr(Html.escape_attr(v))
    assert(Slots.text(v) == text and Slots.plain(v) == text and Slots.attr(v) == attr, v)
    assert(Slots.url(v) == Html.raw_attr(Html.escape_attr(Html.raw_url(Html.href(v)))), v)
    assert(Slots.local_url(v) == Html.raw_attr(Html.escape_attr(Html.raw_url(Html.local_href(v)))), v)
    assert(Slots.url_part(v) == Html.raw(Html.escape(Html.raw_url_part(Html.url_part(v)))), v)
    assert(Slots.css(v) == Html.raw_attr(Html.escape_css_attr(v)), v)
    -- A safe value's own text: taken as it is where it is markup, escaped where it is not.
    assert(Slots.text(Html.trust(v)) == v and Slots.attr(Html.trust_attr(v)) == v, v)
    assert(Slots.url(Html.trust_url(v)) == attr and Slots.local_url(Html.trust_url(v)) == attr, v)
    assert(Slots.resource_url(Html.trust_resource_url(v)) == attr and Slots.selector(Html.trust_selector(v)) == attr, v)
  end
  for _, n in ipairs({ 0, -7, 1.5, 1e100, 2.0, math.huge, math.mininteger }) do
    local text = tostring(n)
    assert(Slots.text(n) == text and Slots.plain(n) == text and Slots.attr(n) == text, text)
    assert(Slots.url_part(n) == Html.raw_url_part(Html.url_part(n)) and Slots.css(n) == Html.raw_attr(Html.escape_css_attr(n)), text)
  end
  assert(Slots.url_part(Html.url_query({ { name = "a", value = "b" }, { name = "c", value = "d" } })) == "a=b&amp;c=d")
  assert(Slots.json((assert(Html.json({ "<'" })))) == Html.raw(Html.escape("[\"<'\"]")))
end

--- A value of another place's type, or of none, raises: nothing is written for it.
local function test_a_slot_function_refuses_a_value_of_another_type()
  local safe: {string: any} = { text = untyped(Html.trust("x")), attr = untyped(Html.trust_attr("x")),
    url = untyped(Html.trust_url("x")), url_part = untyped(Html.url_part("x")), json = untyped(assert(Html.json("x"))),
    resource_url = untyped(Html.trust_resource_url("x")), selector = untyped(Html.trust_selector("x")) }
  local slots: {string: any} = { text = untyped(Slots.text), plain = untyped(Slots.plain), attr = untyped(Slots.attr),
    url = untyped(Slots.url), local_url = untyped(Slots.local_url), url_part = untyped(Slots.url_part),
    css = untyped(Slots.css), json = untyped(Slots.json), resource_url = untyped(Slots.resource_url),
    selector = untyped(Slots.selector), trigger = untyped(Slots.trigger) }
  for name, slot in pairs(slots) do
    local own = if name == "local_url" then "url" else name end
    for kind, value in pairs(safe) do
      assert(attempt(slot, value) == (kind == own), name .. " of " .. kind)
    end
    local nothing: {any} = {}
    assert(not attempt(slot, nothing) and not attempt(slot, nil) and not attempt(slot, true), name)
  end
end

--- `filled` is what a template's `{{if}}` holds of.
local function test_filled_is_false_of_nil_false_an_empty_string_and_an_empty_table()
  local empty: {string} = {}
  assert(not Slots.filled(nil) and not Slots.filled(false) and not Slots.filled("") and not Slots.filled(empty))
  local map: {string: integer} = { a = 1 }
  assert(Slots.filled(true) and Slots.filled(0) and Slots.filled("x") and Slots.filled({ "a" }) and Slots.filled(map))
  assert(not Slots.filled(Html.trust("")) and not Slots.filled(Html.escape_attr("")))
  assert(Slots.filled(Html.trust("<b>")) and Slots.filled(Html.href("/a")))
  assert(not Slots.filled(Html.trust_resource_url("")) and Slots.filled(Html.trust_resource_url("/a.js")))
end

--- What `href` makes of `input`, as a table of (input, allowed)
--- pairs: `allowed` is whether the text
--- must come back as it went in, and false that it must be `about:invalid`.
local record UrlCase
  input: string
  allowed: boolean
end

local URL_CASES <const>: {UrlCase} = {
  -- Schemes a browser would run.
  { input = "javascript:alert(1)", allowed = false },
  { input = "JaVaScRiPt:alert(1)", allowed = false },
  { input = " javascript:alert(1)", allowed = false },
  { input = "javascript:alert(1) ", allowed = false },
  { input = "java\tscript:alert(1)", allowed = false },
  { input = "java\nscript:alert(1)", allowed = false },
  { input = "java\rscript:alert(1)", allowed = false },
  { input = "\x01javascript:alert(1)", allowed = false },
  { input = "\0javascript:alert(1)", allowed = false },
  { input = "\x1fjavascript:alert(1)", allowed = false },
  { input = "\x7fjavascript:alert(1)", allowed = false },
  { input = "j\x7favascript:alert(1)", allowed = false },
  { input = "javascript\t:alert(1)", allowed = false },
  { input = "data:text/html,<script>alert(1)</script>", allowed = false },
  { input = "vbscript:msgbox(1)", allowed = false },
  { input = "file:///etc/passwd", allowed = false },
  { input = "ftp://host/", allowed = false },
  { input = "about:blank", allowed = false },
  { input = "httpx://ok", allowed = false },
  { input = "xhttp://ok", allowed = false },
  { input = "http+x://ok", allowed = false },
  { input = "h\xc3\xa9ttp://ok", allowed = false },
  -- Not a scheme, but a colon before any slash: refused, though a browser
  -- would read these as relative paths.
  { input = "%6Aavascript:alert(1)", allowed = false },
  { input = "1a:b", allowed = false },
  { input = "-a:b", allowed = false },
  { input = ":b", allowed = false },
  { input = "a b:c", allowed = false },
  { input = "path:with:colons/after", allowed = false },
  { input = "java script:alert(1)", allowed = false },
  -- A host without a scheme.
  { input = "//evil.com", allowed = false },
  { input = "\\\\evil.com", allowed = false },
  { input = "/\\evil.com", allowed = false },
  { input = "\\/evil.com", allowed = false },
  { input = "//", allowed = false },
  -- What passes.
  { input = "https://ok", allowed = true },
  { input = "HTTPS://ok", allowed = true },
  { input = "http://ok/a?b=c#d", allowed = true },
  { input = "HtTp://ok", allowed = true },
  { input = "mailto:a@b", allowed = true },
  { input = "MAILTO:a@b?subject=x y", allowed = true },
  { input = "http:relative", allowed = true },
  { input = "https:", allowed = true },
  -- An absolute http(s) URL may name any host, with slashes either way.
  { input = "http:\\\\h", allowed = true },
  { input = "https:\\\\h", allowed = true },
  { input = "http:evil.com", allowed = true },
  { input = "/path?q=1#f", allowed = true },
  { input = "/path:with:colons", allowed = true },
  { input = "a/b:c", allowed = true },
  { input = "a?b:c", allowed = true },
  { input = "?x:y", allowed = true },
  { input = "#x:y", allowed = true },
  { input = "#", allowed = true },
  { input = "", allowed = true },
  { input = "relative", allowed = true },
  { input = "./a:b", allowed = true },
  { input = "../a", allowed = true },
  { input = "/", allowed = true },
  { input = "/a//b", allowed = true },
  { input = "\\", allowed = true },
  { input = "\\a", allowed = true },
  { input = "a\\b", allowed = true },
  { input = "a b", allowed = true },
  { input = "http://caf\xc3\xa9/\xff", allowed = true },
  -- A no-break space is no space a browser strips; the text is refused
  -- because its first byte is not a letter, with a colon ahead of any slash.
  { input = "\xc2\xa0javascript:x", allowed = false },
  { input = "/\t", allowed = false },
  { input = "/\x01/", allowed = false },
  { input = "http://a\0b", allowed = false },
  { input = "a\0b", allowed = false },
}

local function test_href_allows_what_a_browser_would_take_for_safe()
  for _, case in ipairs(URL_CASES) do
    local input, allowed = case.input, case.allowed
    local out = Html.raw_url(Html.href(input))
    if allowed then
      assert(out == input, ("%q was changed to %q"):format(input, out))
    else
      assert(out == "about:invalid", ("%q was let through as %q"):format(input, out))
    end
  end
end

local function test_href_does_not_escape_the_url()
  assert(Html.raw_url(Html.href("/a?b=c&d=\"e\"<f>")) == "/a?b=c&d=\"e\"<f>")
  assert(Html.raw_attr(Html.escape_attr(Html.raw_url(Html.href("/a?b=c&d")))) == "/a?b=c&amp;d")
end

local function test_trust_url_keeps_the_string_as_it_is()
  assert(Html.raw_url(Html.trust_url("javascript:x")) == "javascript:x")
  assert(Html.raw_url(Html.trust_url("")) == "")
end

--- Compiles `source` as a module of its own: true, or false and what the
--- checker refused.
local function compiles(source: string): boolean, string
  return Snippet.compiles(source)
end

local function part_of(s: string | number): string
  return Html.raw_url_part(Html.url_part(s))
end

--- Every byte, at each place of texts around the 32 bytes the escapers read
--- at a step, is written as it is alone, and what is around it is kept.
local function test_escapes_do_not_depend_on_where_a_byte_stands()
  local named: {string: string} = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;", ['"'] = "&quot;", ["'"] = "&#39;" }
  for b = 0, 255 do
    local c = string.char(b)
    local text = named[c] or c
    local control = b < 32 or b == 127 or c == "`"
    local attribute = if control then "&#" .. tostring(b) .. ";" else text end
    for _, before in ipairs({ 0, 1, 30, 31, 32, 33, 63, 64 }) do
      for _, after in ipairs({ 0, 1, 31, 32, 40 }) do
        local head, tail = ("h"):rep(before), ("t"):rep(after)
        assert(Html.raw(Html.escape(head .. c .. tail)) == head .. text .. tail, tostring(b))
        assert(Html.raw_attr(Html.escape_attr(head .. c .. tail)) == head .. attribute .. tail, tostring(b))
      end
    end
    -- A text of nothing but the byte grows the most a text can.
    assert(Html.raw(Html.escape(c:rep(5000))) == text:rep(5000), tostring(b))
    assert(Html.raw_attr(Html.escape_attr(c:rep(5000))) == attribute:rep(5000), tostring(b))
  end
end

--- Strings from a fixed generator, spread over every byte, so the
--- agreement tests need no random source and name the same inputs each run.
local function sample_strings(count: integer): {string}
  local strings: mut {string} = {}
  local state = 12345
  for _ = 1, count do
    local bytes: mut {string} = {}
    for _ = 1, state % 9 do
      state = (state * 1103515245 + 12345) % 2147483648
      bytes[#bytes + 1] = string.char((state >> 8) % 256)
    end
    state = (state * 1103515245 + 12345) % 2147483648
    strings[#strings + 1] = table.concat(bytes)
  end
  return strings
end

local function test_url_part_keeps_the_unreserved_set_and_escapes_the_rest()
  assert(part_of("AZaz09-._~") == "AZaz09-._~")
  assert(part_of("") == "")
  assert(part_of("a b/c?d#e&f=g+h:i@j%k\\l") == "a%20b%2Fc%3Fd%23e%26f%3Dg%2Bh%3Ai%40j%25k%5Cl")
  assert(part_of("\0\n\127\xc3\xa9\xff") == "%00%0A%7F%C3%A9%FF")
end

local function test_url_part_writes_a_number_as_tostring_does()
  assert(part_of(7) == "7")
  assert(part_of(-7) == "-7")
  assert(part_of(1.5) == "1.5")
  assert(part_of(1e100) == "1e%2B100")
  assert(part_of(math.huge) == "inf")
  assert(part_of(math.mininteger) == tostring(math.mininteger))
end

local function test_url_part_agrees_with_url_escape_on_every_byte_and_many_strings()
  for byte = 0, 255 do
    local c = string.char(byte)
    if c ~= "." then
      assert(part_of(c) == Url.escape(c), "byte " .. tostring(byte))
    end
  end
  for _, text in ipairs(sample_strings(500)) do
    if text ~= "." and text ~= ".." then
      assert(part_of(text) == Url.escape(text), ("%q"):format(text))
    end
  end
end

local function test_url_part_writes_a_whole_dot_segment_with_its_percent_escaped()
  assert(part_of(".") == "%252E")
  assert(part_of("..") == "%252E%252E")
  -- Only the whole value is a dot segment; the rest is escaped as ever.
  for _, text in ipairs({ "...", ".a", "a.", "a..", "..a", " .", "%2e", "%2e%2e", "./", "" }) do
    assert(part_of(text) == Url.escape(text), text)
  end
  assert(assert(Url.unescape(part_of(".."))) == "%2E%2E")
end

local function test_url_part_refuses_a_value_that_is_not_text()
  local others: {any} = { {}, true, false, Html.escape("x") } -- checked: any_use*3, literal_needs_type
  for _, other in ipairs(others) do
    local ok, why = attempt(Html.url_part, other)
    assert(not ok and tostring(why):find("string or number expected", 1, true) ~= nil, tostring(why))
  end
  assert(not attempt(Html.url_part))
end

local function test_url_query_joins_escaped_pairs_in_order()
  local query = Html.url_query({ { name = "q", value = "a b" }, { name = "tag", value = "x&y" }, { name = "tag", value = "z=1" } })
  assert(Html.raw_url_part(query) == "q=a%20b&tag=x%26y&tag=z%3D1")
  assert(Html.raw_url_part(Html.url_query({})) == "")
  assert(Html.raw_url_part(Html.url_query({ { name = "", value = "" } })) == "=")
  assert(Html.raw_url_part(Html.url_query({ { name = "a&b=c", value = "\xc3\xa9" } })) == "a%26b%3Dc=%C3%A9")
  -- A dot segment is about a path; in a query a dot is a dot.
  assert(Html.raw_url_part(Html.url_query({ { name = ".", value = ".." } })) == ".=..")
end

-- Html.url_query called past its declaration, as a caller the checker
-- does not see; not a tail call, so a raise blames this file.
local function attempt_query(given: any): Html.SafeUrlPart
  local part = (Html.url_query as function(any): Html.SafeUrlPart)(given) -- checked: cast_refused
  return part
end

--- A pair whose name or value is not a string, which only a caller past
--- the checker passes, raises and blames that caller.
local function test_url_query_raises_for_a_pair_that_is_not_two_strings()
  local cases: {any} = {
    untyped({ { name = "a" } }), untyped({ { name = "a", value = 1 } }),
    untyped({ { name = 1, value = "a" } }),
  }
  for _, given in ipairs(cases) do
    local ok, why = pcall(function() local _ = attempt_query(given) end)
    assert(not ok and tostring(why):find("is not two strings", 1, true) ~= nil, tostring(why))
    assert(tostring(why):find("^cosmic%.html_test:%d+: ") ~= nil, tostring(why))
  end
  local ok, why = pcall(function()
    local _ = attempt_query(untyped({ { name = "a", value = "b" }, { name = "c" } }))
  end)
  assert(not ok and tostring(why):find("html: pair 2 is not two strings (a Url.Pair's name and value)", 1, true) ~= nil,
    tostring(why))
end

local function test_raw_url_part_holds_to_its_type()
  local html = untyped(Html.escape("x"))
  local url = untyped(Html.trust_url("x"))
  local part = untyped(Html.url_part("x"))
  for _, other in ipairs({ html, url }) do
    local ok, why = attempt(Html.raw_url_part, other)
    assert(not ok and tostring(why):find("SafeUrlPart expected", 1, true) ~= nil, tostring(why))
  end
  assert(not attempt(Html.raw_url_part, "x"))
  assert(not attempt(Html.raw_url, part) and not attempt(Html.raw, part) and not attempt(Html.raw_attr, part))
  assert(type(part) == "userdata" and metatable_of(part) == false)
  assert(not lua("return ... .. 'y'", part))
end

local LOCAL_CASES <const>: {UrlCase} = {
  { input = "/a/b?c=d#e", allowed = true },
  { input = "a/b", allowed = true },
  { input = "?x:y", allowed = true },
  { input = "#x:y", allowed = true },
  { input = "/a:b", allowed = true },
  { input = "", allowed = true },
  { input = "caf\xc3\xa9/ x", allowed = true },
  { input = "https://example.com/", allowed = false },
  { input = "http:evil.com", allowed = false },
  { input = "mailto:a@b", allowed = false },
  { input = "javascript:alert(1)", allowed = false },
  { input = "a:b", allowed = false },
  { input = ":x", allowed = false },
  { input = "//host/x", allowed = false },
  { input = "\\\\host", allowed = false },
  { input = "/\\host", allowed = false },
  { input = "\\/host", allowed = false },
  { input = " /a", allowed = false },
  { input = "/a ", allowed = false },
  { input = "/a\tb", allowed = false },
  { input = "/a\nb", allowed = false },
  { input = "/a\0b", allowed = false },
  { input = "/a\127b", allowed = false },
}

local function test_local_href_lets_only_a_relative_reference_through()
  for _, case in ipairs(LOCAL_CASES) do
    local input, allowed = case.input, case.allowed
    local out = Html.raw_url(Html.local_href(input))
    if allowed then
      assert(out == input, ("%q was changed to %q"):format(input, out))
    else
      assert(out == "about:invalid", ("%q was let through as %q"):format(input, out))
    end
  end
  assert(not attempt(Html.local_href, {})) -- checked: literal_needs_type
end

--- One byte of `s`, at `i`, as the plan escapes it.
local function css_escape_byte(s: string, i: integer): string
  local c = s:sub(i, i)
  local byte = String.byte_at(s, i)
  local leading_digit = c:find("^%d$") and (i == 1 or (i == 2 and s:sub(1, 1) == "-"))
  if byte == 0 then
    return "\xef\xbf\xbd"
  elseif byte >= 128 or (c:find("^[%w_-]$") ~= nil and leading_digit ~= true and not (c == "-" and #s == 1)) then
    return c
  else
    return ("\\%x "):format(byte)
  end
end

--- The code point of each space JavaScript's `trim` takes off, past
--- ASCII, and of the line and paragraph separators.
local JS_SPACE_CODES <const>: {integer} = {
  0xa0, 0x1680, 0x180e, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009,
  0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff,
}
--- Their UTF-8.
local JS_SPACES <const>: mut {string} = {}
for _, code in ipairs(JS_SPACE_CODES) do
  local space = utf8.char(code)
  JS_SPACES[#JS_SPACES + 1] = space
end

--- `CSS.escape` as the plan for [`Html.escape_css_attr`] states it, written
--- on its own: a leading digit (or one after a leading `-`), a lone `-`
--- and every ASCII byte but a letter, digit, `-` and `_` is a hex escape
--- ending in a space, and NUL is U+FFFD. A space in `JS_SPACE_CODES` is a hex
--- escape too, which htmx's trim of a selector piece cannot take off.
local function css_escape(s: string): string
  local out: mut {string} = {}
  local i = 1
  while i <= #s do
    local spaced = false
    for _, code in ipairs(JS_SPACE_CODES) do
      local space = utf8.char(code)
      if s:sub(i, i + #space - 1) == space then
        out[#out + 1] = ("\\%x "):format(code)
        i = i + #space
        spaced = true
        break
      end
    end
    if not spaced then
      out[#out + 1] = css_escape_byte(s, i)
      i = i + 1
    end
  end
  return table.concat(out)
end

--- Reads CSS escapes as a parser does: `\` and one to six hex digits and
--- an optional single space is that code point, `\` and any other
--- character is that character.
local function css_unescape(plain: string): string
  local out: mut {string} = {}
  local i = 1
  while i <= #plain do
    local c = plain:sub(i, i)
    if c ~= "\\" then
      out[#out + 1] = c
      i = i + 1
    else
      local hex = plain:match("^%x%x?%x?%x?%x?%x?", i + 1)
      if hex then
        out[#out + 1] = utf8.char(tonumber(hex, 16) as integer) -- checked: cast_refused
        i = i + 1 + #hex
        if plain:sub(i, i) == " " then
          i = i + 1
        end
      else
        out[#out + 1] = plain:sub(i + 1, i + 1)
        i = i + 2
      end
    end
  end
  return table.concat(out)
end

local function css_attr_of(s: string | number): string
  return Html.raw_attr(Html.escape_css_attr(s))
end

local function test_escape_css_attr_escapes_what_a_selector_would_read()
  assert(css_attr_of("row") == "row")
  assert(css_attr_of("x, body") == "x\\2c \\20 body")
  assert(css_attr_of("a.b#c") == "a\\2e b\\23 c")
  assert(css_attr_of("row-123") == "row-123")
  assert(css_attr_of("a_b") == "a_b")
  assert(css_attr_of("123") == "\\31 23")
  assert(css_attr_of("-1") == "-\\31 ")
  assert(css_attr_of("-") == "\\2d ")
  assert(css_attr_of("--") == "--")
  assert(css_attr_of("a\0b") == "a\xef\xbf\xbdb")
  assert(css_attr_of("\1\127") == "\\1 \\7f ")
  assert(css_attr_of("caf\xc3\xa9") == "caf\xc3\xa9")
  assert(css_attr_of(42) == "\\34 2")
  assert(css_attr_of("") == "")
  -- A space that htmx's trim of a selector piece takes off is escaped.
  assert(css_attr_of("row\u{a0}") == "row\\a0 ")
  assert(css_attr_of("a\u{2028}b\u{feff}") == "a\\2028 b\\feff ")
  assert(css_attr_of("\u{3000}") == "\\3000 ")
  assert(css_attr_of("\u{2010}") == "\u{2010}", "a hyphen is no space")
end

--- Outputs of `CSS.escape` written down from the CSSOM specification, not
--- computed here. `escape_css_attr` always writes a hex escape and its
--- space where `CSS.escape` writes a backslash and the character (`\-`,
--- `\ `, `\.`): the two read as the same text, which is what this checks,
--- and the hex form needs no case for where the character stands. A hex
--- escape's space also keeps a following literal space a combinator.
local function test_escape_css_attr_reads_as_the_spec_css_escape()
  local record Escaped
    input: string
    expected: string
  end
  local spec: {Escaped} = {
    { input = "0a", expected = "\\30 a" },
    { input = "-", expected = "\\-" },
    { input = "-0", expected = "-\\30 " },
    { input = "--", expected = "--" },
    { input = "a b", expected = "a\\ b" },
    { input = "a.b", expected = "a\\.b" },
    { input = "x, body", expected = "x\\,\\ body" },
    { input = "\1", expected = "\\1 " },
    { input = "\127", expected = "\\7f " },
    { input = "a\0b", expected = "a\xef\xbf\xbdb" },
    { input = "caf\xc3\xa9", expected = "caf\xc3\xa9" },
    { input = "a_b-c", expected = "a_b-c" },
  }
  for _, case in ipairs(spec) do
    local input, expected = case.input, case.expected
    assert(css_unescape(css_attr_of(input)) == css_unescape(expected), ("%q"):format(input))
    assert(css_unescape(expected) == css_unescape(css_escape(input)), ("%q"):format(input))
  end
  -- The one place the text differs: CSS.escape's `\-` and `\ ` are not hex.
  assert(css_attr_of("-") == "\\2d ")
  assert(css_attr_of("a b") == "a\\20 b")
end

local function test_escape_css_attr_is_css_escape_then_escape_attr()
  for byte = 0, 255 do
    for _, text in ipairs({ string.char(byte), "a" .. string.char(byte), "-" .. string.char(byte),
        string.char(byte) .. "1" }) do
      assert(css_attr_of(text) == Html.raw_attr(Html.escape_attr(css_escape(text))), ("%q"):format(text))
    end
  end
  for _, text in ipairs(sample_strings(500)) do
    assert(css_attr_of(text) == Html.raw_attr(Html.escape_attr(css_escape(text))), ("%q"):format(text))
  end
  for _, space in ipairs(JS_SPACES) do
    for _, text in ipairs({ space, "a" .. space, space .. "1", "x" .. space .. space, space:sub(1, 2) }) do
      assert(css_attr_of(text) == Html.raw_attr(Html.escape_attr(css_escape(text))), ("%q"):format(text))
    end
  end
end

local function test_escape_css_attr_refuses_a_value_that_is_not_text()
  local others: {any} = { {}, true, Html.escape("x") } -- checked: any_use*2, literal_needs_type
  for _, other in ipairs(others) do
    assert(not attempt(Html.escape_css_attr, other))
  end
end

local function test_json_holds_the_encoded_value()
  local json = (assert(Html.json({ id = 7, kind = "note" })))
  local text = Html.raw_json(json)
  assert(text == '{"id":7,"kind":"note"}' or text == '{"kind":"note","id":7}', text)
  assert(Html.raw_json((assert(Html.json("a\"b<c>&'")))) == '"a\\"b<c>&\'"')
  assert(Html.raw_json((assert(Html.json(nil)))) == "null")
  assert(Html.raw_json((assert(Html.json({ "x", 1, true })))) == '["x",1,true]')
  -- The text is JSON, not attribute text: the slot escapes it.
  assert(Html.raw(Html.escape(Html.raw_json((assert(Html.json({ a = "b" })))))) == "{&quot;a&quot;:&quot;b&quot;}")
end

local function test_json_names_what_it_cannot_encode()
  local json, why = Html.json({ users = { { name = print } } })
  assert(json == nil and why.message:find("/users/0/name", 1, true) ~= nil, tostring(why))
  local nan, nan_why = Html.json(0 / 0)
  assert(nan == nil and nan_why.message ~= "")
  local cycle: mut {string: any} = {}
  Untyped.put(cycle, "me", cycle)
  local cyclic, cyclic_why = Html.json(cycle)
  assert(cyclic == nil and cyclic_why.message ~= "")
  local bytes, bytes_why = Html.json("\xff")
  assert(bytes == nil and bytes_why.message ~= "")
end

local function test_json_text_wraps_only_text_that_is_json()
  assert(Html.raw_json((assert(Html.json_text(' {"a": [1, 2]} ')))) == ' {"a": [1, 2]} ')
  for _, text in ipairs({ "", "{", "{'a':1}", "<script>", "1 2", "alert(1)" }) do
    local json, why = Html.json_text(text)
    assert(json == nil and why.message ~= "", text)
  end
end

local function test_json_has_no_unchecked_door_and_holds_to_its_type()
  local html_module: {string: any} = Html as {string: any} -- checked: cast_refused
  assert(html_module.trust_json == nil and html_module.trust_json_text == nil) -- checked: map_field*2
  local json = untyped((assert(Html.json(1))))
  assert(type(json) == "userdata" and metatable_of(json) == false)
  assert(not lua("return ... .. 'y'", json))
  for _, other in ipairs({ untyped(Html.escape("1")), untyped(Html.url_part("1")), "1", 1 }) do
    local ok, why = attempt(Html.raw_json, other)
    assert(not ok and tostring(why):find("SafeJson expected", 1, true) ~= nil, tostring(why))
  end
  assert(not attempt(Html.raw, json) and not attempt(Html.raw_attr, json) and not attempt(Html.raw_url_part, json))
end

local function test_url_parts_and_json_type_check_where_they_belong()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local part: Html.SafeUrlPart = Html.url_part("a")
local json = (assert(Html.json({ a = 1 })))
local as_json: Html.SafeJson = json
local url: Html.SafeUrl = Html.local_href("/a")
return Html.raw_url_part(part) .. Html.raw_json(as_json) .. Html.raw_url(url)
]])
  assert(ok, trouble)
  local record Forged
    name: string
    source: string
    says: string
  end
  local forged_cases: {Forged} = {
    { name = "part-string",
      source = 'local f: Html.SafeUrlPart = "a"\nreturn Html.raw_url_part(f)',
      says = "SafeUrlPart" },
    { name = "part-table",
      source = 'local f: Html.SafeUrlPart = {}\nreturn Html.raw_url_part(f)',
      says = "`html.SafeUrlPart`" },
    { name = "json-string", source = 'local f: Html.SafeJson = "{}"\nreturn Html.raw_json(f)', says = "SafeJson" },
    { name = "json-table",
      source = 'local f: Html.SafeJson = {}\nreturn Html.raw_json(f)',
      says = "`html.SafeJson`" },
    { name = "url-for-part", source = 'return Html.raw_url_part(Html.href("/a"))', says = "`html.SafeUrl`" },
    { name = "part-for-url", source = 'return Html.raw_url(Html.url_part("a"))', says = "`html.SafeUrlPart`" },
    { name = "json-for-attr",
      source = 'local j = assert(Html.json({}))\nreturn Html.raw_attr(j)',
      says = "`html.SafeJson`" },
    { name = "json-for-html",
      source = 'return Html.raw(Html.escape("a")) .. Html.raw_json(Html.escape("a"))',
      says = "`html.SafeHtml`" },
    { name = "part-concat", source = 'return Html.url_part("a") .. "b"', says = "`..` takes strings" },
  }
  for _, case in ipairs(forged_cases) do
    ok, trouble = compiles('local Html = require("cosmic.html")\n' .. case.source .. "\n")
    assert(not ok, case.name .. " type-checked")
    assert(trouble:find(case.says, 1, true), case.name .. ": " .. trouble)
  end
end

local function test_safe_values_type_check_where_they_belong()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local text: Html.SafeHtml = Html.escape("a")
local attr: Html.SafeAttr = Html.escape_attr("a")
local both: Html.SafeHtml = Html.concat({ text, Html.trust("<br>") })
return Html.raw(both) .. Html.raw_attr(attr)
]])
  assert(ok, trouble)
end

local function test_a_table_literal_is_no_safe_value()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local forged: Html.SafeHtml = { raw = "<script>" }
return Html.raw(forged)
]])
  assert(not ok, "a table literal was taken for a SafeHtml")
  assert(trouble:find("a userdata record (literal_shape)", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
local forged: Html.SafeAttr = {}
return Html.raw_attr(forged)
]])
  assert(not ok, "a table literal was taken for a SafeAttr")
  assert(trouble:find("`html.SafeAttr`", 1, true), trouble)
end

local function test_a_string_is_no_safe_value()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local forged: Html.SafeHtml = "<script>"
return Html.raw(forged)
]])
  assert(not ok, "a string was taken for a SafeHtml")
  assert(trouble:find("SafeHtml", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.concat({ "<script>" })
]])
  assert(not ok, "a string was taken for a SafeHtml in concat")
  assert(trouble:find("SafeHtml", 1, true), trouble)
end

local function test_one_safe_type_is_no_other()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local attr: Html.SafeAttr = Html.escape_attr("a")
local as_html: Html.SafeHtml = attr
return Html.raw(as_html)
]])
  assert(not ok, "a SafeAttr was taken for a SafeHtml")
  assert(trouble:find("`html.SafeAttr`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.raw_attr(Html.escape("a"))
]])
  assert(not ok, "a SafeHtml was taken for a SafeAttr")
  assert(trouble:find("`html.SafeHtml`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.concat({ Html.escape_attr("a") })
]])
  assert(not ok, "a SafeAttr was joined as SafeHtml")
  assert(trouble:find("`html.SafeAttr`", 1, true) and trouble:find("`html.SafeHtml`", 1, true), trouble)
end

--- A safe value does not concatenate or print as a string.
local function test_a_safe_value_is_no_string_to_the_checker()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.escape("a") .. "b"
]])
  assert(not ok, "a SafeHtml was concatenated as a string")
  assert(trouble:find("`..` takes strings", 1, true) and trouble:find("SafeHtml", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
local s: string = Html.escape("a")
return s
]])
  assert(not ok, "a SafeHtml was taken for a string")
  assert(trouble:find("SafeHtml", 1, true), trouble)
end

local function test_a_safe_url_is_no_other_safe_type()
  local ok, trouble = compiles([[
local Html = require("cosmic.html")
local url: Html.SafeUrl = Html.href("/a")
return Html.raw_url(url) .. Html.raw_url(Html.trust_url("b"))
]])
  assert(ok, trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
local url: Html.SafeUrl = Html.href("/a")
local as_html: Html.SafeHtml = url
return Html.raw(as_html)
]])
  assert(not ok, "a SafeUrl was taken for a SafeHtml")
  assert(trouble:find("`html.SafeUrl`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.raw_attr(Html.href("/a"))
]])
  assert(not ok, "a SafeUrl was taken for a SafeAttr")
  assert(trouble:find("`html.SafeUrl`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.raw_url(Html.escape_attr("a"))
]])
  assert(not ok, "a SafeAttr was taken for a SafeUrl")
  assert(trouble:find("`html.SafeAttr`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
local forged: Html.SafeUrl = {}
return Html.raw_url(forged)
]])
  assert(not ok, "a table literal was taken for a SafeUrl")
  assert(trouble:find("`html.SafeUrl`", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
local forged: Html.SafeUrl = "javascript:x"
return Html.raw_url(forged)
]])
  assert(not ok, "a string was taken for a SafeUrl")
  assert(trouble:find("SafeUrl", 1, true), trouble)
  ok, trouble = compiles([[
local Html = require("cosmic.html")
return Html.href("/a") .. "b"
]])
  assert(not ok, "a SafeUrl was concatenated as a string")
  assert(trouble:find("`..` takes strings", 1, true) and trouble:find("SafeUrl", 1, true), trouble)
end

--- Benches. Text with nothing to escape, and markup that needs it, as text and as an attribute.
local BENCH_PLAIN <const> = string.rep("The quick brown fox jumps over the lazy dog. ", 1000)
local BENCH_TAGGED <const> = string.rep("<a href=\"x?a=1&b=2\">Tom & 'Jerry'</a> ", 1000)

local function bench_escape_plain_45_kb(b: Bench.B)
  b.bytes = #BENCH_PLAIN
  for _ = 1, b.n do
    local _ = Html.escape(BENCH_PLAIN)
  end
end

local function bench_escape_markup_40_kb(b: Bench.B)
  b.bytes = #BENCH_TAGGED
  for _ = 1, b.n do
    local _ = Html.escape(BENCH_TAGGED)
  end
end

local function bench_escape_attr_markup_40_kb(b: Bench.B)
  b.bytes = #BENCH_TAGGED
  for _ = 1, b.n do
    local _ = Html.escape_attr(BENCH_TAGGED)
  end
end
