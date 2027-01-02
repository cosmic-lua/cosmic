--- The snapshots of a volume as files ([`cosmic.volume.srv`]).

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Dump = require("cosmic.volume.srv")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Time = require("cosmic.time")
local Volume = require("cosmic.volume")

Test.policy{ loopback = { "127.0.0.1" } }

--- Runs `body` with the directory `home` of a volume, and the directory `dump` with its snapshots.
local function served(tmp: string, body: function(home: string, dump: string, its: Dump.Open), without?: {string})
  Poll.run(function()
    local real = assert(sys.realpath(tmp))
    local volume <close> = assert(Volume.open(real .. "/v.db"))
    assert(volume:mount(real .. "/home"))
    local its = assert(Dump.open(real .. "/home", { without = without, zone = Time.UTC }))
    local files <close> = assert(Directory.serve(real .. "/dump", its.at))
    body(real .. "/home", real .. "/dump", its)
    files:close()
    its.close()
  end)
end

--- Writes `text` to the file `file`, and returns the answer.
local function ask(file: string, text: string): string
  local fd = assert(sys.open(file, sys.O_RDWR))
  assert(sys.write(fd, text .. "\n"))
  local answer, why = sys.read(fd, 1000)
  assert(sys.close(fd))
  if answer == nil then error(why) end
  return (answer:gsub("\n$", ""))
end

--- Writes `text` to the file `new`, and returns the answer.
local function keep(dump: string, text: string): string
  return ask(dump .. "/new", text)
end

