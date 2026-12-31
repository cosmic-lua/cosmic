--- Markdown as a page whose every position has its place in the text, and the other way round. A program that lets a
--- person select, mark or search in rendered Markdown stores the range of the text, which is what stays.
---
---     local Page = require("cosmic.markdown.page")
---     local text = "One *two* three"
---     local page = Page.read(text)
---     -- The person selects "two th" on the page: 6 bytes from byte 5 of the first block.
---     local from, size = page:source({ block = 1, offset = 5 }, { block = 1, offset = 11 })
---     print(text:sub(from!, from! + size! - 1)) -- two* th
---     local first, past = page:shown(from!, size!) -- the same two spots again
---
--- A [`Page.Block`] is one block of the text: its HTML, the text that this HTML shows, and its [`Page.Run`]s, which say
--- where each part of the shown text comes from. After an edit, read the new text with the page before it. A block that
--- did not change is then the same table, so a program sends and draws only the others.
---
--- Positions are bytes from 1, and a range ends before its second position. The shown text of a block is all text of its
--- HTML, as `textContent` in a browser, with one U+FFFC for each `<img>`.
---
--- What the page adds, such as a line break between two items, has no place in the text. What the page leaves out, such
--- as the `*` of emphasis, has no place on the page. A range takes the letters in it that have a place, so a range that
--- goes there and back has the same letters. Letters that stand as a whole for a part of the text, such as `<` for
--- `&lt;` in a summary, are taken as a whole.
--- @public
--- @computes

local Html = require("cosmic.html")
local Markdown = require("cosmic.markdown")

--- What stands for an image in a shown text.
local IMAGE <const> = "\u{FFFC}"

local record Shapes
  --- A part of the shown text that is from the source. The runs of a block rise in both texts.
  record Run
    --- The first byte in the shown text of the block.
    at: integer
    --- The number of bytes in the shown text.
    long: integer
    --- The first byte in the source, from the start of the block.
    from: integer
    --- The number of bytes in the source.
    taken: integer
    --- Whether the part stands as a whole for its source. Otherwise `long` is `taken`, and each byte is the byte at the
    --- same distance in the source.
    whole: boolean
  end

  --- A block of the page. The number of the block and its offset in the text are not here, because an edit ahead of it
  --- changes only those.
  record Block
    --- The block as it was read.
    node: Markdown.Node
    --- What to put in the page.
    html: Html.SafeHtml
    --- The text that `html` shows.
    shown: string
    --- Where the shown text is from, in order.
    runs: {Run}
  end

  --- A position on a page.
  record Spot
    --- The number of the block.
    block: integer
    --- The byte in its shown text, from 1. The position behind its last letter is one more than its length.
    offset: integer
  end
end

local type Run = Shapes.Run
local type Block = Shapes.Block

local NAMED <const>: {string: string} = { ["&amp;"] = "&", ["&lt;"] = "<", ["&gt;"] = ">", ["&quot;"] = '"', ["&#39;"] = "'" }

--- Returns the text that `html` shows. All that writes a [`Html.SafeHtml`] escapes `<` and `>` in text and attributes.
local function text_of(html: string): string
  if html:find("[<&]") == nil then return html end
  local bare = html:gsub("%b<>", function(tag: string): string
    return if tag:find("^<img[%s/>]") ~= nil then IMAGE else "" end
  end)
  return (bare:gsub("&#?%w+;", function(name: string): string
    local known = NAMED[name]
    if known ~= nil then return known end
    local hex, digits = name:match("^&#([xX]?)(%x+);$")
    local code = if digits ~= nil then math.tointeger(tonumber(digits, if hex == "" then 10 else 16 end)) else nil end
    return if code ~= nil and code < 0x110000 then utf8.char(code) else name end
  end))
end

--- Returns the number of the first of `runs` for which `past` is true, or one more than their number. It is then true
--- for all behind it.
local function first_of(runs: {Run}, past: function(run: Run): boolean): integer
  local low, high = 1, #runs + 1
  while low < high do
    local mid = (low + high) // 2
    if past(runs[mid]!) then high = mid else low = mid + 1 end
  end
  return low
