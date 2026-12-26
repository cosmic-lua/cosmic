--- Holds where the windows of the desktop stand in columns.

local Layout = require("cmd.cosmic.tabos.layout")

--- What stands in each column of 1300 by 800 pixels, from the left: the ids from the top, a small one in brackets.
local function shown(spots: {Layout.Spot}, width?: integer, height?: integer): string
  local out, last = "", -1
  for _, place in ipairs(Layout.columns(width or 1300, height or 800, spots)) do
    if last >= 0 then out = out .. if place.x ~= last then " | " else " " end end
    last = place.x
    out = out .. if place.height > 36 then place.id else "(" .. place.id .. ")" end
  end
  return out
end

local function test_new_windows_fill_the_columns()
  assert(shown({}) == "")
  local one = Layout.columns(1300, 800, { { id = "a" } })[1]!
  assert(one.x == 6 and one.y == 6 and one.width == 1288 and one.height == 788)
  assert(shown({ { id = "b" }, { id = "a", across = 0.5, down = 0.5 } }) == "a | b")
  assert(shown({ { id = "c" }, { id = "b", across = 0.75, down = 0.5 }, { id = "a", across = 0.25, down = 0.5 } }) == "a c | b")
  assert(shown({ { id = "b" }, { id = "a" } }, 600) == "a b", "a narrow desktop has one column")
end

local function test_a_layout_stays_as_it_is()
  local width, height = 1900, 900
  local spots: mut {Layout.Spot} = { { id = "a" }, { id = "b" }, { id = "c" }, { id = "d" }, { id = "e" } }
  local function text(): string
    local out: mut {string} = {}
    local next_spots: mut {string: Layout.Spot} = {}
    for _, at in ipairs(Layout.columns(width, height, spots)) do
      table.insert(out, table.concat({ at.id, tostring(at.x), tostring(at.y), tostring(at.width), tostring(at.height) }, " "))
      assert(at.x >= 0 and at.y >= 0 and at.x + at.width <= width and at.y + at.height <= height, at.id)
      next_spots[at.id] = { id = at.id, across = (at.x + at.width / 2) / width, down = (at.y + at.height / 2) / height }
    end
    local was = spots
    spots = {}
    for _, spot in ipairs(was) do
      table.insert(spots, next_spots[spot.id]!)
    end
    return table.concat(out, "\n")
  end
  local first = text()
  assert(text() == first and text() == first)
end

local function test_a_dragged_window_goes_where_it_is_let_go()
  local b: Layout.Spot = { id = "b", across = 0.75, down = 0.25 }
  local c: Layout.Spot = { id = "c", across = 0.75, down = 0.75 }
  assert(shown({ { id = "a", across = 0.9, down = 0.5 }, b, c }) == "c | b a")
  assert(shown({ { id = "a", across = 0.25, down = 0.5 }, b, c }) == "a | b c")
  assert(shown({ { id = "a", across = 0.9, down = 0.9 }, { id = "b", across = 0.75, down = 0.5 } }) == "b | a", "two change places")
end

local function test_where_too_many_stand_the_last_ones_are_open()
  local spots: mut {Layout.Spot} = {}
  for i, id in ipairs({ "a", "b", "c", "d" }) do
    spots[i] = { id = id, across = 0.5, down = i / 10 }
  end
  assert(shown(spots, 500, 430) == "a b (c) (d)")
  spots[1], spots[4] = spots[4]!, spots[1]!
  assert(shown(spots, 500, 430) == "(a) b (c) d")
  for i, place in ipairs(Layout.columns(500, 100, spots)) do
    assert(place.height == 36 and place.y + place.height <= 100 and (i == 1) == (place.y == 6))
  end
  assert(shown(spots, 500, 60) == "(a) (b) (c) (d)", "a desktop with no room breaks nothing")
end
