--- What a person draws over the windows of the desktop, as the file `marks.svg`: a line of it for each mark, with a title that
--- says in words what the mark is on, for who does not see. An agent or a program may write the file too, and what it draws shows
--- as well. The page draws no markup of it, only the shapes that [`Marks.read`] knows.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")
local Svg = require("cosmic.svg")
local Xml = require("cosmic.xml")

local type Object = {string: Json.Value}

local record Marks
  --- A mark: what is drawn, from the left upper corner of the window that it is on, or of the desktop.
  record Mark
    --- The window, or none for one on the desktop itself.
    window?: string
    --- Where that corner was on the desktop as it was drawn.
    x: number
    y: number
    --- How far the window's text was scrolled then, for one on the text; none for one on the window's frame.
    left?: number
    top?: number
    --- What it is, in words.
    says?: string
    shapes: {Svg.Node}
  end

  --- A word that is seen near a mark, and its place, as that of the mark.
  record Word
    text: string
    x: number
    y: number
    width: number
    height: number
    --- Its window, and that one's title.
    window: string
    title: string
    --- Its line in a file.
    line?: integer
  end

  --- What the person drew just now.
  record Drawn
    window?: string
    --- The title of that window.
    title?: string
    x: number
    y: number
    left?: number
    top?: number
    --- How wide the line is, or how high the letters of a note are.
    size?: number
    --- The line of the pen, x and y in turn; for a note the place where it begins.
    points: {number}
    --- What they typed there.
    note?: string
    --- The words in and around it, in the order that they are read.
    words: {Word}
  end
end

--- The color of a pen, one of the desktop's own.
local INK <const> = "#ffde80"
local MARKS_MOST <const> = 2000
local SHAPES_MOST <const> = 5000
local SAID_MOST <const> = 200
--- How far from a mark a word may be, in pixels, to be what it is about.
local NEAR <const> = 60

--- The shapes that the page draws, and what stands in each beside the common attributes.
local SHAPES <const>: {string: {string}} = {
  path = { "d" }, line = { "x1", "y1", "x2", "y2" }, polyline = { "points" }, polygon = { "points" }, rect = { "x", "y", "width", "height", "rx" },
  circle = { "cx", "cy", "r" }, ellipse = { "cx", "cy", "rx", "ry" }, text = { "x", "y", "font-size" },
}
local PAINT <const> = { "stroke", "fill", "stroke-width", "opacity" }

--- Whether `value` may stand in the attribute `name`: a number, a path or a color, and no address of anything.
local function fits(name: string, value: string): boolean
  if name == "d" then return value:find("^[%a%d%s,.+-]*$") ~= nil end
  if name == "points" then return value:find("^[%d%s,.e+-]*$") ~= nil end
  if name == "stroke" or name == "fill" then
    return value:find("^#%x+$") ~= nil or value:find("^%a+$") ~= nil
  end
  return value:find("^-?[%d.]+$") ~= nil and tonumber(value) ~= nil
end

