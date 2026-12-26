--- The pty relay `cosmic sandbox` runs a program through when one of its
--- own standard streams is a terminal: the program is given a pty of its
--- own for each stream that is, never the caller's terminal, which a
--- program holding it could write control sequences to or push input
--- into, and this loop copies between the two. A stream that is no
--- terminal -- a pipe or a file -- is the program's as it is, untouched
--- and unfiltered, so `cosmic sandbox -- tar c . > x.tar`, `2> err` and
--- `| grep` write the bytes the program wrote.
---
--- The caller's keys, where its stdin is a terminal, go to the pty's
--- master as they are: they are the user's own input, and the pty is then
--- the program's stdin and its controlling terminal. What the program
--- writes to a terminal stream goes through a filter (cosmic/sandbox/term_filter.tl) on its
--- way to the caller's terminal -- its stdout's, else its stderr's, else,
--- where only stdin is a terminal and the pty carries nothing but the
--- echo of what is typed, its stdin's -- so it reaches the terminal as
--- text and the few sequences a screen is drawn with, and no more. Both
--- output streams being terminals, they share the pty and so the filter
--- and the stdout's terminal. The filter replies to the program's
--- terminal queries itself, and the replies are written to the master
--- as the terminal's input.
---
--- THE CALLER'S TERMINAL is, where stdin is one, saved, put in raw mode
--- for the run and restored on every way out: the program's exit, a
--- failure, a raise and a signal this process catches. First the
--- saved termios is put back, then the sequences that undo what the filter
--- let the program set (attributes, scroll region, hidden cursor,
--- alternate screen and the rest of the private modes) are written for as
--- long as the terminal takes them, `RESET_MS` at most, so a terminal that
--- stopped taking output cannot keep it raw; nothing is flushed with
--- `tcflush` -- see the TODO in `restore`. A process ended by SIGKILL (or
--- a crash) restores nothing, as with any program that sets a terminal
--- raw, and leaves the caller's output O_NONBLOCK as the run set it: the
--- open file is shared with the caller's shell.
---
--- THE WINDOW SIZE is the terminal's, set on the pty before the program
--- starts and again whenever it is seen to change: each round looks,
--- and a SIGWINCH ([`Signal.watch`]) wakes a round at once.
---
--- SIGNALS: SIGHUP, SIGINT and SIGTERM sent to this process are caught by
--- a [`Signal.guard`] and passed to the program's process group, and
--- delivered to this process again once the program has ended and the
--- terminal is restored, as [`Child.run`] does: a hangup of the caller's
--- terminal hangs up the program, and leaves the terminal restored where
--- it still stands. The terminal's own keys are not signals here, since
--- raw mode hands ^C to the program as a byte and the pty's line
--- discipline raises its SIGINT in the program's session. The run's end is the
--- program's: this returns what [`Child.run`] does, its [`Child.Result`],
--- and the verb exits with the program's status.
---
--- A LINE TO SHOW the caller, from the descriptor [`Terminal.notes`] names,
--- goes to the caller's stderr beside the program's output, which the
--- filter does not see: the sandbox relay writes one for each connection
--- it allows or refuses, with the remedy a refusal needs, and it may not
--- hold the caller's terminal itself. They are the relay's, with every
--- control byte already shown as "?".
---
--- A QUESTION OF THE CALLER'S OWN, from [`Terminal.questions`], is shown on
--- the terminal, and what is typed then is the caller's and not the
--- program's, up to a line's end: echoed here, and offered as the answer. A
--- line that is no answer goes to the program, as if typed before, and the
--- question is shown again. What the program did to the terminal (hidden
--- text, a region, the alternate screen) is undone first, for good, and its output
--- waits until the question is answered or taken back. Keys of a question's
--- first `READ_MS` are the program's still, so that an answer is typed at a
--- question that could be read, and none meant for the one before it, or for
--- the program, is taken. ^C goes to the program and answers nothing, and ^U
--- takes the line back.
---
--- The loop waits at most `TICK_MS` at a time, which is
--- what every check that no descriptor announces is made at: the
--- program's exit and a signal the guard caught. A SIGWINCH wakes it at
--- once. In a task of [`Poll.run`] the other tasks run while it waits; once
--- the task is cancelled the program is ended, and the run fails with
--- [`Poll.CANCELLED`].
--- THE CALLER'S OUTPUT is non-blocking for the run (the open file's mode
--- is put back as it was found, for it is shared with the caller's shell):
--- what the program wrote and the notes are queued, at most `MOST_QUEUED`
--- bytes, and written as the terminal takes them, in order. Above that
--- nothing more is read from the program's pty or the notes pipe, so a
--- terminal that stops taking output (flow control) makes the program wait
--- on its own pty and leaves the loop serving signals, the program's exit
--- and the window. Once a signal has been passed on, the program's output
--- is read and dropped while the queue is full, for a program blocked on
--- its pty cannot end where closing a tty waits for its output (macOS).
--- After the program has ended, what is queued is written
--- for as long as the terminal makes progress, `STALL_MS` at most, and
--- dropped past that or on a signal.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local TermFilter = require("cosmic.sandbox.term_filter")
local Turn = require("internal.cosmic.turn")

