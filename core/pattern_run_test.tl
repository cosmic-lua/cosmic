--- A pattern search tries no repeat again at a place where it has failed (patch/lua/48-pattern-run-state.txt and those
--- after it), and passes over the places its first item does not match (patch/lua/52-pattern-start-state.txt and those
--- after it): it finds what trying every start finds, and its work is in proportion to the text where the pattern has no
--- `%b`, no repeat before a back reference and no more than 16 repeats that fail.

local Test = require("cosmic.test")

Test.policy{}

--- Patterns with a repeat at each place, inside captures too, and some with none, more than a search keeps the failed
--- runs of, or a back reference.
local PATTERNS <const> = { "a+$", "a*$", "a-$", "a*b", "a+b", "a-b", "[ab]+ ", "[^a]*a$", "%s*b", "%s+$", ".*b", ".+ ", ".-b ",
  "(a+)b", "(a*)()b", "()a+$", "((a+)b)$", "(a+)(b*)$", "a+a", "a*ab", "a+%f[b]", "a*%f[%z]", "%a+%s", "a+b?$", "a?b",
  "a", "ab+", "(a)%1", "(a+)%1$", "(a*)b%1", "(a-)b%1$", "%bab", "%f[a]a+ ", "", "$", "b*", "[%s]*$",
  "a%a*$", "a?a*$", "a?a-$", "a*.*b ", "a-.-b ", "a*a*b*$", "(a*)(.-)a*b$", "a?b*a* a", "(a?)a*%1b", "(a)%1a*$", "(.-)a*bab%1", "(.*)b*bb%1",
  ("a*"):rep(20) .. "b$", ("a-"):rep(20) .. "$",
  "a-", "%b*+", "(a+)%b %%1", "(a-)%b %%1b" }

