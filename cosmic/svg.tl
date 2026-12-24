--- SVG made as a tree of nodes in code and written out as text: for a
--- picture, a chart or an icon that a server draws from data and puts in
--- a page.
---
---     local Svg = require("cosmic.svg")
---     local picture = Svg.svg(120, 80, nil,
---       Svg.rect(0, 0, 120, 80, { fill = "#f4efe6" }),
---       Svg.translate(60, 40, Svg.circle(0, 0, 20, { fill = "#e8907f" })))
---     local html = Svg.html(picture)
---
--- A node is an element, its name, attributes and what it holds, or a
--- group of nodes written one after another ([`Svg.all`]), which an
--- element takes in place of one child: a list made by a loop, or
--- [`Svg.none`] where there is nothing to draw. An attribute's value is a
--- string or a number, a number written as [`Svg.num`] writes it.
--- Attributes are written in name order, so the same tree is the same
--- text, and an element with nothing in it is written with an end tag
--- (`<circle ...></circle>`), which both HTML and XML read.
---
--- Text and attribute values are escaped as they are written, and a
--- byte that is no UTF-8, or a character XML cannot hold (a control one,
--- U+FFFE or U+FFFF), is written as U+FFFD. A name (of an element or an attribute) that is no
--- XML name raises, as does a number that is not finite: both are the
--- program's mistake, and neither can be written.
---
--- Names and what they mean are the program's: an attribute such as
--- `href` or `onload`, or an element such as `<script>`, acts as it
--- would in any page, so a value from outside goes only where it is
--- shown, never where it is run or followed unchecked.
--- @public

local raw = require("internal.cosmic.xml")
local Html = require("cosmic.html")

