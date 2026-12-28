--- @public
--- A text that several writers change: a person who types and an agent that edits, in one program. A [`Text.Buffer`] holds
--- the text with its changes, undo and redo for each writer, and marks that move along with the text. It counts places in
--- bytes, in lines and in UTF-16 units, as a browser does.
---
---     local text = Text.new("one\ntwo\n")
---     local mark = text:mark(5, 7) -- "two"
---     text:replace(1, 3, "first", { by = "will" })!
---     print(text:body():sub(mark.start, mark.stop)) -- two
---     text:undo("will")
---     print(text:body()) -- one\ntwo\n
---
--- A place is a byte from 1, and a part of a text is its first and last byte, `start` and `stop`, as [`string.sub`] and
--- [`cosmic.regex`] have them. An empty part has `stop` at `start - 1`: it is the place before the byte `start`.
---
--- Writers do not wait for each other. A change says the [`Text.Buffer.version`] that its writer saw, and is moved over
--- what others changed since. Where two change the same words, those of both stay. An undo takes back what its own writer
--- did, and leaves what others wrote since, also in the middle of it. For one undo of all changes, whoever made them, give
--- all writers one name.
---
--- Text that somebody takes away and puts back by hand is new text. Marks and undo steps that were about it do not come back.
--- An undo of one of the last changes gives the others their steps back too, if all that was changed since was undone as well.

local Clock = require("cosmic.clock")
local Diff = require("cosmic.diff")
local Failure = require("cosmic.failure")
local Shape = require("cosmic.shape")

