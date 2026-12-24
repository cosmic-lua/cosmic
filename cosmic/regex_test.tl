--- Proves [`cosmic.regex`]: the syntax it reads and the matches it finds,
--- worked by hand as Perl and RE2 find them; every refusal and where it
--- points; the loops over matches with their empty-match edges; and
--- patterns that take a backtracking engine exponential time, which here
--- finish at once.

local Bench = require("cosmic.bench")
local Regex = require("cosmic.regex")
local Test = require("cosmic.test")

Test.policy{}

--- The compiled `source`, which must compile.
local function re(source: string, flags?: string): Regex.Pattern
  local pattern, why = Regex.compile(source, flags)
  assert(pattern ~= nil, "compile " .. source .. ": " .. tostring(why))
  return pattern
end

--- The text of the first match of `source` in `text`, or nil.
local function first(source: string, text: string, flags?: string): string?
  local m = re(source, flags):find(text)
  if m == nil then return nil end
  return m.text
end

--- The message and column of the refusal of `source`.
local function refusal(source: string, flags?: string): string, integer
  local pattern, why = Regex.compile(source, flags)
  assert(pattern == nil, source .. " compiled")
  return why.message, why.column or -1
end

local function test_a_match_has_its_place_and_groups()
  local m = re("a(b+)(x)?c"):find("zzabbbc")!
  assert(m.start == 3 and m.stop == 7 and m.text == "abbbc")
  assert(m:group(0) == "abbbc" and m:group(1) == "bbb" and m:group(2) == nil)
  local span = m:span(1)!
  assert(span.start == 4 and span.stop == 6)
  assert(m:span(2) == nil)
  Test.raises(function() m:group(3) end, "no group 3")
  Test.raises(function() m:group("name") end, "no group name")
  assert(re("x"):find("abc") == nil)
  -- A pattern with no groups has group 0 and no other.
  local plain = re("b+"):find("abbc")!
  assert(plain:group(0) == "bb" and plain:span(0)!.start == 2 and plain:span(0)!.stop == 3)
  Test.raises(function() plain:group(1) end, "no group 1")
  assert(re("b+"):replace("abbc", "<$0>") == "a<bb>c")
end

local function test_named_groups_are_found_by_name_and_number()
  local date = re([[(?<year>\d{4})-(?P<month>\d\d)(?:-(?<day>\d\d))?]])
  assert(date.group_count == 3 and date.names["year"] == 1 and date.names["month"] == 2 and date.names["day"] == 3)
  local m = date:find("due 2026-11!")!
  assert(m:group("year") == "2026" and m:group(2) == "11" and m:group("day") == nil)
  local named = m:named()
  assert(named["year"] == "2026" and named["month"] == "11" and named["day"] == nil)
end

local function test_the_leftmost_match_is_the_one_perl_finds()
  local m = re("(a|ab)(c|bcd)(d*)"):find("abcd")!
  assert(m:group(1) == "a" and m:group(2) == "bcd" and m:group(3) == "")
  assert(first("a|ab", "ab") == "a")
  assert(first("ab|a", "ab") == "ab")
  assert(first("a*", "baaa") == "")
  assert(first("a+", "baaa") == "aaa")
  assert(first("a+?", "aaa") == "a")
  assert(first("a*?b", "aaab") == "aaab")
  assert(first("<.*>", "<a><b>") == "<a><b>")
  assert(first("<.*?>", "<a><b>") == "<a>")
  assert(first("(a|b)*c", "xababcx") == "ababc")
  -- A turn that matches empty ends a repeat, as in Perl.
  assert(first("(|a)*", "aa") == "")
  assert(first("(|a)+", "aa") == "")
  assert(first("(a|)*", "aa") == "aa")
  assert(first("(|a)*?b", "aab") == "aab")
  -- So does an empty turn of a repeat within a turn of another, which then
  -- goes on past the outer one, before the inner one is tried again.
  assert(first("((.?)*?)*b", "abb") == "ab")
  assert(first("(?:(?:.?)*?)+b", "abb") == "ab")
  -- And of a counted one, from the turn that reaches its least count.
  assert(first("(?:|a|b){2,}b", "abb") == "ab")
  assert(first("(?:(?:b?|a)*?){2,}b", "abb") == "ab")
  assert(first("(?:b|a??){1,3}b", "abb") == "abb")
end

local function test_repeats_count_as_written()
  assert(first("a{2}", "aaaa") == "aa")
  assert(first("a{2,}", "aaaa") == "aaaa")
  assert(first("a{1,3}", "aaaa") == "aaa")
  assert(first("a{1,3}?", "aaaa") == "a")
  assert(first("a{0}b", "ab") == "b")
  assert(first("(ab){2}", "abababx") == "abab")
  assert(first("a??b", "ab") == "ab")
  -- A brace that does not start a repeat is itself.
  assert(first("a{", "a{") == "a{")
  assert(first("a{x}", "a{x}") == "a{x}")
  assert(first("a{1,2", "a{1,2") == "a{1,2")
  assert(first("{", "{") == "{")
  assert(first("a{,3}", "a{,3}") == "a{,3}")
end

