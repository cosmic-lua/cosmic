local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The system's shell and stty, which the program is.
Test.policy{ profiles = { "system" } }

local function test_uncooked_clears_canonical_input_and_echo_on_linux_and_macos()
  -- Linux: the local flags are the fourth 32-bit word (ISIG 0x1, ICANON 0x2, ECHO 0x8, ECHONL 0x40).
  local linux = string.pack("<I4I4I4I4", 1, 2, 3, 0x1 | 0x2 | 0x8 | 0x40) .. string.rep("\0", 44)
  local raw = Child.uncooked(linux)!
  assert(#raw == 60 and string.unpack("<I4", raw, 13) == 0x1 and raw:sub(1, 12) == linux:sub(1, 12))
  assert(Child.uncooked(raw) == raw)
  -- macOS: the fourth 64-bit word (ISIG 0x80, ICANON 0x100, ECHO 0x8, ECHONL 0x10).
  local mac = string.pack("<I8I8I8I8", 1, 2, 3, 0x80 | 0x100 | 0x8 | 0x10) .. string.rep("\0", 40)
  local mac_raw = Child.uncooked(mac)!
  assert(#mac_raw == 72 and string.unpack("<I8", mac_raw, 25) == 0x80)
  assert(Child.uncooked("short") == nil)
end

--- A pty started with `cooked = false` has canonical input and echo off, as the program sees it.
local function test_a_pty_started_uncooked_reads_keys_at_once()
  -- TODO: run this on Linux workers too, once a test policy can grant a pty (as
  -- cosmic/sandbox/term_relay_backpressure_test.tl's TODO says): a sandboxed worker has none, so it skips there.
  local probe, probe_why = sys.openpty()
  if probe == nil then Test.skip("no pty: " .. probe_why) end
  local opened = assert(probe)
  assert(sys.close(opened.slave))
  assert(sys.close(opened.master))
  local started = assert(Child.start_on_pty({ "/bin/sh", "-c", "stty -a" }, { timeout_ns = Clock.seconds(10) },
    { streams = { 0, 1, 2 }, cooked = false, keep_slave = true }))
  -- The slave is held until all is read: Darwin drops what the master had not read once its last descriptor closes.
  local seen: mut {string} = {}
  local function read_some(wait_ns: integer): boolean
    local ready, _ = Poll.readable(started.master, wait_ns)
    if not ready then return false end
    local part, _ = sys.read(started.master, 4096)
    if part == nil or part == "" then return false end
    seen[#seen + 1] = part
    return true
  end
  local result: Child.Result? = nil
  while result == nil do
    local done, _ = Child.wait_any({ started.child }, Clock.ms(1))
    if done ~= nil then result = assert(done:wait()) else local _ = read_some(Clock.ms(50)) end
  end
  while read_some(Clock.ms(200)) do end
  assert(sys.close(started.slave))
  assert(sys.close(started.master))
  local finished = assert(result)
  local text = table.concat(seen)
  assert(finished.code == 0, text)
  assert(text:find("-icanon", 1, true) ~= nil and text:find("-echo ", 1, true) ~= nil, text)
  assert(text:find("isig", 1, true) ~= nil and text:find("-isig", 1, true) == nil, "signals stay: " .. text)
end
