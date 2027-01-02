--- [`cosmic.watch`] on the disk and in volumes: each change is told, whoever makes it, and nothing else is.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep_limiter = require("internal.build.ninep_limiter")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local served_files = require("internal.cosmic.served_files")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_fixture = require("internal.build.volume_fixture")
local volume_server = require("internal.cosmic.volume_server")
local Watch = require("cosmic.watch")
local _ = require("internal.build.watch_child_fake")

-- A worker's filter refuses to watch files unless it can hold a root of its own.
Test.policy{ grants = { { calls = "nest" } }, loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)
--- How long nothing may come where nothing changed.
local QUIET <const> = Clock.ms(30)

--- Holds `watch` to tell of the paths in `wanted`, one after another with a space between, and of no other.
local function told(watch: Watch.Watcher, wanted: string, after: string)
  local left: mut {string: boolean} = {}
  local all: mut {string: boolean} = {}
  for name in wanted:gmatch("%S+") do
    left[name] = true
    all[name] = true
  end
  while next(left) ~= nil do
    local changed, why = watch:wait(LONG)
    if changed == nil then
      error(after .. ": " .. tostring((next(left))) .. " is not told: " .. tostring(why))
    end
    for _, name in ipairs(changed) do
      assert(all[name] == true, after .. ": told of " .. name)
      left[name] = nil
    end
  end
  while true do
    local more, why = watch:wait(QUIET)
    if more == nil then
      assert(why.kind == "timeout", after .. ": " .. tostring(why))
      return
    end
    for _, name in ipairs(more) do
      assert(all[name] == true, after .. ": then told of " .. name)
    end
  end
end

local record Step
  name: string
  --- The paths that the step changes, with a space between.
  wanted: string
  act: function()
end

