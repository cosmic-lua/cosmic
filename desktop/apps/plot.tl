--- Plots the numbers of a CSV file of the desktop, each column a line, over the first column where that only grows and over the
--- rows where it does not. A drag moves the plot, a wheel zooms, and the pointer reads the values. The file may have many rows:
--- each column of the screen gets the least and the most that lie there.
local Csv = require("cosmic.csv")
local Fs = require("cosmic.fs")
local Ui = require("cosmic.ui")

local TALL <const>, FOOT <const>, HEAD <const>, SIDE <const> = 340, 24, 24, 56
--- stands for no number
local NONE <const> = 0 / 0
local COLORS <const> = { "link", "star", "bad", "soft", "text" }

local record Column
  name: string
  --- a number for each row, NaN where the file has none
  values: {number}
end

local record Plot
  --- where each row lies from left to right
  at: {number}
  along: string
  columns: {Column}
end

--- The CSV files of the desktop.
local function tables(): {string}
  local found: mut {string} = {}
  for _, path in ipairs(Fs.walk(".")!) do
    if path:match("%.csv$") ~= nil then found[#found + 1] = path end
  end
  return found
end

--- Whether `values` only grow, with no gap.
local function grows(values: {number}): boolean
  for i, value in ipairs(values) do
    if value ~= value or (i > 1 and not (value > (values[i - 1] or value))) then return false end
  end
  return true
end

--- The numbers of the file `path`.
local function read(path: string): Plot
  local rows = Csv.decode(Fs.read(path)!)!
  local names = rows[1] or {}
  local columns: mut {Column} = {}
  for c, name in ipairs(names) do
    local values: mut {number} = {}
    local some = false
    for i = 2, #rows do
      local value = tonumber((rows[i] or {})[c] or "")
      -- What is larger leaves no room to count with.
      if value ~= nil and math.abs(value + 0.0) < 1e300 then
        some = true
        -- An integer raises where it grows too large.
        values[#values + 1] = value + 0.0
      else
        values[#values + 1] = NONE
      end
    end
    if some then
      columns[#columns + 1] = { name = name, values = values }
    end
  end
  local first = columns[1]
  if first ~= nil and #columns > 1 and grows(first.values) then
    table.remove(columns, 1)
    return { at = first.values, along = first.name, columns = columns }
  end
  local at: mut {number} = {}
  for i = 1, #rows - 1 do
    at[i] = i
  end
  return { at = at, along = "row", columns = columns }
end

local files = tables()
local file, trouble = files[1] or "", ""
local plot: Plot = { at = {}, along = "row", columns = {} }
--- What is seen of the plot, from left to right, and where the pointer is, and was as it was pressed.
local from, to, over = 0.0, 1.0, -1.0
local held: number? = nil
--- How many pixels wide the lines are, right of the numbers that stand beside them.
local room = 1.0

--- Has the plot show `path`, all of it where it showed another.
local function show(path: string)
  if path ~= file then from, to = 0.0, 1.0 end
  file, trouble, plot = path, "", { at = {}, along = "row", columns = {} }
  if path == "" then return end
  local ok, got = pcall(read, path)
  if ok then
    plot = got
    if #plot.columns == 0 then trouble = "No column of " .. path .. " has numbers." end
  else
    trouble = tostring(got)
  end
end

--- `value` with four digits that count.
local function short(value: number): string
  return (("%.4g"):format(value))
end

--- The first row that is at `where` or after it.
local function row_at(where: number): integer
  local low, high = 1, #plot.at + 1
  while low < high do
    local middle = (low + high) // 2
    if (plot.at[middle] or where) < where then low = middle + 1 else high = middle end
  end
  return low
end

--- Draws what is seen: a line up and down in each column of the screen, from the least to the most of its rows.
local function draw(pen: Ui.Pen, _: number)
  pen:clear()
  room = math.max(pen.width - SIDE, 1)
  local first, last = plot.at[1], plot.at[#plot.at]
  if first == nil or last == nil then return end
  local span = math.max(last - first, 1e-9)
  local left, right = first + from * span, first + to * span
  local wide = math.max(right - left, 1e-12)
  local start, stop = math.max(row_at(left) - 1, 1), math.min(row_at(right) + 1, #plot.at)
  local least, most = math.huge, -math.huge
  for _, column in ipairs(plot.columns) do
    for i = start, stop do
      local value = column.values[i] or NONE
      if value < least then least = value end
      if value > most then most = value end
    end
  end
  if least > most then return end
  if least == most then
    local beside = math.max(0.5, math.abs(least) / 1000)
    least, most = least - beside, most + beside
  end
  local high = most - least
  local function y(value: number): number
    return HEAD + ((most - value) / high) * (TALL - HEAD - FOOT)
  end
  for part = 0, 4 do
    local value = least + (high * part) / 4
    pen:line({ SIDE, y(value), pen.width, y(value) }, "line")
  end
  local under = left + (over / room) * wide
  local near = row_at(under)
  local before, after = plot.at[near - 1], plot.at[near]
  if before ~= nil and (after == nil or under - before < after - under) then near = near - 1 end
  local legend = SIDE + 0.0
  for c, column in ipairs(plot.columns) do
    local color = COLORS[(c - 1) % #COLORS + 1] or "ink"
    local points: mut {number} = {}
    local place, low, top = -1, 0.0, 0.0
    for i = start, stop do
      local value, at = column.values[i] or NONE, plot.at[i] or left
      local x = math.floor(((at - left) / wide) * room * 2)
      if value ~= value then
        -- A row with no number is passed over.
      elseif x ~= place then
        if place ~= -1 and top > low then
          points[#points + 1] = SIDE + place / 2
          points[#points + 1] = y(low)
          points[#points + 1] = SIDE + place / 2
          points[#points + 1] = y(top)
        end
        place, low, top = x, value, value
        points[#points + 1] = SIDE + x / 2
        points[#points + 1] = y(value)
      else
        low, top = math.min(low, value), math.max(top, value)
      end
    end
    pen:line(points, color, 1.5)
    if #points == 2 then pen:circle(points[1], points[2], 2, color) end
  end
  -- What lies left of what is seen is drawn over.
  pen:rect(0, 0, SIDE, TALL, "paper")
  for part = 0, 4 do
    local value = least + (high * part) / 4
    pen:text(4, y(value) + 4, short(value), "faint", 12)
    if part > 0 then
      pen:text(SIDE + (room * part) / 4 - 4, TALL - 6, short(left + (wide * part) / 4), "faint", 12, "right")
    end
  end
  for c, column in ipairs(plot.columns) do
    local color = COLORS[(c - 1) % #COLORS + 1] or "ink"
    local value, at = column.values[near], plot.at[near]
    local said = column.name
    if over >= 0 and value ~= nil and at ~= nil and value == value then
      pen:circle(SIDE + ((at - left) / wide) * room, y(value), 4, color)
      said = said .. " " .. short(value)
    end
    pen:text(legend, 14, said, color, 13)
    legend = legend + 8 * (utf8.len(said) or #said) + 18
  end
  local at = plot.at[near]
  if over >= 0 and at ~= nil then
    pen:text(pen.width - 4, 14, plot.along .. " " .. short(at), "soft", 13, "right")
  end
end

--- Keeps what is seen inside the plot.
local function keep(left: number, size: number)
  local wide = math.max(1e-6, math.min(1, size))
  from = math.max(0, math.min(1 - wide, left))
  to = from + wide
end

local function pointer(at: Ui.Pointer)
  over = at.x - SIDE
  local size = to - from
  if at.wheel ~= 0 then
    local now, middle = size * math.exp(at.wheel / 400), over / room
    keep(from + (size - math.min(now, 1)) * middle, now)
  end
  local was = held
  if at.down and was ~= nil then keep(from - ((at.x - was) / room) * size, size) end
  held = if at.down then at.x else nil end
end

show(file)

Ui.run{
  title = "Plot",
  changed = function(path: string)
    if path:match("%.csv$") == nil then return end
    files = tables()
    if file == "" or path == file then show(if file == "" then path else file end) end
  end,
  draw = function(): Ui.Node
    if #files == 0 then return Ui.text("There is no CSV file on this desktop yet.", "soft") end
    return Ui.column{
      Ui.row{ Ui.choice("", files, file, show), Ui.button("All of it", function()
        from, to = 0, 1
      end, { off = to - from >= 1 }) },
      Ui.surface("the plot of " .. file, TALL, draw, { pointer = pointer }),
      Ui.text(trouble, "bad"),
    }
  end,
}
