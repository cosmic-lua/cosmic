--- Holds [`cmd.cosmic.tabos.tap`]: which lines a word of a terminal offers.

local Tap = require("cmd.cosmic.tabos.tap")

local PATHS <const> = { "sky.tl", "stars.csv", "sky.png", "notes/a.md", "notes/deep/b.tl" }

local function offered(word: string, line?: string, at?: string): string
  local got = Tap.offer({ spot = { before = word, after = "", at = at or "~" }, line = line or "", at = at or "~" }, PATHS)
  if got == nil then return "none" end
  return got.word .. ": " .. table.concat(got.lines, " | ")
end

local function test_a_file_offers_what_its_kind_is_for()
  assert(offered("sky.tl") == "sky.tl: cosmic sky.tl | edit sky.tl | cosmic check sky.tl", offered("sky.tl"))
  assert(offered("stars.csv") == "stars.csv: open stars.csv | edit stars.csv | cat stars.csv")
  assert(offered("sky.png") == "sky.png: open sky.png")
  assert(offered("(stars.csv).") == offered("stars.csv"), "what a sentence puts around it")
end

local function test_a_name_is_read_where_the_shell_is()
  assert(offered("b.md") == "none")
  assert(offered("a.md", nil, "~/notes") == "a.md: open a.md | edit a.md | cat a.md")
  assert(offered("../sky.png", nil, "~/notes") == "../sky.png: open ../sky.png")
  assert(offered("~/sky.png", nil, "~/notes") == "~/sky.png: open ~/sky.png")
  assert(offered("../../sky.png", nil, "~/notes") == "none")
  assert(offered("/etc/sky.png") == "none")
  assert(offered("notes/") == "notes/: ls notes/ | cd notes/")
end

local function test_a_line_that_was_entered_runs_again()
  assert(offered("echo", "echo a b") == ": echo a b", offered("echo", "echo a b"))
  assert(offered("stars.csv", "wc ../stars.csv") == "stars.csv: wc ../stars.csv | open stars.csv | edit stars.csv | cat stars.csv")
end

local function test_a_site_is_quoted()
  assert(offered("https://a.example/?b=1&c=$(d)") == "'https://a.example/?b=1&c=$(d)': open 'https://a.example/?b=1&c=$(d)'")
  assert(offered("https://a.example/'x") == "none")
  assert(offered("https://a.example/\u{202e}x") == "none", "a sign that turns what is read")
end

local function test_other_words_offer_nothing()
  for _, word in ipairs({ "words", "-rf", "$(x)", "a;b", "", "..." }) do
    assert(offered(word) == "none", word)
  end
end
