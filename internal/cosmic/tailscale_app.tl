--- Whether Tailscale's standalone macOS app is what holds the port its
--- proof names, where the kernel does not say. macOS 27 shows a program no
--- other process's connections, so [`cosmic.net.Conn`]'s `peer_user` fails
--- ESRCH for them, and it shows macOS's own netstat none either where such a
--- program started it.
---
--- The app's system extension runs as root from a directory that root alone
--- writes in. It binds its port as it starts, writes the port to a link of
--- root's, and holds it for as long as it runs. So where the extension that
--- wrote the link still runs, no other user can be listening there.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Time = require("cosmic.time")
local sys = require("cosmic.sys")

local record TailscaleApp
end

--- Where the extension writes its port.
local DIRECTORY <const> = "/Library/Tailscale"

--- The extension's program. No user but root, by way of macOS, writes there.
local PROGRAM <const> = "^/Library/SystemExtensions/[%x-]+/" ..
  "io%.tailscale%.ipn%.macsys%.network%-extension%.systemextension/Contents/MacOS/[^/]+$"

--- Whether `listed`, a process a line as `ps -o pid=,uid=,lstart=` prints
--- them in UTC, has the extension, run by root and started no later than
--- `written`, in seconds since 1970. One that started after has yet to
--- write its port, and the port written is an older one's. `path_of` gives
--- the program of a pid as the kernel holds it: the name ps prints is the
--- caller's to choose, and any user may start a program of root's.
function TailscaleApp.runs(listed: string, written: integer, path_of: function(pid: integer): string?): boolean
  for line in listed:gmatch("[^\n]+") do
    local pid_text, started = line:match("^%s*(%d+)%s+0%s+(%a+ %a+%s+%d+ %d+:%d+:%d+ %d+)%s*$")
    local pid = math.tointeger(tonumber(pid_text or ""))
    if pid ~= nil and pid > 0 and started ~= nil then
      local at, _ = Time.parse_http(started)
      if at ~= nil and at // Clock.seconds(1) <= written and (path_of(pid) or ""):match(PROGRAM) ~= nil then
        return true
      end
    end
  end
  return false
end

--- Whether the extension that wrote `port` still runs; false and why
--- where it does not, wrote another, or that cannot be told within
--- `timeout_ns` (5 seconds by default). Asked once connected to `port`:
--- the extension then held it as the connection was made. `directory` is
--- where the port is written, for a test.
function TailscaleApp.holds(port: integer, timeout_ns?: integer, directory?: string): boolean, string
  local where = directory or DIRECTORY
  local place, no_place = sys.lstat(where)
  if place == nil then return false, no_place end
  local link, no_link = sys.lstat(where .. "/ipnport")
  if link == nil then return false, no_link end
  local target, no_target = sys.readlink(where .. "/ipnport")
  if target == nil then return false, no_target end
  if target ~= tostring(port) then
    return false, "Tailscale's system extension has moved to another port"
  end
  if place.kind ~= "dir" or place.uid ~= 0 or (place.mode & 0x12) ~= 0 or link.uid ~= 0 then
    return false, where .. " is not owned by root and writable by root alone"
  end
  local result, why = Child.run({ "/bin/ps", "-ax", "-o", "pid=,uid=,lstart=" }, { env = { LC_ALL = "C", TZ = "UTC" },
    stdin = "null", stdout = "capture", stderr = "null", timeout_ns = timeout_ns or Clock.seconds(5) })
  if result == nil then return false, tostring(why) end
  if not result.ok then return false, "ps failed" end
  local function path_of(pid: integer): string?
    local path, _ = sys.process_path(pid)
    return path
  end
  if TailscaleApp.runs(result.stdout or "", link.mtime, path_of) then return true, "" end
  return false, "Tailscale's system extension, which wrote " .. where .. "/ipnport, is not running"
end

return TailscaleApp
