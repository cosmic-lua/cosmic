--- What a child that ran out of time, and every process under it, were doing, written beside its logs before it is
--- ended: a fixture whose run timed out then says where it stalled, not only that it did. On macOS each process is
--- sampled (`sample`); on Linux each one's state, wait channel, system call and kernel stack are read from /proc. The
--- sample is best effort: a step that fails is named in it, and nothing raises.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record StackSample
end

--- How long one process is sampled on macOS, and how long a command of the sample may run.
local sample_seconds <const> = 2
local command_timeout_ns <const> = Clock.seconds(20)
--- The most processes sampled one by one: the rest are listed only.
local most_sampled <const> = 8
--- The most time the sample takes, in nanoseconds, after which the rest are listed only: the child still runs as it
--- is sampled, and the step that waits for it has a bound of its own.
local budget_ns <const> = Clock.seconds(30)

--- The stdout of `argv`, or a line that says why there is none.
local function captured(argv: {string}): string
  local result, why = Child.run(argv, { timeout_ns = command_timeout_ns, stdout = "capture", stderr = "capture" })
  if result == nil then return "(" .. table.concat(argv, " ") .. ": " .. tostring(why) .. ")\n" end
  local out = result.stdout or ""
  if not result.ok then
    out = out .. "(" .. table.concat(argv, " ") .. ": exit " .. tostring(result.code) .. ", signal " ..
      tostring(result.signal) .. ")\n" .. (result.stderr or "")
  end
  return out
end

--- Every process on Linux, a line each (`pid ppid pgid state command`), read from /proc: no host program is needed, and
--- a minimal image's `ps` (busybox) takes other options than procps does. A process that ends as it is read is left out.
local function proc_listing(): string
  local names, why = Fs.list("/proc")
  if names == nil then return "(/proc: " .. tostring(why) .. ")\n" end
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    if name:match("^%d+$") ~= nil then
      local stat, _ = Fs.read("/proc/" .. name .. "/stat")
      -- `pid (comm) state ppid pgid ...`: comm may hold spaces and parens, so read from its last paren.
      local state, ppid, pgid = (stat or ""):match("%)%s+(%S+)%s+(%d+)%s+(%d+)")
      if state ~= nil then
        local cmdline, _ = Fs.read("/proc/" .. name .. "/cmdline")
        local command = ((cmdline or ""):gsub("%z", " "):gsub("%s+$", ""))
        if command == "" then command = (stat or ""):match("%((.*)%)") or "" end
        lines[#lines + 1] = name .. " " .. ppid! .. " " .. pgid! .. " " .. state .. " " .. command .. "\n"
      end
    end
  end
  return table.concat(lines)
end

--- Every process, a line each with the pid first and the parent second: from /proc on Linux, else `ps`.
function StackSample.listing(darwin: boolean): string
  if not darwin then return proc_listing() end
  return captured({ "/usr/bin/env", "ps", "-A", "-o", "pid=,ppid=,pgid=,stat=,etime=,time=,command=" })
end

--- `root` and every process under it, by the parent each line of `listing` (`pid ppid ...`) names, `root` first.
function StackSample.descendants(listing: string, root: integer): {integer}
  local children: mut {integer: mut {integer}} = {}
  for line in listing:gmatch("[^\n]+") do
    local pid_text, parent_text = line:match("^%s*(%d+)%s+(%d+)")
    local pid, parent = math.tointeger(tonumber(pid_text or "")), math.tointeger(tonumber(parent_text or ""))
    if pid ~= nil and parent ~= nil then
      local list = children[parent] or {}
      list[#list + 1] = pid
      children[parent] = list
    end
  end
  local out: mut {integer} = {}
  local seen: mut {integer: boolean} = {}
  local stack: mut {integer} = { root }
  while #stack > 0 do
    local pid = assert(stack[#stack])
    stack[#stack] = nil
    if seen[pid] ~= true then
      seen[pid] = true
      out[#out + 1] = pid
      local under = children[pid] or {}
      for k = #under, 1, -1 do
        stack[#stack + 1] = assert(under[k])
      end
    end
  end
  return out
end

--- What /proc says process `pid` is doing.
local function linux_state(pid: integer): string
  local parts: mut {string} = {}
  for _, name in ipairs({ "wchan", "syscall", "stack" }) do
    local text, why = Fs.read("/proc/" .. tostring(pid) .. "/" .. name)
    parts[#parts + 1] = name .. ": " .. (if text ~= nil then text else "(" .. tostring(why) .. ")" end)
  end
  local status, _ = Fs.read("/proc/" .. tostring(pid) .. "/status")
  for line in (status or ""):gmatch("[^\n]+") do
    if line:match("^State:") ~= nil or line:match("^Threads:") ~= nil or line:match("^VmRSS:") ~= nil then
      parts[#parts + 1] = line
    end
  end
  return table.concat(parts, "\n") .. "\n"
end

local function written(path: string, label: string, pid: integer)
  local began = Clock.monotonic_ns()
  local names, _ = sys.uname()
  local darwin = names ~= nil and names.sysname == "Darwin"
  local listing = StackSample.listing(darwin)
  local pids = StackSample.descendants(listing, pid)
  local parts: mut {string} = { label .. ": timed out; the processes under pid " .. tostring(pid) .. ":\n" }
  local mine: mut {integer: boolean} = {}
  for _, one in ipairs(pids) do
    mine[one] = true
  end
  for line in listing:gmatch("[^\n]+") do
    local found = math.tointeger(tonumber(line:match("^%s*(%d+)") or ""))
    if found ~= nil and mine[found] == true then parts[#parts + 1] = line .. "\n" end
  end
  for position, one in ipairs(pids) do
    if position > most_sampled then break end
    if Clock.monotonic_ns() - began > budget_ns then
      parts[#parts + 1] = "\n(the rest are listed only: the sample took its " .. tostring(budget_ns // 1000000000) ..
        " s)\n"
      break
    end
    parts[#parts + 1] = "\n== pid " .. tostring(one) .. "\n"
    if darwin then
      parts[#parts + 1] = captured({ "/usr/bin/sample", tostring(one), tostring(sample_seconds), "-mayDie" })
    else
      parts[#parts + 1] = linux_state(one)
    end
  end
  local _, _ = Fs.write(path, table.concat(parts))
end

--- Writes the sample of the child `pid`, named `label`, to `path`. It never raises: a sample that fails says why in
--- `path`, so that the caller goes on to end the child.
function StackSample.write(path: string, label: string, pid: integer)
  local ok, why = pcall(written, path, label, pid)
  if not ok then
    local _, _ = Fs.write(path, label .. ": timed out; the sample failed: " .. tostring(why) .. "\n")
  end
end

return StackSample
