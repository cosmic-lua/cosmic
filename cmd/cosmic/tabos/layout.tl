--- Where the windows of the desktop stand, by its setting `layout`. Where that is `free`, they stand where the person puts them. In
--- `columns` they share all of the room, side by side and below each other, and [`Layout.columns`] says where each stands.

--- The least width of a column, the most columns, the least height of a window that shows more than its title line, the height of
--- that line, and the room between two windows, in pixels.
local WIDE <const>, COLUMNS <const>, TALL <const>, LINE <const>, GAP <const> = 460, 4, 160, 36, 6

local record Layout
  --- A window as it stands. One that is new has no place yet.
  record Spot
    id: string
    --- where its middle is, as a part of the width and of the height of the desktop; for one that was dragged, where it was let go
    across?: number
    down?: number
  end

  --- Where a window is to stand, in pixels.
  record Place
    id: string
    x: integer
    y: integer
    width: integer
    height: integer
    --- whether the layout took it from its column, to fill one that was empty
    moved: boolean
  end
end

--- The place of each of `spots`, of which the one in front is first, in `width` by `height` pixels.
---
--- A window stays in the column where it is, and a new one goes to the column that has the fewest. No column is empty: it takes one of
--- those that have more. Where a column has more windows than fit, those that were in front last are open, and of the others the
--- title line is seen. Where not even those fit, they overlap.
function Layout.columns(width: integer, height: integer, spots: {Layout.Spot}): {Layout.Place}
  local places: mut {Layout.Place} = {}
  local count = math.min(#spots, COLUMNS, math.max(1, width // WIDE))
  if count == 0 then return places end
  -- The numbers of the windows in each column.
  local columns: mut {mut {integer}} = {}
  for _ = 1, count do
    table.insert(columns, {})
  end
  local function fewest(): integer
    local best = 1
    for i, column in ipairs(columns) do
      if #column < #columns[best]! then best = i end
    end
    return best
  end
  for i, spot in ipairs(spots) do
    local across = spot.across
    if across ~= nil then
      -- The middle between two columns belongs to the left one.
      table.insert(columns[math.max(1, math.min(count, math.ceil(across * count)))]!, i)
    end
  end
  for i, spot in ipairs(spots) do
    if spot.across == nil then table.insert(columns[fewest()]!, i) end
  end
  local function down(i: integer): number return spots[i]!.down or 2 end
  for _, column in ipairs(columns) do
    table.sort(column, function(a: integer, b: integer): boolean
      if down(a) ~= down(b) then return down(a) < down(b) end
      return a > b
    end)
  end
  local moved: mut {integer: boolean} = {}
  while #columns[fewest()]! == 0 do
    local most = 1
    for i, column in ipairs(columns) do
      if #column > #columns[most]! then most = i end
    end
    -- The one in front stays where the person has just put it.
    local from = columns[most]!
    local last = if from[#from] == 1 then #from - 1 else #from end
    local one = table.remove(from, last)!
    moved[one] = true
    table.insert(columns[fewest()]!, one)
  end
  local wide = (width - GAP) // count - GAP
  for c, column in ipairs(columns) do
    local room = height - GAP * (#column + 1)
    local open = math.min(#column, math.max(1, (room - LINE * #column) // (TALL - LINE)))
    local latest: mut {integer} = {}
    for i, one in ipairs(column) do
      latest[i] = one
    end
    table.sort(latest)
    local last_open = latest[open]!
    local tall = math.max(LINE, (room - LINE * (#column - open)) // open)
    -- How far one stands below the end of the one before it.
    local y, step = GAP, GAP
    if LINE * #column > room and #column > 1 then
      step = math.min(GAP, math.max(0, height - GAP - LINE) // (#column - 1) - LINE)
    end
    for _, one in ipairs(column) do
      local high = if one <= last_open then tall else LINE end
      table.insert(places, { id = spots[one]!.id, x = GAP + (c - 1) * (wide + GAP), y = y, width = wide, height = high, moved = moved[one] == true })
      y = y + high + step
    end
  end
  return places
end

return Layout
