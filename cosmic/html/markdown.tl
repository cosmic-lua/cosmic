--- A web page written as Markdown: its words, with the links, headings, lists, tables and code that plain text loses.
---
---     local HtmlMarkdown = require("cosmic.html.markdown")
---     local HtmlTree = require("cosmic.html.tree")
---     local page = assert(HtmlTree.read('<h1>Tea</h1><p>Ask <a href="/shop">the <b>shop</b></a>.'))
---     print(HtmlMarkdown.write(page, { base = "https://example.com/" }))
---     -- # Tea
---     --
---     -- Ask [the **shop**](https://example.com/shop).
---
--- It is for a program or a model that reads pages. The whole page is written, menus and all. To write only the main
--- part, pass `HtmlTree.elements(page, "main")[1]` when present.
---
--- The output includes the text from [`HtmlTree.text`] and image `alt` text. Words that look like Markdown are
--- escaped, so a page cannot write a heading, a link, or raw HTML that it does not have. (A reader that links bare
--- URLs and addresses, as GitHub's does, still links them.) Only `http`, `https`, `mailto`, and relative URLs become
--- links. Other URLs and in-page anchors (`#notes`) are written as plain text. The text itself is still untrusted.
---
--- What Markdown cannot represent is simplified:
---
--- - A heading or a cell is one line, so the blocks in it run together separated by a space.
--- - A table is treated as layout, with its rows written one under another, if it has a single column, a single row
---   with no header, or a cell or caption containing a table, list, heading, `<pre>`, quote, or second paragraph. A
---   table whose first row is not a header gets an empty header row. A cell spanning several columns or rows is
---   written once.
--- - Quotes and lists nest at most 10 deep, and deeper nesting stays at that depth.
--- - A link around several blocks applies to the first block only. Links in a `<pre>` and emphasis that Markdown
---   cannot parse back are omitted.
---
--- Each line of a list or a quote repeats what opens it, so a crafted page can expand about 100 times in Markdown.
--- Written URLs are capped at 10 MB in total (since a long `<base>` repeats across links), and at most 20 MB of the
--- base are read to resolve them. Links past either limit are written as plain text.
---
--- The dialect is CommonMark with the tables and `~~` of GitHub Flavored Markdown (GFM), which [`cosmic.markdown`]
--- also reads.
--- @public
--- @computes

local HtmlTree = require("cosmic.html.tree")
local ShownElements = require("cosmic.html.shown")
local Url = require("cosmic.url")

local record HtmlMarkdown
  record Options
    --- The page's URL, used to turn relative links and images into full URLs. Without it, they stay as written on the
    --- page. A `<base>` element also counts when it is inside the converted content. One in the page's head is not in
    --- its `<main>`.
    base?: string
  end
end

local type Element = HtmlTree.Element
local type Node = HtmlTree.Node

--- The deepest nesting of quotes and lists. Each line of a nested block repeats what opens them.
local MAX_DEPTH <const> = 10
--- The longest URL written; a longer one is left out, and a link's words stay.
local MAX_URL <const> = 2000
--- The most bytes of URLs written. A `<base>`, or a link a browser makes again in each paragraph, is written many times
--- for a few bytes of the page.
local MAX_URLS <const> = 10000000
--- The most bytes of the base read, over all relative URLs resolved against it.
local MAX_RESOLVED <const> = 20000000
--- The longest `href`, `src`, or `class` read; longer values are ignored. Table lookup compares the whole string, so
--- a long value repeated in each paragraph costs its length each time.
local MAX_ATTRIBUTE <const> = 2 * MAX_URL
--- The most empty cells written, over all tables: `colspan` makes many of a few bytes.
local MAX_PADDING <const> = 20000

--- Remaining page-wide budgets and cached attribute results. A browser repeats an unclosed `<b>` or `<a>` in each
--- paragraph with the same attributes, so parsed attribute values are cached.
local record Limits
  mut urls: integer
  mut resolved: integer
  mut padding: integer
  --- What [`target`] says of each `href` and `src`, or false for nil.
  targets: mut {string: string | false}
  --- What [`language`] says of each `class`, or false for nil.
  languages: mut {string: string | false}
end

--- A link's target. A link is written once, on the first block that has words of it.
local record Link
  url: string
  mut written: boolean
end

--- How words are shown.
local record Style
  strong: boolean
  em: boolean
  strike: boolean
  --- Whether the words are code.
  code: boolean
  link?: Link
end

--- Words of one style, and what is ahead of them: "", " ", or a line feed for a `<br>`.
local record Run
  gap: string
  style: Style
  parts: mut {string}
  --- An image's URL: the words are what stands in for it.
  image?: string
end

-- Text -------------------------------------------------------------------------------------------------------------------

--- Returns `text` with a `\` before each character that Markdown would interpret. Line-start syntax is left to
--- [`guarded`]. When `cell` is true, `|` is escaped too.
local function escaped(text: string, cell: boolean): string
  return (text:gsub("()([\\`*_%[%]<&~|!])", function(at: integer, c: string): string
    local bare = false
    if c == "_" then
      -- Between two letters it opens and closes nothing.
      bare = text:find("^%w_%w", at - 1) ~= nil
    elseif c == "<" then
      -- Ahead of anything but a space it may begin a tag, or an address: `<1@example.com>`.
      bare = text:find("^ ", at + 1) ~= nil
    elseif c == "&" then
      bare = text:find("^[#%w]*[^#%w;]", at + 1) ~= nil
    elseif c == "!" then
      -- Only ahead of a link, which would be an image.
      bare = at < #text
    elseif c == "|" then
      bare = not cell
    end
    return if bare then c else "\\" .. c end
  end))
