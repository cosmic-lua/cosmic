--- Holds [`cmd.cosmic.tabos.marks`]: what the words of a mark say, and what of the file is drawn.

local Json = require("cosmic.json")
local Marks = require("cmd.cosmic.tabos.marks")

--- Raises where `got` is not `want`.
local function same(got: string?, want: string)
  assert(got == want, tostring(got))
end

--- Two lines of an editor, 20 pixels high: "local a = 1" and "return a".
local function words(): {Marks.Word}
  local out: mut {Marks.Word} = {}
  local function put(text: string, x: number, y: number, line: integer)
    out[#out + 1] = { text = text, x = x, y = y, width = 8 * #text, height = 20, window = "7", title = "a.tl", line = line }
  end
  put("local", 20, 100, 4)
  put("a", 70, 100, 4)
  put("=", 86, 100, 4)
  put("1", 102, 100, 4)
  put("return", 20, 120, 5)
  put("a", 76, 120, 5)
  return out
end

--- What the line through `points` says over those words.
local function told(points: {number}, note?: string): string
  return Marks.told({ window = "7", title = "a.tl", x = 0, y = 0, points = points, words = words(), note = note })
end

--- A ring about the middle, `wide` and `high`.
local function ring(x: number, y: number, wide: number, high: number): {number}
  local out: mut {number} = {}
  for i = 0, 24 do
    out[#out + 1] = x + (wide / 2) * math.cos((i * math.pi) / 12)
    out[#out + 1] = y + (high / 2) * math.sin((i * math.pi) / 12)
  end
  return out
end

local function test_a_mark_says_what_it_is_on()
  same(told(ring(45, 130, 100, 24)), 'a ring around "return a" in window 7 (a.tl), line 5')
  same(told(ring(60, 120, 180, 70)), 'a ring around "local a = 1 / return a" in window 7 (a.tl), lines 4 to 5')
  same(told({ 18, 141, 70, 142 }), 'a line under "return" in window 7 (a.tl), line 5')
  same(told({ 18, 109, 112, 111 }), 'a line through "local a = 1" in window 7 (a.tl), line 4')
  same(told({ 12, 98, 11, 142 }), 'a line beside "local a = 1 / return a" in window 7 (a.tl), lines 4 to 5')
  same(told({ 104, 122, 140, 180, 300, 300 }), 'a line from "1" in window 7 (a.tl), line 4')
  same(told({ 30, 110 }), 'a dot at "local" in window 7 (a.tl), line 4')
  same(told({ 120, 112 }, "why 1?"), 'the note "why 1?" beside "1" in window 7 (a.tl), line 4')
  same(told({ 400, 128 }, "and here?"), 'the note "and here?" beside "return a" in window 7 (a.tl), line 5')
  same(told({ 400, 300 }, "far"), 'the note "far" in window 7 (a.tl) at 400,300')
  same(told({ 500, 300, 600, 420 }), "a line in window 7 (a.tl) at 500,300, 100 wide and 120 high")
end

local function test_a_mark_across_windows_names_both()
  local here, there: Marks.Word, Marks.Word = { text = "left", x = 10, y = 10, width = 30, height = 20, window = "1", title = "Terminal" },
    { text = "right", x = 500, y = 200, width = 30, height = 20, window = "2", title = "" }
  same(Marks.told({ x = 0, y = 0, points = { 42, 20, 300, 60, 495, 208 }, words = { here, there } }), 'a line from "left" in window 1 (Terminal) to "right" in window 2')
  same(Marks.told({ x = 0, y = 0, points = { 700, 700, 760, 760 }, words = {} }), "a line on the desktop at 700,700, 60 wide and 60 high")
end

--- What [`Marks.answer`] gives for the file `text` and `more`.
local function answer(text: string, more?: {string: Json.Value}): {string: Json.Value}
  local ask: mut {string: Json.Value} = { text = text, width = 800, height = 600 }
  for name, value in pairs(more or {}) do
    ask[name] = value
  end
  return assert(Marks.answer(ask))
end

local function test_marks_are_added_and_taken_away()
  local add: Json.Value = { window = "7", title = 'a "b" <c>', x = 100, y = 50, left = 0, top = 340, points = Json.array({ 1, 2, 30.5, 40 }), words = Json.array({}) }
  local text = assert(Json.string_of(answer("", { add = add })["text"]))
  local first = assert(Marks.read(text))
  local mark = assert(first[1])
  assert(#first == 1 and mark.window == "7" and mark.x == 100 and mark.y == 50 and mark.left == 0 and mark.top == 340, text)
  same(mark.says, 'a line in window 7 (a "b" <c>) at 1,2, 30 wide and 38 high')
  same(tostring(assert(mark.shapes[1]).attrs["d"]), "M1 2L30.5 40")
  local two = assert(Json.string_of(answer(text, { add = { x = 0, y = 0, points = Json.array({ 5, 6 }), note = "a & b", words = Json.array({}) } })["text"]))
  assert(#assert(Marks.read(two)) == 2, two)
  local left = assert(Marks.read(assert(Json.string_of(answer(two, { drop = 1 })["text"]))))
  same(assert(assert(left[1]).shapes[1]).text, "a & b")
  assert(#left == 1 and assert(left[1]).window == nil)
  assert(answer(two)["text"] == nil, "nothing changed")
end

local function test_what_another_wrote_stays()
  local theirs = '<svg xmlns="http://www.w3.org/2000/svg"><g id="a" transform="translate(300 400)"><circle r="20"/><image href="x"/></g></svg>'
  local dot: Json.Value = { x = 0, y = 0, points = Json.array({ 5, 6 }), words = Json.array({}) }
  local text = assert(Json.string_of(answer(theirs, { add = dot })["text"]))
  assert(text:find('<g id="a" transform="translate(300 400)"><circle r="20"/><image href="x"/></g>', 1, true) ~= nil, text)
  local marks = assert(Marks.read(text))
  assert(#marks == 2 and assert(marks[1]).x == 300 and assert(marks[1]).y == 400, text)
  local after = assert(Json.string_of(answer('<svg><image/><circle r="1" transform="translate(9)"/></svg ><!-- mine -->', { add = dot })["text"]))
  assert(after:find("<image/>", 1, true) ~= nil and after:find("<!-- mine -->", 1, true) ~= nil and assert(assert(Marks.read(after))[1]).x == 9, after)
  local full = '<svg><g>' .. ('<circle r="1"/>'):rep(5000) .. "</g></svg>"
  assert(Marks.answer({ text = full, width = 1, height = 1, add = dot }) == nil, "no more than can be read again")
  local many, why = Marks.read("<svg>" .. ("<circle/>"):rep(2001) .. "</svg>")
  assert(many == nil and tostring(why):find("more than", 1, true) ~= nil)
end

local function test_only_known_shapes_are_drawn()
  local marks = assert(Marks.read('<svg xmlns="http://www.w3.org/2000/svg"><script>x</script><image href="http://a"/>' ..
      '<g stroke="red" data-window="3"><circle cx="5" cy="6" r="7" onload="x" fill="url(#a)" style="x"/><foreignObject><p/></foreignObject></g><text x="1" y="2">hi</text></svg>'))
  assert(#marks == 2)
  local circle = assert(assert(marks[1]).shapes[1])
  local names: mut {string} = {}
  for name, value in pairs(circle.attrs) do
    names[#names + 1] = name .. "=" .. tostring(value)
  end
  table.sort(names)
  same(table.concat(names, " "), "cx=5 cy=6 fill=none r=7 stroke-width=3 stroke=red")
  same(assert(assert(marks[2]).shapes[1]).text, "hi")
  local none, _ = Marks.read("<svg")
  assert(none == nil)
end
