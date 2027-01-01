--- A client of plain 9P2000, as those of Plan 9, of Inferno and of Go programs are, has the files that a program serves.

local Channel = require("cosmic.channel")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- Returns the data of a Twstat that changes what is given, and lets the rest stay.
local function changing(name: string, length: integer, mode?: integer, mtime?: integer): string
  return ninep.stat({
    type = 0xffff, dev = 0xffffffff, qid = { type = 0xff, version = 0xffffffff, path = -1 }, mode = mode or 0xffffffff,
    atime = 0xffffffff, mtime = mtime or 0xffffffff, length = length, name = name, uid = "", gid = "", muid = "",
  })
end

--- What the program that serves holds.
local record Held
  mut body: string
  mut log: string
  --- The directories below `dirs`.
  mut dirs: mut {string: boolean}
  events: Channel.Queue<string>
end

local class Peer
  conn: Net.Conn
  frames: ninep.Frames

  function send(self, kind: integer, tag: integer, values: {ninep.Value})
    assert(self.conn:write(ninep.encode(kind, tag, values, true)))
  end

  function next(self): ninep.Message
    while true do
      local message = self.frames:next(ninep.MSIZE, true)
      assert(message ~= nil, "the server sent what is no message of 9P2000")
      if message ~= false then return message end
      local data, why = self.conn:read()
      assert(data ~= nil, tostring(why))
      assert(data ~= false, "the server ended the connection")
      self.frames:feed(data)
    end
  end

  --- Sends one that must be done, whose reply has the next type.
  function does(self, kind: integer, values: {ninep.Value}): ninep.Message
    self:send(kind, 1, values)
    local reply = self:next()
    assert(reply.type == kind + 1, ("%d got %d: %s"):format(kind, reply.type, reply:str(1)))
    return reply
  end

  --- Sends one that must be refused, and returns the words of the refusal.
  function refused(self, kind: integer, values: {ninep.Value}): string
    self:send(kind, 1, values)
    local reply = self:next()
    assert(reply.type == ninep.Rerror, ("%d was not refused: %d"):format(kind, reply.type))
    return reply:str(1)
  end

  function walk(self, newfid: integer, ...: string): ninep.Message
    assert(self.conn:write(ninep.walk(1, 0, newfid, { ... })))
    return self:next()
  end

  function open(self, fid: integer, mode: integer, ...: string)
    assert(self:walk(fid, ...).type == ninep.Rwalk)
    assert(self:does(ninep.Topen, { fid, mode }):int(4) == 65536 - ninep.HEAD)
  end

  function stat(self, fid: integer): ninep.Stat
    return assert(ninep.stats(self:does(ninep.Tstat, { fid }):str(1)))[1]!
  end
end

--- Runs `does` with a plain client whose fid 0 is the root of some files.
local function served(tmp: string, does: function(Peer, Held))
  Poll.run(function()
    local held: Held = { body = "hello\n", log = "", dirs = {}, events = Channel.new({ capacity = 8 }) }
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string, user: string): Directory.File?
      local below = path:match("^dirs/([^/]+)$")
      if path == "" then
        return { names = function(): {string} return { "body", "dirs", "event", "log", "user" } end }
      elseif path == "body" then
        return {
          read = function(): string return held.body end,
          write = function(data: string): true
            held.body = data
            return true
          end,
          modified = function(): integer return 5000000000 end,
        }
      elseif path == "user" then
        return { read = function(): string return user end }
      elseif path == "log" then
        return {
          read = function(): string return held.log end,
          append = function(data: string): true
            held.log = held.log .. "[" .. data .. "]"
            return true
          end,
        }
      elseif path == "event" then
        return { open = function(_: Directory.How): Directory.Open
          return { read = function(_: integer, _: integer): (string) | (nil, Failure)
            local event, why = held.events:receive()
            if event == nil then return nil, why end
            return if event == false then "" else event end
          end }
        end }
      elseif path == "dirs" then
        return {
          names = function(): {string}
            local names: mut {string} = {}
            for name in pairs(held.dirs) do
              names[#names + 1] = name
            end
            return names
          end,
          make = function(name: string): true
            held.dirs[name] = true
            return true
          end,
          remove = function(name: string): true
            held.dirs[name] = nil
            return true
          end,
          move = function(from: string, name: string): true
            held.dirs[from:match("[^/]*$")!] = nil
            held.dirs[name] = true
            return true
          end,
        }
      elseif below == "broken" then
        error("no answer")
      elseif below ~= nil and held.dirs[below] == true then
        return { names = function(): {string} return {} end }
      end
      return nil
    end))
    local conn <close> = assert(Net.connect(directory.server!.listener.address))
    local peer: Peer = { conn = conn, frames = ninep.frames() }
    local version = peer:does(ninep.Tversion, { 65536, "9P2000" })
    -- A name longer than a stat can hold three times ends nobody's connection.
    assert(peer:does(ninep.Tattach, { 9, ninep.NOFID, ("g"):rep(30000), "" }):int(1) == ninep.QTDIR)
    assert(#peer:stat(9).uid == 255)
    assert(version:int(1) == 65536 and version:str(2) == "9P2000")
    assert(peer:does(ninep.Tattach, { 0, ninep.NOFID, "glenda", "" }):int(1) == ninep.QTDIR)
    does(peer, held)
  end)
