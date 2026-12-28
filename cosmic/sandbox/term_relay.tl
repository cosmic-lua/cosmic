--- `cosmic sandbox` runs a program through this pty relay when any of the caller's standard streams is a terminal.
--- For each stream that is a terminal, the program gets a pty of its own, never the caller's terminal. The program
--- therefore cannot write raw control sequences to the caller's terminal or push input into it. The relay loop copies
--- bytes between the two. Non-terminal streams (pipes or files) pass to the program untouched and unfiltered, so
--- `cosmic sandbox -- tar c . > x.tar`, `2> err` and `| grep` write the bytes the program wrote.
---
--- When stdin is a terminal, the caller's keys go to the pty master unchanged as the user's input. That pty becomes
--- the program's stdin and controlling terminal. Output written to a terminal stream passes through
--- cosmic/sandbox/term_filter.tl before reaching the caller's terminal, so only text and the few sequences a screen
--- is drawn with pass. The destination terminal is stdout if it is a terminal, else stderr if it is a terminal, else
--- stdin when only stdin is a terminal and the pty carries only typed echo. When both stdout and stderr are
--- terminals, they share the pty, the filter and stdout's terminal. The filter replies to the program's terminal
--- queries itself, and the relay writes those replies to the pty master as input.
---
--- THE CALLER'S TERMINAL: When stdin is a terminal, the relay saves it, puts it in raw mode for the run and restores
--- it on every exit path: program exit, failure, raise or caught signal. Restoration puts the saved termios back
--- first, then writes the sequences that undo what the filter allowed (attributes, scroll region, hidden cursor,
--- alternate screen and the other private modes). It writes those sequences for at most `RESET_MS` while the terminal
--- accepts output, so a stalled terminal cannot keep it raw. Nothing is flushed with `tcflush` (see the TODO in
--- `restore`). If SIGKILL or a crash ends this process, nothing is restored and the caller's output stays O_NONBLOCK
--- because the open file is shared with the caller's shell.
---
--- THE WINDOW SIZE matches the caller's terminal. The relay sets it on the pty before the program starts and updates
--- it whenever it changes. Each loop round checks the size, and SIGWINCH ([`Signal.watch`]) wakes the loop at once.
---
--- SIGNALS: A [`Signal.guard`] catches SIGHUP, SIGINT and SIGTERM sent to this process and forwards them to the
--- program's process group. Once the program ends and the terminal is restored, those signals are delivered to this
--- process again, matching [`Child.run`]. A hangup of the caller's terminal therefore hangs up the program and still
--- restores the terminal if it stands. Terminal keys do not signal this process because raw mode sends ^C to the
--- program as a byte, and the pty's line discipline sends SIGINT in the program's session. The run ends when the
--- program ends: this returns a [`Child.Result`] like [`Child.run`], and the verb exits with the program's status.
---
--- NOTES: Lines from the descriptor named by [`Terminal.notes`] go to the caller's stderr beside the program's
--- output, bypassing the filter. The sandbox relay writes one line for each connection it allows or refuses,
--- including the remedy for a refusal, because it may not hold the caller's terminal itself. These lines come from
--- the relay with every control byte already replaced by "?".
---
--- QUESTIONS: Prompts from [`Terminal.questions`] are shown on the terminal. Input up to the end of a line goes to
--- the caller instead of the program, echoed here and offered as the answer. A line that is not an answer goes to the
--- program as if typed before, and the question is shown again. Before showing a question, the relay permanently
--- undoes the program's terminal changes (hidden text, scroll region, alternate screen) and pauses the program's
--- output until the question is answered or withdrawn. Keys typed during the first `READ_MS` of a question still go
--- to the program, so the user only answers a question they had time to read and cannot accidentally answer with
--- input meant for the previous question or the program. ^C goes to the program without answering, and ^U clears the
--- line.
---
--- The loop waits at most `TICK_MS` at a time to check events that no descriptor announces: program exit and signals
--- caught by the guard. SIGWINCH wakes the loop at once. Inside a [`Poll.run`] task, other tasks run while the loop
--- waits. If the task is cancelled, the relay ends the program and fails with [`Poll.CANCELLED`].
---
--- THE CALLER'S OUTPUT is set to non-blocking for the run and restored to its original mode afterward because the
--- open file is shared with the caller's shell. Program output and notes are queued in order up to `MOST_QUEUED`
--- bytes and written as the terminal accepts them. When the queue is full, the relay stops reading from the program's
--- pty and the notes pipe. A stalled terminal (flow control) therefore blocks the program on its own pty while the
--- loop keeps handling signals, program exit and window resizes. Once a signal has been forwarded, the relay reads
--- and drops program output while the queue is full, because a program blocked on its pty cannot exit on systems
--- where closing a tty waits for output to drain (macOS). After the program exits, queued bytes are written while the
--- terminal makes progress, for at most `STALL_MS`, and dropped after that or on a signal.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local TermFilter = require("cosmic.sandbox.term_filter")
local Turn = require("internal.cosmic.turn")

