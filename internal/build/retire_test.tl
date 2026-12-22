--- [`internal.build.retire`]: what a pass over a shared cache removes, and what keeps a path from it.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local retire = require("internal.build.retire")
local Zig = require("internal.build.zig")

--- The program itself, for a process to find.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local DAY <const> = 24 * 3600

local function exists(path: string): boolean
  return sys.lstat(path) ~= nil
end

--- A process of a made-up `/proc`, past every id a kernel gives, as this process's own may be any of those.
local NO_PID <const> = 99999999

--- A directory in the shape of `/proc` with process `NO_PID`, which runs `exe` where given and has `open` open where given.
local function processes(tmp: string, exe?: string, open?: string): string
  local base = assert(Fs.scratch(tmp)).path
  local process = base .. "/" .. tostring(NO_PID)
  assert(Fs.mkdirs(process .. "/fd"))
  if exe ~= nil then assert(sys.symlink(exe, process .. "/exe")) end
  if open ~= nil then assert(sys.symlink(open, process .. "/fd/3")) end
  return base
end

--- A process that runs a file, or has it or a file under a directory open or for its program, holds it, and one beside
--- it by name does not; a `/proc` that shows no process tells nothing.
local function test_holders_are_what_processes_run_and_have_open(tmp: string)
  local real = assert(sys.realpath(tmp))
  local dir = real .. "/tree"
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.write(dir .. "/bin/tool", "x"))
  assert(Fs.write(real .. "/tree-2", "x"))
  local function held(path: string, procs: string): boolean
    local pid = retire.holder_of(path, assert(retire.holders(procs)))
    assert(pid == nil or pid == NO_PID)
    return pid ~= nil
  end
  assert(held(dir, processes(tmp, nil, dir .. "/bin/tool")), "an open file under it")
  assert(held(dir .. "/bin/tool", processes(tmp, dir .. "/bin/tool")), "a program run")
  assert(held(dir, processes(tmp, dir .. "/bin/tool")), "a program run from under it")
  assert(sys.symlink(dir .. "/bin/tool", real .. "/other-name"))
  assert(held(dir .. "/bin/tool", processes(tmp, real .. "/other-name")), "a program run by another name")
  assert(not held(dir, processes(tmp, real .. "/tree-2", real .. "/tree-2")), "a sibling named alike")
  assert(Fs.mkdirs(real .. "/empty"))
  assert(retire.holders(real .. "/empty") == nil, "no process shown")
end