--- The shapes in `element`, which has `paint` from what it is in, put into `out`.
local function shapes_of(element: Xml.Element, paint: {string: string}, out: mut {Svg.Node})
  local own: mut {string: string} = {}
  for _, name in ipairs(PAINT) do
    local value = element.attributes[name]
    if value == nil or not fits(name, value) then value = paint[name] end
    if value ~= nil then own[name] = value end
  end
  local names = SHAPES[element.name]
  if names == nil then
    if element.name == "g" or element.name == "svg" then
      for _, one in ipairs(Xml.children(element)) do
        shapes_of(one, own, out)
      end
    end
    return
  end
  local words = element.name == "text"
  local attrs: mut {string: Svg.Value} = if words then { fill = INK, ["font-size"] = "18" } else { stroke = INK, fill = "none", ["stroke-width"] = "3" } end
  for name, value in pairs(own) do
    attrs[name] = value
  end
  for _, name in ipairs(names) do
    local value = element.attributes[name]
    if value ~= nil and fits(name, value) then attrs[name] = value end
  end
  local node = Svg.el(element.name, attrs)
  if words then node.text = Xml.text(element) end
  out[#out + 1] = node
end

--- The two numbers in `text`, or none.
local function pair(text: string?): (number?, number?)
  local x, y = (text or ""):match("(-?[%d.]+)[%s,]+(-?[%d.]+)")
  return tonumber(x), tonumber(y)
end

--- The marks in the text of the file, "" for none. Of a `transform` it reads the `translate` of a mark as a whole. nil and a
--- [`Failure`] where it is no XML, or holds too much.
function Marks.read(text: string): ({Marks.Mark}) | (nil, Failure)
  local out: mut {Marks.Mark} = {}
  if String.trim(text) == "" then return out end
  local root, why = Xml.tree(text, { local_names = true })
  if root == nil then return nil, why end
  local count = 0
  for _, element in ipairs(Xml.children(root)) do
    local shapes: mut {Svg.Node} = {}
    shapes_of(element, {}, shapes)
    count = count + #shapes
    -- A part of it would be written over the whole.
    if #out >= MARKS_MOST or count > SHAPES_MOST then
      return nil, Failure.new("it holds more than the desktop draws")
    end
    if #shapes > 0 then
      local moved = (element.attributes["transform"] or ""):match("^translate%(([^()]*)%)$")
      local x, y = pair(moved)
      -- With one number it goes to the side alone.
      if x == nil and moved ~= nil then x = tonumber(moved) end
      local left, top = pair(element.attributes["data-scroll"])
      local says = Xml.child(element, "title")
      out[#out + 1] = { window = element.attributes["data-window"], x = x or 0, y = y or 0, left = left, top = top,
        says = if says ~= nil then Xml.text(says) else nil end, shapes = shapes }
    end
  end
  return out
end

--- The line of the file for `mark`.
local function line_of(mark: Marks.Mark): string
  local attrs: mut {string: Svg.Value} = { transform = Svg.f("translate({} {})", mark.x, mark.y) }
  if mark.window ~= nil then attrs["data-window"] = mark.window end
  if mark.left ~= nil and mark.top ~= nil then
    attrs["data-scroll"] = Svg.f("{} {}", mark.left, mark.top)
  end
  local group = Svg.g(attrs)
  if mark.says ~= nil then
    local title = Svg.el("title")
    title.text = mark.says
    group.kids[1] = title
  end
  for _, shape in ipairs(mark.shapes) do
    group.kids[#group.kids + 1] = shape
  end
  return Svg.render(group)
end

--- The file that holds `marks`, a picture as large as the desktop, `width` by `height`.
function Marks.write(marks: {Marks.Mark}, width: number, height: number): string
  local out: mut {string} = { Svg.f('<svg xmlns="http://www.w3.org/2000/svg" width="{}" height="{}" font-family="sans-serif" stroke-linecap="round" stroke-linejoin="round">', width, height) }
  for _, mark in ipairs(marks) do
    out[#out + 1] = line_of(mark)
  end
  out[#out + 1] = "</svg>\n"
  return table.concat(out, "\n")
end

--- What a line of the pen is, by its points alone.
local record Line
  points: {number}
  left: number
  top: number
  right: number
  bottom: number
  --- from one corner of what it covers to the other, how long it is, and how far its ends are apart
  across: number
  long: number
  apart: number
end

local function far(x: number, y: number): number
  return math.sqrt(x * x + y * y)
end

--- The point `i` of `points`, from 1.
local function at(points: {number}, i: integer): (number, number)
  return points[2 * i - 1] or 0, points[2 * i] or 0
end

local function measured(points: {number}): Line
  local x, y = at(points, 1)
  local left, top, right, bottom, long = x, y, x, y, 0.0
  local from_x, from_y = x, y
  for i = 2, #points // 2 do
    local to_x, to_y = at(points, i)
    long = long + far(to_x - x, to_y - y)
    x, y = to_x, to_y
    left, top, right, bottom = math.min(left, x), math.min(top, y), math.max(right, x), math.max(bottom, y)
  end
  return { points = points, left = left, top = top, right = right, bottom = bottom, across = far(right - left, bottom - top), long = long, apart = far(x - from_x, y - from_y) }
end

--- Whether the point is inside of `line`, closed.
local function inside(line: Line, x: number, y: number): boolean
  local is, count = false, #line.points // 2
  local from_x, from_y = at(line.points, count)
  for i = 1, count do
    local to_x, to_y = at(line.points, i)
    if (from_y > y) ~= (to_y > y) and x < ((to_x - from_x) * (y - from_y)) / (to_y - from_y) + from_x then
      is = not is
    end
    from_x, from_y = to_x, to_y
  end
  return is
end

--- The `words` for which `is` holds, by their middles.
local function those(words: {Marks.Word}, is: function(word: Marks.Word, x: number, y: number): boolean): {Marks.Word}
  local out: mut {Marks.Word} = {}
  for _, word in ipairs(words) do
    if is(word, word.x + word.width / 2, word.y + word.height / 2) then out[#out + 1] = word end
  end
  return out
end

--- The window `id` as the words of a mark name it.
local function named(id: string, title: string): string
  return "window " .. id .. (if title ~= "" then " (" .. title .. ")" else "" end)
end

--- `words` in quotes, with where they are: a text for each window.
local function quoted(words: {Marks.Word}): string
  local out: mut {string} = {}
  local i = 1
  while i <= #words do
    local first = assert(words[i])
    local said: mut {string} = {}
    local last = first
    while i <= #words do
      local word = assert(words[i])
      if word.window ~= first.window then break end
      if #said > 0 then
        said[#said + 1] = if word.y > last.y + last.height / 2 then " / " else " " end
      end
      said[#said + 1] = word.text
      last, i = word, i + 1
    end
    local from, to = first.line, last.line
    out[#out + 1] = '"' .. String.cut(table.concat(said), SAID_MOST) .. '" in ' .. named(first.window, first.title) ..
      (if from == nil or to == nil then "" elseif from == to then ", line " .. tostring(from) else ", lines " .. tostring(from) .. " to " .. tostring(to) end)
  end
  return table.concat(out, " and ")
end

--- The word nearest to the point, no further than [`NEAR`], in quotes with where it is, or nil.
local function nearest(words: {Marks.Word}, x: number, y: number): string?
  local best: Marks.Word? = nil
  local least: number = NEAR
  for _, word in ipairs(words) do
    local gap = far(math.max(word.x - x, 0, x - word.x - word.width), math.max(word.y - y, 0, y - word.y - word.height))
    if gap < least then best, least = word, gap end
  end
  return if best ~= nil then quoted({ best }) else nil end
end

--- What the person drew, in words.
function Marks.told(drawn: Marks.Drawn): string
  local line, words = measured(drawn.points), drawn.words
  local x, y = at(drawn.points, 1)
  local window = drawn.window
  local where = (if window ~= nil then " in " .. named(window, drawn.title or "") else " on the desktop" end) ..
    Svg.f(" at {},{}", math.floor(line.left), math.floor(line.top))
  local note = drawn.note
  if note ~= nil then
    -- With no word near it, it is beside the line of its window that it stands on.
    local middle = y - (drawn.size or 18) / 3
    local row = those(words, function(word: Marks.Word, _mid: number, _down: number): boolean
      return window ~= nil and middle > word.y and middle < word.y + word.height
    end)
    local beside = nearest(words, x, y) or (if #row > 0 then quoted(row) else nil end)
    return 'the note "' .. note .. '"' .. (if beside ~= nil then " beside " .. beside else where end)
  end
  local function about(what: string, on: {Marks.Word}): string?
    return if #on > 0 then what .. " " .. quoted(on) else nil end
  end
  if line.across < 6 then
    local on = nearest(words, x, y)
    return if on ~= nil then "a dot at " .. on else "a dot" .. where end
  end
  local size = Svg.f(", {} wide and {} high", math.ceil(line.right - line.left), math.ceil(line.bottom - line.top))
  if line.apart < 0.35 * line.across and line.long > 1.7 * line.across and line.long < 4 * line.across then
    return about("a ring around", those(words, function(_: Marks.Word, mid: number, down: number): boolean
      return inside(line, mid, down)
    end)) or ("a ring" .. where .. size)
  end
  if line.long >= 4 * line.across then
    return about("a scribble over", those(words, function(_: Marks.Word, mid: number, down: number): boolean
      return mid > line.left and mid < line.right and down > line.top and down < line.bottom
    end)) or ("a scribble" .. where .. size)
  end
  local wide, high = line.right - line.left, line.bottom - line.top
  if line.apart > 0.8 * line.long and wide > 4 * high then
    local middle = (line.top + line.bottom) / 2
    local function within(_: Marks.Word, mid: number, _down: number): boolean
      return mid > line.left and mid < line.right
    end
    local over = those(words, within)
    local through = about("a line through", those(over, function(word: Marks.Word, _: number, _down: number): boolean
      return middle > word.y + 0.2 * word.height and middle < word.y + 0.75 * word.height
    end))
    if through ~= nil then return through end
    local under = about("a line under", those(over, function(word: Marks.Word, _: number, _down: number): boolean
      return middle >= word.y + 0.75 * word.height and middle < word.y + 1.6 * word.height
    end))
    if under ~= nil then return under end
  end
  if line.apart > 0.8 * line.long and high > 4 * wide then
    -- In the margin of a text: the lines beside it, from where they are near.
    local rows = those(words, function(_: Marks.Word, _mid: number, down: number): boolean
      return down > line.top and down < line.bottom
    end)
    local close = those(rows, function(word: Marks.Word, _: number, _down: number): boolean
      return word.x < line.right + NEAR and word.x + word.width > line.left - NEAR
    end)
    local beside = if #close > 0 then about("a line beside", rows) else nil end
    if beside ~= nil then return beside end
  end
  local to_x, to_y = at(drawn.points, #drawn.points // 2)
  local from, to = nearest(words, x, y), nearest(words, to_x, to_y)
  if from == nil and to == nil then
    return (if line.across < 40 then "a small stroke" else "a line" end) .. where .. size
  end
  if from == to then return "a stroke at " .. (from or "") end
  return "a line" .. (if from ~= nil then " from " .. from else "" end) .. (if to ~= nil then " to " .. to else "" end)
end

--- The mark that `drawn` is.
local function made(drawn: Marks.Drawn): Marks.Mark
  local x, y = at(drawn.points, 1)
  local note = drawn.note
  local shape = if note ~= nil then Svg.text(x, y, note, { fill = INK, ["font-size"] = drawn.size or 18 }) else nil end
  if shape == nil then
    -- A line of no length shows as a dot, by its round ends.
    local d: mut {string} = { Svg.f("M{} {}", x, y) }
    for i = math.min(2, #drawn.points // 2), #drawn.points // 2 do
      d[#d + 1] = Svg.f("L{} {}", at(drawn.points, i))
    end
    shape = Svg.path(table.concat(d), { stroke = INK, fill = "none", ["stroke-width"] = drawn.size or 3 })
  end
  return { window = drawn.window, x = drawn.x, y = drawn.y, left = drawn.left, top = drawn.top, says = Marks.told(drawn), shapes = { shape } }
end

local record Ask
  --- The file as it is.
  text: string
  --- How large the desktop is.
  width: number
  height: number
  --- A mark to add.
  add?: Marks.Drawn
  --- The number of one to take away, from 1.
  drop?: integer
end

--- What the page asks: `ask`, an [`Ask`], gives the marks of the file, for the page to draw, and with a change to them its new text.
function Marks.answer(ask: Object): (Object) | (nil, Failure)
  local got, why = Shape.record_of("Ask"):into(ask)
  if got == nil then return nil, why end
  local read, unread = Marks.read(got.text)
  if read == nil then return nil, unread end
  local marks: mut {Marks.Mark} = {}
  for i, mark in ipairs(read) do
    if i ~= got.drop then marks[#marks + 1] = mark end
  end
  local add = got.add
  if add ~= nil then
    if #add.points < 2 then return nil, Failure.new("a mark has a place") end
    local count = 0
    for _, mark in ipairs(marks) do
      count = count + #mark.shapes
    end
    if #marks >= MARKS_MOST or count >= SHAPES_MOST then
      return nil, Failure.new("marks.svg is full: clear it first")
    end
    marks[#marks + 1] = made(add)
  end
  local out: mut {Json.Value} = {}
  for i, mark in ipairs(marks) do
    local shapes: mut {Json.Value} = {}
    for j, shape in ipairs(mark.shapes) do
      local attributes: mut {string: Json.Value} = {}
      for name, value in pairs(shape.attrs) do
        attributes[name] = value
      end
      local one: mut {string: Json.Value} = { name = shape.name, attributes = attributes }
      local words = shape.text
      if words ~= nil then one["text"] = words end
      shapes[j] = one
    end
    local given: mut {string: Json.Value} = { shapes = Json.array(shapes) }
    local window, left, top, says = mark.window, mark.left, mark.top, mark.says
    if window ~= nil then given["window"] = window else given["x"], given["y"] = mark.x, mark.y end
    if left ~= nil and top ~= nil then given["left"], given["top"] = left, top end
    if says ~= nil then given["says"] = says end
    out[i] = given
  end
  local answer: mut {string: Json.Value} = { marks = Json.array(out) }
  local last = marks[#marks]
  if add ~= nil and got.drop == nil and last ~= nil then
    -- What another wrote stays as it is, also what the page does not draw.
    local before, after = got.text:match("^(.*)(</svg%s*>.*)$")
    answer["text"] = if before ~= nil and after ~= nil then before .. line_of(last) .. "\n" .. after else Marks.write(marks, got.width, got.height) end
  elseif got.drop ~= nil then
    answer["text"] = Marks.write(marks, got.width, got.height)
  end
  return answer
end

return Marks
