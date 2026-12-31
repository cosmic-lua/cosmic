--- Converts Markdown into HTML that is safe to put in a page. Text written by a model or a user becomes markup with
--- no way to run script.
---
---     local Html = require("cosmic.html")
---     local Markdown = require("cosmic.markdown")
---     Html.raw(Markdown.html("a **bold** claim")) -- "<p>a <strong>bold</strong> claim</p>\n"
---
--- A program that shows text as it grows, or needs to know which byte a letter on the page is, reads the text into
--- blocks and writes each block separately:
---
---     local page = Markdown.read(text)
---     for _, block in ipairs(page.blocks) do
---       print(Html.raw(Markdown.write(block.node)))
---     end
---     page = Markdown.read(text .. more, page) -- a block that did not change has the same node as before
---
--- Each [`Markdown.Node`] records its position in its block, down to each run of text. [`Markdown.write`] takes a
--- function that can write a node in another way. [`cosmic.markdown.page`] does this for a whole text, and translates
--- each position on the page to its position in the text, and back.
---
--- The result is an [`Html.SafeHtml`], so a template takes it as it is and a plain string cannot stand in for it. It
--- is safe by construction, not by a filter run afterwards:
---
--- - Raw HTML in the text is treated as text, except `<details>` (below). `<script>` shows as `&lt;script&gt;`; an
---   entity such as `&lt;` is shown as typed, not decoded.
--- - Every URL goes through [`Html.href`]: `http`, `https`, `mailto` and relative URLs pass, and anything else
---   (`javascript:`, `data:`) becomes `about:invalid`.
--- - An image is never loaded: `![alt](url)` becomes a link whose text is the alt text, so a reply cannot make a page
---   fetch from a host it picked.
--- - A fenced block's language reaches the page only as a `language-` class of letters, digits and `_+#.-`.
--- - No inline style or event attribute is ever written, so a strict Content-Security-Policy holds.
---
--- The dialect is the part of CommonMark and GFM that model output uses:
---
--- - Blocks: paragraphs, ATX and setext headings, fenced and indented code, block quotes, bullet and numbered lists
---   (nested by indent), thematic breaks and tables with alignment.
--- - Folded parts: a `<details>` or `<details open>` line, then `<summary>text</summary>` on that line or the next,
---   blocks, and a `</details>` line. The summary is not Markdown, and its `&lt;`, `&gt;` and `&amp;` are decoded. A
---   part that does not close is treated as text.
--- - Inline: code spans, `*`/`_` emphasis, `**`/`__` strong, `~~` strike, backslash escapes, hard breaks,
---   `[text](url "title")` links and `<https://...>` autolinks.
--- - An RFC 3339 timestamp with a time zone (`2026-12-25T18:11:05-08:00`) becomes a `<time>` element, so a page can
---   show it in its own way. This does not happen in code, in a link's text or as part of a longer word.
--- - Left out: link reference definitions, other raw HTML, entities, bare URLs and e-mail addresses turned into
---   links, task-list boxes, footnotes, and "lazy" lines (a line of a quote or an item needs its `>` or its indent).
--- - Differences from CommonMark: a link with no text shows its URL, the outer of two links is the link, and next to
---   emphasis only an ASCII character counts as a space or as punctuation. A tab among the spaces and `>` at the
---   start of a line becomes spaces, in code too.
---
--- Work is linear in the text length. An unclosed link, code span or emphasis costs a bounded scan. Blocks, and
--- images in a link's text, nest at most 16 levels deep and stay text past that limit. Emphasis nests at most 16
--- levels deep; past that, its marks are consumed and show nothing. A table row with fewer cells than its header is
--- padded with empty cells, up to 20,000 empty cells per document; past that limit, short rows stay short.
--- @computes

local Html = require("cosmic.html")
local Slots = require("cosmic.template.slots")

local record Markdown
  --- The kind of a node. `text` is a run of characters, `time` is a timestamp with its zone, `code` is a code span,
  --- `break` is a hard line break, `item` is an item of a `list`, and `summary` is what a folded part (`details`)
  --- shows when closed.
  enum Kind
    "paragraph"
    "heading"
    "code_block"
    "quote"
    "list"
    "item"
    "table"
    "row"
    "cell"
    "rule"
    "details"
    "summary"
    "text"
    "code"
    "time"
    "link"
    "emphasis"
    "strong"
    "strike"
    "break"
  end

  --- A block, or a part of one.
  record Node
    --- The node's kind.
    kind: Kind
    --- The 1-based byte offset of the node's first byte from the start of its [`Markdown.Block`].
    offset: integer
    --- The number of source bytes the node spans, including its marks.
    length: integer
    --- The child nodes, in order. Runs of text inside them, at any depth, appear in source order.
    kids: {Node}
    --- The characters shown by a `text` or `time` node, or the whole content of a [`code_block`]. When a `text`
    --- node's `text` is as long as `length`, each byte corresponds to the source byte at the same distance from
    --- `offset` (a line break or tab may appear as a space, and `\r` as `\n`). Otherwise, the whole string stands for
    --- those source bytes: a tab expanded to spaces, `&lt;` in a summary, or a NUL.
    text?: string
    --- The level of a `heading`, 1 to 6.
    level?: integer
    --- The language of a fenced [`code_block`], if it has one made of letters, digits and `_+#.-`.
    language?: string
    --- Everything after the opening fence marks of a fenced [`code_block`], such as `form task`.
    info?: string
    --- The destination URL of a `link`, with backslash escapes decoded. It may be any URL, including `javascript:`;
    --- only the result of [`Html.href`] may be placed in a page.
    dest?: string
    --- The title of a `link`.
    title?: string
    --- For a `link` written as an image, `![alt](dest)`: the words in its brackets, or "". Its kids show the target if
    --- there are none.
    alt?: string
    --- The starting number of a numbered `list`.
    start?: integer
    --- The alignment of a `cell`: "left", "center" or "right".
    align?: string
    --- Whether a `cell` is in the table's header.
    head?: boolean
    --- Whether a `details` is open.
    open?: boolean
    --- Whether a `paragraph` belongs to a tight list item, with no space around it.
    mut tight?: boolean
  end

  --- A top-level block.
  record Block
    --- The 1-based offset in the text of the first byte of the block's first line. Node offsets in the block count
    --- from here, so a change before a block leaves its node unchanged.
    offset: integer
    --- The block.
    node: Node
  end

  --- A document read from Markdown text.
  record Document
    --- The text.
    text: string
    --- Its blocks, in order.
    blocks: {Block}
  end

  --- A part of what shows a node.
  ---
  --- - With `html` alone, it shows something that is not in the source.
  --- - With `node` alone, it is that node: written as usual, and its children go through the same [`Markdown.Draw`].
  --- - With both, `html` stands for the source of `node`, such as a picture for its link.
  record Piece
    --- What the page shows.
    html?: Html.SafeHtml
    --- The node that this is, or that `html` stands for.
    node?: Node
  end

  --- Returns the pieces that show `node`, or nil for the default. Called for each node from outside in, but not for a
  --- node that it returned itself.
  type Draw = function(node: Node): {Piece}?
end

local type Node = Markdown.Node
local type Kind = Markdown.Kind
local type Block = Markdown.Block
local type Document = Markdown.Document

--- The opening line of a fenced code block: its leading spaces (`ind`), fence character (`ch`), fence length (`n`),
--- and trailing info string (`info`).
local record Fence
  ind: integer
  ch: string
  n: integer
  info: string
end

--- An unclosed `<details>` block: its line number among the lines read with it, the byte offset of that line's last
--- byte in the text, the number of open `<details>` blocks including it, and the enclosing one.
local record Opened
  line: integer
  stop: integer
  depth: integer
  up?: Opened
end

--- State carried into a line when scanning for folded parts: the width of any enclosing list item (or 0), the active
--- code fence, and the innermost unclosed `<details>`. For a block, `padding` is the number of empty cells tables may
--- still be given after it.
local record Mark
  item: integer
  fence?: Fence
  opened?: Opened
  padding: integer
end

--- The mark for each block in a document, so [`Markdown.read`] can resume from it.
local MARKS: mut {Document: {Mark}} = setmetatable({}, { __mode = "k" })

--- The maximum nesting depth of quotes and lists, and of images in a link's text. Past this limit, a `>`, marker or
--- `[` stays text. Emphasis past this depth is not shown, so a tree is never too deep to walk.
local MAX_DEPTH <const> = 16

--- The maximum number of bytes read for a link's text, URL or title before giving up on the link.
local MAX_PART <const> = 2000

--- The maximum number of unclosed links allowed in one run of inline text before `[` is treated as plain text.
local MAX_FAILS <const> = 64

--- The maximum number of emphasis delimiter runs searched backwards to find an opener.
local MAX_LOOKBACK <const> = 64

--- The maximum number of empty cells written in a document's tables for rows shorter than their headers. Past this
--- limit, a short row stays short, which HTML allows. Each empty cell costs no input bytes, so n columns over n short
--- rows would produce n * n cells.
local MAX_PADDING <const> = 20000

--- A run of emphasis characters that may open or close emphasis. `before` lists the emphasis kinds that end at this
--- run, in order, and `after` lists those that begin at it, innermost first.
local record Delimiter
  ch: string
  mut n: integer
  orig: integer
  open: boolean
  close: boolean
  before: mut {Kind}
  after: mut {Kind}
end

--- A segment of inline text before emphasis is resolved: bytes `first` to `last`, representing a `delimiter`, a
--- `node`, or plain text.
local record Segment
  first: integer
  mut last: integer
  delimiter?: Delimiter
  node?: Node