--- How long a wait for a descriptor may last before the loop looks at
--- what none announces.
local TICK_MS <const> = 20
--- The most bytes read from either side at a time.
local CHUNK <const> = 65536
--- The most bytes held for the master (keys and replies): reading the
--- caller's keys stops above it, and a reply to a query is dropped
--- instead of held, so a program that never reads its input and floods
--- queries holds no more than this.
local MOST_PENDING <const> = 65536
--- The most bytes read from the master after the program has exited, for
--- a program's last words, however much a process that kept the pty open
--- goes on writing.
local MOST_AFTER_EXIT <const> = 1024 * 1024
--- The most bytes queued for the caller's terminal before nothing more is
--- read for it.
local MOST_QUEUED <const> = 1024 * 1024
--- How long, once the program has ended, the queue may wait on a terminal
--- that takes nothing before what is left is dropped.
local STALL_MS <const> = 1000
--- How long the sequences that undo the program's terminal modes are
--- offered to a terminal that takes nothing.
local RESET_MS <const> = 200

--- A descriptor of the caller's own that the relay's loop waits on beside its own, so that the caller's work on it
--- goes on while the program runs. [`HeldRun.run`] copies a stream the program may not hold this way.
local record Watch
  --- Asked before each wait: the descriptor and the `sys.POLL*` events to wait for (-1 or no events: none this
  --- turn). It may not wait.
  wants: function(): integer, integer
  --- Called with what the wait answered for the descriptor, where that is any. It may not wait.
  ready: function(revents: integer)
end

--- What the caller asks the person at its terminal while the program runs. Both are called in the relay's loop, and
--- may not wait.
local record Questions
  --- The text of the question to show, nil for none: asked in each turn, so another text is another question, and nil
  --- after a text takes that question back.
  open: function(): string?
  --- Offers a line typed at the open question: false where it is no answer to it.
  answer: function(line: string): boolean
end

--- The caller's own standard streams, as descriptors.
local record Terminal
  --- The caller's stdin, 0 by default.
  input: integer
  --- The caller's stdout, 1 by default.
  output: integer
  --- The caller's stderr, 2 by default.
  error: integer
  --- The read end of a non-blocking pipe whose bytes are lines to show the caller on
  --- `error`, beside the program's output and in order with it (nil for
  --- none): the sandbox relay's decision lines, whose process may not hold
  --- the caller's terminal as its standard error. Each line ends in CR and
  --- LF there, for the terminal is raw where its input is a terminal, and
  --- is written whole, between the program's writes, with the bytes a
  --- terminal could act on shown as "?" ([`TermRelay.note_lines`]).
  notes?: integer
  --- Descriptors of the caller's own the loop waits on beside its own, each turn (nil for none): see [`Watch`].
  watches?: {Watch}
  --- What the caller asks on the terminal, where `input` is one (nil for nothing): see [`Questions`].
  questions?: Questions
  --- The guard of a caller that has more to do once the run has ended (nil for none): a signal it caught before this
  --- run's own opened fails the run, of kind "cancelled", and one that comes later is passed on, and seen by both.
  caller?: Signal.Guard
