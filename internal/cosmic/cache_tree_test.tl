--- The cache of a mounted disk ([`./internal/cosmic/cache_tree.tl`]). cosmic/volume_fuzz_test.tl holds each call through one
--- to those of a real directory.

local cache_tree = require("internal.cosmic.cache_tree")
local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local type FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")

Test.policy{ loopback = { "127.0.0.1" } }

local READS <const>: FileTree.How = { reads = true, writes = false, appends = false, empties = false }

--- The number of EOPNOTSUPP in a message, which is Linux's.
local EOPNOTSUPP <const> = 95

--- What goes to the server through a cache.
local record Link
  --- Each message, by its number, but for the question for notices.
  mut sent: mut {integer}
  --- Whether the server tells of changes. If not, the question is refused here.
  tells: boolean
  mut passes?: Poll.Task
end

--- Passes one connection on to `address`, and notes what goes there.
local function noted(address: Net.Address, link: Link): Net.Address
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  link.passes = Poll.spawn(function()
    local near <close> = assert(listener:accept())
    assert(listener:close())
    local far <close> = assert(Net.connect(address))
    local _ = Poll.spawn(function()
      while true do
        local data = far:read()
        if data == nil or data == false or near:write(data) == nil then return end
      end
    end)
    local frames = ninep.frames()
    while true do
      local data = near:read()
      if data == nil or data == false then break end
      frames:feed(data)
      local message = frames:next(ninep.MSIZE)
      while message ~= nil and message ~= false do
        if message.type ~= ninep.Tnews then
          link.sent[#link.sent + 1] = message.type
        elseif not link.tells then
          assert(near:write(ninep.encode(ninep.Rlerror, message.tag, { EOPNOTSUPP })))
          data = ""
        end
        message = frames:next(ninep.MSIZE)
      end
      if data ~= "" and far:write(data) == nil then break end
    end
  end)
  return listener.address
end

--- Runs `does` with a cache of a served volume at `tmp/v`, and what it sends.
local function cached(tmp: string, does: function(cache: cache_tree.Cache, link: Link), deaf?: boolean)
  Poll.run(function()
    local volume <close> = assert(Volume.memory())
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.mkdirs(tmp .. "/v/d/deep"))
    assert(Fs.write(tmp .. "/v/d/one", "first"))
    assert(Fs.write(tmp .. "/v/d/two", "second"))
    assert(Fs.write(tmp .. "/v/d/deep/three", "third"))
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ <close> = assert(volume_server.serve(volume.files, listener))
    local link: Link = { sent = {}, tells = not (deaf == true), passes = nil }
    local cache = cache_tree.new(ninep_client.disk(noted(listener.address, link), 0))
    does(cache, link)
    cache:close()
    link.passes!:cancel()
  end)
end

--- Reads the file `path` whole, as a program does.
local function text(cache: cache_tree.Cache, path: string): string
  local open <const> = assert(cache:open(path, READS))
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

--- Waits until nothing was sent for some time.
local function rest(link: Link)
  local sent = -1
  while sent ~= #link.sent do
    sent = #link.sent
    assert(Clock.sleep(Clock.ms(30)))
  end
end

--- Waits until `is` holds.
local function soon(is: function(): boolean)
  for _ = 1, 1000 do
    if is() then return end
    assert(Clock.sleep(Clock.ms(5)))
  end
  error("it did not come", 2)
end

