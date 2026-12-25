--- A line typed on a terminal, shown in color as it is typed, with the keys of a shell: the arrows, Home and End, the lines
--- typed before, Tab, and Ctrl-A, B, C, D, E, F, K, L, N, P, T, U and W.
---
--- [`LineEditor.State`] is the line and its keys, and asks nothing of the system; [`LineEditor.read`] is the terminal
--- around it. The terminal is raw only while a line is read, so what runs between two lines has it as it was, and what is
--- typed ahead of it. A raw terminal makes no signal of a key: Ctrl-C gives the line up, and Ctrl-Z does nothing. It goes
--- on to do what it did at the ends of lines, for what runs beside the line writes them.

local Defer = require("cosmic.defer")
local Descriptor = require("internal.shell.descriptor")
local Env = require("cosmic.env")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local TerminalText = require("internal.build.terminal_text")
local sys = require("cosmic.sys")

--- One character at the start of a text, or at its end.
local FIRST <const> = "^[^\128-\191][\128-\191]*"
local LAST <const> = "[^\128-\191]?[\128-\191]*$"

--- How many lines a history keeps.
local KEPT <const> = 1000

--- How many of the words that Tab finds are shown.
local SHOWN <const> = 100

--- The characters between U+231A and U+1F265 that are no letters and take two columns, each run as its first and its last.
local WIDE <const>: {{integer}} = {
  { 0x231A, 0x231B }, { 0x23E9, 0x23EC }, { 0x23F0, 0x23F0 }, { 0x23F3, 0x23F3 }, { 0x25FD, 0x25FE }, { 0x2614, 0x2615 },
  { 0x2648, 0x2653 }, { 0x267F, 0x267F }, { 0x2693, 0x2693 }, { 0x26A1, 0x26A1 }, { 0x26AA, 0x26AB }, { 0x26BD, 0x26BE },
  { 0x26C4, 0x26C5 }, { 0x26CE, 0x26CE }, { 0x26D4, 0x26D4 }, { 0x26EA, 0x26EA }, { 0x26F2, 0x26F3 }, { 0x26F5, 0x26F5 },
  { 0x26FA, 0x26FA }, { 0x26FD, 0x26FD }, { 0x2705, 0x2705 }, { 0x270A, 0x270B }, { 0x2728, 0x2728 }, { 0x274C, 0x274C },
  { 0x274E, 0x274E }, { 0x2753, 0x2755 }, { 0x2757, 0x2757 }, { 0x2795, 0x2797 }, { 0x27B0, 0x27B0 }, { 0x27BF, 0x27BF },
  { 0x2B1B, 0x2B1C }, { 0x2B50, 0x2B50 }, { 0x2B55, 0x2B55 }, { 0x1F004, 0x1F004 }, { 0x1F0CF, 0x1F0CF },
  { 0x1F18E, 0x1F18E }, { 0x1F191, 0x1F19A }, { 0x1F200, 0x1F265 },
}

--- How many columns the code point `c` takes: 0 for a mark on the one before it, 2 for one of East Asia or an emoji. An
--- emoji of several joined code points is taken for as wide as they are apart.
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

--- `text` as it is shown: a tab as two spaces, and what the terminal would act on, or is no character, escaped. The
--- joiners of emoji and of words stay.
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

--- `prompt` without what in it moves nothing: its colors, what it tells the terminal of itself, and control characters.
--- One that is no valid text has a mark in place of each byte of its characters.
local function bare(prompt: string): string
  local text = prompt:gsub("\27%[[0-?]*[ -/]*[@-~]", ""):gsub("\27%][^\7\27]*\7", ""):gsub("\27%][^\7\27]*\27\\", "")
    :gsub("\27[ -/]+[0-~]", ""):gsub("%c", "")
  return if utf8.len(text, 1, -1, true) ~= nil then text else text:gsub("[\128-\255]", "?") end
end