end

--- Text assembled from slices of the source, such as the lines of a paragraph in a quote. Part `i` starts at byte
--- `at[i]` of `text` and byte `from[i]` of the source, and extends to the next part. A part with a `size` stands as a
--- whole for that many bytes of the source; otherwise each byte maps one-to-one to a source byte.
local record Joined
  text: string
  at: {integer}
  from: {integer}
  size?: {integer: integer}
end

--- A [`Joined`] under construction.
local record Joining
  parts: mut {string}
  mut length: integer
  at: mut {integer}
  from: mut {integer}
  mut size?: mut {integer: integer}
end

--- State shared across the blocks of one read.
local record Reading
  source: string
  --- Whether the source has a tab.
  tabs: boolean
  --- The byte offset just before the block being read.
  mut base: integer
  --- The number of empty cells tables may still be given.
  mut padding: integer
end

--- The lines of a document or container body, each stripped of its enclosing container marks, with the source byte
--- offset of its last byte. Anything stripped or turned into spaces is at the start of the line, so the source offset
--- of any byte after a line's indent can be computed from the end.
local record Lines
  text: {string}
  stop: {integer}
end

--- Start offsets of each whole run of backticks in a text, grouped by run length and in order. Built once so a code
--- span's closer is found without scanning the text again. A search starts just past a whole run or in other text, so
--- its closer is always a whole run.
local type Runs = mut {integer: mut {integer}}

