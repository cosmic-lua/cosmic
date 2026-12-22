--- [`cmd.cosmic.reflow`]: help prose laid out again at one width.

local Reflow = require("cmd.cosmic.reflow")
local tool_fixture = require("internal.build.tool_fixture")
local Test = require("cosmic.test")

--- The program itself, which the check of every verb's help starts.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_a_code_span_is_not_broken()
  local got = Reflow.wrapped("run `cosmic fetch <url> | cosmic json '$.items'` to list them", 30)
  assert(got == "run `cosmic fetch <url> |\ncosmic json '$.items'` to list\nthem", got)
  local fits = Reflow.wrapped("run `cosmic fetch <url>` to list them", 20)
  assert(fits == "run\n`cosmic fetch <url>`\nto list them", fits)
end

local function test_a_code_span_keeps_its_spaces()
  local got = Reflow.wrapped("the  line is `<hex>  <name>`,  as\n`a\nb` is", 80)
  assert(got == "the line is `<hex>  <name>`, as `a b` is", got)
  local item = Reflow.text("- run `cosmic\n  fetch` now", 70)
  assert(item == "- run `cosmic fetch` now", item)
end

local function test_a_paragraph_is_joined_and_wrapped_again()
  local text = "one two three four five six\nseven\neight nine ten"
  local laid = Reflow.text(text, 14)
  assert(laid == "one two three\nfour five six\nseven eight\nnine ten", laid)
end

local function test_an_item_wraps_under_its_first_word()
  local text = "- alpha beta gamma delta\n  epsilon\n- zeta"
  local laid = Reflow.text(text, 16)
  assert(laid == "- alpha beta\n  gamma delta\n  epsilon\n- zeta", laid)
end

local function test_indented_lines_and_blank_lines_are_kept()
  local text = "Run it:\n\n    cosmic agent ask 'a very long command line that is wider than the width'\n\nthen stop"
  local laid = Reflow.text(text, 20)
  assert(laid == text, laid)
end

local function test_a_word_wider_than_the_width_keeps_its_own_line()
  local laid = Reflow.text("a `cosmic.agent.openrouter` b", 10)
  assert(laid == "a\n`cosmic.agent.openrouter`\nb", laid)
  assert(#Reflow.too_wide(laid, 10) == 0, laid)
end

local function test_too_wide_names_the_lines_over_the_width()
  local found = Reflow.too_wide("short\nthis line is too wide\n    so is this verbatim one", 10)
  assert(#found == 1 and found[1] == "line 2: this line is too wide", table.concat(found, "\n"))
end

--- Every text `cosmic help` prints (each verb's, the index and `exit`)
--- keeps its prose within 80 columns. A command, an example or a usage
--- line is not wrapped, and is not held to it.
local function test_every_help_text_keeps_its_prose_within_the_width(tmp: string)
  local chunk = [[
local Reflow = require("cmd.cosmic.reflow")
local texts = assert(require("internal.build.help_source").texts())
local names = {}
for name in pairs(texts) do names[#names + 1] = name end
table.sort(names)
for _, name in ipairs(names) do
  local shown = if name == "" then "(index)" else name end
  local body = texts[name]!:gsub("^usage: [^\n]*\n", "")
  for _, line in ipairs(Reflow.too_wide(body, 80)) do
    print(shown .. ": " .. line)
  end
  print("checked " .. shown)
end
]]
  local ran = tool_fixture.cosmic(tmp, { "-e", chunk })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find("checked agent\n", 1, true) ~= nil and ran.out:find("checked test\n", 1, true) ~= nil, ran.out)
  local wide = ran.out:gsub("checked [^\n]*\n", "")
  assert(wide == "", "help prose wider than 80 columns:\n" .. wide)
end
