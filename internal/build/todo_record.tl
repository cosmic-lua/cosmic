--- Finds the `TODO:` comments in a patch record that belong to the tree. Kept separate from [`lang.todo_scan`], which
--- runs on every source parse, so parsing does not load the code that applies patch records.

local Patch = require("internal.build.patch")
local todo_scan = require("lang.todo_scan")

local record TodoRecord
end

--- Returns the line number in `source` that contains byte `at`.
local function line_at(source: string, at: integer): integer
  local _, breaks = source:sub(1, at - 1):gsub("\n", "")
  return breaks + 1
end

--- Returns the TODO in a record's note if a TODO opens the note, one of its lines, or one of its sentences. The TODO
--- runs from there to the end of the note. The note is its `note:` line at `first` and the lines under it up to the
--- find fence's line, before `after`.
local function note_todo(lines: {string}, first: integer, after: integer): todo_scan.Found?
  local joined = ""
  local starts: mut {integer} = {}
  local rows: mut {integer} = {}
  for index = first, after - 1 do
    local line = assert(lines[index], "a TODO's lines are lines of its source")
    local text = (if index == first then line:sub(7) else line end):
      gsub("^[ \t]+", ""):gsub("[ \t]+$", "")
    if text ~= "" then
      if joined ~= "" then joined = joined .. " " end
      starts[#starts + 1] = #joined + 1
      rows[#rows + 1] = index
      joined = joined .. text
    end
  end
  local sentence = joined:find("[.!?][ \t]+TODO:")
  local from = sentence and joined:find("TODO:", sentence, true)
  for _, start in ipairs(starts) do
    if (from == nil or start < from) and joined:sub(start, start + 4) == "TODO:" then
      from = start
    end
  end
  if from == nil then
    return nil
  end
  local line = first
  for k, start in ipairs(starts) do
    local row = rows[k]
    if start <= from and row ~= nil then line = row end
  end
  return { line = line, last = assert(rows[#rows], "a TODO found starts in some row"), text = (joined:sub(from + 5):gsub("^[ \t]+", "")) }
end

--- Returns every TODO belonging to the tree in a patch record's `source` (parsed by [`Patch.parse`] in
--- [`internal/build/patch.tl`]), or nil if `source` is not a patch record. A note's TODO belongs to the tree, from a
--- `TODO:` that opens the note, a line, or a sentence to the end of the note. Each TODO found by [`todo_scan.scan`]
--- in the replace block also belongs to the tree if it contains a line not in the find block. The find block is
--- upstream code, matched rather than written here, so its TODOs belong to upstream. TODOs that a replace block
--- carries over line for line from the find block, even if moved or shortened, also belong to upstream. A TODO that a
--- line of the tree's own runs into belongs to the tree, including its upstream lines.
function TodoRecord.scan(source: string): {todo_scan.Found}?
  local record, _ = Patch.parse(source, "")
  if record == nil then
    return nil
  end
  local lines = todo_scan.lines_of(source)
  local note = if source:sub(1, 7) == "fence: " then 3 else 2 end
  local found: mut {todo_scan.Found} = {}
  local from_note = note_todo(lines, note, line_at(source, record.find_at) - 1)
  if from_note ~= nil then
    found[1] = from_note
  end
  local upstream: mut {string:boolean} = {}
  for _, line in ipairs(todo_scan.lines_of(record.find)) do
    upstream[line] = true
  end
  local replaced = todo_scan.lines_of(record.replace)
  local offset = line_at(source, record.replace_at) - 1
  for _, each in ipairs(todo_scan.scan(record.replace)) do
    local own = false
    for index = each.line, each.last do
      own = own or upstream[assert(replaced[index], "a TODO's lines are lines of the replacement")] ~= true
    end
    if own then
      found[#found + 1] = {
        line = each.line + offset,
        last = each.last + offset,
        text = each.text,
      }
    end
  end
  return found
end

return TodoRecord
