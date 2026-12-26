--- Markdown to HTML that is safe to put in a page: text a model or a user
--- wrote, made into markup with no way for it to run script.
---
---     local Html = require("cosmic.html")
---     local Markdown = require("cosmic.markdown")
---     Html.raw(Markdown.html("a **bold** claim")) -- "<p>a <strong>bold</strong> claim</p>\n"
---
--- The result is an [`Html.SafeHtml`], so a template takes it as it is and
--- a plain string cannot stand in for it. It is safe by construction, not
--- by a filter run afterwards:
---
--- - Raw HTML in the text is text, but for `<details>` (below). `<script>`
---   shows as `&lt;script&gt;`; an entity such as `&lt;` is shown as typed,
---   not decoded.
--- - Every URL goes through [`Html.href`]: `http`, `https`, `mailto` and
---   relative URLs pass, and anything else (`javascript:`, `data:`) becomes
---   `about:invalid`.
--- - An image is never loaded: `![alt](url)` is a link whose text is the
---   alt text, so a reply cannot make a page fetch from a host it picked.
--- - A fenced block's language reaches the page only as a `language-` class
---   of letters, digits and `_+#.-`.
--- - No inline style or event attribute is ever written, so a strict
---   Content-Security-Policy holds.
---
--- The dialect is the part of CommonMark and GFM that model output uses:
---
--- - Blocks: paragraphs, ATX and setext headings, fenced and indented code,
---   block quotes, bullet and numbered lists (nested by indent), thematic
---   breaks and tables with alignment.
--- - A part that is folded: a line `<details>` or `<details open>`, then
---   `<summary>text</summary>` on that line or the next, blocks, and a line
---   `</details>`. The summary is no Markdown, and its `&lt;`, `&gt;` and
---   `&amp;` are read. A part that does not close is text.
--- - Inline: code spans, `*`/`_` emphasis, `**`/`__` strong, `~~` strike,
---   backslash escapes, hard breaks, `[text](url "title")` links and
---   `<https://...>` autolinks.
--- - A time as RFC 3339 writes it, with its zone (`2026-12-25T18:11:05-08:00`),
---   is a `<time>`, for a page to show in its own way. Not so in code, in a
---   link's text or as a part of a longer word.
--- - Left out: link reference definitions, other raw HTML, entities, bare URLs
---   and e-mail addresses turned into links, task-list boxes, footnotes,
---   and "lazy" lines (a line of a quote or an item needs its `>` or its
---   indent).
--- - Other than in CommonMark: a link with no text shows its URL, the outer
---   of two links is the link, and next to emphasis only an ASCII character
---   counts as a space or as punctuation. A tab among the spaces and
---   `>` that start a line is spaces, in code too.
---
--- Work is linear in the text: a link, a code span or an emphasis that does
--- not close costs a bounded scan, and blocks, and images in a link's
--- text, nest at most 16 deep, then stay text. A table's row with fewer cells
--- than its header gets empty ones, up to 20,000 in a document; past that it
--- stays short.
--- @computes

local Html = require("cosmic.html")
local Slots = require("cosmic.template.slots")

local record Markdown
end

--- The deepest nesting of quotes and lists, and of images in a link's text: past it, a `>`, a marker or a `[` is
--- text.
local MAX_DEPTH <const> = 16

--- The most bytes of a link's text, and of its URL or title, read before the link is given up on.
local MAX_PART <const> = 2000

--- The most links that may fail to close in one run of inline text before `[` is text.
local MAX_FAILS <const> = 64

--- The most delimiter runs of emphasis looked back over to find an opener.
local MAX_LOOKBACK <const> = 64

--- The most empty cells written in a document's tables for rows shorter than their headers: past it a short row
--- stays short, which HTML allows. Each costs the text nothing, so n columns over n short rows would make n * n.
local MAX_PADDING <const> = 20000

--- The empty cells a document's tables may still be given.
local record Padding
  mut left: integer
end

--- A run of emphasis characters, which may open or close emphasis; the
--- finished text between two is a plain string.
local record Delimiter
  ch: string
  mut n: integer
  orig: integer
  open: boolean
  close: boolean
  before: mut {string}
  after: mut {string}
end

