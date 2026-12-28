--- Test support shared by the `tool`-side artifact descriptor tests (core/artifact_fd_tool_test.tl,
--- core/artifact_fd_policy_tool_test.tl): helpers for relaunching the program, and a child process that swaps a
--- symlink between the check that refuses the artifact's descriptor and the call that acts.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

local record artifact_fd_fixture
end

--- Returns the program path that `relaunch` starts.
function artifact_fd_fixture.program_of(relaunch: Proc.Relaunch): string
  local program = assert(relaunch.argv[1], "a relaunch names its program")
  return program
end

--- Returns the file descriptor that `relaunch` passes to its child in `slot`.
function artifact_fd_fixture.fd_of(relaunch: Proc.Relaunch, slot: integer): integer
  local fd = assert(relaunch.fds[slot], "a relaunch hands a descriptor in slot " .. tostring(slot))
  return fd
end

--- Returns the child file descriptor slot named by `name` in `relaunch`'s environment (COSMIC_PORTABLE_ARTIFACT_FD,
--- COSMIC_PORTABLE_CORE_FD).
function artifact_fd_fixture.slot_of(relaunch: Proc.Relaunch, name: string): integer
  local slot = assert(math.tointeger(tonumber(relaunch.env[name])), "a relaunch names a slot in " .. name)
  return slot
end

--- Script for the flipping child. Repeatedly swaps the symlink at `LINK` between a plain file and the artifact's
--- descriptor link by renaming a fresh symlink over it, until `STOP` exists. Prints "flipping" once it has swapped
--- the link both ways, and leaves `LINK` pointing to the plain file when it stops.
local flipper <const> = [==[
local sys = require("cosmic.sys")
local link, plain, through, stop = LINK, PLAIN, THROUGH, STOP
local spare = link .. ".next"
local i = 0
while true do
  i = i + 1
  if i % 64 == 0 and sys.stat(stop) ~= nil then break end
  local _, _ = sys.unlink(spare)
  assert(sys.symlink(if i % 2 == 0 then plain else through end, spare))
  assert(sys.rename(spare, link))
  if i == 2 then print("flipping") end
end
-- Left leading to the plain file, where what the run read is judged.
local _, _ = sys.unlink(spare)
assert(sys.symlink(plain, spare))
assert(sys.rename(spare, link))
]==]

--- Script for the calling child. Repeatedly calls chmod and a truncating open on the link while it flips, counting
--- successes and refusals. It starts once the flipper is flipping, makes at least `least` calls, and continues until
--- each call has hit both targets, up to `bound_ns` in total. On a busy or single processor, the flipper may not run
--- during `least` calls, and on a loaded runner `least` calls alone can take longer. `bound_ns` stays under the
--- child's 20 s timeout, which stays under the module's 30 s timeout, so a target never reached fails the assertions
--- below rather than timing out.
---
--- The chmod keeps the owner's access, because a path walk that hits a symlink as a rename replaces it can end at the
--- link's directory (Linux 6.18 does this a few times in 100000), which chmod changes too.
local caller <const> = [==[
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local link, stop = LINK, STOP
local counts: mut {string:integer} = {
  ["chmod done"] = 0, ["chmod refused"] = 0, ["truncate done"] = 0, ["truncate refused"] = 0,
}
local function said(what: string, ok: (integer | boolean)?, errno?: integer)
  if ok is integer then local _, _ = sys.close(ok) end
  if ok == nil or ok == false then
    if errno == sys.EACCES then counts[what .. " refused"] = assert(counts[what .. " refused"]) + 1 end
  else
    counts[what .. " done"] = assert(counts[what .. " done"]) + 1
  end
end
local function met(): boolean
  for _, what in ipairs({ "chmod", "truncate" }) do
    if counts[what .. " done"] == 0 or counts[what .. " refused"] == 0 then return false end
  end
  return true
end
local least <const>, bound_ns <const> = 20000, 5 * 1000000000
local deadline, i = Clock.monotonic_ns() + bound_ns, 0
while (i < least or not met()) and Clock.monotonic_ns() < deadline do
  i = i + 1
  local ok, _, errno = sys.chmod(link, 448)
  said("chmod", ok, errno)
  local fd, _, open_errno = sys.open(link, sys.O_WRONLY | sys.O_TRUNC)
  said("truncate", fd, open_errno)
end
local made = assert(sys.open(stop, sys.O_CREAT | sys.O_WRONLY, 420))
local _, _ = sys.close(made)
for _, what in ipairs({ "chmod", "truncate" }) do
  print(what .. " " .. tostring(counts[what .. " done"]) .. " " .. tostring(counts[what .. " refused"]))
end
]==]

