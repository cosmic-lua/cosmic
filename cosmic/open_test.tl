--- Tests of [`cosmic.open`].

local Open = require("cosmic.open")

local RULES: {Open.Rule} = {
  { match = [[#(\d+)]], site = "https://a.example/$1" },
  { match = [[\bnote:(\w+)]], file = "notes/$1.md" },
  { match = [[(\S+)\.log\b]], command = "tail $0 # $1 costs $$5" },
  { match = [[TODO (.+)]], comment = "Do: $1" },
}

--- What the rules give for a press at the `|` in `text`.
local function pressed(text: string, whole?: boolean): string
  local before, after = text:match("^(.-)|(.*)$")
  local out: mut {string} = {}
  for i, one in ipairs((if whole == true then Open.find_whole(RULES, after!) else Open.find(RULES, before!, after!) end)) do
    out[i] = one.kind .. " " .. one.to .. " <" .. one.left .. "|" .. one.right .. ">"
  end
  return table.concat(out, "; ")
end

local function same(got: string, wanted: string)
  assert(got == wanted, got)
end

local function test_the_match_is_at_the_place()
  same(pressed("see #12 and #3|4 or #5"), "site https://a.example/34 <#3|4>")
  same(pressed("see #12| and"), "site https://a.example/12 <#12|>")
  same(pressed("see |#12"), "site https://a.example/12 <|#12>")
  same(pressed("see| #12"), "")
  same(pressed("|"), "")
  same(pressed("TODO note:a|b #1"), "file notes/ab.md <note:a|b>; comment Do: note:ab #1 <TODO note:a|b #1>")
end

local function test_a_whole_text_is_taken_whole()
  same(pressed("|#12", true), "site https://a.example/12 <|#12>")
  same(pressed("|#12 now", true), "")
  assert(#Open.find_whole({ { match = "a|ab", file = "x" } }, "ab") == 1)
end

local function test_what_goes_in_a_line_is_one_word()
  same(pressed("a|.log"), "command tail a.log # a costs $5 <a|.log>")
  same(pressed("$(x)'|.log"), "command tail '$(x)'\\''.log' # '$(x)'\\''' costs $5 <$(x)'|.log>")
  same(pressed("-r|.log"), "")
  same(pressed("a\27[2J|.log"), "")
  -- What a program would take for an option is one at the start of a word.
  local function took(line: string): integer
    return #Open.find({ { match = [[at(\d*)(\S+)]], command = line } }, "at", "-x")
  end
  assert(took("git show HEAD$2") == 1 and took("git show $2") == 0 and took("git show $1$2") == 0 and took("$2") == 0)
end

local function test_a_rule_that_cannot_be_used()
  local function wrong(rule: Open.Rule): string
    local good, why = Open.check({ rule })
    assert(#Open.find({ rule }, "a", "b") == 0)
    return if good == nil then why.message else "" end
  end
  same(wrong({ match = "a" }), "open: rule 1, a: it has one of file, site, command and comment")
  same(wrong({ match = "a", file = "a", site = "b" }), "open: rule 1, a: it has one of file, site, command and comment")
  assert(wrong({ match = "(a", file = "a" }):find("rule 1, (a: ", 1, true) ~= nil)
  same(wrong({ match = "a", file = "a$" }), "open: rule 1, a: a $ in what it gives stands before a digit or another $")
  same(wrong({ match = "(a)", file = "$2" }), "open: rule 1, (a): match has no group 2")
  for _, line in ipairs({ "grep '$1' .", 'echo "a $1"', [[echo "it's $1"]], [[echo "\"$1"]], [[echo \$1]] }) do
    assert(wrong({ match = "(a)", command = line }):find("stands in quotes", 1, true) ~= nil, line)
  end
  for _, line in ipairs({ "grep 'a' $1 '.'", [[echo it\'s $1]], [[echo "a '" $1]], "echo '$$' $1" }) do
    assert(Open.check({ { match = "(a)", command = line } }) ~= nil, line)
  end
end

local function test_a_size_that_cannot_be_used()
  local function wrong(size: Open.Size): string
    local good, why = Open.check({}, { size })
    return if good == nil then why.message else "" end
  end
  same(wrong({ name = "Pair", match = [[\w+ \w+]] }), "")
  same(wrong({ name = "Line", match = "" }), "")
  assert(wrong({ name = "Pair", match = "(a" }):find("size 1, Pair: ", 1, true) ~= nil)
  assert(wrong({ name = "", match = "a" }):find("its name has 1 to 24 bytes", 1, true) ~= nil)
  same(wrong({ name = "Long", match = ("a"):rep(1001) }), "open: size 1, Long: it is too long")
end