local function names(path: string): string
  local list = assert(Fs.list(path))
  local all = table.move(list, 1, #list, 1, {})
  table.sort(all)
  return table.concat(all, " ")
end

--- Returns the folder of today, such as `2026/1231`. A test that runs at midnight can see two days.
local function today(): string
  local date = Time.format_date(Clock.now_ns(), Time.UTC)
  return date:sub(1, 4) .. "/" .. date:sub(6, 7) .. date:sub(9, 10)
end

local function test_a_file_is_there_as_it_was(tmp: string)
  served(tmp, function(home: string, dump: string)
    local plan = home .. "/notes/plan.md"
    assert(Fs.mkdirs(home .. "/notes"))
    assert(Fs.write(plan, "two cups\n"))
    assert(names(dump) == "README copy new", names(dump))
    local day = today()
    assert(keep(dump, plan) == day .. plan)
    -- The newest snapshot has it as it is, so there is no other one.
    assert(keep(dump, plan) == day .. plan)
    assert(names(dump .. "/" .. day:sub(1, 4)) == day:sub(6))
    assert(Fs.write(plan, "three cups\n"))
    assert(keep(dump, plan) == day .. "1" .. plan)
    assert(Fs.remove(plan))
    assert(Fs.read(dump .. "/" .. day .. plan) == "two cups\n")
    assert(Fs.read(dump .. "/" .. day .. "1" .. plan) == "three cups\n")
    assert(keep(dump, "") == day .. "2" and names(dump .. "/" .. day .. "2" .. home .. "/notes") == "")
    local there = assert(Fs.stat(dump .. "/" .. day .. plan))
    assert(there.size == 9 and (there.mode & 0x92) == 0)
  end)
end

local function test_a_snapshot_refuses_changes_and_can_be_deleted(tmp: string)
  served(tmp, function(home: string, dump: string)
    local day = today()
    assert(Fs.write(home .. "/f", ("long "):rep(10000)))
    local copy = dump .. "/" .. keep(dump, home .. "/f")
    for _, done in ipairs({ Fs.write(copy, "x") ~= nil, Fs.remove(copy) ~= nil, Fs.mkdirs(dump .. "/" .. day .. home .. "/d") ~= nil }) do
      assert(not done)
    end
    assert(Fs.write(home .. "/f", "short"))
    -- A program that still reads a deleted snapshot does not hold it.
    local fd = assert(sys.open(copy, sys.O_RDONLY))
    assert(#assert(sys.read(fd, 100)) == 100)
    assert(Fs.remove_tree(dump .. "/" .. day))
    assert(sys.close(fd))
    assert(Fs.stat(copy) == nil and names(dump) == "README copy new", names(dump))
  end)
end

local function test_links_stay_in_the_snapshot(tmp: string)
  served(tmp, function(home: string, dump: string)
    assert(Fs.mkdirs(home .. "/d/e"))
    assert(Fs.write(home .. "/d/f", "then"))
    assert(sys.symlink("../f", home .. "/d/e/near"))
    assert(sys.symlink(home .. "/d", home .. "/whole"))
    assert(sys.symlink("/etc/passwd", home .. "/out"))
    assert(sys.symlink("loop", home .. "/loop"))
    -- Links to folders that they are in, and a link that leaves the volume and comes back.
    assert(sys.symlink(".", home .. "/d/self"))
    assert(sys.symlink("../..", home .. "/d/e/up"))
    assert(sys.symlink("../" .. Fs.basename(home) .. "/d/f", home .. "/back"))
    assert(sys.symlink("../d/f", home .. "/beside"))
    local at = dump .. "/" .. keep(dump, "") .. home
    assert(Fs.write(home .. "/d/f", "now"))
    assert(Fs.read(at .. "/d/e/near") == "then" and Fs.read(at .. "/whole/f") == "then" and Fs.read(at .. "/whole/e/near") == "then")
    assert(Fs.stat(at .. "/out") == nil and Fs.stat(at .. "/loop") == nil)
    assert(Fs.read(at .. "/back") == "then" and Fs.stat(at .. "/beside") == nil)
    assert(Fs.stat(at .. "/d/self") == nil and Fs.stat(at .. "/d/e/up") == nil and Fs.stat(at .. "/whole/e/up/d") == nil)
    assert(names(at) == "back d whole", names(at))
    -- The path of a file in `new` can lead through a link too.
    assert(keep(dump, home .. "/whole/f"):find("1" .. home .. "/d/f", 1, true) ~= nil)
  end)
end

local function test_what_cannot_be_kept_is_said(tmp: string)
  served(tmp, function(home: string, dump: string)
    assert(Fs.mkdirs(home .. "/private"))
    assert(Fs.write(home .. "/private/key", "secret"))
    local cases: {string: string} = {
      ["plan.md"] = "whole path", [home .. "/none"] = "none", [home .. "/private"] = "leave out", [home .. "/private/key"] = "leave out",
      [home] = "not a file", [tmp] = "no snapshot has it",
    }
    for text, words in pairs(cases) do
      local ok, why = Fs.append(dump .. "/new", text)
      assert(ok == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
    end
    assert(names(dump) == "README copy new")
    assert(Fs.write(home .. "/f ", "a space"))
    assert(keep(dump, home .. "/f "):sub(-3) == "/f ")
    local day = keep(dump, "")
    assert(names(dump .. "/" .. day .. home) == "f ", names(dump .. "/" .. day .. home))
  end, { "/private" })
end

local function test_the_owner_writes_a_copy_with_the_snapshots(tmp: string)
  served(tmp, function(home: string, dump: string)
    assert(Fs.write(home .. "/f", "then"))
    local day = keep(dump, "")
    assert(Fs.write(home .. "/f", "now"))
    assert(ask(dump .. "/copy", tmp .. "/copy.db") == tmp .. "/copy.db")
    -- No file is replaced, and a path that is not whole would lead to where the service runs.
    for _, path in ipairs({ tmp .. "/copy.db", "copy.db" }) do
      local written, why = Fs.append(dump .. "/copy", path)
      assert(written == nil and tostring(why):find(if path == "copy.db" then "whole path" else tmp .. "/copy.db" end, 1, true) ~= nil, tostring(why))
    end
    local copy <close> = assert(Volume.open(tmp .. "/copy.db"))
    assert(copy:mount(tmp .. "/c"))
    assert(Fs.read(tmp .. "/c/f") == "now")
    local was <close> = assert(copy:at(assert(copy:snapshots())[1]!.id))
    assert(was:mount(tmp .. "/was"))
    assert(Fs.read(tmp .. "/was/f") == "then" and assert(copy:snapshots())[1]!.name == day)
  end)
end

--- More snapshots than stay open are read at the same time.
local function test_many_programs_read_many_snapshots(tmp: string)
  served(tmp, function(home: string, dump: string)
    local paths: mut {string} = {}
    for i = 1, 12 do
      assert(Fs.write(home .. "/f", tostring(i)))
      local copy = keep(dump, home .. "/f")
      paths[#paths + 1] = dump .. "/" .. copy
    end
    local good = 0
    local tasks: mut {Poll.Task} = {}
    for turn = 0, 23 do
      tasks[#tasks + 1] = Poll.spawn(function()
        local i = turn % 12 + 1
        if Fs.read(paths[i]!) == tostring(i) then good = good + 1 end
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(good == 24, tostring(good))
  end)
end

local function test_each_day_has_a_snapshot(tmp: string)
  served(tmp, function(home: string, dump: string, its: Dump.Open)
    assert(Fs.write(home .. "/f", "1"))
    for _ = 1, 2 do
      local task = Poll.spawn(its.daily)
      local ends = Clock.monotonic_ns() + Clock.seconds(20)
      while #assert(Fs.list(dump)) < 3 and Clock.monotonic_ns() < ends do
        assert(Clock.sleep(Clock.ms(5)))
      end
      assert(Clock.sleep(Clock.ms(50)))
      task:cancel()
      local _, _ = task:join()
    end
    assert(#assert(Fs.list(dump .. "/" .. today():sub(1, 4))) == 1)
  end)
end

local function test_a_directory_with_no_volume_is_refused(tmp: string)
  Poll.run(function()
    local none, why = Dump.open(tmp)
    assert(none == nil and tostring(why):find("no volume", 1, true) ~= nil, tostring(why))
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/v"))
    local wrong, reason = Dump.open(tmp .. "/v", { without = { "/cache/" } })
    assert(wrong == nil and tostring(reason):find("leave out", 1, true) ~= nil, tostring(reason))
  end)
end

--- What a snapshot keeps is compressed soon after the next one.
local function test_a_snapshot_packs_what_the_earlier_ones_keep(tmp: string)
  served(tmp, function(home: string, dump: string)
    local old = ("two cups\n"):rep(5000)
    assert(Fs.write(home .. "/plan.md", old))
    local day = keep(dump, "")
    assert(Fs.write(home .. "/plan.md", "three cups\n"))
    -- The volume of `served` keeps a file with no name for 10 s, so this one changes in place too.
    assert(Fs.append(home .. "/plan.md", "four cups\n"))
    local volume <close> = assert(Volume.mounted(home))
    assert(volume.files.db:run("DELETE FROM file WHERE path IS NULL"))
    local function loose(): integer
      return assert(volume.files.db:one("SELECT count(*) FROM piece_was WHERE bytes IS NOT NULL")):integer(1)
    end
    assert(loose() == 3, tostring(loose()))
    keep(dump, "")
    while loose() > 0 do assert(Clock.sleep(Clock.ms(5))) end
    assert(Fs.read(dump .. "/" .. day .. home .. "/plan.md") == old)
  end)
end

--- The date in the name of a snapshot is the one of the zone.
local function test_a_day_begins_in_its_zone(tmp: string)
  Poll.run(function()
    local real = assert(sys.realpath(tmp))
    local volume <close> = assert(Volume.open(real .. "/v.db"))
    assert(volume:mount(real .. "/home"))
    local days: mut {string: boolean} = {}
    -- These zones are 25 hours apart.
    for _, name in ipairs({ "Pacific/Kiritimati", "Pacific/Pago_Pago" }) do
      local zone = assert(Time.zone(name))
      local its = assert(Dump.open(real .. "/home", { zone = zone }))
      do
        local _files <close> = assert(Directory.serve(real .. "/" .. name:match("%a+$")!, its.at))
        local date = Time.format_date(Clock.now_ns(), zone)
        local kept = keep(real .. "/" .. name:match("%a+$")!, "")
        assert(kept == date:sub(1, 4) .. "/" .. date:sub(6, 7) .. date:sub(9, 10), kept)
        days[kept] = true
      end
      its.close()
    end
    local count = 0
    for _ in pairs(days) do
      count = count + 1
    end
    assert(count == 2)
  end)
end
