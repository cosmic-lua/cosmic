--- The work of [`cosmic.highlight`] on text chosen to slow it, held to a ratio: four times the text costs about four
--- times as much, where a quadratic form costs about sixteen times. The looks ahead are C that allocates nothing, so CPU
--- time is held ([`lang.cpu_time`]).

local CpuTime = require("lang.cpu_time")
local Highlight = require("cosmic.highlight")
local Test = require("cosmic.test")

Test.policy{}

--- Holds the work on each of `openers`, which open something and never end it, to its length.
local function check(language: Highlight.Language, openers: {string})
  for _, opener in ipairs(openers) do
    local small, large = opener:rep(4000), opener:rep(16000)
    local ok, why = CpuTime.within(function()
      local _ = Highlight.spans(small, language)
    end, function()
      local _ = Highlight.spans(large, language)
    end, 9)
    assert(ok, "four times `" .. opener .. "` cost more than nine times as much: " .. why)
  end
end

local function test_data_is_read_in_linear_work()
  check("json", { "\"", "\"a\n", "\" " })
  check("sql", { "\"a'", "/*", "- ", "a(" })
end

local function test_shell_is_read_in_linear_work()
  check("shell", { "\"'", "${", "a=\\", "#a" })
end

local function test_markdown_is_read_in_linear_work()
  check("markdown", { "[", "[a](", "*a ", "_a `", "``a`", "```\n", "~~~~\n```\n", "```md\n", "`a``" })
end

local function test_a_link_that_never_closes_is_read_in_linear_work()
  local function brackets(count: integer): string return ("["):rep(count) .. "](" end
  local small, large = brackets(16000), brackets(64000)
  local ok, why = CpuTime.within(function()
    local _ = Highlight.spans(small, "markdown")
  end, function()
    local _ = Highlight.spans(large, "markdown")
  end, 9)
  assert(ok, why)
end

local function test_teal_is_read_in_linear_work()
  check("teal", { "\"", "[[", "({", "a.", "a:" })
end