--- Maximum wait on descriptors before checking unannounced events.
local TICK_MS <const> = 20
--- The most bytes read from either side at a time.
local CHUNK <const> = 65536
--- The most bytes buffered for the pty master (keys and replies). Above this limit, the relay stops reading caller
--- keys and drops query replies, so a program that ignores input and floods queries cannot grow the buffer.
local MOST_PENDING <const> = 65536
--- The most bytes read from the pty master after the program exits to capture its last output, even if another
--- process keeps the pty open and keeps writing.
local MOST_AFTER_EXIT <const> = 1024 * 1024
--- The most bytes queued for the caller's terminal before nothing more is
--- read for it.
local MOST_QUEUED <const> = 1024 * 1024
--- How long after the program exits to wait on a stalled terminal before dropping the remaining queued output.
local STALL_MS <const> = 1000
--- How long to try writing sequences that undo the program's terminal modes to a terminal that accepts nothing.
local RESET_MS <const> = 200

--- A caller descriptor that the relay loop waits on alongside its own, so the caller's work on it continues while the
--- program runs. [`HeldRun.run`] uses this to copy a stream the program may not hold.
local record Watch
  --- Called before each wait. Returns the descriptor and the `sys.POLL*` events to wait for, or -1 or no events to
  --- skip this turn. Must not wait.
  wants: function(): integer, integer
  --- Called with the events the wait returned for the descriptor, if any. Must not wait.
  ready: function(revents: integer)
end

--- Questions the caller asks the user at its terminal while the program runs. Both functions run in the relay loop
--- and must not wait.
local record Questions
  --- Returns the question text to show, or nil for none. Called each turn: different text replaces the question, and
  --- nil withdraws it.
  open: function(): string?
  --- Offers a line typed at the open question. Returns false if the line does not answer it.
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
  --- Read end of a non-blocking pipe carrying lines to show on `error` alongside and in order with the program's
  --- output, or nil for none. This carries the sandbox relay's decision lines, because that process may not hold the
  --- caller's terminal as stderr. Each line is written whole between the program's writes and ends in CR LF, because
  --- the terminal is raw when `input` is a terminal. Bytes a terminal could act on are replaced with "?"
  --- ([`TermRelay.note_lines`]).
  notes?: integer
  --- Caller descriptors the loop waits on alongside its own each turn, or nil for none. See [`Watch`].
  watches?: {Watch}
  --- Questions the caller asks on the terminal when `input` is a terminal, or nil for none. See [`Questions`].
  questions?: Questions
  --- Signal guard for a caller that has more work after the run ends, or nil for none. A signal caught before this
  --- run's guard opens fails the run with kind "cancelled". A signal that arrives later is passed on and seen by both
  --- guards.
  caller?: Signal.Guard
end

local record TermRelay
  --- The caller's standard streams.
  type Terminal = Terminal
  --- A caller descriptor that the loop waits on.
  type Watch = Watch
  --- What the caller asks on its terminal.
  type Questions = Questions
  run: function(argv: {string}, opts: Child.Options, terminal?: Terminal): (Child.Result) | (nil, Failure)
  note_lines: function(held: string, data: string): TermRelay.Notes
  --- What [`note_lines`] returns.
  record Notes
    --- The text to write, ending in CR LF when not empty.
    text: string
    --- What to keep for the next call: a line's beginning.
    tail: string
  end