end

local function test_a_plain_client_reads_and_writes(tmp: string)
  served(tmp, function(peer: Peer, held: Held)
    peer:open(1, 0, "body")
    assert(peer:does(ninep.Tread, { 1, 1, 100 }):str(1) == "ello\n")
    peer:open(2, 1 | ninep.OTRUNC, "body")
    assert(peer:does(ninep.Twrite, { 2, 0, "new" }):int(1) == 3)
    assert(held.body == "hello\n", "the write goes with the close")
    local _ = peer:does(ninep.Tclunk, { 2 })
    assert(held.body == "new")
    -- A file is opened to be executed as it is to be read.
    peer:open(3, 3, "user")
    assert(peer:does(ninep.Tread, { 3, 0, 100 }):str(1) == "glenda")
    local _ = peer:refused(ninep.Twrite, { 3, 0, "x" })
    assert(peer:walk(4, "user").type == ninep.Rwalk)
    assert(peer:refused(ninep.Topen, { 4, 1 }) == "Permission denied")
    -- To empty a file is to write it.
    for _, access in ipairs({ 0, 3 }) do
      assert(peer:refused(ninep.Topen, { 4, access | ninep.OTRUNC }):find("writes", 1, true) ~= nil)
    end
    assert(peer:refused(ninep.Topen, { 4, ninep.ORCLOSE }):find("removed", 1, true) ~= nil)
  end)
end

local function test_a_file_that_only_grows_takes_each_write_at_its_end(tmp: string)
  served(tmp, function(peer: Peer, held: Held)
    held.log = "0"
    assert(peer:walk(1, "log").qids[1]!.type == ninep.QTAPPEND)
    assert(peer:does(ninep.Topen, { 1, 1 | ninep.OTRUNC }):int(1) == ninep.QTAPPEND)
    local _ = peer:does(ninep.Twrite, { 1, 0, "a" })
    local _ = peer:does(ninep.Twrite, { 1, 0, "b" })
    assert(held.log == "0[a][b]", held.log)
    local _ = peer:does(ninep.Tclunk, { 1 })
    assert(held.log == "0[a][b]", held.log)
    assert(peer:walk(1, "log").type == ninep.Rwalk)
    local stat = peer:stat(1)
    assert(stat.mode == (ninep.DMAPPEND | 0x1a4) and stat.qid.type == ninep.QTAPPEND, tostring(stat.mode))
  end)
end

