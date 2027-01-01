--- The service of [`cosmic.volume.srv`], as a program that another one starts.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local String = require("cosmic.string")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- A program that got an encrypted volume from its parent serves it, as the service of a page or an app does.
local function test_a_started_program_serves_the_volume_of_its_parent(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local real = assert(sys.realpath(tmp))
  assert(Fs.write(real .. "/serve.tl", 'assert(require("cosmic.volume.srv").run("dump", arg[1]!))\n'))
  Poll.run(function()
    local volume <close> = assert(Volume.open(real .. "/v.db", { key = ("k"):rep(32) }))
    assert(volume:mount(real .. "/home"))
    assert(Fs.write(real .. "/home/f", "then"))
    local how = Test.cosmic({ real .. "/serve.tl", real .. "/home" }, { env = { HOME = real, XDG_STATE_HOME = real .. "/state" }, stdout = "inherit", stderr = "inherit", timeout_ns = Child.FOREVER })
    local _child <close> = assert(Child.start(how.argv, how.options))
    local socket = real .. "/state/cosmic/srv/dump.sock"
    local ends = Clock.monotonic_ns() + Clock.seconds(60)
    while Fs.stat(socket) == nil and Clock.monotonic_ns() < ends do
      assert(Clock.sleep(Clock.ms(20)))
    end
    local files <close> = assert(Directory.mount(real .. "/dump", Net.unix(socket)))
    local fd = assert(sys.open(real .. "/dump/new", sys.O_RDWR))
    assert(sys.write(fd, real .. "/home/f\n"))
    local copy = String.trim(assert(sys.read(fd, 1000)))
    assert(sys.close(fd))
    assert(Fs.write(real .. "/home/f", "now"))
    assert(Fs.read(real .. "/dump/" .. copy) == "then")
    files:close()
  end)
end