end

--- Returns the block that shows `node`.
local function drawn(node: Markdown.Node, draw?: Markdown.Draw): Block
  local html: mut {string} = {}
  local shown: mut {string} = {}
  local runs: mut {Run} = {}
  local at, past = 1, 1
  for i, piece in ipairs(Markdown.pieces(node, draw)) do
    local markup = if piece.html ~= nil then Html.raw(piece.html!) else "" end
    local its = text_of(markup)
    html[i], shown[i] = markup, its
    local from = piece.node
    -- What shows a second time, or ahead of what stands before it, has no place: the runs rise in both texts.
    if from ~= nil and its ~= "" and from.length > 0 and from.offset >= past then
      local whole = from.kind ~= "text" or #its ~= from.length or its ~= from.text
      local last = runs[#runs]
      if not whole and last ~= nil and not last.whole and last.at + last.long == at and last.from + last.taken == from.offset then
        table.remove(runs)
        runs[#runs + 1] = { at = last.at, long = last.long + #its, from = last.from, taken = last.taken + #its, whole = false }
      else
        runs[#runs + 1] = { at = at, long = #its, from = from.offset, taken = from.length, whole = whole }
      end
      past = from.offset + from.length
    end
    at = at + #its
  end
  return { node = node, html = Html.trust(table.concat(html)), shown = table.concat(shown), runs = runs }
end

--- A text as a page.
local class Page
  type Run = Shapes.Run
  type Block = Shapes.Block
  type Spot = Shapes.Spot

  --- The text, and the offset of each block.
  document: Markdown.Document
  --- The blocks in their order.
  blocks: {Block}

  --- Returns the number of the last block that begins at or before the byte `offset` of the text, or 1.
  function block_at(self, offset: integer): integer
    local all = self.document.blocks
    local low, high = 1, #all
    while low < high do
      local mid = (low + high + 1) // 2
      if all[mid]!.offset <= offset then low = mid else high = mid - 1 end
    end
    return low
  end

  --- Returns the first byte and the size of the part of the text that the page shows from `first` to before `past`, or
  --- nil if nothing there is from the text.
  function source(self, first: Spot, past: Spot): integer?, integer?
    local all = self.document.blocks
    if past.block == first.block and past.offset <= first.offset then return nil, nil end
    local from, stop: integer?, integer?
    for n = math.max(first.block, 1), math.min(past.block, #all) do
      local runs = self.blocks[n]!.runs
      local i = if n == first.block then first_of(runs, function(run: Run): boolean return run.at + run.long > first.offset end) else 1 end
      local run = runs[i]
      if run == nil then continue end
      if n == past.block and run.at >= past.offset then break end
      from = all[n]!.offset - 1 + run.from + (if n == first.block and not run.whole then math.max(first.offset - run.at, 0) else 0 end)
      break
    end
    if from == nil then return nil, nil end
    for n = math.min(past.block, #all), math.max(first.block, 1), -1 do
      local runs = self.blocks[n]!.runs
      local i = if n == past.block then first_of(runs, function(run: Run): boolean return run.at >= past.offset end) - 1 else #runs end
      local run = runs[i]
      if run == nil then continue end
      stop = all[n]!.offset - 1 + run.from + (if n == past.block and not run.whole then math.min(past.offset - run.at, run.long) else run.taken end)
      break
    end
    if stop == nil or stop <= from then return nil, nil end
    return from, stop - from
  end

  --- Returns where the page shows the `size` bytes of the text from the byte `offset`: the first position, and the one
  --- behind the last letter. Returns nil if it shows nothing of them.
  function shown(self, offset: integer, size: integer): Spot?, Spot?
    local all = self.document.blocks
    local past = offset + size
    if #all == 0 or size <= 0 then return nil, nil end
    local first, last: Spot?, Spot?
    for n = self:block_at(offset), #all do
      local base = all[n]!.offset - 1
      if base + 1 >= past then break end
      local runs = self.blocks[n]!.runs
      local run = runs[first_of(runs, function(its: Run): boolean
        return base + its.from + its.taken > offset
      end)]
      if run == nil then continue end
      if base + run.from >= past then break end
      first = { block = n, offset = run.at + (if not run.whole then math.max(offset - base - run.from, 0) else 0 end) }
      break
    end
    if first == nil then return nil, nil end
    for n = self:block_at(past - 1), first.block, -1 do
      local base = all[n]!.offset - 1
      local runs = self.blocks[n]!.runs
      local run = runs[first_of(runs, function(its: Run): boolean return base + its.from >= past end) - 1]
      if run == nil then continue end
      last = { block = n, offset = run.at + (if not run.whole then math.min(past - base - run.from, run.long) else run.long end) }
      break
    end
    return first, last
  end

  --- Returns the byte of the text for a position on the page. For a letter from the text, that is its byte. Anywhere
  --- else it is the position behind the last such letter ahead of it in the block, or the first one of the block.
  function source_at(self, spot: Spot): integer
    local block, its = self.document.blocks[spot.block], self.blocks[spot.block]
    if block == nil or its == nil then
      return if spot.block < 1 then 1 else #self.document.text + 1 end
    end
    local runs = its.runs
    local i = first_of(runs, function(run: Run): boolean return run.at > spot.offset end) - 1
    local run = runs[math.max(i, 1)]
    if run == nil then return block.offset end
    local base, into = block.offset - 1 + run.from, spot.offset - run.at
    if into <= 0 then return base end
    if into >= run.long then return base + run.taken end
    return if not run.whole then base + into else base end
  end

  --- Returns the position on the page for the byte `offset` of the text. For a letter that the page shows, that is its
  --- position. Anywhere else it is the position behind the last such letter ahead of it in its block, or the first one of
  --- the block. An empty page has the position 1 in block 1.
  function shown_at(self, offset: integer): Spot
    local n = self:block_at(offset)
    local block, its = self.document.blocks[n], self.blocks[n]
    if block == nil or its == nil then return { block = 1, offset = 1 } end
    local at = offset - block.offset + 1
    local runs = its.runs
    local i = first_of(runs, function(run: Run): boolean return run.from > at end) - 1
    local run = runs[math.max(i, 1)]
    if run == nil then return { block = n, offset = 1 } end
    local into = at - run.from
    if into <= 0 then return { block = n, offset = run.at } end
    if into >= run.taken then return { block = n, offset = run.at + run.long } end
    return { block = n, offset = run.at + (if not run.whole then into else 0 end) }
  end
end

local record Module
  type Run = Shapes.Run
  type Block = Shapes.Block
  type Spot = Shapes.Spot
  type Page = Page
end

--- Reads `text` as a page. If `before` is the page of an earlier text, each block that did not change is the same table as
--- there. `draw` shows a node in another way, as in [`Markdown.write`]. It must give the same pieces for the same node,
--- unless `stale` returns true for the block, which is then drawn again. HTML that it makes itself must escape `<` and
--- `>` also in attributes, and may name only the characters that [`Html.escape`] names, or give their numbers: the shown
--- text is found from it. HTML that shows neither text nor an `<img>` has no place.
function Module.read(text: string, before?: Page, draw?: Markdown.Draw, stale?: function(block: Block): boolean): Page
  local known: mut {Markdown.Node: Block} = {}
  if before ~= nil then
    for _, block in ipairs(before.blocks) do
      known[block.node] = block
    end
  end
  local document = Markdown.read(text, if before ~= nil then before.document else nil end)
  local blocks: mut {Block} = {}
  for i, block in ipairs(document.blocks) do
    local old = known[block.node]
    blocks[i] = if old ~= nil and (stale == nil or not stale(old)) then old else drawn(block.node, draw) end
  end
  return { document = document, blocks = blocks }
end

--- Returns `text` as a page with one block, `node`, which a program made itself for all of it. As the page before another
--- text, it saves [`read`] nothing.
function Module.whole(text: string, node: Markdown.Node, draw?: Markdown.Draw): Page
  return { document = { text = text, blocks = { { offset = 1, node = node } } }, blocks = { drawn(node, draw) } }
end

return Module
