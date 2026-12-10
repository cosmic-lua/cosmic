--- Work run in copies of the process (build/compile_fanout.tl): how many
--- copies a count of work gets, and what each copy's end says.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local fanout = require("build.compile_fanout")

--- A build with few modules, or one processor, makes no copy; one with
--- many gets a copy a processor, up to the most, and up to what the
--- caller asks.
local function test_few_modules_or_one_processor_make_no_copy()
  assert(fanout.copies(0, 8, 1, 8) == 0)
  assert(fanout.copies(fanout.least * 2 - 1, 8, 1, 8) == 0, "one copy's worth of work is the process's own")
  assert(fanout.copies(fanout.least * 2, 8, 1, 8) == 2)
  assert(fanout.copies(10000, 1, 1, 8) == 0)
  assert(fanout.copies(10000, 4, 1, 8) == 4)
  assert(fanout.copies(10000, 64, 1, 64) == fanout.most)
  assert(fanout.copies(10000, 4, 1, 1) == 0 and fanout.copies(10000, 4, 1, 0) == 0)
  assert(fanout.copies(10000, 4, 1, 3) == 3)
end

--- A host is given the copies its available memory has room for, as its meminfo says it in kilobytes: a line that
--- only ends in the name is another's, and a host that does not say is given a few.
local function test_copies_are_bounded_by_the_memory_meminfo_says_is_available()
  local gigabyte <const> = 1 << 30
  fanout.meminfo = "MemTotal: 99999999 kB\nMemAvailable:    3145728 kB\nSwapFree: 0 kB\n"
  local three = fanout.copies(10000, 8, gigabyte)
  fanout.meminfo = "KernelMemAvailable: 99999999 kB\nMemAvailable: 2097152 kB\n"
  local two = fanout.copies(10000, 8, gigabyte)
  fanout.meminfo = "MemAvailable: 524288 kB\n"
  local none = fanout.copies(10000, 8, gigabyte)
  fanout.meminfo = "MemTotal: 99999999 kB\n"
  local unsaid = fanout.copies(10000, 8, gigabyte)
  fanout.meminfo = nil
  assert(three == 3, "3 GiB available made " .. tostring(three) .. " copies of 1 GiB")
  assert(two == 2, "a line that ends in the name was read: " .. tostring(two))
  assert(none == 0, "half a gigabyte made " .. tostring(none) .. " copies of one")
  assert(unsaid == 4, "a host that does not say was given " .. tostring(unsaid))
end

--- Writes the files of one control group directory under `root`.
local function group(root: string, path: string, files: {string:string})
  assert(Fs.mkdirs(root .. path))
  for name, text in pairs(files) do
    assert(Fs.write(root .. path .. "/" .. name, text))
  end
end

--- A container's memory limit bounds the copies where the host's meminfo has more: a v2 group's limit less what it
--- uses, where the page cache it could give back is not counted, and the least of its own group and those above it.
local function test_copies_are_bounded_by_a_v2_control_groups_memory_limit(tmp: string)
  local gigabyte <const> = 1 << 30
  group(tmp, "", { ["cgroup.controllers"] = "memory\n" })
  group(tmp, "/box", { ["memory.max"] = tostring(5 * gigabyte) .. "\n", ["memory.current"] = tostring(gigabyte) .. "\n" })
  group(tmp, "/box/shell", {
    ["memory.max"] = "max\n",
    ["memory.current"] = tostring(2 * gigabyte) .. "\n",
    ["memory.stat"] = "anon 1\ninactive_file " .. tostring(gigabyte) .. "\nactive_file 9\n",
  })
  local root, cgroup_text = fanout.cgroup_root, fanout.cgroup
  fanout.cgroup_root = tmp
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  fanout.cgroup = "0::/box/shell\n"
  local bounded = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup = "0::/elsewhere\n"
  local unseen = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup = "0::/\n"
  local unlimited = fanout.copies(10000, 8, gigabyte)
  fanout.meminfo = "MemTotal: 1 kB\n"
  fanout.cgroup = "0::/box\n"
  local only_group = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup_root, fanout.cgroup, fanout.meminfo = root, cgroup_text, nil
  assert(bounded == 4, "a 5 GiB group using 1 GiB made " .. tostring(bounded) .. " copies of 1 GiB")
  assert(unseen == 8, "a group outside the view bounded the copies: " .. tostring(unseen))
  assert(unlimited == 8, "a root with no limit bounded the copies: " .. tostring(unlimited))
  assert(only_group == 4, "a group's limit was not used where meminfo says nothing: " .. tostring(only_group))
