--- [`internal.build.launcher_cores`]: which cores a pass over the launcher's cache removes.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local launcher_cores = require("internal.build.launcher_cores")
local proc_fixture = require("internal.build.proc_fixture")

local DAY <const> = 24 * 3600

--- In the launcher's cache a core goes thirty days after the later of its own date and its stamp's, with the stamp;
--- the one kept, one a process runs, and what the launcher did not write stay. What a killed start left goes as old.
local function test_cores_no_start_used_for_thirty_days_go(tmp: string)
  local leaf = assert(sys.realpath(tmp)) .. "/cores"
  assert(sys.mkdir(leaf, 0x1c0))
  local now = Clock.now_ns() // Clock.seconds(1)
  local function put(name: string, days: integer)
    assert(Fs.write(leaf .. "/" .. name, ""))
    assert(sys.utimensat(leaf .. "/" .. name, nil, nil, now - days * DAY, 0))
  end
  local function core(digit: string, days: integer, used?: integer): string
    local name = "core-1-2-300-" .. digit:rep(64)
    put(name, days)
    if used ~= nil then put(".verified-" .. name, used) end
    return name
  end
  local own, stale, unstamped = core("a", 90, 90), core("b", 90, 40), core("c", 31)
  local used, recent, running = core("d", 90, 2), core("e", 2), core("f", 90, 90)
  put(".verified-core-1-2-300-" .. ("0"):rep(64), 40)
  put(".core.AbCd1234", 40)
  put(".core.AbCd5678", 1)
  put("core-notes", 90)
  put(".repair-" .. stale, 90)
  local procs = proc_fixture.processes(tmp, leaf .. "/" .. running)
  local removed = launcher_cores.retire(leaf, own, now, procs)
  assert(table.concat(removed, " ") == stale .. " " .. unstamped, table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(leaf)), " ")
  assert(left == ".core.AbCd5678 .repair-" .. stale .. " .retired .verified-" .. own .. " .verified-" .. used ..
      " .verified-" .. running .. " " .. own .. " " .. used .. " " .. recent .. " " .. running .. " core-notes", left)
  assert(#launcher_cores.retire(leaf, own, now + 3600, proc_fixture.processes(tmp)) == 0, "a second pass ran within the day")
  assert(launcher_cores.retire(leaf, own, now + 2 * DAY, proc_fixture.processes(tmp))[1] == running, "a core stayed once nothing ran it")
end

--- Where no process can be seen, no core goes; nor from a leaf that others can write, or one that is a link.
local function test_cores_stay_where_their_use_cannot_be_told(tmp: string)
  local leaf = tmp .. "/cores"
  local now = Clock.now_ns() // Clock.seconds(1)
  local name = "core-1-2-300-" .. ("a"):rep(64)
  assert(sys.mkdir(leaf, 0x1c0))
  assert(Fs.write(leaf .. "/" .. name, ""))
  assert(sys.utimensat(leaf .. "/" .. name, nil, nil, now - 90 * DAY, 0))
  assert(Fs.mkdirs(tmp .. "/empty"))
  assert(#launcher_cores.retire(leaf, "", now, tmp .. "/empty") == 0)
  local procs = proc_fixture.processes(tmp)
  assert(sys.symlink(leaf, tmp .. "/link"))
  assert(#launcher_cores.retire(tmp .. "/link", "", now + 2 * DAY, procs) == 0)
  assert(sys.chmod(leaf, 0x1ff))
  assert(#launcher_cores.retire(leaf, "", now + 2 * DAY, procs) == 0)
  assert(sys.chmod(leaf, 0x1c0))
  assert(#launcher_cores.retire(leaf, "", now + 2 * DAY, procs) == 1)
end
