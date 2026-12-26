--- `cosmic sh` on a terminal with a key for a model: words go to `cosmic agent`, which a server of the test's answers, and
--- commands to the shell. The agent holds its session in a sandbox, so the module needs a host that lets one nest.

local Child = require("cosmic.child")
local ChildPolicy = require("internal.build.child_policy_fixture")
local Choice = require("cosmic.agent.choice")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local agent_fixture = require("internal.build.agent_fixture")
local searchable = require("internal.build.searchable")
local sys = require("cosmic.sys")

Test.policy{
  profiles = { "system", "cosmic" },
  env = { "PATH", "TMPDIR" },
  loopback = { "127.0.0.1" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "nest" },
}

--- The words of the person's in the last message of the request `body`, and how many messages it has.
local function said(body: string): string, integer
  local asked = assert(Json.decode_object(body))
  local messages = assert(Json.array_of(asked["messages"]))
  return assert(Json.encode(messages[#messages]!)), #messages
end

local function test_words_go_to_the_agent_and_commands_to_the_shell(tmp: string)
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(probe)
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local work, home = base .. "/work", base .. "/home"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(home))
  searchable.share(work)
  searchable.share(home)
  local bodies: mut {string} = {}
  local shown = ""
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(agent_fixture.text_reply("answer " .. tostring(#bodies))))) }
  end }, function(address: Net.Address)
    local env: mut {string: string} = { HOME = home, TERM = "xterm", PS1 = "$ ", PWD = work, ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) }
    for name, value in pairs(Test.environment()) do
      if env[name] == nil and name ~= "XDG_CACHE_HOME" then env[name] = value end
    end
    local program = Test.cosmic({ "sh" }, { timeout_ns = Child.FOREVER, cwd = work, env = env })
    local on = assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 24, columns = 200 }))
    local seen = 1
    --- Waits for `text` on the terminal, after what was waited for before.
    local function sees(text: string)
      while true do
        local _, stop = shown:find(text, seen, true)
        if stop ~= nil then
          seen = stop + 1
          return
        end
        if ChildPolicy.unsandboxable(shown) then Test.skip(shown, ChildPolicy.need(shown)) end
        assert(Poll.readable(on.master, Clock.seconds(8)), ("%q is not in %q"):format(text, shown:sub(seen)))
        local part, _ = sys.read(on.master, 4096)
        assert(part ~= nil and part ~= "", ("%q is not in %q"):format(text, shown:sub(seen)))
        shown = shown .. part
      end
    end
    local function types(keys: string) assert(sys.write(on.master, keys) == #keys) end

    sees("Ctrl-T turns it")
    sees("$ ")
    types("cat strs.csv")
    sees("$ cat strs.csv")
    types("\r")
    sees("No such file")
    sees("$ ")
    types("export MY_TOKEN=abcd1234\r")
    sees("$ ")
    -- Words, with the sign before Enter.
    types("why did that fail?")
    sees("\u{2726} why did that fail?")
    assert(#bodies == 0)
    types("\r")
    sees("answer 1")
    sees("$ ")
    -- The next go on with the session, and a word alone answers.
    types("yes")
    sees("\u{2726} yes")
    types("\r")
    sees("answer 2")
    sees("$ ")
    -- The sign that was turned says where a line goes.
    types("what is this")
    sees("\u{2726} what is this")
    types("\20")
    sees("$ what is this")
    types("\r")
    sees("what: ")
    sees("$ ")
    -- What comes with its Enter was never shown with the sign.
    types("please say what this is\r")
    sees("please: ")
    sees("$ ")
    -- The lines of a text that goes on are the shell's.
    types("cat <<END\r")
    sees("> ")
    types("please water the plants")
    sees("> please water the plants")
    types("\rEND\r")
    sees("\27[?2004lplease water the plants\r\n")
    sees("$ ")
    -- What seems to be a key waits for a second Enter.
    types("my password is hunter2222")
    sees("\u{2726} my password is hunter2222")
    types("\r")
    sees("may hold a key")
    sees("\u{2726} my password is hunter2222")
    -- One typed before that was read is none.
    types("\21my password is hunter3333")
    sees("\u{2726} my password is hunter3333")
    types("\r\r")
    sees("may hold a key")
    sees("\u{2726} my password is hunter3333")
    assert(not Poll.readable(on.master, Clock.ms(500)) and #bodies == 2)
    types("\r")
    sees("answer 3")
    sees("$ ")
    -- A line given to the shell is the shell's at once, and one given to the agent shows its sign first.
    types("what is this")
    sees("\u{2726} what is this")
    types("\20\r")
    sees("what: ")
    sees("$ ")
    types("touch made.txt")
    sees("$ touch made.txt")
    types("\20\r")
    sees("\u{2726} touch made.txt")
    assert(not Poll.readable(on.master, Clock.ms(500)) and #bodies == 3 and not assert(Fs.status(work .. "/made.txt")).exists)
    -- So does one that took the place of a line with that sign.
    types("\21what is this")
    sees("\u{2726} what is this")
    types("\21touch made.txt\20\r")
    sees("\u{2726} touch made.txt")
    assert(not Poll.readable(on.master, Clock.ms(500)) and #bodies == 3)
    -- The model that was chosen meanwhile answers in the shell's own session.
    types("\21")
    assert(Choice.keep(home .. "/.config/cosmic/agent-model", "haiku"))
    types("and what is that?")
    sees("\u{2726} and what is that?")
    types("\r")
    sees("answer 4")
    sees("$ ")
    types("\21set -o nowords")
    sees("$ set -o nowords")
    types("\r")
    sees("$ ")
    types("what is this now")
    sees("$ what is this now")
    types("\21exit 0\r")
    while true do
      assert(Poll.readable(on.master, Clock.seconds(20)), "the shell did not end")
      local part, _ = sys.read(on.master, 4096)
      if part == nil or part == "" then break end
      shown = shown .. part
    end
    assert(assert(on.child:wait()).code == 0)
    assert(sys.close(on.master))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(#bodies == 4, tostring(#bodies) .. shown)
  assert(assert(Json.decode_object(bodies[3]!))["model"] == "claude-opus-5-6" and
      assert(Json.decode_object(bodies[4]!))["model"] == "claude-haiku-5-5", bodies[4]!)
  local first, count = said(bodies[1]!)
  assert(first:find("why did that fail?", 1, true) ~= nil and first:find("$ cat strs.csv  (1)", 1, true) ~= nil and
      first:find("abcd1234", 1, true) == nil and first:find("$ export (the rest", 1, true) ~= nil, first)
  local second, more = said(bodies[2]!)
  assert(second:find("yes", 1, true) ~= nil and second:find("strs.csv", 1, true) == nil and more > count, second)
end
