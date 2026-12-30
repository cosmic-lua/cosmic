--- `cosmic disk`: a volume served as a disk at a socket, until its input ends.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local disk_wire = require("internal.cosmic.disk_wire")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(60)

--- Sends `fields` on `conn`, and returns the reply.
local function ask(conn: Net.Conn, ...: string): {string}
  assert(disk_wire.send(conn, { ... }))
  return assert(disk_wire.receive(conn))
end

--- A disk of its own prints where it listens, serves the volume there, and ends with its input, taking its socket.
local function test_a_disk_serves_its_volume_until_its_input_ends(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local started = Test.cosmic({ "disk", tmp .. "/notes.db" }, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = LONG })
  local disk <close> = assert(Child.start(started.argv, started.options))
  local at = Stream.lines(assert(disk.stdout_stream)):next()
  assert(at ~= nil and at ~= false and at:sub(1, 1) == "/", tostring(at))
  Poll.run(function()
    local conn <close> = assert(Net.connect(Net.unix(at)))
    assert(ask(conn, "1", "hello", disk_wire.VERSION)[2] == "ok")
    local made = ask(conn, "2", "make", "/note", "file", "420", "")
    assert(made[2] == "ok", table.concat(made, " "))
    local opened = ask(conn, "3", "open", "/note", "w")
    assert(opened[2] == "ok", table.concat(opened, " "))
    assert(ask(conn, "4", "write", opened[3]!, "0", "kept")[2] == "ok")
  end)
  assert(assert(disk.stdin_stream):close())
  local ended = assert(disk:wait())
  assert(ended.code == 0, tostring(ended.code) .. " " .. tostring(ended.stderr))
  assert(Fs.stat(at) == nil, "the socket stays")
  local volume <close> = assert(Volume.open(tmp .. "/notes.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.read(tmp .. "/v/note") == "kept")
end

local function test_a_disk_needs_a_volume(tmp: string)
  local started = Test.cosmic({ "disk" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG, cwd = tmp })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 2, tostring(ran.code) .. " " .. tostring(ran.stderr))
  assert(tostring(ran.stderr):find("needs the file of a volume", 1, true) ~= nil, tostring(ran.stderr))
end