end

--- The longest line kept waiting for its newline.
local MOST_NOTE <const> = 8192

--- Returns the complete lines to write to the caller's terminal (each ending in CR LF) and the remaining partial line
--- to keep, from `held` followed by `data`. Every byte other than newline that a terminal could act on, and every
--- byte from 0x7f up, is replaced with "?". The pipe carries the relay's whole stderr, not only lines it chose. A
--- tail that grows past a line a screen holds is written as its own line.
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

--- Maximum length of a line typed at a question. Extra bytes are dropped.
local MOST_ANSWER <const> = 4096

--- Returns `text` with "?" replacing every control byte a terminal could act on, and every non-ASCII byte if `text`
--- is not valid UTF-8. This keeps names in a question distinguishable.
local function plain(text: string): string
  local shown = text:gsub("[%z\1-\31\127]", "?")
  if utf8.len(shown) == nil then return (shown:gsub("[\128-\255]", "?")) end
  return (shown:gsub("\xC2[\x80-\x9F]", "?"))
end

--- Returns `line` without all bytes of its last character, and the number of characters removed (0 or 1).
local function without_last(line: string): string, integer
  local at = #line
  while at > 1 and ((line:byte(at) or 0) & 0xC0) == 0x80 do at = at - 1 end
  return line:sub(1, math.max(at - 1, 0)), if line == "" then 0 else 1 end
end

--- The pty's slave, which the relay holds until it has read all the program wrote. macOS drops unread data on the
--- master when the last slave descriptor closes.
local class Slave
  fd: integer

  function __close(self)
    local _, _ = sys.close(self.fd)
  end
end

--- Writes `data` to the non-blocking `fd`, waiting at most `limit_ms` in total for room. Returns the number of bytes
--- written.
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

--- State that `run` restores when it ends, however it exits. Held in a `<close>` variable from the pty's start.
local class Restoring
  input: integer
  output: integer
  --- The pty's master, closed last.
  master: integer
  --- The descriptors of the caller's output that `run` made non-blocking,
  --- which are put back to blocking.
  made_nonblocking: mut {integer}
  --- The caller's saved termios, or nil until `run` puts the terminal in raw mode.
  mut saved: string?
  filter: TermFilter.Filter

  function __close(self)
    local saved = self.saved
    -- Restore termios first (it never blocks), then write reset sequences while the terminal accepts them.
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

--- Returns the rows and columns of `fd`'s window, or -1 and -1.
local function window(fd: integer): integer, integer
  local size, _ = sys.winsize(fd)
  if size == nil then return -1, -1 end
  return size.rows, size.columns
end

