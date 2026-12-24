--- Fuzz properties for [`cosmic.highlight`]: for any text the spans are in order, apart and inside the text, and the
--- colors of a terminal change no byte of it. `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Highlight = require("cosmic.highlight")
local Test = require("cosmic.test")

Test.policy{}

local LANGUAGES <const>: {Highlight.Language} = { "json", "markdown", "shell", "sql", "teal" }

--- What opens, ends or escapes something in one of the languages.
local PIECES <const> = { "\"", "'", "`", "```", "```teal\n", "~~~", "~~~~sql\n", "\\", "[[", "]]", "[=[", "--", "--[[", "/*", "*/", "#", "#!",
  "# ", "$", "${", "}", "{", "(", ")", "<", ">", "<http://", "](", "[", "]", "*", "**", "_", "- ", "> ", "1. ", ":", ".", ",", ";", "=", "!", "?1", "@x",
  "\"a\": ", "local", "record", "mut", "is", "continue", "function", "select", "null", "if", "do", "Name", "MAX", "x", "é", "\xff",
  "1", "-2.5e3", "0x", " ", "\t", "\n", "\n", "\r\n", "\r", "\0" }

--- A text of the pieces and of any bytes.
local function gen(src: Fuzz.Source): string
  local parts: mut {string} = {}
  while Fuzz.more(src, #parts, 40) do
    parts[#parts + 1] = if src:int(0, 9) == 0 then Fuzz.bytes(src, 3) else Fuzz.pick(src, PIECES) end
  end
  return table.concat(parts)
end

--- Whether the spans of `text` in each of the languages are in order, apart and inside it, and why not.
local function holds(text: string): boolean, string
  for _, language in ipairs(LANGUAGES) do
    local at = 1
    for _, span in ipairs(Highlight.spans(text, language)) do
      Fuzz.label(language .. " " .. span.kind)
      if span.length < 1 then return false, language .. ": an empty span" end
      if span.offset < at then return false, language .. ": two spans overlap" end
      at = span.offset + span.length
    end
    if at > #text + 1 then return false, language .. ": a span past the end" end
    if text:find("\27", 1, true) == nil and Highlight.terminal(text, language):gsub("\27%[[%d;]*m", "") ~= text then
      return false, language .. ": the colors changed the text"
    end
  end
  return true, ""
end

local function fuzz_spans_are_in_order_and_apart(): Fuzz.Target
  return Fuzz.target({ name = "highlighted spans", gen = gen, check = holds,
    requires = { "json property", "markdown strong", "markdown comment", "shell function", "sql comment", "teal keyword", "teal string" } })
end