local function test_classes_match_what_they_list()
  assert(first("[abc]+", "xxcabz") == "cab")
  assert(first("[^abc]+", "abxyzc") == "xyz")
  assert(first("[a-cx-z]+", "-bxc-") == "bxc")
  assert(first("[]a]+", "x]a]x") == "]a]")
  assert(first("[^]a]+", "]]bc]") == "bc")
  assert(first("[-a]+", "x-a-x") == "-a-")
  assert(first("[a-]+", "x-a-x") == "-a-")
  assert(first("[[:digit:][:upper:]]+", "ab12CDe") == "12CD")
  assert(first("[[:^alpha:]]+", "ab12!c") == "12!")
  assert(first("[\\d.]+", "v1.25x") == "1.25")
  assert(first("[\\]]", "a]") == "]")
  assert(first("\\d+", "ab123c") == "123")
  assert(first("\\D+", "12ab3") == "ab")
  assert(first("\\w+", "  foo_1 ") == "foo_1")
  assert(first("\\W+", "ab, cd") == ", ")
  assert(first("\\s+", "a \t\nb") == " \t\n")
  assert(first("\\S+", "  ab ") == "ab")
  assert(first("[^\\s]+", "  ab ") == "ab")
  assert(first("[\\S]+", "  ab ") == "ab")
  -- \d and \w are ASCII: an Arabic-Indic digit and é are neither.
  assert(first("\\d", "\u{663}") == nil)
  assert(first("\\w", "\u{e9}") == nil)
end

local function test_u_makes_the_word_classes_unicodes()
  assert(first("\\w+", "(caf\u{e9}s)", "u") == "caf\u{e9}s")
  assert(first("\\w+", "(caf\u{e9}s)") == "caf")
  assert(first("\\w+", "\u{3bb}\u{3cc}\u{3b3}\u{3bf}\u{3c2}!", "u") == "\u{3bb}\u{3cc}\u{3b3}\u{3bf}\u{3c2}")
  -- A mark, a connector, a letter number, a circled letter and a joiner
  -- are in a word; a symbol and a number that is no digit are not.
  assert(first("\\w+", "e\u{301}\u{203f}\u{2160}\u{24d0}\u{200d}", "u") == "e\u{301}\u{203f}\u{2160}\u{24d0}\u{200d}")
  assert(first("\\w", "\u{20ac}\u{b2}", "u") == nil)
  assert(first("\\W+", "\u{e9}, \u{e9}", "u") == ", ")
  assert(first("\\d+", "x\u{663}4", "u") == "\u{663}4" and first("\\D", "\u{663}", "u") == nil)
  assert(first("\\s+", "a\u{a0}\u{2003}\u{85} b", "u") == "\u{a0}\u{2003}\u{85} ")
  assert(first("\\S+", "\u{a0}b", "u") == "b" and first("\\s", "\u{a0}") == nil)
  assert(first("[\\w-]+", " \u{e9}-\u{e9} ", "u") == "\u{e9}-\u{e9}")
  -- \b reads the whole character before and after it; a byte that is
  -- no character is in no word.
  assert(first("\\bcaf\\b", "caf\u{e9}") == "caf" and first("\\bcaf\\b", "caf\u{e9}", "u") == nil)
  assert(re("\\b\u{e9}t\u{e9}\\b", "u"):find("\u{1f600}\u{e9}t\u{e9}.")!.start == 5)
  assert(first("\\B.", "\u{e9}t", "u") == "t" and re("\\bv", "u"):find("\x82v")!.start == 2)
  assert(first("\\b", "\u{20ac}\xff", "u") == nil and first("\\b$", "\u{4e2d}", "u") == "")
  -- The POSIX names stay ASCII; the flag may be set for a part; under i
  -- a class lacks each case of what it lists.
  assert(first("[[:alpha:]]+", "\u{e9}a", "u") == "a")
  assert(first("(?u:\\w)\\w", "\u{e9}\u{e9}a") == "\u{e9}a" and first("(?-u)\\w", "\u{e9}", "u") == nil)
  assert(first("\\W", "\u{17f}", "iu") == nil)
end

