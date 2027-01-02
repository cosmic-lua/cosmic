--- Files over 9P2000.L: how many messages a call takes, what goes on while one waits, and what another client than
--- cosmic's gets.

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local NetstackFixture = require("internal.build.netstack_fixture")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local served_files = require("internal.cosmic.served_files")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")
local _ = require("internal.build.directory_child_fake")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)

--- The types of the requests that passed, and in how many parts they came: one for each time that the client waited.
local record Count
  mut types: mut {integer}
  mut trips: integer
  --- What passes them on.
  mut passes?: Poll.Task
end

local record Held
  events: Channel.Queue<string>
  written: mut {string}
  mut open: integer
  --- How many read `slow` now, and the most that did at once.
  mut slow: integer
  mut most: integer
  --- How long each takes.
  mut wait: integer
  --- What `body` holds.
  mut body: string
end

--- Serves `body` (text), `log` (what is appended), `event` (a stream, which also takes writes) and `slow` (computed by a
--- wait), and runs `does` with the address of their server.
local function served(tmp: string, does: function(Net.Address, Held))
  Poll.run(function()
    local held: Held = { events = Channel.new({ capacity = 8 }), written = {}, open = 0, slow = 0, most = 0, wait = Clock.ms(40), body = "hello\n" }
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "body", "event", "log", "slow" } end }
      elseif path == "body" then
        return {
          read = function(): string return held.body end,
          write = function(data: string): true
            held.written[#held.written + 1] = data
            held.body = data
            return true
          end,
        }
      elseif path == "slow" then
        return {
          read = function(): string
            held.slow = held.slow + 1
            held.most = math.max(held.most, held.slow)
            local _ <close> = Defer.new(function() held.slow = held.slow - 1 end)
            assert(Clock.sleep(held.wait))
            return "late\n"
          end,
        }
      elseif path == "event" then
        return {
          open = function(_: Directory.How): Directory.Open
            held.open = held.open + 1
            return {
              next = function(_: integer): (string) | (nil, Failure)
                local event, why = held.events:receive()
                if event == nil then return nil, why end
                return if event == false then "" else event end
              end,
              write = function(data: string): true
                held.written[#held.written + 1] = data
                return true
              end,
              close = function(_: boolean): true
                held.open = held.open - 1
                return true
              end,
            }
          end,
        }
      end
      return nil
    end))
    does(directory.server!.listener.address, held)
  end)
end

--- Passes one connection on to `address`, and counts what goes there. What comes with no reply in between is one trip: a
--- system can give what was written at once in two reads, as macOS does at times.
local function counted(address: Net.Address, count: Count): Net.Address
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  count.passes = Poll.spawn(function()
    local near <close> = assert(listener:accept())
    assert(listener:close())
    local far <close> = assert(Net.connect(address))
    local replied = true
    local _ = Poll.spawn(function()
      while true do
        local data = far:read()
        replied = true
        if data == nil or data == false or near:write(data) == nil then return end
      end
    end)
    local frames = ninep.frames()
    while true do
      local data = near:read()
      if data == nil or data == false then break end
      if replied then count.trips = count.trips + 1 end
      replied = false
      frames:feed(data)
      local message = frames:next(ninep.MSIZE)
      while message ~= nil and message ~= false do
        count.types[#count.types + 1] = message.type
        message = frames:next(ninep.MSIZE)
      end
      assert(far:write(data))
    end
  end)
  return listener.address
end

local function read_whole(tree: FileTree.Tree, path: string): string
  local open <const> = assert(tree:open(path, { reads = true, writes = false, appends = false, empties = false }))
  local parts: mut {string} = {}
  local at = 0
  while true do
    local got = assert(open:read(at, 65536))
    if got == "" then break end
    parts[#parts + 1], at = got, at + #got
  end
  assert(open:close(true))
  return table.concat(parts)
end

local function test_a_small_read_is_one_trip(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local count: Count = { types = {}, trips = 0, passes = nil }
    local tree = ninep_client.new(counted(address, count), sys.getpid())
    --- What `does` sent.
    local function sent(does: function()): string
      count.types, count.trips = {}, 0
      does()
      return table.concat(count.types, " ") .. " in " .. tostring(count.trips)
    end
    local function read()
      assert(read_whole(tree, "/body") == "hello\n")
    end
    local first = sent(read)
    -- A version and an attach together, then a walk, an open, the attributes and a read.
    assert(first == "100 104 110 12 24 116 in 2", first)
    -- The close of the one before goes with them.
    local again = sent(read)
    assert(again == "120 110 12 24 116 in 1", again)
    local look = sent(function() assert(assert(tree:look("/body")).size == 0) end)
    assert(look == "120 110 24 in 1", look)
    local write = sent(function()
      local open = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = true }))
      assert(open:write(0, "new"))
      assert(open:close(true))
    end)
    assert(write == "120 110 12 24 118 120 in 2", write)
    assert(held.written[1] == "new")
    local names = sent(function() assert(assert(tree:list("/"))["event"] == "file") end)
    assert(names == "110 12 40 in 1", names)
    count.passes!:cancel()
  end)
end