--- What all of `words` begin with, whole characters of it.
local function shared(words: {string}): string
  local out = words[1] or ""
  for _, word in ipairs(words) do
    while word:sub(1, #out) ~= out do
      out = out:gsub(LAST, "")
    end
  end
  return out
end

--- `words` in columns, for a terminal of `columns`.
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

--- Whose a line is: that of whoever's prompt it is, or words for the other one ([`Other`]).
local enum Way
  "line"
  "words"
end

--- What outlives a line: those before it, and the keys read past its end.
local record History
  lines: mut {string}
  mut ahead: string
  --- Whether `ahead` begins inside a paste, which the terminal puts between two marks.
  mut pasting?: boolean
  --- Whose the next line is, until it is empty; see `to` of the line.
  mut to?: Way
end

--- Another reader of lines than the one whose prompt it is, as an agent beside a shell. Ctrl-T gives a line to the other one.
local record Other
  --- What stands in the prompt in place of its sign, `$` or the like, while the line is the other's.
  sign: string
  --- Whether a line is the other's, where the person does not say.
  takes: function(text: string): boolean
end

--- The colors of a line's text, as escapes that move nothing.
local type Paint = function(text: string): string

--- How the text before the caret may go on: how many bytes of it stay, and the words that may follow those.
local type Finish = function(left: string): integer, {string}

--- The line and where its caret is.
local class Line
  prompt: string
  paint: Paint
  history: History
  --- What Tab asks; where it is nil, Tab types two spaces.
  finish?: Finish
  other?: Other
  --- Whose the person said that the line is, until it is empty.
  mut to?: Way
  --- The text that was drawn last as the other's; nil where it was not, or where another line stands there since.
  mut words?: string
  --- The words that Tab found and that are to be shown.
  mut found: {string}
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
    self.at, self.to, self.words = at, nil, nil
    self.left, self.right = lines[at] or self.mine, ""
  end

  --- Puts what [`Finish`] says in place of the last word: the one word there is, or as much as all have. Where that is no
  --- more than what is there, the words are shown.
  function go_on(self, finish: Finish)
    local kept, words = finish(self.left)
    local more = shared(words)
    if #words == 1 or #more > #self.left - kept then
      self.left = self.left:sub(1, kept) .. more
    else
      self.found = words
    end
  end

  --- The prompt, with the sign of whoever has the line as it stands.
  function signed(self): string
    local other, text = self.other, self.left .. self.right
    if text:find("%S") == nil then self.to = nil end
    self.words = nil
    if other == nil or text:find("%S") == nil or self.to == "line" or (self.to == nil and not other.takes(text)) then
      return self.prompt
    end
    self.words = text
    -- The sign may be followed by what puts the colors back.
    local head, colors = self.prompt:match("^(.-)[$%%#>](\27%[[%d;]*m) ?$")
    if head ~= nil and colors ~= nil then return head .. colors .. other.sign end
    return self.prompt:gsub("[$%%#>] ?$", "") .. other.sign
  end

  --- What takes the place of the line on a terminal of `columns`: the escapes that go back to where it began, its text, and
  --- those that put the caret in its place.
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

  --- Takes the bytes of `keys`, up to the end of the line: what they came to, with those that are left in `rest`.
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
        -- Pasted text may hold what a terminal obeys, or shows as nothing. The joiners of emoji and of words are no such ones.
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
    --- Whether it is the other's: its sign was shown before Enter, so nothing that came all at once is.
    words: boolean
  end

  --- The line and where its caret is.
  type State = Line

  --- An empty line after `prompt`.
  new: function(prompt: string, paint: Paint, history: History, finish?: Finish, other?: Other): State

  --- Reads one line from the terminal `input`, which shows it at `output`; nil and why where either fails. The caller holds
  --- a [`Signal.guard`], so that no signal ends the program while the terminal is raw.
  read: function(input: integer, output: integer, prompt: string, paint: Paint, history: History, finish?: Finish, other?: Other): (Answer) | (nil, Failure)

  --- Whether a line can be typed so at `input` and shown at `output`: both are a terminal whose modes can be set.
  fits: function(input: integer, output: integer): boolean
end

--- Whether the terminal `fd` is one whose modes can be set.
local function has_modes(fd: integer): boolean
  local modes, _ = sys.tcgetattr(fd)
  return modes ~= nil
end

function LineEditor.fits(input: integer, output: integer): boolean
  return has_modes(input) and Proc.tty(input) and Proc.tty(output) and Env.get("TERM") ~= "dumb"
end

function LineEditor.new(prompt: string, paint: LineEditor.Paint, history: LineEditor.History, finish?: LineEditor.Finish, other?: LineEditor.Other): LineEditor.State
  local to = history.to
  history.to = nil
  return { prompt = prompt, paint = paint, history = history, finish = finish, other = other, to = to, words = nil, found = {}, left = "", right = "", at = #history.lines + 1, mine = "", row = 0, clear = false, rest = "" }
end

--- How many columns the terminal `fd` has.
local function columns_of(fd: integer): integer
  local size, _ = sys.winsize(fd)
  return if size ~= nil and size.columns > 0 then size.columns else 80 end
end

--- The keys that the terminal `input` has, at least one, or "" at its end. They are read one byte at a time, up to one that
--- ends the line: what comes after it stays in the terminal, for what the line runs.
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
    -- In this order, so that who sees the mark can type to what comes next.
    local _, _ = sys.tcsetattr(input, saved)
    local _, _ = Descriptor.write(output, "\27[?2004l")
  end)
  local state = LineEditor.new(prompt, paint, history, finish, other)
  -- What was printed before may have left its last line with no end, which the first drawing would clear: these spaces go
  -- on to the next row then, and fill this one where it is empty.
  -- The terminal is asked to mark what is pasted.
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
      -- What came all at once was never shown with the sign. Of a line that was, the end may come with its Enter.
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