--- What lsof(8) prints for a script to read, on macOS: a file's device and inode stand before its name, bytes it takes
--- for unprintable and a backslash are escaped, a control byte in a way that is also a plain name, and a socket's or a pipe's name is no path. The own process's files
--- count as seen and not as held; with no file named at all, nothing is told.
local function test_what_lsof_prints_is_read_as_the_files_processes_hold()
  local text = table.concat({ "p7", "fcwd", "D0x1000004", "i12", "n/tmp/jos\\xc3\\xa9", "ftxt", "D0x1000004", "i13",
    "n/tmp/back\\\\slash x", "f3", "n->0xabc", "fpn", "n/tmp/tab\\there", "f4", "n/tmp/esc^[x", "p8", "fcwd", "i2", "n/", "" }, "\n")
  local seen: mut {string} = {}
  for _, one in ipairs(assert(retire.of_lsof(text, 8))) do
    seen[#seen + 1] = ("%d %s %s %s"):format(one.pid, tostring(one.dev), tostring(one.ino), one.path)
  end
  assert(table.concat(seen, "|") == "7 16777220 12 /tmp/josé|7 16777220 13 /tmp/back\\slash x|7 nil nil /tmp/tab\there" ..
      "|7 nil nil /tmp/esc^[x|7 nil nil /tmp/esc\x1bx",
    table.concat(seen, "|"))
  assert(retire.of_lsof("", 8) == nil and #assert(retire.of_lsof("p8\nfcwd\nn/\n", 8)) == 0)
end

--- This host's own processes are seen: a child is, by its working directory, and this one is not.
local function test_a_running_child_is_a_holder(tmp: string)
  assert(Fs.mkdirs(tmp .. "/held"))
  local started = Test.cosmic({ "-e", "local Fs = require('cosmic.fs') " ..
      "local _, _ = Fs.put(Fs.stdout, 'up\\n') assert(require('cosmic.clock').sleep(600000000000))" },
    { cwd = tmp .. "/held", stdout = "stream", timeout_ns = Child.FOREVER })
  local child = assert(Child.start(started.argv, started.options))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "up")
  local holders = assert(retire.holders())
  assert(retire.holder_of(tmp .. "/held", holders) == child.pid)
  assert(child:stop(sys.SIGKILL))
  assert(child:wait())
  assert(retire.holder_of(tmp .. "/held", assert(retire.holders())) == nil)
end

--- A path used while it is set aside is put back, and one unused goes.
local function test_a_path_used_while_aside_is_put_back(tmp: string)
  local path = tmp .. "/tree"
  assert(Fs.mkdirs(path .. "/bin"))
  local at = ""
  local removed, why = retire.remove(path, function(aside: string): boolean
    at = aside
    assert(exists(aside .. "/bin") and not exists(path), "it was asked before it was set aside")
    return false
  end)
  assert(removed == false and why == "", why)
  assert(exists(path .. "/bin") and not exists(at), "it was not put back")
  local aside = assert(retire.aside_of(assert(at:match("[^/]+$"))))
  assert(aside.name == "tree" and aside.pid == sys.getpid(), at)
  assert(retire.remove(path, function(_aside: string): boolean return true end) == true and not exists(path))
end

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
  local procs = processes(tmp, leaf .. "/" .. running)
  local removed = retire.cores(leaf, own, now, procs)
  assert(table.concat(removed, " ") == stale .. " " .. unstamped, table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(leaf)), " ")
  assert(left == ".core.AbCd5678 .repair-" .. stale .. " .retired .verified-" .. own .. " .verified-" .. used ..
      " .verified-" .. running .. " " .. own .. " " .. used .. " " .. recent .. " " .. running .. " core-notes", left)
  assert(#retire.cores(leaf, own, now + 3600, processes(tmp)) == 0, "a second pass ran within the day")
  assert(retire.cores(leaf, own, now + 2 * DAY, processes(tmp))[1] == running, "a core stayed once nothing ran it")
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
  assert(#retire.cores(leaf, "", now, tmp .. "/empty") == 0)
  local procs = processes(tmp)
  assert(sys.symlink(leaf, tmp .. "/link"))
  assert(#retire.cores(tmp .. "/link", "", now + 2 * DAY, procs) == 0)
  assert(sys.chmod(leaf, 0x1ff))
  assert(#retire.cores(leaf, "", now + 2 * DAY, procs) == 0)
  assert(sys.chmod(leaf, 0x1c0))
  assert(#retire.cores(leaf, "", now + 2 * DAY, procs) == 1)
end

--- The script takes the directory, the patterns and the names to keep; without them it says how it is run.
local function test_main_takes_the_patterns_and_the_names_to_keep(tmp: string)
  local old = Clock.now_ns() // Clock.seconds(1) - 40 * DAY
  for _, name in ipairs({ "a1", "a2" }) do
    assert(Fs.write(tmp .. "/" .. name, ""))
    assert(sys.utimensat(tmp .. "/" .. name, nil, nil, old, 0))
  end
  assert(retire.main({ tmp, "", "^a", "a2" }) == 0)
  assert(not exists(tmp .. "/a1") and exists(tmp .. "/a2"))
  assert(retire.main({ tmp }) == 2)
end

--- [`retire.unused`] removes an install no run used for thirty days, with its stamp, and keeps the one in use, a
--- recent one, a file, and what the pattern does not name; one with no stamp is dated, not removed. A second pass the
--- same day does nothing, and a pass a day later removes what aged since.
local function test_removes_what_no_run_used_for_thirty_days(tmp: string)
  local day = 24 * 3600
  local now = Clock.now_ns() // Clock.seconds(1)
  local function make(name: string, used_days_ago?: integer)
    assert(Fs.mkdirs(tmp .. "/" .. name .. "/lib"))
    if used_days_ago ~= nil then
      assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
      assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - used_days_ago * day, 0))
    end
  end
  make("0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa", 40)
  make("0.17.0-x86_64-linux", 31)
  make("0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb", 40)
  make("0.17.1-x86_64-linux-cccccccccccccccc", 2)
  make("0.15.0-x86_64-linux-dddddddddddddddd")
  make(".scratch.abcdef", 90)
  assert(Fs.write(tmp .. "/0.14.0-file", "not a directory"))
  local removed = retire.unused(tmp, { dirs = "^%d", files = "" }, { "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb" }, now)
  assert(table.concat(removed, " ") == "0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa 0.17.0-x86_64-linux", table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired .scratch.abcdef .scratch.abcdef.used 0.14.0-file 0.15.0-x86_64-linux-dddddddddddddddd " ..
      "0.15.0-x86_64-linux-dddddddddddddddd.used 0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb " ..
      "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb.used 0.17.1-x86_64-linux-cccccccccccccccc " ..
      "0.17.1-x86_64-linux-cccccccccccccccc.used", left)
  make("0.16.1-x86_64-linux-eeeeeeeeeeeeeeee", 40)
  local spared = retire.unused(tmp, { dirs = "^%d", files = "" }, { "" }, now + 3600)
  assert(#spared == 0, table.concat(spared, " "))
  local later = retire.unused(tmp, { dirs = "^%d", files = "" }, { "0.17.1-x86_64-linux-bbbbbbbbbbbbbbbb" }, now + 29 * day)
  assert(table.concat(later, " ") == "0.16.1-x86_64-linux-eeeeeeeeeeeeeeee 0.17.1-x86_64-linux-cccccccccccccccc",
    table.concat(later, " "))
end

--- A pass that died left a directory aside: once its pid is gone and the aside is an hour old, the next pass removes
--- it; a younger one may be a live pass's in another pid namespace, and stays.
local function test_removes_what_a_dead_pass_left_aside(tmp: string)
  assert(Fs.mkdirs(tmp .. "/0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa.pruning-99999999/lib"))
  assert(Fs.mkdirs(tmp .. "/0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.pruning-1/lib"))
  local now = Clock.now_ns() // Clock.seconds(1)
  local _ = retire.unused(tmp, { dirs = "^%d", files = "" }, { "" }, now)
  local young = table.concat(assert(Fs.list(tmp)), " ")
  assert(young == ".retired 0.16.0-x86_64-linux-aaaaaaaaaaaaaaaa.pruning-99999999 " ..
      "0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.pruning-1", young)
  local _ = retire.unused(tmp, { dirs = "^%d", files = "" }, { "" }, now + 2 * 24 * 3600)
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired 0.16.0-x86_64-linux-bbbbbbbbbbbbbbbb.pruning-1", left)
end

--- A stamp whose directory is gone -- removed by hand, or never written -- is removed once it is thirty days old; a
--- younger one, or one beside its directory, stays.
local function test_removes_a_stamp_whose_directory_is_gone(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  local function stamp(name: string, days_ago: integer)
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - days_ago * 24 * 3600, 0))
  end
  stamp("lib-0123456789abcdef", 40)
  stamp("lib-1111111111111111", 2)
  stamp("lib-2222222222222222", 40)
  stamp("other", 40)
  assert(Fs.mkdirs(tmp .. "/lib-1111111111111111"))
  local _ = retire.unused(tmp, { dirs = "^lib%-%x+$", files = "" }, { "lib-2222222222222222" }, now)
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired lib-1111111111111111 lib-1111111111111111.used lib-2222222222222222.used other.used", left)
end

--- In the patched vendor trees' directory, [`Zig.PATCHED_TREE`] names the trees alone -- a hyphenated name's too --
--- and [`Zig.MANIFEST`] the manifests, not the scratch, or the gate: only a stale tree with its stamp, and a stale
--- manifest that is not the build's own, go.
local function test_takes_only_stale_patched_trees_and_manifests(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  local key = string.rep("ab", 32)
  for _, name in ipairs({ "sqlite-ext-" .. key, "lua-" .. key, ".scratch.abc", "short-abc" }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - 40 * 24 * 3600, 0))
  end
  local fresh, kept = string.rep("cd", 32), string.rep("ef", 32)
  for name, days in pairs({ [key] = 40, [kept] = 2, [fresh] = 40 }) do
    local manifest = tmp .. "/manifest-" .. name .. ".tsv"
    assert(Fs.write(manifest, ""))
    assert(sys.utimensat(manifest, nil, nil, now - days * 24 * 3600, 0))
  end
  assert(Fs.write(tmp .. "/.scratch-gate", ""))
  local removed = retire.unused(tmp, { dirs = Zig.PATCHED_TREE, files = Zig.MANIFEST }, { "manifest-" .. fresh .. ".tsv" }, now)
  assert(table.concat(removed, " ") == "lua-" .. key .. " manifest-" .. key .. ".tsv sqlite-ext-" .. key, table.concat(removed, " "))
  local left = table.concat(assert(Fs.list(tmp)), " ")
  assert(left == ".retired .scratch-gate .scratch.abc .scratch.abc.used manifest-" .. fresh .. ".tsv manifest-" .. kept .. ".tsv short-abc " ..
      "short-abc.used", left)
end

--- Beside an install, the pattern for patched libraries names `lib-<key>` alone: not zig's own `lib`, a stamp, or
--- anything else the install holds.
local function test_takes_only_stale_patched_libraries(tmp: string)
  local now = Clock.now_ns() // Clock.seconds(1)
  for _, name in ipairs({ "lib", "lib-0123456789abcdef", "lib-fedcba9876543210", "doc" }) do
    assert(Fs.mkdirs(tmp .. "/" .. name))
    assert(Fs.write(tmp .. "/" .. name .. ".used", ""))
    assert(sys.utimensat(tmp .. "/" .. name .. ".used", nil, nil, now - 60 * 24 * 3600, 0))
  end
  local removed = retire.unused(tmp, { dirs = "^lib%-%x+$", files = "" }, { "lib-fedcba9876543210" }, now)
  assert(table.concat(removed, " ") == "lib-0123456789abcdef", table.concat(removed, " "))
end