--- Where each whole run of backticks in a text starts, by its length, in order: read once, so a code span's
--- closer is found without reading the text again. A search starts just past a whole run or in other text, so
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

--- Where the first whole run of exactly `n` backticks at or after `from` starts, or nil.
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

local record Link
  label: string
  dest: string
  title: string
  stop: integer
end

local record Fence
  ind: integer
  ch: string
  n: integer
  info: string
end

local record Heading
  level: integer
  text: string
end

local record Marker
  bullet: boolean
  ch: string
  num: integer
  width: integer
  rest: string
end

-- Text escaped for its place as a template's slots are, with no safe value made for each run.
local esc: function(s: string): string = Slots.plain
local esc_attr: function(s: string): string = Slots.attr
local href: function(url: string): string = Slots.url

--- Line `i` of `lines`, "" past the end: a loop that checks `i` first reads it.
local function at(lines: {string}, i: integer): string
  return lines[i] or ""
end

local function trim(s: string): string
  local from = s:find("%S")
  if from == nil then return "" end
  local to = #s
  while s:find("^%s", to) do to = to - 1 end
  return s:sub(from, to)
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

--- A backslash escape of ASCII punctuation, taken out of `s`.
local function unescape(s: string): string
  local out = s:gsub("\\([%p])", "%1")
  return out
end

--- An autolink, `<https://...>`, and its URL.
local AUTOLINK <const> = "^<(%a[%w+.-]+:[^%s<>]*)>"