--- Every text of `a`, `b` and a blank up to five bytes long, some that a `%b` pattern matches, and each after a run.
local function texts(): {string}
  local out: mut {string} = { "" }
  local from = 1
  for _ = 1, 5 do
    local upto = #out
    for i = from, upto do
      for _, byte in ipairs({ "a", "b", " " }) do
        local longer = assert(out[i]) .. byte
        out[#out + 1] = longer
      end
    end
    from = upto + 1
  end
  for _, text in ipairs({ "bb*b+", "*+", "aa %a", "aaa %ab", "bbbab", "ababbab" }) do out[#out + 1] = text end
  for i = 1, #out do
    local later = "bbbbbbb" .. assert(out[i])
    out[#out + 1] = later
  end
  return out
end

--- The first match of `pattern` in `text` at or after `init`, each start tried by an anchored search.
local function first(text: string, pattern: string, init: integer): integer?, integer?
  for at = init, #text + 1 do
    local from, to = text:find("^" .. pattern, at)
    if from ~= nil then return from, to end
  end
  return nil, nil
end

local function test_a_search_finds_what_trying_each_start_finds()
  for _, text in ipairs(texts()) do
    for _, pattern in ipairs(PATTERNS) do
      local said = ("%q in %q"):format(pattern, text)
      for init = 1, #text + 1 do
        local from, to = text:find(pattern, init)
        local want_from, want_to = first(text, pattern, init)
        assert(from == want_from and to == want_to, said)
        if from ~= nil then
          assert(text:match(pattern, init) == text:match("^" .. pattern, from), said)
        else
          assert(text:match(pattern, init) == nil, said)
        end
      end
    end
  end
end

--- Patterns by what their first item is: a byte, a class, a set, one in captures, one that may be passed over, and what
--- is no item at all.
local STARTS <const> = { "a", "ab", "a+b", "a$", "(a)(b)", "((a)b)", "()a", "()", "(()a)b", "%a", "%A%a", "%s", "%S+", "%z", "%%",
  "%$", "%.", "%d%d", "[abc]", "[^%z\1-\250]", "[%s%d]+x", "[]]", "[^]]", "[%]a-]", "[\200-\255]", "\255", "\0", "\0a", ".", "..$",
  "$", "$a", "($)", "($)a", "a*", "a?b", "a-b", "%a*%d", "(%d?)a", "%bab", "%f[%a]%a", "(%f[%d])%d", "(a)%1", "(%a)%1", "(())b", "(()())a", "a%z", "[a-z]x", ".%z",
  "[%a]b*%s", "(%s)(%s)" }

--- What `gsub` and `gmatch` do, by each start: a match that is empty where the last one ended is passed over. The text
--- with a byte 1 for each match, and how many matches there are.
local function walked(text: string, pattern: string): string, integer
  local out: mut {string} = {}
  local count = 0
  local at, last = 1, 0
  while at <= #text + 1 do
    local from, to = text:find("^" .. pattern, at)
    if from ~= nil and to ~= nil and to + 1 ~= last then
      out[#out + 1] = "\1"
      count = count + 1
      at, last = to + 1, to + 1
    else
      local kept = text:sub(at, at)
      out[#out + 1] = kept
      at = at + 1
    end
  end
  return table.concat(out), count
end

--- Checks `gsub` and `gmatch` of `pattern` over `text` by [`walked`].
local function walks_as_each_start(text: string, pattern: string)
  local said = ("%q in %q"):format(pattern, text)
  local want, matches = walked(text, pattern)
  local got, count = text:gsub(pattern, function(): string return "\1" end)
  assert(count == matches, said)
  assert(got == want, said)
  local seen = 0
  for _ in text:gmatch(pattern) do seen = seen + 1 end
  assert(seen == matches, said)
end

--- What an anchor, a bound on `gsub`, a start and the captures give after bytes are passed over.
local function test_what_follows_a_passed_place_is_as_written()
  local far = ("-"):rep(300)
  local text = far .. "ab" .. far .. "ab"
  local seen: mut {string} = {}
  for at, a, after in text:gmatch("()(%a)b()") do seen[#seen + 1] = ("%s %s %s"):format(at, a, after) end
  assert(table.concat(seen, ";") == "301 a 303;603 a 605", table.concat(seen, ";"))
  local swapped, count = text:gsub("(%a)(b)", "%2%1", 1)
  assert(swapped == far .. "ba" .. far .. "ab" and count == 1)
  swapped, count = text:gsub("(%a)(b)", "%2%1", 0)
  assert(swapped == text and count == 0)
  for _, pattern in ipairs({ "^a", "^%a", "^-a" }) do
    local same, none = text:gsub(pattern, "x")
    assert(same == text and none == 0, pattern)
    assert(text:find(pattern) == nil and text:match(pattern) == nil, pattern)
  end
  assert(text:gsub("^-", "") == text:sub(2))
  assert(text:find("^a", 301) == 301 and text:find("%a", 302) == 302 and text:find("%a", 303) == 603)
  local found, _, first_taken, second_taken = ("a)b"):find("(())b")
  assert(found == 3 and first_taken == "" and second_taken == 3)
end

local function test_a_walk_of_the_matches_is_that_of_each_start()
  for _, text in ipairs(texts()) do
    for _, pattern in ipairs(PATTERNS) do walks_as_each_start(text, pattern) end
  end
end

--- A long search makes a set of the bytes the first item matches: these texts are long enough for that, and two hold
--- every byte. In the last two a first item matches at most places, where a search stops looking for it.
local function test_a_long_search_finds_what_trying_each_start_finds()
  local every: mut {string} = {}
  for c = 0, 255 do
    local byte = string.char(c)
    every[#every + 1] = byte
  end
  local bytes = table.concat(every)
  local long <const> = { bytes .. bytes .. "ab \0a", ("-"):rep(300) .. bytes:reverse(),
    ("-"):rep(600) .. "aab]12x \200\255$a  ", ("-"):rep(256) .. "a", ("-"):rep(257), ("a-"):rep(300) .. "ab",
    ("a"):rep(300) .. "-ab", (("a"):rep(63) .. "-"):rep(6) .. "ab" }
  for _, text in ipairs(long) do
    for _, pattern in ipairs(STARTS) do
      walks_as_each_start(text, pattern)
      local from, to = text:find(pattern)
      local want_from, want_to = first(text, pattern, 1)
      assert(from == want_from and to == want_to, pattern)
    end
  end
end

--- Trying each start of these runs is some 500,000,000,000 steps in one call, which no test's time allows; a try of the
--- run is 1,000,000.
local function test_a_long_run_is_searched_once()
  local size = 1000000
  local run = ("a"):rep(size)
  for _, pattern in ipairs({ "a+$", "a*$", "a-$", "(a+)$", "()a+$", "[^b]*$", "%a*c", ".*c", ".-c",
    "aa*$", "a?a*$", "(a)(a-)$", "a*.*c", "a-.-c", "a+a+a+$", "aaa*a?a*c", "(b?)%1a*$",
    "a+" .. ("b*c-"):rep(16) .. "d" }) do
    local text = run .. "b"
    local from = text:find(pattern)
    assert(from == nil or from > size, pattern)
    local _, count = text:gsub(pattern, "")
    assert(count <= 1, pattern)
    for found in text:gmatch(pattern) do assert(#found <= 1, pattern) end
  end
end

--- A malformed pattern raises as it did, and one that no start reaches the fault of does not.
local function test_a_malformed_pattern_raises_from_its_first_start()
  for _, pattern in ipairs({ "[a", "a+%", "(a+", "a+)", "a*[b" }) do
    Test.raises(function() local _ = ("aab"):find(pattern .. "") end)
  end
  local unread = "a+%"
  assert(("bbb"):find(unread .. "") == nil)
  assert(("b"):rep(600):find(unread .. "") == nil)
  Test.raises(function() local _ = (("b"):rep(600) .. "a"):find(unread .. "") end)
end