--- All of a small file of a served disk comes in one trip, and of a longer one in two. A link is followed, and a limit kept.
local function test_a_whole_file_of_a_disk_is_one_trip(tmp: string)
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    local room = (64 << 10)
    local long = ("0123456789abcdef"):rep(3 << 16)
    for name, size in pairs({ empty = 0, small = 6, below = room - 1, full = room, above = room + 1, long = #long }) do
      assert(Fs.write(tmp .. "/v/" .. name, long:sub(1, size)))
    end
    assert(Fs.mkdirs(tmp .. "/v/d"))
    assert(Fs.symlink("small", tmp .. "/v/link"))
    local server <close> = assert(volume_server.serve(volume.files))
    local count: Count = { types = {}, trips = 0, passes = nil }
    local address = counted(server.server.listener.address, count)
    local away = served_files.at(served_files.of_disk(address, sys.getpid(), volume.files.beside!))
    assert(volume_calls.mount(away, tmp .. "/w"))
    local function read(name: string, most?: integer): (string, integer)
      count.trips = 0
      local text = assert(Fs.read(tmp .. "/w/" .. name, most))
      return text, count.trips
    end
    local _, _ = read("small")
    for name, size in pairs({ empty = 0, small = 6, below = room - 1, full = room, above = room + 1, long = #long }) do
      local text, trips = read(name)
      assert(text == long:sub(1, size), name)
      -- A close is sent, and nobody waits for it.
      local most = if size < room then 2 else 3 end
      assert(trips <= most, name .. ": " .. tostring(trips))
      for _, limit in ipairs({ 0, 1, 6, room, room + 1, 2 * room }) do
        assert((read(name, limit)) == long:sub(1, math.min(size, limit)), name .. " to " .. tostring(limit))
      end
    end
    assert((read("link")) == long:sub(1, 6))
    assert((read("small", -1)) == "")
    for name, errno in pairs({ ["none"] = sys.ENOENT, ["small/x"] = sys.ENOTDIR, ["d"] = sys.EISDIR }) do
      local text, why = Fs.read(tmp .. "/w/" .. name)
      local same, same_why = Fs.read(tmp .. "/v/" .. name)
      assert(text == nil and same == nil and why.errno == errno and same_why.errno == errno, name .. ": " .. tostring(why))
    end
    -- Nothing stays open, and nothing is kept: what another program writes is there.
    assert(Fs.write(tmp .. "/v/small", "other"))
    assert((read("small")) == "other")
    while next(volume.files.opens) ~= nil do
      assert(Clock.sleep(Clock.ms(1)))
    end
    volume_calls.close(away)
    assert(volume_calls.unmount(away))
    count.passes!:cancel()
  end)
end

--- A whole read that a cancel or the end of the connection cuts short fails. It never gives a part as the whole.
local function test_a_whole_file_is_never_cut_short(tmp: string)
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    local long = ("0123456789abcdef"):rep(3 << 18)
    assert(Fs.write(tmp .. "/v/long", long))
    local server <close> = assert(volume_server.serve(volume.files))
    for i, ends in ipairs({ "cancel", "connection" }) do
      local cut = 0
      -- Each round ends the read after one part more of the file came.
      for after = 1, 14 do
        local came = 0
        local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
        local reader: Poll.Task? = nil
        local passes = Poll.spawn(function()
          local near <close> = assert(listener:accept())
          assert(listener:close())
          local far <close> = assert(Net.connect(server.server.listener.address))
          local asks = Poll.spawn(function()
            while true do
              local data = near:read()
              if data == nil or data == false or far:write(data) == nil then return end
            end
          end)
          while true do
            local data = far:read()
            if data == nil or data == false then break end
            came = came + #data
            if came > after * 800000 and reader ~= nil then
              if ends == "connection" then break end
              reader!:cancel()
              reader = nil
            end
            if near:write(data) == nil then break end
          end
          asks:cancel()
        end)
        local away = served_files.at(served_files.of_disk(listener.address, sys.getpid(), volume.files.beside!))
        local at = ("%s/w%d-%d"):format(tmp, i, after)
        assert(volume_calls.mount(away, at))
        reader = Poll.spawn(function()
          local text, _ = Fs.read(at .. "/long")
          assert(text == nil or #text == #long, if text ~= nil then tostring(#text) else "" end)
          if text == nil then cut = cut + 1 end
        end)
        local task = reader
        local done, why = task!:join()
        assert(done ~= nil or why!.kind == "cancelled", tostring(why))
        passes:cancel()
        volume_calls.close(away)
        assert(volume_calls.unmount(away))
      end
      assert(cut > 5, ends .. ": " .. tostring(cut))
    end
    assert(Fs.read(tmp .. "/v/long", -1) == "")
  end)
end

--- An open that is followed by no read takes no event, and does not wait for one.
local function test_an_open_takes_no_event(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local how: FileTree.How = { reads = true, writes = false, appends = false, empties = false }
    assert(held.events:send("one"))
    assert(assert(tree:open("/event", how)):close(true))
    local open = assert(tree:open("/event", how))
    assert(open:read(0, 10) == "one")
    assert(held.events:send("two"))
    assert(open:read(3, 10) == "two")
    assert(open:close(true))
  end)
end

--- One question says that a file is not there, and if the directory that it would be in is.
local function test_an_absent_file_is_asked_for_once(tmp: string)
  served(tmp, function(address: Net.Address, _: Held)
    local count: Count = { types = {}, trips = 0, passes = nil }
    local _ <close> = assert(Directory.mount(tmp .. "/m", counted(address, count)))
    assert(sys.stat(tmp .. "/m/body"))
    local deep = ("/a"):rep(ninep.WALKS)
    for _, case in ipairs({
        { path = "/absent", errno = sys.ENOENT },
        { path = "/absent/below", errno = sys.ENOENT },
        { path = "/body/below", errno = sys.ENOTDIR },
        { path = "/body" .. deep, errno = sys.ENOTDIR },
        { path = deep .. "/a", errno = sys.ENOENT },
    }) do
      count.trips = 0
      local none, _, errno = sys.stat(tmp .. "/m" .. case.path)
      assert(none == nil and errno == case.errno, case.path .. ": " .. tostring(errno))
      assert(count.trips == 1, case.path .. ": " .. tostring(count.trips) .. " trips")
    end
    count.trips = 0
    local fd, _, errno = sys.open(tmp .. "/m/absent", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL)
    assert(fd == nil and errno == sys.ENOENT and count.trips == 1, tostring(errno) .. " in " .. tostring(count.trips))
    local tree = ninep_client.new(address, sys.getpid())
    for path, in_dir in pairs({ ["/absent"] = true, ["/absent/below"] = false, [deep] = false }) do
      local look, _, look_errno, said = tree:look(path)
      assert(look == nil and look_errno == sys.ENOENT and said == in_dir, path .. ": " .. tostring(said))
    end
    count.passes!:cancel()
  end)
end

--- A root that was a file can be a directory later, and a path can be there as far as the first of its walks goes.
local function test_an_absent_file_below_any_root(tmp: string)
  Poll.run(function()
    local is_dir = false
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" or path:match("^[d/]+$") ~= nil or (path == "part" and is_dir) then
        return { names = function(): {string} return { "d", "part" } end }
      elseif path == "part" then
        return { read = function(): string return "text" end }
      end
      return nil
    end))
    local address = directory.server!.listener.address
    local _ <close> = assert(Directory.mount(tmp .. "/m", address))
    local _ <close> = assert(Directory.mount(tmp .. "/p", address, { part = "part" }))
    local function errno_of(path: string): integer?
      local _, _, errno = sys.stat(tmp .. path)
      return errno
    end
    assert(errno_of("/p/x") == sys.ENOTDIR)
    is_dir = true
    assert(errno_of("/p/x") == sys.ENOENT)
    for _, count in ipairs({ ninep.WALKS - 1, ninep.WALKS, ninep.WALKS + 1 }) do
      local deep = "/m" .. ("/d"):rep(count)
      assert(errno_of(deep) == nil and errno_of(deep .. "/x") == sys.ENOENT and errno_of(deep .. "/x/y") == sys.ENOENT, deep)
      assert(errno_of(deep .. "/part/x") == sys.ENOENT)
    end
  end)
end

--- A long file comes in two reads, though the first bytes of it come with the open: the rest is not asked for in pieces.
local function test_a_long_file_is_read_in_two(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    held.body = ("0123456789abcdef"):rep(1 << 16)
    local count: Count = { types = {}, trips = 0, passes = nil }
    local far <close> = assert(Directory.mount(tmp .. "/far", counted(address, count)))
    for _ = 1, 2 do
      count.types = {}
      assert(Fs.read(tmp .. "/far/body") == held.body)
    end
    local reads = 0
    for _, kind in ipairs(count.types) do
      if kind == ninep.Tread then reads = reads + 1 end
    end
    assert(reads == 2, tostring(reads) .. " reads")
    far:close()
    count.passes!:cancel()
  end)
end

--- Who reads a long file in small pieces waits a few times, and gets each byte once. One who reads here and there gets
--- what was asked for.
local function test_reads_go_ahead_of_who_reads_on(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local lines: mut {string} = {}
    for i = 1, 1 << 17 do
      lines[#lines + 1] = ("%015d\n"):format(i)
    end
    held.body = table.concat(lines)
    local count: Count = { types = {}, trips = 0, passes = nil }
    local tree = ninep_client.new(counted(address, count), sys.getpid())
    for _ = 1, 2 do
      count.types, count.trips = {}, 0
      assert(read_whole(tree, "/body") == held.body)
      assert(count.trips <= 8, tostring(count.trips) .. " waits for 32 reads")
    end
    local open = assert(tree:open("/body", { reads = true, writes = true, appends = false, empties = false }))
    for _, at in ipairs({ 1600000, 16, 0, 100, 2097140, 65536 }) do
      assert(open:read(at, 1000) == held.body:sub(at + 1, at + 1000), tostring(at))
    end
    assert(open:read(0, 1 << 24) == held.body)
    assert(open:read(#held.body, 10) == "")
    -- What was written is there for the next read, also where that was ahead.
    assert(open:read(0, 100))
    assert(open:read(100, 100) and open:read(200, 100))
    assert(open:write(300, "new"))
    assert(open:write(303, "er"))
    assert(open:read(299, 7) == held.body:sub(300, 300) .. "newer" .. held.body:sub(306, 306))
    assert(open:close(true))
    assert(held.body:sub(301, 305) == "newer" and #held.body == (1 << 21))
    count.passes!:cancel()
  end)
end

--- Small writes go with the close. One that the server refuses fails the close, and the program that serves the file has
--- nothing of it.
local function test_writes_go_with_the_close(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local count: Count = { types = {}, trips = 0, passes = nil }
    local tree = ninep_client.new(counted(address, count), sys.getpid())
    local how: FileTree.How = { reads = false, writes = true, appends = false, empties = true }
    local open = assert(tree:open("/body", how))
    count.types = {}
    for i = 1, 100 do
      assert(open:write(i - 1, "x"))
    end
    assert(open:close(true))
    assert(table.concat(count.types, " ") == "118 120" and held.body == ("x"):rep(100))
    open = assert(tree:open("/body", how))
    assert(open:write(0, "a"))
    assert(open:write(1 << 30, "b"))
    local done, _, errno = open:close(true)
    assert(not done and errno == 27, tostring(errno))
    open = assert(tree:open("/body", how))
    assert(open:write(0, "a"))
    assert(open:close(false))
    assert(#held.written == 1 and held.body == ("x"):rep(100))
    -- More than one message holds.
    open = assert(tree:open("/body", how))
    local piece = ("0123456789abcdef"):rep(1 << 12)
    for i = 0, 39 do
      assert(open:write(i * #piece, piece))
    end
    assert(open:close(true))
    assert(held.body == piece:rep(40))
    count.passes!:cancel()
  end)
end

--- A program that hears of a refused write only as it asks for the size hears of it again at the close.
local function test_a_write_refused_after_it_returned_fails_the_close(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local far <close> = assert(Directory.mount(tmp .. "/far", address))
    local fd = assert(sys.open(tmp .. "/far/body", sys.O_WRONLY | sys.O_TRUNC))
    assert(sys.write(fd, "a"))
    assert(sys.lseek(fd, 1 << 30, sys.SEEK_SET))
    assert(sys.write(fd, "b"))
    assert(sys.fstat(fd) == nil)
    local synced, _, _ = sys.fsync(fd)
    assert(not synced)
    local closed, _, errno = sys.close(fd)
    assert(not closed and errno == 27, tostring(errno))
    assert(#held.written == 0)
    -- A name below a file is told from one that is not there.
    local none, _, list_errno = sys.readdir(tmp .. "/far/body/x")
    assert(none == nil and list_errno == sys.ENOTDIR, tostring(list_errno))
    far:close()
  end)
end

--- Tasks that share an open file: a read that was under way as another task wrote keeps no old bytes, and what one wrote
--- is not lost where it cannot be sent yet.
local function test_tasks_share_an_open_file(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    held.body = ("o"):rep(1 << 20)
    local tree = ninep_client.new(address, sys.getpid())
    local open = assert(tree:open("/body", { reads = true, writes = true, appends = false, empties = false }))
    assert(open:read(0, 1000))
    assert(open:read(1000, 1000))
    local reads = Poll.spawn(function() assert(open:read(2000, 1000)) end)
    assert(Clock.sleep(0))
    assert(open:write(3500, "NEW"))
    assert(open:read(3500, 3) == "NEW")
    assert(reads:join())
    assert(open:read(3500, 3) == "NEW")
    assert(open:close(true))
    local events = assert(tree:open("/event", { reads = false, writes = true, appends = false, empties = false }))
    open = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = true }))
    assert(open:write(0, "abc"))
    local sends = Poll.spawn(function() assert(events:write(0, ("x"):rep(1 << 20))) end)
    assert(Clock.sleep(0))
    -- Code that cannot wait as a task does is refused meanwhile.
    local looked: FileTree.Look? = nil
    coroutine.wrap(function() looked = open:look() end)()
    assert(looked == nil)
    assert(sends:join())
    assert(open:write(3, "def"))
    assert(open:close(true))
    assert(events:close(true))
    assert(held.body == "abcdef", held.body)
    -- What a killed task has sent is done.
    open = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = true }))
    assert(open:write(0, "abc"))
    local looks = Poll.spawn(function() local _, _, _ = open:look() end)
    assert(Clock.sleep(0))
    looks:kill()
    assert(open:write(3, "def"))
    assert(open:close(true))
    assert(held.body == "abcdef", held.body)
  end)
end

--- Another server than cosmic's: it knows only the plain version, says nothing to an attach before that, and gives less
--- than was asked for.
local function test_a_plain_server_that_gives_short_reads()
  Poll.run(function()
    local text = ("0123456789"):rep(3000)
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serves = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      local frames = ninep.frames()
      local agreed = false
      while true do
        local message = frames:next(ninep.MSIZE)
        if message == nil then return end
        if message == false then
          local data = conn:read()
          if data == nil or data == false then return end
          frames:feed(data)
          continue
        end
        local kind, tag = message.type, message.tag
        local reply = ""
        if kind == ninep.Tversion then
          agreed = message:str(2) == ninep.VERSION
          reply = ninep.encode(ninep.Rversion, tag, { 8192, if agreed then ninep.VERSION else "unknown" end })
        elseif not agreed then
          continue
        elseif kind == ninep.Tattach then
          reply = ninep.encode(ninep.Rattach, tag, { ninep.QTDIR, 0, 1 })
        elseif kind == ninep.Twalk then
          reply = ninep.walked(tag, { { type = 0, version = 7, path = 2 } })
        elseif kind == ninep.Tlopen then
          reply = ninep.encode(ninep.Rlopen, tag, { 0, 7, 2, 0 })
        elseif kind == ninep.Tgetattr then
          reply = ninep.encode(ninep.Rgetattr, tag, { 0x7ff, 0, 7, 2, 0x81a4, 0, 0, 1, 0, #text, 4096, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
        elseif kind == ninep.Tread then
          local at = message:int(2)
          reply = ninep.encode(ninep.Rread, tag, { text:sub(at + 1, at + math.min(message:int(3), 1000)) })
        else
          reply = ninep.encode(kind + 1, tag, {})
        end
        assert(conn:write(reply))
      end
    end)
    local tree = ninep_client.new(listener.address, 0)
    for _ = 1, 2 do
      assert(read_whole(tree, "/text") == text)
    end
    -- It walks one name of any path, to a file.
    local below, _, errno = tree:look("/text/below")
    assert(below == nil and errno == sys.ENOTDIR, tostring(errno))
    serves:cancel()
    assert(listener:close())
  end)
end

--- A wait for a file parks the task that asks, and not its program.
local function test_a_clock_goes_on_beside_a_slow_read(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local done = false
    local ticks = 0
    local clock = Poll.spawn(function()
      while not done do
        assert(Clock.sleep(Clock.ms(1)))
        ticks = ticks + 1
      end
    end)
    local tasks: mut {Poll.Task} = {}
    for i = 1, 10 do
      tasks[i] = Poll.spawn(function() assert(read_whole(tree, "/slow") == "late\n") end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    done = true
    assert(clock:join())
    assert(held.most == 10, "all ask at once, but " .. tostring(held.most) .. " did")
    assert(ticks >= 3, tostring(ticks))
  end)
end

--- A read that waits holds up neither a write to the same open file nor another file, and gives its event to nobody once
--- it is cancelled.
local function test_a_read_that_waits_is_cancelled_alone(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local open = assert(tree:open("/event", { reads = true, writes = true, appends = false, empties = false }))
    local got = ""
    local waits = Poll.spawn(function()
      local text, _, _ = open:read(0, 100)
      got = text or ""
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(open:write(0, "act"))
    assert(held.written[1] == "act")
    assert(read_whole(tree, "/body") == "hello\n")
    waits:cancel()
    local _, _ = waits:join()
    assert(got == "")
    -- The flush is on its way before this.
    assert(read_whole(tree, "/body") == "hello\n")
    assert(held.events:send("one"))
    assert(open:read(0, 100) == "one")
    local again = Poll.spawn(function() local _, _ = open:read(0, 100) end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(open:close(true))
    assert(again:join())
    while held.open > 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
  end)
end

--- Two programs read each other's files, one read within another.
local function test_two_programs_read_each_other(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_child_fake"))
  Poll.run(function()
    local child_tree: FileTree.Tree? = nil
    local _ <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "body" then
        return { read = function(): string return "of the parent" end }
      elseif path == "echo" then
        return { read = function(): string
          return "parent(" .. read_whole(child_tree!, "/body") .. ")"
        end }
      end
      return if path == "" then { names = function(): {string} return {} end } else nil end
    end))
    local child <close> = assert(Child.start({ program, "serve", tmp .. "/w", tmp .. "/c" },
      { stdin = "stream", stdout = "stream", timeout_ns = LONG }))
    local line, unread = Stream.lines(assert(child.stdout_stream)):next()
    assert(line ~= nil, tostring(unread))
    child_tree = ninep_client.new(Net.unix(tostring(line)), child.pid)
    -- The child reads `echo` of this program, which reads `body` of the child.
    assert(read_whole(child_tree!, "/echo") == "child(parent(of the child))")
    assert(assert(child.stdin_stream):close())
    assert(assert(child:wait()).ok)
  end)
end

--- Another client of 9P2000.L gets Linux's errnos, and an end that sends no 9P loses its connection alone.
local function test_a_client_of_the_plain_protocol(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local conn <close> = assert(Net.connect(address))
    local frames = ninep.frames()
    local function ask(frame: string): ninep.Message
      assert(conn:write(frame))
      while true do
        local message = frames:next(ninep.MSIZE)
        assert(message ~= nil)
        if message ~= false then return message end
        local data, why = conn:read()
        assert(data ~= nil, tostring(why))
        assert(data ~= false, "the server ended the connection")
        frames:feed(data)
      end
    end
    local function is_refused(reply: ninep.Message, errno: integer)
      assert(reply.type == ninep.Rlerror and reply:int(1) == errno, ("%d %d"):format(reply.type, reply:int(1)))
    end
    is_refused(ask(ninep.encode(ninep.Tclunk, 1, { 1 })), 71)
    assert(ask(ninep.encode(ninep.Tversion, ninep.NOTAG, { 8192, "9P1999" })):str(2) == "unknown")
    local version = ask(ninep.encode(ninep.Tversion, ninep.NOTAG, { 8192, "9P2000.L" }))
    assert(version:int(1) == 8192 and version:str(2) == "9P2000.L")
    -- The attach name says which part of the tree is the root.
    is_refused(ask(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "me", "/none", 0 })), 2)
    assert(ask(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "me", "/body", 0 })).type == ninep.Rattach)
    -- The root is its own parent, so the walk comes no further than the first name.
    assert(#ask(ninep.walk(1, 1, 5, { "..", "event" })).qids == 1)
    assert(ask(ninep.encode(ninep.Tlopen, 1, { 1, 0 })).type == ninep.Rlopen)
    assert(ask(ninep.encode(ninep.Tread, 1, { 1, 1, 100 })):str(1) == "ello\n")
    is_refused(ask(ninep.encode(ninep.Tread, 1, { 1, -1, 100 })), 22)
    is_refused(ask(ninep.encode(ninep.Twrite, 1, { 1, 0, "x" })), 9)
    is_refused(ask(ninep.encode(ninep.Tread, 1, { 7, 0, 100 })), 9)
    -- A file is not opened by who asks for a directory. This is how Linux does.
    assert(#ask(ninep.walk(1, 1, 6, {})).qids == 0)
    is_refused(ask(ninep.encode(ninep.Tlopen, 1, { 6, ninep.O_DIRECTORY })), 20)
    -- A name is made in a directory, and only by a server that lets it. One that would lead out of it is none.
    is_refused(ask(ninep.encode(ninep.Tmkdir, 1, { 1, "d", 0, 0 })), 20)
    is_refused(ask(ninep.encode(ninep.Tmkdir, 1, { 1, "..", 0, 0 })), 22)
    is_refused(ask(ninep.encode(ninep.Trenameat, 1, { 1, "a", 7, "b" })), 9)
    -- A Tlink on a fid that is there.
    is_refused(ask(string.pack("<I4BI2I4I4s2", 7 + 8 + 3, 70, 1, 1, 1, "d")), 95)
    assert(ask(ninep.encode(ninep.Tflush, 2, { 1 })).type == ninep.Rflush)
    assert(ask(ninep.encode(ninep.Tclunk, 1, { 1 })).type == ninep.Rclunk)
    -- Linux truncates a file with its times.
    assert(ask(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "me", "/body", 0 })).type == ninep.Rattach)
    is_refused(ask(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "me", "/body", 0 })), 9)
    assert(ask(ninep.encode(ninep.Tlopen, 1, { 1, ninep.O_WRONLY })).type == ninep.Rlopen)
    assert(ask(ninep.encode(ninep.Tsetattr, 1, { 1, 0x68, 0, 0, 0, 2, 0, 0, 0, 0 })).type == ninep.Rsetattr)
    is_refused(ask(ninep.encode(ninep.Tsetattr, 1, { 1, 0x8, 0, 0, 0, -2, 0, 0, 0, 0 })), 22)
    assert(ask(ninep.encode(ninep.Tclunk, 1, { 1 })).type == ninep.Rclunk)
    assert(held.body == "he")
    local other <close> = assert(Net.connect(address))
    assert(other:write("GET / HTTP/1.1\r\n\r\n"))
    assert(other:read() == false)
    assert(ask(ninep.encode(ninep.Tattach, 1, { 1, ninep.NOFID, "me", "", 0 })).type == ninep.Rattach)
    -- A client can ask for a name without a look first.
    is_refused(ask(ninep.encode(ninep.Tmkdir, 1, { 1, "body", 0, 0 })), 17)
    -- What only a disk does.
    is_refused(ask(ninep.encode(ninep.Tlcreate, 1, { 1, "new", 1, 0, 0 })), 95)
    is_refused(ask(ninep.encode(ninep.Tsymlink, 1, { 1, "new", "body", 0 })), 95)
    is_refused(ask(ninep.encode(ninep.Treadlink, 1, { 1 })), 22)
    is_refused(ask(ninep.encode(ninep.Tsetattr, 1, { 1, ninep.SET_MODE, 0, 0, 0, 0, 0, 0, 0, 0 })), 95)
  end)
