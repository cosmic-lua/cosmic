--- Unveiled starts whose binds another program moves as they start. A program that writes beneath a grant may swap a
--- link or another directory in on a bind's way, or rename a directory on it, between two steps of the start: the start
--- then binds the file its path named, at the name the path was walked by, or fails, and makes nothing on the host. The
--- checked core swaps two names at the exact step ([`testing.exchange_at`]), so this module requires `checked`, and
--- `nest`, as an unveiled child gets a root of its own.

local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local testing = require("internal.cosmic.testing")
local root_fixture = require("internal.build.root_fixture")
local type raw_process = require("internal.cosmic.process")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  requires = { "checked", "nest" },
}

local process = require("internal.cosmic.process")

--- A start of the fake, and the directories its binds are in.
local record Moved
  --- The real path of the directory the child may write to, which holds `d`, and in it `sub/inside`.
  granted: string
  --- Where the start binds it.
  at: string
  sandbox: raw_process.Sandbox
  probe: string
  --- Where each start's output goes.
  report: string
end

--- Makes in `tmp` the writable directory and the start that binds it at `at` (its own name by default) and then
--- `beneath` it, at `beneath_at` or the same name there, `writable` too or not.
local function moved(tmp: string, beneath: string, at?: string, beneath_at?: string, writable?: boolean): Moved
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local granted = assert(sys.realpath(tmp)) .. "/w"
  assert(Fs.mkdirs(granted .. "/d/sub"))
  assert(Fs.write(granted .. "/d/sub/inside", "granted\n"))
  return { granted = granted, at = at or granted, probe = probe, report = tmp .. "/report", sandbox = {
    unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" }, binds = {
      { path = granted, at = at, writable = true, idmap = false },
      { path = granted .. "/" .. beneath, at = beneath_at, writable = writable, idmap = false } } } } }
end

--- Starts the fake on `words` and returns what it printed, or nil, why it did not start and the errno.
local function start(case: Moved, words: {string}): string?, string, integer
  local report = assert(Fs.open_write(case.report))
  local pid, why, errno = process.spawn({ path = case.probe, argv = { case.probe, table.unpack(words) }, cwd = "/",
    stdout = report.fd, stderr = report.fd, sandbox = case.sandbox })
  assert(report:close())
  if pid == nil then return nil, why, errno end
  assert(process.waitpid(pid, false))
  return assert(Fs.read(case.report)), "", 0
end

--- Starts the fake as `case` says with nothing moved, which skips the test if the kernel refuses it, and returns what
--- it printed.
local function unmoved(case: Moved, words: {string}): string
  local said, why, errno = start(case, words)
  if said == nil then
    assert(errno == sys.ENOSYS or errno == sys.EPERM or errno == sys.EACCES or errno == sys.EINVAL or
        errno == sys.ENOSPC, why)
    Test.skip("the kernel gives no unveiling: " .. why)
    error("a refused unveiling skips the test")
  end
  return said
end

--- Starts the fake as `case` says, with `d` and the writable directory's `other` swapped once the start has passed
--- `point` `skip` times and reached it again. Fails if the start runs, or never reaches it. Returns
--- the errno and why it did not start.
local function swapped(case: Moved, point: string, skip: integer, other: string): integer, string
  testing.exchange_at(point, case.granted .. "/d", case.granted .. "/" .. other, skip)
  local said, why, errno = start(case, { "pid-and-mounts" })
  assert(not testing.fail_at(), "the start never reached " .. point .. ": " .. why)
  assert(said == nil, "a start went on past a moved path: " .. tostring(said))
  return errno, why
end

--- The paths are walked in the order given: the last of five is the one beneath the writable directory.
local LAST_WALKED <const> = 4

--- How many paths of `case` the child opens before the one placed at `place`: it opens them in the order of their
--- places, a shorter first.
local function opened_before(case: Moved, place: string): integer
  local before = 0
  for _, other in ipairs({ case.at, case.probe, "/proc", "/dev/null" }) do
    if #other < #place then before = before + 1 end
  end
  return before
end