local function test_a_directory_is_read_as_whole_stats(tmp: string)
  served(tmp, function(peer: Peer)
    peer:open(1, 0)
    local names: mut {string} = {}
    local at, trips = 0, 0
    while true do
      local data = peer:does(ninep.Tread, { 1, at, 150 }):str(1)
      if data == "" then break end
      assert(#data <= 150)
      for _, stat in ipairs(assert(ninep.stats(data))) do
        names[#names + 1] = stat.name
        assert(stat.uid == "glenda")
        assert(((stat.mode & ninep.DMDIR) ~= 0) == (stat.name == "dirs"))
      end
      at, trips = at + #data, trips + 1
    end
    assert(table.concat(names, " ") == "body dirs event log user" and trips > 1)
    -- It begins again at 0, and at no other place.
    local _ = peer:refused(ninep.Tread, { 1, 7, 1000 })
    assert(#peer:does(ninep.Tread, { 1, 0, 8000 }):str(1) == at)
    local _ = peer:refused(ninep.Tread, { 1, 0, 20 })
  end)
end

local function test_a_plain_client_looks(tmp: string)
  served(tmp, function(peer: Peer)
    local root = peer:stat(0)
    assert(root.name == "/" and root.mode == (ninep.DMDIR | 0x16d) and root.qid.type == ninep.QTDIR)
    assert(peer:walk(1, "body").type == ninep.Rwalk)
    local body = peer:stat(1)
    assert(body.name == "body" and body.mode == 0x1a4 and body.mtime == 5 and body.length == 0)
    local _ = peer:does(ninep.Topen, { 1, 0 })
    assert(peer:stat(1).length == 6)
  end)
end

local function test_a_refusal_has_the_words_that_plan_9_looks_for(tmp: string)
  served(tmp, function(peer: Peer)
    local reply = peer:walk(1, "none")
    assert(reply.type == ninep.Rerror and reply:str(1) == "file does not exist", reply:str(1))
    -- A walk that came a part of the way says how far.
    assert(#peer:walk(1, "dirs", "none").qids == 1)
    local _ = peer:refused(ninep.Tstat, { 1 })
    -- The requests of 9P2000.L are not known here, nor a sign-in.
    assert(peer.conn:write(ninep.encode(ninep.Tgetattr, 1, { 0, 0 })))
    assert(peer:next().type == ninep.Rerror)
    assert(peer.conn:write(string.pack("<I4BI2I4s2s2", 21, 102, 1, 5, "glenda", "")))
    assert(peer:next().type == ninep.Rerror)
  end)
end

local function test_a_plain_client_makes_renames_and_removes(tmp: string)
  served(tmp, function(peer: Peer, held: Held)
    assert(peer:walk(1, "dirs").type == ninep.Rwalk)
    assert(peer:does(ninep.Tcreate, { 1, "a", ninep.DMDIR | 0x1ed, 0 }):int(1) == ninep.QTDIR)
    assert(held.dirs["a"] == true and peer:stat(1).name == "a")
    assert(peer:does(ninep.Tread, { 1, 0, 1000 }):str(1) == "")
    assert(peer:walk(2, "dirs").type == ninep.Rwalk)
    assert(peer:refused(ninep.Tcreate, { 2, "f", 0x1a4, 1 }) == "no file is made here")
    assert(peer:refused(ninep.Tcreate, { 2, "a", ninep.DMDIR, 0 }) == "File exists")
    local _ = peer:does(ninep.Twstat, { 1, changing("b", -1) })
    assert(held.dirs["b"] == true and held.dirs["a"] == nil and peer:stat(1).name == "b")
    held.dirs["c"] = true
    assert(peer:refused(ninep.Twstat, { 1, changing("c", -1) }) == "File exists")
    -- A name whose look fails can be in use.
    assert(peer:refused(ninep.Twstat, { 1, changing("broken", -1) }):find("no answer", 1, true) ~= nil)
    assert(held.dirs["b"] == true)
    local _ = peer:does(ninep.Tremove, { 1 })
    assert(held.dirs["b"] == nil)
    -- The fid goes, also if the file stays.
    local _ = peer:refused(ninep.Tstat, { 1 })
    assert(peer:walk(1, "body").type == ninep.Rwalk)
    local _ = peer:refused(ninep.Tremove, { 1 })
    local _ = peer:refused(ninep.Tstat, { 1 })
  end)
end

local function test_a_wstat_changes_a_size_or_nothing(tmp: string)
  served(tmp, function(peer: Peer, held: Held)
    peer:open(1, 2, "body")
    local _ = peer:does(ninep.Twstat, { 1, changing("", 2) })
    assert(held.body == "hello\n")
    -- One that changes nothing has the program take what was written.
    local _ = peer:does(ninep.Twstat, { 1, changing("", -1) })
    assert(held.body == "he")
    local _ = peer:refused(ninep.Twstat, { 1, changing("other", 2) })
    local _ = peer:refused(ninep.Twstat, { 1, changing("", -1, 0x1ff) })
    local _ = peer:refused(ninep.Twstat, { 1, changing("", -1, nil, 5) })
    local _ = peer:refused(ninep.Twstat, { 1, "short" })
    peer:open(2, 0, "body")
    local _ = peer:refused(ninep.Twstat, { 2, changing("", 2) })
  end)
end

local function test_a_read_that_waits_is_flushed(tmp: string)
  served(tmp, function(peer: Peer, held: Held)
    peer:open(1, 0, "event")
    peer:send(ninep.Tread, 7, { 1, 0, 100 })
    assert(peer:stat(0).name == "/")
    peer:send(ninep.Tflush, 8, { 7 })
    local reply = peer:next()
    if reply.tag == 7 then
      assert(reply.type == ninep.Rerror)
      reply = peer:next()
    end
    assert(reply.tag == 8 and reply.type == ninep.Rflush)
    assert(held.events:try_send("one\n"))
    assert(peer:does(ninep.Tread, { 1, 0, 100 }):str(1) == "one\n")
  end)
end

--- A client can offer more than 9P2000, such as 9P2000.u, and gets the plain version.
local function test_each_version_begins_again(tmp: string)
  served(tmp, function(peer: Peer)
    assert(peer:does(ninep.Tversion, { 8192, "9P2000.u" }):str(2) == "9P2000")
    assert(peer:does(ninep.Tversion, { 8192, "9P2000.L" }):str(2) == "9P2000.L")
    assert(peer.conn:write(ninep.encode(ninep.Tattach, 1, { 0, ninep.NOFID, "me", "", 0 })))
    assert(peer:next().type == ninep.Rattach)
    -- A plain open is not known there.
    peer:send(ninep.Topen, 1, { 0, 0 })
    assert(peer:next().type == ninep.Rlerror)
  end)
end