end

--- A v2 group's memory.high below its memory.max is the limit the copies are bounded by, and a memory.high with no
--- memory.max is one too.
local function test_copies_are_bounded_by_a_v2_control_groups_memory_high(tmp: string)
  local gigabyte <const> = 1 << 30
  group(tmp, "", { ["cgroup.controllers"] = "memory\n" })
  group(tmp, "/box", {
    ["memory.max"] = tostring(8 * gigabyte) .. "\n",
    ["memory.high"] = tostring(3 * gigabyte) .. "\n",
    ["memory.current"] = "0\n",
  })
  group(tmp, "/soft", { ["memory.max"] = "max\n", ["memory.high"] = tostring(2 * gigabyte) .. "\n", ["memory.current"] = "0\n" })
  group(tmp, "/loose", {
    ["memory.max"] = tostring(5 * gigabyte) .. "\n",
    ["memory.high"] = "max\n",
    ["memory.current"] = "0\n",
  })
  local root, cgroup_text = fanout.cgroup_root, fanout.cgroup
  fanout.cgroup_root = tmp
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  fanout.cgroup = "0::/box\n"
  local high = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup = "0::/soft\n"
  local only_high = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup = "0::/loose\n"
  local only_max = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup_root, fanout.cgroup, fanout.meminfo = root, cgroup_text, nil
  assert(high == 3, "a group with memory.high 3 GiB under memory.max 8 GiB made " .. tostring(high) .. " copies of 1 GiB")
  assert(only_high == 2, "a memory.high of 2 GiB with no memory.max made " .. tostring(only_high) .. " copies of 1 GiB")
  assert(only_max == 5, "a memory.high of max hid memory.max: " .. tostring(only_max) .. " copies of 1 GiB")
end

--- A v1 memory hierarchy is read where /proc/self/cgroup names one, under its controllers' directory, and a limit of
--- the kernel's "unlimited" is none.
local function test_copies_are_bounded_by_a_v1_control_groups_memory_limit(tmp: string)
  local gigabyte <const> = 1 << 30
  group(tmp, "/memory", { ["memory.limit_in_bytes"] = "9223372036854771712\n", ["memory.usage_in_bytes"] = "1\n" })
  group(tmp, "/memory/api/shell", {
    ["memory.limit_in_bytes"] = tostring(3 * gigabyte) .. "\n",
    ["memory.usage_in_bytes"] = tostring(gigabyte) .. "\n",
    ["memory.stat"] = "inactive_file 1\ntotal_inactive_file " .. tostring(gigabyte) .. "\n",
  })
  local root, cgroup_text = fanout.cgroup_root, fanout.cgroup
  fanout.cgroup_root = tmp
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  fanout.cgroup = "4:memory:/api/shell\n1:cpu:/\n0::/\n"
  local bounded = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup = "4:memory:/\n"
  local unlimited = fanout.copies(10000, 8, gigabyte)
  fanout.cgroup_root, fanout.cgroup, fanout.meminfo = root, cgroup_text, nil
  assert(bounded == 3, "a 3 GiB v1 group using its page cache made " .. tostring(bounded) .. " copies of 1 GiB")
  assert(unlimited == 8, "v1's unlimited bounded the copies: " .. tostring(unlimited))
end

--- The host itself is asked where no text stands in: no copy is made of a size no host has.
local function test_a_copy_larger_than_the_hosts_memory_is_not_made()
  local meminfo, _ = Fs.read("/proc/meminfo")
  if assert(sys.uname()).sysname == "Linux" and meminfo == nil then
    -- TODO: check this in a sandboxed run on Linux too, once a test can be given the host's /proc/meminfo.
    Test.skip("this sandbox's /proc has no meminfo, so no host's memory to bound the copies by")
  end
  assert(fanout.copies(10000, 8, 1 << 55) == 0, "copies were made of more memory than the host has")
  assert(fanout.copies(10000, 8, 1) >= 2, "no copy was made of a byte")
end

