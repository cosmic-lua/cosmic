--- A big string written through [`Stream.to_fd`] goes out in parts of
--- the string as it stands ([`sys.write`]'s `from` and `count`), where
--- each 64 KiB part was a copy made with `sub`. Read with the checked
--- core's heap mark ([`testing.heap_peak`]); another core has no such
--- mark, so this module requires `checked`.

local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- Writing 4 MiB to a file allocates far less than one 64 KiB part,
--- and every byte arrives in order.
local function test_to_fd_writes_a_big_string_with_no_copies(tmp: string)
  local parts: mut {string} = {}
  for i = 1, 64 do
    parts[i] = string.rep(string.char(65 + i % 26), 1 << 16)
  end
  local body = table.concat(parts)
  local fd = assert(sys.open(tmp .. "/out", sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local w = Stream.to_fd(fd)
  collectgarbage()
  testing.heap_peak(true)
  assert(w:write(body))
  local peak = testing.heap_peak()
  assert(w:written() == #body)
  assert(peak < (16 << 10), "the write allocated " .. tostring(peak) .. " bytes at its peak")
  assert(sys.pread(fd, 1 << 30, 0) == body)
  local _, _ = sys.close(fd)
end
