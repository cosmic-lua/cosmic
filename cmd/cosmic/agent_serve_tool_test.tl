--- The command `cosmic agent serve`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
--- What the command loads, which the store of this module's run must hold.
local type _ = require("cmd.cosmic.agent")
local type _ = require("cmd.cosmic.verb_list")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- The command serves the files of the agent until a signal, and a second one says that the first one is there.
local function test_the_command(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env: {string: string} = { HOME = tmp, XDG_STATE_HOME = tmp .. "/s" }
  local options: Child.Options = { timeout_ns = Clock.seconds(20), cwd = tmp, env = env, stdout = "capture", stderr = "capture" }
  local program = Test.cosmic({ "agent", "serve" }, options)
  local socket = tmp .. "/s/cosmic/srv/claude.sock"
  Poll.run(function()
    local child <close> = assert(Child.start(program.argv, program.options))
    local deadline = Clock.monotonic_ns() + Clock.seconds(15)
    while true do
      local near, _ = Net.connect(Net.unix(socket))
      if near ~= nil then
        assert(near:close())
        break
      end
      if Clock.monotonic_ns() >= deadline then
        child:stop()!
        error("nothing listens at " .. socket .. ": " .. tostring(assert(child:wait()).stderr))
      end
      assert(Clock.sleep(Clock.ms(5)))
    end
    do
      local mounted <close> = assert(Directory.mount(tmp .. "/claude", Net.unix(socket)))
      assert(not mounted.closed)
      assert(assert(Fs.read(tmp .. "/claude/README")):find("ID/cons", 1, true) ~= nil)
    end
    local other = Test.cosmic({ "agent", "serve", "--port", "5640" }, options)
    local second = assert(Child.run(other.argv, other.options))
    assert(second.code == 5 and second.stderr!:find("^cosmic: agent: serve: [^\n]*claude%.sock: Address in use[^\n]*\n$") ~= nil, second.stderr)
    assert(sys.kill(child.pid, sys.SIGTERM))
    local ended = assert(child:wait())
    assert(ended.code == 0, ended.stderr)
  end)
end