end

--- Sends requests up to the open of the file `name` as the fid 1 with `flags`, and waits for the last reply.
local function open_by(conn: Net.Conn, name: string, flags: integer)
  assert(conn:write(ninep.encode(ninep.Tversion, ninep.NOTAG, { 8192, ninep.VERSION }) ..
      ninep.encode(ninep.Tattach, 1, { 0, ninep.NOFID, "", "", 0 }) .. ninep.walk(1, 0, 1, { name }) ..
      ninep.encode(ninep.Tlopen, 1, { 1, flags })))
  local frames = ninep.frames()
  while true do
    local message = frames:next(ninep.MSIZE)
    assert(message ~= nil)
    if message == false then
      local data, why = conn:read()
      assert(data ~= nil and data ~= false, tostring(why))
      frames:feed(data)
    elseif message.type == ninep.Rlopen then
      return
    end
  end
end

--- Waits until the other end closes `conn`, without a byte.
local function is_closed(conn: Net.Conn)
  assert(conn:read() == false)
end

--- The listener of a network in this program, as a tailnet has: each connection has files of its own, which know the peer,
--- and all end with the server.
local function test_each_connection_of_a_tunnel_has_its_files()
  local stacks = NetstackFixture.pair()
  local said: mut {string} = {}
  Poll.run(function()
    local a = Poll.spawn(function() stacks.a:run() end)
    local b = Poll.spawn(function() stacks.b:run() end)
    local calls = 0
    local files = Directory.serve_connections(assert(stacks.b:listen(564)), function(conn: Net.Conn): Directory.At?
      calls = calls + 1
      if calls == 2 then return nil end
      if calls == 3 then error("no such luck", 0) end
      local host = assert(conn:peer()).host!
      return function(path: string): Directory.File?
        return if path == "" then { names = function(): {string} return { host } end }
          elseif path == host then { read = function(): string return host end }
          else nil end
      end
    end, { on_error = function(trouble: string) said[#said + 1] = trouble end })
    local function dial(): Net.Conn
      return assert(stacks.a:dial("100.64.0.2", 564, { timeout_ns = LONG }))
    end
    local first <close> = dial()
    open_by(first, "100.64.0.1", 0)
    for _ = 1, 2 do
      local none <close> = dial()
      is_closed(none)
    end
    assert(#said == 1 and said[1] == "no such luck", table.concat(said, "\n"))
    assert(not first:gone())
    files:close()
    is_closed(first)
    local late, _ = stacks.a:dial("100.64.0.2", 564, { timeout_ns = LONG })
    assert(late == nil)
    a:cancel()
    b:cancel()
  end)
end

--- A connection over a limit is closed, and its place is free once another ends. One without files takes no place.
local function test_connections_have_limits()
  local stacks = NetstackFixture.pair()
  local limited: {Directory.ConnectionOptions} = { { connections = 1 }, { connections_each = 1 } }
  Poll.run(function()
    local a = Poll.spawn(function() stacks.a:run() end)
    local b = Poll.spawn(function() stacks.b:run() end)
    for port, limits in ipairs(limited) do
      local said, calls = 0, 0
      local files <close> = Directory.serve_connections(assert(stacks.b:listen(port)), function(_: Net.Conn): Directory.At?
        calls = calls + 1
        if calls == 1 then return nil end
        return function(_: string): Directory.File?
          return { read = function(): string return "" end }
        end
      end, { ...limits, on_error = function(_: string) said = said + 1 end })
      local function dial(host: string): Net.Conn
        return assert(stacks.a:dial(host, port, { timeout_ns = LONG }))
      end
      local none <close> = dial("100.64.0.2")
      is_closed(none)
      local first = dial("100.64.0.2")
      open_by(first, "a", 0)
      local second <close> = dial("100.64.0.2")
      is_closed(second)
      assert(said == 1)
      -- The same client has another address over IPv6.
      local other <close> = dial("fd7a:115c:a1e0::2")
      if limits.connections == nil then
        open_by(other, "a", 0)
      else
        is_closed(other)
      end
      assert(first:close())
      assert(Clock.sleep(Clock.ms(50)))
      local third <close> = dial("100.64.0.2")
      open_by(third, "a", 0)
      files:close()
    end
    a:cancel()
    b:cancel()
  end)
end

--- A client that closes a file and is gone at once, with no wait for the reply, still has written it.
local function test_a_file_closed_as_the_connection_ends_is_written()
  Poll.run(function()
    local wrote: mut {string} = {}
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _served <close> = Directory.serve_connections(listener, function(_: Net.Conn): Directory.At?
      return function(path: string): Directory.File?
        if path == "" then return { names = function(): {string} return { "note" } end } end
        return { write = function(data: string): true
          wrote[#wrote + 1] = data
          return true
        end }
      end
    end)
    for i = 1, 20 do
      local conn = assert(Net.connect(listener.address, { timeout_ns = LONG }))
      open_by(conn, "note", ninep.O_WRONLY)
      assert(conn:write(ninep.encode(ninep.Twrite, 1, { 1, 0, "hello" })))
      assert(conn:read() ~= false)
      assert(conn:write(ninep.encode(ninep.Tclunk, 1, { 1 })))
      assert(conn:close())
      while #wrote < i do
        assert(Clock.sleep(Clock.ms(1)))
      end
      assert(wrote[i] == "hello")
    end
  end)
end

--- Each attach has the files of its user, also where a connection has more than one.
local function test_each_attach_has_the_files_of_its_user()
  Poll.run(function()
    local moved: mut {string} = {}
    local server <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), function(path: string, user: string): Directory.File?
      if path == "" then
        return {
          names = function(): {string} return { user } end,
          move = function(from: string, name: string): true
            moved[#moved + 1] = from .. " " .. name
            return true
          end,
        }
      end
      return if path == user then { read = function(): string return "for " .. user end } else nil end
    end))
    local conn <close> = assert(Net.connect(server.server!.listener.address))
    local frames = ninep.frames()
    local function ask(frame: string): ninep.Message
      assert(conn:write(frame))
      while true do
        local message = frames:next(ninep.MSIZE)
        assert(message ~= nil)
        if message ~= false then return message end
        local data = conn:read()
        frames:feed(assert(if data is string then data else nil end))
      end
    end
    local _ = ask(ninep.encode(ninep.Tversion, ninep.NOTAG, { ninep.MSIZE, ninep.VERSION }))
    local fids: {string: integer} = { ann = 1, bob = 2 }
    for user, fid in pairs(fids) do
      assert(ask(ninep.encode(ninep.Tattach, 1, { fid, ninep.NOFID, user, "", 0 })).type == ninep.Rattach)
    end
    assert(ask(ninep.walk(1, 1, 3, { "bob" })).type == ninep.Rlerror)
    assert(ask(ninep.walk(1, 1, 3, { "ann" })).type == ninep.Rwalk)
    assert(ask(ninep.encode(ninep.Tlopen, 1, { 3, 0 })).type == ninep.Rlopen)
    assert(ask(ninep.encode(ninep.Tread, 1, { 3, 0, 100 })):str(1) == "for ann")
    -- No file goes from one user to the other.
    assert(ask(ninep.encode(ninep.Trenameat, 1, { 1, "ann", 2, "taken" })).type == ninep.Rlerror)
    assert(ask(ninep.encode(ninep.Trenameat, 1, { 1, "ann", 1, "kept" })).type == ninep.Rrenameat)
    assert(table.concat(moved, ",") == "ann kept", table.concat(moved, ","))
  end)
end

local function test_a_question_that_was_not_sent_differs_from_one_without_an_answer()
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local address = listener.address
    local _ = Poll.spawn(function()
      -- It answers the version and the attach, and ends at the question.
      local conn <close> = assert(listener:accept())
      local frames = ninep.frames()
      for step = 1, 2 do
        local message = frames:next(ninep.MSIZE)
        while message == false do
          local data = conn:read()
          assert(data ~= nil and data ~= false)
          frames:feed(data)
          message = frames:next(ninep.MSIZE)
        end
        assert(message ~= nil)
        local version = ninep.encode(ninep.Rversion, message.tag, { 8192, ninep.VERSION })
        assert(conn:write(if step == 1 then version else ninep.encode(ninep.Rattach, message.tag, { ninep.QTDIR, 0, 1 }) end))
      end
      assert(conn:read() ~= nil)
      assert(listener:close())
    end)
    -- No process has this number, which macOS asks for.
    local tree = ninep_client.new(address, 99999999)
    local none, _, errno = tree:look("/body")
    assert(none == nil and errno == sys.ECONNRESET, tostring(errno))
    local still, why, refused = tree:look("/body")
    assert(still == nil and refused == sys.ECONNREFUSED and why == "the program that serves these files has ended", tostring(refused))
  end)
end

--- Whichever call is the first after a server was started again, it gets the new server's answer. One that could change
--- something is sent once.
local function test_a_server_that_starts_again_is_not_seen_by_a_read()
  local READS <const>: FileTree.How = { reads = true, writes = false, appends = false, empties = false }
  local opens: mut {string} = {}
  Poll.run(function()
    local function start(address: Net.Address, body: string): Directory.Served
      return assert(Directory.listen(address, function(path: string): Directory.File?
        if path == "" then return { names = function(): {string} return { "body", "log" } end } end
        if path == "body" then return { read = function(): string return body end } end
        if path ~= "log" then return nil end
        return {
          open = function(how: Directory.How): Directory.Open
            opens[#opens + 1] = body .. (if how.writes then " write" else " read" end)
            return {
              read = function(_: integer, _: integer): string return "" end,
              write = function(_: string): true return true end,
              close = function(_: boolean): true return true end,
            }
          end,
        }
      end))
    end
    local server = start(Net.tcp("127.0.0.1", 0), "0")
    local address = server.server!.listener.address
    -- Each has a connection of its own, whose first question after the start is this call.
    local calls: {function(FileTree.Tree, string)} = {
      function(tree: FileTree.Tree, _: string) assert(assert(tree:list("/"))["body"] == "file") end,
      function(tree: FileTree.Tree, _: string) assert(assert(tree:look("/body")).kind == "file") end,
      function(tree: FileTree.Tree, body: string) assert(read_whole(tree, "/body") == body) end,
      function(tree: FileTree.Tree, _: string)
        assert(assert(tree:open("/log", READS)):close(true))
      end,
      -- Several tasks find the dead connection at once.
      function(tree: FileTree.Tree, _: string)
        local tasks: mut {Poll.Task} = {}
        for i = 1, 4 do
          tasks[i] = Poll.spawn(function() assert(tree:list("/")) end)
        end
        for _, task in ipairs(tasks) do
          assert(task:join())
        end
      end,
    }
    local trees: mut {FileTree.Tree} = {}
    for i = 1, #calls + 1 do
      -- No process has this number, which macOS asks for.
      trees[i] = ninep_client.new(address, 99999999)
      assert(trees[i]!:list("/"))
    end
    for _, body in ipairs({ "1", "2" }) do
      server:close()
      server = start(address, body)
      for i, call in ipairs(calls) do
        call(trees[i]!, body)
      end
      local writer = trees[#trees]!
      local writes: FileTree.How = { reads = false, writes = true, appends = false, empties = false }
      local none, _, errno = writer:open("/log", writes)
      assert(none == nil and errno == sys.ECONNRESET, tostring(errno))
      assert(assert(writer:open("/log", writes)):close(true))
    end
    server:close()
    -- With no server there, it is still an error.
    local none, _, errno = trees[1]!:list("/")
    assert(none == nil and errno == sys.ECONNREFUSED, tostring(errno))
  end)
  assert(table.concat(opens, ",") == "1 read,1 write,2 read,2 write", table.concat(opens, ","))
end

local function test_a_write_far_out_is_refused(tmp: string)
  served(tmp, function(address: Net.Address, _: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local open = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = false }))
    local resized, _, _ = open:resize(1 << 50)
    assert(not resized)
    assert(open:write(1 << 50, "x"))
    local done, why = open:sync()
    assert(not done and why == "File too large", tostring(why))
    -- The program that serves the file takes no part of it after that, and the close says so.
    assert(open:write(6, "more"))
    local closed, close_why = open:close(true)
    assert(not closed and close_why == "File too large", tostring(close_why))
    assert(read_whole(tree, "/body") == "hello\n")
  end)
end

local function test_a_directory_of_many_names_is_listed_whole(tmp: string)
  local names: mut {string} = {}
  for i = 1, 3000 do
    names[#names + 1] = ("name-%d-"):format(i) .. ("n"):rep(200)
  end
  Poll.run(function()
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return names end } end
      return { read = function(): string return ("x"):rep(3000000) end }
    end))
    local tree = ninep_client.new(directory.server!.listener.address, sys.getpid())
    local listed = assert(tree:list("/"))
    local count = 0
    for _ in pairs(listed) do
      count = count + 1
    end
    assert(count == 3000, tostring(count))
    -- A file of more than one message, at its first read and at the next.
    assert(#read_whole(tree, "/" .. names[1]!) == 3000000)
    assert(#read_whole(tree, "/" .. names[1]!) == 3000000)
    assert(#assert(Fs.list(tmp .. "/w")) == 3000)
  end)
end

--- A function that waits is cancelled once nobody can have its answer: after a flush, and as the directory closes.
local function test_a_slow_function_is_cancelled(tmp: string)
  local seen: Held? = nil
  served(tmp, function(address: Net.Address, held: Held)
    seen = held
    held.wait = LONG
    local tree = ninep_client.new(address, sys.getpid())
    local reads = Poll.spawn(function()
      local _, _ = tree:open("/slow", { reads = true, writes = false, appends = false, empties = false })
    end)
    while held.slow == 0 do assert(Clock.sleep(Clock.ms(1))) end
    reads:cancel()
    while held.slow > 0 do assert(Clock.sleep(Clock.ms(1))) end
    assert(read_whole(tree, "/body") == "hello\n")
    local _ = Poll.spawn(function()
      local _, _ = tree:open("/slow", { reads = true, writes = false, appends = false, empties = false })
    end)
    while held.slow == 0 do assert(Clock.sleep(Clock.ms(1))) end
  end)
  assert(seen!.slow == 0)
end

--- In the program that serves the files, a close ends a read that waits, too.
local function test_a_close_ends_a_read_of_the_program_itself(tmp: string)
  served(tmp, function(_: Net.Address, held: Held)
    local fd = assert(sys.open(tmp .. "/w/event", sys.O_RDONLY))
    local ended = false
    local task = Poll.spawn(function()
      local _, _ = sys.read(fd, 10)
      ended = true
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(sys.close(fd))
    assert(task:join())
    assert(ended and held.open == 0)
    -- The end of the directory ends this one.
    local other = assert(sys.open(tmp .. "/w/event", sys.O_RDONLY))
    local _ = Poll.spawn(function() local _, _ = sys.read(other, 10) end)
    assert(Clock.sleep(Clock.ms(5)))
  end)
end

--- A cancel leaves a file as it was or as it was to be, and never empty between them.
local function test_a_replaced_file_is_never_left_empty(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local files = served_files.new(ninep_client.new(address, sys.getpid()), address, sys.getpid())
    for turns = 0, 12 do
      held.body = "precious"
      local _, _ = files:unlink("/draft")
      local id = assert(files:open_new("/draft", { reads = false, writes = true, appends = false, empties = false }, 0x1a4, true))
      assert(files:count(id, 1))
      assert(files:write(id, 0, "new"))
      assert(files:count(id, -1))
      local task = Poll.spawn(function() local _, _ = files:rename("/draft", "/body", false) end)
      for _ = 1, turns do
        assert(Clock.sleep(0))
      end
      task:cancel()
      local _, _ = task:join()
      assert(held.body == "precious" or held.body == "new", ("after %d turns: %q"):format(turns, held.body))
    end
  end)
end

--- A task that is killed while it sends breaks the connection, and the next call makes another. One that cannot wait for
--- its turn to send is told so.
local function test_a_message_that_is_cut_short_holds_up_nobody(tmp: string)
  served(tmp, function(address: Net.Address, _: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local open = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = false }))
    local writes = Poll.spawn(function() local _, _ = open:write(0, ("x"):rep(1 << 23)) end)
    assert(Clock.sleep(0))
    local refusal: string? = nil
    coroutine.wrap(function()
      local _, why = tree:look("/body")
      refusal = tostring(why)
    end)()
    assert(refusal!:find("while a task sends to it", 1, true) ~= nil, tostring(refusal))
    writes:kill()
    assert(read_whole(tree, "/body") == "hello\n")
  end)
end

local function test_what_a_file_cannot_give_is_refused_alone(tmp: string)
  local kind = "file"
  Poll.run(function()
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { ("n"):rep(70000), "a/b", "", "big" } end }
      elseif path == "big" then
        return {
          open = function(_: Directory.How): Directory.Open
            return { read = function(_: integer, _: integer): string return ("x"):rep(2000000) end }
          end,
        }
      elseif path == "lost" then
        return { read = function(): nil, Failure
          return nil, Failure.system(sys.ECONNRESET, "backend")
        end }
      elseif path == "turns" then
        if kind == "stream" then
          return {
            open = function(_: Directory.How): Directory.Open
              local count = 0
              return {
                read = function(_: integer, _: integer): string
                  assert(Clock.sleep(Clock.ms(5)))
                  count = count + 1
                  return "event " .. tostring(count)
                end,
              }
            end,
          }
        end
        if kind == "dir" then return { names = function(): {string} return {} end } end
        return { read = function(): string return "text" end }
      elseif path == "raises/below" then
        error("a fault of the server")
      elseif path == "raises" then
        return { names = function(): {string} return {} end }
      end
      return nil
    end))
    local tree = ninep_client.new(directory.server!.listener.address, sys.getpid())
    local names = assert(tree:list("/"))
    assert(names["big"] == "file" and next(names, "big") == nil and next(names) == "big")
    local reads: FileTree.How = { reads = true, writes = false, appends = false, empties = false }
    local big = assert(tree:open("/big", reads))
    local none, why = big:read(0, 65536)
    assert(none == nil and why == "the program that serves the file gave 2000000 bytes to a read of 65536", tostring(why))
    local _, lost, errno = tree:open("/lost", reads)
    assert(errno == sys.ECONNRESET, tostring(lost))
    local _, below = tree:look("/raises/below/this")
    assert(tostring(below):find("a fault of the server", 1, true) ~= nil, tostring(below))
    -- A path that was read as a file, and is a directory now.
    assert(read_whole(tree, "/turns") == "text")
    kind = "dir"
    assert(assert(tree:open("/turns", reads)).is_dir)
    kind = "file"
    assert(read_whole(tree, "/turns") == "text")
    -- And one that gives events.
    kind = "stream"
    local stream = assert(tree:open("/turns", reads))
    assert(stream:read(0, 9) == "event 1")
    assert(stream:read(0, 9) == "event 2")
    assert(stream:close(true))
    assert(big:close(true))
  end)