--- Each copy runs the work with its own number, and the process is told
--- which ended well: a copy that raises did not, and what the others
--- wrote is there.
local function test_each_copy_runs_and_one_that_raises_is_told(tmp: string)
  local ran = fanout.run(3, function(copy: integer)
    if copy == 2 then error("this copy fails") end
    assert(Fs.write(tmp .. "/" .. tostring(copy), "made by " .. tostring(copy)))
  end)
  local ended = ran.ended
  assert(ended[1] == true and ended[2] == false and ended[3] == true)
  assert(assert(Fs.read(tmp .. "/1")) == "made by 1" and assert(Fs.read(tmp .. "/3")) == "made by 3")
  assert(not assert(Fs.status(tmp .. "/2")).exists)
end

--- A copy is refused a connection the process opened before it forked ([`Sqlite.disown`]), and the process's
--- own use of it is as it was.
local function test_a_copy_is_refused_a_connection_the_process_opened(tmp: string)
  local db = assert(Sqlite.open(tmp .. "/held.db", { writable = true }))
  assert(db:exec("CREATE TABLE t (n INTEGER)"))
  local ran = fanout.run(2, function(copy: integer)
    local ok, why = pcall(function() local _, _ = db:exec("INSERT INTO t VALUES (1)") end)
    assert(Fs.write(tmp .. "/said-" .. tostring(copy), if ok then "used it" else tostring(why) end))
  end)
  assert(ran.ended[1] == true and ran.ended[2] == true)
  for copy = 1, 2 do
    local said = assert(Fs.read(tmp .. "/said-" .. tostring(copy)))
    assert(said:find("disowned its connections", 1, true), said)
  end
  local rows = assert(db:rows("SELECT count(*) FROM t"))
  assert(assert(rows[1]):integer(1) == 0)
  assert(db:close())
end

--- While its copies run the process is called to look at what they leave, and once more when they have ended: what a
--- copy wrote is there by the last call.
local function test_the_process_looks_while_its_copies_run(tmp: string)
  local looks = 0
  local seen_last: string? = nil
  local ended = fanout.run(2, function(copy: integer)
    assert(Fs.write(tmp .. "/" .. tostring(copy), "made"))
  end, function()
    looks = looks + 1
    local got, _ = Fs.read(tmp .. "/2")
    seen_last = got
  end).ended
  assert(ended[1] == true and ended[2] == true, "a copy did not run")
  assert(looks >= 1, "the process never looked")
  assert(seen_last == "made", "the last look came before a copy ended")
end

--- A copy still running when the process is out of patience is ended, counted, and told as one that did not end
--- well, while one that ended in time is told as it ended; the call comes back.
local function test_a_copy_that_does_not_end_is_ended_and_counted(tmp: string)
  local patience = fanout.patience_ns
  fanout.patience_ns = 500 * 1000000
  local ran = fanout.run(2, function(copy: integer)
    assert(Fs.write(tmp .. "/" .. tostring(copy), "started"))
    if copy == 2 then
      while true do local _, _ = sys.nanosleep(50 * 1000000) end
    end
  end)
  fanout.patience_ns = patience
  assert(assert(Fs.read(tmp .. "/1")) == "started" and assert(Fs.read(tmp .. "/2")) == "started", "a copy did not run")
  assert(ran.ended[1] == true, "a copy that ended in time is told as ended badly")
  assert(ran.ended[2] == false and ran.late == 1, "the copy that hung was not ended: " .. tostring(ran.late))
end

--- A copy that ended in time is told as it ended though the process looks at it only after its patience is over.
local function test_a_copy_that_ended_in_time_is_not_ended_for_a_late_look(tmp: string)
  local patience = fanout.patience_ns
  fanout.patience_ns = 100 * 1000000
  local looked = false
  local ran = fanout.run(1, function(copy: integer)
    assert(Fs.write(tmp .. "/" .. tostring(copy), "made"))
  end, function()
    if not looked then
      looked = true
      -- By the end of this look the copy has long ended (it ends once it has written its file), and the patience is
      -- over.
      local tries = 0
      while not assert(Fs.status(tmp .. "/1")).exists do
        tries = tries + 1
        assert(tries < 10000, "the copy never wrote its file")
        local _, _ = sys.nanosleep(1000000)
      end
      local _, _ = sys.nanosleep(300 * 1000000)
    end
  end)
  fanout.patience_ns = patience
  assert(assert(Fs.read(tmp .. "/1")) == "made", "the copy did not run")
  assert(ran.ended[1] == true and ran.late == 0, "a copy that ended in time was ended: " .. tostring(ran.late))
end
