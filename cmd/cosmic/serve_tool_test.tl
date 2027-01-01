--- The command `cosmic serve`.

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
local type _ = require("cmd.cosmic.serve")
local type _ = require("cmd.cosmic.verb_list")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- The command serves the files of `name` until a signal, and a second one says that the first one is there.
local function serves(tmp: string, name: string, words: string)
  unix_socket.skip_if_refused(tmp)
  local env: {string: string} = { HOME = tmp, XDG_STATE_HOME = tmp .. "/s", ANTHROPIC_API_KEY = "sk-hidden" }
  local options: Child.Options = { timeout_ns = Clock.seconds(50), cwd = tmp, env = env, stdout = "capture", stderr = "capture" }
  local program = Test.cosmic({ "serve", name }, options)
  local socket = tmp .. "/s/cosmic/srv/" .. name .. ".sock"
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
      local mounted <close> = assert(Directory.mount(tmp .. "/files", Net.unix(socket)))
      assert(not mounted.closed)
      assert(assert(Fs.read(tmp .. "/files/README")):find(words, 1, true) ~= nil)
    end
    -- Another process of this user cannot read the keys there. Only Linux has the file.
    local environment, _ = Fs.read(("/proc/%d/environ"):format(child.pid))
    assert(environment == nil or environment:find("sk-hidden", 1, true) == nil, "the key is in the environment of the service")
    local other = Test.cosmic(if name == "cmd" then { "serve", name } else { "serve", name, "--port", "5640" } end, options)
    local second = assert(Child.run(other.argv, other.options))
    assert(second.code == 5 and second.stderr!:find("^cosmic: serve: " .. name .. ": [^\n]*" .. name .. "%.sock: Address in use[^\n]*\n$") ~= nil, second.stderr)
    assert(sys.kill(child.pid, sys.SIGTERM))
    local ended = assert(child:wait())
    assert(ended.code == 0, ended.stderr)
  end)
end

local function test_claude(tmp: string) serves(tmp, "claude", "ID/cons") end
local function test_cmd(tmp: string) serves(tmp, "cmd", "Runs commands on the computer") end
local function test_unix(tmp: string) serves(tmp, "unix", "clone") end