--- Runs `argv` with `opts` via [`Child.start_on_pty`] on a pty for each stream in `terminal` (this process's standard
--- streams when nil) that is a terminal. Returns its [`Child.Result`] when it ends, as [`Child.run`] does, or nil and
--- a failure if the relay cannot be set up (no stream is a terminal, no pty is available, or starting fails). Raises
--- as [`Child.start_on_pty`] does for `opts`.
---
--- Only one run is allowed at a time per process; a concurrent second run is refused because each would overwrite the
--- other's saved terminal modes. The caller's output is non-blocking during the run, so another task in this process
--- that writes to the terminal may get EAGAIN.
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
  -- Target for the program's output: the output or error terminal, or stdin when only stdin is a terminal (for pty
  -- echo).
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
  -- A signal the caller's guard caught before this guard opened is seen only by the caller's guard.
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
  -- The caller's output is an open file description shared with its shell and sibling processes. Only descriptors
  -- that start blocking are changed, and `restoring` puts them back.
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

  -- SIGWINCH wakes the loop immediately to check the caller's window size. Each iteration also checks it, because the
  -- kernel only sends SIGWINCH for this process's controlling terminal, which `shown` may not be. If watching
  -- SIGWINCH fails (no pipe descriptor), the loop relies on checking each iteration.
  local winch, _ = Signal.watch(sys.SIGWINCH)
  local _winch_held <close> = Defer.new(function()
    if winch ~= nil then local _, _ = winch:close() end
  end)
  local keys_open = keys
  local signals = 0
  local seen_rows, seen_columns = rows, columns
  local result: Child.Result?
  -- When only stdin is a terminal, it may be open read-only; a failed write only loses echo and does not end the run.
  local echo_only = shown == input and not sys.isatty(output) and not sys.isatty(errors)

  -- Data queued for the caller in the order it arrived: program output (`fatal` means a failing terminal ends the
  -- run) and notes.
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
  -- `pending` holds bytes to write to the master past its first `sent` bytes. `queue` holds writes for the caller,
  -- with `queued` total bytes. `failure` ends the run. `question` is the active question, and `line` is the input
  -- typed at it so far.
  local relay: Relaying = { pending = "", sent = 0, master_open = true, queue = {}, queued = 0,
    notes_open = notes ~= nil, note_tail = "", question = nil, asked_ns = 0, line = "" }

  --- Writes queued data to the caller's terminal without waiting. A failed write drops its bytes and ends the run if
  --- the data was non-echo program output.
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

  --- Returns how many bytes remain to be written to the master.
  local function unsent(): integer
    return #relay.pending - relay.sent
  end

  --- Appends `more` to the bytes waiting to be written to the master.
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
      -- A write failure on the master means the program has exited. The run ends by that exit, not by this failure.
      relay.pending = ""
      relay.sent = 0
      relay.master_open = false
      return false
    end
    return true
  end

  --- Reads program output and forwards what the filter lets through. Returns the byte count read, 0 if none is ready
  --- yet, or -1 at EOF or if the caller's output failed.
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
    -- Once a signal is forwarded, a full queue drops program output instead of backpressuring the pty. On macOS,
    -- closing the last tty descriptor waits for output to drain, so a stalled terminal would keep the program from
    -- exiting.
    if passed ~= "" and not (signals > 0 and relay.queued >= MOST_QUEUED) then
      enqueue(shown, passed, true)
      if relay.failure ~= nil then return -1 end
    end
    return #data
  end

  --- Reads from the notes pipe and queues complete lines for the caller. Returns the byte count read, 0 if none is
  --- ready yet, or -1 when the pipe closes. A failed write drops the line and does not end the run.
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

  --- Updates the displayed question on its own line when the open question changes.
  local function show_question()
    local open = if questions ~= nil and keys_open then questions.open() else nil end
    if open == relay.question then return end
    -- Forward any input typed at a withdrawn question to the program.
    if relay.line ~= "" then pend(relay.line) end
    relay.line, relay.question, relay.asked_ns = "", open, Clock.monotonic_ns()
    if open == nil then
      enqueue(shown, "\r\n", false)
    else
      -- On a line of its own with nothing below it, in the terminal's own state.
      enqueue(shown, filter:restore() .. "\r\n\27[J" .. plain(open), false)
    end
  end

  --- Handles caller input: forwards it to the program, except lines typed for an open question.
  local function take_keys(typed: string)
    local at = 1
    local echo: mut {string} = {}
    local read = Clock.monotonic_ns() - relay.asked_ns >= Clock.ms(READ_MS)
    while read and at <= #typed and relay.question ~= nil do
      local byte = typed:byte(at) or 0
      if byte == 3 then
        -- Forward Ctrl-C to the program and clear the current line, as a terminal does.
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
        -- Skip a full escape sequence (such as an arrow key) instead of adding it to the line.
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
      -- Forward the first signal to the program; a second signal ends it, as a run's own guard would.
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
    local master_ready = assert(ready[2], "poll returns a slot for each descriptor given")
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
        -- The caller's terminal closed. Send SIGHUP to the program as its own terminal hangup would, and wait for it
        -- to exit.
        keys_open = false
        local _, _ = running:stop(sys.SIGHUP)
      end
    end
  end
  -- Reads any final program output and trailing notes, then flushes the queue after the program ends. A signal, or a
  -- terminal that accepts nothing for `STALL_MS`, drops what remains.
  local function settle(drain: boolean)
    local out_budget = if drain and result ~= nil and relay.master_open then MOST_AFTER_EXIT else 0 end
    -- The program is settled, and its relay ended with it. What it wrote last is in the notes pipe, which the
    -- caller's end keeps open.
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
