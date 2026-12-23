--- Steps of the tree's own fakes that only cosmic's tests use, kept out of the public [`cosmic.fake.steps`]: each
--- reads or does what a test of the tree's own sandbox checks from inside a child, and ends as a step of
--- [`cosmic.fake.steps`] does.

local Fs = require("cosmic.fs")
local Steps = require("cosmic.fake.steps")
local String = require("cosmic.string")
local sys = require("cosmic.sys")

local record steps_fixture
end

--- The line of /proc/self/status that field `name` starts, to stdout.
function steps_fixture.status_field(name: string): integer?
  local status, trouble = Fs.read("/proc/self/status")
  if status == nil then return Steps.fail("/proc/self/status", tostring(trouble)) end
  for line in status:gmatch("[^\n]+") do
    if String.starts_with(line, name .. ":") then return Steps.print(line) end
  end
  return Steps.fail("status-field", "no " .. name)
end

--- `sockets <n>`, the descriptors 3 to 1023 open on a socket, to stdout.
function steps_fixture.sockets_open(): integer?
  local count = 0
  for fd = 3, 1023 do
    -- fstat raises for the retained artifact descriptor, which is no socket.
    local ok, stat = pcall(function(): sys.Stat?
      local got, _ = sys.fstat(fd)
      return got
    end)
    if ok and stat ~= nil and (stat.mode & 0xF000) == 0xC000 then count = count + 1 end
  end
  return Steps.print("sockets " .. tostring(count))
end

--- Swaps the names of `a` and `b` with each other, without end.
function steps_fixture.flip(a: string, b: string): integer
  while true do
    local _, _ = sys.rename(a, a .. ".t")
    local _, _ = sys.rename(b, a)
    local _, _ = sys.rename(a .. ".t", b)
  end
end

return steps_fixture
