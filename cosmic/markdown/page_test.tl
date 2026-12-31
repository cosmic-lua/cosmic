--- What [`cosmic.markdown.page`] says of positions, for the marks that a person writes and for any text.

local Fuzz = require("cosmic.fuzz")
local Html = require("cosmic.html")
local HtmlTree = require("cosmic.html.tree")
local Markdown = require("cosmic.markdown")
local Page = require("cosmic.markdown.page")
local Test = require("cosmic.test")

Test.policy{}

--- What the page shows of a range of `text`, and the range that this comes from: `[SHOWN=SOURCE]`.
local function there(text: string, words: string): string
  local page = Page.read(text)
  local at = assert(text:find(words, 1, true))
  local first, past = page:shown(at, #words)
  if first == nil or past == nil then return "nothing" end
  local shown = page.blocks[first.block]!.shown:sub(first.offset, if past.block == first.block then past.offset - 1 else -1 end)
  local from, size = page:source(first, past)
  return "[" .. shown .. "=" .. text:sub(from!, from! + size! - 1) .. "]"
end

--- The range of `text` that shows `words`, the only ones in a block.
local function back(text: string, words: string): string
  local page = Page.read(text)
  for n, block in ipairs(page.blocks) do
    local at = block.shown:find(words, 1, true)
    if at ~= nil then
      local from, size = page:source({ block = n, offset = at }, { block = n, offset = at + #words })
      return if from == nil or size == nil then "nothing" else text:sub(from, from + size - 1) end
    end
  end
  return "not shown"
end

local function test_a_selection_is_its_range_of_the_text()
  assert(back("One *two* three", "two") == "two")
  assert(back("One *two* three", "One two") == "One *two")
  assert(back("a [link](x.md) b", "link b") == "link](x.md) b")
  assert(back("> - one\n>   two", "one\ntwo") == "one\n>   two")
  assert(back("| a | b |\n|-|-|\n| c | d |", "c\nd") == "c | d")
  assert(back("```lua\nlocal a\n```", "local a") == "local a")
  assert(back("a\r\nb", "a\nb") == "a\r\nb")
end

local function test_letters_that_stand_for_more_are_taken_as_a_whole()
  assert(back("<details>\n<summary>a &lt;b</summary>\n\nx\n</details>", "<") == "&lt;")
  assert(back("```\n\tx\n```", "  x") == "\tx", "a part of a tab is the tab")
end

local function test_a_range_of_the_text_is_what_it_shows()
  assert(there("One *two* three", "*two*") == "[two=two]")
  assert(there("[a](b.md) c", "b.md") == "nothing")
  assert(there("[a](b.md) c", "](b.md) c") == "[ c= c]")
  assert(there("```lua\nx\n```", "lua\nx") == "[x=x]")
end

local function test_a_range_goes_over_blocks()
  local text = "# One\n\n---\n\ntwo *three*\n"
  local page = Page.read(text)
  local from, size = page:source({ block = 1, offset = 2 }, { block = 3, offset = 7 })
  assert(text:sub(from!, from! + size! - 1) == "ne\n\n---\n\ntwo *th")
  local first, past = page:shown(from!, size!)
  assert(first!.block == 1 and first!.offset == 2 and past!.block == 3 and past!.offset == 7)
  -- The end of a block and the start of the next one are both there.
  from, size = page:source({ block = 1, offset = 4 }, { block = 3, offset = 1 })
  assert(from == nil and size == nil)
  first, past = page:shown(8, 3)
  assert(first == nil and past == nil, "a rule shows no letter")
end

local function test_a_position_without_a_letter_is_beside_one()
  local page = Page.read("a **b**\n\n---\n\nc")
  assert(page:shown_at(3).offset == 3, "in the first mark")
  assert(page:source_at({ block = 1, offset = 3 }) == 5)
  assert(page:source_at({ block = 1, offset = 4 }) == 6)
  assert(page:source_at({ block = 2, offset = 1 }) == 10)
  assert(page:shown_at(11).block == 2)
  assert(page:source_at({ block = 9, offset = 1 }) == 16)
  local empty = Page.read("")
  assert(empty:source_at({ block = 1, offset = 1 }) == 1 and empty:shown_at(1).block == 1)
  assert(empty:source({ block = 1, offset = 1 }, { block = 1, offset = 2 }) == nil and empty:shown(1, 1) == nil)
end

local function test_what_a_program_draws_stands_as_a_whole()
  -- The picture and its source have three bytes each, and stand beside letters.
  local page = Page.read("`x`b", nil, function(node: Markdown.Node): {Markdown.Piece}?
    return if node.kind == "code" then { { html = Html.trust("<img>"), node = node } } else nil end
  end)
  assert(page:source_at({ block = 1, offset = 2 }) == 1)
  local from, size = page:source({ block = 1, offset = 2 }, { block = 1, offset = 5 })
  assert(from == 1 and size == 4)
  local first, past = page:shown(2, 1)
  assert(first!.offset == 1 and past!.offset == 4)
  assert(page:source({ block = 1, offset = 2 }, { block = 1, offset = 2 }) == nil, "a cursor holds nothing")
end

local function test_a_program_draws_a_node_of_its_own()
  local text = "a<b"
  local page = Page.whole(text, { kind = "code_block", offset = 1, length = 3, kids = { { kind = "text", offset = 1, length = 3, kids = {}, text = text } } })
  local block = page.blocks[1]!
  assert(Html.raw(block.html) == "<pre><code>a&lt;b</code></pre>\n" and block.shown == "a<b\n" and #block.runs == 1)
  local from, size = page:source({ block = 1, offset = 2 }, { block = 1, offset = 5 })
  assert(from == 2 and size == 2)
  -- The same text, read, is no code block.
  assert(Page.read(text, page).blocks[1]!.shown == "a<b\n" and Page.read(text, page).blocks[1]!.node.kind == "paragraph")
end

local function test_a_stale_block_is_drawn_again()
  local n = 0
  local function draw(node: Markdown.Node): {Markdown.Piece}?
    if node.kind == "paragraph" then n = n + 1 end
    return nil
  end
  local page = Page.read("a\n\nb", nil, draw)
  page = Page.read("a\n\nb", page, draw)
  assert(n == 2)
  local _ = Page.read("a\n\nb", page, draw, function(block: Page.Block): boolean
    return block.shown == "b\n"
  end)
  assert(n == 3)
end

local TOKENS <const> = { "# ", "`", "``", "```\n", "```js\n", "*", "**", "_", "~~", "[", "](", "](http://a.b 't')", "[](a)", ")", "![", "<", ">", "<http://a.b/>",
  "&", "&lt;", "\\", "\"", "> ", "- ", "1. ", "\n", "\n\n", "|", "| a | b |\n|---|:-:|\n", "\n<details>\n", "<summary>", "</summary>\n", "\n</details>\n", "---\n",
  "    ", "\t", " ", "  \n", "a", "b c", "2026-12-25T18:11:05Z", "\0", "\r\n", "\xc3\xa9", "\xf0\x9f\x98\x80" }

local function gen_text(src: Fuzz.Source): string
  local parts: mut {string} = {}
  while Fuzz.more(src, #parts, 40) do parts[#parts + 1] = Fuzz.pick(src, TOKENS) end
  return table.concat(parts)
end

--- Adds the text of `nodes` to `out`, as `textContent` has it.
local function content(out: mut {string}, nodes: {HtmlTree.Node})
  for _, node in ipairs(nodes) do
    if node.kind == "element" and node.name == "img" then out[#out + 1] = "\u{FFFC}" end
    if node.kind == "text" then
      out[#out + 1] = node.text
    elseif node.kind == "element" then
      content(out, node.children)
    end
  end
end

--- Draws code as a picture and the text of a link as other letters, which can have the length of their source.
local function pictures(node: Markdown.Node): {Markdown.Piece}?
  if node.kind == "code" then return { { html = Html.trust("<img>"), node = node } } end
  if node.kind == "link" then return { { html = Html.escape("<link>"), node = node } } end
  return nil
end

--- Why a position of the page of `text` is wrong, or nil. It looks at each letter by itself, without the search.
local function wrong(text: string, draw?: Markdown.Draw): string?
  local page = Page.read(text, nil, draw)
  local last = 0
  for n, block in ipairs(page.blocks) do
    local out: mut {string} = {}
    content(out, assert(HtmlTree.read(Html.raw(block.html), { inside = "div" })).children)
    if table.concat(out) ~= block.shown then
      return ("the page shows %q and not %q"):format(table.concat(out), block.shown)
    end
    local base, placed = page.document.blocks[n]!.offset - 1, 1
    for _, run in ipairs(block.runs) do
      Fuzz.label(if not run.whole then "letters" else "whole" end)
      if run.at < placed or base + run.from <= last or run.long < 1 or run.taken < 1 then
        return "the runs do not rise"
      end
      if block.shown:sub(placed, run.at - 1):find("%S") ~= nil then
        return ("%q has no place"):format(block.shown:sub(placed, run.at - 1))
      end
      placed, last = run.at + run.long, base + run.from + run.taken - 1
      for i = 0, run.long - 1 do
        local spot: Page.Spot = { block = n, offset = run.at + i }
        local wanted = base + run.from + (if not run.whole then i else 0 end)
        local letter, there_ = block.shown:sub(spot.offset, spot.offset), text:sub(wanted, wanted)
        if not run.whole and letter ~= there_ and not (letter:find("%s") ~= nil and there_:find("%s") ~= nil) then
          return ("%q is %q in the text"):format(letter, there_)
        end
        if page:source_at(spot) ~= wanted then
          return ("letter %d of block %d is not at %d"):format(spot.offset, n, wanted)
        end
        local from, size = page:source(spot, { block = n, offset = spot.offset + 1 })
        if from ~= wanted or size ~= (if not run.whole then 1 else run.taken end) then
          return ("the range of letter %d of block %d"):format(spot.offset, n)
        end
        local first, past = page:shown(from!, size!)
        local whole = run.whole
        if first == nil or past == nil or first.block ~= n or past.block ~= n or first.offset ~= (if whole then run.at else spot.offset end) or
            past.offset ~= (if whole then run.at + run.long else spot.offset + 1 end) then
          return ("letter %d of block %d does not come back"):format(spot.offset, n)
        end
        local at = page:shown_at(wanted)
        if at.block ~= n or at.offset ~= first.offset then
          return ("byte %d is not at letter %d"):format(wanted, spot.offset)
        end
      end
    end
    if block.shown:sub(placed):find("%S") ~= nil then
      return ("%q has no place"):format(block.shown:sub(placed))
    end
  end
  return nil
end

local function fuzz_each_letter_has_its_place(): Fuzz.Target
  return Fuzz.target({ name = "markdown page letters", gen = gen_text, check = function(input: string): boolean, string
    local why = wrong(input) or wrong(input, pictures)
    return why == nil, why or ""
  end, requires = { "letters", "whole" } })
end

--- A range between any two positions has the letters with a place between them, there and back.
local function fuzz_a_range_there_and_back_has_the_same_letters(): Fuzz.Target
  return Fuzz.target({ name = "markdown page ranges", gen = function(src: Fuzz.Source): string
    return tostring(src:int(0, 200)) .. " " .. tostring(src:int(1, 60)) .. " " .. gen_text(src)
  end, check = function(input: string): boolean, string
    local from, size, text = input:match("^(%d+) (%d+) (.*)$")
    if text == nil then return true, "" end
    local offset, long = math.tointeger(tonumber(from))! % (#text + 1) + 1, math.tointeger(tonumber(size))!
    local page = Page.read(text)
    local first, past = page:shown(offset, long)
    if first == nil or past == nil then
      Fuzz.label("nothing")
      return true, ""
    end
    Fuzz.label(if first.block == past.block then "in a block" else "over blocks" end)
    local start, taken = page:source(first, past)
    if start == nil or taken == nil then return false, "it does not come back" end
    local again, stop = page:shown(start, taken)
    if again == nil or stop == nil or again.block ~= first.block or again.offset ~= first.offset or stop.block ~= past.block or stop.offset ~= past.offset then
      return false, "the way there again ends elsewhere"
    end
    -- What the range gained or lost at its ends shows no letter of its own, or is a part of a letter that stands for more.
    if start > offset and page:shown(offset, start - offset) ~= nil then
      return false, "it lost letters at its start"
    end
    if start + taken < offset + long and page:shown(start + taken, offset + long - start - taken) ~= nil then
      return false, "it lost letters at its end"
    end
    return true, ""
  end, requires = { "nothing", "in a block", "over blocks" } })
end

--- A page read on from another is the page of the text alone.
local function fuzz_a_page_read_on_is_as_one_read_whole(): Fuzz.Target
  return Fuzz.target({ name = "markdown page read on", gen = function(src: Fuzz.Source): string
    local whole = gen_text(src)
    local at = src:int(0, #whole)
    return whole .. "\1" .. whole:sub(1, at) .. gen_text(src) .. whole:sub(src:int(at, #whole) + 1)
  end, check = function(input: string): boolean, string
    local cut = input:find("\1", 1, true) or (#input + 1)
    local before, text = Page.read(input:sub(1, cut - 1)), input:sub(cut + 1)
    local on, whole = Page.read(text, before), Page.read(text)
    if #on.blocks ~= #whole.blocks then return false, "another number of blocks" end
    for i, block in ipairs(on.blocks) do
      local other = whole.blocks[i]!
      if Html.raw(block.html) ~= Html.raw(other.html) or #block.runs ~= #other.runs or on.document.blocks[i]!.offset ~= whole.document.blocks[i]!.offset then
        return false, "another block " .. tostring(i)
      end
      Fuzz.label(if before.blocks[i] == block then "kept" else "drawn" end)
    end
    return true, ""
  end, requires = { "kept", "drawn" } })
end
