--- Two listeners that would replace one stale socket file at once
--- (`stale = "replace"`, [`Net.ListenOptions`]) are held apart by a lock
--- on its directory.
local unix_socket = require("internal.build.unix_socket")
local child_lua_fixture = require("internal.build.child_lua_fixture")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local sys = require("cosmic.sys")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- Takes the lock of the directory `...` names, says so, and lets it go
--- 300 ms later, having printed the bits of the socket file there.
local HOLDER <const> = [[
local sys = require("cosmic.sys")
local dir = assert((...))
local fd = assert(sys.open(dir, sys.O_RDONLY))
assert(sys.flock(fd, "exclusive"))
print("held")
]] .. child_lua_fixture.sleeping(300) .. [[
print(assert(sys.lstat(dir .. "/s.sock")).mode & 0x1ff)
]]

--- While another holds the lock, the stale file is left as it is; the
--- name is taken once it is let go.
local function test_replace_waits_for_another_at_it(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path, aside = tmp .. "/s.sock", tmp .. "/aside.sock"
  do
    -- Moved aside while it listened, so that its close leaves it.
    local _server <close> = assert(Net.listen(Net.unix(path), { mode = 0x1c0 }))
    assert(sys.rename(path, aside))
  end
  assert(sys.rename(aside, path))
  local start = child_lua_fixture.lua(HOLDER, { tmp }, { stdout = "stream", timeout_ns = Clock.seconds(30) })
  local holder <close> = assert(Child.start(start.argv, start.options))
  local said = assert(holder.stdout_stream)
  assert(said:read() == "held\n")
  local server <close> = assert(Net.listen(Net.unix(path), { stale = "replace", mode = 0x180 }))
  assert(assert(sys.lstat(path)).mode & 0x1ff == 0x180)
  local bits = assert(Stream.read_all(said))
  assert(bits == tostring(0x1c0) .. "\n", bits)
  assert(assert(holder:wait()).ok)
  local _conn <close> = assert(Net.connect(server.address))
  local _accepted <close> = assert(server:accept())
end