--- A bind is the file its path named when the start resolved it, or nothing. Placed at another name, as a caller's
--- `at` places it, so that only the check of the file itself (core/sandbox_root.c's build_root) refuses the swap. Once
--- that check is done the start goes by the file it holds, so a link swapped in then changes nothing.
local function test_a_bind_is_never_what_was_swapped_in_on_its_way(tmp: string)
  local case = moved(tmp, "d/sub", nil, "/placed")
  assert(unmoved(case, { "cat", "/placed/inside" }) == "granted\n")
  local secret = tmp .. "/secret"
  assert(Fs.mkdirs(secret .. "/sub"))
  assert(Fs.write(secret .. "/sub/inside", "secret\n"))
  assert(sys.symlink(assert(sys.realpath(secret)), case.granted .. "/link"))
  local function put_back()
    assert(sys.rename(case.granted .. "/d", tmp .. "/was_link"))
    assert(sys.rename(case.granted .. "/link", case.granted .. "/d"))
    assert(sys.rename(tmp .. "/was_link", case.granted .. "/link"))
  end
  testing.exchange_at("bind_opened", case.granted .. "/d", case.granted .. "/link", opened_before(case, "/placed"))
  local said, refusal = start(case, { "cat", "/placed/inside" })
  assert(not testing.fail_at(), "the start never opened the bind")
  assert(assert(sys.lstat(case.granted .. "/d")).kind == "link", "the names were not swapped")
  assert(said == "granted\n", "a link swapped in after the check: " .. tostring(said) .. refusal)
  put_back()
  local through_link = swapped(case, "grant_walked", LAST_WALKED, "link")
  assert(through_link == sys.ELOOP, "a link swapped in: errno " .. tostring(through_link))
  put_back()
  assert(Fs.mkdirs(case.granted .. "/other/sub"))
  local _, why = swapped(case, "grant_walked", LAST_WALKED, "other")
  assert(why:find("Stale file handle", 1, true) ~= nil, "another directory swapped in: " .. why)
end

--- A bind with no `at` is placed at the name its path was walked by (core/sandbox_rules.c's `cosmic_grant_open`), never
--- at one the walked directory was renamed to since: a program could choose where in the root the bind lands. Here it
--- would be placed at `aside/sub`. The writable directory is placed elsewhere, so the root's own directories hold the
--- other's place, which a rename on the host does not move.
local function test_a_bind_is_not_placed_at_the_name_its_way_was_renamed_to(tmp: string)
  local case = moved(tmp, "d/sub", "/held")
  local placed = false
  for line in unmoved(case, { "pid-and-mounts" }):gmatch("[^\n]+") do
    placed = placed or line:match("^%S+ %S+ %S+ %S+ (%S+)") == case.granted .. "/d/sub"
  end
  assert(placed, "the bind is not at the name walked")
  assert(Fs.mkdirs(case.granted .. "/aside"))
  local errno = swapped(case, "grant_walked", LAST_WALKED, "aside")
  assert(errno == sys.ENOENT, "the name walked is gone: errno " .. tostring(errno))
end

--- The place of a bind beneath another is not made in the host's directory the other shows (core/sandbox_root.c's
--- make_target): a name missing there was renamed away since, and making it would make it on the host. An empty
--- directory takes the place of `d` at the last step before the start goes by that way. Where the bind beneath is
--- `writable` too, that is once the start holds the file to bind there. Where it gives less, the start holds each
--- directory of the way with a mount first (hold_way), so the swap is made before the writable bind is placed: after
--- it, the kernel refuses the swap.
local function makes_nothing_on_the_host(tmp: string, beneath: string, writable: boolean, at?: string)
  local case = moved(tmp, beneath, at, if at == nil then nil else at .. "/" .. beneath end, writable)
  assert(Fs.mkdirs(case.granted .. "/" .. beneath))
  unmoved(case, { "exit", "0" })
  assert(Fs.mkdirs(case.granted .. "/aside"))
  local place = if writable then case.at .. "/" .. beneath else case.at end
  local errno = swapped(case, "bind_opened", opened_before(case, place), "aside")
  assert(errno == sys.ENOENT, "the place is gone: errno " .. tostring(errno))
  local made = assert(Fs.list(case.granted .. "/d"))
  assert(#made == 0, "a start made " .. table.concat(made, ", ") .. " on the host")
  assert(assert(Fs.status(case.granted .. "/aside/sub/inside")).exists, "the names were not swapped")
end

local function test_a_bind_beneath_a_writable_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp, "d/sub", true)
end

--- So too the directories on the way to its place.
local function test_a_bind_deeper_beneath_a_writable_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp, "d/sub/leaf", true)
end

--- So too where the bind beneath gives less, as a policy's cap does.
local function test_a_read_only_bind_beneath_a_writable_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp, "d/sub/leaf", false)
end

--- So too where the writable bind, and the bind beneath it, are placed elsewhere.
local function test_a_bind_beneath_a_placed_bind_makes_nothing_on_the_host(tmp: string)
  makes_nothing_on_the_host(tmp, "d/sub", true, "/held")
end