local function test_a_pattern_of_one_way_finds_what_threads_would()
  -- In all but `(.+?)-` the next character says which way to go, so one
  -- thread runs them; the alternative that never matches makes the same
  -- search take the list of threads.
  local text = "ab-12 cd-\u{e9}3, x=7\n--aab 2026-12-22 zz9"
  for _, source in ipairs({
      "\\w+", "(\\d+)-(\\d+)", "[a-z]+-\\d+", "(a+)(b)?-", "a*b", "(?:ab|cd)-(\\d|\u{e9})", ".*", "(.+?)-",
      "\\b\\w+\\b", "\\w+$", "(?m)^\\S+", "[^-]*-?", "(\\d{4})-(\\d\\d)-(\\d\\d)", "\u{e9}\\d", "z{1,2}(9)", "\\w+?\\b",
  }) do
    local one, many: mut {string}, mut {string} = {}, {}
    for m in re(source):find_all(text) do
      one[#one + 1] = tostring(m.start) .. "-" .. tostring(m.stop) .. ":" .. table.concat(m.groups or {}, ",")
    end
    for m in re("(?:" .. source .. ")|\\z\\n|\\z\\n"):find_all(text) do
      many[#many + 1] = tostring(m.start) .. "-" .. tostring(m.stop) .. ":" .. table.concat(m.groups or {}, ",")
    end
    assert(#one > 0 and table.concat(one, " ") == table.concat(many, " "), source .. ": " .. table.concat(one, " "))
  end
end

local function test_anchors_mean_the_text_ends_unless_m()
  assert(first("^a", "ba") == nil)
  assert(first("a$", "a\n") == nil)
  assert(first("^b$", "a\nb\nc") == nil)
  assert(first("^b$", "a\nb\nc", "m") == "b")
  assert(first("(?m)^c", "a\nb\nc") == "c")
  assert(first("\\Aa", "a\na", "m") == "a")
  assert(re("a\\z", "m"):find("a\na\n") == nil)
  assert(re("a$", "m"):find("xa\nb")!.start == 2)
  assert(first("\\bfoo\\b", "a foo b") == "foo")
  assert(first("\\bfoo\\b", "afoo b") == nil)
  assert(first("\\Boo\\b", "afoo b") == "oo")
  assert(first("^$", "") == "")
end

local function test_flags_change_case_newlines_and_spacing()
  assert(first("abc", "xABCx", "i") == "ABC")
  assert(first("(?i)abc", "xAbCx") == "AbC")
  assert(first("a(?i:b)c", "aBc") == "aBc")
  assert(first("a(?i:b)c", "aBC") == nil)
  assert(first("(?i)a(?-i)b", "Ab") == "Ab")
  assert(first("(?i)a(?-i)b", "AB") == nil)
  assert(first("[a-c]+", "xABCx", "i") == "ABC")
  assert(first("[^a]", "A", "i") == nil)
  assert(first("a.c", "a\nc") == nil)
  assert(first("a.c", "a\nc", "s") == "a\nc")
  assert(first("(?s:.)", "\n") == "\n")
  assert(first("a b c # spaces and a comment\n", "abc", "x") == "abc")
  assert(first("a\\ b[ ]c", "a b c", "x") == "a b c")
  assert(first("a#b", "a#b") == "a#b")
  assert(re("a", "imsx").flags == "imsx")
  Test.raises(function() local _, _ = Regex.compile("a", "q") end, "the flags are i, m, s, u and x")
  -- At the caller's line, not the library's.
  Test.raises(function() local _, _ = Regex.compile("a", "q") end, "cosmic.regex_test:")
end

local function test_case_folding_reaches_past_ascii()
  assert(first("\u{e9}t\u{e9}", "\u{c9}T\u{c9}", "i") == "\u{c9}T\u{c9}")
  assert(first("\u{3b1}\u{3b2}", "\u{391}\u{392}", "i") == "\u{391}\u{392}")
  assert(first("\u{434}\u{430}", "\u{414}\u{410}", "i") == "\u{414}\u{410}")
  assert(first("[\u{e0}-\u{e5}]", "\u{c3}", "i") == "\u{c3}")
  -- Every script folds, by Unicode's simple case folding: Armenian,
  -- Georgian (Mkhedruli and Mtavruli), Cherokee, Deseret, a range.
  assert(first("\u{561}\u{562}", "\u{531}\u{532}", "i") == "\u{531}\u{532}")
  assert(first("\u{10d0}", "\u{1c90}", "i") == "\u{1c90}")
  assert(first("\u{13a0}", "\u{ab70}", "i") == "\u{ab70}")
  assert(first("\u{10428}", "\u{10400}", "i") == "\u{10400}")
  assert(first("[\u{561}-\u{566}]+", "\u{531}\u{536}", "i") == "\u{531}\u{536}")
  -- An orbit of three is whole from any of them: k, K and the Kelvin
  -- sign; s, S and the long s.
  for _, k in ipairs({ "k", "K", "\u{212a}" }) do
    assert(first(k, "\u{212a}kK", "i") == "\u{212a}", k)
    assert(first("[" .. k .. "]+", "\u{212a}kK", "i") == "\u{212a}kK", k)
  end
  assert(first("s", "\u{17f}", "i") == "\u{17f}" and first("\u{17f}", "S", "i") == "S")
  -- A negated class under i lacks every case of what it lists.
  assert(first("[^k]", "K\u{212a}x", "i") == "x")
  -- A negated set is folded before it is taken: `\W` lacks k, K and the
  -- Kelvin sign, which `\w` folds to hold, as `[^\w]` does.
  for _, k in ipairs({ "k", "K", "\u{212a}", "s", "\u{17f}" }) do
    assert(first("\\W", k, "i") == nil and first("[\\W]", k, "i") == nil, k)
    assert(first("[^\\w]", k, "i") == nil and first("[[:^alpha:]]", k, "i") == nil, k)
    assert(first("\\w", k, "i") == k, k)
  end
  assert(first("\\P{Lu}", "A", "i") == nil and first("\\p{^Lu}", "A", "i") == nil)
  assert(first("[^\\p{Lu}]", "A", "i") == nil and first("\\P{Lu}", "1", "i") == "1")
  -- Without i, no case folds.
  assert(first("\u{561}", "\u{531}") == nil)
end

local function test_unicode_properties_name_categories_and_scripts()
  assert(first("\\pL+", "h\u{e9}llo!") == "h\u{e9}llo")
  assert(first("\\p{L}+", "1h\u{e9}llo") == "h\u{e9}llo")
  assert(first("\\p{Lu}+", "abC\u{c9}d") == "C\u{c9}")
  assert(first("\\p{Nd}+", "x\u{663}\u{664}5") == "\u{663}\u{664}5")
  assert(first("\\p{Greek}+", "abc\u{3b1}\u{3b2}\u{3b3}d") == "\u{3b1}\u{3b2}\u{3b3}")
  assert(first("\\p{Han}", "x\u{4e2d}") == "\u{4e2d}")
  assert(first("\\p{Any}", "\u{10ffff}") == "\u{10ffff}")
  -- \P and \p{^...} take what the property lacks; in a class too.
  assert(first("\\PL+", "ab12!c") == "12!")
  assert(first("\\p{^Greek}+", "\u{3b1}ab\u{3b2}") == "ab")
  assert(first("[\\p{Greek}\\d]+", "x\u{3b1}1\u{3b2}y") == "\u{3b1}1\u{3b2}")
  assert(first("[^\\pL]+", "ab12c") == "12")
  -- Unassigned characters are in no category: U+0378 is not \pC.
  assert(first("\\pC", "\u{378}") == nil and first("\\pC", "\u{7}") == "\u{7}")
  -- Under i, a category reaches the other case: \p{Lu} matches a.
  assert(first("\\p{Lu}", "a", "i") == "a" and first("\\p{Lu}", "a") == nil)
  assert(first("[\\p{Lu}]", "a", "i") == "a")
end

local function test_the_text_is_read_as_utf8()
  assert(first(".", "\u{e9}") == "\u{e9}")
  assert(first("^.$", "\u{1f600}") == "\u{1f600}")
  assert(first("[^a]", "\u{e9}") == "\u{e9}")
  assert(first("\\x{e9}", "caf\u{e9}") == "\u{e9}")
  assert(first("[\u{3b1}-\u{3c9}]+", "x\u{3b1}\u{3b2}y") == "\u{3b1}\u{3b2}")
  -- A byte that starts no character is U+FFFD, one byte wide.
  assert(first(".", "\xff\xfe") == "\xff")
  assert(first("..", "\xc3") == nil)
  assert(first("\\x{fffd}", "a\x80b") == "\x80")
  assert(first("a.b", "a\xe2\x82b") == nil)
  assert(first("a..b", "a\xe2\x82b") == "a\xe2\x82b")
end

local function test_escapes_name_characters()
  assert(first("\\n\\t\\r\\f\\v\\a", "\n\t\r\f\v\a") == "\n\t\r\f\v\a")
  assert(first("\\x41\\x{42}", "AB") == "AB")
  assert(first("\\x{1F600}", "\u{1f600}") == "\u{1f600}")
  assert(first("a\\0b", "a\0b") == "a\0b")
  assert(first("\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|\\^\\$\\\\\\-\\#", ".*+?()[]{}|^$\\-#") == ".*+?()[]{}|^$\\-#")
  assert(first("(?#a comment)x", "x") == "x")
end

local function test_a_refused_pattern_says_why_and_where()
  local cases: {{string}} = {
    { "(a", "no closing )", "1" },
    { "a)", "with no ( before it", "2" },
    { "*a", "nothing to repeat", "1" },
    { "a**", "repeat", "3" },
    { "[a", "no closing ]", "1" },
    { "[z-a]", "backwards", "2" },
    { "a{2,1}", "backwards", "2" },
    { "a{1001}", "more than 1000", "2" },
    { "\\1", "backreferences are not supported", "1" },
    { "(?=a)", "lookaround is not supported", "1" },
    { "(?!a)", "lookaround is not supported", "1" },
    { "(?<=a)", "lookaround is not supported", "1" },
    { "(?<!a)", "lookaround is not supported", "1" },
    { "(?>a)", "atomic groups are not supported", "1" },
    { "\\p{Nope}", "unknown Unicode property", "1" },
    { "a\\pQ", "unknown Unicode property", "2" },
    { "\\pY", "unknown Unicode property", "1" },
    { "\\p{Grek}", "unknown Unicode property", "1" },
    { "\\p{L", "no closing }", "1" },
    { "[\\p]", "needs a property", "2" },
    { "\\q", "unknown escape", "1" },
    { "a\\", "ends in a backslash", "2" },
    { "\\x{110000}", "past U+10FFFF", "1" },
    { "\\x{d800}", "surrogate", "1" },
    { "\\xZ1", "two hexadecimal digits", "1" },
    { "\\01", "octal", "1" },
    { "(?<1a>x)", "group name", "4" },
    { "(?<a>x)(?<a>y)", "same name", "11" },
    { "(?z)", "unknown flag", "3" },
    { "[[:nope:]]", "class name", "2" },
    { "a\xffb", "UTF-8", "2" },
  }
  for _, case in ipairs(cases) do
    local message, column = refusal(case[1]!)
    assert(message:find(case[2]!, 1, true), case[1]! .. ": " .. message)
    assert(message:sub(1, 7) == "regex: ", message)
    assert(tostring(column) == case[3], case[1]! .. ": column " .. tostring(column))
  end
end

local function test_a_pattern_too_large_to_run_is_refused()
  assert(refusal(string.rep("(?:", 201) .. string.rep(")", 201)):find("nested more than 200 deep", 1, true))
  re(string.rep("(?:", 200) .. string.rep(")", 200))
  assert(refusal(string.rep("(a)", 100)):find("more than 99 groups", 1, true))
  assert(refusal("(a{1000}){1000}"):find("too large", 1, true))
  assert(refusal(string.rep("a", 65537)):find("65536 bytes", 1, true))
  re(string.rep("(a)", 99))
  -- Each thread carries two offsets for each group and two more, for each
  -- instruction, so many groups lower the instructions a pattern may hold.
  assert(refusal(string.rep("(a)", 99) .. string.rep("b", 700)):find("too large", 1, true))
  re(string.rep("(a)", 9) .. string.rep("b", 700))
  -- A match marks each instruction at each depth of the repeats of what
  -- can match empty.
  local function nested(depth: integer, length: integer): string
    return string.rep("(?:", depth) .. "a?" .. string.rep(")*", depth) .. string.rep("b", length)
  end
  assert(refusal(nested(50, 1000)):find("too large", 1, true))
  assert(re(nested(50, 200)):test("aa" .. string.rep("b", 200)))
end

local function test_a_pattern_of_many_properties_is_refused_at_once()
  -- Each `\pL` adds some 1,900 ranges, twice over: thousands
  -- of them would take seconds and a gigabyte to build.
  local many = string.rep("\\pL", 13000)
  for _, flags in ipairs({ "", "i" }) do
    assert(refusal(many, flags):find("classes are too large", 1, true))
    assert(refusal("[" .. many .. "]", flags):find("classes are too large", 1, true))
  end
  -- A hundred are within the bound.
  assert(re(string.rep("\\pL", 100), "i"):test(string.rep("\u{e9}", 100)))
end

local function test_folding_many_wide_classes_is_refused_at_once()
  -- Folding `\D` looks up each letter that has another case and adds
  -- nothing, since the class holds them all: tens of thousands took seconds.
  -- `{0}` keeps the program small, so its size refuses none of these.
  for _, class in ipairs({ "\\D", "\\W", "[\\S]", "\\P{Nd}", "[\\x{1}-\\x{10ffff}]" }) do
    local many = string.rep(class, 3000)
    assert(refusal("(?i)" .. many):find("classes are too large", 1, true), class)
    assert(refusal("(?:" .. many .. "){0}", "i"):find("classes are too large", 1, true), class)
    -- Without `i` nothing is folded.
    re(many)
    -- A hundred are within the bound.
    assert(re(string.rep(class, 100), "i"):test(string.rep("-", 100)), class)
  end
end

local function test_a_repeat_of_nothing_compiles_at_once()
  -- Each level would emit a thousand copies of the one inside it: a
  -- trillion steps, which the test's deadline would end.
  local p = re("(?:(?:(?:(?:){1000}){1000}){1000}){1000}x")
  assert(p:find("ax")!.start == 2)
  assert(re("(?:)*a"):find("a")!.text == "a")
  assert(re("(?:){5,}?"):find("b")!.text == "")
end

local function test_find_starts_where_it_is_told()
  local p = re("a.")
  assert(p:find("a1a2a3", 2)!.text == "a2")
  assert(p:find("a1a2a3", -2)!.text == "a3")
  assert(p:find("a1a2a3", -100)!.text == "a1")
  assert(p:find("a1a2a3", 6) == nil)
  assert(re("$"):find("ab", 3)!.start == 3)
  assert(re(""):find("ab", 4) == nil)
  assert(p:test("xxa1") and not p:test("a1", 2))
  -- Anchors see the whole text, not the part searched.
  assert(re("^a"):find("aa", 2) == nil)
  assert(re("\\ba"):find("aa", 2) == nil)
end

local function test_find_all_passes_over_an_empty_match_after_a_match()
  local texts: mut {string} = {}
  local starts: mut {integer} = {}
  for m in re("a*"):find_all("baaab") do
    texts[#texts + 1] = m.text
    starts[#starts + 1] = m.start
  end
  assert(#texts == 3 and texts[1] == "" and texts[2] == "aaa" and texts[3] == "")
  assert(starts[1] == 1 and starts[2] == 2 and starts[3] == 6)
  local count = 0
  for m in re(""):find_all("\u{e9}a") do
    count = count + 1
    assert(m.text == "")
  end
  assert(count == 3, "an empty pattern matches between characters, not bytes")
  local words: mut {string} = {}
  for m in re("\\w+"):find_all("one, two  three", 4) do
    words[#words + 1] = m.text
  end
  assert(#words == 2 and words[1] == "two" and words[2] == "three")
end

local function test_spans_are_where_find_all_finds()
  local pattern = re("a*|(b)")
  local text = "baaab"
  local seen: mut {string} = {}
  for start, stop, groups in pattern:spans(text) do
    local group = if groups ~= nil and groups[1] ~= 0 then text:sub(groups[1]!, groups[2]!) else "-" end
    seen[#seen + 1] = string.format("%d:%d:%s", start, stop, group)
  end
  local want: mut {string} = {}
  for m in pattern:find_all(text) do
    want[#want + 1] = string.format("%d:%d:%s", m.start, m.stop, m:group(1) or "-")
  end
  assert(table.concat(seen, " ") == table.concat(want, " "), table.concat(seen, " "))
  assert(table.concat(seen, " ") == "1:0:- 2:4:- 6:5:-", table.concat(seen, " "))
  local after: mut {integer} = {}
  for start in re("\\d"):spans("1a2b3", 2) do
    after[#after + 1] = start
  end
  assert(table.concat(after, ",") == "3,5")
  assert(re("x"):spans("abc", 9)() == nil)
end

local function test_replace_fills_in_groups()
  local email = re("(\\w+)@(?<domain>\\w+)")
  local out, count = email:replace("a@b, c@d", "$2:${1}/${domain}$$")
  assert(out == "b:a/b$, d:c/d$" and count == 2)
  assert(email:replace("a@b c@d", "[$0]", 1) == "[a@b] c@d")
  assert(select(2, email:replace("a@b", "x", 0)) == 0)
  assert(re("(a)|b"):replace("ab", "<$1>") == "<a><>")
  assert(re("(a)"):replace("a", "${1}1") == "a1")
  assert(re("x*"):replace("abc", "-") == "-a-b-c-")
  assert(re("b*"):replace("abc", "-") == "-a-c-")
  -- A template that names no group, with and without a limit.
  assert(re("\\d"):replace("a1b22", "#$$") == "a#$b#$#$")
  assert(re("\\d"):replace("a1b22", "#", 2) == "a#b#2")
  Test.raises(function() local _ = email:replace("a@b", "$3") end, "group 3")
  Test.raises(function() local _ = email:replace("a@b", "$host") end, "group host")
  Test.raises(function() local _ = email:replace("a@b", "cost: $") end, "a $ in a template")
  Test.raises(function() local _ = email:replace("a@b", "${}") end, "names no group")
  Test.raises(function() local _ = email:replace("a@b", "$99999999999999999999") end, "group")
  Test.raises(function() local _ = email:replace("a@b", "x", -1) end, "negative")
end

local function test_replace_with_calls_back_for_each_match()
  local out, count = re("\\d+"):replace_with("a1b22c333", function(m: Regex.Match): string
    return tostring(#m.text)
  end)
  assert(out == "a1b2c3" and count == 3)
  assert(re("\\d"):replace_with("123", function(m: Regex.Match): string return m.text .. m.text end, 2) == "11223")
end

local function test_split_cuts_between_matches()
  local function joined(source: string, text: string, limit?: integer): string
    return table.concat(re(source):split(text, limit), "|")
  end
  assert(joined(",", "a,b,,c") == "a|b||c")
  assert(joined(",", "a,b,") == "a|b|")
  assert(joined(",", ",a") == "|a")
  assert(joined(",", "") == "")
  assert(#re(","):split("") == 1)
  assert(joined("\\s*,\\s*", "a , b,c") == "a|b|c")
  assert(joined("", "abc") == "a|b|c")
  assert(joined("x*", "axbc") == "a|b|c")
  assert(joined(",", "a,b,c", 2) == "a|b,c")
  assert(joined(",", "a,b,c", 1) == "a,b,c")
  Test.raises(function() local _ = re(","):split("a", 0) end, "at least 1")
end

local function test_escape_makes_a_pattern_of_a_text()
  local text = "1+1=2? (a.b) [c] {d} ^$ | \\ # -\n\t"
  local p = re(Regex.escape(text))
  assert(p:find("x" .. text .. "y")!.start == 2)
  assert(not p:test("1+1=2"))
  assert(re(Regex.escape(text), "x"):test(text))
  assert(Regex.escape("abc") == "abc")
end

local function test_a_group_in_a_repeat_keeps_its_last_turn()
  -- The last turn is the empty one that ends the repeat, as in Perl.
  local m = re("(a|)+"):find("aa")!
  assert(m.text == "aa" and m:group(1) == "")
  m = re("(a|)*b"):find("aab")!
  assert(m.text == "aab" and m:group(1) == "")
  m = re("(a)*b"):find("aab")!
  assert(m.text == "aab" and m:group(1) == "a")
  m = re("(|a)*"):find("a")!
  assert(m.text == "" and m:group(1) == "")
end

local function test_find_from_the_middle_of_a_character_starts_after_it()
  -- Byte 2 is inside the two bytes of U+00E9: it reads as U+FFFD.
  assert(re("."):find("\u{e9}a", 2)!.start == 2)
  assert(re("a"):find("\u{e9}a", 2)!.start == 3)
  assert(re("\u{e9}"):find("\u{e9}a", 2) == nil)
end

local function test_a_search_passes_over_text_that_cannot_start_a_match()
  -- A literal start: a near miss, then the match; one at the very end.
  assert(re("zebra"):find("zebr zebrzebra!")!.start == 10)
  assert(re("ra"):find("xxxra")!.start == 4)
  assert(re("ra"):find("xxxr") == nil)
  -- One first byte: found after other characters, and after UTF-8.
  assert(re("q+"):find("\u{e9}\u{e9}aqq")!.text == "qq")
  -- A class whose characters reach past ASCII starts at them, and at
  -- a byte that is not UTF-8, which reads as U+FFFD.
  assert(re("[\u{e9}x]"):find("ab\u{e9}")!.start == 3)
  assert(re("\u{fffd}"):find("ab\xffc")!.start == 3)
  assert(re("[^a]"):find("aa\u{e9}")!.text == "\u{e9}")
  -- A pattern that may match empty matches at the start, even of "".
  assert(re("x*"):find("abc")!.start == 1 and re("x*"):test(""))
  -- A start at \A is only at the text's start; ^ under m is at any line.
  assert(re("\\Aab"):find("xab") == nil and re("^ab"):find("ab")!.start == 1)
  assert(re("^ab"):find("xab", 2) == nil and re("^ab", "m"):find("x\nab")!.start == 3)
  -- An alternative and a group in front still find every start.
  assert(re("(?:cat|dog)s"):find("a dogs life")!.start == 3)
  assert(re("(ab)c"):find("ababc")!.start == 3)
  assert(re("\\bword"):find("sword word")!.start == 7)
  -- A long text is searched 32 bytes a step: a start past the first
  -- steps, in the last bytes that are fewer than a step, at each end of
  -- a run of start bytes, and with more runs than a step tests.
  local pad = string.rep(".", 100)
  for _, at in ipairs({ 1, 31, 32, 33, 64, 99, 100, 101 }) do
    local text = pad:sub(1, at - 1) .. "q" .. pad:sub(at)
    assert(re("[0-9q]+"):find(text)!.start == at)
    assert(re("q"):find(text)!.start == at and re("q!?"):find(text)!.start == at)
  end
  assert(re("[0-9]"):find(pad .. "0")!.start == 101 and re("[0-9]"):find(pad .. "9")!.start == 101)
  assert(re("[0-9]"):find(pad .. "/:") == nil)
  assert(re("[acegikm]"):find(pad .. "bdm")!.start == 103)
  assert(re("[a-c]|\u{e9}"):find(pad .. "\u{e9}")!.start == 101)
  assert(re("\\w+"):find(pad .. "_")!.text == "_")
  -- A class of no character matches nowhere, and an alternative to it
  -- still matches.
  local none = "[^\\x00-\\x{10FFFF}]"
  assert(not re(none):test(pad) and re(none .. "|a"):find(pad .. "a")!.start == 101)
end

local function test_a_literal_every_match_holds_is_looked_for_first()
  -- The literal is inside, after a class: present, absent, and present
  -- only before where the search starts.
  assert(re("\\d+-foo-\\d+"):find("x 12-foo-3")!.text == "12-foo-3")
  assert(re("\\d+-foo-\\d+"):find("12-fo-3 12-oof-3") == nil)
  assert(re("\\d+-foo-\\d+"):find("1-foo-2 x", 2) == nil)
  assert(re("\\d+-foo-\\d+"):find("1-foo-2 3-foo-4", 2)!.text == "3-foo-4")
  -- Only a literal in every match is required: not one in an
  -- alternative, an optional group or a repeat that may run no turns.
  assert(re("\\w(?:foo|bar)"):find("xbar")!.text == "xbar")
  assert(re("\\w(?:foo)?z"):find("xz")!.text == "xz")
  assert(re("\\w(?:foo)*z"):find("xz")!.text == "xz")
  assert(re("\\w(?:foo){0,2}z"):find("xz")!.text == "xz")
  assert(re("\\w(?:foo)+z"):find("xz xfoofooz")!.text == "xfoofooz")
  -- Under i a letter is no literal; a character past ASCII is its bytes.
  assert(re("\\dFOO", "i"):find("1foo")!.text == "1foo")
  assert(re("\\d(?i)FOO"):find("1foo")!.text == "1foo")
  assert(re("\\d\u{e9}t\u{e9}"):find("x1\u{e9}t\u{e9}")!.start == 2)
  assert(re("\\d\u{e9}t\u{e9}"):find("1\u{e9}t\u{e8}") == nil)
  -- U+FFFD also matches a byte that begins no character.
  assert(re("\\d\u{fffd}x"):find("1\xffx")!.start == 1)
  -- Assertions between characters leave the literal whole; a literal
  -- longer than the most looked for is still matched whole.
  assert(re("\\d\\bab\\Bcd"):find("1 9abcd") == nil)
  assert(re("\\w\\b-ab"):find("x-ab")!.text == "x-ab")
  local long = string.rep("abcdefghij", 5)
  assert(re("\\d" .. long .. "\\d"):find("x1" .. long .. "2")!.start == 2)
  assert(re("\\d" .. long .. "\\d"):find("1" .. long:sub(1, 49) .. "2") == nil)
  -- In a group, and in a repeat that runs at least once.
  assert(re("\\d(ab(cd))\\d"):find("1abcd2")!:group(2) == "cd")
  assert(re("\\s(?:x\\dyz){2}"):find(" x1yzx2yz")!.start == 1)
  assert(not re("\\s(?:x\\dyz){2}"):test(" x1yxx2yx"))
  -- A long text is tested 32 offsets a step for the literal's two rarest
  -- bytes: where they stand but the rest differs, at every place in and
  -- after the steps, and at the last offset the literal fits.
  local pad = string.rep(".", 100)
  local need = re("\\d-QxZ-\\d")
  for at = 1, 101 do
    local before = pad:sub(1, at - 1)
    assert(need:find(before .. "1-QxZ-2" .. pad)!.start == at, at)
    assert(need:find(pad .. before .. "1-QxZ-2")!.start == 101 + at - 1, at)
    assert(not need:test(before .. "1-QyZ-2" .. pad), at)
    assert(not need:test(before .. "1-QxZ" .. pad), at)
    assert(not need:test(pad .. before .. "1-QxZ-"), at)
  end
  -- An anchored pattern looks for no literal: it fails or matches at once.
  local anchored = re("\\A\\d+-foo-")
  assert(anchored:find("12-foo-" .. pad)!.text == "12-foo-" and not anchored:test("12-foo-", 2))
  assert(re("^\\d+-foo-", "m"):find(pad .. "\n3-foo-")!.start == 102)
end

local function test_a_line_without_the_literal_is_passed_over()
  -- A pattern that reads no newline matches within one line: the search
  -- goes on from the start of the next line that holds the literal. The
  -- match starts at that line's start, before the literal, and not on a
  -- line before it.
  local text = "a ERROR x\nbb INFO\ncc ERROR y\n"
  assert(re(".*ERROR.*"):find(text)!.text == "a ERROR x")
  assert(re(".*ERROR.*"):find(text, 2)!.text == " ERROR x")
  assert(re(".*ERROR.*"):find(text, 10)!.text == "cc ERROR y")
  local lines: mut {string} = {}
  for m in re("\\w+ ERROR"):find_all(text) do
    lines[#lines + 1] = m.text
  end
  assert(#lines == 2 and lines[1] == "a ERROR" and lines[2] == "cc ERROR")
  -- Assertions at a line's start read the byte before it.
  assert(re("^\\w+ ERROR", "m"):find("x\nzz ERROR")!.start == 3)
  assert(re("\\bz+ ERROR"):find("x\nzz ERROR")!.start == 3)
  assert(re("^\\w+ ERROR"):find("x\nzz ERROR") == nil)
  -- The literal twice on a line, and a match ending before the second.
  assert(re("[a-z]+=1"):find("\nab=1 cd=1")!.text == "ab=1")
  -- A pattern that reads a newline is not cut at lines: \s, [^x], \D,
  -- (?s). and \n all hold one.
  assert(re("a\\s+ERROR"):find("a\n\nERROR")!.start == 1)
  assert(re("a[^x]ERROR"):find("a\nERROR")!.start == 1)
  assert(re("a\\DERROR"):find("a\nERROR")!.start == 1)
  assert(re("(?s)a.ERROR"):find("a\nERROR")!.start == 1)
  assert(re("a\nERROR"):find("a\nERROR")!.start == 1)
  assert(re("a.ERROR"):find("a\nERROR") == nil)
  -- Under i, a letter's two cases are a folded byte of the literal; k and
  -- s also fold past ASCII (U+212A, U+017F), so they still match there.
  assert(re("\\d+ error", "i"):find("x\n12 ErRoR")!.text == "12 ErRoR")
  assert(re("\\d+ error", "i"):find("12 ERR0R") == nil)
  assert(re("\\d[eE]rror"):find("1Error")!.text == "1Error")
  assert(re("\\dbook", "i"):find("1BOO\u{212a}")!.text == "1BOO\u{212a}")
  assert(re("\\dpass", "i"):find("1PA\u{17f}S")!.text == "1PA\u{17f}S")
  -- A folded byte is a letter's two cases only: "[" and "{" are 0x20
  -- apart too, but a class of them is no literal.
  assert(re("\\d[\\[{]x"):find("1{x")!.text == "1{x")
  assert(re("\\d[\\[{]x"):find("1[x")!.text == "1[x")
  assert(re("\\d[\\[{]x"):find("1;x") == nil)
  -- A literal start is found by its two rarest bytes, at every offset.
  local pad = string.rep("s", 70)
  for at = 1, 70 do
    local found = re("session zz"):find(pad:sub(1, at) .. "ession zz" .. pad)
    assert(found ~= nil and found.start == at, at)
    assert(not re("session zz"):test(pad:sub(1, at) .. "ession z" .. pad), at)
  end
end

local function test_patterns_that_backtrack_badly_run_in_linear_time()
  -- Each of these takes a backtracking engine time exponential in the
  -- text's length: at 20,000 bytes it would never finish.
  local a = string.rep("a", 20000)
  assert(not re("(a*)*[bc]"):test(a))
  assert(not re("(((a*)*)*)*[bc]"):test(a))
  -- One way through, but each start would read the rest of the text again:
  -- the square of this length is more steps than the test's deadline holds.
  local long = string.rep("a", 400000)
  assert(not re("a*[bc]"):test(long))
  assert(re("(a+)[bc]"):find(long .. "-ac")!:group(1) == "a")
  assert(not re("(a|aa)+[bc]"):test(a))
  assert(not re("(a|a)*[bc]"):test(a))
  assert(not re("(x+x+)+[yz]"):test(string.rep("x", 20000)))
  assert(not re("^(\\w+\\s?)*$"):test(string.rep("word ", 4000) .. "!"))
  assert(re("(a*)*$"):find(a)!.stop == 20000)
  assert(re("a{0,1000}a{0,1000}b"):find(a .. "b") ~= nil)
  -- With groups, each step copies the offsets threads carry.
  local groups = re(string.rep("(a?)", 40) .. "[bc]")
  assert(not groups:test(a))
end

local function test_a_pattern_prints_its_source()
  assert(tostring(re("a+b", "i")) == "Regex.Pattern /a+b/i")
  assert(re("x").source == "x" and re("x").flags == "")
end

--- Benches, to time and profile the engine. A text of about 100 KB:
--- lines of words, numbers and dates, as a log reads.
local function sample_log(): string
  local lines: mut {string} = {}
  for i = 1, 1600 do
    lines[#lines + 1] = string.format("2026-11-%02d 12:%02d:07 worker %d read %d bytes from host-%d.example.com",
      i % 28 + 1, i % 60, i % 16, i * 37, i % 9)
  end
  return table.concat(lines, "\n")
end

local function bench_test_a_literal_absent_from_a_long_text(b: Bench.B)
  local text = sample_log()
  local pattern = re("zebra")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(not pattern:test(text))
  end
end

local function bench_test_a_class_repeat_absent_from_a_long_text(b: Bench.B)
  local text = sample_log()
  local pattern = re("[A-Z]{3}\\d+")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(not pattern:test(text))
  end
end

local function bench_test_a_class_start_and_an_absent_inner_literal(b: Bench.B)
  local text = sample_log()
  local pattern = re("\\d+-foo-\\d+")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(not pattern:test(text))
  end
end

local function bench_spans_of_lines_that_hold_a_literal(b: Bench.B)
  local text = sample_log()
  local pattern = re(".*worker 7 .*")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for _ in pattern:spans(text) do
      count = count + 1
    end
    assert(count == 100)
  end
end

local function bench_spans_of_a_literal_under_i(b: Bench.B)
  local text = sample_log()
  local pattern = re("\\d+ BYTES", "i")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for _ in pattern:spans(text) do
      count = count + 1
    end
    assert(count == 1600)
  end
end

local function bench_find_all_words(b: Bench.B)
  local text = sample_log()
  local pattern = re("\\w+")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for _ in pattern:find_all(text) do
      count = count + 1
    end
    assert(count > 0)
  end
end

local function bench_spans_of_words(b: Bench.B)
  local text = sample_log()
  local pattern = re("\\w+")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for _ in pattern:spans(text) do
      count = count + 1
    end
    assert(count > 0)
  end
end

local function bench_find_all_dates_with_groups(b: Bench.B)
  local text = sample_log()
  local pattern = re("(?<year>\\d{4})-(?<month>\\d\\d)-(?<day>\\d\\d) (\\d\\d):(\\d\\d)")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local count = 0
    for m in pattern:find_all(text) do
      if m:group("day") ~= nil then count = count + 1 end
    end
    assert(count == 1600)
  end
end

local function bench_replace_hosts(b: Bench.B)
  local text = sample_log()
  local pattern = re("host-(\\d+)\\.example\\.com")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _, count = pattern:replace(text, "h$1")
    assert(count == 1600)
  end
end

local function bench_test_a_pattern_that_backtracks_badly(b: Bench.B)
  local text = string.rep("a", 10000)
  local pattern = re("(a|aa)+b")
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(not pattern:test(text))
  end
end

local function bench_compile_a_date_pattern(b: Bench.B)
  for _ = 1, b.n do
    re("(?<year>\\d{4})-(?<month>\\d\\d)-(?<day>\\d\\d)")
  end
end
