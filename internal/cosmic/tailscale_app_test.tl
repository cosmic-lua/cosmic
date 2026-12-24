local TailscaleApp = require("internal.cosmic.tailscale_app")
local Time = require("cosmic.time")

local EXTENSION <const> = "/Library/SystemExtensions/4534E4A7-E492-4FD2-A92F-707EAA591437/" ..
  "io.tailscale.ipn.macsys.network-extension.systemextension/Contents/MacOS/io.tailscale.ipn.macsys.network-extension"

--- The seconds of an RFC 3339 time.
local function at(text: string): integer
  return assert(Time.parse_rfc3339(text)) // 1000000000
end

--- The extension vouches for a port it wrote once it had started, and
--- for none written before; ps pads a day of one digit.
local function test_the_extension_vouches_for_what_it_wrote()
  local listed = "  501 Tue Dec 15 05:39:09 2026     /Applications/Tailscale.app/Contents/MacOS/Tailscale\n" ..
    "    0 Tue Dec 15 05:39:14 2026     " .. EXTENSION .. "\n"
  assert(TailscaleApp.runs(listed, at("2026-12-15T05:39:18Z")))
  assert(TailscaleApp.runs(listed, at("2026-12-15T05:39:14Z")))
  assert(not TailscaleApp.runs(listed, at("2026-12-15T05:39:13Z")))
  assert(TailscaleApp.runs("    0 Sat Dec  5 05:39:14 2026     " .. EXTENSION, at("2026-12-05T05:39:18Z")))
end

--- No other process vouches: another user's, one of another place, or one
--- whose own name holds a line of the extension's.
local function test_no_other_process_vouches()
  local written = at("2026-12-15T05:39:18Z")
  for _, line in ipairs({ "", "  501 Tue Dec 15 05:39:14 2026     " .. EXTENSION,
      "    0 Tue Dec 15 05:39:14 2026     /tmp" .. EXTENSION, "    0 Tue Dec 15 05:39:14 2026     " .. EXTENSION .. "/x",
      "  501 Tue Dec 15 05:39:14 2026     /tmp/x 0 Tue Dec 15 05:39:14 2026 " .. EXTENSION,
      "    0 a day in 2026     " .. EXTENSION }) do
    assert(not TailscaleApp.runs(line, written), line)
  end
end