local function runs_of(text: string): Runs
  local runs: Runs = {}
  local look = 1
  while true do
    local s, e = text:find("`+", look)
    if s == nil or e == nil then break end
    local starts: mut {integer} = runs[e - s + 1] or {}
    starts[#starts + 1] = s
    runs[e - s + 1] = starts
    look = e + 1
  end
  return runs
end

--- Returns the start offset of the first whole run of exactly `n` backticks at or after `from`, or nil if none
--- exists.
local function next_run(runs: Runs, n: integer, from: integer): integer?
  local starts = runs[n]
  if starts == nil then return nil end
  local lo, hi = 1, #starts + 1
  while lo < hi do
    local mid = (lo + hi) // 2
    if (starts[mid] or 0) < from then lo = mid + 1 else hi = mid end
  end
  return starts[lo]
end

--- A link's parts: the first and the last byte of its label and of its target as written, and the byte after it.
local record Link
  label_first: integer
  label_last: integer
  dest_first: integer
  dest_last: integer
  dest: string
  title: string
  stop: integer
end

--- A heading's text is the bytes `first` to `last` of its line.
local record Heading
  level: integer
  first: integer
  last: integer
end

local record Marker
  bullet: boolean
  ch: string
  num: integer
  width: integer
  rest: string
end

-- Escapes text for its HTML context the same way template slots do, without making a safe value for each run.
local esc: function(s: string): string = Slots.plain
local esc_attr: function(s: string): string = Slots.attr
local href: function(url: string): string = Slots.url

--- Returns line `i` of `lines`, or "" past the end; called by loops that check `i` first.
local function at(lines: {string}, i: integer): string
  return lines[i] or ""
end

--- Returns the first and last byte of `s` from `first` to `last` without leading or trailing blanks.
local function bounds(s: string, first: integer, last: integer): integer, integer
  local from = s:find("%S", first)
  if from == nil or from > last then return first, first - 1 end
  local to = last
  while s:find("^%s", to) do to = to - 1 end
  return from, to
end

local function trim(s: string): string
  return s:sub(bounds(s, 1, #s))
end

--- Returns `s` with each NUL replaced by U+FFFD.
local function shown(s: string): string
  if s:find("\0", 1, true) == nil then return s end
  return (s:gsub("%z", "\u{FFFD}"))
end

--- An empty node list shared by every node that holds nothing.
local NONE <const>: {Node} = {}

local function joining(): Joining
  return { parts = {}, length = 0, at = {}, from = {} }
end

--- Appends `text`, from offset `from` in the source, to `j`. If `size` is given, `text` stands as a whole for `size`
--- bytes of the source.
local function join(j: Joining, text: string, from: integer, size?: integer)
  if text == "" then return end
  local n = #j.at
  local start = j.length + 1
  j.parts[#j.parts + 1] = text
  j.length = j.length + #text
  local sizes = j.size
  if size == nil and n > 0 and (sizes == nil or sizes[n] == nil) and from - (j.from[n] or 0) == start - (j.at[n] or 0) then
    return
  end
  j.at[#j.at + 1] = start
  j.from[#j.from + 1] = from
  if size ~= nil then
    if sizes == nil then j.size = { [n + 1] = size } else sizes[n + 1] = size end
  end
end

local function joined(j: Joining): Joined
  return { text = table.concat(j.parts), at = j.at, from = j.from, size = j.size }
end

local ONE <const>: {integer} = { 1 }

--- Returns `text`, from offset `from` in the source, by itself.
local function alone(text: string, from: integer): Joined
  return { text = text, at = ONE, from = { from } }
end

--- Returns the part of `j` that contains byte `p` of `j`'s text, or the first part if `p` is before it.
local function part_of(j: Joined, p: integer): integer
  local lo, hi = 1, #j.at
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if (j.at[mid] or 0) <= p then lo = mid else hi = mid - 1 end
  end
  return lo
end

--- Returns the number of source bytes that part `i` of `j` stands for as a whole, or nil.
local function size_of(j: Joined, i: integer): integer?
  local sizes = j.size
  return if sizes ~= nil then sizes[i] else nil end
end

--- Returns the first and last source byte offsets that byte `p` of `j`'s text stands for.
local function place(j: Joined, p: integer): integer, integer
  local i = part_of(j, p)
  local from, size = j.from[i] or 1, size_of(j, i)
  if size ~= nil then return from, from + size - 1 end
  local offset = from + p - (j.at[i] or 1)
  return offset, offset
end

--- Appends bytes `first` to `last` of `from`'s text to `j`.
local function join_part(j: Joining, from: Joined, first: integer, last: integer)
  local i = part_of(from, first)
  local pos = first
  while pos <= last do
    local stop = math.min(last, (from.at[i + 1] or (last + 1)) - 1)
    join(j, from.text:sub(pos, stop), (from.from[i] or 1) + (if size_of(from, i) ~= nil then 0 else pos - (from.at[i] or 1) end), size_of(from, i))
    pos = stop + 1
    i = i + 1
  end
end

--- Returns a node covering bytes `first` to `last` of `j`'s text.
local function span(kind: Kind, j: Joined, first: integer, last: integer, kids: {Node}): Node
  local from = place(j, first)
  local _, to = place(j, last)
  return { kind = kind, offset = from, length = to - from + 1, kids = kids }
end

--- Adds bytes `first` to `last` of `j`'s text to `kids` in as few runs as possible. If `code` is true, each line
--- break becomes a space.
local function runs_to(kids: mut {Node}, j: Joined, first: integer, last: integer, code: boolean)
  local i = part_of(j, first)
  local pos = first
  while pos <= last do
    local stop = math.min(last, (j.at[i + 1] or (last + 1)) - 1)
    local from, size = j.from[i] or 1, size_of(j, i)
    local text = j.text:sub(pos, stop)
    if code then text = text:gsub("\n", " ") end
    local offset = from + pos - (j.at[i] or 1)
    if size ~= nil then
      local whole = shown(text)
      kids[#kids + 1] = { kind = "text", offset = from, length = size, kids = NONE, text = whole }
    elseif text:find("\0", 1, true) == nil then
      kids[#kids + 1] = { kind = "text", offset = offset, length = #text, kids = NONE, text = text }
    else
      for piece, nul in text:gmatch("(%Z*)(%z?)") do
        if piece ~= "" then
          kids[#kids + 1] = { kind = "text", offset = offset, length = #piece, kids = NONE, text = piece }
        end
        offset = offset + #piece
        if nul ~= "" then
          kids[#kids + 1] = { kind = "text", offset = offset, length = 1, kids = NONE, text = "\u{FFFD}" }
          offset = offset + 1
        end
      end
    end
    pos = stop + 1
    i = i + 1
  end
end

local function is_blank(l: string): boolean
  return l:find("%S") == nil
end

local function indent(l: string): integer
  local _, e = l:find("^ *")
  return e or 0
end

local function is_punct(b: integer?): boolean
  if b == nil then return false end
  return (b >= 33 and b <= 47) or (b >= 58 and b <= 64) or (b >= 91 and b <= 96) or (b >= 123 and b <= 126)
end

local function is_space(b: integer?): boolean
  return b == nil or b == 32 or (b >= 9 and b <= 13)
end

--- Returns `s` with backslash escapes before ASCII punctuation removed.
local function unescape(s: string): string
  local out = s:gsub("\\([%p])", "%1")
  return out
end

--- An autolink, `<https://...>`, and its URL.
local AUTOLINK <const> = "^<(%a[%w+.-]+:[^%s<>]*)>"

--- Returns the link whose `[` is at `open` in `text`: `[label](dest "title")`, or nil. `runs` holds the backtick runs
--- of `text`.
local function scan_link(text: string, open: integer, runs: Runs): Link?
  local depth = 1
  local p = open + 1
  local limit = math.min(#text, open + MAX_PART)
  while p <= limit do
    local b = text:byte(p)
    if b == 92 then
      p = p + 2
    elseif b == 96 then
      -- A code span binds tighter than a link, so a `]` inside a code span does not close the label (CommonMark 6.1).
      -- A run after a backslash starts past the escaped backtick, but its closer is still a whole run.
      local n = #(text:match("^`+", p) or "`")
      local closer = next_run(runs, n, p + n)
      if closer == nil then
        p = p + n
      elseif closer + n - 1 > limit then
        -- The span closes past the label limit, so abandon the link and leave the span to close.
        return nil
      else
        p = closer + n
      end
    elseif b == 60 then
      -- So does an autolink.
      local url = text:match(AUTOLINK, p)
      p = p + (if url ~= nil then #url + 2 else 1 end)
    else
      if b == 91 then
        depth = depth + 1
      elseif b == 93 then
        depth = depth - 1
        if depth == 0 then break end
      end
      p = p + 1
    end
  end
  if depth ~= 0 or p > limit or text:sub(p + 1, p + 1) ~= "(" then return nil end
  local label_last = p - 1
  local q = p + 2
  local _, spaces = text:find("^[ \n]*", q)
  q = (spaces or (q - 1)) + 1
  local dest_first, dest_last = q, q - 1
  if text:sub(q, q) == "<" then
    local close = text:find("[\\<>\n]", q + 1)
    while close ~= nil and text:sub(close, close) == "\\" and close - q <= MAX_PART do
      close = text:find("[\\<>\n]", close + (if is_punct(text:byte(close + 1)) then 2 else 1 end))
    end
    if close == nil or text:sub(close, close) ~= ">" or close - q > MAX_PART then return nil end
    dest_first, dest_last = q + 1, close - 1
    q = close + 1
  else
    local depth_paren = 0
    local start = q
    while q <= #text and q - start <= MAX_PART do
      local b = text:byte(q) or 0
      if b <= 32 and b ~= 0 then break end
      if b == 92 and is_punct(text:byte(q + 1)) then
        q = q + 2
      else
        if b == 40 then
          depth_paren = depth_paren + 1
        elseif b == 41 then
          if depth_paren == 0 then break end
          depth_paren = depth_paren - 1
        end
        q = q + 1
      end
    end
    if q - start > MAX_PART then return nil end
    dest_first, dest_last = start, q - 1
  end
  local _, more = text:find("^[ \n]*", q)
  local after = (more or (q - 1)) + 1
  local title = ""
  local quote = text:sub(after, after)
  if quote == "\"" or quote == "'" or quote == "(" then
    local closing = if quote == "(" then ")" else quote end
    local r = after + 1
    while r <= #text and r - after <= MAX_PART do
      local c = text:sub(r, r)
      if c == "\\" then
        r = r + 2
      elseif c == closing then
        break
      else
        r = r + 1
      end
    end
    if text:sub(r, r) ~= closing then return nil end
    title = text:sub(after + 1, r - 1)
    local _, rest = text:find("^[ \n]*", r + 1)
    after = (rest or r) + 1
  end
  if text:sub(after, after) ~= ")" then return nil end
  return {
    label_first = open + 1,
    label_last = label_last,
    dest_first = dest_first,
    dest_last = dest_last,
    dest = shown(unescape(text:sub(dest_first, dest_last))),
    title = shown(unescape(title)),
    stop = after + 1,
  }
end

--- Adds bytes `from_byte` to `to` of `all` (which contain no markup) to `pieces`, turning each time into a node.
local function timed(pieces: mut {Segment}, j: Joined, base: integer, all: string, from_byte: integer, to: integer)
  local text = all:sub(from_byte, to)
  local pos, from = 1, 1
  while true do
    local first, last = text:find("%f[%w]%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d", from)
    if first == nil or last == nil then break end
    local _, fraction = text:find("^%.%d+", last + 1)
    local whole = fraction or last
    local _, zone = text:find("^Z%f[^%w]", whole + 1)
    if zone == nil then
      _, zone = text:find("^[+-]%d%d:%d%d%f[^%w]", whole + 1)
    end
    -- A time that is part of a longer word, such as a file name or a URL, stays part of that word.
    local start = from_byte + first - 1
    local before = all:sub(math.max(1, start - 4), start - 1)
    local after = if zone ~= nil then all:sub(from_byte + zone, from_byte + zone + 3) else "" end
    if zone ~= nil and before:find("[/=&?+%%@#.-]$") == nil and before:find("%w\\?_+$") == nil and
        after:find("^[/=&?+%%@#-]") == nil and after:find("^[.:]%w") == nil and after:find("^\\?_+%w") == nil then
      local stop = from_byte + zone - 1
      if first > pos then
        pieces[#pieces + 1] = { first = from_byte + pos - 1, last = start - 1 }
      end
      local kids: mut {Node} = {}
      runs_to(kids, j, base + start, base + stop, false)
      local bare = span("time", j, base + start, base + stop, kids)
      local time: Node = { kind = "time", offset = bare.offset, length = bare.length, kids = kids, text = text:sub(first, zone) }
      pieces[#pieces + 1] = { first = start, last = stop, node = time }
      pos = zone + 1
    end
    from = (zone or whole) + 1
  end
  if pos <= #text then pieces[#pieces + 1] = { first = from_byte + pos - 1, last = to } end
end

--- Returns the nodes for `pieces` (parts of the text in `j` after byte `base`): runs of text wrapped in the emphasis
--- formed by their delimiters.
local function nested(pieces: {Segment}, j: Joined, base: integer): {Node}
  --- An open emphasis: where it began, and the nodes already read in the enclosing node.
  local record Open
    first: integer
    around: mut {Node}
  end
  local kids: mut {Node} = {}
  local open: mut {Open} = {}
  -- Adjacent plain text across pieces merges into one run.
  local first, last = 1, 0
  local function flush()
    if first <= last then runs_to(kids, j, base + first, base + last, false) end
    first, last = 1, 0
  end
  local function plain(from: integer, to: integer)
    if to < from then return end
    if first <= last and last + 1 == from then
      last = to
    else
      flush()
      first, last = from, to
    end
  end
  for _, piece in ipairs(pieces) do
    local d, whole = piece.delimiter, piece.node
    if whole ~= nil then
      flush()
      kids[#kids + 1] = whole
    elseif d == nil then
      plain(piece.first, piece.last)
    else
      local next_byte = piece.first
      for _, kind in ipairs(d.before) do
        flush()
        next_byte = next_byte + (if kind == "emphasis" then 1 else 2 end)
        local one = table.remove(open)
        if one ~= nil and one.around ~= kids then
          local around = one.around
          local node = span(kind, j, base + one.first, base + next_byte - 1, kids)
          around[#around + 1] = node
          kids = around
        end
      end
      plain(next_byte, next_byte + d.n - 1)
      next_byte = next_byte + d.n
      for i = #d.after, 1, -1 do
        flush()
        open[#open + 1] = { first = next_byte, around = kids }
        if #open <= MAX_DEPTH then kids = {} end
        next_byte = next_byte + (if d.after[i] == "emphasis" then 1 else 2 end)
      end
    end
  end
  flush()
  return kids
end

--- Returns the text that `kids` show.
local function words_of(kids: {Node}): string
  local out: mut {string} = {}
  for i, kid in ipairs(kids) do
    out[i] = kid.text or words_of(kid.kids)
  end
  return table.concat(out)
end

--- Returns the nodes parsed from bytes `first` to `last` of `j`'s text, one run of inline text with no block
--- structure. `in_link` is true inside a link's text, where another link cannot open and an image is only its text.
--- `depth` is the number of enclosing link texts. At `MAX_DEPTH`, a `[` is text.
local function inline(j: Joined, first_byte: integer, last_byte: integer, in_link: boolean, depth: integer): {Node}
  local text = j.text:sub(first_byte, last_byte)
  local base = first_byte - 1
  local pieces: mut {Segment} = {}
  local pos = 1
  local len = #text
  local fails = 0
  local marks = false
  local runs = runs_of(text)
  local times = not in_link and text:find("%dT%d") ~= nil
  local function plain(first: integer, last: integer)
    if last < first then return end
    local before = pieces[#pieces]
    if before ~= nil and before.last + 1 == first and before.node == nil and before.delimiter == nil then
      before.last = last
    else
      pieces[#pieces + 1] = { first = first, last = last }
    end
  end

  local function words(first: integer, last: integer)
    if times then timed(pieces, j, base, text, first, last) else plain(first, last) end
  end

  local function add(first: integer, last: integer, node: Node)
    pieces[#pieces + 1] = { first = first, last = last, node = node }
  end

  local function skip_spaces(from: integer): integer
    local _, e = text:find("^ *", from)
    return (e or (from - 1)) + 1
  end

  while pos <= len do
    local hit = text:find("[`\\*_~%[!<\n]", pos)
    if hit == nil then
      words(pos, len)
      break
    end
    local c = text:sub(hit, hit)
    local began = pos
    pos = hit + 1
    if c == "\n" then
      local k = hit - 1
      while k >= began and text:byte(k) == 32 do k = k - 1 end
      words(began, k)
      if hit - 1 - k >= 2 then
        add(k + 1, hit, span("break", j, base + k + 1, base + hit, NONE))
      else
        plain(hit, hit)
      end
      pos = skip_spaces(pos)
    else
      words(began, hit - 1)
      if c == "\\" then
        local nx = text:sub(pos, pos)
        if nx == "\n" then
          add(hit, pos, span("break", j, base + hit, base + pos, NONE))
          pos = skip_spaces(pos + 1)
        elseif nx ~= "" and is_punct(nx:byte()) then
          plain(pos, pos)
          pos = pos + 1
        else
          plain(hit, hit)
        end
      elseif c == "`" then
        local ticks = text:match("^`+", hit) or "`"
        local n = #ticks
        pos = hit + n
        local found_at = next_run(runs, n, pos)
        if found_at == nil then
          plain(hit, pos - 1)
        else
          local first, last = pos, found_at - 1
          if last > first and text:find("^[ \n]", first) ~= nil and text:find("^[ \n]", last) ~= nil then
            local other = text:find("[^ \n]", first)
            if other ~= nil and other <= last then first, last = first + 1, last - 1 end
          end
          local kids: mut {Node} = {}
          runs_to(kids, j, base + first, base + last, true)
          pos = found_at + n
          add(hit, pos - 1, span("code", j, base + hit, base + pos - 1, kids))
        end
      elseif c == "*" or c == "_" or c == "~" then
        local n = #(text:match("^%" .. c .. "+", hit) or c)
        pos = hit + n
        local before = if hit > 1 then text:byte(hit - 1) else nil end
        local after = text:byte(pos)
        local left = not is_space(after) and (not is_punct(after) or is_space(before) or is_punct(before))
        local right = not is_space(before) and (not is_punct(before) or is_space(after) or is_punct(after))
        local opens, closes = left, right
        if c == "_" then
          opens = left and (not right or is_punct(before))
          closes = right and (not left or is_punct(after))
        end
        if (c == "~" and n ~= 2) or not (opens or closes) then
          plain(hit, pos - 1)
        else
          marks = true
          pieces[#pieces + 1] = { first = hit, last = pos - 1, delimiter = { ch = c, n = n, orig = n, open = opens, close = closes, before = {}, after = {} } }
        end
      elseif (c == "!" and text:sub(pos, pos) == "[") or c == "[" then
        local open = if c == "!" then pos else hit end
        local link: Link? = nil
        if (c == "!" or not in_link) and fails < MAX_FAILS and depth < MAX_DEPTH then
          link = scan_link(text, open, runs)
          if link == nil then fails = fails + 1 end
        end
        if link == nil then
          plain(hit, hit)
        else
          local kids = inline(j, base + link.label_first, base + link.label_last, true, depth + 1)
          pos = link.stop
          if c == "!" and in_link then
            for _, kid in ipairs(kids) do
              add(hit, pos - 1, kid)
            end
          else
            local alt = if c == "!" then words_of(kids) else nil end
            if #kids == 0 and link.dest ~= "" then
              -- The displayed target without escape backslashes.
              local shows: mut {Node} = {}
              local target, ahead = text:sub(link.dest_first, link.dest_last), link.dest_first - 1
              local from, look, last = link.dest_first, link.dest_first, link.dest_last
              while from <= last do
                local escape = target:find("\\%p", look - ahead)
                local stop = if escape ~= nil and ahead + escape < last then ahead + escape - 1 else last end
                if from <= stop then runs_to(shows, j, base + from, base + stop, false) end
                if stop == last then break end
                from, look = stop + 2, stop + 3
              end
              kids = shows
            end
            local whole = span("link", j, base + hit, base + pos - 1, kids)
            add(hit, pos - 1, {
              kind = "link",
              offset = whole.offset,
              length = whole.length,
              kids = kids,
              dest = link.dest,
              title = if link.title ~= "" then link.title else nil end,
              alt = alt,
            })
          end
        end
      elseif c == "<" then
        local url = text:match(AUTOLINK, hit)
        if url == nil then
          plain(hit, hit)
        elseif in_link then
          plain(hit + 1, hit + #url)
          pos = hit + #url + 2
        else
          pos = hit + #url + 2
          local kids: mut {Node} = {}
          runs_to(kids, j, base + hit + 1, base + hit + #url, false)
          local whole = span("link", j, base + hit, base + pos - 1, kids)
          add(hit, pos - 1, { kind = "link", offset = whole.offset, length = whole.length, kids = kids, dest = shown(url) })
        end
      else
        plain(hit, hit)
      end
    end
  end
  if not marks then return nested(pieces, j, base) end

  -- Emphasis: each closer takes the nearest opener of its character, as CommonMark's delimiter stack does.
  local stack: mut {Delimiter} = {}
  for _, piece in ipairs(pieces) do
    local d = piece.delimiter
    if d ~= nil then
      if d.close then
        while d.n > 0 do
          local found = 0
          for si = #stack, math.max(1, #stack - MAX_LOOKBACK + 1), -1 do
            local o = stack[si]
            if o ~= nil then
              local both = (d.open or o.close) and (o.orig + d.orig) % 3 == 0 and
                not (o.orig % 3 == 0 and d.orig % 3 == 0)
              if o.ch == d.ch and o.n > 0 and not both then
                found = si
                break
              end
            end
          end
          local o = if found > 0 then stack[found] else nil end
          if o == nil then break end
          local use = if o.n >= 2 and d.n >= 2 then 2 else 1 end
          local kind: Kind = if d.ch == "~" then "strike" elseif use == 2 then "strong" else "emphasis" end
          table.insert(o.after, kind)
          table.insert(d.before, kind)
          o.n = o.n - use
          d.n = d.n - use
          while #stack > found do table.remove(stack) end
          if o.n == 0 then table.remove(stack) end
        end
      end
      if d.open and d.n > 0 then stack[#stack + 1] = d end
    end
  end
  return nested(pieces, j, base)
end

--- Returns `l` with tabs in its leading spaces and `>` characters expanded to 4-column tab stops.
local function detab(l: string): string
  local lead = l:match("^[ \t>]+")
  if lead == nil or lead:find("\t", 1, true) == nil then return l end
  local out: mut {string} = {}
  local col = 0
  for piece, tab in lead:gmatch("([^\t]*)(\t?)") do
    out[#out + 1] = piece
    col = col + #piece
    if tab ~= "" then
      out[#out + 1] = (" "):rep(4 - col % 4)
      col = col + 4 - col % 4
    end
  end
  return table.concat(out) .. l:sub(#lead + 1)
end

local function open_fence(l: string): Fence?
  local ind = indent(l)
  if ind > 3 then return nil end
  local rest = l:sub(ind + 1)
  local run = rest:match("^`+") or rest:match("^~+")
  if run == nil or #run < 3 then return nil end
  local info = rest:sub(#run + 1)
  local ch = run:sub(1, 1)
  if ch == "`" and info:find("`", 1, true) ~= nil then return nil end
  return { ind = ind, ch = ch, n = #run, info = trim(info) }
end

local function closes_fence(l: string, f: Fence): boolean
  if indent(l) > 3 then return false end
  local run = trim(l)
  return #run >= f.n and run:find("^" .. (if f.ch == "`" then "`" else "~" end) .. "+$") ~= nil
end

local function is_thematic(l: string): boolean
  if indent(l) > 3 then return false end
  local s = trim(l)
  local c = s:sub(1, 1)
  if c ~= "-" and c ~= "*" and c ~= "_" then return false end
  local squeezed = s:gsub("[ \t]", "")
  return #squeezed >= 3 and squeezed:find("^%" .. c .. "+$") ~= nil
end

--- Returns the ATX heading on line `l`, or nil.
local function atx(l: string): Heading?
  if indent(l) > 3 then return nil end
  local hashes, rest = l:match("^ *(#+)(.*)$")
  if hashes == nil or rest == nil or #hashes > 6 then return nil end
  if rest ~= "" and rest:find("^[ \t]") == nil then return nil end
  local first, last = bounds(l, #l - #rest + 1, #l)
  -- Strip a closing run of `#` when it is all the text or follows a space or tab.
  local stop = last
  while stop >= first and l:byte(stop) == 35 do stop = stop - 1 end
  if stop < first or (stop < last and l:find("^[ \t]", stop) ~= nil) then
    first, last = bounds(l, first, stop)
  end
  return { level = #hashes, first = first, last = last }
end

local function quote_body(l: string): string?
  if indent(l) > 3 then return nil end
  local rest = l:match("^ *>(.*)$")
  if rest == nil then return nil end
  if rest:sub(1, 1) == " " then rest = rest:sub(2) end
  return rest
end

local function marker(l: string): Marker?
  local ind = indent(l)
  if ind > 3 then return nil end
  local s = l:sub(ind + 1)
  local mark = s:match("^[-+*]")
  local bullet = mark ~= nil
  local ch = mark or ""
  local num = 0
  if mark == nil then
    local digits, delim = s:match("^(%d+)([.)])")
    if digits == nil or delim == nil or #digits > 9 then return nil end
    mark = digits .. delim
    ch = delim
    num = math.tointeger(tonumber(digits)) or 1
  end
  local after = s:sub(#mark + 1)
  local gap = after:match("^[ \t]*") or ""
  if gap:find("\t", 1, true) ~= nil then
    -- A tab after the marker advances to the next 4-column stop from the start of `l`. At the top level that is the
    -- start of the line; inside a quote or list item it is the start of that container's text. TODO: count from the
    -- line's own start inside a quote or an item, so `- -\tfoo` gives its inner item the width CommonMark does (a
    -- column offset carried through Walk.blocks and list()).
    local col = ind + #mark
    for i = 1, #gap do
      if gap:byte(i) == 9 then col = col + 4 - col % 4 else col = col + 1 end
    end
    after = (" "):rep(col - ind - #mark) .. after:sub(#gap + 1)
  end
  if after ~= "" and after:sub(1, 1) ~= " " then return nil end
  local spaces = #(after:match("^ *") or "")
  if is_blank(after) then
    return { bullet = bullet, ch = ch, num = num, width = ind + #mark + 1, rest = "" }
  end
  local width = ind + #mark + spaces
  local rest = after:sub(spaces + 1)
  if spaces >= 5 then
    width = ind + #mark + 1
    rest = after:sub(2)
  end
  return { bullet = bullet, ch = ch, num = num, width = width, rest = rest }
end

--- A table's cell: the bytes `first` to `last` of `text`.
local record Cell
  text: Joined
  first: integer
  last: integer
end

--- Returns the cells of table row `whole`, which is a single line.
local function split_cells(whole: Joined): {Cell}
  local l = whole.text
  local first, last = bounds(l, 1, #l)
  if first <= last and l:byte(first) == 124 then first = first + 1 end
  if first <= last and l:byte(last) == 124 and (last == first or l:byte(last - 1) ~= 92) then
    last = last - 1
  end
  local cells: mut {Cell} = {}
  local start, pos = first, first
  -- Positions of backslashes before `|` in this cell, which are not part of its text.
  local cuts: mut {integer} = {}
  local function finish(stop: integer)
    if #cuts == 0 then
      local a, b = bounds(l, start, stop)
      cells[#cells + 1] = { text = whole, first = a, last = b }
      return
    end
    local parts = joining()
    local next_byte = start
    for _, cut in ipairs(cuts) do
      join_part(parts, whole, next_byte, cut - 1)
      next_byte = cut + 1
    end
    join_part(parts, whole, next_byte, stop)
    cuts = {}
    local text = joined(parts)
    local a, b = bounds(text.text, 1, #text.text)
    cells[#cells + 1] = { text = text, first = a, last = b }
  end
  while pos <= last do
    local hit = l:find("[|\\]", pos)
    if hit == nil or hit > last then break end
    if l:byte(hit) == 124 then
      finish(hit - 1)
      start, pos = hit + 1, hit + 1
    else
      if hit < last and l:byte(hit + 1) == 124 then cuts[#cuts + 1] = hit end
      pos = hit + 2
    end
  end
  finish(last)
  return cells
end

--- Returns the alignment of each column in a table's delimiter row, or nil if `l` is not a delimiter row.
local function table_aligns(l: string): {string}?
  if l:find("|", 1, true) == nil or l:find("^[%s|:%-]+$") == nil then return nil end
  local aligns: mut {string} = {}
  for _, one in ipairs(split_cells(alone(l, 1))) do
    local cell = one.text.text:sub(one.first, one.last)
    if cell:find("^:?%-+:?$") == nil then return nil end
    local left = cell:sub(1, 1) == ":"
    local right = cell:sub(-1) == ":"
    aligns[#aligns + 1] = if left and right then "center" elseif right then "right" elseif left then "left" else "" end
  end
  return aligns
end

--- Returns the language named by a fence's `info`, or nil.
local function language_of(info: string): string?
  local lang = unescape(info:match("^[^ \t]+") or "")
  if lang == "" or #lang > 32 or lang:find("^[%w_+#.%-]+$") == nil then return nil end
  return lang
end

local record Walk
end

--- Returns true if line `l` can start a block in the middle of a paragraph.
local function interrupts(l: string): boolean
  if is_blank(l) or atx(l) ~= nil or open_fence(l) ~= nil or is_thematic(l) or quote_body(l) ~= nil then
    return true
  end
  local m = marker(l)
  return m ~= nil and m.rest ~= "" and (m.bullet or m.num == 1)
end

--- Returns the offset of the first byte of line `i` in the block being read. This holds for the indent only if the
--- indent has no tab.
local function start_of(r: Reading, lines: Lines, i: integer): integer
  return (lines.stop[i] or 0) - #at(lines.text, i) + 1 - r.base
end

--- Returns the offset of the first byte of line `i` after its indent.
local function mark_of(r: Reading, lines: Lines, i: integer): integer
  local l = at(lines.text, i)
  local spaces = indent(l)
  if not r.tabs or l:byte(spaces + 1) ~= 62 then return start_of(r, lines, i) + spaces end
  -- Tabs after a `>` were expanded to spaces too, so find the first `>` by counting backward from the end of the
  -- prefix.
  local _, last = l:find("^[ >]*")
  local _, count = l:sub(1, last):gsub(">", "")
  local offset = (lines.stop[i] or 0) - #l + (last or 0)
  while true do
    if r.source:byte(offset) == 62 then count = count - 1 end
    if count <= 0 or offset <= 1 then return offset - r.base end
    offset = offset - 1
  end
end

--- Returns the number of source bytes from `offset` through the end of line `last`.
local function reach(r: Reading, lines: Lines, offset: integer, last: integer): integer
  return (lines.stop[last] or 0) - r.base - offset + 1
end

--- Appends the line break after line `i` to `j` when the text continues on another line.
local function join_break(r: Reading, j: Joining, lines: Lines, i: integer)
  local stop = lines.stop[i] or 0
  local size = if r.source:find("^\r\n", stop + 1) ~= nil then 2 else nil end
  join(j, "\n", stop + 1 - r.base, size)
end

--- Appends `text`, the suffix of line `i`, to `j`. If a leading tab was expanded to spaces, those spaces stand as a
--- whole for the leading whitespace in the source.
local function join_line(r: Reading, j: Joining, lines: Lines, i: integer, text: string)
  local stop = lines.stop[i] or 0
  local from = stop - #text + 1
  if not r.tabs or r.source:sub(math.max(1, from), stop) == text then
    join(j, text, from - r.base)
    return
  end
  local lead = text:match("^[ >]*") or ""
  local _, marks = lead:gsub(">", "")
  local after = from + #lead
  local first = after
  while first > 1 do
    local b = r.source:byte(first - 1)
    if b == 62 and marks > 0 then
      marks = marks - 1
    elseif (b ~= 32 and b ~= 9) or (marks == 0 and lead:byte(1) == 62) then
      break
    end
    first = first - 1
  end
  for spaces, mark in lead:gmatch("( *)(>?)") do
    local blanks = r.source:match("^[ \t]*", first) or ""
    if spaces ~= "" then
      join(j, spaces, first - r.base, if blanks ~= spaces then #blanks else nil end)
    end
    first = first + #blanks
    if mark ~= "" then join(j, mark, first - r.base) end
    first = first + #mark
  end
  join(j, text:sub(#lead + 1), after - r.base)
end

--- Returns line `i` with its source positions.
local function line_of(r: Reading, lines: Lines, i: integer): Joined
  local l = at(lines.text, i)
  if not r.tabs then return alone(l, start_of(r, lines, i)) end
  local j = joining()
  join_line(r, j, lines, i, l)
  return joined(j)
end

--- Returns a code block node whose kids hold its text. The text ends with a line break, which is not part of the
--- block unless `closed` is true.
local function code_block(r: Reading, j: Joining, lines: Lines, last: integer, closed: boolean, offset: integer, stop: integer, info?: string): Node
  if last > 0 then
    if closed then
      join_break(r, j, lines, last)
    else
      join(j, "\n", (lines.stop[last] or 0) + 1 - r.base, 0)
    end
  end
  local text = joined(j)
  local kids: mut {Node} = {}
  runs_to(kids, text, 1, #text.text, false)
  -- In an indented block, spaces past the fourth are code.
  local first_run = kids[1]
  local start = if first_run ~= nil then math.min(offset, first_run.offset) else offset end
  return {
    kind = "code_block",
    offset = start,
    length = reach(r, lines, start, stop),
    kids = kids,
    text = shown(text.text),
    language = if info ~= nil then language_of(info) else nil end,
    info = if info ~= nil then shown(info) else nil end,
  }
end

--- Returns the list that begins at line `i` with marker `m`, and the next line.
local function list(r: Reading, lines: Lines, first: integer, depth: integer, start: Marker): Node, integer
  local items: mut {Node} = {}
  local loose = false
  local i = first
  local m = start
  local n = #lines.text
  local last = first
  while true do
    local text: mut {string} = { m.rest }
    local stop: mut {integer} = { lines.stop[i] or 0 }
    local width = m.width
    local offset = mark_of(r, lines, i)
    last = i
    i = i + 1
    local blanks = 0
    while i <= n do
      local l = at(lines.text, i)
      if is_blank(l) then
        blanks = blanks + 1
        i = i + 1
      elseif indent(l) >= width and not (blanks > 0 and #text == 1 and text[1] == "") then
        for b = i - blanks, i - 1 do
          text[#text + 1] = ""
          stop[#stop + 1] = lines.stop[b] or 0
        end
        blanks = 0
        text[#text + 1] = l:sub(width + 1)
        stop[#stop + 1] = lines.stop[i] or 0
        last = i
        i = i + 1
      else
        break
      end
    end
    local kids, apart = Walk.blocks(r, { text = text, stop = stop }, depth + 1)
    items[#items + 1] = { kind = "item", offset = offset, length = reach(r, lines, offset, last), kids = kids }
    -- A blank line inside a single block of an item, such as a nested list, leaves this list tight.
    if apart then loose = true end
    local nm = if i <= n and not is_thematic(at(lines.text, i)) then marker(at(lines.text, i)) else nil end
    if nm == nil or nm.bullet ~= m.bullet or nm.ch ~= m.ch then break end
    if blanks > 0 then loose = true end
    m = nm
  end
  if not loose then
    for _, item in ipairs(items) do
      for _, kid in ipairs(item.kids) do
        if kid.kind == "paragraph" then kid.tight = true end
      end
    end
  end
  local offset = mark_of(r, lines, first)
  return {
    kind = "list",
    offset = offset,
    length = reach(r, lines, offset, last),
    kids = items,
    start = if start.bullet then nil else start.num end,
  }, i
end

--- Returns the summary node for bytes `first` to `last` of line `i`, decoding the entities that a writer needs for
--- any text.
local function summary_of(r: Reading, lines: Lines, i: integer, first: integer, last: integer): Node
  local l = at(lines.text, i)
  local from = start_of(r, lines, i)
  local j = joining()
  local pos = first
  while pos <= last do
    local open, close, name = l:find("&(%a+);", pos)
    if open == nil or close == nil or close > last then break end
    local char = if name == "lt" then "<" elseif name == "gt" then ">" elseif name == "amp" then "&" else nil end
    if char == nil then
      join(j, l:sub(pos, close), from + pos - 1)
    else
      join(j, l:sub(pos, open - 1), from + pos - 1)
      join(j, char, from + open - 1, close - open + 1)
    end
    pos = close + 1
  end
  join(j, l:sub(pos, last), from + pos - 1)
  local text = joined(j)
  local kids: mut {Node} = {}
  runs_to(kids, text, 1, #text.text, false)
  return { kind = "summary", offset = from + first - 1, length = last - first + 1, kids = kids }
end

--- Returns the text after the opening `<details>` tag on line `l` and whether it is open, or nil and false if `l`
--- does not start a folded part.
local function folds(l: string): string?, boolean
  local how, rest = l:match("^ ? ? ?<details( ?[a-z]*)>[ \t]*(.-)[ \t]*$")
  if rest == nil or (how ~= "" and how ~= " open") then return nil, false end
  if rest ~= "" and rest:find("^<summary>.*</summary>$") == nil then return nil, false end
  return rest, how ~= ""
end

--- Where a text begins.
local START <const>: Mark = { item = 0, padding = MAX_PADDING }

--- Returns a map from each line that opens a folded part to its closing `</details>` line, if any, and the outermost
--- folded part from `mark` that closes in `lines` (or nil). Lines inside a fence or a list item (whose blocks are
--- walked separately) neither open nor close a folded part. Scanning starts from `mark`, and `marks` records the
--- state at each line.
local function folded(lines: Lines, mark: Mark, marks?: mut {Mark}): {integer: integer}, Opened?
  local ends: mut {integer: integer} = {}
  local opened, fence, item = mark.opened, mark.fence, mark.item
  local here = if opened ~= nil then opened.depth else 0 end
  local ended: Opened? = nil
  local now = mark
  for i, l in ipairs(lines.text) do
    if marks ~= nil then
      if now.opened ~= opened or now.fence ~= fence or now.item ~= item then
        now = { opened = opened, fence = fence, item = item, padding = 0 }
      end
      marks[#marks + 1] = now
    end
    if fence ~= nil then
      if closes_fence(l, fence) then fence = nil end
      continue
    end
    if item > 0 and (is_blank(l) or indent(l) >= item) then continue end
    local m = if is_thematic(l) then nil else marker(l) end
    item = if m ~= nil then m.width else 0 end
    if l:find("^ ? ? ?</details>[ \t]*$") ~= nil then
      if opened ~= nil then
        if opened.depth <= here then
          here = opened.depth - 1
          ended = opened
        else
          ends[opened.line] = i
        end
        opened = opened.up
      end
    elseif folds(l) ~= nil then
      opened = { line = i, stop = lines.stop[i] or 0, depth = (if opened ~= nil then opened.depth else 0 end) + 1, up = opened }
    else
      fence = open_fence(l)
    end
  end
  return ends, ended
end

--- Returns the blocks of a container's body and whether a blank line separates any two of them.
function Walk.blocks(r: Reading, lines: Lines, depth: integer): {Node}, boolean
  local out: mut {Node} = {}
  local apart = false
  local i = 1
  local n = #lines.text
  local ends: {integer: integer} = {}
  if depth < MAX_DEPTH then ends = folded(lines, START) end
  while i <= n do
    if is_blank(at(lines.text, i)) then
      i = i + 1
    else
      if #out > 0 and is_blank(at(lines.text, i - 1)) then apart = true end
      out[#out + 1], i = Walk.block(r, lines, ends, i, depth)
    end
  end
  return out, apart
end

--- Returns the block starting at non-blank line `first` and the index of the next line. `ends` holds the closing
--- lines of folded parts.
function Walk.block(r: Reading, lines: Lines, ends: {integer: integer}, first: integer, depth: integer): Node, integer
  local i = first
  local n = #lines.text
  local l = at(lines.text, i)
  local offset = mark_of(r, lines, i)
  local fence = open_fence(l)
  local stop = ends[i]
  if stop ~= nil then
    local summary, open = folds(l)
    local kids: mut {Node} = {}
    local on = i
    i = i + 1
    if summary == "" and i < stop then
      summary = at(lines.text, i):match("^[ \t]*(<summary>.*</summary>)[ \t]*$")
      if summary ~= nil then
        on = i
        i = i + 1
      end
    end
    if summary ~= nil and summary ~= "" then
      local whole = at(lines.text, on)
      local from = (whole:find("<summary>", 1, true) or 1) + 9
      local a, b = bounds(whole, from, from + #summary - 20)
      kids[1] = summary_of(r, lines, on, a, b)
    end
    local text: mut {string} = {}
    local stops: mut {integer} = {}
    for k = i, stop - 1 do
      text[#text + 1] = at(lines.text, k)
      stops[#stops + 1] = lines.stop[k] or 0
    end
    for _, kid in ipairs((Walk.blocks(r, { text = text, stop = stops }, depth + 1))) do
      kids[#kids + 1] = kid
    end
    return { kind = "details", offset = offset, length = reach(r, lines, offset, stop), kids = kids, open = open }, stop + 1
  end
  if fence ~= nil then
    local j = joining()
    i = i + 1
    while i <= n and not closes_fence(at(lines.text, i), fence) do
      local line = at(lines.text, i)
      if i > first + 1 then join_break(r, j, lines, i - 1) end
      join_line(r, j, lines, i, line:sub(math.min(indent(line), fence.ind) + 1))
      i = i + 1
    end
    local last = if i > first + 1 then i - 1 else 0 end
    return code_block(r, j, lines, last, i <= n, offset, math.min(i, n), fence.info), i + 1
  end
  if indent(l) >= 4 then
    local last = i
    while i <= n and (is_blank(at(lines.text, i)) or indent(at(lines.text, i)) >= 4) do
      if not is_blank(at(lines.text, i)) then last = i end
      i = i + 1
    end
    local j = joining()
    for k = first, last do
      if k > first then join_break(r, j, lines, k - 1) end
      join_line(r, j, lines, k, at(lines.text, k):sub(5))
    end
    return code_block(r, j, lines, last, false, offset, last), i
  end
  local heading = atx(l)
  if heading ~= nil then
    local kids = inline(alone(l, start_of(r, lines, i)), heading.first, heading.last, false, 0)
    return { kind = "heading", offset = offset, length = reach(r, lines, offset, i), kids = kids, level = heading.level }, i + 1
  end
  if is_thematic(l) then
    return { kind = "rule", offset = offset, length = reach(r, lines, offset, i), kids = NONE }, i + 1
  end
  if depth < MAX_DEPTH then
    local body = quote_body(l)
    if body ~= nil then
      local text: mut {string} = {}
      local stops: mut {integer} = {}
      while body ~= nil do
        text[#text + 1] = body
        stops[#stops + 1] = lines.stop[i] or 0
        i = i + 1
        body = if i <= n then quote_body(at(lines.text, i)) else nil end
      end
      local kids = Walk.blocks(r, { text = text, stop = stops }, depth + 1)
      return { kind = "quote", offset = offset, length = reach(r, lines, offset, i - 1), kids = kids }, i
    end
    local m = marker(l)
    if m ~= nil then return list(r, lines, i, depth, m) end
  end
  local aligns = if i < n and l:find("|", 1, true) ~= nil then table_aligns(at(lines.text, i + 1)) else nil end
  if aligns ~= nil then
    local head = split_cells(line_of(r, lines, i))
    if #head == #aligns then
      local rows: mut {Node} = {}
      local function row(cells: {Cell}, line: integer, is_head: boolean)
        local kids: mut {Node} = {}
        local from = mark_of(r, lines, line)
        local length = reach(r, lines, from, line)
        for c = 1, #aligns do
          local cell = cells[c]
          local a = aligns[c] or ""
          local align = if a ~= "" then a else nil end
          if cell == nil then
            if r.padding <= 0 then break end
            r.padding = r.padding - 1
            kids[#kids + 1] = { kind = "cell", offset = from + length, length = 0, kids = NONE, align = align, head = is_head }
          else
            local start = place(cell.text, cell.first)
            local _, past = place(cell.text, cell.last)
            kids[#kids + 1] = {
              kind = "cell",
              offset = start,
              length = if cell.last < cell.first then 0 else past - start + 1 end,
              kids = inline(cell.text, cell.first, cell.last, false, 0),
              align = align,
              head = is_head,
            }
          end
        end
        rows[#rows + 1] = { kind = "row", offset = from, length = length, kids = kids }
      end
      row(head, i, true)
      i = i + 2
      while i <= n and ends[i] == nil and not interrupts(at(lines.text, i)) do
        row(split_cells(line_of(r, lines, i)), i, false)
        i = i + 1
      end
      return { kind = "table", offset = offset, length = reach(r, lines, offset, i - 1), kids = rows }, i
    end
  end
  local setext = 0
  local j = joining()
  join_line(r, j, lines, i, l:sub(indent(l) + 1))
  i = i + 1
  while i <= n do
    local nx = at(lines.text, i)
    if indent(nx) <= 3 and nx:find("^ *=+ *$") ~= nil then
      setext = 1
      i = i + 1
      break
    elseif indent(nx) <= 3 and nx:find("^ *%-+ *$") ~= nil then
      setext = 2
      i = i + 1
      break
    elseif ends[i] ~= nil or interrupts(nx) then
      break
    end
    join_break(r, j, lines, i - 1)
    join_line(r, j, lines, i, nx:sub(indent(nx) + 1))
    i = i + 1
  end
  local text = joined(j)
  local a, b = bounds(text.text, 1, #text.text)
  local kids = inline(text, a, b, false, 0)
  offset = place(text, a)
  local length = reach(r, lines, offset, i - 1)
  if setext > 0 then
    return { kind = "heading", offset = offset, length = length, kids = kids, level = setext }, i
  end
  return { kind = "paragraph", offset = offset, length = length, kids = kids }, i
end

--- Returns the lines of `text` from byte `from` to `last`, which ends a line, split on `\n`, `\r\n` or `\r`, with leading tabs expanded to
--- spaces, and the starting byte offset of each line.
local function lines_of(text: string, from: integer, last: integer): Lines, {integer}
  local lines: mut {string} = {}
  local stops: mut {integer} = {}
  local starts: mut {integer} = {}
  local breaks = if text:find("\r", from, true) ~= nil then "[\r\n]" else "\n" end
  local pos = from
  while pos <= last do
    local hit = text:find(breaks, pos) or (#text + 1)
    local line = detab(text:sub(pos, hit - 1))
    lines[#lines + 1] = line
    stops[#stops + 1] = hit - 1
    starts[#starts + 1] = pos
    pos = if text:find("^\r\n", hit) ~= nil then hit + 2 else hit + 1 end
  end
  return { text = lines, stop = stops }, starts
end

--- Returns the length of the common suffix of `a` and `b` in bytes, up to `most`.
local function alike_end(a: string, b: string, most: integer): integer
  local lo, hi = 0, most
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if a:sub(#a - mid + 1, #a - lo) == b:sub(#b - mid + 1, #b - lo) then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return lo
end

--- Returns the length of the common prefix of `a` and `b` in bytes.
local function alike(a: string, b: string): integer
  local lo, hi = 0, math.min(#a, #b)
  if a:sub(1, hi) == b:sub(1, hi) then return hi end
  while lo < hi do
    local mid = (lo + hi + 1) // 2
    if a:sub(lo + 1, mid) == b:sub(lo + 1, mid) then lo = mid else hi = mid - 1 end
  end
  return lo
end

--- Returns the number of leading blocks from `before` that remain unchanged in `text` regardless of what follows:
--- those whose next block still has its first line, or all of a folded part, in `text`.
local function kept(before: Document, text: string): integer
  if #(MARKS[before] or {}) ~= #before.blocks then return 0 end
  local same = alike(before.text, text)
  local blocks = before.blocks
  for i = #blocks, 2, -1 do
    local block = blocks[i]
    if block.offset <= same then
      -- A folded part may end a paragraph only because it has an end itself.
      local node = block.node
      local size = if node.kind == "details" then node.offset + node.length - 1 else 0 end
      local stop = before.text:find("[\r\n]", block.offset + size)
      if stop ~= nil and stop <= same then return i - 1 end
    end
  end
  return 0
end

--- Returns true if `a` in `one` and `b` in `other` are read from the same bytes in the same way.
local function is_same(one: string, a: Block, other: string, b: Block): boolean
  local size = a.node.offset + a.node.length - 1
  return a.node.kind == b.node.kind and size == b.node.offset + b.node.length - 1 and
    one:sub(a.offset, a.offset + size - 1) == other:sub(b.offset, b.offset + size - 1)
end

--- Returns the number of empty cells added to tables in block `i`. `first` is the remaining padding before the first
--- block.
local function padded(marks: {Mark}, i: integer, first: integer): integer
  local mark, ahead = marks[i], marks[i - 1]
  return (if ahead ~= nil then ahead.padding else first end) - (if mark ~= nil then mark.padding else 0 end)
end

--- Reads the `lines` of `r.source`, whose first bytes are `starts`, into blocks with the mark of each.
local function blocks_of(r: Reading, lines: Lines, starts: {integer}, marks: {Mark}, ends: {integer: integer}): mut {Block}, mut {Mark}
  local read: mut {Block} = {}
  local read_marks: mut {Mark} = {}
  local i = 1
  while i <= #lines.text do
    if is_blank(at(lines.text, i)) then
      i = i + 1
    else
      local offset, here = starts[i] or 1, marks[i] or START
      r.base = offset - 1
      local node: Node
      node, i = Walk.block(r, lines, ends, i, 0)
      read[#read + 1] = { offset = offset, node = node }
      read_marks[#read_marks + 1] = { item = here.item, fence = here.fence, opened = here.opened, padding = r.padding }
    end
  end
  return read, read_marks
end

--- Reads only the blocks around a change: `text` from the block after the first `keep` blocks of `before` to a block
--- that is as before. Returns the new blocks, their marks, and the number of that block in `before`. Returns nil if
--- there is no such block nearby.
---
--- The text from there on is as before, and what stands ahead of a block changes how it is read only by its [`Mark`]
--- and the empty cells that are left. A block ends no later than with the first line of the next one, so one block more
--- is read than is used.
local function around(text: string, before: Document, old_marks: {Mark}, keep: integer, padding: integer): {Block}?, {Mark}?, integer
  local was, old = before.text, before.blocks
  local first, final = old[keep + 1], old_marks[#old]
  -- The change can be in the blank lines ahead of the first block.
  local start = if keep == 0 then START else old_marks[keep + 1] end
  -- An open folded part can end anywhere behind the change.
  if keep + 2 >= #old or first == nil or start == nil or start.opened ~= nil or final == nil or final.opened ~= nil then
    return nil, nil, 0
  end
  local from = if keep == 0 then 1 else first.offset end
  local same = math.min(alike(was, text), #was, #text)
  local tail = alike_end(was, text, math.min(#was, #text) - same)
  local shift = #text - #was
  -- The first block whose first line, and the line break ahead of it, are behind the change.
  local low, high = keep + 2, #old
  while low < high do
    local mid = (low + high) // 2
    if old[mid]!.offset - 1 > #was - tail then high = mid else low = mid + 1 end
  end
  for _, more in ipairs({ 0, 2, 16 }) do
    local k = low + more
    local sync, after = old[k], old[k + 1]
    if sync == nil or after == nil or sync.offset - 1 <= #was - tail then return nil, nil, 0 end
    local lines, starts = lines_of(text, from, after.offset + shift - 1)
    local marks: mut {Mark} = {}
    local ends = folded(lines, start, marks)
    local r: Reading = { source = text, tabs = text:find("\t", from, true) ~= nil, base = 0, padding = padding }
    local read, read_marks = blocks_of(r, lines, starts, marks, ends)
    local last = #read
    local block, mark, old_mark = read[last], read_marks[last], old_marks[k]
    -- The block itself can use up what is left, so what is left ahead of it counts.
    local left = if last > 1 then read_marks[last - 1]!.padding else padding end
    if block ~= nil and mark ~= nil and old_mark ~= nil and block.offset == sync.offset + shift and left == (old_marks[k - 1] or START).padding and
        mark.item == old_mark.item and mark.fence == nil and old_mark.fence == nil and mark.opened == nil then
      table.remove(read)
      table.remove(read_marks)
      return read, read_marks, k
    end
  end
  return nil, nil, 0
end

--- Reads `text` into blocks, each with its position in `text`, for writing one by one with [`Markdown.write`].
---
--- If `before` is a document read from an earlier `text`, each unchanged block reuses the same [`Markdown.Node`]
--- table from `before`, so a caller that caches output by node redraws only the changed blocks. Text before the first
--- change is not read again, and the text behind it mostly is not either, so a change of a long text costs about as much
--- as the blocks around it. All behind the change is read again if there is a `<details>` without its end, or if a
--- change opens a code block or a list that takes in what follows. The result is the same as without `before`.
function Markdown.read(text: string, before?: Document): Document
  -- A document that a program made says nothing about how a text is read.
  if before ~= nil and MARKS[before] == nil then return Markdown.read(text) end
  if before ~= nil and before.text == text then return before end
  local old: {Block} = if before ~= nil then before.blocks else {} end
  local old_marks: {Mark} = if before ~= nil then MARKS[before] or {} else {} end
  local keep = if before ~= nil then kept(before, text) else 0 end
  local last_kept = if keep > 0 then old_marks[keep] else nil end
  local padding = if last_kept ~= nil then last_kept.padding else MAX_PADDING end
  --- Returns the document of the first `keep` old blocks, the blocks `read`, and the old blocks from number `rest` on.
  local function whole(read: {Block}, read_marks: {Mark}, rest: integer): Document
    local was, delta = "", 0
    if before ~= nil then was, delta = before.text, #text - #before.text end
    local blocks: mut {Block} = {}
    local block_marks: mut {Mark} = {}
    if #old - keep < keep then
      -- A copy of all is faster than one block after the other.
      blocks, block_marks = table.move(old, 1, #old, 1, {}), table.move(old_marks, 1, #old_marks, 1, {})
      while #blocks > keep do table.remove(blocks) end
      while #block_marks > keep do table.remove(block_marks) end
    else
      for k = 1, keep do
        blocks[#blocks + 1] = old[k]!
        block_marks[#block_marks + 1] = old_marks[k]!
      end
    end
    -- Re-read blocks that are unchanged keep their old nodes: blocks before the change, or matching from the end after
    -- it.
    local first, last = 1, #read
    local shift = rest - 1 - #read
    local function same(k: integer, of: integer): boolean
      local block, other = read[k], old[of]
      return block ~= nil and other ~= nil and of < rest and is_same(text, block, was, other) and
        padded(read_marks, k, padding) == padded(old_marks, of, MAX_PADDING)
    end
    while first <= last and same(first, keep + first) do first = first + 1 end
    while last >= first and last + shift >= keep + first and same(last, last + shift) do
      last = last - 1
    end
    for k, block in ipairs(read) do
      local other = if k < first then old[keep + k] elseif k > last then old[k + shift] else nil end
      block_marks[#block_marks + 1] = read_marks[k] or START
      blocks[#blocks + 1] = if other == nil then block else { offset = block.offset, node = other.node } end
    end
    for k = rest, #old do
      blocks[#blocks + 1] = { offset = old[k]!.offset + delta, node = old[k]!.node }
      block_marks[#block_marks + 1] = old_marks[k] or START
    end
    local document: Document = { text = text, blocks = blocks }
    MARKS[document] = block_marks
    return document
  end
  if before ~= nil and #old_marks == #old then
    local near, near_marks, rest = around(text, before, old_marks, keep, padding)
    if near ~= nil and near_marks ~= nil then return whole(near, near_marks, rest) end
  end
  local from, mark = 1, START
  local lines, starts, marks, ends: Lines, {integer}, mut {Mark}, {integer: integer}
  while true do
    local next_block = if keep > 0 then old[keep + 1] else nil end
    if next_block ~= nil then
      from, mark = next_block.offset, old_marks[keep + 1] or START
    else
      from, mark = 1, START
    end
    lines, starts = lines_of(text, from, #text)
    marks = {}
    local ended: Opened?
    ends, ended = folded(lines, mark, marks)
    if ended == nil then break end
    -- A previously open folded part (which was read as plain text) now closes, so re-read from the block containing
    -- its first line.
    while keep > 0 and ended.stop < (old[keep + 1]!).offset do keep = keep - 1 end
  end

  last_kept = if keep > 0 then old_marks[keep] else nil end
  padding = if last_kept ~= nil then last_kept.padding else MAX_PADDING end
  local r: Reading = { source = text, tabs = text:find("\t", from, true) ~= nil, base = 0, padding = padding }
  local read, read_marks = blocks_of(r, lines, starts, marks, ends)
  return whole(read, read_marks, #old + 1)
end

--- HTML under construction: its parts in order, and the node that a part shows, by the number of the part.
local record Output
  html: mut {string}
  nodes: mut {integer: Node}
  draw?: Markdown.Draw
end

local record Writer
end

--- HTML tag for each node kind that wraps its kids in a single element.
local ELEMENTS <const>: {Kind: string} = {
  code = "code", emphasis = "em", strong = "strong", strike = "del",
}

--- Adds the usual HTML of `node` to `out`, with its kids as `out.draw` writes them.
function Writer.usual(out: Output, node: Node)
  local kind, kids, html = node.kind, node.kids, out.html
  local function put(s: string)
    html[#html + 1] = s
  end
  local element = ELEMENTS[kind]
  if kind == "text" then
    put(esc(node.text or ""))
    out.nodes[#html] = node
  elseif element ~= nil then
    put("<" .. element .. ">")
    Writer.all(out, kids)
    put("</" .. element .. ">")
  elseif kind == "link" then
    local title = node.title
    put('<a href="' .. href(node.dest or "") .. '"' ..
        (if title ~= nil then ' title="' .. esc_attr(title) .. '"' else "" end) .. ' rel="noopener noreferrer">')
    Writer.all(out, kids)
    put("</a>")
  elseif kind == "time" then
    put('<time datetime="' .. esc_attr(node.text or "") .. '">')
    Writer.all(out, kids)
    put("</time>")
  elseif kind == "break" then
    put("<br>\n")
  elseif kind == "paragraph" then
    local tight = node.tight == true
    if not tight then put("<p>") end
    Writer.all(out, kids)
    put(if tight then "\n" else "</p>\n" end)
  elseif kind == "heading" then
    local tag = "h" .. tostring(node.level or 1)
    put("<" .. tag .. ">")
    Writer.all(out, kids)
    put("</" .. tag .. ">\n")
  elseif kind == "code_block" then
    local language = node.language
    put(if language ~= nil then '<pre><code class="language-' .. esc_attr(language) .. '">' else "<pre><code>" end)
    Writer.all(out, kids)
    put("</code></pre>\n")
  elseif kind == "rule" then
    put("<hr>\n")
  elseif kind == "quote" then
    put("<blockquote>\n")
    Writer.all(out, kids)
    put("</blockquote>\n")
  elseif kind == "list" then
    local start = node.start
    put(if start == nil then "<ul>\n" elseif start == 1 then "<ol>\n" else '<ol start="' .. tostring(start) .. '">\n' end)
    Writer.all(out, kids)
    put(if start == nil then "</ul>\n" else "</ol>\n" end)
  elseif kind == "item" then
    put("<li>")
    local from = #html
    Writer.all(out, kids)
    local last = html[#html]
    if #html > from and last ~= nil and out.nodes[#html] == nil and last:sub(-1) == "\n" then
      table.remove(html)
      put(last:sub(1, -2))
    end
    put("</li>\n")
  elseif kind == "details" then
    put(if node.open == true then "<details open>\n" else "<details>\n" end)
    Writer.all(out, kids)
    put("</details>\n")
  elseif kind == "summary" then
    put("<summary>")
    Writer.all(out, kids)
    put("</summary>\n")
  elseif kind == "table" then
    put("<table>\n<thead>\n")
    local rows: mut {Node} = {}
    for k, row in ipairs(kids) do
      if k == 1 then Writer.all(out, { row }) else rows[#rows + 1] = row end
    end
    put("</thead>\n")
    if #rows > 0 then
      put("<tbody>\n")
      Writer.all(out, rows)
      put("</tbody>\n")
    end
    put("</table>\n")
  elseif kind == "row" then
    put("<tr>\n")
    Writer.all(out, kids)
    put("</tr>\n")
  elseif kind == "cell" then
    local tag = if node.head == true then "th" else "td" end
    local align = node.align
    put("<" .. tag .. (if align ~= nil then ' align="' .. esc_attr(align) .. '"' else "" end) .. ">")
    Writer.all(out, kids)
    put("</" .. tag .. ">\n")
  end
end

--- Adds the HTML of `kids` to `out`.
function Writer.all(out: Output, kids: {Node})
  local draw = out.draw
  for _, kid in ipairs(kids) do
    local pieces = if draw ~= nil then draw(kid) else nil end
    if pieces == nil then
      Writer.usual(out, kid)
      continue
    end
    for _, piece in ipairs(pieces) do
      if piece.html ~= nil then
        local html = Html.raw(piece.html!)
        out.html[#out.html + 1] = html
        if piece.node ~= nil then out.nodes[#out.html] = piece.node! end
      elseif piece.node ~= nil then
        Writer.usual(out, piece.node!)
      end
    end
  end
end

--- Returns the pieces that `node` is written with, one for each run of text and for the markup between two of them. Each
--- has its `html`. Joined, they are what [`Markdown.write`] returns. [`cosmic.markdown.page`] finds places with them.
function Markdown.pieces(node: Node, draw?: Markdown.Draw): {Markdown.Piece}
  local out: Output = { html = {}, nodes = {}, draw = draw }
  Writer.all(out, { node })
  local pieces: mut {Markdown.Piece} = {}
  local from = 1
  for i, html in ipairs(out.html) do
    local shows = out.nodes[i]
    if shows == nil then continue end
    if i > from then
      pieces[#pieces + 1] = { html = Html.trust(table.concat(out.html, "", from, i - 1)) }
    end
    pieces[#pieces + 1] = { html = Html.trust(html), node = shows }
    from = i + 1
  end
  if from <= #out.html then
    pieces[#pieces + 1] = { html = Html.trust(table.concat(out.html, "", from)) }
  end
  return pieces
end

--- Returns `node` as HTML that is safe to put directly in a page. A block ends with a newline.
---
--- `draw` can show a node in another way: a link around a word, or a picture for a code block of a given language. To
--- know which byte of the source each letter of the page is, use [`cosmic.markdown.page`].
function Markdown.write(node: Node, draw?: Markdown.Draw): Html.SafeHtml
  local out: Output = { html = {}, nodes = {}, draw = draw }
  Writer.all(out, { node })
  return Html.trust(table.concat(out.html))
end

--- Returns `text` as HTML blocks, safe to put directly in a page.
---
--- Each block ends with a newline. Nothing in `text` can add an element, an attribute or a script that the dialect
--- does not produce (see the module doc). Runs in time linear in `#text`. `text` is UTF-8 Markdown.
function Markdown.html(text: string): Html.SafeHtml
  local out: Output = { html = {}, nodes = {} }
  for _, block in ipairs(Markdown.read(text).blocks) do
    Writer.usual(out, block.node)
  end
  return Html.trust(table.concat(out.html))
end

--- Returns `text` as inline HTML only, with no `<p>` or other block wrapper, for a title, a label or one line of a
--- table. A leading `#` or `>` is plain text. Line breaks in `text` remain line breaks. `text` is UTF-8 Markdown.
function Markdown.inline(text: string): Html.SafeHtml
  local clean = if text:find("\r", 1, true) == nil then text else (text:gsub("\r\n?", "\n")) end
  local first, last = bounds(clean, 1, #clean)
  local out: Output = { html = {}, nodes = {} }
  Writer.all(out, inline(alone(clean, 1), first, last, false, 0))
  return Html.trust(table.concat(out.html))
end

return Markdown
