--- Terminal line editor, colored as you type, with shell key bindings: arrow keys, Home, End, history, Tab, and
--- Ctrl-A, B, C, D, E, F, K, L, N, P, T, U and W.
---
--- [`LineEditor.State`] handles the line and keys without system calls. [`LineEditor.read`] drives it on a terminal.
--- The terminal is in raw mode only while reading a line, so code running between lines sees the original terminal
--- settings and any input typed ahead. A raw terminal generates no signals for keys: Ctrl-C cancels the line, and
--- Ctrl-Z does nothing. The terminal keeps its existing end-of-line handling because code running alongside the line
--- writes line endings.

local Defer = require("cosmic.defer")
local Descriptor = require("internal.shell.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local TerminalText = require("cosmic.terminal_text")
local sys = require("cosmic.sys")

--- Patterns for one character at the start or end of a string.
local FIRST <const> = "^[^\128-\191][\128-\191]*"
local LAST <const> = "[^\128-\191]?[\128-\191]*$"

--- Maximum number of lines kept in history.
local KEPT <const> = 1000

--- Maximum number of Tab completions shown.
local SHOWN <const> = 100

--- Non-letter characters between U+231A and U+1F265 that take two columns, each run given as its first and last code
--- points.
local WIDE <const>: {{integer}} = {
  { 0x231A, 0x231B }, { 0x23E9, 0x23EC }, { 0x23F0, 0x23F0 }, { 0x23F3, 0x23F3 }, { 0x25FD, 0x25FE }, { 0x2614, 0x2615 },
  { 0x2648, 0x2653 }, { 0x267F, 0x267F }, { 0x2693, 0x2693 }, { 0x26A1, 0x26A1 }, { 0x26AA, 0x26AB }, { 0x26BD, 0x26BE },
  { 0x26C4, 0x26C5 }, { 0x26CE, 0x26CE }, { 0x26D4, 0x26D4 }, { 0x26EA, 0x26EA }, { 0x26F2, 0x26F3 }, { 0x26F5, 0x26F5 },
  { 0x26FA, 0x26FA }, { 0x26FD, 0x26FD }, { 0x2705, 0x2705 }, { 0x270A, 0x270B }, { 0x2728, 0x2728 }, { 0x274C, 0x274C },
  { 0x274E, 0x274E }, { 0x2753, 0x2755 }, { 0x2757, 0x2757 }, { 0x2795, 0x2797 }, { 0x27B0, 0x27B0 }, { 0x27BF, 0x27BF },
  { 0x2B1B, 0x2B1C }, { 0x2B50, 0x2B50 }, { 0x2B55, 0x2B55 }, { 0x1F004, 0x1F004 }, { 0x1F0CF, 0x1F0CF },
  { 0x1F18E, 0x1F18E }, { 0x1F191, 0x1F19A }, { 0x1F200, 0x1F265 },
}

--- Returns the number of columns code point `c` takes: 0 for a combining mark on the preceding character, and 2 for
--- an East Asian character or an emoji. An emoji made of several joined code points is counted as wide as those code
--- points are separately.
local function cells_of(c: integer): integer
  if c < 0x300 then return 1 end
  if c <= 0x36F or (c >= 0x1AB0 and c <= 0x1AFF) or (c >= 0x1DC0 and c <= 0x1DFF) or (c >= 0x200B and c <= 0x200F) or
      (c >= 0x20D0 and c <= 0x20FF) or (c >= 0xFE00 and c <= 0xFE0F) or (c >= 0xFE20 and c <= 0xFE2F) or
      (c >= 0x1F3FB and c <= 0x1F3FF) then
    return 0
  end
  if (c >= 0x231A and c <= 0x2B55) or (c >= 0x1F004 and c <= 0x1F265) then
    for _, run in ipairs(WIDE) do
      if c >= (run[1] or 0) and c <= (run[2] or 0) then return 2 end
    end
    return 1
  end
  if (c >= 0x1100 and c <= 0x115F) or (c >= 0x2E80 and c <= 0xA4CF) or (c >= 0xAC00 and c <= 0xD7A3) or
      (c >= 0xF900 and c <= 0xFAFF) or (c >= 0xFE30 and c <= 0xFE6F) or (c >= 0xFF00 and c <= 0xFF60) or
      (c >= 0x1F300 and c <= 0x1FAFF) or (c >= 0x20000 and c <= 0x3FFFD) then
    return 2
  end
  return 1
end

--- Returns the ending position of `text` written from column 0 on a terminal of width `columns`: the 0-based row, and
--- the number of columns taken on that row (which may equal `columns`).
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

--- Returns `text` for display: each tab becomes two spaces, and terminal controls and invalid characters are escaped.
--- Emoji and word joiners stay.
local function visible(text: string): string
  if text:find("[\0-\31\127-\255]") == nil then return text end
  text = text:gsub("\t", "  ")
  local out: mut {string} = {}
  local at = 1
  while true do
    local from, to = text:find("\226\128[\140\141]", at)
    out[#out + 1] = TerminalText.escape(text:sub(at, (from or 0) - 1), { strict_utf8 = true })
    if from == nil then return table.concat(out) end
    out[#out + 1] = text:sub(from, to)
    at = from + 3
  end
end

--- Returns `prompt` without sequences that do not move the cursor: colors, terminal sequences, and control
--- characters. If the result is not valid text, each non-ASCII byte becomes a question mark.
local function bare(prompt: string): string
  local text = prompt:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\7\27]*\27\\", "")
    :gsub("\27[ -/]+[0-~]", ""):gsub("%c", "")
  return if utf8.len(text, 1, -1, true) ~= nil then text else text:gsub("[\128-\255]", "?") end
end

--- Returns the longest common prefix of `words`, ending on a whole character boundary.
local function shared(words: {string}): string
  local out = words[1] or ""
  for _, word in ipairs(words) do
    while word:sub(1, #out) ~= out do
      out = out:gsub(LAST, "")
    end
  end
  return out
end

--- Formats `words` in columns for a terminal of width `columns`.
local function in_columns(words: {string}, columns: integer): string
  local cells: mut {string} = {}
  local widest = 0
  for i, word in ipairs(words) do
    if i > SHOWN then break end
    cells[i] = TerminalText.escape(word, { strict_utf8 = true }):gsub("%s+$", "")
    widest = math.max(widest, utf8.len(cells[i]!) or #cells[i]!)
  end
  local across = math.max(1, columns // (widest + 2))
  local down = (#cells + across - 1) // across
  local out: mut {string} = {}
  for row = 1, down do
    local line: mut {string} = {}
    for at = row, #cells, down do
      local cell = cells[at]!
      line[#line + 1] = cell .. (" "):rep(widest + 2 - (utf8.len(cell) or #cell))
    end
    out[#out + 1] = table.concat(line):gsub("%s+$", "") .. "\r\n"
  end
  if #words > #cells then out[#out + 1] = ("and %d more\r\n"):format(#words - #cells) end
  return table.concat(out)
end

--- Result of handling key input.
local enum Outcome
  --- More input is needed.
  "more"
  --- Enter: the line is complete.
  "line"
  --- Ctrl-C: the line is canceled.
  "interrupted"
  --- Ctrl-D in an empty line, or the end of the input.
  "end"
end

--- Destination of a line: the prompt's own reader, or words for [`Other`].
local enum Way
  "line"
  "words"
end

--- State that persists across lines: previous lines, and keys already read past the end of the current line.
local record History
  lines: mut {string}
  mut ahead: string
  --- True if `ahead` begins inside a paste, which the terminal wraps between two markers.
  mut pasting?: boolean
end

--- A second line reader alongside the prompt's own reader, such as an agent beside a shell. Ctrl-T switches the line
--- to this reader.
local record Other
  --- The string that replaces the prompt sign, such as `$`, while the line belongs to the other mode.
  sign: string
  --- Returns true if `text` is the other's when the user does not specify.
  takes: function(text: string): boolean
end

--- Returns `text` with color escapes that do not move the caret.
local type Paint = function(text: string): string

--- Returns how many bytes of `left` (the text before the caret) stay and the words that may follow them.
local type Finish = function(left: string): integer, {string}

--- The line and where its caret is.
local class Line
  prompt: string
  paint: Paint
  history: History
  --- Called on Tab; if nil, Tab inserts two spaces.
  finish?: Finish
  other?: Other
  --- Who the user said the line belongs to, until the line is empty.
  mut to?: Way
  --- The text last drawn as the other's. Nil if it was not, or if another line has replaced it.
  mut words?: string
  --- The words Tab found to show.
  mut found: {string}
  --- The characters before the caret and after it.
  mut left: string
  mut right: string
  --- The index of the shown history line, or one past the last entry for the new line. Meanwhile, `mine` holds the
  --- new line's text.
  mut at: integer
  mut mine: string
  --- The caret's 0-based row below the prompt's starting row, as last drawn.
  mut row: integer
  --- Whether to clear the terminal before drawing the line.
  mut clear: boolean
  --- The keys left by `take`: those after the end of the line, or an incomplete key.
  mut rest: string

  --- Shows line `at` of the history, or the new line past its end.
  function recall(self, at: integer)
    local lines = self.history.lines
    if at < 1 or at > #lines + 1 then return end
    if self.at == #lines + 1 then self.mine = self.left .. self.right end
    self.at, self.to, self.words = at, nil, nil
    self.left, self.right = lines[at] or self.mine, ""
  end

  --- Replaces the last word using [`Finish`] with the single match or the shared prefix of all matches. If that adds
  --- nothing to what is already there, shows the matching words.
  function go_on(self, finish: Finish)
    local kept, words = finish(self.left)
    local more = shared(words)
    if #words == 1 or #more > #self.left - kept then
      self.left = self.left:sub(1, kept) .. more
    else
      self.found = words
    end
  end

  --- Returns the prompt with the sign of whoever currently has the line.
  function signed(self): string
    local other, text = self.other, self.left .. self.right
    if text:find("%S") == nil then self.to = nil end
    self.words = nil
    if other == nil or text:find("%S") == nil or self.to == "line" or (self.to == nil and not other.takes(text)) then
      return self.prompt
    end
    self.words = text
    -- The sign may be followed by escape sequences that reset the colors.
    local head, colors = self.prompt:match("^(.-)[$%%#>](\27%[[%d;]*m) ?$")
    if head ~= nil and colors ~= nil then return head .. colors .. other.sign end
    return self.prompt:gsub("[$%%#>] ?$", "") .. other.sign
  end

  --- Returns the string that redraws the line on a terminal with `columns` columns: escapes to return to its start,
  --- its text, and escapes to place the caret.
  function drawn(self, columns: integer): string
    if #self.found > 0 then
      -- The line stays above the words, and is drawn again below them.
      local words, right = self.found, self.right
      self.found = {}
      self.left, self.right = self.left .. right, ""
      local above = self:drawn(columns) .. "\r\n" .. in_columns(words, columns)
      self.left, self.right = self.left:sub(1, #self.left - #right), right
      self.row = 0
      return above .. self:drawn(columns)
    end
    local up = if self.clear then "\27[H\27[2J" elseif self.row > 0 then ("\27[%dA"):format(self.row) else "" end
    self.clear = false
    local left, right = visible(self.left), visible(self.right)
    local prompt = self:signed()
    local before = bare(prompt) .. left
    local row, column = ends_at(before, columns)
    local last, taken = ends_at(before .. right, columns)
    -- A terminal waits at the end of a full row: a caret there goes on to the next.
    if column == columns then
      row, column = row + 1, 0
    end
    local text = up .. "\r\27[J" .. prompt .. self.paint(left .. right)
    if taken == columns then
      text = text .. "\r\n"
      last = last + 1
    end
    self.row = row
    return text .. (if last > row then ("\27[%dA"):format(last - row) else "" end) .. "\r" ..
      (if column > 0 then ("\27[%dC"):format(column) else "" end)
  end

  --- Processes the bytes of `keys` up to the end of the line. Returns the outcome and leaves any remaining bytes in
  --- `rest`.
  function take(self, keys: string): Outcome
    self.rest = ""
    local at = 1
    while at <= #keys do
      local typed = keys:match("^[ -~]+", at)
      if typed ~= nil then
        self.left = self.left .. typed
        at = at + #typed
        continue
      end
      local c = keys:sub(at, at)
      local key = c
      if c == "\27" then
        local escape = keys:match("^\27%[[0-?]*[ -/]*[@-~]", at) or keys:match("^\27O[@-~]", at)
        if escape == nil then
          if keys:find("^\27O?$", at) ~= nil or keys:find("^\27%[[0-?]*[ -/]*$", at) ~= nil then
            self.rest = keys:sub(at)
            return "more"
          end
          -- Alt and a key, which does nothing, or Escape before a key that has its own meaning.
          local broken = keys:match("^\27%[[0-?]*[ -/]*", at)
          at = at + (if broken ~= nil then #broken elseif keys:find("^[ -~]", at + 1) ~= nil then 2 else 1 end)
          continue
        end
        if escape == "\27[200~" or escape == "\27[201~" then
          self.history.pasting = escape == "\27[200~"
          at = at + #escape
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
        -- Pasted text may contain characters that a terminal executes or hides, which are dropped. The zero-width
        -- non-joiner (U+200C) and joiner (U+200D) are kept, because some scripts and emoji are written with them.
        local code = utf8.codepoint(key)
        if code ~= nil and code ~= 0x200C and code ~= 0x200D and TerminalText.spoofing(code) then
          at = at + #key
          continue
        end
      end
      at = at + #key
      -- A key that came alone was pressed: the program that ran, or the terminal, took the end of the paste.
      if #key == #keys and key:find("^%c") ~= nil and key ~= "\r" and key ~= "\n" and key ~= "\t" then
        self.history.pasting = false
      end
      -- What is pasted is text, whatever keys its bytes are.
      if self.history.pasting == true and #key == 1 and key ~= "\r" and key ~= "\n" and key ~= "\t" then
        continue
      end
      if self.history.pasting == true and c == "\27" then continue end
      if key == "\r" or key == "\n" then
        self.rest = keys:sub(at)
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
      elseif key == "\20" then
        if self.other ~= nil then
          local shown = self.words
          self.to = if self:signed() ~= self.prompt then "line" else "words" end
          self.words = shown
        end
      elseif key == "\11" then
        self.right = ""
      elseif key == "\21" then
        self.left = ""
      elseif key == "\23" then
        self.left = self.left:gsub("[^%s]*%s*$", "")
      elseif key == "\t" then
        local finish = self.finish
        if self.history.pasting == true then
          self.left = self.left .. "\t"
        elseif finish ~= nil then
          self:go_on(finish)
        else
          self.left = self.left .. "  "
        end
      elseif key >= " " and c ~= "\27" then
        self.left = self.left .. key
      end
      if self.left == "" and self.right == "" then self.to, self.words = nil, nil end
    end
    return "more"
  end
end

local record LineEditor
  type Outcome = Outcome
  type History = History
  type Paint = Paint
  type Finish = Finish
  type Other = Other

  record Answer
    outcome: Outcome
    --- What was typed.
    text: string
    --- Whether the end of the line was pasted, not typed.
    pasted: boolean
    --- True if the line is the other's: its sign was shown before Enter, so input that arrived all at once is not.
    words: boolean
  end

  --- The line and where its caret is.
  type State = Line

  --- Returns an empty line after `prompt`.
  new: function(prompt: string, paint: Paint, history: History, finish?: Finish, other?: Other): State

  --- Reads one line from the terminal `input` and displays it on `output`. Returns nil and a failure if either fails.
  --- The caller holds a [`Signal.guard`] so no signal ends the program while the terminal is raw.
  read: function(input: integer, output: integer, prompt: string, paint: Paint, history: History, finish?: Finish, other?: Other): (Answer) | (nil, Failure)

  --- Returns true if a line can be edited on `input` and displayed on `output`: both are terminals whose modes can be
  --- set.
  fits: function(input: integer, output: integer): boolean
end

--- Returns true if the terminal `fd` has modes that can be set.
local function has_modes(fd: integer): boolean
  local modes, _ = sys.tcgetattr(fd)
  return modes ~= nil
end

function LineEditor.fits(input: integer, output: integer): boolean
  return has_modes(input) and Proc.tty(input) and Proc.tty(output) and Env.get("TERM") ~= "dumb"
end

function LineEditor.new(prompt: string, paint: LineEditor.Paint, history: LineEditor.History, finish?: LineEditor.Finish, other?: LineEditor.Other): LineEditor.State
  return { prompt = prompt, paint = paint, history = history, finish = finish, other = other, to = nil, words = nil, found = {}, left = "", right = "", at = #history.lines + 1, mine = "", row = 0, clear = false, rest = "" }
end

--- Returns the number of columns of the terminal `fd`.
local function columns_of(fd: integer): integer
  local size, _ = sys.winsize(fd)
  return if size ~= nil and size.columns > 0 then size.columns else 80 end
end

--- Reads and returns at least one key from the terminal `input`, or "" at end of input. Reads one byte at a time up
--- to a byte that ends the line, leaving anything after it in the terminal for what the line runs.
local function pressed(input: integer): (string) | (nil, Failure)
  local out: mut {string} = {}
  while true do
    local ready, late = Poll.readable(input, if #out > 0 then 0 else nil end)
    if ready == nil then
      if late.kind == "timeout" then return table.concat(out) end
      return nil, late
    end
    local key, _, errno = sys.read(input, 1)
    if key ~= nil then
      out[#out + 1] = key
      if key == "" or key:find("[\r\n]") ~= nil then return table.concat(out) end
    elseif errno ~= sys.EAGAIN and errno ~= sys.EINTR then
      return nil, Failure.system(errno)
    end
  end
end

function LineEditor.read(input: integer, output: integer, prompt: string, paint: LineEditor.Paint,
                         history: LineEditor.History, finish?: LineEditor.Finish, other?: LineEditor.Other): (LineEditor.Answer) | (nil, Failure)
  local saved, _, errno = sys.tcgetattr(input)
  if saved == nil then return nil, Failure.system(errno) end
  local raw, _, refused = sys.tcraw(input, "kept")
  if not raw then return nil, Failure.system(refused) end
  local _ <close> = Defer.new(function()
    -- In this order, so whoever sees the mark can type to what comes next.
    local _, _ = sys.tcsetattr(input, saved)
    local _, _ = Descriptor.write(output, "\27[?2004l")
  end)
  local state = LineEditor.new(prompt, paint, history, finish, other)
  -- Previous output may have left a line without a newline, which the first draw would clear. These spaces wrap to
  -- the next row if so, or fill the current row if it is empty. Also asks the terminal to mark pasted text.
  local begun, broken = Descriptor.write(output, "\27[?2004h" .. (" "):rep(columns_of(output)) .. "\r")
  if begun == nil then return nil, broken end
  while true do
    local outcome = state:take(history.ahead)
    local seen = state.words
    history.ahead = state.rest
    local columns = columns_of(output)
    local text = state.left .. state.right
    local words = false
    if outcome == "line" and history.pasting ~= true and other ~= nil then
      -- Input that arrived all at once was never shown with the sign. For a line that was, the end may come with its
      -- Enter.
      words = seen ~= nil and state:signed() ~= prompt
      if not words and state.to == "words" then
        -- It was turned with its Enter: the sign is shown first, and another Enter sends it.
        outcome = "more"
      end
    end
    if outcome ~= "more" then
      state.left, state.right = text, ""
      state.to = if words then "words" else "line" end
    end
    local shown, lost = Descriptor.write(output, state:drawn(columns) ..
        (if outcome == "interrupted" then "^C" else "" end) .. (if outcome == "more" then "" else "\r\n" end))
    if shown == nil then return nil, lost end
    if outcome ~= "more" then
      local lines = history.lines
      if outcome == "line" and text:find("%S") ~= nil and lines[#lines] ~= text then
        lines[#lines + 1] = text
        if #lines > KEPT then table.remove(lines, 1) end
      end
      return { outcome = outcome, text = text, pasted = history.pasting == true, words = words }
    end
    local keys, lost_keys = pressed(input)
    if keys == nil then return nil, lost_keys end
    if keys == "" then return { outcome = "end", text = "", pasted = false, words = false } end
    history.ahead = history.ahead .. keys
  end
end

return LineEditor