--- The link whose `[` is at `open` in `text`: `[label](dest "title")`, or nil. `runs` are `text`'s backtick runs.
local function scan_link(text: string, open: integer, runs: Runs): Link?
  local depth = 1
  local p = open + 1
  local limit = math.min(#text, open + MAX_PART)
  while p <= limit do
    local b = text:byte(p)
    if b == 92 then
      p = p + 2
    elseif b == 96 then
      -- A code span binds tighter than the link: a `]` inside one does
      -- not close the label (CommonMark 6.1).
      -- A run after a backslash starts past the escaped backtick; its closer is a whole run all the same.
      local n = #(text:match("^`+", p) or "`")
      local closer = next_run(runs, n, p + n)
      if closer == nil then
        p = p + n
      elseif closer + n - 1 > limit then
        -- The span closes past what is read of a label: the link is given up on, the span left to close.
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
  local label = text:sub(open + 1, p - 1)
  local q = p + 2
  local _, spaces = text:find("^[ \n]*", q)
  q = (spaces or (q - 1)) + 1
  local dest = ""
  if text:sub(q, q) == "<" then
    local close = text:find("[\\<>\n]", q + 1)
    while close ~= nil and text:sub(close, close) == "\\" and close - q <= MAX_PART do
      close = text:find("[\\<>\n]", close + (if is_punct(text:byte(close + 1)) then 2 else 1 end))
    end
    if close == nil or text:sub(close, close) ~= ">" or close - q > MAX_PART then return nil end
    dest = text:sub(q + 1, close - 1)
    q = close + 1
  else
    local depth_paren = 0
    local start = q
    while q <= #text and q - start <= MAX_PART do
      local b = text:byte(q) or 0
      if b <= 32 then break end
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
    dest = text:sub(start, q - 1)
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
  return { label = label, dest = unescape(dest), title = unescape(title), stop = after + 1 }
end

--- The bytes `from` to `to` of `all`, in which nothing is markup, as HTML with each time in it a `<time>`.
local function timed(all: string, from_byte: integer, to: integer): string
  local text = all:sub(from_byte, to)
  if text:find("%dT%d") == nil then return esc(text) end
  local out: mut {string} = {}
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
    -- One that is part of a longer word, as a file's name or a URL, is that word's.
    local start = from_byte + first - 1
    local before = all:sub(math.max(1, start - 4), start - 1)
    local after = if zone ~= nil then all:sub(from_byte + zone, from_byte + zone + 3) else "" end
    if zone ~= nil and before:find("[/=&?+%%@#.-]$") == nil and before:find("%w\\?_+$") == nil and
        after:find("^[/=&?+%%@#-]") == nil and after:find("^[.:]%w") == nil and after:find("^\\?_+%w") == nil then
      local time = text:sub(first, zone)
      table.insert(out, esc(text:sub(pos, first - 1)) .. '<time datetime="' .. time .. '">' .. time .. "</time>")
      pos = zone + 1
    end
    from = (zone or whole) + 1
  end
  return table.concat(out) .. esc(text:sub(pos))
end

--- The HTML of one run of inline text (no block structure in it). `in_link` is true inside a link's text,
--- where another link may not open and an image is only its text. `depth` is how many links' texts hold it: at
--- `MAX_DEPTH` a `[` is text.
local function inline(text: string, in_link: boolean, depth: integer): string
  local nodes: mut {string | Delimiter} = {}
  local pos = 1
  local len = #text
  local fails = 0
  local runs = runs_of(text)
  local function words(first: integer, last: integer): string
    return if in_link then esc(text:sub(first, last)) else timed(text, first, last) end
  end

  local function skip_spaces(from: integer): integer
    local _, e = text:find("^ *", from)
    return (e or (from - 1)) + 1
  end

  while pos <= len do
    local hit = text:find("[`\\*_~%[!<\n]", pos)
    if hit == nil then
      nodes[#nodes + 1] = words(pos, len)
      break
    end
    local c = text:sub(hit, hit)
    local seg = text:sub(pos, hit - 1)
    local began = pos
    pos = hit + 1
    if c == "\n" then
      local k = #seg
      while k > 0 and seg:byte(k) == 32 do k = k - 1 end
      nodes[#nodes + 1] = words(began, began + k - 1) .. (if #seg - k >= 2 then "<br>\n" else "\n" end)
      pos = skip_spaces(pos)
    else
      if seg ~= "" then nodes[#nodes + 1] = words(began, hit - 1) end
      if c == "\\" then
        local nx = text:sub(pos, pos)
        if nx == "\n" then
          nodes[#nodes + 1] = "<br>\n"
          pos = skip_spaces(pos + 1)
        elseif nx ~= "" and is_punct(nx:byte()) then
          nodes[#nodes + 1] = esc(nx)
          pos = pos + 1
        else
          nodes[#nodes + 1] = "\\"
        end
      elseif c == "`" then
        local ticks = text:match("^`+", hit) or "`"
        local n = #ticks
        pos = hit + n
        local found_at = next_run(runs, n, pos)
        local found_end = if found_at ~= nil then found_at + n - 1 else 0 end
        if found_at == nil then
          nodes[#nodes + 1] = ticks
        else
          local inner = text:sub(pos, found_at - 1):gsub("\n", " ")
          if inner:sub(1, 1) == " " and inner:sub(-1) == " " and inner:find("[^ ]") ~= nil then
            inner = inner:sub(2, -2)
          end
          nodes[#nodes + 1] = "<code>" .. esc(inner) .. "</code>"
          pos = found_end + 1
        end
      elseif c == "*" or c == "_" or c == "~" then
        local run = text:match("^%" .. c .. "+", hit) or c
        local n = #run
        pos = hit + n
        if c == "~" and n ~= 2 then
          nodes[#nodes + 1] = run
        else
          local before = if hit > 1 then text:byte(hit - 1) else nil end
          local after = text:byte(pos)
          local left = not is_space(after) and (not is_punct(after) or is_space(before) or is_punct(before))
          local right = not is_space(before) and (not is_punct(before) or is_space(after) or is_punct(after))
          local opens, closes = left, right
          if c == "_" then
            opens = left and (not right or is_punct(before))
            closes = right and (not left or is_punct(after))
          end
          nodes[#nodes + 1] = { ch = c, n = n, orig = n, open = opens, close = closes, before = {}, after = {} }
        end
      elseif (c == "!" and text:sub(pos, pos) == "[") or c == "[" then
        local open = if c == "!" then pos else hit end
        local link: Link? = nil
        if (c == "!" or not in_link) and fails < MAX_FAILS and depth < MAX_DEPTH then
          link = scan_link(text, open, runs)
          if link == nil then fails = fails + 1 end
        end
        if link == nil then
          nodes[#nodes + 1] = c
        else
          local label = inline(link.label, true, depth + 1)
          if c == "!" and in_link then
            nodes[#nodes + 1] = label
          else
            local shown = if label == "" then esc(link.dest) else label end
            local open_tag = '<a href="' .. href(link.dest) .. '"' ..
              (if link.title ~= "" then ' title="' .. esc_attr(link.title) .. '"' else "" end) ..
              ' rel="noopener noreferrer">'
            nodes[#nodes + 1] = open_tag .. shown .. "</a>"
          end
          pos = link.stop
        end
      elseif c == "<" then
        local url = text:match(AUTOLINK, hit)
        if url ~= nil then
          nodes[#nodes + 1] = if in_link then esc(url) else
            '<a href="' .. href(url) .. '" rel="noopener noreferrer">' .. esc(url) .. "</a>" end
          pos = hit + #url + 2
        else
          nodes[#nodes + 1] = "&lt;"
        end
      else
        nodes[#nodes + 1] = esc(c)
      end
    end
  end

  -- Emphasis: each closer takes the nearest opener of its character, as CommonMark's delimiter stack does.
  local stack: mut {Delimiter} = {}
  for _, d in ipairs(nodes) do
    if d is Delimiter then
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
          local tag = if d.ch == "~" then "del" elseif use == 2 then "strong" else "em" end
          table.insert(o.after, "<" .. tag .. ">")
          table.insert(d.before, "</" .. tag .. ">")
          o.n = o.n - use
          d.n = d.n - use
          while #stack > found do table.remove(stack) end
          if o.n == 0 then table.remove(stack) end
        end
      end
      if d.open and d.n > 0 then stack[#stack + 1] = d end
    end
  end

  local out: mut {string} = {}
  for _, d in ipairs(nodes) do
    if d is string then
      out[#out + 1] = d
    else
      table.insert(out, table.concat(d.before))
      table.insert(out, d.ch:rep(d.n))
      for i = #d.after, 1, -1 do
        local tag = d.after[i]
        if tag ~= nil then table.insert(out, tag) end
      end
    end
  end
  return table.concat(out)
end

--- `l` with the tabs among the spaces and `>` that start it as spaces, to 4-column stops.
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

--- The ATX heading of `l`, or nil.
local function atx(l: string): Heading?
  if indent(l) > 3 then return nil end
  local hashes, rest = l:match("^ *(#+)(.*)$")
  if hashes == nil or rest == nil or #hashes > 6 then return nil end
  if rest ~= "" and rest:find("^[ \t]") == nil then return nil end
  local text = trim(rest)
  -- A closing run of `#` goes when it is all the text or follows a blank.
  local stop = #text
  while text:byte(stop) == 35 do stop = stop - 1 end
  if stop == 0 or (stop < #text and text:find("^[ \t]", stop) ~= nil) then
    text = trim(text:sub(1, stop))
  end
  return { level = #hashes, text = text }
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
    -- A tab after the marker stops at the next 4-column stop, counted from the start of `l`: the line's at the
    -- top level, but inside a quote or an item the start of its text.
    -- TODO: count from the line's own start inside a quote or an item, so `- -\tfoo` gives its inner item the
    -- width CommonMark does (a column offset carried through Walk.blocks and list()).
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

local function split_cells(l: string): {string}
  local s = trim(l)
  if s:sub(1, 1) == "|" then s = s:sub(2) end
  if s:sub(-1) == "|" and s:sub(-2, -2) ~= "\\" then s = s:sub(1, -2) end
  local cells: mut {string} = {}
  local piece: mut {string} = {}
  local pos = 1
  while pos <= #s do
    local hit = s:find("[|\\]", pos)
    local before = s:sub(pos, (hit and (hit - 1)) or #s)
    piece[#piece + 1] = before
    if hit == nil then break end
    if s:sub(hit, hit) == "|" then
      cells[#cells + 1] = trim(table.concat(piece))
      piece = {}
      pos = hit + 1
    else
      local nx = s:sub(hit + 1, hit + 1)
      local kept = if nx == "|" then "|" else "\\" .. nx end
      piece[#piece + 1] = kept
      pos = hit + 2
    end
  end
  cells[#cells + 1] = trim(table.concat(piece))
  return cells
end

--- The alignment of each column of a table's delimiter row, or nil where `l` is not one.
local function table_aligns(l: string): {string}?
  if l:find("|", 1, true) == nil or l:find("^[%s|:%-]+$") == nil then return nil end
  local aligns: mut {string} = {}
  for _, cell in ipairs(split_cells(l)) do
    if cell:find("^:?%-+:?$") == nil then return nil end
    local left = cell:sub(1, 1) == ":"
    local right = cell:sub(-1) == ":"
    aligns[#aligns + 1] = if left and right then "center" elseif right then "right" elseif left then "left" else "" end
  end
  return aligns
end

local function code_class(info: string): string
  local lang = unescape(info:match("^[^ \t]+") or "")
  if lang == "" or #lang > 32 or lang:find("^[%w_+#.%-]+$") == nil then return "" end
  return ' class="language-' .. lang .. '"'
end

--- A paragraph's inline HTML: it has a `<p>` unless it is in a tight list's item.
local record Paragraph
  text: string
end

local record Walk
end

--- Whether line `l` may start a block in the middle of a paragraph.
local function interrupts(l: string): boolean
  if is_blank(l) or atx(l) ~= nil or open_fence(l) ~= nil or is_thematic(l) or quote_body(l) ~= nil then
    return true
  end
  local m = marker(l)
  return m ~= nil and m.rest ~= "" and (m.bullet or m.num == 1)
end

--- The list that begins at line `i` with marker `m`: its HTML and the next line.
local function list(lines: {string}, first: integer, depth: integer, start: Marker, padding: Padding): string, integer
  local items: mut {{string | Paragraph}} = {}
  local loose = false
  local i = first
  local m = start
  local n = #lines
  while true do
    local body: mut {string} = { m.rest }
    local width = m.width
    i = i + 1
    local blanks = 0
    while i <= n do
      local l = at(lines, i)
      if is_blank(l) then
        blanks = blanks + 1
        i = i + 1
      elseif indent(l) >= width and not (blanks > 0 and #body == 1 and body[1] == "") then
        for _ = 1, blanks do
          body[#body + 1] = ""
        end
        blanks = 0
        body[#body + 1] = l:sub(width + 1)
        i = i + 1
      else
        break
      end
    end
    local blocks, apart = Walk.blocks(body, depth + 1, padding)
    items[#items + 1] = blocks
    -- A blank line inside one block of an item, such as a list in it, leaves this list tight.
    if apart then loose = true end
    local nm = if i <= n and not is_thematic(at(lines, i)) then marker(at(lines, i)) else nil end
    if nm == nil or nm.bullet ~= m.bullet or nm.ch ~= m.ch then break end
    if blanks > 0 then loose = true end
    m = nm
  end
  local out: mut {string} = {}
  local tag = if start.bullet then "ul" else "ol" end
  out[1] = if not start.bullet and start.num ~= 1 then "<ol start=\"" .. tostring(start.num) .. "\">\n" else "<" .. tag .. ">\n" end
  for _, blocks in ipairs(items) do
    local html = Walk.html(blocks, not loose)
    out[#out + 1] = "<li>" .. (html:gsub("\n$", "")) .. "</li>\n"
  end
  out[#out + 1] = "</" .. tag .. ">\n"
  return table.concat(out), i
end

--- `text` of a summary, with the entities in it that a writer needs for any text.
local function plain(text: string): string
  return (text:gsub("&(%a+);", { lt = "<", gt = ">", amp = "&" }))
end

--- What stands behind the `<details>` that `l` begins with, and whether it is open; nil where `l` begins no folded part.
local function folds(l: string): string?, boolean
  local how, rest = l:match("^ ? ? ?<details( ?[a-z]*)>[ \t]*(.-)[ \t]*$")
  if rest == nil or (how ~= "" and how ~= " open") then return nil, false end
  if rest ~= "" and rest:find("^<summary>.*</summary>$") == nil then return nil, false end
  return rest, how ~= ""
end

--- The line of the `</details>` for each line that begins a folded part, where it has one. A line in a fence is neither,
--- nor is one in a list's item, whose blocks are walked by themselves.
local function folded(lines: {string}): {integer: integer}
  local ends: mut {integer: integer} = {}
  local open: mut {integer} = {}
  local fence: Fence? = nil
  local item = 0
  for i, l in ipairs(lines) do
    if fence ~= nil then
      if closes_fence(l, fence) then fence = nil end
      continue
    end
    if item > 0 and (is_blank(l) or indent(l) >= item) then continue end
    local m = if is_thematic(l) then nil else marker(l) end
    item = if m ~= nil then m.width else 0 end
    if l:find("^ ? ? ?</details>[ \t]*$") ~= nil then
      local start = table.remove(open)
      if start ~= nil then ends[start] = i end
    elseif folds(l) ~= nil then
      open[#open + 1] = i
    else
      fence = open_fence(l)
    end
  end
  return ends
end

--- The HTML of `blocks`, those of a tight list's item or others.
function Walk.html(blocks: {string | Paragraph}, tight: boolean): string
  local out: mut {string} = {}
  for _, block in ipairs(blocks) do
    if block is string then
      out[#out + 1] = block
    else
      out[#out + 1] = if tight then block.text .. "\n" else "<p>" .. block.text .. "</p>\n" end
    end
  end
  return table.concat(out)
end

--- The blocks of the lines of a document or of a container's body, whose tables draw on the document's `padding`, and
--- whether a blank line stands between two of them.
function Walk.blocks(lines: {string}, depth: integer, padding: Padding): {string | Paragraph}, boolean
  local out: mut {string | Paragraph} = {}
  local apart = false
  local i = 1
  local n = #lines
  local ends: {integer: integer} = if depth < MAX_DEPTH then folded(lines) else {} end
  while i <= n do
    local l = at(lines, i)
    local fence = open_fence(l)
    local stop = ends[i]
    local heading = atx(l)
    local quoted = quote_body(l)
    local m = if depth < MAX_DEPTH and quoted == nil and not is_thematic(l) then marker(l) else nil end
    if not is_blank(l) and #out > 0 and is_blank(at(lines, i - 1)) then apart = true end
    if is_blank(l) then
      i = i + 1
    elseif stop ~= nil then
      local summary, open = folds(l)
      i = i + 1
      if summary == "" and i < stop then
        summary = at(lines, i):match("^[ \t]*(<summary>.*</summary>)[ \t]*$")
        if summary ~= nil then i = i + 1 end
      end
      local head = (summary or ""):match("^<summary>(.*)</summary>$")
      local body: mut {string} = {}
      for j = i, stop - 1 do
        table.insert(body, at(lines, j))
      end
      out[#out + 1] = (if open then "<details open>\n" else "<details>\n" end) ..
        (if head ~= nil then "<summary>" .. esc(plain(trim(head))) .. "</summary>\n" else "" end) ..
        Walk.html(Walk.blocks(body, depth + 1, padding), false) .. "</details>\n"
      i = stop + 1
    elseif fence ~= nil then
      local body: mut {string} = {}
      i = i + 1
      while i <= n and not closes_fence(at(lines, i), fence) do
        local line = at(lines, i)
        body[#body + 1] = line:sub(math.min(indent(line), fence.ind) + 1)
        i = i + 1
      end
      i = i + 1
      out[#out + 1] = "<pre><code" .. code_class(fence.info) .. ">" ..
        (if #body > 0 then esc(table.concat(body, "\n") .. "\n") else "" end) .. "</code></pre>\n"
    elseif indent(l) >= 4 then
      local body: mut {string} = {}
      while i <= n and (is_blank(at(lines, i)) or indent(at(lines, i)) >= 4) do
        body[#body + 1] = at(lines, i):sub(5)
        i = i + 1
      end
      while #body > 0 and is_blank(body[#body]) do table.remove(body) end
      out[#out + 1] = "<pre><code>" .. esc(table.concat(body, "\n") .. "\n") .. "</code></pre>\n"
    elseif heading ~= nil then
      local tag = "h" .. tostring(heading.level)
      out[#out + 1] = "<" .. tag .. ">" .. inline(heading.text, false, 0) .. "</" .. tag .. ">\n"
      i = i + 1
    elseif is_thematic(l) then
      out[#out + 1] = "<hr>\n"
      i = i + 1
    elseif depth < MAX_DEPTH and quoted ~= nil then
      local body: mut {string} = {}
      while i <= n do
        local q = quote_body(at(lines, i))
        if q == nil then break end
        body[#body + 1] = q
        i = i + 1
      end
      out[#out + 1] = "<blockquote>\n" .. Walk.html(Walk.blocks(body, depth + 1, padding), false) .. "</blockquote>\n"
    elseif m ~= nil then
      local html, next_line = list(lines, i, depth, m, padding)
      out[#out + 1] = html
      i = next_line
    else
      local aligns = if i < n and l:find("|", 1, true) ~= nil then table_aligns(at(lines, i + 1)) else nil end
      local head: {string} = if aligns ~= nil then split_cells(l) else {} end
      if aligns ~= nil and #head == #aligns then
        local rows: mut {string} = { "<table>\n<thead>\n<tr>\n" }
        local function row(cells: {string}, cell: string)
          for c = 1, #aligns do
            if c > #cells then
              if padding.left <= 0 then break end
              padding.left = padding.left - 1
            end
            local a = aligns[c] or ""
            local content = inline(cells[c] or "", false, 0)
            rows[#rows + 1] = "<" .. cell .. (if a ~= "" then ' align="' .. a .. '"' else "" end) .. ">" ..
              content .. "</" .. cell .. ">\n"
          end
        end
        row(head, "th")
        rows[#rows + 1] = "</tr>\n</thead>\n"
        i = i + 2
        local opened = false
        while i <= n and ends[i] == nil and not interrupts(at(lines, i)) do
          if not opened then rows[#rows + 1] = "<tbody>\n" end
          opened = true
          rows[#rows + 1] = "<tr>\n"
          row(split_cells(at(lines, i)), "td")
          rows[#rows + 1] = "</tr>\n"
          i = i + 1
        end
        if opened then rows[#rows + 1] = "</tbody>\n" end
        rows[#rows + 1] = "</table>\n"
        out[#out + 1] = table.concat(rows)
      else
        local para: mut {string} = { (l:gsub("^ +", "")) }
        local setext = 0
        i = i + 1
        while i <= n do
          local nx = at(lines, i)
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
          para[#para + 1] = (nx:gsub("^ +", ""))
          i = i + 1
        end
        local text = inline(trim(table.concat(para, "\n")), false, 0)
        if setext > 0 then
          local tag = "h" .. tostring(setext)
          out[#out + 1] = "<" .. tag .. ">" .. text .. "</" .. tag .. ">\n"
        else
          local paragraph: Paragraph = { text = text }
          out[#out + 1] = paragraph
        end
      end
    end
  end
  return out, apart
end

--- `text` with a NUL made U+FFFD and each line break (`\r\n` or `\r`) a `\n`; `text` itself, uncopied, where it has none.
local function cleaned(text: string): string
  if text:find("[%z\r]") == nil then return text end
  return (text:gsub("%z", "\u{FFFD}"):gsub("\r\n?", "\n"))
end

--- The lines of `text`, one to a line break (`\n`, `\r\n` or `\r`), with a NUL made U+FFFD and leading tabs made spaces.
local function lines_of(text: string): {string}
  local clean = cleaned(text)
  local lines: mut {string} = {}
  if clean:sub(-1) ~= "\n" then clean = clean .. "\n" end
  for l in clean:gmatch("([^\n]*)\n") do
    lines[#lines + 1] = detab(l)
  end
  return lines
end

--- `text` as HTML blocks, safe to put in a page as it is.
---
--- Each block ends with a newline. Nothing in `text` can add an element,
--- an attribute or a script the dialect does not make (see the module's
--- text). The work is linear in `#text`. `text`: Markdown, UTF-8.
function Markdown.html(text: string): Html.SafeHtml
  return Html.trust(Walk.html(Walk.blocks(lines_of(text), 0, { left = MAX_PADDING }), false))
end

--- `text` as inline HTML alone, with no `<p>` and no block: for a title, a
--- label or one line of a table. A `#` or a `>` at its start is text.
--- Line breaks in `text` stay line breaks. `text`: Markdown, UTF-8.
function Markdown.inline(text: string): Html.SafeHtml
  return Html.trust(inline(trim(cleaned(text)), false, 0))
end

return Markdown
