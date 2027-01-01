--- What a server of files in 9P2000.L must do, as cases that speak to it at an address. The server can be any program in
--- any language: `bin/cosmic test/ninep_conformance/run.tl /path/to/socket` runs them against it. It must serve these
--- files at its root:
---
--- - `text` holds "hello, 9P\n", and can only be read.
--- - `big` holds 100000 times "x".
--- - `wait`: a read waits until a text is written to `wake`, and gives that text. Each program that has it open gets
---   each text that is written after its open.
--- - `wake` takes texts.
--- - `dir` is a directory with one file, `inner`.
---
--- The cases are those that programs and other servers got wrong: reads that wait, their flush, a new Tversion, sizes,
--- partial walks, messages that are cut short, and connections that are lost.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local Poll = require("cosmic.poll")

local TEXT <const> = "hello, 9P\n"
--- The number of a user who has only a name.
local NOBODY <const> = 0xffffffff
--- How long a reply may take, and how long a case waits for one that must not come.
local LONG <const>, SHORT <const> = Clock.seconds(5), Clock.ms(150)

local function refuse(kind: integer): boolean
  return kind == ninep.Rlerror or kind == ninep.Rerror
end

--- One connection to the server, with a fid 0 for its root.
local class Peer
  conn: Net.Conn
  frames: ninep.Frames
  --- The replies that came before the one that the case waits for.
  mut early: mut {ninep.Message}

  function send(self, ...: string)
    assert(self.conn:write(table.concat({ ... })))
  end

  --- Returns the next reply, or nil if the server ended the connection. One that says nothing is wrong, but with `most`:
  --- then nil is also for one that said nothing for that long.
  function next(self, most?: integer): ninep.Message?
    local first = table.remove(self.early, 1)
    if first ~= nil then return first end
    while true do
      local message = self.frames:next(ninep.MSIZE)
      assert(message ~= nil, "the server sent what is no message")
      if message ~= false then return message end
      self.conn:set_timeout(most or LONG)
      local data, why = self.conn:read()
      assert(most ~= nil or data ~= nil or why.kind ~= "timeout", "the server neither answered nor ended the connection")
      if data == nil or data == false then return nil end
      self.frames:feed(data)
    end
  end

  --- Returns the reply with `tag`.
  function reply(self, tag: integer): ninep.Message
    local others: mut {ninep.Message} = {}
    while true do
      local message = self:next()
      assert(message ~= nil, ("no reply came for the tag %d"):format(tag))
      if message.tag == tag then
        for i = #others, 1, -1 do
          table.insert(self.early, 1, others[i]!)
        end
        return message
      end
      others[#others + 1] = message
    end
  end

  --- Sends one request with the tag 1, and returns its reply.
  function ask(self, kind: integer, values: {ninep.Value}): ninep.Message
    self:send(ninep.encode(kind, 1, values))
    return self:reply(1)
  end

  --- Sends one that must be done, whose reply has the next type.
  function does(self, what: string, kind: integer, values: {ninep.Value}): ninep.Message
    local reply = self:ask(kind, values)
    assert(reply.type == kind + 1, ("%s: the reply has the type %d, with the errno %d"):format(what, reply.type, reply:int(1)))
    return reply
  end

  --- Sends one that must be refused.
  function refused(self, what: string, kind: integer, values: {ninep.Value})
    local reply = self:ask(kind, values)
    assert(refuse(reply.type), ("%s was not refused: the reply has the type %d"):format(what, reply.type))
  end

  function walk(self, fid: integer, newfid: integer, ...: string): ninep.Message
    self:send(ninep.walk(1, fid, newfid, { ... }))
    return self:reply(1)
  end

  --- Has `fid` stand for the file `name` of the root, open.
  function open(self, fid: integer, name: string, flags?: integer)
    local walked = self:walk(0, fid, name)
    assert(walked.type == ninep.Rwalk and #walked.qids == 1, "there is no file " .. name)
    local _ = self:does("the open of " .. name, ninep.Tlopen, { fid, flags or 0 })
  end

  function read(self, fid: integer, at: integer, count: integer): string
    return self:does("a read", ninep.Tread, { fid, at, count }):str(1)
  end

  --- Waits until the server has begun what was sent before.
  function settle(self)
    local _ = self:does("a Tgetattr", ninep.Tgetattr, { 0, ninep.GETATTR_BASIC })
    assert(Clock.sleep(Clock.ms(50)))
  end

  --- Fails if any message comes.
  function quiet(self, what: string)
    local message = self:next(SHORT)
    if message ~= nil then
      error(("%s: a message of the type %d came"):format(what, message.type))
    end
  end
end

local record ninep_conformance
  --- One case: its name, and what it does with connections to the server, which [`Dial`] makes. It raises if the server
  --- is wrong.
  record Case
    name: string
    does: function(dial: Dial)
  end

  --- Returns a new connection. Without `bare`, it has agreed to the version and the size `msize`, and its fid 0 is the root.
  type Dial = function(msize?: integer, bare?: boolean): Peer

  type Peer = Peer
  cases: mut {Case}
end

local cases: mut {ninep_conformance.Case} = {}
ninep_conformance.cases = cases
local type Dial = ninep_conformance.Dial

local function case(name: string, does: function(dial: Dial))
  cases[#cases + 1] = { name = name, does = does }
end

--- Writes `text` to `wake`, from a connection of its own.
local function wake(dial: Dial, text: string)
  local peer = dial()
  peer:open(1, "wake", ninep.O_WRONLY)
  assert(peer:does("a write", ninep.Twrite, { 1, 0, text }):int(1) == #text)
  local _ = peer:does("a clunk", ninep.Tclunk, { 1 })
  local _, _ = peer.conn:close()
end

--- Fails if the server serves nobody any more.
local function serves(dial: Dial)
  local peer = dial()
  peer:open(1, "text")
  assert(peer:read(1, 0, 100) == TEXT)
  local _, _ = peer.conn:close()
end

case("the version and the size", function(dial)
  local peer = dial(nil, true)
  local function version(msize: integer, name: string): ninep.Message
    peer:send(ninep.encode(ninep.Tversion, ninep.NOTAG, { msize, name }))
    local reply = peer:reply(ninep.NOTAG)
    assert(reply.type == ninep.Rversion, "a Tversion gets an Rversion")
    return reply
  end
  assert(version(8192, "8P1999"):str(2) == "unknown", "a version that nobody knows is answered with unknown")
  local agreed = version(8192, ninep.VERSION)
  assert(agreed:str(2) == ninep.VERSION)
  assert(agreed:int(1) <= 8192 and agreed:int(1) >= 256, "the server's size is not over the one asked for")
end)

case("a read keeps to the size", function(dial)
  local peer = dial(4096)
  peer:open(1, "big")
  -- A server can shorten the read to its size, or refuse it.
  local whole = peer:ask(ninep.Tread, { 1, 0, 60000 })
  local first = if refuse(whole.type) then "" else whole:str(1) end
  assert(refuse(whole.type) or (#first > 0 and #first <= 4096 - 11), ("%d bytes came in a message of 4096"):format(#first))
  local at, count = #first, 0
  while at < 100000 and count < 200 do
    local more = peer:read(1, at, 4000)
    assert(more ~= "" and more:find("[^x]") == nil)
    at, count = at + #more, count + 1
  end
  assert(at == 100000 and peer:read(1, at, 4000) == "")
end)

case("a message over the size ends the connection alone", function(dial)
  local peer = dial(4096)
  assert(peer.conn:write(string.pack("<I4BI2", 5000000, ninep.Twrite, 1) .. ("x"):rep(6000)))
  assert(peer:next() == nil, "the server read on after a message over its size")
  serves(dial)
end)

case("an attach", function(dial)
  local peer = dial()
  peer:refused("an attach with a fid that is in use", ninep.Tattach, { 0, ninep.NOFID, "me", "", NOBODY })
  peer:refused("an attach with an afid that nobody made", ninep.Tattach, { 5, 42, "me", "", NOBODY })
  peer:refused("a use of a fid whose attach was refused", ninep.Tgetattr, { 5, ninep.GETATTR_BASIC })
end)

case("a walk", function(dial)
  local peer = dial()
  local partial = peer:walk(0, 1, "dir", "none", "more")
  assert(partial.type == ninep.Rwalk and #partial.qids == 1, "a walk that fails after its first name gives the qids until there")
  peer:refused("a fid of a walk that did not end", ninep.Tgetattr, { 1, ninep.GETATTR_BASIC })
  assert(refuse(peer:walk(0, 1, "none").type), "a walk whose first name is not there is refused")
  local copied = peer:walk(0, 1)
  assert(copied.type == ninep.Rwalk and #copied.qids == 0, "a walk without names copies the fid")
  assert(refuse(peer:walk(0, 1, "text").type), "the new fid is in use")
  assert(#peer:walk(1, 1, "dir", "inner").qids == 2, "a walk can change its own fid")
  assert(refuse(peer:walk(1, 2, "x").type), "a file has nothing below it")
  assert(refuse(peer:walk(99, 2).type), "the fid is not there")
  local up = peer:walk(0, 2, "dir", "..", "text")
  assert(up.type == ninep.Rwalk and #up.qids == 3, ".. leads up")
  local many: mut {string} = {}
  for i = 1, 17 do
    many[i] = if i % 2 == 1 then "dir" else ".." end
  end
  -- A walk has at most 16 names. A server can also take this for no message, and end the connection.
  peer:send(ninep.walk(9, 0, 3, many))
  local long = peer:next()
  assert(long == nil or refuse(long.type), "a walk of 17 names was done")
end)

case("an open", function(dial)
  local peer = dial()
  assert(peer:walk(0, 1, "text").type == ninep.Rwalk)
  peer:refused("a read of a fid that is not open", ninep.Tread, { 1, 0, 10 })
  peer:refused("an open for writing of a file that can only be read", ninep.Tlopen, { 1, ninep.O_WRONLY })
  local _ = peer:does("an open", ninep.Tlopen, { 1, 0 })
  peer:refused("a second open", ninep.Tlopen, { 1, 0 })
  peer:refused("a write to a fid that is open for reading", ninep.Twrite, { 1, 0, "x" })
  assert(peer:walk(0, 2, "dir").type == ninep.Rwalk)
  peer:refused("an open of a directory for writing", ninep.Tlopen, { 2, ninep.O_WRONLY })
end)

case("two opens of one file", function(dial)
  local peer = dial()
  peer:open(1, "text")
  peer:open(2, "text")
  assert(peer:read(1, 0, 5) == "hello" and peer:read(2, 0, 100) == TEXT)
  local _ = peer:does("a clunk", ninep.Tclunk, { 1 })
  peer:refused("a read of a fid that is gone", ninep.Tread, { 1, 0, 10 })
  assert(peer:read(2, 7, 100) == "9P\n" and peer:read(2, 10, 100) == "")
end)

case("a listing comes in whole entries, and goes on where it stopped", function(dial)
  local peer = dial()
  assert(peer:walk(0, 1).type == ninep.Rwalk)
  local _ = peer:does("the open of the root", ninep.Tlopen, { 1, 0 })
  local seen: mut {string: integer} = {}
  local offset, trips = 0, 0
  while trips < 100 do
    local data = peer:does("a listing", ninep.Treaddir, { 1, offset, 64 }):str(1)
    if data == "" then break end
    local entries = ninep.entries(data)
    assert(entries ~= nil and #data <= 64, "the entries are not whole")
    for _, entry in ipairs(entries) do
      seen[entry.name], offset = (seen[entry.name] or 0) + 1, entry.offset
    end
    trips = trips + 1
  end
  for _, name in ipairs({ "text", "big", "wait", "wake", "dir" }) do
    assert(seen[name] == 1, name .. " is there " .. tostring(seen[name] or 0) .. " times")
  end
end)

case("a read that waits holds up nothing, and gets its text", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  peer:open(2, "text")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  assert(peer:read(2, 0, 100) == TEXT)
  peer:settle()
  assert(#peer.early == 0, "the read did not wait")
  wake(dial, "one\n")
  local reply = peer:reply(7)
  assert(reply.type == ninep.Rread and reply:str(1) == "one\n")
end)

case("a flush ends a read that waits", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  peer:send(ninep.encode(ninep.Tflush, 8, { 7 }))
  -- A reply to the read can come, but only before that of the flush. No text was there for it.
  local reply = peer:next()
  if reply ~= nil and reply.tag == 7 then
    assert(refuse(reply.type) or reply:str(1) == "", "a read that was flushed gave a text that nobody wrote")
    reply = peer:next()
  end
  assert(reply ~= nil and reply.tag == 8 and reply.type == ninep.Rflush, "the flush got no reply")
  -- The tag is free, and the fid still open.
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  wake(dial, "two\n")
  assert(peer:reply(7):str(1) == "two\n")
  assert(peer:ask(ninep.Tflush, { 99 }).type == ninep.Rflush, "a flush of a tag that is not there succeeds")
end)

case("no text is lost between a flush and the next read", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  for n = 1, 20 do
    local text = "text " .. tostring(n) .. "\n"
    peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
    peer:settle()
    local wakes = Poll.spawn(function() wake(dial, text) end)
    -- The flush comes before the text, after it, or at the same time.
    assert(Clock.sleep(n * 400000))
    peer:send(ninep.encode(ninep.Tflush, 8, { 7 }))
    local got = ""
    local reply = peer:next()
    if reply ~= nil and reply.tag == 7 then
      if reply.type == ninep.Rread then got = reply:str(1) end
      reply = peer:next()
    end
    assert(reply ~= nil and reply.tag == 8 and reply.type == ninep.Rflush)
    if got == "" then got = peer:read(1, 0, 100) end
    assert(got == text, ("the text %d is lost: %q came"):format(n, got))
    assert(wakes:join())
  end
end)

case("a clunk of a fid after its flushed read, whose tag another read has", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  peer:send(ninep.encode(ninep.Tflush, 8, { 7 }))
  local reply = peer:next()
  if reply ~= nil and reply.tag == 7 then reply = peer:next() end
  assert(reply ~= nil and reply.tag == 8 and reply.type == ninep.Rflush)
  peer:open(2, "wait")
  peer:send(ninep.encode(ninep.Tread, 7, { 2, 0, 100 }))
  peer:settle()
  assert(peer:ask(ninep.Tclunk, { 1 }).type == ninep.Rclunk)
  wake(dial, "three\n")
  assert(peer:reply(7):str(1) == "three\n")
end)

case("a clunk of a fid with a read that waits", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  -- The read can end with the fid or go on, but the clunk does not wait for it.
  peer:send(ninep.encode(ninep.Tclunk, 8, { 1 }))
  assert(peer:reply(8).type == ninep.Rclunk)
  for _, early in ipairs(peer.early) do
    assert(refuse(early.type) or early:str(1) == "", "a text came that nobody wrote")
  end
  peer:refused("a read of a fid that is gone", ninep.Tread, { 1, 0, 10 })
end)

case("a new Tversion begins again", function(dial)
  local peer = dial()
  peer:open(1, "wait")
  peer:open(2, "text")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  peer:send(ninep.encode(ninep.Tversion, ninep.NOTAG, { 8192, ninep.VERSION }))
  local reply = peer:next()
  if reply ~= nil and reply.tag == 7 then reply = peer:next() end
  assert(reply ~= nil and reply.type == ninep.Rversion, "the Tversion got no reply")
  -- No reply to what was asked before can come now: its tag may be in use again.
  wake(dial, "three\n")
  peer:quiet("after the Rversion")
  peer:refused("a fid from before the Tversion", ninep.Tread, { 2, 0, 10 })
  local _ = peer:does("an attach with a fid from before", ninep.Tattach, { 0, ninep.NOFID, "me", "", NOBODY })
end)

case("messages that nobody knows or that are cut short", function(dial)
  local peer = dial()
  peer:open(1, "text")
  -- A type that is not in 9P, a Tread without its count, and a string that is longer than its message: a refusal or the end of the connection.
  for _, cut in ipairs({ string.pack("<I4BI2", 7, 250, 9), string.pack("<I4BI2I4I8", 19, ninep.Tread, 9, 1, 0), string.pack("<I4BI2I4I4I2I2", 19, ninep.Twalk, 9, 0, 5, 1, 900) }) do
    local one = dial()
    one:open(1, "text")
    one:send(cut)
    local reply = one:next()
    assert(reply == nil or (refuse(reply.type) and reply.tag == 9), "a message that is cut short was answered as a whole one")
  end
  -- A size that is less than that of its own head.
  local small = dial()
  small:send(string.pack("<I4BI2", 3, ninep.Tclunk, 9))
  local after = small:next()
  assert(after == nil or refuse(after.type))
  assert(peer:read(1, 0, 100) == TEXT)
  serves(dial)
end)

case("a message in small pieces", function(dial)
  local peer = dial()
  peer:open(1, "text")
  for char in ninep.encode(ninep.Tread, 1, { 1, 0, 100 }):gmatch("[\0-\xff]") do
    peer:send(char)
    assert(Clock.sleep(Clock.ms(1)))
  end
  assert(peer:reply(1):str(1) == TEXT)
end)

case("a connection that is lost with reads that wait", function(dial)
  for _ = 1, 5 do
    local lost = dial()
    for fid = 1, 5 do
      lost:open(fid, "wait")
      lost:send(ninep.encode(ninep.Tread, 10 + fid, { fid, 0, 100 }))
    end
    lost:settle()
    local _, _ = lost.conn:close()
  end
  local peer = dial()
  peer:open(1, "wait")
  peer:send(ninep.encode(ninep.Tread, 7, { 1, 0, 100 }))
  peer:settle()
  wake(dial, "four\n")
  assert(peer:reply(7):str(1) == "four\n")
end)

case("many that wait all get the text", function(dial)
  local peers: mut {Peer} = {}
  for i = 1, 5 do
    local peer = dial()
    peers[i] = peer
    for fid = 1, 4 do
      peer:open(fid, "wait")
      peer:send(ninep.encode(ninep.Tread, 10 + fid, { fid, 0, 100 }))
    end
    peer:settle()
  end
  wake(dial, "five\n")
  for _, peer in ipairs(peers) do
    for fid = 1, 4 do
      assert(peer:reply(10 + fid):str(1) == "five\n")
    end
  end
end)

--- Runs each case against the server at `address`, in a task of [`Poll.run`], and calls `tells` with its name and why it
--- failed, or nil. Returns the number of cases that failed.
function ninep_conformance.run(address: Net.Address, tells: function(name: string, why: string?)): integer
  local failed = 0
  for _, one in ipairs(cases) do
    local conns: mut {Net.Conn} = {}
    local function dial(msize?: integer, bare?: boolean): Peer
      local conn = assert(Net.connect(address))
      conns[#conns + 1] = conn
      local peer: Peer = { conn = conn, frames = ninep.frames(), early = {} }
      if bare ~= true then
        peer:send(ninep.encode(ninep.Tversion, ninep.NOTAG, { msize or 65536, ninep.VERSION }))
        assert(peer:reply(ninep.NOTAG):str(2) == ninep.VERSION, "the server does not speak 9P2000.L")
        local _ = peer:does("an attach", ninep.Tattach, { 0, ninep.NOFID, "me", "", NOBODY })
      end
      return peer
    end
    local ran, raised = pcall(function() one.does(dial) end)
    for _, conn in ipairs(conns) do
      local _, _ = conn:close()
    end
    if not ran then failed = failed + 1 end
    tells(one.name, if ran then nil else tostring(raised) end)
  end
  return failed
end

return ninep_conformance
