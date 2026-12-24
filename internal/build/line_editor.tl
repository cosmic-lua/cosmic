--- A line typed on a terminal, shown in color as it is typed, with the keys of a shell: the arrows, Home and End, the lines
--- typed before, and Ctrl-A, B, C, D, E, F, K, L, N, P, U and W.
---
--- [`LineEditor.State`] is the line and its keys, and asks nothing of the system; [`LineEditor.read`] is the terminal
--- around it. The terminal is raw only while a line is read, so what runs between two lines has it as it was.

local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")

--- One character at the start of a text, or at its end.
local FIRST <const> = "^[^\128-\191][\128-\191]*"
local LAST <const> = "[^\128-\191][\128-\191]*$"

--- How many lines a history keeps.
local KEPT <const> = 1000

--- How many columns the code point `c` takes: 0 for a mark on the one before it, 2 for one of East Asia or an emoji.
local function cells_of(c: integer): integer
  if (c >= 0x300 and c <= 0x36F) or (c >= 0x200B and c <= 0x200F) or (c >= 0xFE00 and c <= 0xFE0F) then
    return 0
  end
  if (c >= 0x1100 and c <= 0x115F) or (c >= 0x2E80 and c <= 0xA4CF) or (c >= 0xAC00 and c <= 0xD7A3) or
      (c >= 0xF900 and c <= 0xFAFF) or (c >= 0xFE30 and c <= 0xFE6F) or (c >= 0xFF00 and c <= 0xFF60) or
      (c >= 0x1F300 and c <= 0x1FAFF) or (c >= 0x20000 and c <= 0x3FFFD) then
    return 2
  end
  return 1
end

--- Where `text` ends on a terminal of `columns` that it is written on from its first column: the row, from 0, and how
--- many columns of it are taken, which may be all of them.
local function ends_at(text: string, columns: integer): integer, integer
  local row, taken = 0, 0
  for _, c in utf8.codes(text, true) do
    local cells = cells_of(c)
    if taken + cells > columns then
      row, taken = row + 1, 0
    end
    taken = taken + cells
  end
  return row, taken
end

--- What the keys came to.
local enum Outcome
  --- More are to come.
  "more"
  --- Enter: the line is whole.
  "line"
  --- Ctrl-C: the line is given up.
  "interrupted"
  --- Ctrl-D in an empty line, or the end of the input.
  "end"
end

--- What outlives a line: those before it, and the keys that came after its Enter.
local record History
  lines: mut {string}
  mut ahead: string
end

--- The colors of a line's text, as escapes that move nothing.
local type Paint = function(text: string): string

