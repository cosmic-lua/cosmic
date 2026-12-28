--- The source of a declaration, read from files as they are now, with no database: what [`cosmic.doc`]'s `source` gives.
--- It goes by layout, as `cosmic fix` lays a file out: a declaration ends at the first `end` of its own indent, or
--- where the lines that carry it on do.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Shell = require("cosmic.shell")
local Types = require("cosmic.doc.types")
local type Source = Types.Source

local record Declared
  type Source = Source
end

--- How many bytes of space `line` begins with.
local function indent_of(line: string): integer
  return #(line:match("^ *") or "")
end

--- The name `line` declares, qualified as it is written there ([`Shell.grep`], [`Held:close`], `Hit`), and whether what
--- it declares ends with an `end`; nil where it declares none. A variable is told only where it is a file's own, at
--- no indent.
local function declared(line: string): string?, boolean
  local code = line:match("^%s*local%s+(.*)$") or line:match("^%s*global%s+(.*)$") or line:match("^%s*(.*)$") or ""
  local name = code:match("^function%s+([%w_.:]+)")
  if name ~= nil then return name, true end
  local kind, named = code:match("^(%l+)%s+([%a_][%w_]*)")
  if kind == "record" or kind == "class" or kind == "interface" or kind == "enum" or kind == "userdata" or
      kind == "schema" then
    return named, true
  end
  if kind == "type" and code:match("^type%s+[%w_]+[^=]*=") ~= nil then return named, false end
  return line:match("^local%s+([%a_][%w_]*)%s*[,:=<]"), false
end

--- Which lines of `text` begin inside a long string or a long comment: what looks like code there is none.
local function within(text: string): {integer: boolean}
  local out: mut {integer: boolean} = {}
  local line, at = 1, 1
  while true do
    local from = text:find("[\n\"'%[%-]", at)
    if from == nil then return out end
    local mark = text:sub(from, from)
    local comment = text:sub(from, from + 1) == "--"
    local level = text:match("^%[(=*)%[", if comment then from + 2 else from end)
    at = from + 1
    if mark == "\n" then
      line = line + 1
    elseif level ~= nil and (comment or mark == "[") then
      local _, close = text:find("]" .. level .. "]", from, true)
      local last = close or #text
      for _ in text:sub(from, last):gmatch("\n") do
        line = line + 1
        out[line] = true
      end
      at = last + 1
    elseif comment then
      at = text:find("\n", from, true) or (#text + 1)
    elseif mark == "\"" or mark == "'" then
      while at <= #text and text:sub(at, at) ~= mark and text:sub(at, at) ~= "\n" do
        -- An escaped line end stays, for the count of lines.
        at = at + (if text:find("^\\[^\n]", at) ~= nil then 2 else 1 end)
      end
      if text:sub(at, at) == mark then at = at + 1 end
    end
  end
end

--- The name line `at` of `lines` declares, after the names of what holds it ([`Shell.Hit`]), and whether it ends with an
--- `end`; nil where it declares none.
local function full_name(lines: {string}, inside: {integer: boolean}, at: integer): string?, boolean
  local line = lines[at] or ""
  local name, ended = declared(line)
  if name == nil then return nil, false end
  local indent = indent_of(line)
  for i = at - 1, 1, -1 do
    if indent == 0 then break end
    local above = lines[i]!
    if above ~= "" and inside[i] ~= true and indent_of(above) < indent then
      indent = indent_of(above)
      local holder, _ = declared(above)
      if holder ~= nil then name = holder .. "." .. name end
    end
  end
  local dotted = name:gsub(":", ".")
  return dotted, ended
end

--- The first line of the comment just above line `at` of `lines`, at its indent; `at` where there is none.
local function doc_start(lines: {string}, at: integer): integer
  local mark = (" "):rep(indent_of(lines[at] or "")) .. "--"
  while at > 1 and lines[at - 1]!:sub(1, #mark) == mark do at = at - 1 end
  return at
end

--- The last line of the declaration that begins at line `at` of `lines`: its `end` where it is `ended`, else the last
--- of the lines that go deeper, close a bracket or are of a long string (`inside`, as [`within`] gives them).
local function last_line(lines: {string}, inside: {integer: boolean}, at: integer, ended: boolean): integer
  local head = lines[at] or ""
  local indent = indent_of(head)
  if ended then
    if head:find("%f[%w_]end$") ~= nil or head:find("%f[%w_]end%s+%-%-") ~= nil then return at end
    local close = (" "):rep(indent) .. "end"
    for i = at + 1, #lines do
      if inside[i] ~= true and (lines[i] == close or lines[i]!:sub(1, #close + 1) == close .. " ") then
        return i
      end
    end
    return at
  end
  local last = at
  for i = at + 1, #lines do
    local line = lines[i]!
    if inside[i] == true then
      last = i
    elseif line ~= "" then
      local deeper = indent_of(line) > indent
      local closes = indent_of(line) == indent and line:find("^ *[%]%)}]") ~= nil
      if not deeper and not closes then
        if indent_of(line) == indent and line:find("^ *end%f[^%w_]") ~= nil then return i end
        break
      end
      last = i
    end
  end
  return last
end

--- [`cosmic.doc`]'s `source`.
function Declared.source(name: string, paths: {string}): (mut {Source}) | (nil, Failure)
  local wanted = name:gsub(":", ".")
  local word = wanted:match("([%w_]+)$")
  if word == nil then return nil, Failure.new(name .. " is not a declaration name") end
  local found: mut {Source} = {}
  local near: mut {string} = {}
  for _, path in ipairs(paths) do
    local text, why = Fs.read(path)
    if text == nil then return nil, why end
    if text:find(word, 1, true) ~= nil then
      local lines, inside = Shell.split(text), within(text)
      for at, line in ipairs(lines) do
        local called, ended: string?, boolean = nil, false
        if inside[at] ~= true and line:find(word, 1, true) ~= nil then
          called, ended = full_name(lines, inside, at)
        end
        if called ~= nil and (called == wanted or called:sub(-#wanted - 1) == "." .. wanted) then
          local first, last = doc_start(lines, at), last_line(lines, inside, at, ended)
          found[#found + 1] = { path = path, name = called, first = first, last = last,
            text = table.concat(lines, "\n", first, last) }
        elseif called ~= nil and called:match("[%w_]+$") == word then
          near[#near + 1] = path .. ":" .. tostring(at) .. ": " .. called
        end
      end
    end
  end
  if #found == 0 and #near > 0 then
    return nil, Failure.new("nothing declares " .. name .. "; declarations with that last name:\n" ..
        table.concat(near, "\n", 1, math.min(#near, 10)) .. (if #near > 10 then "\nand " .. tostring(#near - 10) ..
            " more" else "" end))
  end
  return found
end

return Declared
