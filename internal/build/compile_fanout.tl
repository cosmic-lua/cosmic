--- Work done in copies of this process, each on a processor of its own:
--- what a build with many sources to parse or modules to compile makes
--- them in ([`internal.build.shared_compiles`]'s `fan` and `fan_parses`, which say
--- what a copy does).
---
--- [`fanout.run`] forks the process `copies` times and runs `work` in
--- each copy, which then ends with [`sys.exit`]: it closes nothing, so a
--- handle the process held when it forked, a database's among them, is
--- never written by a copy, and a copy that uses a connection the process
--- opened raises ([`Sqlite.disown`]). What a copy has to say it leaves in a file
--- of its own. Where the process cannot be forked (another thread
--- running, which on macOS the C library may have started itself; a
--- signal guard open) no copy runs, and the caller does the work itself,
--- as it does that of a copy still running after [`fanout.patience_ns`],
--- which is ended.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local process = require("cosmic.internal.process")

local record fanout
  --- The fewest pieces of work a copy is forked for: a copy repeats what
  --- the pieces share, which a caller with a few is quicker without.
  mut least: integer
  --- The most copies, whatever the processors.
  mut most: integer
  --- Text taken for /proc/meminfo's in place of asking the host what
  --- memory it has, for a test: what a host has free is not a test's to
  --- depend on.
  mut meminfo: string?
  --- Text taken for /proc/self/cgroup's, for a test, in place of the
  --- process's own: the control groups whose memory limits bound it.
  --- Where only [`fanout.meminfo`] is given, no control group is read.
  mut cgroup: string?
  --- Where the control group file systems are mounted: /sys/fs/cgroup,
  --- or a test's own tree of them.
  mut cgroup_root: string
  --- How long the copies of one [`fanout.run`] are waited for. The
  --- 1200 compiles of cosmic's own tree take one process under a minute
  --- on a four-core host ([`internal.build.shared_compiles`]'s `fan`), so a copy
  --- still running after this has hung, and waiting on would hold the
  --- build for good.
  mut patience_ns: integer
  --- How many copies of every [`fanout.run`] of this process ended well: what a test reads to know that copies did the
  --- work, where the process doing it alone would give the same.
  mut ended_well: integer

  --- What [`fanout.run`] returns: whether each copy ended well, by its
  --- number, and how many were ended for running past `patience_ns`.
  record Ran
    ended: {integer:boolean}
    late: integer
  end
end

fanout.least = 48
fanout.most = 8
fanout.patience_ns = 15 * 60 * 1000000000
fanout.ended_well = 0
fanout.cgroup_root = "/sys/fs/cgroup"

--- The most copies COSMIC_COMPILE_COPIES asks for: a count, `0` or `1`
--- for none, so a build compiles in the one process as it did; `most`
--- where it is unset or no count.
local function asked(): integer
  local count = math.tointeger(tonumber(Env.get("COSMIC_COMPILE_COPIES") or ""))
  if count == nil or count < 0 then return fanout.most end
  return count
end

--- The most copies where the host does not say what memory it has
--- available (neither /proc/meminfo nor the kernel answers): four of a
--- build's largest, 1.5 GB each, are 6 GB, which a host with 8 GB has.
local unmeasured <const> = 4

--- The memory the host says is available, in bytes, nil where it does not
--- say: /proc/meminfo's MemAvailable on Linux, the kernel's estimate, or,
--- where the file is not there (a sandbox's own /proc), what
--- [`sys.memory_available`] returns, as it does on macOS; and what
--- [`fanout.meminfo`] says in place of either.
local function host_available(): integer?
  local text = fanout.meminfo
  if text == nil then
    local read, _ = Fs.read("/proc/meminfo")
    text = read
    if text == nil then
      local bytes, _ = sys.memory_available()
      return bytes
    end
  end
  local kilobytes = math.tointeger(tonumber(("\n" .. text):match("\nMemAvailable:%s*(%d+) kB")))
  if kilobytes == nil then return nil end
  return kilobytes * 1024
end

--- The integer a control group file holds, nil where there is no such
--- file or it holds none ("max", which is no limit).
local function cgroup_integer(path: string): integer?
  local text, _ = Fs.read(path)
  return math.tointeger(tonumber((text or ""):match("^%s*(%d+)")))
end

--- The bytes of `key` in a control group's memory.stat, 0 where it does
--- not say.
local function cgroup_stat(dir: string, key: string): integer
  local text, _ = Fs.read(dir .. "/memory.stat")
  return math.tointeger(tonumber(("\n" .. (text or "")):match("\n" .. key .. " (%d+)"))) or 0
end

--- A v1 limit at or past this is no limit: the kernel's "unlimited" is
--- the largest page-aligned 64-bit count.
local unlimited <const> = 1 << 60

--- What one control group directory has room for under its memory
--- limit, nil where it sets none: the limit less what its processes use,
--- where page cache they could give back (inactive files) is not counted
--- as used. A v2 group says it in memory.max, memory.current and
--- inactive_file; a v1 group in memory.limit_in_bytes,
--- memory.usage_in_bytes and total_inactive_file. A v2 group's
--- memory.high, where it is below memory.max, is the limit: past it the
--- kernel throttles the group with reclaim stalls, so copies made to
--- fill memory.max thrash.
local function cgroup_room(dir: string, v2: boolean): integer?
  local limit = cgroup_integer(dir .. (if v2 then "/memory.max" else "/memory.limit_in_bytes" end))
  if v2 then
    local high = cgroup_integer(dir .. "/memory.high")
    if high ~= nil and (limit == nil or high < limit) then limit = high end
  end
  if limit == nil or limit >= unlimited then return nil end
  local used = cgroup_integer(dir .. (if v2 then "/memory.current" else "/memory.usage_in_bytes" end))
  local cache = cgroup_stat(dir, if v2 then "inactive_file" else "total_inactive_file" end)
  local live = math.max(0, (used or 0) - cache)
  return math.max(0, limit - live)
end

--- The least room any control group of this process has, from its own
--- group up to the root of each hierarchy, nil where none limits its
--- memory: a container's limit is one a host's MemAvailable does not
--- see, and a build that forks past it is killed or freezes the
--- container. /proc/self/cgroup names the groups: "0::/path" in v2,
--- "N:memory:/path" in v1, under [`fanout.cgroup_root`]. A group whose
--- directory is not there (one outside a container's view) is passed by.
local function cgroup_available(): integer?
  local text = fanout.cgroup
  if text == nil then
    -- A test that says what meminfo has says all the memory there is.
    if fanout.meminfo ~= nil then return nil end
    local read, _ = Fs.read("/proc/self/cgroup")
    text = read
  end
  local least: integer? = nil
  for line in (text or ""):gmatch("[^\n]+") do
    local controllers, path = line:match("^%d+:([^:]*):(/.*)$")
    local dir: string? = nil
    if controllers == "" then
      -- v2 is mounted at the root only where the root says its controllers: a hybrid host mounts it elsewhere,
      -- with no memory controller, and its v1 line says the limit.
      local unified, _ = Fs.status(fanout.cgroup_root .. "/cgroup.controllers")
      if unified ~= nil and unified.exists then dir = fanout.cgroup_root end
    elseif controllers ~= nil then
      if ("," .. controllers .. ","):find(",memory,", 1, true) ~= nil then
        dir = fanout.cgroup_root .. "/" .. controllers
      end
    end
    if dir ~= nil and path ~= nil then
      local at = path:gsub("/+$", "")
      while true do
        local here = cgroup_room(dir .. at, controllers == "")
        if here ~= nil and (least == nil or here < least) then least = here end
        if at == "" then break end
        at = at:match("^(.*)/[^/]*$") or ""
      end
    end
  end
  return least
end

--- The memory available to this process, in bytes, nil where nothing
--- says: the least of what the host has available and what its control
--- groups have room for.
local function available(): integer?
  local host = host_available()
  local group = cgroup_available()
  if host == nil then return group end
  if group == nil then return host end
  return math.min(host, group)
end

--- How many copies of `each` bytes the host has room for: `unmeasured`
--- where it does not say what it has.
local function room(each: integer): integer
  local bytes = available()
  if bytes == nil then return unmeasured end
  return bytes // each
end

--- How many copies do `count` pieces of work on `processors`, each copy
--- holding `each` bytes: none below two, since one copy is no quicker
--- than the process itself; no more than the host has memory for; and no
--- more than COSMIC_COMPILE_COPIES asks for. `bound` stands in for those
--- last two, for a test. `least`, when given, stands in for
--- [`fanout.least`], for pieces each worth a copy of its own.
function fanout.copies(count: integer, processors: integer, each: integer, bound?: integer, least?: integer): integer
  local wanted = math.min(processors, fanout.most, bound or math.min(asked(), room(each)), count // (least or fanout.least))
  return if wanted < 2 then 0 else wanted end
end

--- How long the process waits between two looks at its copies.
local look_ns <const> = 20 * 1000000

--- Runs `work` in `copies` copies of this process, forked after a full
--- collect, each given its number from 1, and waits for them all. A copy ends well where `work` returns; one
--- that raises, that could not be forked, or that was ended did not.
--- `watch`, when given, is called while the copies run, some fifty times
--- a second, and once more when they have all ended: what a copy leaves
--- for the process to read as it goes is read there.
function fanout.run(copies: integer, work: function(copy: integer), watch?: function()): fanout.Ran
  local pids: mut {integer:integer} = {}
  -- Garbage the process holds when it forks is held in each copy too: collected first, the process and its copies
  -- each start that much smaller.
  if copies > 0 then collectgarbage("collect") end
  for copy = 1, copies do
    local pid, _ = process.fork(false)
    if pid == nil then break end
    if pid == 0 then
      -- A copy opens what it reads: a connection the process opened is the process's alone.
      Sqlite.disown()
      local done = false
      match pcall(work, copy) do
      | (true) then done = true
      | (false, _) then done = false
      end
      sys.exit(if done then 0 else 1 end)
    end
    pids[copy] = pid
  end
  local ended: mut {integer:boolean} = {}
  local running = 0
  for copy = 1, copies do
    ended[copy] = false
    if pids[copy] ~= nil then running = running + 1 end
  end
  local started = Clock.monotonic_ns()
  local late = 0
  while running > 0 do
    local out_of_patience = Clock.monotonic_ns() - started > fanout.patience_ns
    for copy = 1, copies do
      local pid = pids[copy]
      if pid ~= nil then
        -- Looked at before it is ended: a copy that ended in time is told as it ended, however late the look.
        local status, _ = process.waitpid(pid, true)
        local over = false
        if status ~= nil and status.pid ~= pid and out_of_patience then
          -- Ended and then waited for, so no copy outlives the call.
          local _, _ = sys.kill(pid, sys.SIGKILL)
          status, _ = process.waitpid(pid, false)
          late = late + 1
          over = true
        end
        if status == nil or status.pid == pid then
          ended[copy] = not over and status ~= nil and status.code == 0
          if ended[copy] == true then fanout.ended_well = fanout.ended_well + 1 end
          pids[copy] = nil
          running = running - 1
        end
      end
    end
    if watch ~= nil then watch() end
    if running > 0 then local _, _ = sys.nanosleep(look_ns) end
  end
  return { ended = ended, late = late }
end

return fanout