--- Makes each kind of change in the directory `at`, which is there and empty.
local function changes(at: string)
  assert(Fs.mkdirs(at .. "/way/dir/sub"))
  assert(Fs.mkdirs(at .. "/other"))
  assert(Fs.write(at .. "/way/file", "one"))
  assert(Fs.write(at .. "/other/target", "one"))
  assert(Fs.symlink("../other", at .. "/way/link"))
  local before = assert(sys.getcwd())
  assert(sys.chdir(at))
  local watch <close> = assert(Watch.open({ "way/file", "way/dir", "way/none/deep", "way/link/target", "way/../other" }))
  assert(sys.chdir(before))
  local FILE_PATH <const>, DIR <const>, NONE <const> = "way/file", "way/dir", "way/none/deep"
  local LINK <const>, OTHER <const> = "way/link/target", "way/../other"
  local steps: {Step} = {
    { name = "nothing", wanted = "", act = function()
      assert(Fs.read(at .. "/way/file") == "one")
    end },
    { name = "a file beside them", wanted = "", act = function()
      assert(Fs.write(at .. "/way/beside", "x"))
    end },
    { name = "a write in place", wanted = FILE_PATH, act = function()
      local file <close> = assert(Fs.open_write(at .. "/way/file"))
      assert(file:write("two"))
    end },
    { name = "an append", wanted = FILE_PATH, act = function()
      assert(Fs.append(at .. "/way/file", "more"))
    end },
    { name = "a mode", wanted = FILE_PATH, act = function()
      assert(Fs.chmod(at .. "/way/file", 0x180))
    end },
    { name = "a file that takes its place", wanted = FILE_PATH, act = function()
      assert(Fs.write(at .. "/way/file", "three"))
    end },
    { name = "a write to the one that took its place", wanted = FILE_PATH, act = function()
      assert(Fs.append(at .. "/way/file", "more"))
    end },
    { name = "its removal", wanted = FILE_PATH, act = function()
      assert(Fs.remove(at .. "/way/file"))
    end },
    { name = "a file beside the one that is gone", wanted = "", act = function()
      assert(Fs.write(at .. "/way/beside", "y"))
    end },
    { name = "its return", wanted = FILE_PATH, act = function()
      assert(Fs.write(at .. "/way/file", "four"))
    end },
    { name = "a new name", wanted = DIR, act = function()
      assert(Fs.write(at .. "/way/dir/new", "a"))
    end },
    { name = "a write to a new file in a directory", wanted = DIR, act = function()
      assert(Fs.append(at .. "/way/dir/new", "b"))
    end },
    { name = "a removal in a directory", wanted = DIR, act = function()
      assert(Fs.remove(at .. "/way/dir/new"))
    end },
    { name = "a change further down", wanted = "", act = function()
      assert(Fs.write(at .. "/way/dir/sub/new", "a"))
    end },
    { name = "a part of a way", wanted = "", act = function()
      assert(Fs.mkdirs(at .. "/way/none"))
    end },
    { name = "the end of a way", wanted = NONE, act = function()
      assert(Fs.write(at .. "/way/none/deep", "a"))
    end },
    { name = "the loss of a part of a way", wanted = NONE, act = function()
      assert(Fs.remove_tree(at .. "/way/none"))
    end },
    { name = "a whole way", wanted = NONE, act = function()
      assert(Fs.mkdirs(at .. "/way/none"))
      assert(Fs.write(at .. "/way/none/deep", "a"))
    end },
    { name = "what a link leads to", wanted = LINK .. " " .. OTHER, act = function()
      assert(Fs.append(at .. "/other/target", "b"))
    end },
    { name = "a link that leads elsewhere", wanted = LINK, act = function()
      assert(Fs.remove(at .. "/way/link"))
      assert(Fs.symlink("dir", at .. "/way/link"))
    end },
    { name = "what it led to", wanted = OTHER, act = function()
      assert(Fs.append(at .. "/other/target", "c"))
    end },
    { name = "what it leads to now", wanted = LINK .. " " .. DIR, act = function()
      assert(Fs.write(at .. "/way/dir/target", "a"))
    end },
    { name = "a move of a directory above", wanted = FILE_PATH .. " " .. DIR .. " " .. NONE .. " " .. LINK .. " " .. OTHER, act = function()
      assert(Fs.rename(at .. "/way", at .. "/went"))
    end },
    { name = "a write where it went", wanted = "", act = function()
      assert(Fs.append(at .. "/went/file", "z"))
    end },
    { name = "its way back", wanted = FILE_PATH .. " " .. DIR .. " " .. NONE .. " " .. LINK .. " " .. OTHER, act = function()
      assert(Fs.rename(at .. "/went", at .. "/way"))
    end },
    { name = "a write to it", wanted = FILE_PATH, act = function()
      assert(Fs.append(at .. "/way/file", "z"))
    end },
  }
  for _, step in ipairs(steps) do
    step.act()
    told(watch, step.wanted, step.name)
  end
end

local function test_changes_on_the_disk(tmp: string)
  assert(Fs.mkdirs(tmp .. "/d"))
  changes(tmp .. "/d")
end