end

--- What a killed task has open is closed, though it may not wait: at once, or once another task has sent its message.
local function test_a_killed_task_closes_its_files(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local tree = ninep_client.new(address, sys.getpid())
    local body = assert(tree:open("/body", { reads = false, writes = true, appends = false, empties = false }))
    for _, sends in ipairs({ false, true }) do
      local holds = Poll.spawn(function()
        local open = assert(tree:open("/event", { reads = true, writes = false, appends = false, empties = false }))
        local _ <close> = Defer.new(function() local _, _ = open:close(true) end)
        local _, _ = Clock.sleep(LONG)
      end)
      while held.open == 0 do
        assert(Clock.sleep(Clock.ms(1)))
      end
      local writes = Poll.spawn(function()
        if sends then
          assert(body:write(0, ("x"):rep(1 << 20)))
          assert(body:sync())
        end
      end)
      assert(Clock.sleep(0))
      holds:kill()
      assert(writes:join())
      while held.open > 0 do
        assert(Clock.sleep(Clock.ms(1)))
      end
    end
    -- The turn to send goes from one to the next as others are killed.
    local tasks: mut {Poll.Task} = {}
    for i = 1, 40 do
      tasks[#tasks + 1] = Poll.spawn(function()
        if i % 2 == 0 then
          assert(body:write(0, ("x"):rep(200000)))
          assert(body:sync())
        else
          local open = assert(tree:open("/event", { reads = true, writes = false, appends = false, empties = false }))
          local _ <close> = Defer.new(function() local _, _ = open:close(true) end)
          local _, _ = open:read(0, 10)
        end
      end)
    end
    for i = 1, 40, 2 do
      assert(Clock.sleep(0))
      tasks[i]!:kill()
    end
    for i = 2, 40, 2 do
      assert(tasks[i]!:join())
    end
    assert(body:close(true))
    while held.open > 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    -- None of the reads that were killed is left to take this.
    local open = assert(tree:open("/event", { reads = true, writes = false, appends = false, empties = false }))
    assert(held.events:send("one"))
    assert(open:read(0, 10) == "one")
    assert(open:close(true))
  end)