end

local record TermRelay
  --- The caller's standard streams.
  type Terminal = Terminal
  --- A descriptor of the caller's the loop waits on.
  type Watch = Watch
  --- What the caller asks on its terminal.
  type Questions = Questions
  run: function(argv: {string}, opts: Child.Options, terminal?: Terminal): (Child.Result) | (nil, Failure)
  note_lines: function(held: string, data: string): TermRelay.Notes
  --- What [`note_lines`] returns.
  record Notes
    --- The text to write, ending in CR LF where it is not empty.
    text: string
    --- What to keep for the next call: a line's beginning.
    tail: string
  end
end

--- The longest line kept waiting for its newline.
local MOST_NOTE <const> = 8192

--- The text to write to the caller's terminal for the bytes `data` of a
--- notes pipe that follow `held` (what an earlier call kept), and what to
--- keep: the whole lines among them, each ending in CR LF, and the rest.
--- Every byte but a newline that a terminal could act on, and every byte
--- from 0x7f up, is shown as "?": the pipe carries the relay's whole
--- standard error, which is not all lines it chose. A tail that grows
--- past a line a screen holds is written as a line of its own.
function TermRelay.note_lines(held: string, data: string): TermRelay.Notes
  local text = held .. data
  local last = text:match(".*()\n")
  local whole, tail: string, string
  if last ~= nil then
    whole, tail = text:sub(1, last - 1), text:sub(last + 1)
  elseif #text > MOST_NOTE then
    whole, tail = text, ""
  else
    return { text = "", tail = text }
  end
  local shown = whole:gsub("[%z\1-\9\11-\31\127-\255]", "?"):gsub("\n", "\r\n")
  return { text = shown .. "\r\n", tail = tail }
end

--- How long a question is shown before what is typed is taken as its answer.
local READ_MS <const> = 1000

--- The longest line typed at a question; what is past it is dropped.
local MOST_ANSWER <const> = 4096

--- `text` with "?" for each control that a terminal could act on, and for every byte past ASCII where not all of it is
--- UTF-8: the names in a question are told apart.
local function plain(text: string): string
  local shown = text:gsub("[%z\1-\31\127]", "?")
  if utf8.len(shown) == nil then return (shown:gsub("[\128-\255]", "?")) end
  return (shown:gsub("\xC2[\x80-\x9F]", "?"))
end

--- `line` without its last character, every byte of it, and how many there were (0 or 1).
local function without_last(line: string): string, integer
  local at = #line
  while at > 1 and ((line:byte(at) or 0) & 0xC0) == 0x80 do at = at - 1 end
  return line:sub(1, math.max(at - 1, 0)), if line == "" then 0 else 1 end
end

--- The pty's slave, which the relay holds until it has read all the program
--- wrote: macOS drops what the master has not read when the last slave
--- descriptor closes.
local class Slave
  fd: integer

  function __close(self)
    local _, _ = sys.close(self.fd)
  end
end

--- Writes `data` to the non-blocking `fd`, waiting for room at most `limit_ms`
--- in all: how much was written.
local function write_within(fd: integer, data: string, limit_ms: integer): integer
  local at = 1
  local waited = 0
  while at <= #data do
    local count, _, errno = sys.write(fd, data, at)
    if count ~= nil then
      at = at + count
    elseif errno == sys.EAGAIN then
      if waited >= limit_ms then break end
      local _, _ = sys.poll({ fd }, { sys.POLLOUT }, TICK_MS)
      waited = waited + TICK_MS
    elseif errno ~= sys.EINTR then
      break
    end
  end
  return at - 1
end