--- Returns `script` with each `NAME` in `values` replaced by its value as a string literal.
local function filled(script: string, values: {string:string}): string
  return (script:gsub("%u+", function(name: string): string
    local value = values[name]
    return if value ~= nil then string.format("%q", value) else name end
  end))
end

--- Verifies that swapping a symlink between the check that refuses the artifact's descriptor and the call that acts
--- changes nothing. A chmod acts on the file the check held (core/syscalls_fs.c's `probe_file`), and an open that
--- truncates does so only after the opened file is checked. Another process flips the link between a plain file and
--- /proc/self/fd/<the artifact> while the child calls through it. Both targets are reached, and the artifact (a copy
--- the test made) keeps its bytes and mode. `tmp` is the test's temporary directory. `policy` is the policy the
--- calling child runs under, or nil for no policy.
function artifact_fd_fixture.swapped_link_changes_nothing(tmp: string, policy?: Sandbox.Policy)
  local relaunch = Test.relaunch()
  local slot = artifact_fd_fixture.slot_of(relaunch, "COSMIC_PORTABLE_ARTIFACT_FD")
  local through = "/proc/self/fd/" .. tostring(slot)
  local linked, _ = sys.stat(through)
  if linked == nil then
    Test.skip("the race is Linux's: this host has no /proc/self/fd")
  end
  local core_slot = artifact_fd_fixture.slot_of(relaunch, "COSMIC_PORTABLE_CORE_FD")
  local copy = tmp .. "/artifact"
  assert(Fs.write(copy, (assert(Fs.read((assert(Proc.executable())))))))
  assert(sys.chmod(copy, 493))
  local before = assert(sys.stat(copy))
  local digest = Hash.hex_sha256((assert(Fs.read(copy))))
  local plain, link, stop = tmp .. "/plain", tmp .. "/link", tmp .. "/stop"
  assert(Fs.write(plain, "text"))
  assert(sys.symlink(plain, link))
  local values = { LINK = link, PLAIN = plain, THROUGH = through, STOP = stop }
  local env: mut {string: string} = {}
  for name, value in pairs(relaunch.env) do
    env[name] = value
  end
  local held: Sandbox.Policy? = if policy ~= nil then { ...policy, setup = { ...(policy.setup or {}), set_env = env } } else nil end
  local opened = assert(sys.open(copy, sys.O_RDONLY))
  local fds = { [slot] = opened, [core_slot] = artifact_fd_fixture.fd_of(relaunch, core_slot) }
  local flipping = assert(Child.start({ artifact_fd_fixture.program_of(relaunch), "--artifact", copy, "-e",
    filled(flipper, values) }, { timeout_ns = Child.FOREVER, env = env, fds = fds, stdin = "stream", stdout = "stream",
      stderr = "capture" }))
  local said, _ = Stream.lines(assert(flipping.stdout_stream)):next()
  if said ~= "flipping" then
    local ended, why = flipping:wait(Clock.seconds(2))
    error("the flipper did not start: " .. tostring(said) .. "\n" ..
        (if ended ~= nil then tostring(ended.stderr) else tostring(why) end))
  end
  local result = assert(Child.run({ artifact_fd_fixture.program_of(relaunch), "--artifact", copy, "-e",
    filled(caller, values) }, { env = if held == nil then env else nil end, fds = fds, stdout = "capture",
      stderr = "capture", policy = held, timeout_ns = Clock.seconds(20) }))
  local stopped_status, _ = Fs.status(stop)
  local stopped = stopped_status ~= nil and stopped_status.exists
  if stopped ~= true then assert(Fs.write(stop, "")) end
  local flipped = assert(flipping:wait())
  assert(sys.close(opened))
  local function ended(who: string, r: Child.Result): string
    return who .. " ended with code " .. tostring(r.code) .. ", signal " .. tostring(r.signal) ..
      (if r.timed_out then ", past its timeout" else "" end) .. ":\n" .. tostring(r.stderr)
  end
  assert(result.ok, ended("the caller", result))
  assert(flipped.ok, ended("the flipper", flipped))
  local after = assert(sys.stat(copy))
  local out = tostring(result.stdout)
  assert(Hash.hex_sha256((assert(Fs.read(copy)))) == digest and after.size == before.size,
    "a truncation through a swapped link reached the artifact:\n" .. out)
  assert(after.mode == before.mode, "a chmod through a swapped link reached the artifact:\n" .. out)
  for _, what in ipairs({ "chmod", "truncate" }) do
    local done, refused = out:match(what .. " (%d+) (%d+)\n")
    local met_done, met_refused = tonumber(done), tonumber(refused)
    assert(met_done ~= nil and met_done > 0 and met_refused ~= nil and met_refused > 0,
      what .. " did not meet both ends of the link:\n" .. out)
  end
end

return artifact_fd_fixture