end

--- In the program that serves the file: an event goes to who reads it, whatever ended the read before.
local function test_no_event_is_lost_with_its_reader(tmp: string)
  served(tmp, function(_: Net.Address, held: Held)
    local fd = assert(sys.open(tmp .. "/w/event", sys.O_RDONLY))
    local waits = Poll.spawn(function() local _, _ = sys.read(fd, 10) end)
    assert(Clock.sleep(Clock.ms(2)))
    waits:kill()
    assert(held.events:send("one"))
    assert(sys.read(fd, 10) == "one")
    assert(held.events:send("two"))
    local got = ""
    -- A coroutine that a task made reads as well, where there is nothing to wait for.
    coroutine.wrap(function() got = assert(sys.read(fd, 10)) end)()
    assert(got == "two")
    assert(sys.close(fd))
  end)
end

--- A cancelled task writes what it wrote, in the program that serves the file too.
local function test_a_cancelled_task_writes_what_it_wrote(tmp: string)
  Poll.run(function()
    local body = "old"
    local directory <close> = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return {} end } end
      return {
        write = function(data: string): (true) | (nil, Failure)
          local slept, why = Clock.sleep(Clock.ms(5))
          if slept == nil then return nil, why end
          body = data
          return true
        end,
      }
    end))
    assert(not directory.closed)
    local task = Poll.spawn(function()
      local file <close> = assert(Fs.open_write(tmp .. "/w/body"))
      assert(file:write("new"))
      local _, _ = Clock.sleep(LONG)
    end)
    assert(Clock.sleep(Clock.ms(5)))
    task:cancel()
    local _, _ = task:join()
    assert(body == "new", body)
  end)
