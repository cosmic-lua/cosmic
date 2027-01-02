--- [`cosmic.agent.claude_answers`] with real processes. They are not Claude Code, but a script in its place.

local Child = require("cosmic.child")
local ClaudeAnswers = require("cosmic.agent.claude_answers")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Sessions = require("cosmic.agent.sessions")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "system" }, env = { "PATH" }, loopback = { "127.0.0.1" } }

--- Ends only by a signal.
local SCRIPT <const> = [[
#!/bin/sh
echo $$ >> "$0.pids"
while IFS= read -r line; do
  case $line in
    *wait*) ;;
    *) echo '{"type":"result","is_error":false,"result":"done","session_id":"s1"}' ;;
  esac
done
exec sleep 1000
]]

local function test_a_stop_at_any_time_leaves_no_process(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local script = tmp .. "/claude"
  assert(Fs.write(script, SCRIPT, 0x1ed))
  local claude = ClaudeAnswers.runner(function(words: {string}): (Program.Running) | (nil, Failure)
    return Program.here({ script, table.unpack(words, 2) })
  end)
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = "/", runners = { claude = claude } }))
    local files <close> = assert(Directory.serve(tmp .. "/n", agents.at))
    local talk = tmp .. "/n/" .. assert(Fs.read(tmp .. "/n/clone")):match("^(%w+)")!
    assert(Fs.append(talk .. "/ctl", "model claude\n"))
    for n = 0, 9 do
      assert(Fs.append(talk .. "/cons", "wait"))
      assert(Clock.sleep(Clock.ms(n)))
      assert(Fs.append(talk .. "/ctl", "stop\n"))
      while assert(Fs.read(talk .. "/status")):find('"idle"', 1, true) == nil do
        assert(Clock.sleep(Clock.ms(1)))
      end
    end
    assert(Fs.append(talk .. "/cons", "go"))
    assert(Fs.read(talk .. "/cons") == "done")
    for pid in assert(Fs.read(script .. ".pids")):gmatch("%d+") do
      while true do
        -- One that ended can stay as a zombie for as long as its parent likes.
        local state = assert(Child.run({ "/bin/ps", "-o", "stat=", "-p", pid }, { stdout = "capture", timeout_ns = Clock.seconds(5) })).stdout
        if state == "" or state!:find("^Z") ~= nil then break end
        assert(Clock.sleep(Clock.ms(5)))
      end
    end
    assert(not files.closed)
  end)
end