local function test_what_was_read_is_not_asked_for_again(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    assert(text(cache, "/d/one") == "first")
    assert(assert(cache:list("/d"))["two"] == "file")
    local absent, _, errno = cache:look("/d/none")
    assert(absent == nil and errno == sys.ENOENT)
    rest(link)
    link.sent = {}
    assert(text(cache, "/d/one") == "first")
    assert(assert(cache:look("/d/one")).size == 5)
    assert(assert(cache:list("/d"))["deep"] ~= nil)
    local still, _, still_errno = cache:look("/d/none")
    assert(still == nil and still_errno == sys.ENOENT)
    -- The list of a folder says what is not in it, and its files are looked at with it.
    local other, _, other_errno = cache:look("/d/other")
    assert(other == nil and other_errno == sys.ENOENT)
    assert(assert(cache:look("/d/two")).size == 6)
    assert(#link.sent == 0, table.concat(link.sent, " "))
  end)
end

local function test_files_are_read_ahead(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    for i = 1, 20 do
      assert(Fs.write(tmp .. "/v/d/f" .. tostring(i), tostring(i)))
    end
    -- The second look in the folder asks for all in it, and the next read for the bytes.
    for i = 1, 3 do
      assert(text(cache, "/d/f" .. tostring(i)) == tostring(i))
    end
    rest(link)
    link.sent = {}
    for i = 4, 20 do
      assert(text(cache, "/d/f" .. tostring(i)) == tostring(i))
    end
    assert(#link.sent == 0, table.concat(link.sent, " "))
  end)
end

--- A large folder on the way to a file, which changes all the time, costs a question for the one name in it, and not for all.
local function test_a_folder_on_the_way_is_not_asked_for(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    for i = 1, 200 do
      assert(Fs.write(tmp .. "/v/d/f" .. tostring(i), ""))
    end
    rest(link)
    link.sent = {}
    for i = 1, 5 do
      local folder = "/d/x" .. tostring(i)
      assert(Fs.mkdirs(tmp .. "/v" .. folder))
      assert(Fs.write(tmp .. "/v" .. folder .. "/g", "in it"))
      rest(link)
      assert(cache:look("/d"))
      assert(cache:look(folder))
      assert(text(cache, folder .. "/g") == "in it")
      rest(link)
    end
    assert(#link.sent < 150, tostring(#link.sent))
  end)
end

local function test_a_change_by_another_is_seen(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    assert(text(cache, "/d/one") == "first")
    assert(text(cache, "/d/deep/three") == "third")
    rest(link)
    assert(Fs.write(tmp .. "/v/d/one", "changed"))
    soon(function(): boolean return text(cache, "/d/one") == "changed" end)
    assert(Fs.append(tmp .. "/v/d/one", " again"))
    soon(function(): boolean return text(cache, "/d/one") == "changed again" end)
    assert(Fs.write(tmp .. "/v/d/new", "n"))
    soon(function(): boolean return cache:look("/d/new") ~= nil end)
    assert(assert(cache:list("/d"))["new"] == "file")
    assert(Fs.remove(tmp .. "/v/d/new"))
    soon(function(): boolean return cache:look("/d/new") == nil end)
    assert(assert(cache:list("/d"))["new"] == nil)
    -- All below a folder moves with it.
    assert(Fs.rename(tmp .. "/v/d", tmp .. "/v/e"))
    soon(function(): boolean return cache:look("/d/deep/three") == nil end)
    assert(text(cache, "/e/deep/three") == "third")
    -- What did not change is still here.
    rest(link)
    assert(Fs.write(tmp .. "/v/e/one", "x"))
    soon(function(): boolean return text(cache, "/e/one") == "x" end)
    rest(link)
    link.sent = {}
    assert(text(cache, "/e/deep/three") == "third")
    assert(#link.sent == 0, table.concat(link.sent, " "))
  end)
end

--- An open file follows what others write, as `tail -f` needs, and keeps its bytes once it is removed.
local function test_an_open_file_follows_changes(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, _: Link)
    assert(text(cache, "/d/one") == "first")
    local open = assert(cache:open("/d/one", READS))
    assert(assert(open:read(0, 100)) == "first" and assert(open:read(5, 100)) == "")
    assert(Fs.append(tmp .. "/v/d/one", " more"))
    soon(function(): boolean return assert(open:read(5, 100)) == " more" end)
    assert(assert(open:look()).size == 10)
    assert(Fs.remove(tmp .. "/v/d/one"))
    soon(function(): boolean return cache:look("/d/one") == nil end)
    assert(assert(open:read(0, 100)) == "first more")
    assert(open:close(true))
  end)
end

--- Of a long file, the pieces that were read are kept.
local function test_a_long_file_is_kept_in_pieces(tmp: string)
  for _, deaf in ipairs({ false, true }) do
    local at = tmp .. "/" .. tostring(deaf)
    assert(Fs.mkdirs(at))
    cached(at, function(cache: cache_tree.Cache, link: Link)
      local parts: mut {string} = {}
      for i = 1, 300000 do
        parts[i] = ("%08d"):format(i)
      end
      local long = table.concat(parts)
      assert(Fs.write(at .. "/v/d/long", long))
      soon(function(): boolean return cache:look("/d/long") ~= nil end)
      local function piece(from: integer, count: integer): string
        local open <const> = assert(cache:open("/d/long", READS))
        local got = assert(open:read(from, count))
        assert(open:close(true))
        return got
      end
      assert(piece(1000003, 20) == long:sub(1000004, 1000023))
      -- From the last piece but one to the end.
      assert(piece(#long - 200000, 300000) == long:sub(-200000))
      assert(piece(#long, 10) == "")
      rest(link)
      link.sent = {}
      assert(piece(1000003, 20) == long:sub(1000004, 1000023))
      assert(piece(#long - 200000, 300000) == long:sub(-200000))
      -- Each open asks for the beginning too.
      local reads = 0
      for _, kind in ipairs(link.sent) do
        if kind == ninep.Tread then reads = reads + 1 end
      end
      assert(reads <= 2, table.concat(link.sent, " "))
      assert(text(cache, "/d/long") == long)
      assert(Fs.append(at .. "/v/d/long", "more"))
      soon(function(): boolean return piece(#long - 2, 100) == long:sub(-2) .. "more" end)
      assert(text(cache, "/d/long") == long .. "more")
    end, deaf)
  end
end

--- A file that another program gives a new name stays the same one for who has it open.
local function test_an_open_file_follows_its_name(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, _: Link)
    assert(text(cache, "/d/one") == "first")
    local open = assert(cache:open("/d/one", READS))
    local folder = assert(cache:open("/d/deep", READS))
    assert(Fs.rename(tmp .. "/v/d/one", tmp .. "/v/d/other"))
    assert(Fs.write(tmp .. "/v/d/one", "not this"))
    assert(Fs.append(tmp .. "/v/d/other", " more"))
    assert(Fs.rename(tmp .. "/v/d/deep", tmp .. "/v/moved"))
    soon(function(): boolean return cache:look("/d/deep") == nil end)
    assert(assert(open:read(0, 100)) == "first more")
    assert(folder.where ~= nil)
    assert(assert(folder:where()) == "/moved")
    assert(open:close(true))
    assert(folder:close(true))
  end)
end

--- A long file that is open keeps its bytes as another takes its place, also those that were not read yet.
local function test_a_long_file_is_replaced_while_it_is_open(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    assert(Fs.write(tmp .. "/v/d/long", ("a"):rep(3 << 20)))
    soon(function(): boolean return cache:look("/d/long") ~= nil end)
    local open = assert(cache:open("/d/long", READS))
    rest(link)
    assert(Fs.write(tmp .. "/v/d/long", ("b"):rep(3 << 20)))
    soon(function(): boolean return text(cache, "/d/long"):sub(1, 1) == "b" end)
    assert(assert(open:read(2 << 20, 10)) == "aaaaaaaaaa")
    assert(open:close(true))
  end)
end

--- A write to a file that this program gave another name since the open is seen at the new one.
local function test_a_write_after_a_rename_is_seen_at_once(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    local open = assert(cache:open("/d/deep/three", { reads = false, writes = true, appends = false, empties = false }))
    assert(cache:rename("/d/deep", "/d/deeper"))
    assert(text(cache, "/d/deeper/three") == "third")
    rest(link)
    assert(open:write(0, "THIRD"))
    assert(text(cache, "/d/deeper/three") == "THIRD")
    assert(open:close(true))
  end)
end

--- A file that is closed while it is opened at the server too is not left open there.
local function test_a_close_during_a_rename_leaves_nothing_open(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    local opens: mut {FileTree.Open} = {}
    for _, path in ipairs({ "/d/one", "/d/two", "/d/deep/three" }) do
      assert(text(cache, path) ~= "")
      opens[#opens + 1] = assert(cache:open(path, READS))
    end
    rest(link)
    link.sent = {}
    local moves = Poll.spawn(function() assert(cache:rename("/d", "/e")) end)
    assert(Clock.sleep(0))
    for _, open in ipairs(opens) do
      assert(open:close(true))
    end
    assert(moves:join())
    -- A close goes with the next question.
    assert(cache:look("/none") == nil)
    assert(cache:list("/e"))
    rest(link)
    local left = 0
    for _, kind in ipairs(link.sent) do
      left = left + if kind == ninep.Tlopen then 1 elseif kind == ninep.Tclunk then -1 else 0 end
    end
    assert(left <= 0, table.concat(link.sent, " "))
    assert(next(cache.kept) == nil)
  end)
end

--- With more names than are kept, all are forgotten, also while the server tells of changes.
local function test_names_are_forgotten_if_there_are_too_many(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    assert(cache:list("/d"))
    rest(link)
    local node = cache:known("/d")
    assert(cache.hearing and node ~= nil and node.names ~= nil)
    cache.count = cache.count + 1000000
    assert(cache:look("/none") == nil)
    assert(cache.hearing and node.names == nil)
  end)
end

--- After a quiet time the server is asked if it is there. A refusal says that it is.
local function test_a_refused_check_ends_nothing(tmp: string)
  Poll.run(function()
    local volume <close> = assert(Volume.memory())
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.mkdirs(tmp .. "/v/part/a"))
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ <close> = assert(volume_server.serve(volume.files, listener))
    local cache = cache_tree.new(ninep_client.disk(listener.address, 0, "/part"))
    assert(cache:look("/a"))
    assert(Fs.remove_tree(tmp .. "/v/part"))
    soon(function(): boolean return cache:look("/a") == nil end)
    for _ = 1, 3 do
      cache.heard_at = 0
      local look, _, errno = cache:look("/a")
      assert(look == nil and errno == sys.ENOENT, tostring(errno))
    end
    cache:close()
  end)
end

--- A server that tells of no change is asked at each open, but not for the bytes again.
local function test_a_server_that_does_not_tell_is_asked(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    assert(text(cache, "/d/one") == "first")
    link.sent = {}
    assert(text(cache, "/d/one") == "first")
    local reads = 0
    for _, kind in ipairs(link.sent) do
      if kind == ninep.Tread or kind == ninep.Tlopen then reads = reads + 1 end
    end
    assert(reads == 0 and #link.sent > 0, table.concat(link.sent, " "))
    local open = assert(cache:open("/d/one", READS))
    assert(Fs.append(tmp .. "/v/d/one", " more"))
    assert(text(cache, "/d/one") == "first more" and assert(cache:look("/d/one")).size == 10)
    assert(assert(open:read(5, 100)) == " more")
    assert(open:close(true))
    assert(Fs.write(tmp .. "/v/d/new", "n"))
    assert(assert(cache:list("/d"))["new"] == "file")
    assert(Fs.remove(tmp .. "/v/d/one"))
    assert(cache:look("/d/one") == nil and cache:open("/d/one", READS) == nil)
  end, true)
end

--- What this program does is there at its next call, with no wait for the server's word.
local function test_own_changes_are_seen_at_once(tmp: string)
  cached(tmp, function(cache: cache_tree.Cache, _: Link)
    for i = 1, 20 do
      local data = ("x"):rep(i)
      assert(text(cache, "/d/two") ~= data)
      local open = assert(cache:open("/d/two", { reads = false, writes = true, appends = false, empties = true }))
      assert(open:write(0, data))
      assert(open:close(true))
      assert(text(cache, "/d/two") == data)
      assert(assert(cache:look("/d/two")).size == i)
    end
    assert(cache:look("/d/made") == nil)
    assert(cache:make_directory("/d/made", 0x1ed))
    assert(assert(cache:look("/d/made")).kind == "dir" and assert(cache:list("/d"))["made"] == "dir")
    assert(cache:rename("/d/one", "/d/made/one"))
    assert(cache:look("/d/one") == nil and text(cache, "/d/made/one") == "first")
    assert(cache:set("/d/made/one", 0x180, nil))
    assert((assert(cache:look("/d/made/one")).mode & 0x1ff) == 0x180)
    assert(cache:remove("/d/made/one"))
    assert(cache:look("/d/made/one") == nil and next(assert(cache:list("/d/made"))) == nil)
  end)
end

--- Files that change while they are read and asked ahead are never kept as they were.
local function test_changes_beside_reads(tmp: string)
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  cached(tmp, function(cache: cache_tree.Cache, link: Link)
    for round = 1, 60 do
      local name = "/d/r" .. tostring(round % 7)
      local said = tostring(round)
      local reads = Poll.spawn(function()
        local _, _, _ = cache:list("/d")
        local _, _, _, _ = cache:look(name)
        local open = cache:open(name, READS)
        if open ~= nil then
          local _, _, _ = open:read(0, 100)
          local _, _, _ = open:close(true)
        end
      end)
      if round % 3 == 0 then assert(Clock.sleep(0)) end
      assert(Fs.write(tmp .. "/v" .. name, said))
      assert(reads:join())
      soon(function(): boolean return cache:look(name) ~= nil and text(cache, name) == said end)
    end
    rest(link)
    for i = 54, 60 do
      assert(text(cache, "/d/r" .. tostring(i % 7)) == tostring(i))
    end
  end)
end
