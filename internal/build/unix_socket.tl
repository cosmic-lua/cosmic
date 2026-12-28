--- Checks whether the running process can create a unix socket, for tests that use unix sockets. A worker started
--- under the policy path can create one only if Landlock ABI 9 distinguishes a granted socket from another, or if its
--- root exposes no host directory. Below ABI 9, every process the worker starts inherits its filter, so no child
--- process can create a unix socket either, regardless of its root.
---
--- A worker whose module declares nothing that binds a host directory gets such a root (`own_scratch` in
--- [`internal.build.test_sandbox`]: its scratch directory is on the sandbox's own tmpfs, and the tree and store are
--- files). With `loopback` declared, it also gets its own network namespace. A module that binds a host directory has
--- its socket-file tests skipped in that case, listing the bound directories. A module that does not declare
--- `loopback` has those tests fail.

local type _net = require("cosmic.net")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

local record unix_socket
end

--- The result of attempting to open a listener.
local record Probe
  --- Whether the listener was made (and closed again).
  made: boolean
  --- Whether the failure was a refusal (EPERM, the filter's errno), not any other.
  refused: boolean
  --- The error message from the failed listen, or "" if the listener was created.
  why: string
end

--- Tries to open and close a unix listener at a socket file in `dir`. Uses the raw socket table because its `listen`
--- returns an errno, which [`Net.listen`]'s error message does not expose.
local function listens(dir: string): Probe
  local listener, why, errno = require("internal.cosmic.socket").listen({ kind = "unix", path = dir .. "/unix-probe.sock" }, 1)
  if listener == nil then
    return { made = false, refused = errno == sys.EPERM, why = tostring(why) }
  end
  local _, _ = listener:close()
  return { made = true, refused = false, why = "" }
end

--- Returns the host directories bound into the running process's root, by mount point, from its mount table. These
--- bindings prevent a worker from creating a unix socket below Landlock ABI 9. The root, the sandbox's own /proc, and
--- its own /tmp are not host directories.
local function bound_directories(): {string}
  local table_text, _ = Fs.read("/proc/self/mountinfo")
  local found: mut {string} = {}
  for line in (table_text or ""):gmatch("[^\n]+") do
    -- The fifth field is the mount point.
    local point = line:match("^%S+ %S+ %S+ %S+ (%S+)")
    local fstype = line:match(" %- (%S+)")
    if point ~= nil and point ~= "/" and point ~= "/tmp" and point ~= "/proc" and
        fstype ~= "proc" then
      local there, _ = sys.stat(point)
      if there ~= nil and there.kind == "dir" then found[#found + 1] = point end
    end
  end
  table.sort(found)
  return found
end

--- Tries to open and close a TCP listener on loopback. A worker's filter refuses this if its module does not declare
--- `loopback`.
local function listens_inet(): Probe
  local listener, why, errno = require("internal.cosmic.socket").listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1)
  if listener == nil then
    return { made = false, refused = errno == sys.EPERM, why = tostring(why) }
  end
  local _, _ = listener:close()
  return { made = true, refused = false, why = "" }
end

--- Returns the reason the process cannot create a unix socket in `dir`, or nil if it can. Only a refused listen
--- (EPERM, the filter's errno) counts as a refusal, because the seccomp filter of a policy without a `u` grant
--- refuses `socket`. Any other failure returns nil so the test fails on it. The reason lists the directories bound
--- into the worker's root by its module's [`Test.policy`]: the profile "system", the program, a directory among its
--- grants, a host cache, or a private `noexec` scratch.
function unix_socket.refusal(dir: string): string?
  local tried = listens(dir)
  if not tried.refused then return nil end
  local reasons: mut {string} = {}
  local inet = listens_inet()
  if inet.refused then
    reasons[#reasons + 1] = "its module declares no `loopback`, so it has no network namespace of " ..
      "its own, which a unix socket needs to be held"
  end
  local directories = bound_directories()
  if #directories > 0 then
    reasons[#reasons + 1] = "its root binds the host directories " .. table.concat(directories, ", ") ..
      ", which only Landlock ABI 9 can hold a unix socket beside (a `system`, `tool`, host cache, " ..
      "`noexec` or directory `reads`/`host` declaration puts one there)"
  end
  if #reasons == 0 then reasons[1] = "its root is not one a unix socket is held in" end
  return "the worker cannot make a unix socket (" .. tried.why .. "): " .. table.concat(reasons, "; ")
end

--- Skips the running test with [`Test.skip`] if the process cannot create a unix socket in `dir`
--- ([`unix_socket.refusal`]), and returns if it can. If a TCP listener is also refused, the module's own policy lacks
--- `loopback`: a host that refuses TCP listeners skips a module that declares `loopback` before a worker starts. In
--- that case, this function fails the test with the refusal reason, because skipping would leave the test unrun on
--- every host. Like every helper that skips a test, it relies on [`Test.skip`] raising under a runner so nothing
--- after it runs. Running outside a runner is unsupported; [`Test.skip`] returns there and the test continues. `dir`
--- is a directory where the process can create a socket file.
function unix_socket.skip_if_refused(dir: string)
  local why = unix_socket.refusal(dir)
  if why == nil then return end
  if listens_inet().refused then error(why, 2) end
  Test.skip(why)
end

return unix_socket
