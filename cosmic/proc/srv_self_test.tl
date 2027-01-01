--- Who is `self` in [`cosmic.proc.srv`]. A module of its own, because it starts no program: so its sandbox has no directory of
--- the host, and lets it have a Unix socket everywhere.

local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local ninep_user = require("internal.cosmic.ninep_user")
local Poll = require("cosmic.poll")
local Programs = require("cosmic.proc.srv")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ loopback = { "127.0.0.1" } }

--- A program whose number the system does not confirm has no `self`, and is not taken for the program with the number that it
--- gives: here one that passes on what another sends, and one that comes over TCP.
local function test_self_is_no_other_program(tmp: string)
  unix_socket.skip_if_refused(tmp)
  Poll.run(function()
    local files <close> = assert(Directory.listen(Net.unix(tmp .. "/prog.sock"), Programs.open()))
    local over_tcp <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), Programs.open()))
    local near <close> = assert(Net.listen(Net.unix(tmp .. "/near.sock")))
    local passes = Poll.spawn(function()
      local client <close> = assert(near:accept())
      local there <close> = assert(Net.connect(files.server!.listener.address))
      local answers = Poll.spawn(function() local _, _ = Stream.copy(there, client) end)
      local named = ninep_user.named("1")
      while true do
        local got, _ = client:read()
        if got == nil or got == false then break end
        assert(there:write(assert(named:take(got))))
      end
      answers:cancel()
    end)
    do
      local direct <close> = assert(Directory.mount(tmp .. "/direct", files.server!.listener.address))
      assert(assert(Fs.read(tmp .. "/direct/self/ctl")) == tostring(sys.getpid()) .. "\n")
      direct:close()
      for _, address in ipairs({ near.address, over_tcp.server!.listener.address }) do
        local mounted <close> = assert(Directory.mount(tmp .. "/prog", address))
        assert(Fs.stat(tmp .. "/prog/" .. tostring(sys.getpid()) .. "/status") ~= nil)
        local text, why = Fs.read(tmp .. "/prog/self/ctl")
        assert(text == nil and why.errno == sys.ENOENT, tostring(text))
        mounted:close()
      end
    end
    passes:cancel()
  end)
end
