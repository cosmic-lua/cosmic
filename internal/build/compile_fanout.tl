--- Runs work in forked copies of this process, each on its own processor. Builds with many sources to parse or
--- modules to compile use this ([`internal.build.shared_compiles`]'s `fan` and `fan_parses`, which define what each
--- copy does), as does a boot compiling the build's own modules ([`internal.build.seed`]'s `ahead`).
---
--- [`fanout.run`] forks the process `copies` times and runs `work` in each copy. Each copy exits with [`sys.exit`]
--- without closing handles, so a copy never writes to handles the parent held when it forked, including database
--- handles. A copy that uses a connection the parent opened raises ([`Sqlite.disown`]). Each copy leaves its results
--- in a file of its own. If the process cannot be forked (another thread is running, which on macOS the C library may
--- have started itself, or a signal guard is open), no copy runs and the caller does the work itself. If a copy is
--- still running after [`fanout.patience_ns`], it is killed and the caller does its work instead.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")

local record fanout
  --- The minimum number of work items required per forked copy. Each copy repeats work shared across items, so a
  --- caller with few items is faster without forking.
  mut least: integer
  --- The maximum number of copies, regardless of processor count.
  mut most: integer
  --- Override text for /proc/meminfo, used in tests so they do not depend on the host's free memory.
  mut meminfo: string?
  --- Override text for /proc/self/cgroup, used in tests to specify the control groups whose memory limits bound the
  --- process. If only [`fanout.meminfo`] is set, no control group is read.
  mut cgroup: string?
  --- Where the control group file systems are mounted: /sys/fs/cgroup,
  --- or a test's own tree of them.
  mut cgroup_root: string
  --- The maximum time to wait for the copies of one [`fanout.run`]. The 1200 compiles of cosmic's own tree take one
  --- process under a minute on a four-core host ([`internal.build.shared_compiles`]'s `fan`), so a copy still running
  --- after this has hung and waiting longer would hold the build indefinitely.
  mut patience_ns: integer
  --- The total number of copies across every [`fanout.run`] of this process that ended normally. Tests read this to
  --- verify that copies did the work when running in-process would produce the same result.
  mut ended_well: integer

  --- Result of [`fanout.run`]: whether each copy ended normally (keyed by copy number) and how many copies were
  --- killed for running past `patience_ns`.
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

--- Returns the maximum number of copies requested by COSMIC_COMPILE_COPIES: a count, with `0` or `1` disabling
--- forking so the build compiles in one process. Returns `most` if unset or not a valid count.
local function asked(): integer
  local count = math.tointeger(tonumber(Env.get("COSMIC_COMPILE_COPIES") or ""))
  if count == nil or count < 0 then return fanout.most end
  return count
end

--- The maximum number of copies when the host does not report available memory (neither /proc/meminfo nor the kernel
--- reports it): four of a build's largest copies, 768 MB each, take 3 GB, which fits on a 4 GB host.
local unmeasured <const> = 4

--- Returns the memory the host reports as available, in bytes, or nil if unavailable. Uses [`fanout.meminfo`] if set;
--- otherwise reads /proc/meminfo's MemAvailable (the kernel's estimate) on Linux, or falls back to
--- [`sys.memory_available`] when that file is missing (such as in a sandbox's /proc or on macOS).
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

--- Returns the integer stored in a control group file, or nil if the file is missing or holds no integer (such as
--- "max", meaning no limit).
local function cgroup_integer(path: string): integer?
  local text, _ = Fs.read(path)
  return math.tointeger(tonumber((text or ""):match("^%s*(%d+)")))
end

--- Returns the byte count for `key` in a control group's memory.stat, or 0 if absent.
local function cgroup_stat(dir: string, key: string): integer
  local text, _ = Fs.read(dir .. "/memory.stat")
  return math.tointeger(tonumber(("\n" .. (text or "")):match("\n" .. key .. " (%d+)"))) or 0
end

--- A v1 limit at or past this is no limit: the kernel's "unlimited" is
--- the largest page-aligned 64-bit count.
local unlimited <const> = 1 << 60

--- Returns the available memory under a control group directory's limit, or nil if it sets no limit. This is the
--- limit minus what its processes use, excluding reclaimable page cache (inactive files). A v2 group reports these in
--- memory.max, memory.current and inactive_file; a v1 group uses memory.limit_in_bytes, memory.usage_in_bytes and
--- total_inactive_file. For a v2 group, memory.high is used as the limit when it is below memory.max, because past
--- memory.high the kernel throttles the group with reclaim stalls and copies sized to memory.max thrash.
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

--- Returns the smallest available memory across this process's control groups, from its own group up to the root of
--- each hierarchy, or nil if none limits memory. A host's MemAvailable does not reflect a container's limit, and
--- forking past that limit kills the build or freezes the container. /proc/self/cgroup lists the groups ("0::/path"
--- in v2, "N:memory:/path" in v1) under [`fanout.cgroup_root`]. Groups whose directory is missing (outside a
--- container's view) are skipped.
local function cgroup_available(): integer?
  local text = fanout.cgroup
  if text == nil then
    -- A test that sets meminfo specifies all available memory, so ignore control groups.
    if fanout.meminfo ~= nil then return nil end
    local read, _ = Fs.read("/proc/self/cgroup")
    text = read
  end
  local least: integer? = nil
  for line in (text or ""):gmatch("[^\n]+") do
    local controllers, path = line:match("^%d+:([^:]*):(/.*)$")
    local dir: string? = nil
    if controllers == "" then
      -- v2 is mounted at the root only when the root lists its controllers; a hybrid host mounts it elsewhere without
      -- a memory controller, and its v1 line gives the limit.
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

--- Returns the memory available to this process, in bytes, or nil if unknown: the smaller of what the host has
--- available and what its control groups allow.
local function available(): integer?
  local host = host_available()
  local group = cgroup_available()
  if host == nil then return group end
  if group == nil then return host end
  return math.min(host, group)
end

--- Returns how many copies of `each` bytes fit in available memory, or `unmeasured` if available memory is unknown.
local function room(each: integer): integer
  local bytes = available()
  if bytes == nil then return unmeasured end
  return bytes // each
end

--- Returns the number of copies for `count` pieces of work on `processors`, with each copy holding `each` bytes.
--- Returns 0 if the result is below two, because one copy is no quicker than the process itself. The result is no
--- more than the host has memory for and no more than COSMIC_COMPILE_COPIES asks for. `bound` replaces those last two
--- limits, for a test. When given, `least` replaces [`fanout.least`], for pieces each worth a copy of its own.
function fanout.copies(count: integer, processors: integer, each: integer, bound?: integer, least?: integer): integer
  local wanted = math.min(processors, fanout.most, bound or math.min(asked(), room(each)), count // (least or fanout.least))
  return if wanted < 2 then 0 else wanted end
end

--- How long the process waits between two looks at its copies.
local look_ns <const> = 20 * 1000000

--- Runs `work` in `copies` forked copies of this process after a full garbage collection, passing each copy its
--- 1-based number, and waits for all of them. A copy ends normally if `work` returns; a copy that raises, could not
--- be forked, or was killed does not. When given, `watch` is called about fifty times a second while copies run, and
--- once more after all copies have ended, to read output that copies leave as they go.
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
      local done, _ = pcall(work, copy)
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
        -- Check status before killing: a copy that finished in time is recorded as finished, however late the check
        -- runs.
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
