--- The programs that run as files ([`cosmic.proc.srv`]).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Owners = require("internal.cosmic.owners")
local Packed = require("internal.cosmic.packed")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local programs = require("internal.cosmic.programs")
local Programs = require("cosmic.proc.srv")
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
    assert(own["user"] == Owners.user(sys.geteuid()) and #assert(Json.string_of(own["name"])) > 0)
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
    assert(bad == nil and why.message:find("Use kill, killgrp, signal or signalgrp", 1, true) ~= nil, why)
    assert(Fs.write(at .. "/ctl", "signal TERM"))
    assert(assert(child:wait()).signal == 15)
    local leader <close> = assert(Child.start(argv, { env = env, fds = fds, cwd = tmp, process_group = true, timeout_ns = Clock.seconds(60) }))
    assert(Fs.write(prog .. "/" .. tostring(leader.pid) .. "/ctl", "signalgrp 15"))
    assert(assert(leader:wait()).signal == 15)
    local _, gone = Fs.read(at .. "/status")
    assert(gone!.errno == sys.ENOENT, tostring(gone))
    mounted:close()
    files:close()
  end)
end

--- A program writes how it begins again at its number, and its starter finds that by the label, also after the files were served
--- anew.
local function test_how_a_program_begins_again(tmp: string)
  assert(Env.set("XDG_STATE_HOME", tmp .. "/state"))
  local prog = tmp .. "/prog"
  local record_ <const> = '{"argv":["edit","a b"],"dir":"/home"}\n'
  local script = "local Fs, sys = require('cosmic.fs'), require('cosmic.sys')\n" ..
    "print(Fs.write('" .. prog .. "/' .. tostring(sys.getpid()) .. '/resume', assert(arg)[1]!))\n"
  local function run(text: string, label?: string): string
    local argv, env, fds = Proc.relaunch_command({ "-e", script, text })
    assert(argv ~= nil, tostring(env))
    local its = Env.all()
    for name, value in pairs(env or {}) do
      its[name] = value
    end
    if label ~= nil then its["COSMIC_RESUME"] = label end
    local ran = assert(Child.run(argv, { env = its, fds = fds, timeout_ns = Clock.seconds(60), stdout = "capture", stderr = "capture" }))
    assert(ran.code == 0, ran.stderr)
    return ran.stdout!
  end
  for round = 1, 2 do
    Poll.run(function()
      local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), Programs.open()))
      local _mounted <close> = assert(Directory.mount(prog, files.server!.listener.address))
      if round == 1 then
        assert(run('{"dir": "/home", "argv": ["edit", "a b"], "more": 1}', "7"):find("^true"))
        assert(run(record_):find("gave it no COSMIC_RESUME", 1, true))
        assert(run('{"dir": "home", "argv": ["edit"]}', "8"):find("use: ", 1, true))
        assert(run('{"dir": "/", "argv": [1]}', "8"):find("must be a string", 1, true))
      end
      assert(table.concat(assert(Fs.list(prog .. "/resume"))) == "7")
      assert(assert(Fs.read(prog .. "/resume/7")) == record_)
      if round == 2 then
        assert(Fs.write(prog .. "/resume/7", ""))
        local gone, why = Fs.read(prog .. "/resume/7")
        assert(gone == nil and why.errno == sys.ENOENT, tostring(why))
      end
    end)
  end
end

--- Each system's own form.
local function test_what_the_systems_say()
  local start = programs.of_macos(string.pack("<i4", 2) .. "/bin/sh\0\0\0\0sh\0\0A=b\0\0\0C=\0\0apple\0")
  assert(#start.words == 2 and start.words[1] == "sh" and start.words[2] == "")
  assert(table.concat(start.env, " ") == "A=b C= apple")
  assert(#programs.of_macos("").words == 0)
  local about = assert(programs.of_linux("7 (a) R 1 (b)) Z 3 5 5 0 -1", "a\0b c\0", "A=b\0", nil, 9))
  assert(about.name == "a) R 1 (b)" and about.uid == 9 and about.parent == 3 and about.group == 5 and about.ended and about.words[2] == "b c" and about.env[1] == "A=b")
  assert(programs.of_linux("", "", "") == nil)
  assert(programs.own_number("Pid:\t70\nNSpid:\t70\t12\t1\nNSpgid:\t70\t9\n") == "1" and programs.own_number("Pid:\t70\n") == nil)
end

local function test_the_mounts_of_an_environment()
  local text = "COSMIC_VOLUMES=;" .. Packed.pack({ "/n/a",
    "/w", "/w", "/w.db", "", "", "/", "c",
    "", "", "", "", "first", "", "",
    "/n/a", "/n/a", Packed.pack({ "unix", "/srv/a.sock", "0", "0", "b" }), "", "served", "/", "c",
    "/n", "/n", Packed.pack({ "services", "/srv" }), "", "served", "/", "c",
    "/s", "/s", Packed.pack({ "volume", Packed.pack({ "tcp", "127.0.0.1", "564", "7", "" }) }), "", "served", "/", "c",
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
  assert(table.concat(said, "; ") == "/n/a /srv/a.sock nil b; /n /srv/ nil nil; /s 127.0.0.1:564 nil nil; /v /v.db 3 nil; /m /v.db nil c; /d /home nil nil", table.concat(said, "; "))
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
  assert(assert(about).uid == sys.geteuid() and #assert(about).name > 0)
  assert(found and assert(about).parent == sys.getppid() and #programs.of_macos(assert(memory)).words > 0)
end
