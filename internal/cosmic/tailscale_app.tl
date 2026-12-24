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

--- Whether `listed`, a process a line as `ps -o uid=,lstart=,comm=` prints
--- them in UTC, has the extension, run by root and started no later than
--- `written`, in seconds since 1970. One that started after has yet to
--- write its port, and the port written is an older one's.
function TailscaleApp.runs(listed: string, written: integer): boolean
  for line in listed:gmatch("[^\n]+") do
    local uid, started, program = line:match("^%s*(%d+)%s+(%a+ %a+%s+%d+ %d+:%d+:%d+ %d+)%s+(/.*)$")
    if uid == "0" and started ~= nil and program ~= nil and program:match(
        "^/Library/SystemExtensions/[%x-]+/io%.tailscale%.ipn%.macsys%.network%-extension%.systemextension/Contents/MacOS/[^/]+$") ~= nil then
      local at, _ = Time.parse_http(started)
      if at ~= nil and at // Clock.seconds(1) <= written then return true end
    end
  end
  return false
end

--- Whether the extension that wrote the port still runs; false and why
--- where it does not, or that cannot be told.
function TailscaleApp.holds_its_port(): boolean, string
  local directory, no_directory = sys.lstat(DIRECTORY)
  if directory == nil then return false, no_directory end
  local link, no_link = sys.lstat(DIRECTORY .. "/ipnport")
  if link == nil then return false, no_link end
  if directory.kind ~= "dir" or directory.uid ~= 0 or (directory.mode & 0x12) ~= 0 or link.uid ~= 0 then
    return false, DIRECTORY .. " is not root's alone to write in"
  end
  local result, why = Child.run({ "/bin/ps", "-axww", "-o", "uid=,lstart=,comm=" }, { env = { LC_ALL = "C", TZ = "UTC" },
    stdin = "null", stdout = "capture", stderr = "null", timeout_ns = Clock.seconds(5) })
  if result == nil then return false, tostring(why) end
  if not result.ok then return false, "ps failed" end
  if TailscaleApp.runs(result.stdout or "", link.mtime) then return true, "" end
  return false, "Tailscale's system extension, which wrote " .. DIRECTORY .. "/ipnport, does not run"
end

return TailscaleApp