--- The line and where its caret is.
local class Line
  prompt: string
  paint: Paint
  history: History
  --- The characters before the caret and after it.
  mut left: string
  mut right: string
  --- Which line of the history shows, one past the last for the new one, whose text `mine` keeps meanwhile.
  mut at: integer
  mut mine: string
  --- The row of the caret, from 0, below the row the prompt begins on, as it was last drawn.
  mut row: integer
  --- Whether the terminal is to be cleared before the line is drawn.
  mut clear: boolean
  --- The keys that `take` left: those after the end of the line, or a part of one that is not whole.
  mut rest: string

  --- Shows line `at` of the history, or the new line past its end.
  function recall(self, at: integer)
    local lines = self.history.lines
    if at < 1 or at > #lines + 1 then return end
    if self.at == #lines + 1 then self.mine = self.left .. self.right end
    self.at = at
    self.left, self.right = lines[at] or self.mine, ""
  end

  --- What takes the place of the line on a terminal of `columns`: the escapes that go back to where it began, its text, and
  --- those that put the caret in its place.
  function drawn(self, columns: integer): string
    local up = if self.clear then "\27[H\27[2J" elseif self.row > 0 then ("\27[%dA"):format(self.row) else "" end
    self.clear = false
    local before = self.prompt .. self.left
    local row, column = ends_at(before, columns)
    local last, taken = ends_at(before .. self.right, columns)
    -- A terminal waits at the end of a full row: a caret there goes on to the next.
    if column == columns then
      row, column = row + 1, 0
    end
    local text = up .. "\r\27[J" .. self.prompt .. self.paint(self.left .. self.right)
    if taken == columns then
      text = text .. "\r\n"
      last = last + 1
    end
    self.row = row
    return text .. (if last > row then ("\27[%dA"):format(last - row) else "" end) .. "\r" ..
      (if column > 0 then ("\27[%dC"):format(column) else "" end)
  end

  --- Takes the bytes of `keys`, up to the end of the line: what they came to, with those that are left in `rest`.
  function take(self, keys: string): Outcome
    self.rest = ""
    local at = 1
    while at <= #keys do
      local c = keys:sub(at, at)
      local key = c
      if c == "\27" then
        local escape = keys:match("^\27[%[O][%d;]*[@-~]", at)
        if escape == nil then
          if keys:find("^\27[%[O]?[%d;]*$", at) ~= nil then
            self.rest = keys:sub(at)
            return "more"
          end
          -- Alt and a key, or the start of an escape that is none.
          at = at + 2
          continue
        end
        key = escape
      elseif c >= "\128" then
        local size = if c >= "\240" then 4 elseif c >= "\224" then 3 else 2 end
        key = keys:sub(at, at + size - 1)
        if utf8.len(key) == nil then
          if #key < size and key:find("^[\192-\247][\128-\191]*$") ~= nil then
            self.rest = keys:sub(at)
            return "more"
          end
          at = at + 1
          continue
        end
      end
      at = at + #key
      if key == "\r" or key == "\n" then
        self.rest = keys:sub(if key == "\r" and keys:sub(at, at) == "\n" then at + 1 else at end)
        return "line"
      elseif key == "\3" then
        self.rest = keys:sub(at)
        return "interrupted"
      elseif key == "\4" and self.left .. self.right == "" then
        self.rest = keys:sub(at)
        return "end"
      elseif key == "\127" or key == "\8" then
        self.left = self.left:gsub(LAST, "")
      elseif key == "\4" or key == "\27[3~" then
        self.right = self.right:gsub(FIRST, "")
      elseif key == "\2" or key == "\27[D" or key == "\27OD" then
        local moved = self.left:match(LAST) or ""
        self.left, self.right = self.left:sub(1, #self.left - #moved), moved .. self.right
      elseif key == "\6" or key == "\27[C" or key == "\27OC" then
        local moved = self.right:match(FIRST) or ""
        self.left, self.right = self.left .. moved, self.right:sub(#moved + 1)
      elseif key == "\1" or key == "\27[H" or key == "\27OH" or key == "\27[1~" then
        self.left, self.right = "", self.left .. self.right
      elseif key == "\5" or key == "\27[F" or key == "\27OF" or key == "\27[4~" then
        self.left, self.right = self.left .. self.right, ""
      elseif key == "\16" or key == "\27[A" or key == "\27OA" then
        self:recall(self.at - 1)
      elseif key == "\14" or key == "\27[B" or key == "\27OB" then
        self:recall(self.at + 1)
      elseif key == "\12" then
        self.clear = true
      elseif key == "\11" then
        self.right = ""
      elseif key == "\21" then
        self.left = ""
      elseif key == "\23" then
        self.left = self.left:gsub("[^%s]*%s*$", "")
      elseif key == "\t" then
        self.left = self.left .. "  "
      elseif key >= " " and c ~= "\27" then
        self.left = self.left .. key
      end
    end
    return "more"
  end
end

local record LineEditor
  type Outcome = Outcome
  type History = History
  type Paint = Paint

  record Answer
    outcome: Outcome
    --- What was typed.
    text: string
  end

  --- The line and where its caret is.
  type State = Line

  --- An empty line after `prompt`.
  new: function(prompt: string, paint: Paint, history: History): State

  --- Reads one line from the terminal `input`, which shows it at `output`; nil and why where either fails.
  read: function(input: integer, output: integer, prompt: string, paint: Paint, history: History): (Answer) | (nil, Failure)
end

function LineEditor.new(prompt: string, paint: LineEditor.Paint, history: LineEditor.History): LineEditor.State
  return { prompt = prompt, paint = paint, history = history, left = "", right = "", at = #history.lines + 1, mine = "", row = 0, clear = false, rest = "" }
end

--- Writes all of `text`.
local function put(fd: integer, text: string): (true) | (nil, Failure)
  local at = 1
  while at <= #text do
    local count, _, errno = sys.write(fd, text:sub(at))
    if count ~= nil then
      at = at + count
    elseif errno == sys.EAGAIN then
      local ready, late = Poll.writable(fd)
      if ready == nil then return nil, late end
    elseif errno ~= sys.EINTR then
      return nil, Failure.system(errno)
    end
  end
  return true
end

function LineEditor.read(input: integer, output: integer, prompt: string, paint: LineEditor.Paint,
                         history: LineEditor.History): (LineEditor.Answer) | (nil, Failure)
  local saved, _, errno = sys.tcgetattr(input)
  if saved == nil then return nil, Failure.system(errno) end
  local raw, _, refused = sys.tcraw(input)
  if not raw then return nil, Failure.system(refused) end
  local _ <close> = Defer.new(function() local _, _ = sys.tcsetattr(input, saved) end)
  local state = LineEditor.new(prompt, paint, history)
  while true do
    local outcome = state:take(history.ahead)
    history.ahead = state.rest
    local size, _ = sys.winsize(output)
    local columns = if size ~= nil and size.columns > 0 then size.columns else 80 end
    local text = state.left .. state.right
    if outcome ~= "more" then state.left, state.right = text, "" end
    local shown, lost = put(output, state:drawn(columns) ..
        (if outcome == "interrupted" then "^C" else "" end) .. (if outcome == "more" then "" else "\r\n" end))
    if shown == nil then return nil, lost end
    if outcome ~= "more" then
      local lines = history.lines
      if outcome == "line" and text:find("%S") ~= nil and lines[#lines] ~= text then
        lines[#lines + 1] = text
        if #lines > KEPT then table.remove(lines, 1) end
      end
      return { outcome = outcome, text = text }
    end
    local ready, late = Poll.readable(input)
    if ready == nil then return nil, late end
    local keys, _, failed = sys.read(input, 4096)
    if keys == "" then return { outcome = "end", text = "" } end
    if keys ~= nil then
      history.ahead = history.ahead .. keys
    elseif failed ~= sys.EAGAIN and failed ~= sys.EINTR then
      return nil, Failure.system(failed)
    end
  end
end

return LineEditor
