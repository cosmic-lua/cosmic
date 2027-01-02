local Array = require("cosmic.array")
local Url = require("cosmic.url")
local StringList = require("internal.build.string_list_fixture")
local Bench = require("cosmic.bench")

local function test_escape_keeps_only_the_unreserved_bytes()
  for byte = 0, 255 do
    local ch = string.char(byte)
    local want = (ch:find("^[A-Za-z0-9._~-]$") and ch) or ("%%%02X"):format(byte)
    assert(Url.escape(ch) == want, ("byte %d escaped as %q"):format(byte, Url.escape(ch)))
  end
  assert(Url.escape("") == "")
  assert(Url.escape("a b/c?d=e&f#g+h%") == "a%20b%2Fc%3Fd%3De%26f%23g%2Bh%25")
end

local function test_unescape_reads_either_case_and_any_byte()
  assert(assert(Url.unescape("%41%6a%6A")) == "Ajj")
  assert(assert(Url.unescape("%00%2F%ff")) == "\0/\xff")
  assert(assert(Url.unescape("")) == "")
  assert(assert(Url.unescape("plain")) == "plain")
end

local function test_escape_and_unescape_round_trip_every_byte_in_a_long_text()
  local bytes: mut {string} = {}
  for byte = 0, 255 do
    bytes[#bytes + 1] = string.char(byte)
  end
  local all = table.concat(bytes)
  local text = all:rep(40)
  local escaped = Url.escape(text)
  assert(#escaped == 40 * (66 + 3 * 190), #escaped)
  assert(assert(Url.unescape(escaped)) == text)
  local plain = ("az09-._~"):rep(1000)
  assert(Url.escape(plain) == plain)
  local late = ("a"):rep(5000) .. "%4"
  local got, why = Url.unescape(late)
  assert(got == nil and tostring(why) == "url: '%' at byte 5001 is not followed by two hex digits", why)
end

local function test_unescape_leaves_a_plus_as_it_is()
  assert(assert(Url.unescape("a+b%2B")) == "a+b+")
end

local function test_unescape_refuses_a_percent_without_two_hex_digits_naming_its_byte()
  local cases: {string: integer} = { ["%"] = 1, ["a%4"] = 2, ["%4g"] = 1, ["%%41"] = 1, ["ok%41%"] = 6, ["%zz"] = 1 }
  for text, at in pairs(cases) do
    local bytes, why = Url.unescape(text)
    assert(bytes == nil, text)
    assert(tostring(why) == ("url: '%%' at byte %d is not followed by two hex digits"):format(at), why)
  end
end

local function test_segments_split_before_unescaping_and_drop_empty_and_dot()
  local cases: {string: {string}} = {
    ["/"] = {},
    ["//"] = {},
    ["/./%2e/%2E/"] = {},
    ["/a/b/"] = { "a", "b" },
    ["/a//b"] = { "a", "b" },
    ["/a%20b/c%3Fd"] = { "a b", "c?d" },
    ["/.../.a/a."] = { "...", ".a", "a." },
    ["/a?b"] = { "a?b" },
  }
  for path, want in pairs(cases) do
    local got, why = Url.segments(path)
    assert(got ~= nil, path .. ": " .. tostring(why))
    assert(StringList.same(got, want), path .. " gave " .. table.concat(got, "|"))
  end
end

local function test_segments_refuse_a_climb_escaped_or_not()
  for _, path in ipairs({ "/..", "/a/../b", "/%2e%2e", "/%2E%2E/x", "/.%2e", "/%2e." }) do
    local got, why = Url.segments(path)
    assert(got == nil, path)
    assert(tostring(why):find("'..'", 1, true), why)
  end
end

local function test_segments_refuse_an_escaped_slash_or_nul()
  local got, why = Url.segments("/a/b%2Fc")
  assert(got == nil and tostring(why) == "url: the segment at byte 4 holds an escaped '/'", why)
  got, why = Url.segments("/a%00")
  assert(got == nil and tostring(why) == "url: the segment at byte 2 holds a NUL", why)
end

local function test_segments_name_a_bad_escape_by_its_byte_in_the_path()
  local got, why = Url.segments("/ab/c%z")
  assert(got == nil and tostring(why) == "url: '%' at byte 6 is not followed by two hex digits", why)
end

local function test_segments_refuse_a_path_not_starting_with_a_slash()
  for _, path in ipairs({ "", "a/b", "%2Fa", "http://h/a" }) do
    local got, why = Url.segments(path)
    assert(got == nil and tostring(why) == "url: the path does not start with '/'", path)
  end
end

--- What a refusal looks for in the authority, a second `:` or `@`, stands freely after it.
local function test_parse_looks_for_no_fault_of_the_authority_past_it()
  for _, rest in ipairs({ "/a:b@c\\[d]", "?a:b@c\\[d]", "#a:b@c\\[d]" }) do
    for _, authority in ipairs({ "h", "h:80", "h:", "u@h", "u:p@h:80", "[::1]", "u@[::1]:80" }) do
      local p = assert(Url.parse("http://" .. authority .. rest))
      assert(p.host == if authority:find("[", 1, true) ~= nil then "::1" else "h" end, p.host)
      assert(p.port == if authority:find("80", 1, true) ~= nil then 80 else nil end, authority)
      assert(p.userinfo == authority:match("^(.*)@"), authority)
      assert(p.path .. "?" .. (p.query or "") .. "#" .. (p.fragment or "") ==
          (if rest:sub(1, 1) == "/" then rest .. "?#" elseif rest:sub(1, 1) == "?" then rest .. "#" else "?" .. rest end), rest)
    end
  end
end

local function test_parse_reads_every_part()
  local p = assert(Url.parse("HtTp://User:Pw@Example.COM:8080/A%20b/?q=1&r=%41#Frag?x"))
  assert(p.scheme == "http", p.scheme)
  assert(p.userinfo == "User:Pw", p.userinfo)
  assert(p.host == "example.com", p.host)
  assert(p.port == 8080)
  assert(p.path == "/A%20b/", p.path)
  assert(p.query == "q=1&r=%41", p.query)
  assert(p.fragment == "Frag?x", p.fragment)
end

local function test_parse_leaves_absent_parts_nil_and_an_absent_path_empty()
  local p = assert(Url.parse("https://example.com"))
  assert(p.host == "example.com" and p.path == "")
  assert(p.userinfo == nil and p.port == nil and p.query == nil and p.fragment == nil)
  p = assert(Url.parse("https://@h:?#"))
  assert(p.userinfo == "" and p.host == "h" and p.port == nil)
  assert(p.path == "" and p.query == "" and p.fragment == "")
  p = assert(Url.parse("https://h#a?b"))
  assert(p.query == nil and p.fragment == "a?b")
end

local function test_parse_reads_an_ipv6_host_out_of_its_brackets()
  local p = assert(Url.parse("http://[2001:DB8::1]:80/"))
  assert(p.host == "2001:db8::1" and p.port == 80 and p.path == "/")
  p = assert(Url.parse("http://[::ffff:127.0.0.1]"))
  assert(p.host == "::ffff:127.0.0.1" and p.port == nil)
end

local function test_parse_takes_only_a_well_formed_ipv6_host()
  for _, host in ipairs({ "::", "1::", "1:2:3:4:5:6:7:8", "1::8", "1:2:3:4:5:6:1.2.3.4", "::1.2.3.4",
      "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8" }) do
    local p, why = Url.parse("http://[" .. host .. "]/")
    assert(p ~= nil and p.host == host, host .. ": " .. tostring(why))
  end
  for _, host in ipairs({ ":", ":::", ":::::", "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", "1::2::3", "12345::",
      "g::", "1:2:3:4:5:6:7:8::", "::1.2.3.256", "::1.2.3", "1:2:3:4:5:6:7:1.2.3.4", ":1::", "1::2:",
      "::0001.2.3.4", "::01.2.3.4", "::ffff:1.2.3.04", "::1:2:3:4:5:6:7:8", "fe80::1%25eth0" }) do
    local p, why = Url.parse("http://[" .. host .. "]/")
    assert(p == nil and tostring(why) == "url: the host in brackets is not an IPv6 address", host)
  end
end

local function test_parse_reads_a_port_from_0_to_65535()
  assert(assert(Url.parse("http://h:0/")).port == 0)
  assert(assert(Url.parse("http://h:65535/")).port == 65535)
  assert(assert(Url.parse("http://h:000080/")).port == 80)
  for _, url in ipairs({ "http://h:65536/", "http://h:100000/", "http://h:99999999999999999999999/" }) do
    local p, why = Url.parse(url)
    assert(p == nil and tostring(why) == "url: the port is not a number from 0 to 65535", url)
  end
  local p, why = Url.parse("http://h:8o/")
  assert(p == nil and tostring(why) == "url: the port holds a byte other than a digit", why)
  p, why = Url.parse("http://h:-1/")
  assert(p == nil and tostring(why) == "url: the port holds a byte other than a digit", why)
end

local function test_parse_refuses_what_is_not_an_absolute_url_naming_a_host()
  local cases: {string: string} = {
    ["/just/a/path"] = "does not start with a scheme",
    ["example.com/x"] = "does not start with a scheme",
    ["mailto:a@b.c"] = "does not start with a scheme",
    ["1http://h/"] = "does not start with a scheme",
    [""] = "does not start with a scheme",
    ["file:///etc/passwd"] = "names no host",
    ["http://u@/x"] = "names no host",
    ["http://:80/"] = "names no host",
    ["http://a@b@c/"] = "more than one '@'",
    ["http://[::1/"] = "missing its closing ']'",
    ["http://[]/"] = "not an IPv6 address",
    ["http://[127.0.0.1]/"] = "not an IPv6 address",
    ["http://[fe80::1%25eth0]/"] = "not an IPv6 address",
    ["http://[::1]x/"] = "followed by something other than ':'",
    ["http://::1/"] = "more than one ':'",
    ["http://a]b/"] = "bracket outside an IPv6 address",
  }
  for url, says in pairs(cases) do
    local p, why = Url.parse(url)
    assert(p == nil, url)
    assert(tostring(why):find(says, 1, true), url .. ": " .. tostring(why))
  end
end

local function test_parse_refuses_a_space_or_control_byte_naming_url_escape()
  local p, why = Url.parse("http://h/a b")
  assert(p == nil)
  assert(tostring(why) == "url: the URL holds a space at byte 11; escape a path segment or query value with Url.escape", why)
  p, why = Url.parse("http://h/\0")
  assert(p == nil and tostring(why):find("holds a NUL at byte 10;", 1, true) ~= nil, why)
  p, why = Url.parse("http://h/?a=\n")
  assert(p == nil and tostring(why):find("holds control byte 0x0a at byte 13;", 1, true) ~= nil, why)
  p, why = Url.parse("http://h\127/")
  assert(p == nil and tostring(why):find("holds control byte 0x7f at byte 9;", 1, true) ~= nil, why)
end

local function test_parse_keeps_bytes_past_ascii_as_written()
  local p = assert(Url.parse("http://h/caf\xc3\xa9"))
  assert(p.path == "/caf\xc3\xa9")
end

--- A browser ends an http(s) authority at `\`, and decodes an escape in
--- a host and maps one not in ASCII to another one, so a URL whose authority holds either names a
--- host here other than the one a browser reaches; it is refused.
local function test_parse_refuses_an_authority_a_browser_reads_otherwise()
  local cases: {string: string} = {
    ["https://evil.example\\@good.example/"] = "holds a '\\'",
    ["https://good.example\\.evil.example/"] = "holds a '\\'",
    ["https://u\\x@good.example/"] = "holds a '\\'",
    ["https://good.example\xef\xbc\x8eevil.example/"] = "a byte other than",
    ["https://xn--caf-dma.example/\xc3\xa9"] = "",
    ["https://a_b-c.example:8443/"] = "",
    ["https://%65vil.example/"] = "a byte other than",
    ["https://exa%mple.example/"] = "a byte other than",
    ["https://evil.example/\\@good.example/"] = "",
    ["https://good.example\"evil/"] = "a byte other than",
    ["https://good.example`evil/"] = "a byte other than",
  }
  for url, says in pairs(cases) do
    local p, why = Url.parse(url)
    if says == "" then
      assert(p ~= nil, url .. ": " .. tostring(why))
    else
      assert(p == nil, url)
      assert(tostring(why):find(says, 1, true), url .. ": " .. tostring(why))
    end
  end
end

local function names_values(q: Url.Query): string
  local out: mut {string} = {}
  for _, p in ipairs(q.pairs) do
    out[#out + 1] = p.name .. "=" .. p.value
  end
  return table.concat(out, "|")
end

local function decoded(text: string, opts?: Url.QueryOptions): Url.Query
  local q, why = Url.decode_query(text, opts)
  assert(q ~= nil, text .. ": " .. tostring(why))
  return q
end

local function test_decode_query_splits_on_ampersand_and_first_equals()
  assert(names_values(decoded("a=1&b=2=3&c")) == "a=1|b=2=3|c=")
  assert(names_values(decoded("=v&a=")) == "=v|a=")
  assert(#decoded("").pairs == 0)
end

local function test_decode_query_skips_empty_pieces_without_counting_them()
  assert(names_values(decoded("&&a=1&&b=2&")) == "a=1|b=2")
  assert(#decoded("&&&&&&", { max_pairs = 1 }).pairs == 0)
end

local function test_decode_query_reads_plus_as_space_and_percent_2b_as_plus()
  assert(names_values(decoded("a+b=c+d%2Be%20f")) == "a b=c d+e f")
end

local function test_decode_query_does_not_split_on_semicolon_or_brackets()
  local q = decoded("a=1;b=2&x[]=1&x[y]=2")
  assert(names_values(q) == "a=1;b=2|x[]=1|x[y]=2")
end

local function test_decode_query_keeps_order_and_repeated_names()
  local q = decoded("a=1&b=2&a=3&a=")
  assert(names_values(q) == "a=1|b=2|a=3|a=")
  assert(Url.query_first(q, "a") == "1")
  assert(Url.query_last(q, "a") == "")
  assert(table.concat(Url.query_all(q, "a"), ",") == "1,3,")
  assert(Url.query_first(q, "z") == nil and Url.query_last(q, "z") == nil)
  assert(#Url.query_all(q, "z") == 0)
  Url.query_all(q, "a")[1] = "changed" -- checked: view_written
  assert(Url.query_first(q, "a") == "1")
end

local function test_decode_query_refuses_a_bad_escape_naming_its_byte_in_the_whole_text()
  local cases: {string: integer} = { ["a=1&b=%"] = 7, ["%zz=1"] = 1, ["a=1&bb=2&c%4=3"] = 11, ["a=x%4&b"] = 4 }
  for text, at in pairs(cases) do
    local q, why = Url.decode_query(text)
    assert(q == nil, text)
    assert(tostring(why) == ("url: '%%' at byte %d is not followed by two hex digits"):format(at), text .. ": " .. tostring(why))
  end
end

local function test_decode_query_lenient_keeps_a_stray_percent()
  assert(names_values(decoded("q=100%&r=%4&s=%41%zz", { lenient = true })) == "q=100%|r=%4|s=A%zz")
  assert(names_values(decoded("a=%%41&b=x%", { lenient = true })) == "a=%A|b=x%")
end

local function test_decode_query_refuses_invalid_utf8_unless_told_not_to()
  local q, why = Url.decode_query("a=1&b=%FF")
  assert(q == nil and tostring(why) == "url: the name or value of pair 2 is not valid UTF-8", why)
  do
    local none, _ = Url.decode_query("%ED%A0%80=1")
    assert(none == nil)
  end
  do
    local none, _ = Url.decode_query("a=%C0%80")
    assert(none == nil, "overlong NUL")
  end
  do
    local none, _ = Url.decode_query("a=%F4%90%80%80")
    assert(none == nil, "past U+10FFFF")
  end
  assert(names_values(decoded("a=%C3%A9")) == "a=\xc3\xa9")
  assert(names_values(decoded("b=%FF%00", { utf8 = false })) == "b=\xff\0")
end

local function test_decode_query_lenient_without_utf8_keeps_stray_percent_and_raw_bytes()
  local text = "a=%FF%&b=%4"
  do
    local none, _ = Url.decode_query(text, { lenient = true })
    assert(none == nil)
  end
  assert(names_values(decoded(text, { lenient = true, utf8 = false })) == "a=\xff%|b=%4")
end

--- The cap is told before a fault of the pair past it, and empty pieces past it are no pair.
local function test_decode_query_tells_the_cap_first()
  local q, why = Url.decode_query("a&%", { max_pairs = 1 })
  assert(q == nil and tostring(why) == "url: the query holds more pairs than max_pairs (1)", why)
  assert(names_values(decoded("a&&&", { max_pairs = 1 })) == "a=")
end

local function test_decode_query_caps_pairs_and_bytes()
  local many: mut {string} = {}
  for i = 1, 1001 do
    many[i] = "a=" .. tostring(i)
  end
  local q, why = Url.decode_query(table.concat(many, "&"))
  assert(q == nil and tostring(why) == "url: the query holds more pairs than max_pairs (1000)", why)
  assert(#decoded(table.concat(many, "&", 1, 1000)).pairs == 1000)
  do
    local none, _ = Url.decode_query("a=1&b=2&c=3", { max_pairs = 2 })
    assert(none == nil)
  end
  local _, bytes_why = Url.decode_query("abcdef", { max_bytes = 5 })
  assert(tostring(bytes_why) == "url: the query is longer than max_bytes (5)", bytes_why)
  assert(Url.decode_query("abcde", { max_bytes = 5 }))
end

local function test_encode_query_writes_plus_for_space_and_round_trips()
  local pairs_: {Url.Pair} = { { name = "a b", value = "c&d=e" }, { name = "", value = "" },
    { name = "q", value = "+%\xff" }, { name = "q", value = "~" } }
  local text = Url.encode_query(pairs_)
  assert(text == "a+b=c%26d%3De&=&q=%2B%25%FF&q=~", text)
  assert(Url.encode_query({}) == "")
  local q = decoded(text, { utf8 = false })
  assert(#q.pairs == #pairs_)
  for i, p in ipairs(pairs_) do
    local got = Array.at(q.pairs, i)
    assert(got.name == p.name and got.value == p.value)
  end
end

local function test_with_query_adds_to_the_query_a_url_has_before_its_fragment()
  local cases: {{string}} = {
    { "https://a/b", "https://a/b?x=1" }, { "https://a/b?", "https://a/b?&x=1" }, { "https://a/b?c=d", "https://a/b?c=d&x=1" },
    { "/b#f", "/b?x=1#f" }, { "/b?c#f", "/b?c&x=1#f" }, { "/b#f?g", "/b?x=1#f?g" }, { "", "?x=1" },
  }
  for _, case in ipairs(cases) do
    local url = Array.at(case, 1)
    local got = Url.with_query(url, "x=1")
    assert(got == case[2], got)
    assert(Url.with_query(url, "") == url)
  end
end

--- RFC 3986's own examples (section 5.4), normal and abnormal, against
--- its base.
local function test_resolve_answers_rfc_3986_examples()
  local base = "http://a/b/c/d;p?q"
  local cases: {{string}} = {
    { "g:h", "g:h" }, { "g", "http://a/b/c/g" }, { "./g", "http://a/b/c/g" },
    { "g/", "http://a/b/c/g/" }, { "/g", "http://a/g" }, { "//g", "http://g" },
    { "?y", "http://a/b/c/d;p?y" }, { "g?y", "http://a/b/c/g?y" }, { "#s", "http://a/b/c/d;p?q#s" },
    { "g#s", "http://a/b/c/g#s" }, { "g?y#s", "http://a/b/c/g?y#s" }, { ";x", "http://a/b/c/;x" },
    { "g;x", "http://a/b/c/g;x" }, { "g;x?y#s", "http://a/b/c/g;x?y#s" }, { "", "http://a/b/c/d;p?q" },
    { ".", "http://a/b/c/" }, { "./", "http://a/b/c/" }, { "..", "http://a/b/" }, { "../", "http://a/b/" },
    { "../g", "http://a/b/g" }, { "../..", "http://a/" }, { "../../", "http://a/" }, { "../../g", "http://a/g" },
    { "../../../g", "http://a/g" }, { "../../../../g", "http://a/g" }, { "/./g", "http://a/g" },
    { "/../g", "http://a/g" }, { "g.", "http://a/b/c/g." }, { ".g", "http://a/b/c/.g" },
    { "g..", "http://a/b/c/g.." }, { "..g", "http://a/b/c/..g" }, { "./../g", "http://a/b/g" },
    { "./g/.", "http://a/b/c/g/" }, { "g/./h", "http://a/b/c/g/h" }, { "g/../h", "http://a/b/c/h" },
    { "g;x=1/./y", "http://a/b/c/g;x=1/y" }, { "g;x=1/../y", "http://a/b/c/y" },
    { "g?y/./x", "http://a/b/c/g?y/./x" }, { "g?y/../x", "http://a/b/c/g?y/../x" },
    { "g#s/./x", "http://a/b/c/g#s/./x" }, { "g#s/../x", "http://a/b/c/g#s/../x" }, { "http:g", "http:g" },
  }
  for _, case in ipairs(cases) do
    local ref, want = assert(case[1]), assert(case[2])
    local got = Url.resolve(base, ref)
    assert(got == want, ref .. ": " .. got .. ", not " .. want)
  end
end

--- A base that is a path alone resolves paths, as a package format
--- resolves a part's relationship targets.
local function test_resolve_takes_a_path_for_a_base()
  assert(Url.resolve("/xl/workbook.xml", "worksheets/sheet1.xml") == "/xl/worksheets/sheet1.xml")
  assert(Url.resolve("/xl/worksheets/sheet1.xml", "../media/a.png") == "/xl/media/a.png")
  assert(Url.resolve("/xl/workbook.xml", "/xl/styles.xml") == "/xl/styles.xml")
  assert(Url.resolve("/", "xl/workbook.xml") == "/xl/workbook.xml")
  assert(Url.resolve("/a/b", "../../../c") == "/c")
end

--- The cases the RFC's own examples do not reach: a base with an
--- authority and no path, a reference of a query, a fragment or an
--- authority alone against a path, and a base of a scheme alone.
local function test_resolve_reaches_the_corners_of_5_2()
  assert(Url.resolve("http://a", "g") == "http://a/g")
  assert(Url.resolve("http://a", "?y") == "http://a?y")
  assert(Url.resolve("/xl/workbook.xml", "?y") == "/xl/workbook.xml?y")
  assert(Url.resolve("/xl/workbook.xml?q", "#s") == "/xl/workbook.xml?q#s")
  assert(Url.resolve("/xl/workbook.xml", "//h/p") == "//h/p")
  assert(Url.resolve("mailto:", "x") == "mailto:x")
end

--- Benches. 1000 addresses parsed and resolved, and a query string decoded, encoded and escaped.
local function sample_addresses(): {string}
  local out: mut {string} = {}
  for i = 1, 1000 do
    out[i] = ("https://user@example.com:8443/a/b/c%d/index.html?x=%d&y=a%%20b&z=%%e2%%82%%ac#frag"):format(i, i)
  end
  return out
end

local function bench_parse_1000_urls(b: Bench.B)
  local addresses = sample_addresses()
  b.reset()
  for _ = 1, b.n do
    for _, a in ipairs(addresses) do
      local _ = Url.parse(a)!
    end
  end
end

local function bench_resolve_1000_urls(b: Bench.B)
  local addresses = sample_addresses()
  b.reset()
  for _ = 1, b.n do
    for _, a in ipairs(addresses) do
      local _ = Url.resolve("https://example.com/a/b/", "../c/d.html?q=" .. tostring(#a))
    end
  end
end

local function bench_decode_query_200_pairs(b: Bench.B)
  local query = "a=1&b=two%20words&c=%e2%82%ac&" .. string.rep("k=v&", 200) .. "last=1"
  b.bytes = #query
  b.reset()
  for _ = 1, b.n do
    local _ = Url.decode_query(query)!
  end
end

local function bench_encode_query_200_pairs(b: Bench.B)
  local list: mut {Url.Pair} = {}
  for i = 1, 200 do
    local pair: Url.Pair = { name = "key" .. tostring(i), value = "a value & more " .. tostring(i) }
    list[#list + 1] = pair
  end
  b.reset()
  for _ = 1, b.n do
    local _ = Url.encode_query(list)
  end
end

local function bench_escape_45_kb(b: Bench.B)
  local plain = string.rep("The quick brown fox jumps over the lazy dog. ", 1000)
  b.bytes = #plain
  b.reset()
  for _ = 1, b.n do
    local _ = Url.escape(plain)
  end
end

--- Origin writes what parse reads: an IPv6 host goes back in brackets,
--- once, and a port only when there is one.
local function test_origin_writes_back_what_parse_reads()
  for _, text in ipairs({ "https://example.com", "http://127.0.0.1:8080", "https://[::1]:8443", "http://[2001:db8::7]" }) do
    local parts = assert(Url.parse(text .. "/path?q#f"))
    assert(Url.origin(parts.scheme, parts.host, parts.port) == text, text)
  end
  assert(Url.origin("https", "[::1]", nil) == "https://[::1]")
  assert(Url.origin("https", "[::1]", 8443) == "https://[::1]:8443")
end

local function test_secure_is_https_or_http_to_this_machine()
  local function secure(text: string, browser?: boolean): boolean
    return Url.secure(assert(Url.parse(text)), { browser = browser })
  end
  for _, text in ipairs({ "https://example.com/", "http://127.0.0.1:8080/cb", "http://127.1.2.3/",
      "http://[::1]/", "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:127.0.0.1]/" }) do
    assert(secure(text) and secure(text, true), text)
  end
  for _, text in ipairs({ "http://localhost/", "http://LocalHost./", "http://app.localhost:3000/" }) do
    assert(not secure(text) and secure(text, true), text)
  end
  for _, text in ipairs({ "http://example.com/", "http://127.0.0.1.example/", "http://localhost.example/",
      "http://[::2]/", "ftp://127.0.0.1/", "ws://127.0.0.1/", "http://10.0.0.1/" }) do
    assert(not secure(text, true), text)
  end
end

local function test_this_machine_is_the_loopback_or_an_unspecified_address()
  for _, host in ipairs({ "127.0.0.1", "[::1]", "localhost", "app.localhost", "0.0.0.0", "::" }) do
    assert(Url.this_machine(host), host)
  end
  for _, host in ipairs({ "example.com", "10.0.0.1", "localhost.example" }) do
    assert(not Url.this_machine(host), host)
  end
end

local function test_loopback_reads_a_host_with_or_without_brackets()
  for _, host in ipairs({ "127.0.0.1", "127.9.9.9", "::1", "[::1]", "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]",
      "::ffff:7f00:1" }) do
    assert(Url.loopback(host) and Url.loopback(host, { browser = true }), host)
  end
  for _, host in ipairs({ "localhost", "LOCALHOST.", "app.localhost" }) do
    assert(not Url.loopback(host) and Url.loopback(host, { browser = true }), host)
  end
  for _, host in ipairs({ "[localhost]", "[127.0.0.1]", "[::2]", "10.0.0.1", "localhost.example", "127.0.0.1.example",
      "127.1", "0177.0.0.1", "" }) do
    assert(not Url.loopback(host, { browser = true }), host)
  end
end
