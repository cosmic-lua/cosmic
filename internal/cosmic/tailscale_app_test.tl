local Fs = require("cosmic.fs")
local TailscaleApp = require("internal.cosmic.tailscale_app")
local Time = require("cosmic.time")

local EXTENSION <const> = "/Library/SystemExtensions/4534E4A7-E492-4FD2-A92F-707EAA591437/" ..
  "io.tailscale.ipn.macsys.network-extension.systemextension/Contents/MacOS/io.tailscale.ipn.macsys.network-extension"

--- The seconds of an RFC 3339 time.
local function at(text: string): integer
  return assert(Time.parse_rfc3339(text)) // 1000000000
end

--- What the kernel says each pid of a list below runs.
local function path_of(pid: integer): string?
  return ({ [7] = EXTENSION, [8] = "/usr/bin/top", [9] = "/tmp" .. EXTENSION, [10] = EXTENSION .. "/x" })[pid]
end

--- The extension vouches for a port it wrote once it had started, and
--- for none written before; ps pads a day of one digit.
local function test_the_extension_vouches_for_what_it_wrote()
  local listed = "    8   501 Tue Dec 15 05:39:09 2026    \n    7     0 Tue Dec 15 05:39:14 2026    \n"
  assert(TailscaleApp.runs(listed, at("2026-12-15T05:39:18Z"), path_of))
  assert(TailscaleApp.runs(listed, at("2026-12-15T05:39:14Z"), path_of))
  assert(not TailscaleApp.runs(listed, at("2026-12-15T05:39:13Z"), path_of))
  assert(TailscaleApp.runs("7 0 Sat Dec  5 05:39:14 2026", at("2026-12-05T05:39:18Z"), path_of))
end

--- No other process vouches: another user's, a program of root's that any
--- user may start, one of another place, or one that is gone.
local function test_no_other_process_vouches()
  for _, who in ipairs({ "7 501", "8 0", "9 0", "10 0", "11 0", "0 0", "" }) do
    assert(not TailscaleApp.runs(who .. " Tue Dec 15 05:39:14 2026", at("2026-12-15T05:39:18Z"), path_of), who)
  end
end

--- It answers for the port it wrote alone, and only from a directory of
--- root's: a client may hold a port the extension has left.
local function test_no_other_port_is_vouched_for(tmp: string)
  assert(Fs.symlink("4001", tmp .. "/ipnport"))
  local moved, other = TailscaleApp.holds(4000, nil, tmp)
  assert(not moved and other:find("another port", 1, true) ~= nil, other)
  assert(Fs.chmod(tmp, 511))
  local open, why = TailscaleApp.holds(4001, nil, tmp)
  assert(not open and why:find("not owned by root and writable by root alone", 1, true) ~= nil, why)
end