--- What `run` puts back when it ends, however it does: held in a
--- `<close>` variable, from the pty's start on.
local class Restoring
  input: integer
  output: integer
  --- The pty's master, closed last.
  master: integer
  --- The descriptors of the caller's output that `run` made non-blocking,
  --- which are put back to blocking.
  made_nonblocking: mut {integer}
  --- The caller's termios as it was, or nil until `run` has put the
  --- terminal in raw mode.
  mut saved: string?
  filter: TermFilter.Filter

  function __close(self)
    local saved = self.saved
    -- The termios first, which waits for nothing; the resets after, for
    -- as long as the terminal takes them.
    if saved ~= nil then
      local _, _ = sys.tcsetattr(self.input, saved)
      self.saved = nil
    end
    local resets = self.filter:restore()
    if resets ~= "" then
      local _ = write_within(self.output, resets, RESET_MS)
    end
    for _, fd in ipairs(self.made_nonblocking) do
      local _, _ = sys.set_nonblocking(fd, false)
    end
    local _, _ = sys.close(self.master)
    -- The caller's typed-ahead input is discarded, not its output queue,
    -- which can still hold the program's last bytes on a slow terminal.
    if saved ~= nil then
      local _, _ = sys.tcflush(self.input, "input")
    end
  end
end

--- The run that holds the caller's terminal, one at a time.
local class Holding
  mut held: boolean

  function __close(self)
    self.held = false
  end
end

local terminal_run: Holding = { held = false }

--- The size of `fd`'s window, or -1 and -1.
local function window(fd: integer): integer, integer
  local size, _ = sys.winsize(fd)
  if size == nil then return -1, -1 end
  return size.rows, size.columns
end

