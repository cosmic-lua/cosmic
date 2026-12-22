--- The stamp a `--database` start of a cached core leaves beside it
--- (core/startup.c's `stamp_write`), which spares a later start the core's
--- hash; the start itself is core/database_start_test.tl's.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local database_start_fixture = require("internal.build.database_start_fixture")
local launcher_cache_fixture = require("internal.build.launcher_cache_fixture")

--- The core is started past its launcher.
---
--- Linux alone: a start leaves the same stamp on macOS, but the test writes
--- the core in place after it has run. A macOS core is signed, and the
--- kernel there may kill a signed program written in place (Apple's "Updating
--- Mac Software"), so the third start could end by a signal and not by the
--- core's refusal.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  requires = { "os:linux" },
}

local core_digest = database_start_fixture.core_digest
local core_or_skip = database_start_fixture.core_or_skip
local run = database_start_fixture.run
local info_database = database_start_fixture.info_database

--- Which programs run `path`, by the pids /proc lists whose exe is the same
--- file (same device and inode). What a busy open reports, so a failure
--- says who held the file, or says how much of /proc it could not read.
local function holders_of(path: string): string
  local target = sys.lstat(path)
  local names, _ = Fs.list("/proc")
  if target == nil or names == nil then return "/proc or the file could not be read" end
  local found: mut {string} = {}
  local unreadable = 0
  for _, name in ipairs(names) do
    if name:match("^%d+$") ~= nil then
      local exe = sys.stat("/proc/" .. name .. "/exe")
      if exe == nil then
        unreadable = unreadable + 1
      elseif exe.dev == target.dev and exe.ino == target.ino then
        found[#found + 1] = name
      end
    end
  end
  local seen = if #found == 0 then "no readable process runs it" else "pids " .. table.concat(found, ", ") end
  return seen .. " (" .. tostring(unreadable) .. " pids unreadable)"
end

--- Opens the entry for writing. Writing a file that is still a running
--- program is refused (ETXTBSY). The entry's runs were all reaped, yet this
--- open was refused on CI runners and not in about 3,300 local runs, so
--- something held the program a moment past the reap: the cause is not
--- known. This is a mitigation, not a fix: a busy open is tried again for a
--- bounded time, and a file still busy after it is reported with who holds it.
local function open_for_write(path: string): integer
  local deadline = Clock.monotonic_ns() + Clock.seconds(10)
  while true do
    local fd, why, number = sys.open(path, sys.O_RDWR)
    if fd ~= nil then return fd end
    if sys.errno_name(number) ~= "ETXTBSY" or Clock.monotonic_ns() >= deadline then
      error("open " .. path .. ": " .. tostring(why) .. ": " .. holders_of(path))
    end
    assert(Clock.sleep(Clock.ms(5)))
  end
end

--- A core run from a cache entry -- a name that holds its target, its
--- configuration, its length and its digest -- is hashed once: the stamp
--- the first start leaves beside it (core/startup.c's `stamp_write`) says
--- it was, and a start that finds the stamp holding does not hash it
--- again. A write to the entry in place, which keeps its inode and size
--- and moves its times, makes the stamp stale, so the next start hashes it
--- and finds the database was not written for these bytes.
local function test_a_core_a_stamp_vouches_for_is_not_hashed_again_until_it_is_written(tmp: string)
  local core = core_or_skip()
  local prefix = Fs.basename(core):match("^(core%-%d+%-%d+%-)%d+%-%x+$")
  if prefix == nil then
    Test.skip("the core " .. core .. " is not named as a cached core is")
    return
  end
  local bytes = assert(Fs.read(core))
  local digest = core_digest()
  local directory = tmp .. "/cores"
  assert(Fs.mkdirs(directory))
  local copy = directory .. "/" .. prefix .. tostring(#bytes) .. "-" .. digest
  assert(Fs.write(copy, bytes))
  assert(Fs.chmod(copy, (assert(tonumber("755", 8), "755 is octal"))))
  local path = info_database(tmp)
  local stamp = directory .. "/.verified-" .. Fs.basename(copy)
  assert(not assert(Fs.status(stamp)).exists, "a stamp before any start")
  -- A stamp is written only once a second has passed since the entry changed.
  launcher_cache_fixture.settle(copy)
  local first = run({ copy, "--database", path })
  assert(first.ok, "exit " .. tostring(first.code) .. ": " .. tostring(first.stderr))
  assert(assert(Fs.status(stamp)).exists, "the first start left no stamp")
  local second = run({ copy, "--database", path })
  assert(second.ok, "exit " .. tostring(second.code) .. ": " .. tostring(second.stderr))
  -- The stamp's date is the core's last use (core/startup.c's `stamp_date`), by which it is retired.
  local now = Clock.now_ns() // Clock.seconds(1)
  assert(sys.utimensat(stamp, nil, nil, now - 40 * 24 * 3600, 0))
  assert(run({ copy, "--database", path }).ok)
  assert(assert(sys.lstat(stamp)).mtime >= now, "a start left the stamp forty days old")
  -- Written in place: the same inode and size, other times (a modification
  -- time a minute on stands for a write long after the stamp). The last byte
  -- is no part of what the core runs.
  local fd = open_for_write(copy)
  local last = assert(sys.lseek(fd, -1, sys.SEEK_END))
  local old = assert(sys.read(fd, 1))
  assert(sys.lseek(fd, last, sys.SEEK_SET))
  assert(sys.write(fd, string.char((assert(old:byte(), "a byte was read")) ~ 1)))
  assert(sys.close(fd))
  assert(Fs.set_mtime(copy, assert(sys.lstat(copy)).mtime + 60))
  local third = run({ copy, "--database", path })
  assert(third.code == 2 and (assert(third.stderr)):find("another core", 1, true) ~= nil,
    "exit " .. tostring(third.code) .. ": " .. tostring(third.stderr))
end