end

--- Returns `line` (at the start of a block or after a line break) with a `\` before syntax that would start another
--- block.
local function guarded(line: string): string
  if line:find("^[-+*#>=|:]") ~= nil then
    if line:find("^[-+*]%f[%s%z]") ~= nil or line:find("^#+%f[%s%z]") ~= nil or line:find("^>") ~= nil or
        line:find("^=+%s*$") ~= nil or line:find("^[%s|:-]+$") ~= nil then
      return "\\" .. line
    end
    return line
  end
  local digits, rest = line:match("^(%d+)([.)]%f[%s%z].*)$")
  if digits ~= nil and rest ~= nil then return digits .. "\\" .. rest end
  return line
end

--- Returns `text` as a code span, or nil if it cannot be written safely. In a `cell`, each `|` is written `\|`, which
--- a preceding `\` would undo. When `in_link` is true, `text` cannot contain `]:`. `[a]: b` at the start of a line
--- defines a link and shows nothing, no matter what contains its `]`.
local function code_span(text: string, cell: boolean, in_link: boolean): string?
  if in_link and text:find("]:", 1, true) ~= nil then return nil end
  if cell then
    if text:find("\\|", 1, true) ~= nil then return nil end
    text = text:gsub("|", "\\|")
  end
  local longest = 0
  for ticks in text:gmatch("`+") do
    longest = math.max(longest, #ticks)
  end
  local fence = ("`"):rep(longest + 1)
  local pad = if text:sub(1, 1) == "`" or text:sub(-1) == "`" then " " else "" end
  return fence .. pad .. text .. pad .. fence
end

--- Character class next to an emphasis mark. Readers do not agree on which characters outside ASCII are punctuation
--- or symbols, so "other" covers any character that may be.
local enum Class "space" "mark" "letter" "other" end

--- Leading byte patterns for letters that often have emphasis inside a word or have no spaces between words: Latin,
--- Greek, Cyrillic, kana, Han and Hangul. No reader treats them as punctuation or symbols.
local LETTERS <const>: {string} = { "^%w", "^[\xC4-\xCA\xD0\xD1\xD3\xE5-\xE9\xEB\xEC]", "^\xC3[^\x97\xB7]", "^\xCE[\x88-\xBF]",
  "^\xCF[^\xB6]", "^\xE3\x81", "^\xE3\x82[^\x9B\x9C\xA0]", "^\xE3\x83[^\xBB]", "^\xE4[^\xB7]", "^\xEA[\xB0-\xBF]",
  "^\xED[\x80-\x9D]" }

--- Returns the class of the character in `bytes`.
local function class_of(bytes: string): Class
  local first = bytes:byte()
  if first == nil or first == 32 or first == 10 then return "space" end
  for _, letter in ipairs(LETTERS) do
    if bytes:find(letter) ~= nil then return "letter" end
  end
  -- A control character is neither a space nor punctuation.
  return if bytes:find("^%p") ~= nil then "mark" else "other" end
end

local function first_class(text: string): Class
  return class_of(text:match("^[%z\1-\127\192-\255][\128-\191]*") or "\xFF")
end

local function last_class(text: string): Class
  return class_of(text:match("[%z\1-\127\192-\255][\128-\191]*$", math.max(1, #text - 3)) or "\xFF")
end

--- An open emphasis: its marks and their position in the output.
local record Mark
  marks: string
  at: integer
end

--- Writes a line of runs, split on line breaks, and emits emphasis only where readers parse it as emphasis. A mark
--- opens before a letter or after a space or mark, and closes in the opposite position.
local class Line
  out: mut {string}
  open: mut {Mark}
  --- The class of the character written last.
  mut behind: Class
  --- Whether a code span was written last. Another code span would run into it, and marks between them may still be
  --- removed.
  mut code: boolean

  function put(self, text: string)
    self.out[#self.out + 1] = text
  end

  --- Closes each open emphasis that `style` lacks, and any nested inside it, with `ahead` as the class of the next
  --- character. Returns true if it wrote a mark.
  function close(self, style: Style?, ahead: Class): boolean
    local keep = 0
    for _, mark in ipairs(self.open) do
      local has = style ~= nil and
        (if mark.marks == "**" then style.strong elseif mark.marks == "*" then style.em else style.strike end)
      if not has then break end
      keep = keep + 1
    end
    if keep == #self.open then return false end
    local mixed = false
    for i = keep + 1, #self.open do
      if self.open[i]!.marks:byte() ~= self.open[#self.open]!.marks:byte() then mixed = true end
    end
    local closes = ahead == "space" or ahead == "mark" or (self.behind == "letter" and not mixed)
    while #self.open > keep do
      local mark = table.remove(self.open)
      if mark == nil then break end
      if closes then
        self:put(mark.marks)
      else
        local out, at = self.out, mark.at
        if out[at] ~= nil then out[at] = "" end
      end
    end
    if closes then self.behind = "mark" end
    return closes
  end

  --- Opens each emphasis that `style` has and is not yet open, with `ahead` as the class of the next character.
  function start(self, style: Style, ahead: Class)
    local wanted: mut {string} = {}
    local has: mut {string: boolean} = {}
    for _, mark in ipairs(self.open) do
      has[mark.marks] = true
    end
    if style.strike and has["~~"] == nil then wanted[#wanted + 1] = "~~" end
    if style.strong and has["**"] == nil then wanted[#wanted + 1] = "**" end
    if style.em and has["*"] == nil then wanted[#wanted + 1] = "*" end
    if #wanted == 0 or ahead == "space" then return end
    -- Inside `**`, a `*` in the middle of a word may be read as the end of it.
    if (has["**"] ~= nil or has["*"] ~= nil) and self.behind ~= "space" then return end
    local mixed = wanted[1] == "~~" and #wanted > 1
    if mixed and #self.open > 0 and ahead ~= "letter" then return end
    if self.behind ~= "space" and self.behind ~= "mark" and (mixed or ahead ~= "letter") then
      return
    end
    for _, marks in ipairs(wanted) do
      self:put(marks)
      self.open[#self.open + 1] = { marks = marks, at = #self.out }
    end
  end

  --- Writes `written` in `style` after `gap`. Uses `plain` instead when `written` is a code span that would run into
  --- the previous one.
  function add(self, gap: string, written: string, style: Style, plain?: string)
    local ahead = first_class(written)
    local closed = self:close(style, if gap ~= "" then "space" else ahead end)
    if gap ~= "" then
      self:put(if gap == "\n" then "\\\n" else gap end)
      self.behind = "space"
      self.code = false
    end
    -- Marks that close and marks that open, with nothing between, would be read as one.
    if gap ~= "" or not closed then
      self:start(style, ahead)
    else
      self.code = false
    end
    local text = if plain ~= nil and self.code then plain else written end
    self:put(text)
    self.behind = last_class(text)
    self.code = plain ~= nil and text == written
  end
end

--- Returns `runs` as Markdown, formatted for a table cell when `cell` is true.
local function spelled(runs: {Run}, limits: Limits, cell: boolean, in_link: boolean): string
  local line: Line = { out = {}, open = {}, behind = "space", code = false }
  local at = 1
  while true do
    local run = runs[at]
    if run == nil then break end
    local link = run.style.link
    if link ~= nil and not in_link and not link.written and #link.url <= limits.urls then
      -- Collect the runs of one link so emphasis shared by all of them opens outside the link.
      link.written = true
      limits.urls = limits.urls - #link.url
      local held: mut {Run} = {}
      local strong, em, strike = true, true, true
      while true do
        local next_run = runs[at]
        if next_run == nil or next_run.style.link ~= link then break end
        held[#held + 1] = next_run
        strong = strong and next_run.style.strong
        em = em and next_run.style.em
        strike = strike and next_run.style.strike
        at = at + 1
      end
      local inner: mut {Run} = {}
      for i, one in ipairs(held) do
        local style = one.style
        inner[#inner + 1] = { gap = if i == 1 then "" else one.gap end, parts = one.parts, image = one.image,
          style = { strong = style.strong and not strong, em = style.em and not em,
            strike = style.strike and not strike, code = style.code } }
      end
      line:add(run.gap, "[" .. spelled(inner, limits, cell, true) .. "](" .. link.url .. ")",
        { strong = strong, em = em, strike = strike, code = false })
    else
      local text = table.concat(run.parts)
      local words = escaped(text, cell)
      local image = run.image
      if image ~= nil and #image <= limits.urls then
        limits.urls = limits.urls - #image
        line:add(run.gap, "![" .. words .. "](" .. image .. ")", run.style)
      else
        local span = if run.style.code then code_span(text, cell, in_link) else nil end
        if span ~= nil then
          line:add(run.gap, span, run.style, words)
        else
          line:add(run.gap, words, run.style)
        end
      end
      at = at + 1
    end
  end
  line:close(nil, "space")
  return table.concat(line.out)
end

-- URLs -------------------------------------------------------------------------------------------------------------------

--- The schemes a link may have.
local SCHEMES <const> = ShownElements.set("http https mailto")

--- The spaces outside ASCII. Readers do not agree on which are spaces.
local SPACES <const>: {string} = { "\xC2[\x85\xA0]", "\xE1\x9A\x80", "\xE2\x80[\x80-\x8A\xA8\xA9\xAF]", "\xE2\x81\x9F",
  "\xE3\x80\x80" }
--- A byte order mark, which shows nothing. A reader may drop one at the start, with what it kept from being markup.
local ORDER_MARK <const> = "\u{FEFF}"

--- Returns `text` with each byte encoded as `%` and two hex digits.
local function percent(text: string): string
  return (text:gsub(".", function(c: string): string
    return ("%%%02X"):format(c:byte()!)
  end))
end

--- Returns `url`, resolved against `base`, formatted for a Markdown link target. Returns nil if the URL cannot be
--- followed or `limits` leave no room to resolve it.
local function target(url: string?, base: string?, limits: Limits): string?
  if url == nil or #url > MAX_ATTRIBUTE then return nil end
  -- Match browser URL parsing: strip line breaks everywhere, and strip spaces and control characters at both ends.
  local whole = url:gsub("[\t\n\r]", ""):gsub("^[%z\1-\32]+", "")
  local stop = #whole
  while stop > 0 and whole:byte(stop)! <= 32 do stop = stop - 1 end
  whole = whole:sub(1, stop)
  if whole == "" or whole:sub(1, 1) == "#" then return nil end
  if base ~= nil and whole:find("^%a[%w+.-]*:") == nil then
    if #base > limits.resolved then return nil end
    limits.resolved = limits.resolved - #base
    whole = Url.resolve(base, whole)
  end
  local scheme = whole:match("^(%a[%w+.-]*):")
  if scheme ~= nil and SCHEMES[scheme:lower()] ~= true then return nil end
  whole = whole:gsub('[%z\1-\32\127"<>\\^`{|}]', percent)
  if whole:find("[\x80-\xFF]") ~= nil then
    whole = whole:gsub(ORDER_MARK, percent)
    for _, space in ipairs(SPACES) do
      whole = whole:gsub(space, percent)
    end
  end
  -- Parentheses in pairs may stay.
  local depth, paired = 0, true
  for paren in whole:gmatch("[()]") do
    depth = depth + (if paren == "(" then 1 else -1 end)
    if depth < 0 or depth > 8 then paired = false end
  end
  if depth ~= 0 or not paired then whole = whole:gsub("%(", "%%28"):gsub("%)", "%%29") end
  -- A `&copy;` would be read as the character.
  whole = whole:gsub("&(#?%w+;)", "\\&%1")
  if #whole > MAX_URL then return nil end
  return whole
end

--- Returns the cached result for attribute `value` in `known`, calling `read` and storing it if missing. Returns nil
--- if `value` is nil or longer than `MAX_ATTRIBUTE`.
local function once(known: mut {string: string | false}, value: string?, read: function(string): string?): string?
  if value == nil or #value > MAX_ATTRIBUTE then return nil end
  local held = known[value]
  if held ~= nil then return if held ~= false then held else nil end end
  local found = read(value)
  known[value] = if found ~= nil then found else false end
  return found
end

-- Blocks -----------------------------------------------------------------------------------------------------------------

--- A list of the page.
local record List
  ordered: boolean
  --- The number of the next item.
  mut number: integer
  --- The item marker, or the character ending an ordered marker. Differs from an adjacent preceding list's marker so
  --- Markdown does not merge them.
  mut mark: string
  --- The items written, and whether an empty line stands between two.
  mut count: integer
  mut loose: boolean
  --- The last block written in it.
  mut last: integer
  --- The indentation of its last item's text.
  mut width: integer
end

--- An open blockquote (with no list) or a list item.
local record Container
  list?: List
  --- The prefix for its first line and for the remaining lines.
  first: string
  rest: string
  --- Nothing is written in it yet.
  mut fresh: boolean
  --- The last list written in this container.
  mut listed?: List
end

--- What sort of block was written last.
local enum Block "paragraph" "other" end

--- Writes blocks separated by an empty line, except in a list whose items are one line.
local class Page
  lines: mut {string}
  containers: mut {Container}
  root: Container
  --- How many blocks are written, and the sort of the last.
  mut blocks: integer
  mut last: Block

  --- Returns the innermost container.
  function inside(self): Container
    return self.containers[#self.containers] or self.root
  end

  --- Returns whether the first item of container `at` can follow the last block without an empty line.
  function joins(self, at: integer): boolean
    local list = self.containers[at]!.list
    if list == nil then return false end
    if list.count > 0 then return not list.loose and list.last == self.blocks end
    -- A nested list under its parent item's text. An ordered list not starting at 1 would be parsed as part of that
    -- text.
    local outer = if at > 1 then self.containers[at - 1]!.list else nil end
    return outer ~= nil and outer.last == self.blocks and self.last == "paragraph" and
      (not list.ordered or list.number == 2)
  end

  --- Writes a block of `lines`.
  function block(self, lines: {string}, sort: Block)
    local new = #self.containers + 1
    for i, container in ipairs(self.containers) do
      if container.fresh then
        new = i
        break
      end
    end
    if self.blocks > 0 and not (new <= #self.containers and self:joins(new)) then
      local empty: mut {string} = {}
      for i = 1, new - 1 do
        empty[#empty + 1] = self.containers[i]!.rest
      end
      self.lines[#self.lines + 1] = (table.concat(empty):gsub(" +$", ""))
      local outer = if new > 1 then self.containers[new - 1]!.list else nil end
      if outer ~= nil then outer.loose = true end
    end
    self.blocks = self.blocks + 1
    self.last = sort
    local first: mut {string} = {}
    local rest: mut {string} = {}
    local outer = self.root
    for _, container in ipairs(self.containers) do
      first[#first + 1] = if container.fresh then container.first else container.rest end
      rest[#rest + 1] = container.rest
      local list = container.list
      if list ~= nil then
        if container.fresh then
          list.count = list.count + 1
          outer.listed = list
        end
        list.last = self.blocks
      end
      container.fresh = false
      outer = container
    end
    local ahead, after = table.concat(first), table.concat(rest)
    local bare = after:gsub(" +$", "")
    for i, line in ipairs(lines) do
      self.lines[#self.lines + 1] = if i == 1 then ahead .. line elseif line == "" then bare else after .. line end
    end
  end

  --- Opens an item of `list`. Returns false if it would exceed the maximum nesting depth.
  function item(self, list: List): boolean
    if #self.containers >= MAX_DEPTH then return false end
    if list.mark == "" then
      local ahead = self:inside().listed
      local taken = if ahead ~= nil and ahead.ordered == list.ordered and ahead.last == self.blocks then ahead.mark
        else "" end
      if list.ordered then
        list.mark = if taken == "." then ")" else "." end
      else
        list.mark = if taken == "-" then "*" else "-" end
      end
    end
    local marker = if list.ordered then ("%d%s "):format(list.number, list.mark) else list.mark .. " " end
    list.number = if list.number < 999999999 then list.number + 1 else 0 end
    list.width = #marker
    self.containers[#self.containers + 1] =
      { list = list, first = marker, rest = (" "):rep(#marker), fresh = true }
    return true
  end
end

-- Tables -----------------------------------------------------------------------------------------------------------------

--- Elements that mark a table as a layout table when found inside a cell or caption.
local LAYOUT <const> = ShownElements.set(
  "table ul ol menu dir dl pre listing plaintext xmp blockquote hr h1 h2 h3 h4 h5 h6")

--- Returns whether `node` renders nothing.
local function is_hidden(node: Element): boolean
  return ShownElements.HIDDEN[node.name] == true or node.attributes["hidden"] ~= nil
end

--- A table as rows of cells. A false entry marks a slot with no cell of its own.
local record Grid
  caption: mut {Element}
  rows: mut {{Element | false}}
  width: integer
  --- Whether the first row is a header.
  header: boolean
end

--- Returns the visible child elements of `node`.
local function shown_in(node: Element): {Element}
  local out: mut {Element} = {}
  for _, child in ipairs(node.children) do
    if child.kind == "element" and not is_hidden(child) then out[#out + 1] = child end
  end
  return out
end

--- Returns whether `cell` (a cell or caption) fits on one line of a table.
local function is_plain(cell: Element): boolean
  local paragraphs = 0
  local rest: mut {Element} = { cell }
  while true do
    local element = table.remove(rest)
    if element == nil then return true end
    for _, child in ipairs(element.children) do
      if child.kind == "element" and not is_hidden(child) then
        if LAYOUT[child.name] == true then return false end
        if child.name == "p" then paragraphs = paragraphs + 1 end
        if paragraphs > 1 then return false end
        rest[#rest + 1] = child
      end
    end
  end
end

--- Returns the numeric value of a `colspan` or `rowspan` attribute.
local function span(value: string?): integer
  local digits = (value or ""):match("^%s*(%d+)")
  if digits == nil then return 1 end
  return math.max(1, math.min(1000, if #digits < 5 then math.tointeger(tonumber(digits)) or 1 else 1000 end))
end

--- Returns `<table>` `element` as a grid. Returns nil if it is a layout table or needs more empty cells than `limits`
--- allow.
local function grid_of(element: Element, limits: Limits): Grid?
  local role = (element.attributes["role"] or ""):lower()
  if role == "presentation" or role == "none" then return nil end
  local caption: mut {Element} = {}
  local lines: mut {Element} = {}
  local in_head = false
  for _, part in ipairs(shown_in(element)) do
    if part.name == "caption" then
      if not is_plain(part) then return nil end
      caption[#caption + 1] = part
    elseif part.name == "thead" or part.name == "tbody" or part.name == "tfoot" then
      if part.name == "thead" and #lines == 0 then in_head = true end
      for _, line in ipairs(shown_in(part)) do
        lines[#lines + 1] = line
      end
    end
  end
  local rows: mut {{Element | false}} = {}
  local width = 0
  local header = in_head
  -- Deducts `n` empty cells from the page's budget. Cells spent on a table that turns out to be for layout stay
  -- spent, since inspecting it did that work.
  local short = false
  local function spend(n: integer): boolean
    if n > limits.padding then
      short = true
      return false
    end
    limits.padding = limits.padding - n
    return true
  end
  -- For each column, how many more rows a cell above reaches down.
  local reach: mut {integer: integer} = {}
  for _, line in ipairs(lines) do
    local cells = shown_in(line)
    if #cells > 0 then
      local row: mut {Element | false} = {}
      local heads = true
      -- Fills the next slot when it has no cell of its own, because a cell above spans into it or `always` is true.
      local function skip(always: boolean): boolean
        local down = reach[#row + 1] or 0
        if (down <= 0 and not always) or not spend(1) then return false end
        reach[#row + 1] = math.max(0, down - 1)
        row[#row + 1] = false
        return true
      end
      for _, cell in ipairs(cells) do
        if not is_plain(cell) then return nil end
        if cell.name ~= "th" then heads = false end
        while skip(false) do end
        local down = span(cell.attributes["rowspan"]) - 1
        reach[#row + 1] = down
        row[#row + 1] = cell
        local across = span(cell.attributes["colspan"]) - 1
        if not spend(across) then break end
        for _ = 1, across do
          reach[#row + 1] = down
          row[#row + 1] = false
        end
      end
      while skip(false) do end
      while #row < width and skip(true) do end
      if short then return nil end
      if #rows == 0 and heads then header = true end
      rows[#rows + 1] = row
      width = math.max(width, #row)
    end
  end
  if width < 2 or #rows == 0 or (#rows == 1 and not header) then return nil end
  for _, row in ipairs(rows) do
    spend(width - #row)
  end
  if not header then spend(width) end
  if short then return nil end
  return { caption = caption, rows = rows, width = width, header = header }
end

-- The page ---------------------------------------------------------------------------------------------------------------

local HEADINGS <const>: {string: integer} = { h1 = 1, h2 = 2, h3 = 3, h4 = 4, h5 = 5, h6 = 6 }
local STRONG <const> = ShownElements.set("b strong")
local EM <const> = ShownElements.set("i em")
local STRIKE <const> = ShownElements.set("s strike del")
local CODE <const> = ShownElements.set("code kbd samp tt")

local PLAIN <const>: Style = { strong = false, em = false, strike = false, code = false }

--- Returns `style` updated for an element `name`, with `link` if given.
local function styled(style: Style, name: string, link?: Link): Style
  return { strong = style.strong or STRONG[name] == true, em = style.em or EM[name] == true,
    strike = style.strike or STRIKE[name] == true, code = style.code or CODE[name] == true, link = link or style.link }
end

--- Returns `text` with runs of spaces collapsed to one, plus whether it had leading or trailing space. Returns "" if
--- `text` has no words. Non-ASCII spaces count as plain spaces.
local function words_of(text: string): string, boolean, boolean
  if text:find("[\xC2\xE1-\xE3\xEF]") ~= nil then
    text = text:gsub(ORDER_MARK, "")
    for _, space in ipairs(SPACES) do
      text = text:gsub(space, " ")
    end
  end
  local from = text:find("[^ \t-\r]")
  if from == nil then return "", text ~= "", false end
  local words = text:sub(from):gsub("[ \t-\r]+", " ")
  local ends = words:sub(-1) == " "
  return if ends then words:sub(1, -2) else words end, from > 1, ends
end

--- Returns the language named by a `class` attribute, as highlighters write it (`language-lua`).
local function language(class_: string): string?
  for word in class_:gmatch("%S+") do
    local name = word:match("^language%-([%w_+#.-]+)$") or word:match("^lang%-([%w_+#.-]+)$")
    if name ~= nil and #name <= 32 then return name end
  end
  return nil
end

--- An element in a `<pre>`, whose nodes are being written.
local record Kept
  children: {Node}
  --- Whether it begins and ends a line.
  block: boolean
  mut at: integer
end

--- Returns the lines of `<pre>` `element` in a fenced code block.
local function fenced(element: Element, languages: mut {string: string | false}): {string}?
  local parts: mut {string} = {}
  local lang = once(languages, element.attributes["class"], language)
  local broken = true
  local open: mut {Kept} = { { children = element.children, block = false, at = 0 } }
  local function edge()
    if not broken then parts[#parts + 1] = "\n" end
    broken = true
  end
  while true do
    local top = open[#open]
    if top == nil then break end
    top.at = top.at + 1
    local child = top.children[top.at]
    if child == nil then
      table.remove(open)
      if top.block then edge() end
    elseif child.kind == "text" then
      if child.text ~= "" then
        parts[#parts + 1] = child.text
        broken = child.text:find("[\r\n]$") ~= nil
      end
    elseif child.kind == "element" and child.name == "br" then
      parts[#parts + 1] = "\n"
      broken = true
    elseif child.kind == "element" and not is_hidden(child) then
      if #parts == 0 then lang = lang or once(languages, child.attributes["class"], language) end
      local block = child.name == "p" or ShownElements.BLOCKS[child.name] == true
      if block then edge() end
      if (child.name == "td" or child.name == "th") and not broken then parts[#parts + 1] = "\t" end
      open[#open + 1] = { children = child.children, block = block, at = 0 }
    end
  end
  local text = table.concat(parts):gsub("\r\n?", "\n")
  local stop = #text
  while stop > 0 and text:byte(stop) == 10 do stop = stop - 1 end
  text = text:sub(1, stop)
  if text:find("%S") == nil then return nil end
  local longest = 2
  for ticks in text:gmatch("`+") do
    longest = math.max(longest, #ticks)
  end
  local fence = ("`"):rep(longest + 1)
  local lines: mut {string} = { fence .. (lang or "") }
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = fence
  return lines
end

--- An element whose nodes are being written, and what stood before it.
local record Open
  children: {Node}
  name: string
  mut at: integer
  style: Style
  --- The list whose items it holds.
  mut list?: List
  --- Whether a container was opened for it, and whether it is a heading.
  contained: boolean
  heading: integer
end

--- Reads nodes into runs of words, and hands a page each block they make.
local class Reader
  page: Page
  limits: Limits
  base?: string
  runs: mut {Run}
  mut gap: string
  --- Count of open elements whose words stay on one line: headings and table cells read on their own.
  mut flat: integer
  --- Whether the reader is reading a table cell.
  cell: boolean

  --- Returns [`target`] for element attribute `url`.
  function target(self, url: string?): string?
    return once(self.limits.targets, url, function(one: string): string?
      return target(one, self.base, self.limits)
    end)
  end

  function add(self, text: string, style: Style)
    local words, before, after = words_of(text)
    if before and self.gap == "" then self.gap = " " end
    if words == "" then return end
    local last = self.runs[#self.runs]
    if last ~= nil and self.gap ~= "\n" and last.image == nil and last.style == style then
      if self.gap ~= "" then last.parts[#last.parts + 1] = " " end
      last.parts[#last.parts + 1] = words
    else
      self.runs[#self.runs + 1] = { gap = if last == nil then "" else self.gap end, style = style, parts = { words } }
    end
    self.gap = if after then " " else "" end
  end

  --- Returns the words read since the last block as Markdown.
  function line(self): string
    local text = spelled(self.runs, self.limits, self.cell, false)
    while #self.runs > 0 do table.remove(self.runs) end
    self.gap = ""
    return text
  end

  --- Ends the current block, writing the pending words as a paragraph or a heading.
  function edge(self, heading: integer)
    if self.flat > 0 then
      if self.gap == "" then self.gap = " " end
      return
    end
    if #self.runs == 0 then
      self.gap = ""
      return
    end
    local text = self:line()
    if heading > 0 then
      -- A `#` at the end would be read as part of the heading's marks.
      if text:sub(-1) == "#" then text = text:sub(1, -2) .. "\\#" end
      self.page:block({ ("#"):rep(heading) .. " " .. text }, "other")
    else
      local lines: mut {string} = {}
      for one in (text .. "\n"):gmatch("([^\n]*)\n") do
        lines[#lines + 1] = guarded(one)
      end
      self.page:block(lines, "paragraph")
    end
  end

  --- Writes the lines of a table.
  function rows(self, grid: Grid)
    for _, caption in ipairs(grid.caption) do
      self:read(caption.children)
      self:edge(0)
    end
    local lines: mut {string} = {}
    local filled = false
    local function add(row: {Element | false})
      local cells: mut {string} = {}
      for i = 1, grid.width do
        local cell = row[i]
        local text = ""
        if cell ~= nil and cell ~= false then
          local reader: Reader = { page = self.page, limits = self.limits, base = self.base, runs = {}, gap = "", flat = 1,
            cell = true }
          reader:read(cell.children)
          text = reader:line()
          if text ~= "" then filled = true end
        end
        cells[#cells + 1] = if text == "" then " " else " " .. text .. " " end
      end
      lines[#lines + 1] = "|" .. table.concat(cells, "|") .. "|"
      if #lines == 1 then lines[#lines + 1] = "|" .. (" --- |"):rep(grid.width) end
    end
    if not grid.header then add({}) end
    for _, row in ipairs(grid.rows) do
      add(row)
    end
    if filled then self.page:block(lines, "other") end
  end

  --- Reads `nodes`.
  function read(self, nodes: {Node})
    self:read_from({ children = nodes, name = "", at = 0, style = PLAIN, contained = false, heading = 0 })
  end

  --- Reads what `first` holds, and ends it.
  function read_from(self, first: Open)
    local open: mut {Open} = { first }
    while true do
      local top = open[#open]
      if top == nil then break end
      top.at = top.at + 1
      local child = top.children[top.at]
      if child == nil then
        table.remove(open)
        if top.heading > 0 then self.flat = self.flat - 1 end
        if top.name == "td" or top.name == "th" then
          if self.gap == "" then self.gap = " " end
        elseif top.name == "p" or ShownElements.BLOCKS[top.name] == true then
          self:edge(top.heading)
        end
        if top.contained then table.remove(self.page.containers) end
      elseif child.kind == "text" then
        self:add(child.text, top.style)
      elseif child.kind == "element" and not is_hidden(child) then
        local opened = self:enter(child, top)
        if opened ~= nil then open[#open + 1] = opened end
      end
    end
  end

  --- Enters `element` inside `outer`. Returns the open state to read next, or nil if `element` is already handled.
  function enter(self, element: Element, outer: Open): Open?
    local name = element.name
    local style = outer.style
    local list = outer.list
    local contained = false
    local heading = 0
    local page = self.page
    if element.namespace ~= "html" then
      return { children = element.children, name = "", at = 0, style = style, list = list, contained = false,
        heading = 0 }
    end
    if name == "br" then
      if self.gap == "\n" and self.flat == 0 then
        -- Two are the end of a paragraph.
        self:edge(0)
      elseif #self.runs > 0 then
        self.gap = if self.flat > 0 then " " else "\n" end
      end
      return nil
    elseif name == "hr" then
      self:edge(0)
      if self.flat == 0 then page:block({ "___" }, "other") end
      return nil
    elseif name == "img" then
      local words = words_of(element.attributes["alt"] or "")
      if words == "" then return nil end
      local source = self:target(element.attributes["src"])
      if source == nil then
        self:add(words, style)
      else
        self.runs[#self.runs + 1] = { gap = if #self.runs == 0 then "" else self.gap end, parts = { words },
          image = source, style = style }
        self.gap = ""
      end
      return nil
    elseif STRONG[name] == true or EM[name] == true or STRIKE[name] == true or CODE[name] == true then
      style = styled(style, name)
    elseif name == "a" then
      local url = self:target(element.attributes["href"])
      if url ~= nil then
        style = styled(style, name, { url = url, written = false })
      end
    elseif name == "td" or name == "th" then
      if self.gap == "" then self.gap = " " end
    elseif name == "p" or ShownElements.BLOCKS[name] == true then
      self:edge(0)
      if self.flat == 0 then
        if ShownElements.KEEPS_SPACES[name] == true then
          local lines = fenced(element, self.limits.languages)
          if lines ~= nil then page:block(lines, "other") end
          return nil
        elseif name == "table" then
          local grid = grid_of(element, self.limits)
          if grid ~= nil then
            self:rows(grid)
            return nil
          end
        elseif name == "p" then
          local items = page:inside().list
          if outer.name == "li" and items ~= nil then items.loose = true end
        elseif name == "blockquote" then
          if #page.containers < MAX_DEPTH then
            page.containers[#page.containers + 1] = { first = "> ", rest = "> ", fresh = true }
            contained = true
          end
          list = nil
        elseif name == "ul" or name == "ol" or name == "menu" or name == "dir" then
          -- A list directly inside another list (not inside an item) renders under the previous item.
          if list ~= nil and list.count > 0 and list.last == page.blocks and #page.containers < MAX_DEPTH then
            local ahead = (" "):rep(list.width)
            page.containers[#page.containers + 1] = { list = list, first = ahead, rest = ahead, fresh = false }
            contained = true
          end
          local start = (element.attributes["start"] or ""):match("^%s*(%d+)")
          list = { ordered = name == "ol", number = if start ~= nil and #start < 10 then math.tointeger(tonumber(start)) or
              1 else 1 end, mark = "", count = 0, loose = false, last = 0, width = 0 }
        elseif name == "li" then
          local items: List = list or { ordered = false, number = 1, mark = "", count = 0, loose = false, last = 0,
            width = 0 }
          outer.list = items
          local value = (element.attributes["value"] or ""):match("^%s*(%d+)")
          if value ~= nil and #value < 10 then
            items.number = math.tointeger(tonumber(value)) or 1
          end
          contained = page:item(items)
          list = nil
        elseif HEADINGS[name] ~= nil then
          heading = HEADINGS[name] or 0
          self.flat = self.flat + 1
        end
      end
    end
    return { children = element.children, name = name, at = 0, style = style, list = list, contained = contained,
      heading = heading }
  end
end

--- Returns the visible content of `node` (a document or an element) as Markdown, with no trailing line feed.
---
--- `node` itself is never omitted, as with [`HtmlTree.text`].
function HtmlMarkdown.write(node: HtmlTree.Element | HtmlTree.Document, opts?: HtmlMarkdown.Options): string
  local base = if opts ~= nil then opts.base else nil end
  local limits: Limits = { urls = MAX_URLS, resolved = MAX_RESOLVED, padding = MAX_PADDING, targets = {}, languages = {} }
  for _, own in ipairs(HtmlTree.elements(node, "base")) do
    -- The first with a URL is the one that counts.
    if own.namespace == "html" and own.attributes["href"] ~= nil then
      local href = target(own.attributes["href"], base, limits)
      if href ~= nil and (base ~= nil or href:find("^%a[%w+.-]*:") ~= nil) then
        -- Remove the `\` escape added for Markdown readers.
        base = href:gsub("\\&", "&")
      end
      break
    end
  end
  local page: Page = { lines = {}, containers = {}, root = { first = "", rest = "", fresh = false }, blocks = 0,
    last = "other" }
  local reader: Reader = { page = page, limits = limits, base = base, runs = {},
    gap = "", flat = 0, cell = false }
  if node.kind == "document" then
    reader:read(node.children)
  else
    local outer: Open = { children = {}, name = "", at = 0, contained = false, heading = 0, style = PLAIN }
    local opened = reader:enter(node, outer)
    if opened ~= nil then reader:read_from(opened) end
  end
  reader:edge(0)
  return table.concat(page.lines, "\n")
end

return HtmlMarkdown
