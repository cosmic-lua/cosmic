--- The programs that run as files ([`cosmic.service.programs`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Packed = require("internal.cosmic.packed")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local programs = require("internal.cosmic.programs")
local Programs = require("cosmic.service.programs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local function status(at: string): {string: Json.Value}
  return assert(Json.decode_object(assert(Fs.read(at .. "/status"))))
end

local function test_a_child_is_there_until_it_ends(tmp: string)
  Poll.run(function()
    local prog = tmp .. "/prog"
    -- Not every sandbox of a test lets it have a Unix socket.
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), Programs.open()))
    local mounted <close> = assert(Directory.mount(prog, files.server!.listener.address))
    local readme = assert(Fs.read(prog .. "/README"))
    for _, name in ipairs(assert(Fs.list(prog .. "/" .. tostring(sys.getpid())))) do
      assert(readme:find("\n    PID/" .. name .. " ", 1, true) ~= nil, name)
    end
    local own = status(prog .. "/" .. tostring(sys.getpid()))
    assert(own["parent"] == sys.getppid() and own["state"] == "running" and #assert(Json.array_of(own["words"])) > 0)
    local argv, env, fds = Proc.relaunch_command({ "sh", "-c", "sleep 600" })
    assert(argv ~= nil, tostring(env))
    local child <close> = assert(Child.start(argv, { env = env, fds = fds, cwd = tmp, timeout_ns = Clock.seconds(60) }))
    local at = prog .. "/" .. tostring(child.pid)
    assert(Fs.status(at) ~= nil)
    local its = status(at)
    -- Linux has no words of a program yet just after its start.
    while #assert(Json.array_of(its["words"])) == 0 do
      assert(Clock.sleep(Clock.ms(1)))
      its = status(at)
    end
    local words = assert(Json.array_of(its["words"]))
    assert(its["parent"] == sys.getpid() and its["pid"] == child.pid and words[#words] == "sleep 600")
    assert(its["dir"] == assert(sys.realpath(tmp)), tostring(its["dir"]))
    local ns = assert(Json.decode_object(assert(Fs.read(at .. "/ns"))))
    assert(ns["path"] == prog and ns["from"] ~= nil)
    assert(assert(Fs.read(at .. "/ctl")) == tostring(child.pid) .. "\n")
    local bad, why = Fs.write(at .. "/ctl", "stop")
    assert(bad == nil and why.message:find("ctl takes kill", 1, true) ~= nil, why)
    assert(Fs.write(at .. "/ctl", "signal 15"))
    assert(assert(child:wait()).signal == 15)
    local _, gone = Fs.read(at .. "/status")
    assert(gone!.errno == sys.ENOENT, tostring(gone))
    mounted:close()
    files:close()
  end)
end

--- Each system's own form.
local function test_what_the_systems_say()
  local start = programs.of_macos(string.pack("<i4", 2) .. "/bin/sh\0\0\0\0sh\0\0A=b\0\0\0C=\0\0apple\0")
  assert(#start.words == 2 and start.words[1] == "sh" and start.words[2] == "")
  assert(table.concat(start.env, " ") == "A=b C= apple")
  assert(#programs.of_macos("").words == 0)
  local about = assert(programs.of_linux("7 (a) R 1 (b)) Z 3 5 5 0 -1", "a\0b c\0", "A=b\0", nil))
  assert(about.parent == 3 and about.group == 5 and about.ended and about.words[2] == "b c" and about.env[1] == "A=b")
  assert(programs.of_linux("", "", "") == nil)
end

local function test_the_mounts_of_an_environment()
  local text = "COSMIC_VOLUMES=;" .. Packed.pack({ "/n/a",
    "/w", "/w", "/w.db", "", "", "/", "c",
    "", "", "", "", "first", "", "",
    "/n/a", "/n/a", Packed.pack({ "unix", "/srv/a.sock", "0", "0", "b" }), "", "served", "/", "c",
    "/n", "/n", Packed.pack({ "services", "/srv" }), "", "served", "/", "c",
    "/v", "/v", "/v.db", "3", "", "/", "",
    "/m", "/m", "/v.db", "", "", "/c", "c",
    "/d", "/d", "/home", "", "system", "/", "c" })
  local env = { "A=b", text }
  assert(programs.began(env) == "/n/a" and programs.began({}) == nil)
  local mounted = programs.mounts(env)
  local said: mut {string} = {}
  for i, one in ipairs(mounted) do
    said[i] = one.path .. " " .. one.from .. " " .. tostring(one.snapshot) .. " " .. tostring(one.part)
  end
  assert(table.concat(said, "; ") == "/n/a /srv/a.sock nil b; /n /srv/ nil nil; /v /v.db 3 nil; /m /v.db nil c; /d /home nil nil", table.concat(said, "; "))
end

--- What macOS alone answers; the other systems have files for it or a host.
local function test_the_calls_of_macos()
  local own = sys.getpid()
  local pids, _, unlisted = sys.processes()
  local about, _, unknown = sys.process_about(own)
  local memory, _, unread = sys.process_memory(own)
  if assert(sys.uname()).sysname ~= "Darwin" then
    assert(unlisted == sys.ENOSYS and unknown == sys.ENOSYS and unread == sys.ENOSYS)
    return
  end
  local found = false
  for _, pid in ipairs(assert(pids)) do
    found = found or pid == own
  end
  assert(found and assert(about).parent == sys.getppid() and #programs.of_macos(assert(memory)).words > 0)
end
