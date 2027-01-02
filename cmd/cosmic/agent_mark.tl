--- On macOS, the mark by which `cosmic agent` finds and ends the processes that its commands left running
--- ([`AgentMark.mark_run`]).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local String = require("cosmic.string")
local Sandbox = require("cosmic.sandbox")
local AgentRun = require("cmd.cosmic.agent_run")
local type Run = AgentRun.Run

--- A run's mark, the file of its name, and the descriptor that holds the
--- file locked.
local record Marked
  mark: string
  file: string
  lock: integer
end

local record AgentMark
end

--- Acquires the lock for marks in `locks`. A run holds this lock while creating a mark or ending leftover marks, so
--- it does not skip a mark another run is ending or end one not yet locked. Returns the descriptor to close, or nil
--- and a reason on failure.
local function marks_guard(locks: string): integer?, string
  local path = locks .. "/marks.lock"
  local guard, why = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x180)
  if guard == nil then return nil, path .. ": " .. tostring(why) end
  local waited, wait_why = sys.flock(guard, "exclusive", 30000)
  if waited then return guard, "" end
  local _, _ = sys.close(guard)
  return nil, path .. ": " .. tostring(wait_why)
end

--- Ends processes for marks in `locks` that no live run holds. Each run keeps a locked file named for its mark while
--- alive, so a file remains if a run is killed or fails to finish. Returns lines describing what was ended, or nil
--- and a reason if processes cannot be ended or the lock cannot be acquired.
local function end_left_marks(locks: string): {string}?, string
  local guard, guard_why = marks_guard(locks)
  if guard == nil then return nil, guard_why end
  local said: mut {string} = {}
  local names, _ = Fs.list(locks)
  for _, mark in ipairs(names or {}) do
    local path = locks .. "/" .. mark
    local fd: integer? = nil
    if Sandbox.is_mark(mark) then
      local opened, _ = sys.open(path, sys.O_RDWR)
      fd = opened
    end
    if fd ~= nil then
      local alone, _ = sys.flock(fd, "exclusive", 0)
      if alone then
        local ended, why = Sandbox.end_marked(mark)
        if ended == nil then
          local _, _ = sys.close(fd)
          local _, _ = sys.close(guard)
          return nil, "could not end all processes from an earlier run: " .. tostring(why) ..
            "; restart the machine, or end the processes started under the sandbox"
        end
        if ended > 0 then
          said[#said + 1] = "ended " .. String.counted(ended, "process", "processes") ..
            " an earlier run left running"
        end
        local _, _ = Fs.remove(path)
      end
      local _, _ = sys.close(fd)
    end
  end
  local _, _ = sys.close(guard)
  return said, ""
end

--- Creates a new mark for this run and its locked file in `locks`. Returns nil and a reason on failure.
local function new_mark(locks: string): Marked?, string
  local mark, why = Sandbox.mark()
  if mark == nil then return nil, tostring(why) end
  local guard, guard_why = marks_guard(locks)
  if guard == nil then return nil, guard_why end
  local file = locks .. "/" .. mark
  local fd, open_why = sys.open(file, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x180)
  local locked, why_not = false, tostring(open_why)
  if fd ~= nil then
    local alone, lock_why = sys.flock(fd, "exclusive", 0)
    locked, why_not = alone, tostring(lock_why)
  end
  local _, _ = sys.close(guard)
  if fd ~= nil and locked then return { mark = mark, file = file, lock = fd }, "" end
  if fd ~= nil then
    local _, _ = sys.close(fd)
    local _, _ = Fs.remove(file)
  end
  return nil, file .. ": " .. why_not
end

--- Marks a run on macOS, where commands and MCP servers can leave processes because no namespace ends them. Processes
--- left by a command under --sandbox off or by an unmarked server ([`AgentMcp.unmarked`]) stay. Reports an error if
--- the mark cannot be created or an earlier run's processes cannot be ended. Returns false when the run cannot
--- continue (as when --sandbox `mode` is "write"). Otherwise continues and leaves remaining processes as they are.
function AgentMark.mark_run(r: Run, mode: string): boolean
  if not Sandbox.on_macos() then return true end
  local why = ""
  local data, data_why = Fs.data_dir("cosmic", { environment = r.environment })
  if data == nil then
    why = "no data directory: " .. tostring(data_why)
  else
    local locks = data .. "/agent"
    local made, made_why = Fs.mkdirs(locks, 0x1c0)
    if not made then
      why = locks .. ": " .. tostring(made_why)
    else
      local said, left_why = end_left_marks(locks)
      for _, line in ipairs(said or {}) do
        r.complain(line)
      end
      if said == nil then
        r.complain(left_why)
        if mode == "write" then return false end
      end
      local marked, mark_why = new_mark(locks)
      if marked ~= nil then
        r.mark, r.mark_file, r.mark_lock = marked.mark, marked.file, marked.lock
        return true
      end
      why = mark_why
    end
  end
  if mode == "write" then
    r.complain("cannot start under --sandbox write because processes left behind would not be ended: " .. why)
    return false
  end
  r.complain("sandboxed processes that are left behind are not ended with the run: " .. why)
  return true
end

return AgentMark
