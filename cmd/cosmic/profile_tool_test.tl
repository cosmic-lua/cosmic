--- `cosmic profile` run as this program on the profile of a real run: it names the chunk's own function and the C
--- function it called, prints no summary, and reads standard input for `-`. What each list adds up is in
--- cmd/cosmic/profile_test.tl.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- A chunk whose time goes to a function of its own and to string.find.
local CHUNK <const> = "local function spin(n: integer): integer local s = 0 for i = 1, n do s = s + i end return s end " ..
  "local x = ('ab'):rep(1000000) for _ = 1, 200 do spin(100000) local _ = x:find('abc', 1, true) end"

--- Runs CHUNK with its profile written under `tmp`/prof, and returns that directory.
local function profiled(tmp: string): string
  local dir = tmp .. "/prof"
  local vars = Test.environment()
  vars["COSMIC_PROFILE"] = dir
  vars["COSMIC_PROFILE_HZ"] = "2000"
  local started = Test.cosmic({ "-e", CHUNK },
    { env = vars, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, tostring(result.stderr))
  return dir
end

local function test_it_reports_a_real_profile_with_no_summary(tmp: string)
  local dir = profiled(tmp)
  local ran = tool_fixture.cosmic(tmp, { "profile", "prof" })
  assert(ran.code == 0 and ran.err == "", ran.out .. ran.err)
  assert(ran.out:match("^1 process, [%d.]+ ms cpu, [%d.]+ ms sampled on the cpu clock") ~= nil, ran.out)
  assert(ran.out:find("spin@-e:1\n", 1, true) ~= nil, ran.out)
  assert(ran.out:find("string.find@[C]\n", 1, true) ~= nil, ran.out)
  local names = assert(Fs.list(dir))
  local one = assert(Fs.read(dir .. "/" .. assert(names[1])))
  local piped = tool_fixture.cosmic(tmp, { "profile", "--by", "line", "-" }, one)
  assert(piped.code == 0 and piped.out:find("  -e:1\n", 1, true) ~= nil, piped.out .. piped.err)
end

local function test_a_file_that_is_not_a_profile_is_exit_5(tmp: string)
  assert(Fs.write(tmp .. "/x.prof", "hello\n"))
  local ran = tool_fixture.cosmic(tmp, { "profile", "x.prof" })
  assert(ran.code == 5 and ran.out == "", ran.out)
  assert(ran.err:find("cosmic: profile: x.prof: not a profile", 1, true) ~= nil, ran.err)
  local _, hints = ran.err:gsub("; `cosmic %-%-profile <dir> <file%.tl|verb> %.%.%.` records profiles in <dir>", "")
  assert(hints == 1, ran.err)
end

--- A directory with no profile left names once what records one, and `cosmic help profile` names it too.
local function test_what_records_a_profile_is_named(tmp: string)
  assert(Fs.mkdirs(tmp .. "/none"))
  assert(Fs.mkdirs(tmp .. "/torn"))
  assert(Fs.write(tmp .. "/torn/1.prof", "hello\n"))
  assert(Fs.write(tmp .. "/torn/2.prof", "hello\n"))
  for _, dir in ipairs({ "none", "torn" }) do
    local ran = tool_fixture.cosmic(tmp, { "profile", dir })
    local _, hints = ran.err:gsub("`cosmic %-%-profile <dir>", "")
    assert(ran.code == 5 and hints == 1 and ran.err:find("no profile in " .. dir, 1, true) ~= nil, ran.err)
  end
  local help = tool_fixture.cosmic(tmp, { "help", "profile" })
  assert(help.code == 0 and help.out:find("cosmic --profile <dir> <file.tl|verb> ...", 1, true) ~= nil and
      help.out:find("cosmic test --profile <dir>", 1, true) ~= nil, help.out .. help.err)
end

--- `cosmic --profile <dir>` runs the command with COSMIC_PROFILE set, so its process writes a profile there, and
--- exits as the command does; it refuses a line with no command.
local function test_the_profile_flag_profiles_the_command(tmp: string)
  local ran = tool_fixture.cosmic(tmp, { "--profile", "made/flagged", "-e", "print(6 * 7) return 3" })
  assert(ran.code == 3 and ran.out == "42\n", ran.out .. ran.err)
  local names = assert(Fs.list(tmp .. "/made/flagged"))
  assert(#names == 1 and assert(names[1]):match("^%d+%.prof$") ~= nil, table.concat(names, " "))
  local refused = tool_fixture.cosmic(tmp, { "--profile", "flagged" })
  assert(refused.code == 2 and refused.err:find("--profile takes a directory and the command", 1, true) ~= nil,
    refused.err)
end

--- COSMIC_PROFILE_FD names a relay (core/profile.h): the process writes its profile there in chunks, as a test
--- runner joins them (internal/build/test_worker.tl's `keep_relayed`), and none into the directory COSMIC_PROFILE names; one
--- whose relay names another file at that number than the one it was handed -- a child the relay was closed in --
--- takes it as none, and writes its profile into that directory.
local function test_a_relay_takes_the_profile_in_chunks(tmp: string)
  local function relayed(named: string): string
    local vars = Test.environment()
    vars["COSMIC_PROFILE"] = tmp .. "/dir"
    vars["COSMIC_PROFILE_FD"] = named
    local started = Test.cosmic({ "-e", CHUNK }, { env = vars, stdout = "capture", stderr = "capture",
      fds = { [5] = "capture" }, timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.ok, tostring(result.stderr))
    return result.captured[5] or ""
  end
  local chunks = relayed("5")
  local parts: mut {string} = {}
  local at, last = 1, false
  while at <= #chunks do
    local more, size, after = chunks:match("^cosmic%-profile%-chunk %S+ ([01]) (%d+)\n()", at)
    local start = assert(math.tointeger(after), chunks:sub(at, at + 80))
    local stop = start + assert(math.tointeger(tonumber(size))) - 1
    assert(#chunks:sub(at, stop) <= 4096 and not last, "each chunk is one pipe write, and the last is last")
    parts[#parts + 1] = chunks:sub(start, stop)
    at, last = stop + 1, more == "0"
  end
  assert(last and #parts > 1, tostring(#parts))
  local profile = table.concat(parts)
  assert(profile:match("^cosmic%-profile 1\nprocess %d+ ") ~= nil, profile:sub(1, 80))
  assert(profile:find("\nsample ", 1, true) ~= nil, "the profile holds its samples")
  assert(Fs.list(tmp .. "/dir") == nil, "the relay is the profile's only place")
  assert(relayed("5:1:2") == "", "a relay named by another file's device and inode is not written to")
  assert(#assert(Fs.list(tmp .. "/dir")) == 1, "the directory takes the profile instead")
end

--- Runs `chunk` under COSMIC_PROFILE=`tmp`/prof until it writes `tmp`/ready, ends it by SIGTERM and returns
--- how it ended and the profiles it wrote. The file is there once the chunk's call that makes it has entered C,
--- and a SIGTERM that lands in C ends the process at once with no profile: the signal waits a while after it,
--- so a chunk that goes on in Lua is in Lua by then: a margin for a loaded runner, not a guarantee.
local function terminated(tmp: string, chunk: string): (Child.Result, {string})
  local dir = tmp .. "/prof"
  local ready = tmp .. "/ready"
  local vars = Test.environment()
  vars["COSMIC_PROFILE"] = dir
  local started = Test.cosmic({ "-e", "local READY <const> = '" .. ready .. "' " .. chunk },
    { env = vars, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local h <close> = assert(Child.start(started.argv, started.options))
  local deadline = Clock.monotonic_ns() + Clock.seconds(50)
  while not Fs.status(ready)!.exists do
    assert(Clock.monotonic_ns() < deadline, "the chunk never started")
    assert(Clock.sleep(Clock.ms(10)))
  end
  assert(Clock.sleep(Clock.ms(200)))
  assert(sys.kill(h.pid, sys.SIGTERM))
  local result = assert(h:wait())
  local names = assert(Fs.list(dir))
  local profiles: mut {string} = {}
  for _, name in ipairs(names) do
    profiles[#profiles + 1] = assert(Fs.read(dir .. "/" .. name))
  end
  return result, profiles
end

--- A process ended by SIGTERM in Lua code, as a supervisor ends a timed-out child, still writes its profile, and
--- dies of the signal as it would have without one. The chunk spins a while before it says it is ready, so the
--- profile has samples of it.
local function test_a_process_ended_by_sigterm_writes_its_profile(tmp: string)
  local result, profiles = terminated(tmp, "local Fs = require('cosmic.fs') " ..
      "local function spin(n: integer) local s = 0 while s < n do s = s + 1 end end " ..
      "spin(20000000) assert(Fs.write(READY .. '.part', 'x')) assert(Fs.rename(READY .. '.part', READY)) " ..
      "spin(math.maxinteger)")
  assert(result.signal == sys.SIGTERM, "code " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  assert(#profiles == 1, tostring(#profiles))
  local profile = assert(profiles[1])
  assert(profile:find("^cosmic%-profile 1\n") ~= nil and profile:find("\ntotal wall_ns ", 1, true) ~= nil, profile)
  assert(profile:find("spin@-e:1", 1, true) ~= nil, profile)
end

--- One blocked in a system call dies of the first SIGTERM at once, as without a profile: its handler does not wait
--- for Lua code that may not run again for long.
local function test_a_process_blocked_in_a_call_dies_of_one_sigterm(tmp: string)
  local started_ns = Clock.monotonic_ns()
  local result, _ = terminated(tmp, "local Fs = require('cosmic.fs') local Clock = require('cosmic.clock') " ..
      "assert(Fs.write(READY, 'x')) assert(Clock.sleep(Clock.seconds(40)))")
  assert(result.signal == sys.SIGTERM, "code " .. tostring(result.code) .. ": " .. tostring(result.stderr))
  assert(Clock.monotonic_ns() - started_ns < Clock.seconds(30), "the sleep outlived SIGTERM")
end

--- Under a profile, SIGTERM is at its default as [`sys.disposition`] sees it, and a program may still ignore it.
local function test_a_profile_leaves_sigterm_to_the_program(tmp: string)
  local vars = Test.environment()
  vars["COSMIC_PROFILE"] = tmp .. "/prof"
  local started = Test.cosmic({ "-e", "local sys = require('cosmic.sys') local Clock = require('cosmic.clock') " ..
      "local s = 0 for i = 1, 5000000 do s = s + i end " ..
      "print(assert(sys.disposition(sys.SIGTERM, 'ignore'))) print(assert(sys.disposition(sys.SIGTERM))) " ..
      "assert(sys.kill(sys.getpid(), sys.SIGTERM)) print('alive', s > 0)" },
    { env = vars, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok and result.stdout == "default\nignore\nalive\ttrue\n", tostring(result.stdout) ..
      tostring(result.stderr))
end