end

local function test_a_read_can_close_its_directory(tmp: string)
  Poll.run(function()
    local directory: Directory.Served? = nil
    directory = assert(Directory.serve(tmp .. "/w", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return {} end } end
      return {
        open = function(_: Directory.How): Directory.Open
          return {
            read = function(_: integer, _: integer): string
              directory!:close()
              return "bye"
            end,
          }
        end,
      }
    end))
    local _, _ = Fs.read(tmp .. "/w/quit")
    assert(directory!.closed and Fs.stat(tmp .. "/w") == nil)
  end)
end

--- A client that reads no replies has its requests wait, and does not fill the memory with what nobody reads.
local function test_requests_wait_while_their_replies_are_not_read()
  Poll.run(function()
    local made, closed = 0, 0
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _served <close> = Directory.serve_connections(listener, function(_: Net.Conn): Directory.At?
      return function(path: string): Directory.File?
        if path == "" then return { names = function(): {string} return { "much" } end } end
        return { open = function(_: Directory.How): Directory.Open
          return {
            read = function(_: integer, count: integer): string
              made = made + 1
              return ("x"):rep(count)
            end,
            close = function(_: boolean): true
              closed = closed + 1
              return true
            end,
          }
        end }
      end
    end)
    local reads <const> = 8000
    local asks: mut {string} = {}
    for i = 1, reads do
      local ask = ninep.encode(ninep.Tread, 2 + i, { 1, 0, 8000 })
      asks[#asks + 1] = ask
    end
    local function settled(): integer
      local before = -1
      while made == 0 or made ~= before do
        before = made
        assert(Clock.sleep(Clock.ms(100)))
      end
      return made
    end

    local conn = assert(Net.connect(listener.address, { timeout_ns = LONG }))
    open_by(conn, "much", 0)
    local writes = Poll.spawn(function() assert(conn:write(table.concat(asks))) end)
    -- 4 MiB wait in the server, and the system holds some more.
    local first = settled()
    assert(first < reads // 2 + 1500, tostring(first))
    local frames, got = ninep.frames(), 0
    while got < reads do
      local message = frames:next(ninep.MSIZE)
      assert(message ~= nil)
      if message == false then
        local data, why = conn:read()
        assert(data ~= nil and data ~= false, tostring(why))
        frames:feed(data)
      else
        assert(message.type == ninep.Rread)
        got = got + 1
      end
    end
    assert(writes:join())
    assert(made == reads)
    assert(conn:close())

    -- One that goes away without reading them is let go of.
    made = 0
    local gone = assert(Net.connect(listener.address, { timeout_ns = LONG }))
    open_by(gone, "much", 0)
    local cut = Poll.spawn(function() local _, _ = gone:write(table.concat(asks)) end)
    settled()
    cut:cancel()
    assert(gone:close())
    while closed < 2 do
      assert(Clock.sleep(Clock.ms(1)))
    end

  end)
end

--- A program whose read was given up as the answer came asks again at the same offset, and has the same bytes, also where it asks
--- for fewer.
local function test_bytes_that_did_not_reach_a_reader_come_again(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local conn <close> = assert(Net.connect(address, { timeout_ns = LONG }))
    open_by(conn, "event", 0)
    local frames = ninep.frames()
    local function ask(at: integer, count: integer)
      assert(conn:write(ninep.encode(ninep.Tread, 1, { 1, at, count })))
    end
    local function answer(): string
      while true do
        local message = frames:next(ninep.MSIZE)
        assert(message ~= nil)
        if message ~= false then return message:str(1) end
        local data, why = conn:read()
        assert(data ~= nil and data ~= false, tostring(why))
        frames:feed(data)
      end
    end
    local function read(at: integer, count: integer): string
      ask(at, count)
      return answer()
    end
    for _, event in ipairs({ "one two", "three", "four" }) do
      assert(held.events:send(event))
    end
    assert(read(0, 100) == "one two")
    assert(read(0, 3) == "one")
    assert(read(3, 2) == " t")
    assert(read(5, 100) == "wo")
    assert(read(7, 100) == "three")
    assert(read(7, 100) == "three")
    -- Offsets can also count what the program wrote, or only the reads.
    assert(read(50, 100) == "four")
    -- Two that wait at one offset are two reads, and each has other bytes.
    ask(54, 3)
    ask(54, 3)
    assert(Clock.sleep(Clock.ms(2)))
    assert(held.events:send("fivesix"))
    assert(answer() == "fiv")
    assert(answer() == "esi")
  end)
end

--- A read that waits holds up no other read of the same open file, and what a client wrote whole is kept if it goes away with
--- replies that it did not read.
local function test_a_file_beside_replies_that_are_not_read()
  Poll.run(function()
    local said: string? = nil
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _served <close> = Directory.serve_connections(listener, function(_: Net.Conn): Directory.At?
      return function(path: string): Directory.File?
        if path == "" then return { names = function(): {string} return { "much", "text" } end } end
        if path == "text" then
          return { write = function(data: string): true
            said = data
            return true
          end }
        end
        return { open = function(_: Directory.How): Directory.Open
          return { read = function(at: integer, count: integer): (string) | (nil, Failure)
            if at == 0 then
              local _, why = Clock.sleep(LONG)
              if why ~= nil then return nil, why end
            end
            return ("x"):rep(count)
          end }
        end }
      end
    end)
    local conn = assert(Net.connect(listener.address, { timeout_ns = LONG }))
    open_by(conn, "much", 0)
    assert(conn:write(ninep.encode(ninep.Tread, 3, { 1, 0, 10 }) .. ninep.encode(ninep.Tread, 4, { 1, 50, 5 })))
    local frames = ninep.frames()
    local message = frames:next(ninep.MSIZE)
    while message == false do
      local data, why = conn:read()
      assert(data ~= nil and data ~= false, tostring(why))
      frames:feed(data)
      message = frames:next(ninep.MSIZE)
    end
    assert(message ~= nil and message.tag == 4 and message:str(1) == "xxxxx")

    local asks: mut {string} = {}
    for i = 1, 2000 do
      local ask = ninep.encode(ninep.Tread, 10 + i, { 1, 50, 8000 })
      asks[#asks + 1] = ask
    end
    assert(conn:write(ninep.walk(5, 0, 2, { "text" }) .. ninep.encode(ninep.Tlopen, 6, { 2, ninep.O_WRONLY | ninep.O_TRUNC }) .. table.concat(asks) ..
        ninep.encode(ninep.Twrite, 7, { 2, 0, "whole" }) .. ninep.encode(ninep.Tclunk, 8, { 2 })))
    assert(Clock.sleep(Clock.ms(100)))
    assert(conn:close())
    for _ = 1, 400 do
      if said ~= nil then break end
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(said == "whole", tostring(said))
  end)
end

--- No event is lost, and none comes twice, where reads are given up as the events come and the next read is sent at once.
local function test_reads_that_are_given_up_lose_nothing(tmp: string)
  served(tmp, function(address: Net.Address, held: Held)
    local conn <close> = assert(Net.connect(address, { timeout_ns = LONG }))
    open_by(conn, "event", 0)
    local events <const> = 400
    local sends = Poll.spawn(function()
      for i = 1, events do
        assert(held.events:send(("%04d"):format(i)))
        if i % 3 == 0 then assert(Clock.sleep(1000 * (i % 7))) end
      end
    end)
    local frames = ninep.frames()
    local got, tag = "", 10
    while #got < 4 * events do
      tag = tag + 2
      assert(conn:write(ninep.encode(ninep.Tread, tag, { 1, #got, 4 })))
      -- Each second one is given up, with its reply perhaps on its way, and the next goes at once.
      local gives_up = tag % 4 == 0
      if gives_up then assert(conn:write(ninep.encode(ninep.Tflush, tag + 1, { tag }))) end
      while not gives_up do
        local message = frames:next(ninep.MSIZE)
        assert(message ~= nil)
        if message == false then
          local data, why = conn:read()
          assert(data ~= nil and data ~= false, tostring(why))
          frames:feed(data)
        elseif message.tag == tag then
          assert(message.type == ninep.Rread)
          got = got .. message:str(1)
          break
        end
      end
    end
    assert(sends:join())
    for i = 1, events do
      assert(got:sub(4 * i - 3, 4 * i) == ("%04d"):format(i), ("%d: %s"):format(i, got:sub(4 * i - 3, 4 * i)))
    end
  end)
end
