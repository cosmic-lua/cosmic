--- Per-sandbox cgroup management for [`cosmic.child`] when a policy limits combined resource use across processes
--- (`limits.memory_bytes`, `limits.cpu_percent`). Use [`cosmic.child`].

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")

--- Where Linux has its cgroups mounted.
local ROOT <const> = "/sys/fs/cgroup"

--- A cgroup made for one start.
local record Made
  --- Its directory.
  path: string
  --- Open write descriptor for cgroup.procs, so the child joins the cgroup before running anything.
  procs: integer
end

local record Cgroup
  type Made = Made
end

--- Returns the cgroup controllers required by `limits`, or an empty list if no cgroup is needed.
function Cgroup.controllers(limits?: Sandbox.Limits): {string}
  local given = limits or {}
  local needed: mut {string} = {}
  if given.memory_bytes ~= nil then needed[#needed + 1] = "memory" end
  if given.cpu_percent ~= nil then needed[#needed + 1] = "cpu" end
  return needed
end

--- Returns the version 2 cgroup mount points found in `mountinfo` (the text of /proc/self/mountinfo). Always includes
--- [`ROOT`] and each other mount point, because one bound elsewhere shows the same files.
function Cgroup.mounts(mountinfo: string): {string}
  local points: mut {string} = { ROOT }
  for line in mountinfo:gmatch("[^\n]+") do
    local point = line:match("^%S+ %S+ %S+ %S+ (%S+) .* %- cgroup2 ")
    if point ~= nil then
      points[#points + 1] = point:gsub("\\(%d%d%d)", function(octal: string): string
        return string.char(tonumber(octal, 8)!)
      end)
    end
  end
  return points
end

--- Returns an error message if a write grant on host `path` overlaps any cgroup mount in `points`, or "". A program
--- that can write cgroup files could raise its own limits.
function Cgroup.reached(path: string, points: {string}): string
  local real, _ = sys.realpath(path)
  local at = (real or path):gsub("/+$", "") .. "/"
  for _, point in ipairs(points) do
    local held = point .. "/"
    if held:sub(1, #at) == at or at:sub(1, #held) == held then
      return "a grant to write " .. path .. " reaches the cgroups at " .. point .. ", where the program could " ..
        "raise its own limits.memory_bytes or limits.cpu_percent: grant less than that directory"
    end
  end
  return ""
end

--- Returns the parent directory of this process's cgroup (parsed from /proc/self/cgroup `line`) for creating sibling
--- sandbox cgroups, or nil and a reason it cannot be used. A cgroup with processes cannot delegate controllers to
--- child cgroups, so a sandbox cgroup must be a sibling of this process's cgroup. Direct children of a systemd slice
--- are managed by systemd, which may remove controllers at any time and drop the limit.
function Cgroup.beside(line: string): string?, string
  local own = line:match("^0::(/[^\n]*)") or line:match("\n0::(/[^\n]*)")
  if own == nil then return nil, "this process is in no cgroup of version 2" end
  if own == "/" then return nil, "this process is in the topmost cgroup it can see" end
  if own:find("/..", 1, true) ~= nil then
    return nil, "this process's cgroup is outside the ones it can see"
  end
  local above = own:match("^(.*)/[^/]+$") or ""
  if above:find("%.slice$") ~= nil then
    return nil, "the cgroup above this process's, " .. above .. ", is systemd's own"
  end
  return ROOT .. above, ""
end

--- Writes `value` to control file `path` and returns "" on success or an error message. Opens without O_CREAT so it
--- never creates a control file.
local function put(path: string, value: string): string
  local fd, why = sys.open(path, sys.O_WRONLY)
  if fd == nil then return path .. ": " .. why end
  local wrote, trouble = sys.write(fd, value)
  local _, _ = sys.close(fd)
  if wrote == nil then return path .. ": " .. trouble end
  return ""
end

--- Whether there is a file at `path`.
local function there(path: string): boolean
  local status, _ = Fs.status(path)
  return status ~= nil and status.exists
end

--- Whether the controller list `text` contains `name`.
local function lists(text: string, name: string): boolean
  return (" " .. text:gsub("%s+", " ") .. " "):find(" " .. name .. " ", 1, true) ~= nil
end

--- Enables each controller in `needed` for child cgroups of `dir`, returning "" or an error message.
local function enable(dir: string, needed: {string}): string
  local file = dir .. "/cgroup.subtree_control"
  for _, name in ipairs(needed) do
    local text, why = Fs.read(file)
    if text == nil then return tostring(why) end
    if not lists(text, name) then
      local trouble = put(file, "+" .. name)
      if trouble ~= "" then return "the " .. name .. " controller: " .. trouble end
    end
  end
  return ""
end

--- Kills every process in cgroup `path` with SIGKILL and lifts its CPU limit so exiting is not throttled.
function Cgroup.kill(path: string)
  local _ = put(path .. "/cgroup.kill", "1")
  if there(path .. "/cpu.max") then local _ = put(path .. "/cpu.max", "max 100000") end
end

--- Removes cgroup `path`, returning "" when gone or an error message (EBUSY while a process is still exiting).
function Cgroup.remove(path: string): string
  local gone, why, errno = sys.rmdir(path)
  if gone or errno == sys.ENOENT then return "" end
  return why
end

--- Minimum memory limit while a child starts. Before exec, the child shares this process's memory, so an OOM kill on
--- the child would also kill this process.
local STARTING <const> = 256 << 20

--- Prepares the new cgroup `path` for startup under `limits`, returning "" or an error message. [`Cgroup.hold`]
--- applies the actual limits after exec.
local function ready(path: string, limits: Sandbox.Limits): string
  local memory = limits.memory_bytes
  if memory == nil then return "" end
  local why = put(path .. "/memory.max", tostring(math.max(memory, STARTING)))
  if why ~= "" then return why end
  -- Swap would hold what is past the limit.
  if there(path .. "/memory.swap.max") then
    why = put(path .. "/memory.swap.max", "0")
  elseif there("/proc/swaps") then
    -- Its first line is a header.
    local swaps, swaps_why = Fs.read("/proc/swaps")
    if swaps == nil then return tostring(swaps_why) end
    if swaps:find("\n[^\n]") ~= nil then
      why = "the kernel has no memory.swap.max, and this host swaps"
    end
  end
  if why ~= "" then return why end
  -- Kill the whole sandbox on OOM, not just one process.
  return put(path .. "/memory.oom.group", "1")
end

--- Applies `limits` to cgroup `path` after the child executes its program, returning "" or an error message. Excess
--- memory already in use is reclaimed or triggers OOM.
function Cgroup.hold(path: string, limits: Sandbox.Limits): string
  local memory, cpu = limits.memory_bytes, limits.cpu_percent
  if memory ~= nil then
    local why = put(path .. "/memory.max", tostring(memory))
    if why ~= "" then return why end
  end
  if cpu ~= nil then return put(path .. "/cpu.max", tostring(cpu * 1000) .. " 100000") end
  return ""
end

--- How many cgroups this process has made, which names the next.
local made = 0

--- Creates a cgroup for [`Cgroup.hold`] to apply `limits` to, or returns nil and a reason
--- (`limits.memory_bytes: ...`).
function Cgroup.make(limits: Sandbox.Limits): Made?, string
  local function refused(why: string): nil, string
    return nil, "limits." .. (if limits.memory_bytes ~= nil then "memory_bytes" else "cpu_percent" end) ..
      " needs a sandbox cgroup, which this process cannot create: " .. why ..
      ". Run this program in a cgroup beneath one it may write, on Linux 5.14 or later, as " ..
      "`systemd-run --user --pipe -p Delegate=yes -p DelegateSubgroup=main PROGRAM` does"
  end
  local line, line_why = Fs.read("/proc/self/cgroup")
  if line == nil then return refused(tostring(line_why)) end
  local dir, dir_why = Cgroup.beside(line)
  if dir == nil then return refused(dir_why) end
  -- The kernel only allows moving a process between cgroups under a common ancestor whose cgroup.procs the mover can
  -- write.
  local above, above_why = sys.open(dir .. "/cgroup.procs", sys.O_WRONLY)
  if above == nil then return refused(dir .. "/cgroup.procs: " .. above_why) end
  local _, _ = sys.close(above)
  local trouble = enable(dir, Cgroup.controllers(limits))
  if trouble ~= "" then return refused(trouble) end
  local path = ""
  repeat
    made = made + 1
    path = dir .. "/cosmic-" .. tostring(sys.getpid()) .. "-" .. tostring(made)
    local placed, why, errno = sys.mkdir(path, 0x1ed)
    if not placed and errno ~= sys.EEXIST then return refused(path .. ": " .. why) end
  until placed
  trouble = ready(path, limits)
  if trouble == "" and not there(path .. "/cgroup.kill") then
    trouble = "the kernel has no cgroup.kill"
  end
  local procs: integer? = nil
  if trouble == "" then
    local fd, why = sys.open(path .. "/cgroup.procs", sys.O_WRONLY)
    procs = fd
    if fd == nil then trouble = path .. "/cgroup.procs: " .. why end
  end
  if procs == nil then
    local _ = Cgroup.remove(path)
    return refused(trouble)
  end
  return { path = path, procs = procs }, ""
end

return Cgroup
