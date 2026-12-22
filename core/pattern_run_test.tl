--- A pattern search tries no repeat again at a place where it has failed (patch/lua/48-pattern-run-state.txt and those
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

--- What `gsub` and `gmatch` do, by each start: a match that is empty where the last one ended is passed over.
local function test_a_walk_of_the_matches_is_that_of_each_start()
  for _, text in ipairs(texts()) do
    for _, pattern in ipairs(PATTERNS) do
      local out: mut {string} = {}
      local spans: mut {string} = {}
      local at, last = 1, 0
      while at <= #text + 1 do
        local from, to = text:find("^" .. pattern, at)
        if from ~= nil and to ~= nil and to + 1 ~= last then
          out[#out + 1] = "<" .. text:sub(from, to) .. ">"
          spans[#spans + 1] = text:sub(from, to)
          at, last = to + 1, to + 1
        else
          out[#out + 1] = text:sub(at, at)
          at = at + 1
        end
      end
      local said = ("%q in %q"):format(pattern, text)
      local got, count = text:gsub(pattern, function(): string return "\1" end)
      assert(count == #spans, said)
      assert(got == (table.concat(out):gsub("<[^>]*>", "\1")), said)
      local seen = 0
      for _ in text:gmatch(pattern) do seen = seen + 1 end
      assert(seen == #spans, said)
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
end