local function test_changes_in_a_volume(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  changes(tmp .. "/v")
end

local function test_changes_in_an_encrypted_volume_within_another(tmp: string)
  local outer <close> = assert(Volume.open(tmp .. "/outer.db"))
  assert(outer:mount(tmp .. "/v"))
  local inner <close> = assert(Volume.open(tmp .. "/v/inner.db", { key = ("k"):rep(32) }))
  assert(inner:mount(tmp .. "/w"))
  changes(tmp .. "/w")
end

--- In memory nothing of the system tells of a change: who makes one wakes who waits.
local function test_changes_in_memory(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  changes(tmp .. "/v")
  Poll.run(function()
    local watch <close> = assert(Watch.open({ tmp .. "/v/other" }))
    local waiting = Poll.spawn(function()
      assert(assert(watch:wait(LONG))[1] == tmp .. "/v/other")
    end)
    assert(Clock.sleep(Clock.ms(5)))
    assert(not waiting:has_ended())
    assert(Fs.write(tmp .. "/v/other/new", "a"))
    assert(waiting:join(LONG))
  end)
end

--- Another program serves the files: it tells of each change, whoever makes it.
local function test_changes_in_a_served_volume(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.watch_child_fake"))
  Poll.run(function()
    local volume <close> = assert(Volume.memory())
    assert(volume:mount(tmp .. "/v"))
    local server = assert(volume_server.serve(volume.files))
    local away = served_files.at(volume.files.served!)
    assert(volume_calls.mount(away, tmp .. "/w"))
    changes(tmp .. "/w")
    local file = tmp .. "/w/file"
    local watch <close> = assert(Watch.open({ file }))
    local handle = assert(Child.start({ program, tmp .. "/v/file", "100" }, { stdin = "null", stdout = "null", timeout_ns = LONG }))
    while Fs.read(file) ~= "100" do
      assert(watch:wait(Clock.seconds(8)))
    end
    assert(assert(handle:wait()).ok)
    -- Who waits in a program with no tasks is told too.
    local watching = assert(Child.start({ program, tmp .. "/v/file", "watches" }, { stdin = "null", stdout = "stream", timeout_ns = LONG }))
    assert(watching.stdout_stream!:read() == "watches\n")
    assert(Fs.write(tmp .. "/v/other/x", "beside"))
    assert(Fs.write(tmp .. "/v/file", "new"))
    assert(assert(watching:wait()).ok)
    told(watch, file, "a write of the program that serves it")
    -- What another disk has is still told of once the server has ended.
    local mixed <close> = assert(Watch.open({ file, tmp .. "/own" }))
    server:close()
    local lost, why = watch:wait(LONG)
    assert(lost == nil and why.errno == sys.ECONNREFUSED, tostring(why))
    local ended, _ = mixed:wait(LONG)
    assert(ended == nil)
    -- That is told once. The next wait is one for the other file.
    local none, quiet = mixed:wait(QUIET)
    assert(none == nil and quiet.kind == "timeout", tostring(quiet))
    local writing = Poll.spawn(function()
      assert(Clock.sleep(QUIET))
      assert(Fs.write(tmp .. "/own", "a"))
    end)
    told(mixed, tmp .. "/own", "a change elsewhere")
    assert(writing:join())
    assert(volume_calls.unmount(away))
    told(mixed, file, "the unmount")
    assert(Fs.write(tmp .. "/own", "b"))
    told(mixed, tmp .. "/own", "a change after the unmount")
  end)
end

--- One watch of files in three places, and what another program writes in each.
local function test_changes_that_another_program_makes(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.watch_child_fake"))
  local outer <close> = assert(Volume.open(tmp .. "/outer.db"))
  assert(outer:mount(tmp .. "/v"))
  local inner <close> = assert(Volume.open(tmp .. "/v/inner.db"))
  assert(inner:mount(tmp .. "/w"))
  volume_fixture.serving({ outer, inner }, function()
    assert(Fs.mkdirs(tmp .. "/d"))
    local paths = { tmp .. "/d", tmp .. "/v/file", tmp .. "/w" }
    local watch <close> = assert(Watch.open(paths))
    for i, path in ipairs({ tmp .. "/d/file", tmp .. "/v/file", tmp .. "/w/file" }) do
      for _, text in ipairs({ "a", "b" }) do
        assert(assert(Child.run({ program, path, text }, { stdin = "null", timeout_ns = LONG })).ok)
        told(watch, paths[i]!, path .. " " .. text)
        assert(Fs.read(path) == text)
      end
    end
  end)
end

--- Another program that writes all the time: what is read after the last wait is what it wrote last.
local function test_no_change_is_missed(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/d"))
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.watch_child_fake"))
  Poll.run(function()
    local _ <close> = assert(volume_server.serve(volume.files))
    for _, path in ipairs({ tmp .. "/d/file", tmp .. "/v/file" }) do
      local watch <close> = assert(Watch.open({ path }))
      local handle = assert(Child.start({ program, path, "300" }, { stdin = "null", stdout = "null", timeout_ns = LONG }))
      local seen: string? = nil
      while seen ~= "300" do
        -- Less than a test may take, so that a change that is missed is named.
        local told_of, why = watch:wait(Clock.seconds(8))
        if told_of == nil then
          error(path .. ": " .. tostring(why) .. " after " .. tostring(seen) .. "; it has " .. tostring((Fs.read(path))))
        end
        seen = Fs.read(path)
      end
      assert(assert(handle:wait()).ok)
    end
  end)
end

--- On macOS the system opens a file before it watches it, and nothing tells of another that takes its place between the two. A
--- path has two watches, so a change is missed where that comes about for both. Here the queue is emptied after each, as if
--- neither was told.
local function test_a_file_replaced_as_it_is_added(tmp: string)
  if sys.WATCH_FILES_APART == 0 then Test.skip("only macOS opens a file to watch it") end
  -- The watch names what it follows without links.
  local path = assert(Fs.absolute(tmp)) .. "/file"
  assert(Fs.write(path, "one"))
  local add = sys.watch_add
  local replaced: mut {boolean: boolean} = {}
  sys.watch_add = function(queue: integer, name: string, whole: boolean): (integer) | (nil, string, integer) -- checked: field_fixed
    local id, why, errno = add(queue, name, whole)
    if id == nil then return nil, why, errno end
    if name == path and not (replaced[whole] == true) then
      replaced[whole] = true
      assert(Fs.write(path, "two"))
      assert(sys.watch_read(queue))
    end
    return id
  end
  local opened, why = Watch.open({ path })
  sys.watch_add = add -- checked: field_fixed
  local watch <close> = assert(opened, why)
  assert(replaced[false] == true and replaced[true] == true)
  assert(Fs.write(path, "three"))
  told(watch, path, "a write to the file that took its place")
end

local function test_a_database_and_a_snapshot_of_a_volume(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local db <close> = assert(Sqlite.open(tmp .. "/v/data.db", { writable = true }))
  assert(db:exec("CREATE TABLE t (n INTEGER) STRICT"))
  assert(Fs.write(tmp .. "/v/file", "one"))
  local first = assert(volume:snapshot())
  local watch <close> = assert(Watch.open({ tmp .. "/v/data.db", tmp .. "/v/file" }))
  assert(db:exec("INSERT INTO t VALUES (1)"))
  told(watch, tmp .. "/v/data.db", "a row")
  assert(Fs.write(tmp .. "/v/file", "two"))
  told(watch, tmp .. "/v/file", "a write")
  assert(db:close())
  assert(volume:restore(first.id))
  told(watch, tmp .. "/v/data.db " .. tmp .. "/v/file", "a return to a snapshot")
  local then_: Volume.Open = assert(volume:at(first.id))
  assert(then_:mount(tmp .. "/then"))
  local still <close> = assert(Watch.open({ tmp .. "/then/file" }))
  assert(Fs.write(tmp .. "/v/file", "three"))
  told(still, "", "a change of today")
  assert(then_:close())
  told(still, tmp .. "/then/file", "the end of what the snapshot holds")
end

local function test_ends_of_a_wait(tmp: string)
  Poll.run(function()
    local watch = assert(Watch.open({ tmp }))
    local _, late = watch:wait(0)
    assert(late ~= nil and late.kind == "timeout")
    for _, how in ipairs({ "cancelled", "closed" }) do
      local kind = ""
      local waiting = Poll.spawn(function()
        local _, why = watch:wait()
        kind = if why ~= nil then why.kind else "" end
      end)
      assert(Clock.sleep(Clock.ms(2)))
      if how == "closed" then watch:close() else waiting:cancel() end
      assert(waiting:join(LONG))
      assert(kind == how, kind)
    end
    watch:close()
    local _, closed = watch:wait()
    assert(closed ~= nil and closed.kind == "closed")
  end)
end

local function test_what_cannot_be_watched(tmp: string)
  assert(Fs.symlink("loop", tmp .. "/loop"))
  local looped, why = Watch.open({ tmp .. "/loop" })
  assert(looped == nil and why.errno == sys.ELOOP and why.path == tmp .. "/loop", tostring(why))
  Poll.run(function()
    local files <close> = assert(Directory.serve(tmp .. "/served", function(path: string): Directory.File?
      return if path == "" then { names = function(): {string} return {} end } else nil end
    end))
    local served, served_why = Watch.open({ tmp .. "/served" })
    assert(served == nil and served_why.errno == sys.EOPNOTSUPP, tostring(served_why))
    files:close()
  end)
end

--- A volume that is closed is told, and the watch goes on with what the disk has there.
local function test_a_volume_that_is_closed_first(tmp: string)
  local other <close> = assert(Volume.open(tmp .. "/other.db"))
  assert(other:mount(tmp .. "/other"))
  for _, alone in ipairs({ false, true }) do
    if alone then assert(other:close()) end
    local volume = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/file", "a"))
    local watch = assert(Watch.open({ tmp .. "/v/file" }))
    assert(volume:close())
    told(watch, tmp .. "/v/file", "the volume's end")
    assert(Fs.mkdirs(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/file", "b"))
    told(watch, tmp .. "/v/file", "a file of the disk")
    watch:close()
    assert(Fs.remove_tree(tmp .. "/v"))
  end
end

--- Runs `does` with the files of a volume that are served at `tmp/v`, and with what can hold what this program asks of them.
local function served_apart(tmp: string, does: function(between: ninep_limiter.Limiter))
  Poll.run(function()
    local volume <close> = assert(Volume.memory())
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ <close> = assert(volume_server.serve(volume.files, listener))
    local between <close> = ninep_limiter.start(listener.address, {})
    local mount <close> = assert(Directory.mount(tmp .. "/v", between.address, { disk = true }))
    does(between)
    mount:close()
  end)
end

--- A look waits for the program that serves the files. Its watch can be closed then, and its task cancelled.
local function test_ends_of_a_look_that_waits(tmp: string)
  served_apart(tmp, function(between: ninep_limiter.Limiter)
    for _, how in ipairs({ "cancelled", "closed" }) do
      local watch = assert(Watch.open({ tmp .. "/v" }))
      assert(Fs.write(tmp .. "/v/file", how))
      between.gate.shut = true
      local kind = ""
      local waiting = Poll.spawn(function()
        local _, why = watch:wait()
        kind = if why ~= nil then why.kind else "" end
      end)
      assert(Clock.sleep(Clock.ms(20)))
      if how == "closed" then
        watch:close()
      else
        waiting:cancel()
        assert(waiting:join(LONG))
      end
      between.gate.shut = false
      assert(waiting:join(LONG))
      if how == "cancelled" then
        assert(kind == how, kind)
        -- What it did not say is told by the next one.
        assert(assert(watch:wait(LONG))[1] == tmp .. "/v")
        watch:close()
      end
      assert(watch.fd == -1)
    end
  end)
end

--- A volume changes, or is closed, while a look waits for another one.
local function test_a_change_during_a_look_that_waits(tmp: string)
  served_apart(tmp, function(between: ninep_limiter.Limiter)
    assert(Fs.mkdirs(tmp .. "/v/sub"))
    local memory <close> = assert(Volume.memory())
    assert(memory:mount(tmp .. "/m"))
    assert(Fs.write(tmp .. "/m/file", "a"))
    for _, how in ipairs({ "written", "closed" }) do
      local watch <close> = assert(Watch.open({ tmp .. "/" .. how .. "/deep", tmp .. "/m/file" }))
      local waiting = Poll.spawn(function()
        assert(assert(watch:wait(LONG))[1] == tmp .. "/m/file")
      end)
      assert(Clock.sleep(Clock.ms(5)))
      between.gate.shut = true
      assert(Fs.symlink(tmp .. "/v/sub", tmp .. "/" .. how))
      assert(Clock.sleep(Clock.ms(20)))
      if how == "written" then
        assert(Fs.write(tmp .. "/m/file", "b"))
      else
        assert(memory:close())
      end
      assert(Clock.sleep(Clock.ms(5)))
      between.gate.shut = false
      assert(waiting:join(LONG))
    end
  end)
end

--- A task that is ended while it looks, or while it opens a watch, leaves no descriptor.
local function test_a_task_that_is_ended_while_it_looks(tmp: string)
  served_apart(tmp, function(between: ninep_limiter.Limiter)
    -- The connections to the server stay.
    assert(Fs.write(tmp .. "/v/file", ""))
    assert(Watch.open({ tmp .. "/v" })):close()
    assert(Clock.sleep(Clock.ms(20)))
    local first = assert(sys.dup(0))
    assert(sys.close(first))
    for _, opens in ipairs({ false, true }) do
      between.gate.shut = opens
      local task = Poll.spawn(function()
        local watch <close> = assert(Watch.open({ tmp .. "/v" }))
        assert(Fs.write(tmp .. "/v/file", "a"))
        between.gate.shut = true
        local _, _ = watch:wait()
      end)
      assert(Clock.sleep(Clock.ms(20)))
      task:kill()
      between.gate.shut = false
      assert(Clock.sleep(Clock.ms(20)))
      local after = assert(sys.dup(0))
      assert(sys.close(after))
      assert(after == first, ("%s %d %d"):format(tostring(opens), after, first))
    end
  end)
end

--- Names that come and go beside many that are missing hold up neither the end of a wait nor the other tasks.
local function test_a_wait_ends_while_names_come_and_go(tmp: string)
  local paths: mut {string} = {}
  for i = 1, 50 do
    paths[#paths + 1] = tmp .. "/none" .. tostring(i)
  end
  Poll.run(function()
    local watch <close> = assert(Watch.open(paths))
    local turns = 0
    local making = Poll.spawn(function()
      while turns < 1000000 do
        turns = turns + 1
        assert(Fs.write(tmp .. "/beside", "a"))
        if Clock.sleep(0) == nil then break end
      end
    end)
    local changed, why = watch:wait(Clock.ms(30))
    assert(changed == nil and why.kind == "timeout" and turns > 2, tostring(turns))
    making:cancel()
    local _, _ = making:join()
  end)
end

--- A watch of a directory that holds an open database neither takes the database's locks from this program nor gathers
--- descriptors.
local function test_a_directory_that_holds_an_open_database(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.watch_child_fake"))
  assert(Fs.mkdirs(tmp .. "/d"))
  local path = tmp .. "/d/data.db"
  local db <close> = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("PRAGMA journal_mode = WAL; CREATE TABLE t (n INTEGER) STRICT"))
  local first = assert(sys.dup(0))
  assert(sys.close(first))
  local watch <close> = assert(Watch.open({ tmp .. "/d" }))
  assert(db:exec("BEGIN IMMEDIATE"))
  for i = 1, 40 do
    assert(Fs.write(tmp .. "/d/file" .. tostring(i % 2), tostring(i)))
    assert(watch:wait(LONG))
  end
  assert(assert(Child.run({ program, path, "locks" }, { stdin = "null", timeout_ns = LONG })).code == 3)
  assert(db:exec("COMMIT"))
  assert(assert(Child.run({ program, path, "locks" }, { stdin = "null", timeout_ns = LONG })).code == 0)
  -- One for the queue, and on macOS a few for each file and each directory on the way.
  local after = assert(sys.dup(0))
  assert(sys.close(after))
  assert(after < first + 40, tostring(after - first))
end

--- The descriptors of a watch go with it.
local function test_a_closed_watch_leaves_no_descriptor(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/file", ""))
  -- Beside no database: on macOS SQLite keeps the descriptors of one that it has locked.
  assert(Fs.mkdirs(tmp .. "/d"))
  assert(Fs.write(tmp .. "/d/file", ""))
  local first = assert(sys.dup(0))
  assert(sys.close(first))
  local watch = assert(Watch.open({ tmp .. "/d/file", tmp .. "/v/file", tmp .. "/d" }))
  assert(Fs.write(tmp .. "/d/file", "a"))
  assert(watch:wait(LONG))
  watch:close()
  local after = assert(sys.dup(0))
  assert(sys.close(after))
  assert(after == first)
end
