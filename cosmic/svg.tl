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
--- A node is either an element (with a name, attributes and children) or a group of nodes written in order
--- ([`Svg.all`]). An element accepts a group in place of a single child, such as a list from a loop or [`Svg.none`]
--- when there is nothing to draw. An attribute's value is a string or a number formatted with [`Svg.num`]. Attributes
--- are written in name order, so identical trees produce identical text. An empty element is written with an end tag
--- (`<circle ...></circle>`), which both HTML and XML accept.
---
--- Text and attribute values are escaped as they are written. Invalid UTF-8 bytes and characters XML cannot hold
--- (control characters, U+FFFE and U+FFFF) are written as U+FFFD. An invalid XML element or attribute name raises,
--- and so does a non-finite number. Both are program errors and cannot be written.
---
--- Names and their meanings belong to the program. An attribute such as `href` or `onload`, or an element such as
--- `<script>`, acts as it would in any page. Put external values only where they are displayed, never where they are
--- run or followed unchecked.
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

--- Returns `x` as text: an integer below 1e15 with no decimal point, or the fewest digits (15 to 17, as C's `%g`
--- writes them) that read back as `x`. Raises if `x` is not finite.
function Svg.num(x: number): string
  if x ~= x or x == math.huge or x == -math.huge then
    error("svg: " .. tostring(x) .. " is not a number an attribute can hold", 2)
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

--- Returns `pattern` with each `{}` replaced by the next value in `...`. Numbers are formatted with [`Svg.num`], and
--- strings are inserted as is. For path data and transforms: `Svg.f("M{} {} L{} {}", x, y, x + 10, y)`. Raises if the
--- number of values does not match the number of `{}`.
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

--- Returns the element `name` with `attrs` and child nodes `...`. Raises if `name` is not a valid XML name.
function Svg.el(name: string, attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  if name:find(NAME) == nil then
    error("svg: " .. string.format("%q", name) .. " is not an element name", 2)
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

--- Returns a group node that writes the nodes of `list` in order.
function Svg.all(list: {Svg.Node}): Svg.Node
  local kids: mut {Svg.Node} = {}
  for _, kid in ipairs(list) do
    kids[#kids + 1] = kid
  end
  return { name = "", attrs = {}, kids = kids }
end

--- Returns an empty group node, for places where there is nothing to draw.
function Svg.none(): Svg.Node
  return Svg.all({})
end

--- Calls `f` on each item of `list` and its 1-based index, and returns the results combined with [`Svg.all`].
function Svg.map<T>(list: {T}, f: function(T, integer): Svg.Node): Svg.Node
  local out: mut {Svg.Node} = {}
  for i, v in ipairs(list) do
    local node = f(v, i)
    out[#out + 1] = node
  end
  return Svg.all(out)
end

--- Returns a `<g>` element with `attrs` and child nodes `...`.
function Svg.g(attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  return Svg.el("g", attrs, ...)
end

--- Returns a `<g transform="translate(x y)">` element around `...`, moving them by (x, y).
function Svg.translate(x: number, y: number, ...: Svg.Node): Svg.Node
  return Svg.el("g", { transform = Svg.f("translate({} {})", x, y) }, ...)
end

--- Returns a new table with `attrs` and `more`, where `more` overrides `attrs`.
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

--- Returns a `<rect>` element at (x, y) with width `w`, height `h`, and `more` attributes (`fill`, `rx`, ...).
function Svg.rect(x: number, y: number, w: number, h: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("rect", merged({ x = x, y = y, width = w, height = h }, more))
end

--- Returns a `<circle>` element centered at (cx, cy) with radius `r` and `more` attributes.
function Svg.circle(cx: number, cy: number, r: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("circle", merged({ cx = cx, cy = cy, r = r }, more))
end

--- Returns an `<ellipse>` element centered at (cx, cy) with radii `rx` and `ry`, and `more` attributes.
function Svg.ellipse(cx: number, cy: number, rx: number, ry: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("ellipse", merged({ cx = cx, cy = cy, rx = rx, ry = ry }, more))
end

--- Returns a `<line>` element from (x1, y1) to (x2, y2) with `more` attributes (`stroke`, ...).
function Svg.line(x1: number, y1: number, x2: number, y2: number, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("line", merged({ x1 = x1, y1 = y1, x2 = x2, y2 = y2 }, more))
end

--- Returns a `<path>` element with path data `d` (such as from [`Svg.f`]) and `more` attributes.
function Svg.path(d: string, more?: {string: Svg.Value}): Svg.Node
  return Svg.el("path", merged({ d = d }, more))
end

--- Returns a `<text>` element at (x, y) containing `words`, with `more` attributes. `y` is the baseline.
function Svg.text(x: number, y: number, words: string, more?: {string: Svg.Value}): Svg.Node
  local node = Svg.el("text", merged({ x = x, y = y }, more))
  node.text = words
  return node
end

--- Returns an `<svg>` element with `width`, `height`, a matching `viewBox`, and child nodes `...`. `attrs` overrides
--- these defaults (for example, a custom `viewBox`).
function Svg.svg(width: number, height: number, attrs?: {string: Svg.Value}, ...: Svg.Node): Svg.Node
  local base: {string: Svg.Value} = { xmlns = "http://www.w3.org/2000/svg", width = width, height = height,
    viewBox = Svg.f("0 0 {} {}", width, height) }
  return Svg.el("svg", merged(base, attrs), ...)
end

local CONTROL <const> = "[\0-\8\11\12\14-\31]"

--- Returns `s` with each invalid UTF-8 byte and each XML-disallowed character replaced by U+FFFD.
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
    error("svg: " .. string.format("%q", node.name) .. " is not an element name", 0)
  end
  o[#o + 1] = "<" .. node.name
  local names: mut {string} = {}
  for name in pairs(node.attrs) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if name:find(NAME) == nil then
      error("svg: " .. string.format("%q", name) .. " is not an attribute name", 0)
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

--- Returns `node` rendered as SVG text. Raises if a name is not a valid XML name, a number is not finite, or a group
--- has text or attributes.
function Svg.render(node: Svg.Node): string
  local out: mut {string} = {}
  write(node, out)
  return table.concat(out)
end

--- Returns `node` rendered as HTML that a page can hold. An `<svg>` element in HTML is SVG, and every text and
--- attribute value is escaped. What element and attribute names do is not checked: that is the caller's
--- responsibility.
function Svg.html(node: Svg.Node): Html.SafeHtml
  return Html.trust(Svg.render(node))
end

return Svg
