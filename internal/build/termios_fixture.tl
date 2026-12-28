--- Shared terminal-setting helpers for the pty relay tests (cosmic/sandbox/term_relay.tl). Test support.

local record termios_fixture
end

--- PENDIN of macOS's local flags.
local PENDIN <const> = 0x20000000

--- Returns true if two termios states represent the same terminal setting. A BSD kernel (macOS) sets PENDIN in the
--- local flags by itself when a terminal leaves raw mode. On that system (`sysname`), PENDIN is ignored in the fourth
--- 8-byte word.
function termios_fixture.same(a: string, b: string, sysname: string): boolean
  if a == b then return true end
  if sysname ~= "Darwin" or #a ~= #b or #a < 32 then return false end
  local function plain(state: string): string
    local flags = string.unpack("<I8", state, 25)
    return state:sub(1, 24) .. string.pack("<I8", flags & ~PENDIN) .. state:sub(33)
  end
  return plain(a) == plain(b)
end

return termios_fixture