local record Svg
  --- An attribute's value.
  type Value = string | number

  --- An element, or, where `name` is "", the nodes of `kids` written one
  --- after another.
  record Node
    --- The element's name, "" for a group.
    name: string
    --- Its attributes by name.
    attrs: mut {string: Value}
    --- What it holds, in order.
    kids: mut {Node}
    --- Its text (a `<text>`'s words), written before `kids`. A group
    --- holds neither text nor attributes.
    mut text?: string
  end

end

local NAME <const> = "^[%a_][%w_.:-]*$"

--- `x` as text: an integer below 1e15 with no point, else the fewest
--- digits (of 15 to 17, as C's `%g` writes them) that read back as `x`.
--- Raises for a number that is not finite.
function Svg.num(x: number): string
  if x ~= x or x == math.huge or x == -math.huge then
    error("svg: " .. tostring(x) .. " is no number an attribute can hold", 2)
  end
  if math.abs(x) < 1e15 and x == math.floor(x) then
    return ("%d"):format(math.floor(x))
  end
  local s = ("%.15g"):format(x)
  if tonumber(s) == x then return s end
  s = ("%.16g"):format(x)
  if tonumber(s) == x then return s end
  return ("%.17g"):format(x)
end

--- `pattern` with each `{}` in it the next of `...`: a number as
--- [`Svg.num`] writes it, a string as it is. For path data and
--- transforms: `Svg.f("M{} {} L{} {}", x, y, x + 10, y)`. Raises when
--- the count of values is not the count of `{}`.
function Svg.f(pattern: string, ...: Svg.Value): string
  local args = table.pack(...)
  local _, holes = pattern:gsub("{}", "")
  if holes ~= args.n then
    error("svg: " .. string.format("%q", pattern) .. " has " .. tostring(holes) .. " {} for " ..
        tostring(args.n) .. " given", 2)
  end
  local i = 0
  return (pattern:gsub("{}", function(): string
    i = i + 1
    local v = args[i]
    if v is number then return Svg.num(v) end
    return tostring(v)
  end))
end

--- The element `name` with `attrs` and the nodes of `...` in it. Raises
--- for a name that is no XML name.
function Svg.el(name: string, attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  if name:find(NAME) == nil then
    error("svg: " .. string.format("%q", name) .. " is no element name", 2)
  end
  local own: mut {string: Svg.Value} = {}
  for k, v in pairs(attrs or {}) do
    own[k] = v
  end
  local kids: mut {Svg.Node} = {}
  for _, kid in ipairs({ ... }) do
    kids[#kids + 1] = kid
  end
  return { name = name, attrs = own, kids = kids }
end

--- The nodes of `list` as one node, written one after another.
function Svg.all(list: {Svg.Node}): Svg.Node
  local kids: mut {Svg.Node} = {}
  for _, kid in ipairs(list) do
    kids[#kids + 1] = kid
  end
  return { name = "", attrs = {}, kids = kids }
end

--- A group of nothing: what an element is given where there is nothing
--- to draw.
function Svg.none(): Svg.Node
  return Svg.all({})
end

--- `f` of each of `list` and its place in it (from 1), as [`Svg.all`].
function Svg.map<T>(list: {T}, f: function(T, integer): Svg.Node): Svg.Node
  local out: mut {Svg.Node} = {}
  for i, v in ipairs(list) do
    local node = f(v, i)
    out[#out + 1] = node
  end
  return Svg.all(out)
end

--- A `<g>` with `attrs` around `...`. Returns the group element.
function Svg.g(attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  return Svg.el("g", attrs, ...)
end

--- `...` moved by (x, y): a `<g transform="translate(x y)">`. Returns
--- the group element.
function Svg.translate(x: number, y: number, ...: Svg.Node): Svg.Node
  return Svg.el("g", { transform = Svg.f("translate({} {})", x, y) }, ...)
end

--- `attrs` and `more` in one table, `more` over `attrs`.
local function merged(attrs: {string: Svg.Value}, more: {string: Svg.Value}?): {string: Svg.Value}
  local out: mut {string: Svg.Value} = {}
  for k, v in pairs(attrs) do
    out[k] = v
  end
  for k, v in pairs(more or {}) do
    out[k] = v
  end
  return out
end

--- A `<rect>` at (x, y), `w` by `h`, with `more` attributes (`fill`,
--- `rx`, ...).
function Svg.rect(x: number, y: number, w: number, h: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("rect", merged({ x = x, y = y, width = w, height = h }, more))
end

--- A `<circle>` about (cx, cy) of radius `r`, with `more` attributes.
--- `cx`: centre, across. `cy`: centre, down.
function Svg.circle(cx: number, cy: number, r: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("circle", merged({ cx = cx, cy = cy, r = r }, more))
end

--- An `<ellipse>`: a circle stretched, `rx` across and `ry` down from
--- its middle (cx, cy), with `more` attributes. `cx`: middle, left to
--- right. `cy`: middle, top to bottom.
function Svg.ellipse(cx: number, cy: number, rx: number, ry: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("ellipse", merged({ cx = cx, cy = cy, rx = rx, ry = ry }, more))
end

--- A `<line>` from (x1, y1) to (x2, y2), with `more` attributes
--- (`stroke`, ...). `x1`: start, across. `y1`: start, down. `x2`: end,
--- across. `y2`: end, down.
function Svg.line(x1: number, y1: number, x2: number, y2: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("line", merged({ x1 = x1, y1 = y1, x2 = x2, y2 = y2 }, more))
end

--- A `<path>` along `d` (path data, as [`Svg.f`] makes it), with `more`
--- attributes.
function Svg.path(d: string, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("path", merged({ d = d }, more))
end

--- A `<text>` at (x, y) saying `words`, with `more` attributes. `y`:
--- down, to the baseline.
function Svg.text(x: number, y: number, words: string, more?: {string: Svg.Value}): Svg.Node
  local node = Svg.el("text", merged({ x = x, y = y }, more))
  node.text = words
  return node
end

--- The `<svg>` element of a picture `width` by `height`, its `viewBox`
--- the same, with `attrs` (over these, a `viewBox` of its own say) and
--- `...` in it.
function Svg.svg(width: number, height: number, attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  local base: {string: Svg.Value} = { xmlns = "http://www.w3.org/2000/svg", width = width, height = height,
    viewBox = Svg.f("0 0 {} {}", width, height) }
  return Svg.el("svg", merged(base, attrs), ...)
end

local CONTROL <const> = "[\0-\8\11\12\14-\31]"

--- `s` with each byte that is no UTF-8, and each character XML
--- cannot hold, as U+FFFD.
local function clean(s: string): string
  if raw.carried(s) then return s end
  local out: mut {string} = {}
  local i = 1
  while i <= #s do
    local _, bad = utf8.len(s, i)
    if bad == nil then
      out[#out + 1] = s:sub(i)
      break
    end
    out[#out + 1] = s:sub(i, bad - 1)
    out[#out + 1] = "\u{FFFD}"
    i = bad + 1
  end
  local text = table.concat(out):gsub(CONTROL, "\u{FFFD}")
  return (text:gsub("\xEF\xBF[\xBE\xBF]", "\u{FFFD}"))
end

local function write(node: Svg.Node, o: mut {string})
  if node.name == "" then
    if node.text ~= nil or next(node.attrs) ~= nil then
      error("svg: a group holds neither text nor attributes", 0)
    end
    for _, kid in ipairs(node.kids) do
      write(kid, o)
    end
    return
  end
  if node.name:find(NAME) == nil then
    error("svg: " .. string.format("%q", node.name) .. " is no element name", 0)
  end
  o[#o + 1] = "<" .. node.name
  local names: mut {string} = {}
  for name in pairs(node.attrs) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if name:find(NAME) == nil then
      error("svg: " .. string.format("%q", name) .. " is no attribute name", 0)
    end
    local v = assert(node.attrs[name])
    -- A number is written with nothing to escape.
    local s = if v is number then Svg.num(v) else raw.escape_attribute(clean(v)) end
    o[#o + 1] = " " .. name .. '="' .. s .. '"'
  end
  o[#o + 1] = ">"
  local text = node.text
  if text ~= nil then
    local said = raw.escape_text(clean(text))
    o[#o + 1] = said
  end
  for _, kid in ipairs(node.kids) do
    write(kid, o)
  end
  o[#o + 1] = "</" .. node.name .. ">"
end

--- `node` written as text. Raises for a name that is no XML name, a
--- number that is not finite, or a group given text or attributes.
function Svg.render(node: Svg.Node): string
  local out: mut {string} = {}
  write(node, out)
  return table.concat(out)
end

--- `node` written as text, as HTML a page can hold: an `<svg>` element in
--- HTML is SVG, and every text and value in it was escaped (what names
--- do is the program's, as the module says).
function Svg.html(node: Svg.Node): Html.SafeHtml
  return Html.trust(Svg.render(node))
end

return Svg
