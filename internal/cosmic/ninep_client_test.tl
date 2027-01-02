--- Tests of [`./internal/cosmic/ninep_client.tl`]. cosmic/directory_test.tl and cosmic/fs/srv_test.tl have the files of a mount.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local function test_a_file_closed_during_a_send_waits_for_no_lost_connection()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local session = assert(ninep_client.over(assert(Net.connect(listener.address))))
    local far = assert(listener:accept())
    -- Nobody reads this, so the send is not done until the connection ends.
    local sending = Poll.spawn(function()
      local _ = session:send(function(tag: integer): string
        return ninep.encode(ninep.Twrite, tag, { 1, 0, ("x"):rep(64 << 20) })
      end)
    end)
    while session.sending == 0 do assert(Clock.sleep(Clock.ms(1))) end
    -- A coroutine cannot wait for the send, so the close is left to the task that sends.
    coroutine.wrap(function() session:clunk(1, true) end)()
    assert(session.overdue)
    assert(far:abort())
    assert(sending:join())
    assert(session.gone)
  end)
end

--- What a server answers that is not one of cosmic's.
local record Answers
  --- The names in its one folder. Each is a file with the bytes "abc".
  names?: {string}
  --- The size that it gives for a file.
  size?: integer
  --- The data of its Rmarks, and the path in its Rreadlink.
  marks?: string
  path?: string
end

--- Runs `does` with the address of a server that answers `with`.
local function with_server(with: Answers, does: function(address: Net.Address))
  local names = with.names or {}
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local function answer(conn: Net.Conn)
      local _ <close> = conn
      local frames = ninep.frames()
      -- The fids that stand for a file.
      local files: mut {integer: boolean} = {}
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
        local reply = ninep.encode(ninep.Rlerror, tag, { 2 })
        if kind == ninep.Tversion then
          reply = ninep.encode(ninep.Rversion, tag, { 8192, ninep.VERSION })
        elseif kind == ninep.Tattach then
          reply = ninep.encode(ninep.Rattach, tag, { ninep.QTDIR, 0, 1 })
        elseif kind == ninep.Twalk and #message.names == 0 then
          files[message:int(2)] = files[message:int(1)] == true
          reply = ninep.walked(tag, {})
        elseif kind == ninep.Twalk and message.names[1] == names[1] then
          files[message:int(2)] = true
          reply = ninep.walked(tag, { { type = 0, version = 0, path = 2 } })
        elseif kind == ninep.Tread then
          reply = ninep.encode(ninep.Rread, tag, { ("abc"):sub(message:int(2) + 1) })
        elseif kind == ninep.Treadlink then
          reply = ninep.encode(ninep.Rreadlink, tag, { with.path or "" })
        elseif kind == ninep.Tlopen then
          reply = ninep.encode(ninep.Rlopen, tag, { ninep.QTDIR, 0, 1, 0 })
        elseif kind == ninep.Tgetattr then
          local file = files[message:int(1)] == true
          reply = ninep.encode(ninep.Rgetattr, tag, { 0x7ff, if file then 0 else ninep.QTDIR end, 0, if file then 2 else 1 end,
            if file then 0x81a4 else 0x41ed end, 0, 0, 1, 0, if file then with.size or 3 else 0 end, 4096, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 })
        elseif kind == ninep.Treaddir then
          local parts: mut {string} = {}
          for i = message:int(2) + 1, #names do
            parts[#parts + 1] = ninep.entry({ qid = { type = 0, version = 0, path = i + 1 }, offset = i, type = ninep.DT_REG, name = names[i]! })
          end
          reply = ninep.encode(ninep.Rreaddir, tag, { table.concat(parts) })
        elseif kind == ninep.Tmarks then
          reply = ninep.encode(ninep.Rmarks, tag, { with.marks or "" })
        elseif kind == ninep.Tclunk then
          reply = ninep.encode(ninep.Rclunk, tag, {})
        end
        assert(conn:write(reply))
      end
    end
    local serves = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        Poll.spawn(function() answer(conn) end)
      end
    end)
    does(listener.address)
    serves:cancel()
  end)
end

--- Only names are listed: one that is a path would lead who joins it to the folder's path out of the mount.
local function test_a_server_lists_no_path(tmp: string)
  local names = { "a", "../beside", "..", ".", "", "b/c", "/etc", "d\0e", "z" }
  assert(Fs.write(tmp .. "/beside", "ours\n"))
  with_server({ names = names }, function(address: Net.Address)
    for _, cache in ipairs({ false, true }) do
      local far <close> = assert(Directory.mount(tmp .. "/far", address, { disk = true, cache = cache }))
      assert(table.concat(assert(Fs.list(tmp .. "/far")), " ") == "a z")
      far:close()
    end
  end)
end

--- Marks that are cut short are a failure of the call, and not of the program.
local function test_marks_that_are_cut_short_fail()
  for _, marks in ipairs({ "", "\1", string.pack("<s4", "/a"), string.pack("<I4", 1 << 31) .. "x" }) do
    with_server({ marks = marks }, function(address: Net.Address)
      local disk = ninep_client.disk(address, 0)
      local got, why, _ = disk:marks({ [7] = true })
      assert(got == nil and why ~= "")
      ninep_client.hang_up(disk)
    end)
  end
end

--- A size that no file has is none, and the file is read to its end.
local function test_a_size_below_zero(tmp: string)
  for _, size in ipairs({ math.mininteger, -1, math.maxinteger }) do
    with_server({ names = { "a" }, size = size }, function(address: Net.Address)
      local far <close> = assert(Directory.mount(tmp .. "/far", address, { disk = true }))
      assert(assert(Fs.read(tmp .. "/far/a")) == "abc", tostring(size))
      far:close()
    end)
  end
end

--- The path that an open folder has now is one in the mount.
local function test_a_folder_is_at_no_path_outside()
  for _, path in ipairs({ "/", "/a/b", "", "a", "/..", "/a/../../b", "/./a", "/a\0b" }) do
    with_server({ path = path }, function(address: Net.Address)
      local disk = ninep_client.disk(address, 0)
      local open = assert(disk:open("/", { reads = true, writes = false, appends = false, empties = false }))
      local at, why: string?, string? = nil, nil
      if open.where ~= nil then at, why = open:where() end
      if path == "/" or path == "/a/b" then
        assert(at == path, tostring(why))
      else
        assert(at == nil and why == "the server did not answer with a path", path)
      end
      local _, _ = open:close(true)
      ninep_client.hang_up(disk)
    end)
  end
end