--- Runs `argv` as [`Child.start_on_pty`] starts it, with `opts`, on a
--- pty for each of `terminal`'s streams (this process's own when nil)
--- that is a terminal, and returns its [`Child.Result`] once it has
--- ended, as [`Child.run`] does; nil and why where the relay cannot be
--- set up (none of the streams a terminal, no pty, or the start failed). Raises as
--- [`Child.start_on_pty`] does for `opts`.
---
--- One run at a time in a process, though another task could ask for a second: each would save and restore the other's
--- terminal modes, so the second is refused. The caller's output is non-blocking for the run, for a task of this
--- process that writes to the terminal meanwhile too: it may be told EAGAIN.
function TermRelay.run(argv: {string}, opts: Child.Options, terminal?: Terminal): (Child.Result) | (nil, Failure)
  local input = if terminal ~= nil then terminal.input else 0 end
  local output = if terminal ~= nil then terminal.output else 1 end
  local errors = if terminal ~= nil then terminal.error else 2 end
  local notes = if terminal ~= nil then terminal.notes else nil end
  local watches: {Watch} = if terminal ~= nil then terminal.watches or {} else {} end
  local streams: mut {integer} = {}
  for number, fd in ipairs({ input, output, errors }) do
    if sys.isatty(fd) then streams[#streams + 1] = number - 1 end
  end
  local questions = if terminal ~= nil then terminal.questions else nil end
  if #streams == 0 then
    return nil, Failure.new("terminal: none of this process's standard streams is a terminal")
  end
  if terminal_run.held then
    return nil, Failure.new("terminal: another run of this process holds its terminal: wait for it to end")
  end
  local _held <close> = terminal_run
  terminal_run.held = true
  local keys = sys.isatty(input)
  -- Where the program's output goes: the terminal it was written for, and
  -- where only stdin is one, whose echo the pty carries.
  local shown = input
  if sys.isatty(errors) then shown = errors end
  if sys.isatty(output) then shown = output end
  local saved: string?
  if keys then
    local state, saved_why = sys.tcgetattr(input)
    if state == nil then return nil, Failure.new("terminal: " .. saved_why) end
    saved = state
  end
  local rows, columns = window(shown)
  local sized = rows >= 0
  local pty: Child.PtyOptions = { streams = streams, keep_slave = true, rows = if sized then rows else nil end,
    columns = if sized then columns else nil end }
  -- Held before the program starts, and closed after it has ended, so a
  -- signal that comes between never finds it unguarded.
  local opened, guard_why = Signal.guard()
  if opened == nil then return nil, Failure.new("terminal: " .. tostring(guard_why)) end
  local guard <close> = opened
  -- One the caller's guard caught before this one opened is seen by it alone.
  local caller = if terminal ~= nil then terminal.caller else nil end
  if caller ~= nil and caller:cancelled() ~= 0 then
    return nil, Failure.cancelled("terminal: cancelled by a signal")
  end
  local started, start_why = Child.start_on_pty(argv, opts, pty)
  if started == nil then
    if start_why.kind == "cancelled" then return nil, Failure.cancelled() end
    return nil, start_why
  end
  local master = started.master
  local _slave <close>: Slave = { fd = started.slave }
  local filter = TermFilter.new()
  local restoring <close>: Restoring = {
    input = input, output = shown, master = master, filter = filter,
    made_nonblocking = {}, saved = nil,
  }
  local running <close> = started.child
  local nonblocking, nonblocking_why = sys.set_nonblocking(master, true)
  if not nonblocking then return nil, Failure.new("terminal: " .. nonblocking_why) end
  -- The caller's output belongs to an open file shared with its shell and
  -- every process beside it: its mode is put back as found (`restoring`),
  -- and only a descriptor found blocking is touched.
  local outputs: mut {integer} = { shown }
  if notes ~= nil and errors ~= shown then outputs[#outputs + 1] = errors end
  local found: mut {boolean} = {}
  for number, fd in ipairs(outputs) do
    local status, status_why = sys.fd_status(fd)
    if status == nil then return nil, Failure.new("terminal: " .. status_why) end
    found[number] = (status & sys.O_NONBLOCK) ~= 0
  end
  for number, fd in ipairs(outputs) do
    if found[number] ~= true then
      local set, set_why = sys.set_nonblocking(fd, true)
      if not set then return nil, Failure.new("terminal: " .. set_why) end
      restoring.made_nonblocking[#restoring.made_nonblocking + 1] = fd
    end
  end
  if keys then
    local raw, raw_why = sys.tcraw(input)
    if not raw then return nil, Failure.new("terminal: " .. raw_why) end
    restoring.saved = saved
  end

  -- A SIGWINCH wakes the loop at once to look at the caller's window,
  -- which each round looks at too: the kernel sends it only for this
  -- process's controlling terminal, which `shown` need not be. A run
  -- that cannot watch it (no descriptor for the pipe) looks each round
  -- alone.
  local winch, _ = Signal.watch(sys.SIGWINCH)
  local _winch_held <close> = Defer.new(function()
    if winch ~= nil then local _, _ = winch:close() end
  end)
  local keys_open = keys
  local signals = 0
  local seen_rows, seen_columns = rows, columns
  local result: Child.Result?
  -- Where only stdin is a terminal, a write that fails (a terminal open
  -- for reading alone) loses an echo, and ends nothing.
  local echo_only = shown == input and not sys.isatty(output) and not sys.isatty(errors)

  -- What is to be shown the caller, in the order it came: the program's
  -- output (`fatal`: a failing terminal ends the run) and the notes.
  local record Queued
    fd: integer
    data: string
    --- How many bytes of `data` are written.
    mut sent: integer
    fatal: boolean
  end
  local record Relaying
    mut pending: string
    mut sent: integer
    mut master_open: boolean
    mut failure?: string
    mut queue: mut {Queued}
    mut queued: integer
    mut notes_open: boolean
    mut note_tail: string
    mut question?: string
    mut asked_ns: integer
    mut line: string
  end
  -- `pending` is what the master is yet to be written, past its first
  -- `sent` bytes; `queue` what the caller is, `queued` the bytes in it;
  -- `failure` ends the run; `question` is the caller's question shown now,
  -- and `line` what is typed at it so far.
  local relay: Relaying = { pending = "", sent = 0, master_open = true, queue = {}, queued = 0,
    notes_open = notes ~= nil, note_tail = "", question = nil, asked_ns = 0, line = "" }

  --- Writes what the caller's terminal takes of the queue, without waiting.
  --- A write that fails drops its bytes, and ends the run where it was the
  --- program's output and not an echo.
  local function flush_queue(): integer
    local written = 0
    while true do
      local item = relay.queue[1]
      if item == nil then break end
      local count, why, errno = sys.write(item.fd, item.data, item.sent + 1)
      if count ~= nil then
        written = written + count
        relay.queued = relay.queued - count
        item.sent = item.sent + count
        if item.sent < #item.data then break end
        table.remove(relay.queue, 1)
      elseif errno == sys.EAGAIN then
        break
      elseif errno ~= sys.EINTR then
        relay.queued = relay.queued - (#item.data - item.sent)
        table.remove(relay.queue, 1)
        if item.fatal and not echo_only then
          relay.failure = "terminal: writing the program's output: " .. why
          break
        end
      end
    end
    return written
  end

  local function enqueue(fd: integer, data: string, fatal: boolean)
    relay.queue[#relay.queue + 1] = { fd = fd, data = data, sent = 0, fatal = fatal }
    relay.queued = relay.queued + #data
    local _ = flush_queue()
  end

  --- How many bytes the master is yet to be written.
  local function unsent(): integer
    return #relay.pending - relay.sent
  end

  --- Puts `more` after what the master is yet to be written.
  local function pend(more: string)
    relay.pending = string.sub(relay.pending, relay.sent + 1) .. more
    relay.sent = 0
  end

  --- Writes what the master will take of `pending`.
  local function flush_pending(): boolean
    local count, _, errno = sys.write(master, relay.pending, relay.sent + 1)
    if count ~= nil then
      relay.sent = relay.sent + count
    elseif errno ~= sys.EAGAIN and errno ~= sys.EINTR then
      -- A master that fails is a program that has gone: its exit says so.
      relay.pending = ""
      relay.sent = 0
      relay.master_open = false
      return false
    end
    return true
  end

  --- Reads what the program wrote and passes on what the filter lets
  --- through: how many bytes it read, 0 where there were none yet, and -1
  --- once there are none for good (or the caller's output failed).
  local function relay_output(): integer
    local data, _, errno = sys.read(master, CHUNK)
    if data == nil then
      -- EAGAIN: nothing yet. Any other failure (EIO on Linux) is the
      -- last slave descriptor closed.
      if errno == sys.EAGAIN or errno == sys.EINTR then return 0 end
      relay.master_open = false
      return -1
    end
    if data == "" then
      relay.master_open = false
      return -1
    end
    local passed, answers = filter:feed(data)
    if #answers > 0 and unsent() + #answers <= MOST_PENDING then
      pend(answers)
    end
    -- Once a signal is passed on, a full queue drops the program's output
    -- instead of holding the program on its pty: a tty's last close waits
    -- for its output to drain on macOS, so a program that cannot close its
    -- pty cannot end, and the terminal that stopped taking output would
    -- keep the run alive for good.
    if passed ~= "" and not (signals > 0 and relay.queued >= MOST_QUEUED) then
      enqueue(shown, passed, true)
      if relay.failure ~= nil then return -1 end
    end
    return #data
  end

  --- Shows the caller what the notes pipe holds, as lines: how many bytes
  --- it read, 0 where there were none yet, and -1 once there are none for
  --- good. A write to the caller that fails loses the line and ends nothing.
  local function relay_notes(): integer
    if notes == nil then return -1 end
    local data, _, errno = sys.read(notes, CHUNK)
    if data == nil then
      if errno == sys.EAGAIN or errno == sys.EINTR then return 0 end
      relay.notes_open = false
      return -1
    end
    if data == "" then
      relay.notes_open = false
      return -1
    end
    local lines = TermRelay.note_lines(relay.note_tail, data)
    relay.note_tail = lines.tail
    if lines.text ~= "" then enqueue(errors, lines.text, false) end
    return #data
  end

  --- Shows the caller's question where another is open than was shown, on a line of its own.
  local function show_question()
    local open = if questions ~= nil and keys_open then questions.open() else nil end
    if open == relay.question then return end
    -- What was typed at a question taken back is the program's.
    if relay.line ~= "" then pend(relay.line) end
    relay.line, relay.question, relay.asked_ns = "", open, Clock.monotonic_ns()
    if open == nil then
      enqueue(shown, "\r\n", false)
    else
      -- On a line of its own with nothing below it, in the terminal's own state.
      enqueue(shown, filter:restore() .. "\r\n\27[J" .. plain(open), false)
    end
  end

  --- What the caller typed: the program's, but for a line at an open question.
  local function take_keys(typed: string)
    local at = 1
    local echo: mut {string} = {}
    local read = Clock.monotonic_ns() - relay.asked_ns >= Clock.ms(READ_MS)
    while read and at <= #typed and relay.question ~= nil do
      local byte = typed:byte(at) or 0
      if byte == 3 then
        -- The program's, and it drops the line, as a terminal does.
        echo[#echo + 1] = "^C"
        relay.line = ""
        pend("\3")
      elseif byte == 13 or byte == 10 then
        local line = relay.line
        echo[#echo + 1] = "\r\n"
        local asked = relay.question or ""
        relay.line, relay.question = "", nil
        if questions == nil or not questions.answer(line) then
          pend(line .. "\r")
          -- The same question again, which was read already.
          relay.question = asked
          echo[#echo + 1] = plain(asked)
        end
      elseif byte == 21 then
        while relay.line ~= "" do
          relay.line = without_last(relay.line)
          echo[#echo + 1] = "\b \b"
        end
      elseif byte == 27 then
        -- A key such as an arrow, whole: no text of the line.
        local _, last = typed:find("^[%[O][0-?]*[ -/]*[@-~]", at + 1)
        at = last or at
      elseif byte == 127 or byte == 8 then
        local left, taken = without_last(relay.line)
        relay.line = left
        if taken > 0 then echo[#echo + 1] = "\b \b" end
      elseif byte >= 32 and #relay.line < MOST_ANSWER then
        relay.line = relay.line .. string.char(byte)
        echo[#echo + 1] = string.char(byte)
      end
      at = at + 1
    end
    if #echo > 0 then enqueue(shown, table.concat(echo), false) end
    if at <= #typed then pend(typed:sub(at)) end
  end

  while relay.failure == nil do
    show_question()
    local signal = guard:take()
    if signal ~= 0 then
      -- The first is passed on, as a signal sent to the program itself;
      -- a second ends it, as a run's own guard would.
      signals = signals + 1
      if signals == 1 then
        local _, _ = running:stop(signal)
      else
        local _, _ = running:close()
      end
    end
    if winch ~= nil then local _ = winch:take() end
    local now_rows, now_columns = window(shown)
    if now_rows ~= seen_rows or now_columns ~= seen_columns then
      seen_rows, seen_columns = now_rows, now_columns
      if now_rows >= 0 then
        local _, _ = sys.setwinsize(master, now_rows, now_columns)
      end
    end
    local status, why = running:try_wait()
    if status == nil then
      relay.failure = "terminal: " .. tostring(why)
      break
    elseif status.finished then
      result = status.result
      break
    end
    local keys_fd = if keys_open and unsent() < MOST_PENDING then input else -1 end
    -- Nothing is read for a terminal that has a full queue of output
    -- waiting: the program waits on its pty instead. After a signal the
    -- program's output is read and dropped (`relay_output`).
    local room = relay.queued < MOST_QUEUED
    local reading_output = (room and relay.question == nil) or signals > 0
    local master_events = (if relay.master_open and reading_output then sys.POLLIN else 0 end) | (if unsent() > 0 then sys.POLLOUT else 0 end)
    local master_fd = if master_events ~= 0 then master else -1 end
    local notes_fd = (if relay.notes_open and room then notes else nil end) or -1
    local head = relay.queue[1]
    local out_fd = if head ~= nil then head.fd else -1 end
    local winch_fd = if winch ~= nil then winch:fd() else -1 end
    local fds: mut {integer} = { keys_fd, master_fd, notes_fd, out_fd, winch_fd }
    local wanted: mut {integer} = { sys.POLLIN, master_events, sys.POLLIN, sys.POLLOUT, sys.POLLIN }
    for _, watch in ipairs(watches) do
      local fd, events = watch.wants()
      fds[#fds + 1] = if events ~= 0 then fd else -1 end
      wanted[#wanted + 1] = events
    end
    local ready, poll_why = Turn.wait(fds, wanted, TICK_MS)
    if ready == nil then
      relay.failure = if poll_why.kind == "cancelled" then Poll.CANCELLED else "terminal: waiting: " .. poll_why.message end
      break
    end
    for number, watch in ipairs(watches) do
      local answered = ready[5 + number] or 0
      if answered ~= 0 then watch.ready(answered) end
    end
    local master_ready = assert(ready[2], "poll answers a slot for each descriptor given")
    if master_ready ~= 0 then
      if (master_ready & sys.POLLOUT) ~= 0 and unsent() > 0 then
        local _ = flush_pending()
      end
      if relay.master_open and reading_output and (master_ready & (sys.POLLIN | sys.POLLHUP | sys.POLLERR)) ~= 0 then
        local _ = relay_output()
      end
    end
    if ready[3] ~= 0 then
      local _ = relay_notes()
    end
    if ready[4] ~= 0 then
      local _ = flush_queue()
    end
    if ready[1] ~= 0 then
      local typed, _, errno = sys.read(input, CHUNK)
      if typed ~= nil and typed ~= "" then
        take_keys(typed)
        if unsent() > 0 then local _ = flush_pending() end
      elseif typed == "" or (errno ~= sys.EAGAIN and errno ~= sys.EINTR) then
        -- The caller's terminal has gone: hang the program up as its own
        -- terminal's hangup would, and wait for it to go.
        keys_open = false
        local _, _ = running:stop(sys.SIGHUP)
      end
    end
  end
  -- The queue is written once the program has ended, and what the program
  -- wrote last and the notes after it are read first. A terminal that
  -- takes nothing for `STALL_MS`, or a signal, drops what is left.
  local function settle(drain: boolean)
    local out_budget = if drain and result ~= nil and relay.master_open then MOST_AFTER_EXIT else 0 end
    -- The program is settled, and its relay ended with it: what it wrote
    -- last is in the notes pipe, which the caller's end of keeps open.
    local notes_budget = if drain and result ~= nil and relay.notes_open then MOST_AFTER_EXIT else 0 end
    local stalled = 0
    while true do
      if guard:take() ~= 0 then break end
      if relay.failure == nil and relay.queued < MOST_QUEUED then
        if out_budget > 0 then
          local count = relay_output()
          out_budget = if count > 0 then out_budget - count else 0 end
        elseif notes_budget > 0 then
          local count = relay_notes()
          notes_budget = if count > 0 then notes_budget - count else 0 end
        end
      end
      local reading = out_budget > 0 or notes_budget > 0
      if relay.queue[1] == nil and not reading then break end
      if relay.failure ~= nil and relay.queue[1] == nil then break end
      local flushed = flush_queue()
      local queued_head = relay.queue[1]
      if flushed > 0 then
        stalled = 0
      elseif queued_head ~= nil and (relay.queued >= MOST_QUEUED or not reading) then
        if stalled >= STALL_MS then break end
        local room, room_why = Turn.wait({ queued_head.fd }, { sys.POLLOUT }, TICK_MS)
        if room == nil then
          -- What is queued is dropped, so a cancelled run is not whole.
          if room_why.kind == "cancelled" then relay.failure = Poll.CANCELLED end
          break
        end
        stalled = stalled + TICK_MS
      end
    end
    relay.queue = {}
    relay.queued = 0
  end
  settle(true)
  if relay.note_tail ~= "" then
    -- A last line the relay did not end.
    enqueue(errors, TermRelay.note_lines(relay.note_tail, "\n").text, false)
    settle(false)
  end
  local relay_failure = relay.failure
  if relay_failure ~= nil then return nil, Failure.of_words(relay_failure) end
  local ended = assert(result, "terminal: the program's end was not seen")
  return ended
end

return TermRelay