local record Text
  --- A part of a [`Text.Buffer`] that moves along with the text. Text put in at either end stays outside. Where a change replaces a part of its text, the mark covers what stands there now.
  --- When its text goes, it is empty at that place, also after an undo brings the text back.
  record Mark
    --- Its first byte.
    mut start: integer
    --- Its last byte: `start - 1` where it is empty.
    mut stop: integer
  end

  --- One place that a [`Text.Change`] changed. To make the change on the old text, go through the parts in order: at the byte `start`, `now` takes the place of `was`. Each `start`
  --- is right at that moment, and also in the new text.
  record Part
    --- Where `now` begins.
    start: integer
    --- What stood there, empty where text was put in.
    was: string
    --- What stands there, empty where text was taken away.
    now: string
  end

  --- A change that was made.
  record Change
    --- The version of the text after it.
    version: integer
    --- Who made it, nil where nobody was named.
    by?: string
    --- What changed, in order: nothing where the text was so already, which makes no new version.
    parts: {Part}
  end

  --- How a change is made.
  record Options
    --- Who makes it, so that [`Text.Buffer.undo`] can take it back for them. A change by nobody, such as the output of a program, is not taken back.
    by?: string
    --- The version of the text that the writer saw, the text as it is unless given. The change means that text with what `by` changed since, so an editor need not wait for the answer to one
    --- change before it sends the next. For that, each editor that is open has its own name. A writer names the version of the last answer after an undo, a redo or a change without a version, and
    --- goes back to no version before one that they named. Text goes before what others put at the same place meanwhile, as a person at the end of
    --- the text goes on with their line. The last 1,000 changes are known, fewer where they are large: a change from before them is refused.
    version?: integer
    --- Whether a person typed it. What a writer types at one place without a pause of a second, up to the end of a line, is one step of undo.
    typed?: boolean
  end

  --- One place that a kept step changes: `now` takes the place of the bytes from `from` to before `past`.
  record Piece
    --- The first byte of that place.
    from: integer
    --- The byte after it.
    past: integer
    --- What is to stand there.
    now: string
  end

  --- What a writer can take back, and make again, the last step at the end of each list.
  record Steps
    --- What [`Text.Buffer.undo`] makes.
    undo: {{Piece}}
    --- What [`Text.Buffer.redo`] makes.
    redo: {{Piece}}
  end

  --- A text and its undo as plain data ([`Text.Buffer.save`]).
  record Saved
    --- The text.
    body: string
    --- The steps of each writer, by name.
    writers: {string: Steps}
  end

  --- A text with its changes, returned by [`Text.new`].
  interface Buffer
    --- The text as it is.
    body: function(self: Buffer): string
    --- Counts the changes, from 0. A writer that changes the text later names the version that it saw.
    version: function(self: Buffer): integer
    --- Puts `now` in the place of the bytes `start` to `stop`: `stop` is `start - 1` to put text in before `start`, and `#text:body()` is the last byte. Returns the change. A part that ends in the middle of a letter cuts it. Nil and why where the text has no such part, or `opts.version` is too old.
    ---
    ---     text:replace(#text:body() + 1, #text:body(), "one more line\n")!
    replace: function(self: Buffer, start: integer, stop: integer, now: string, opts?: Options): (Change) | (nil, Failure)
    --- Makes the text `body`, by changing only the words that differ: what stays keeps its marks. With `opts.version` it is that version, changed by its writer to `body`, and what others changed
    --- since stays. That is how an editor that has only its whole text gives it back. Returns the change. Nil and why where `opts.version` is too old.
    set: function(self: Buffer, body: string, opts?: Options): (Change) | (nil, Failure)
    --- Takes the last step of the writer `by` back. What others wrote since stays. Nil where nothing is left to take back.
    undo: function(self: Buffer, by: string): Change?
    --- Makes again what [`undo`] took back last. Nil where there is nothing: a new change of `by` forgets what they took back.
    redo: function(self: Buffer, by: string): Change?
    --- Whether [`undo`] has something to take back for `by`.
    can_undo: function(self: Buffer, by: string): boolean
    --- Whether [`redo`] has something to make again for `by`.
    can_redo: function(self: Buffer, by: string): boolean
    --- Marks the bytes `start` to `stop`, cut to the text. The mark moves with each change as long as the program holds it.
    mark: function(self: Buffer, start: integer, stop: integer): Mark
    --- The line of the byte `at`, from 1. A line ends with its `\n`. A place outside of the text counts as its nearest end, here and below.
    line_of: function(self: Buffer, at: integer): integer
    --- The first byte of the line `line`, or of the last line where there are fewer.
    line_start: function(self: Buffer, line: integer): integer
    --- How many UTF-16 units are before the byte `at`: the offset of that place in a string of a browser, such as `selectionStart`.
    utf16_of: function(self: Buffer, at: integer): integer
    --- The byte that has `units` UTF-16 units before it, [`utf16_of`] the other way. It is the first byte of a letter, also where `units` is in the middle of one.
    utf16_start: function(self: Buffer, units: integer): integer
    --- The text and what each writer can take back, as plain data for [`Text.restore`]. Marks and versions are not in it. JSON holds it if the text and all that was taken away are UTF-8.
    save: function(self: Buffer): Saved
  end
end

local type Change = Text.Change
local type Mark = Text.Mark
local type Options = Text.Options
local type Part = Text.Part
local type Piece = Text.Piece

--- The most changes that one writer can take back, and the most that a writer may be behind.
local UNDO_MOST <const>, LOG_MOST <const> = 200, 1000
--- The most bytes, taken away and put in, of the steps in one list of a writer. The log may hold as many, and four times the text. The last change stays whatever its size.
local BYTES_MOST <const> = 256 << 10
--- A pause of a person, after which what is typed is another change.
local PAUSE <const> = Clock.seconds(1)
--- For how many of the last steps of a writer the steps of the others before them are kept.
local BEFORE_MOST <const> = 20
--- The most bytes, old and new, in which changed words are looked for.
local WORDS_MOST <const> = 16 << 10
--- The index knows the lines and units before each piece of this many bytes.
local PIECE <const> = 4096

--- What changes a text. The pieces are in order, all in bytes of the text before it, and at least one byte that stays is between two of them.
local type Operation = {Piece}

--- The steps of all other writers at one state of the text. Text that is taken away takes with it what a step says about that text, so an undo that brings the text back takes the
--- steps from here.
local record Before
  --- The states before and after the change ([`State.state`]).
  from: integer
  mut to: integer
  operations: mut {Step: Operation}
end

--- What takes one step back, or makes it again. The last of a list fits the text as it is, and each other one the text that the one after it leaves.
local record Step
  mut operation: Operation
  --- When a person typed the last of it, or nil where the next change does not join it.
  mut typed?: integer
  --- The state before it, nil where that is not known.
  mut before?: Before
  --- How many empty steps after it in its list went to the other list with it. They go back with it.
  mut with?: integer
end

--- What one writer can take back, and what they took back.
local record History
  mut undo: mut {Step}
  mut redo: mut {Step}
end

--- A change as the log keeps it, with what takes it back.
local record Logged
  operation: Operation
  inverse: Operation
  bytes: integer
end

--- A change of somebody else that a writer has not seen, as it is to be made to the text that the writer has.
local record Unseen
  version: integer
  mut operation: Operation
end

--- The text that a writer who names versions has: that of the version, with what they changed since.
local record View
  mut version: integer
  mut body: string
  --- What makes the text as it is of `body`, up to the version `upto`.
  mut unseen: mut {Unseen}
  mut upto: integer
end

--- Puts a piece at the end of `out`, into the last one where they touch.
local function add(out: mut {Piece}, from: integer, past: integer, now: string)
  if from == past and now == "" then return end
  local last = out[#out]
  if last ~= nil and last.past == from then
    table.remove(out)
    from, now = last.from, last.now .. now
  end
  out[#out + 1] = { from = from, past = past, now = now }
end

--- How many bytes `operation` adds.
local function grown(operation: Operation): integer
  local bytes = 0
  for _, piece in ipairs(operation) do
    bytes = bytes + #piece.now - (piece.past - piece.from)
  end
  return bytes
end

--- `x` as it is to be made after `c`, where both mean the same text: `c` and then `over(x, c, true)` give the text of `x` and then `over(c, x, false)`.
--- What `c` took away is not taken away again, and what each puts in stays. Before the same byte, the text of `x` goes first if `first` is set. But text in the
--- place of other text goes behind text that was put before that.
local function over(x: Operation, c: Operation, first: boolean): Operation
  -- All of `x` before `c` is the common case: a program that writes at the end.
  local last, other_first = x[#x], c[1]
  if last == nil or other_first == nil or last.past < other_first.from then return x end
  local out: mut {Piece} = {}
  if assert(x[1]).from > assert(c[#c]).past then
    local shift = grown(c)
    for _, piece in ipairs(x) do
      out[#out + 1] = { from = piece.from + shift, past = piece.past + shift, now = piece.now }
    end
    return out
  end
  -- `c[i]` is the first piece that is not wholly before the place at hand, and `shift` is what those before it add.
  local i, shift = 1, 0
  local function pass(piece: Piece)
    shift = shift + #piece.now - (piece.past - piece.from)
    i = i + 1
  end
  for _, piece in ipairs(x) do
    local from, past = piece.from, piece.past
    -- What `piece` puts in goes before what `other` puts in at the same place.
    local function leads(other: Piece): boolean
      local inserts, other_inserts = piece.from == piece.past, other.from == other.past
      return if inserts ~= other_inserts then inserts else first end
    end
    while true do
      local other = c[i]
      if other == nil or other.past > from or (other.past == from and other.from == from and leads(other)) then
        break
      end
      pass(other)
    end
    local other = c[i]
    local at = from + shift
    if other ~= nil and (other.from < from or (other.from == from and not leads(other))) then
      at = other.from + shift + #other.now
    end
    add(out, at, at, piece.now)
    while from < past do
      local its = c[i]
      if its == nil or its.from >= past then
        add(out, from + shift, past + shift, "")
        break
      end
      if its.from > from then add(out, from + shift, its.from + shift, "") end
      if its.past > past then break end
      from = math.max(from, its.past)
      pass(its)
    end
  end
  return out
end

--- `body` with `operation` made, what takes it back, and what changed.
local function made(body: string, operation: Operation): (string, Operation, {Part})
  local out: mut {string} = {}
  local inverse: mut {Piece} = {}
  local parts: mut {Part} = {}
  local at, shift = 1, 0
  for _, piece in ipairs(operation) do
    local was, start = body:sub(piece.from, piece.past - 1), piece.from + shift
    out[#out + 1] = body:sub(at, piece.from - 1)
    out[#out + 1] = piece.now
    inverse[#inverse + 1] = { from = start, past = start + #piece.now, now = was }
    parts[#parts + 1] = { start = start, was = was, now = piece.now }
    at = piece.past
    shift = shift + #piece.now - #was
  end
  out[#out + 1] = body:sub(at)
  return table.concat(out), inverse, parts
end

--- Whether the byte `at` of `text` goes on with a letter that began before it.
local function inside(text: string, at: integer): boolean
  local byte = text:byte(at)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

--- How many bytes `was` and `now` share at the beginning, and how many of the rest at the end. No letter is cut.
local function shared(was: string, now: string): (integer, integer)
  local most = math.min(#was, #now)
  local head, high = 0, most
  while head < high do
    local middle = (head + high + 1) // 2
    if was:sub(head + 1, middle) == now:sub(head + 1, middle) then
      head = middle
    else
      high = middle - 1
    end
  end
  while head > 0 and (inside(was, head + 1) or inside(now, head + 1)) do head = head - 1 end
  local tail, top = 0, most - head
  while tail < top do
    local middle = (tail + top + 1) // 2
    if was:sub(#was - middle + 1, #was - tail) == now:sub(#now - middle + 1, #now - tail) then
      tail = middle
    else
      top = middle - 1
    end
  end
  while tail > 0 and (inside(was, #was - tail + 1) or inside(now, #now - tail + 1)) do
    tail = tail - 1
  end
  return head, tail
end

--- The first byte of each line of `text`, and at the end the byte after the text.
local function line_starts(text: string): {integer}
  local out: mut {integer} = {}
  local at = 1
  while at <= #text do
    out[#out + 1] = at
    at = (text:find("\n", at, true) or #text) + 1
  end
  out[#out + 1] = #text + 1
  return out
end

--- The first byte of each word and of each other byte of `text`, and at the end the byte after the text; and these as lines, a line end as an empty one.
local function word_starts(text: string): ({integer}, string)
  local out: mut {integer} = {}
  local lines: mut {string} = {}
  local at = 1
  while at <= #text do
    local _, stop = text:find("^[%w_\128-\255]+", at)
    local past = (stop or at) + 1
    local word = text:sub(at, past - 1)
    out[#out + 1] = at
    lines[#lines + 1] = if word == "\n" then "" else word end
    at = past
  end
  out[#out + 1] = #text + 1
  return out, table.concat(lines, "\n") .. "\n"
end

--- A run that differs: the bytes `from` to before `past` of the old text, and what is there in the new one.
local type Runs = {Piece}

--- What `hunks` change of `old` to make `new`, where `olds` and `news` are the first bytes of what the hunks count.
local function runs_of(hunks: {Diff.Hunk}, new: string, olds: {integer}, news: {integer}): Runs
  local out: mut {Piece} = {}
  for _, hunk in ipairs(hunks) do
    -- A run of none is said by the one before it.
    local from = if hunk.old_count == 0 then hunk.old_start + 1 else hunk.old_start end
    local new_from = if hunk.new_count == 0 then hunk.new_start + 1 else hunk.new_start end
    out[#out + 1] = {
      from = assert(olds[from]), past = assert(olds[from + hunk.old_count]),
      now = new:sub(assert(news[new_from]), assert(news[new_from + hunk.new_count]) - 1),
    }
  end
  return out
end

--- Adds what makes `new` of `old`, which begins after the byte `before`: the words that differ, or one piece where most of them do.
local function add_words(out: mut {Piece}, before: integer, old: string, new: string)
  local head, tail = shared(old, new)
  old, new = old:sub(head + 1, #old - tail), new:sub(head + 1, #new - tail)
  before = before + head
  local whole: Runs = { { from = 1, past = #old + 1, now = new } }
  local runs = whole
  if old ~= "" and new ~= "" and #old + #new <= WORDS_MOST then
    local olds, old_lines = word_starts(old)
    local news, new_lines = word_starts(new)
    runs = runs_of(Diff.lines(old_lines, new_lines, { context = 0 }), new, olds, news)
    local gone = 0
    for _, run in ipairs(runs) do
      gone = gone + run.past - run.from
    end
    -- Words such as "the" stand in any two texts, and say nothing alone.
    if (#old - gone) * 2 < math.max(#old, #new) then runs = whole end
  end
  for _, run in ipairs(runs) do
    local was = old:sub(run.from, run.past - 1)
    local same, rest = shared(was, run.now)
    add(out, before + run.from + same, before + run.past - rest, run.now:sub(same + 1, #run.now - rest))
  end
end

--- The operation that makes `now` of `was`: a piece for each run of words that differs, so that what stays between them stays.
local function between(was: string, now: string): Operation
  local out: mut {Piece} = {}
  local head, tail = shared(was, now)
  local old, new = was:sub(head + 1, #was - tail), now:sub(head + 1, #now - tail)
  if old:find("\n", 1, true) == nil or new:find("\n", 1, true) == nil then
    add_words(out, head, old, new)
    return out
  end
  -- Whole lines, from the one where the texts part to the one where they meet.
  local first = head
  while first > 0 and was:byte(first) ~= 10 do first = first - 1 end
  local last = was:find("\n", #was - tail + 1, true) or #was
  old, new = was:sub(first + 1, last), now:sub(first + 1, last + #now - #was)
  for _, run in ipairs(runs_of(Diff.lines(old, new, { context = 0 }), new, line_starts(old), line_starts(new))) do
    add_words(out, first + run.from - 1, old:sub(run.from, run.past - 1), run.now)
  end
  return out
end

--- `operation` on `body` at the place next to `step` where it means the same: a letter typed beside the same letter is one more of them at either side.
local function beside(body: string, operation: Operation, step: Step): Operation
  local piece, last = operation[1], step.operation[1]
  if piece == nil or last == nil or #operation > 1 or #step.operation > 1 then return operation end
  if piece.from <= last.past or (piece.from < piece.past and piece.now ~= "") then
    return operation
  end
  local gap = body:sub(last.past, piece.from - 1)
  local text = if piece.now ~= "" then piece.now else body:sub(piece.from, piece.past - 1) end
  local all = gap .. text
  if all:sub(#text + 1) ~= gap then return operation end
  return { { from = last.past, past = last.past + piece.past - piece.from, now = if piece.now ~= "" then all:sub(1, #text) else "" end } }
end

--- Carries the steps of `stack` over `operation`, a change of somebody else to the text that the last of them fits.
local function carry(stack: {Step}, operation: Operation)
  for i = #stack, 1, -1 do
    local step = assert(stack[i])
    local its = step.operation
    step.operation = over(its, operation, true)
    operation = over(operation, its, false)
    if #operation == 0 then return end
  end
end

--- How many bytes `operation` takes away and puts in.
local function bytes_of(operation: Operation): integer
  local bytes = 0
  for _, piece in ipairs(operation) do
    bytes = bytes + #piece.now + piece.past - piece.from
  end
  return bytes
end

--- Drops the oldest steps past the limits, and what is before all but the last ones.
local function trim(stack: mut {Step})
  local bytes, keep = 0, 0
  for i = #stack, 1, -1 do
    bytes = bytes + bytes_of(assert(stack[i]).operation)
    if keep > 0 and (keep >= UNDO_MOST or bytes > BYTES_MOST) then break end
    keep = keep + 1
  end
  for _ = 1, #stack - keep do
    table.remove(stack, 1)
  end
  local far = stack[#stack - BEFORE_MOST]
  if far ~= nil then far.before = nil end
end

--- Moves `mark` over a change that puts `size` bytes where `length` bytes were from the byte `at`.
local function move(mark: Mark, at: integer, length: integer, size: integer)
  local past, by = at + length, size - length
  local start, after = mark.start, mark.stop + 1
  if start == after then
    if start > at then start = if start >= past then start + by else at + size end end
    after = start
  else
    if start >= past then start = start + by elseif start > at then start = at end
    if after > at then after = if after >= past then after + by else at + size end end
  end
  mark.start, mark.stop = start, after - 1
end

--- The line ends and the UTF-16 units in `text`. A letter counts at its first byte, and one of four bytes is two units.
local function counts(text: string): (integer, integer)
  local _, lines = text:gsub("\n", "")
  if text:find("[\128-\255]") == nil then return lines, #text end
  local _, rest = text:gsub("[\128-\191]", "")
  local _, twice = text:gsub("[\240-\247]", "")
  return lines, #text - rest + twice
end

--- The most of the list `counted`, which grows, at which `fits` holds.
local function last_fit(counted: {integer}, fits: function(n: integer): boolean): integer
  local low, high = 1, #counted
  while low < high do
    local middle = (low + high + 1) // 2
    if fits(assert(counted[middle])) then low = middle else high = middle - 1 end
  end
  return low
end

--- Whether a step in `stack` still changes something. One does not where others took away all that it was about.
local function has_some(stack?: {Step}): boolean
  for _, step in ipairs(stack or {}) do
    if #step.operation > 0 then return true end
  end
  return false
end

--- What [`Text.new`] returns.
local class State is Text.Buffer
  --- The text.
  mut whole: string
  --- How many changes were made.
  mut count: integer
  --- The marks that move.
  marks: mut {Mark: boolean}
  --- The last changes, the newest at the end, and the bytes in them.
  log: mut {Logged}
  mut logged: integer
  --- The steps of each writer, and what each one who names versions has.
  histories: mut {string: History}
  views: mut {string: View}
  --- Names the text with the undo steps of all writers: the version that made it, also when an undo comes back to it. A step is the same table in both lists of its writer, so at one
  --- state each step that is still there is in the same list and has the same operation.
  mut state: integer
  --- How many line ends and units are before each piece of the text, as far as somebody asked.
  lines: mut {integer}
  units: mut {integer}

  function body(self): string return self.whole end
  function version(self): integer return self.count end

  --- Makes `operation`, which fits the text as it is, and carries everything but the steps of `by` over it.
  function make(self, operation: Operation, by?: string): (Change, Operation)
    local first = assert(operation[1]).from
    local body, inverse, parts = made(self.whole, operation)
    self.whole = body
    self.count = self.count + 1
    while #self.lines > (first - 1) // PIECE + 1 do
      table.remove(self.lines)
      table.remove(self.units)
    end
    for mark in pairs(self.marks) do
      for _, part in ipairs(parts) do
        move(mark, part.start, #part.was, #part.now)
      end
    end
    for name, history in pairs(self.histories) do
      if name ~= by then
        carry(history.undo, operation)
        carry(history.redo, operation)
      end
    end
    self.state = self.count
    local bytes = bytes_of(operation)
    self.log[#self.log + 1] = { operation = operation, inverse = inverse, bytes = bytes }
    self.logged = self.logged + bytes
    while #self.log > 1 and (#self.log > LOG_MOST or self.logged > BYTES_MOST + 4 * #body) do
      self.logged = self.logged - assert(table.remove(self.log, 1)).bytes
    end
    return { version = self.count, by = by, parts = parts }, inverse
  end

  --- The state before `operation`, which `by` makes. Text that is put in does not change what the steps of the others say, but where a person types it, what they take away next joins it.
  function state_before(self, operation: Operation, by: string, typed: boolean): Before
    local takes = typed
    for _, piece in ipairs(operation) do
      takes = takes or piece.past > piece.from
    end
    -- A step that was dropped is not kept for this.
    local operations: mut {Step: Operation} = setmetatable({}, { __mode = "k" })
    for name, history in pairs(self.histories) do
      if takes and name ~= by then
        for _, step in ipairs(history.undo) do
          operations[step] = step.operation
        end
        for _, step in ipairs(history.redo) do
          operations[step] = step.operation
        end
      end
    end
    return { from = self.state, to = self.count + 1, operations = operations }
  end

  --- Gives the others the steps that they had at the state before a change, where the text is again as it was then.
  function return_to(self, before: Before)
    for step, operation in pairs(before.operations) do
      step.operation = operation
    end
    self.state = before.from
  end

  --- What the writer `by` has, who names `version`. Nil and why where the log does not reach that.
  function view(self, version: integer, by?: string): (View) | (nil, Failure)
    local oldest = self.count - #self.log
    if version > self.count then
      return nil, Failure.new(("text: version %d is not there yet: the text is at %d"):format(version, self.count))
    end
    if version < oldest then
      return nil, Failure.new(("text: version %d is too old: the changes since %d are known. Read the text again and make the change there"):format(version, oldest))
    end
    local view = if by ~= nil then self.views[by] else nil end
    if view ~= nil and view.version > version then
      return nil, Failure.new(("text: %q has the text at version %d, so version %d is not what they change: name the version that the last answer gave"):format(by, view.version, version))
    end
    if view == nil or view.upto < oldest then
      local body = self.whole
      for i = #self.log, version - oldest + 1, -1 do
        body = made(body, assert(self.log[i]).inverse)
      end
      view = { version = version, body = body, unseen = {}, upto = version }
    end
    for i = view.upto - oldest + 1, #self.log do
      view.unseen[#view.unseen + 1] = { version = oldest + i, operation = assert(self.log[i]).operation }
    end
    local rest: mut {Unseen} = {}
    for _, change in ipairs(view.unseen) do
      if change.version <= version then
        view.body = made(view.body, change.operation)
      else
        rest[#rest + 1] = change
      end
    end
    view.version, view.unseen, view.upto = version, rest, self.count
    if by ~= nil then self.views[by] = view end
    return view
  end

  --- Notes that `by` has the text as it is.
  function up_to_date(self, by: string)
    self.views[by] = { version = self.count, body = self.whole, unseen = {}, upto = self.count }
  end

  --- Makes `operation`, which means the text of `view`, or the text as it is. Its place is `guessed` where only the whole text is known.
  function change(self, operation: Operation, opts?: Options, view?: View, guessed?: boolean): Change
    local by = if opts ~= nil then opts.by else nil end
    if view ~= nil then
      view.body = made(view.body, operation)
      for _, change in ipairs(view.unseen) do
        local its = change.operation
        change.operation = over(its, operation, false)
        operation = over(operation, its, true)
      end
      if #operation > 0 then view.upto = self.count + 1 end
    end
    if #operation == 0 then
      if view == nil and by ~= nil then self:up_to_date(by) end
      return { version = self.count, by = by, parts = {} }
    end
    if by == nil then
      local change, _ = self:make(operation)
      return change
    end
    local history = self.histories[by]
    if history == nil then
      history = { undo = {}, redo = {} }
      self.histories[by] = history
    end
    local time = if opts ~= nil and opts.typed == true then Clock.monotonic_ns() else nil end
    local last = history.undo[#history.undo]
    local joins = time ~= nil and last ~= nil and last.typed ~= nil and time - last.typed! < PAUSE
    if joins and last ~= nil and guessed == true then
      operation = beside(self.whole, operation, last)
    end
    local state, before = self.state, self:state_before(operation, by, time ~= nil)
    local change, inverse = self:make(operation, by)
    if view == nil then self:up_to_date(by) end
    local new, old = inverse[1], if joins and last ~= nil and #last.operation == 1 then last.operation[1] else nil end
    local typed = if #operation == 1 and assert(operation[1]).now:sub(-1) ~= "\n" then time else nil end
    history.redo = {}
    if last ~= nil and old ~= nil and new ~= nil and #inverse == 1 and new.from <= old.past and new.from + #new.now >= old.from then
      -- One step takes both back: what this change took away counts only outside of what the step before it put there.
      local past = new.from + #new.now
      local left, right = new.now:sub(1, math.max(old.from - new.from, 0)), new.now:sub(math.max(old.past - new.from, 0) + 1)
      local both: mut {Piece} = {}
      add(both, math.min(old.from, new.from), math.max(old.past, past) + (new.past - new.from) - #new.now, left .. old.now .. right)
      last.operation = both
      last.typed = typed
      -- The steps of the others before both changes are those before the first one, if nothing came between.
      local first = last.before
      if first == nil or first.to ~= state then last.before = nil else first.to = self.state end
      if #both == 0 then
        -- The person took away again what they typed, so the text is as it was before both.
        table.remove(history.undo)
        local top = history.undo[#history.undo]
        if top ~= nil then top.typed = nil end
        if last.before ~= nil then self:return_to(last.before!) end
      end
    else
      history.undo[#history.undo + 1] = { operation = inverse, typed = typed, before = before }
    end
    trim(history.undo)
    return change
  end

  function replace(self, start: integer, stop: integer, now: string, opts?: Options): (Change) | (nil, Failure)
    local view: View? = nil
    if opts ~= nil and opts.version ~= nil then
      local its, why = self:view(opts.version!, opts.by)
      if its == nil then return nil, why end
      view = its
    end
    local body = if view ~= nil then view.body else self.whole end
    if start < 1 or stop < start - 1 or stop > #body then
      return nil, Failure.new(("text: no bytes %d to %d in a text of %d"):format(start, stop, #body))
    end
    local operation: mut {Piece} = {}
    if body:sub(start, stop) ~= now then add(operation, start, stop + 1, now) end
    return self:change(operation, opts, view)
  end

  function set(self, body: string, opts?: Options): (Change) | (nil, Failure)
    if opts == nil or opts.version == nil then
      return self:change(between(self.whole, body), opts, nil, true)
    end
    local view, why = self:view(opts.version!, opts.by)
    if view == nil then return nil, why end
    return self:change(between(view.body, body), opts, view, true)
  end

  --- Makes the last step of one list of a writer, and puts what takes it back on the other.
  function step(self, by: string, again: boolean): Change?
    local history = self.histories[by]
    if history == nil then return nil end
    local from, to = history.undo, history.redo
    if again then from, to = to, from end
    if not has_some(from) then return nil end
    -- A step is empty where others took away all that it was about. It goes to the other list with the step before it, in case they put that text back.
    local empty = 0
    while #assert(from[#from]).operation == 0 do
      table.insert(to, table.remove(from)!)
      empty = empty + 1
    end
    local step = table.remove(from)!
    local state, old = self.state, step.before
    local before = self:state_before(step.operation, by, false)
    local change, inverse = self:make(step.operation, by)
    if old ~= nil and old.to == state then
      self:return_to(old)
      before.to = old.from
    end
    local with = step.with or 0
    step.operation, step.before, step.with, step.typed = inverse, before, empty, nil
    to[#to + 1] = step
    for _ = 1, with do
      local after = from[#from]
      if after == nil or #after.operation > 0 then break end
      table.insert(to, table.remove(from)!)
    end
    trim(to)
    local last = history.undo[#history.undo]
    if last ~= nil then last.typed = nil end
    return change
  end

  function undo(self, by: string): Change?
    return self:step(by, false)
  end

  function redo(self, by: string): Change?
    return self:step(by, true)
  end

  function can_undo(self, by: string): boolean
    local history = self.histories[by]
    return history ~= nil and has_some(history.undo)
  end

  function can_redo(self, by: string): boolean
    local history = self.histories[by]
    return history ~= nil and has_some(history.redo)
  end

  function mark(self, start: integer, stop: integer): Mark
    local first = math.min(math.max(start, 1), #self.whole + 1)
    local mark: Mark = { start = first, stop = math.min(math.max(stop, first - 1), #self.whole) }
    self.marks[mark] = true
    return mark
  end

  --- Has the index reach the end of the text, or the first place where `enough` holds.
  function index(self, enough: function(at: integer, lines: integer, units: integer): boolean)
    while true do
      local n = #self.lines
      local at, lines, units = (n - 1) * PIECE, assert(self.lines[n]), assert(self.units[n])
      if at + PIECE > #self.whole or enough(at, lines, units) then return end
      local more_lines, more_units = counts(self.whole:sub(at + 1, at + PIECE))
      table.insert(self.lines, lines + more_lines)
      table.insert(self.units, units + more_units)
    end
  end

  --- How many line ends and units are before the byte `at`.
  function before(self, at: integer): (integer, integer)
    local bytes = math.min(math.max(at - 1, 0), #self.whole)
    self:index(function(from: integer): boolean return from + PIECE > bytes end)
    local n = math.min(bytes // PIECE + 1, #self.lines)
    local lines, units = counts(self.whole:sub((n - 1) * PIECE + 1, bytes))
    return assert(self.lines[n]) + lines, assert(self.units[n]) + units
  end

  function line_of(self, at: integer): integer
    local lines, _ = self:before(at)
    return lines + 1
  end

  function line_start(self, line: integer): integer
    self:index(function(_: integer, lines: integer): boolean return lines >= line - 1 end)
    local n = last_fit(self.lines, function(lines: integer): boolean return lines < line - 1 end)
    local at = (n - 1) * PIECE + 1
    if line <= 1 then return 1 end
    for _ = assert(self.lines[n]) + 2, line do
      local stop = self.whole:find("\n", at, true)
      if stop == nil then return self:line_start(self:line_of(#self.whole + 1)) end
      at = stop + 1
    end
    return at
  end

  function utf16_of(self, at: integer): integer
    local _, units = self:before(at)
    return units
  end

  function utf16_start(self, units: integer): integer
    self:index(function(_: integer, _lines: integer, has: integer): boolean return has > units end)
    local n = last_fit(self.units, function(has: integer): boolean return has <= units end)
    local at, left = (n - 1) * PIECE, units - assert(self.units[n])
    local size = PIECE // 2
    while size > 0 do
      if at + size <= #self.whole then
        local _, has = counts(self.whole:sub(at + 1, at + size))
        if has <= left then at, left = at + size, left - has end
      end
      size = size // 2
    end
    return at + 1
  end

  function save(self): Text.Saved
    local function kept(stack: {Step}): {Operation}
      local out: mut {Operation} = {}
      for _, step in ipairs(stack) do
        out[#out + 1] = step.operation
      end
      return out
    end
    local writers: mut {string: Text.Steps} = {}
    for by, history in pairs(self.histories) do
      writers[by] = { undo = kept(history.undo), redo = kept(history.redo) }
    end
    return { body = self.whole, writers = writers }
  end
end

--- A text that holds `body`, with the steps of its writers.
local function holding(body: string, histories: mut {string: History}): Text.Buffer
  local marks: mut {Mark: boolean} = setmetatable({}, { __mode = "k" })
  local text: State = {
    whole = body, count = 0, marks = marks, log = {}, logged = 0, histories = histories, views = {}, state = 0, lines = { 0 }, units = { 0 },
  }
  return text
end

--- A text that holds `body`, at version 0.
function Text.new(body: string): Text.Buffer return holding(body, {}) end

local SAVED <const> = Shape.record_of("Text.Saved")

--- The steps of a list that was kept, or nil where they do not fit a text of `size` bytes.
local function steps_of(kept: {Operation}, size: integer): (mut {Step})?
  local out: mut {Step} = {}
  for i = #kept, math.max(#kept - UNDO_MOST + 1, 1), -1 do
    local operation: mut {Piece} = {}
    local at = 0
    for _, piece in ipairs(assert(kept[i])) do
      if piece.from <= at or piece.past < piece.from or piece.past > size + 1 then return nil end
      add(operation, piece.from, piece.past, piece.now)
      at = piece.past
    end
    size = size + grown(operation)
    table.insert(out, 1, { operation = operation })
  end
  trim(out)
  return out
end

--- The text that [`Text.Buffer.save`] gave, also where JSON held it since. Nil and why where `saved` is something else.
---
---     local kept = Json.encode_any(text:save())!
---     local text = Text.restore(Json.decode(kept)!)!
function Text.restore(saved: any): (Text.Buffer) | (nil, Failure)
  local data, why = SAVED:into(saved)
  if data == nil then return nil, why end
  local histories: mut {string: History} = {}
  for by, history in pairs(data.writers) do
    local undo, redo = steps_of(history.undo, #data.body), steps_of(history.redo, #data.body)
    if undo == nil or redo == nil then
      return nil, Failure.new(("text: the steps of %q do not fit the text"):format(by))
    end
    histories[by] = { undo = undo, redo = redo }
  end
  return holding(data.body, histories)
end

return Text
