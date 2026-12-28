--- The MCP config of cosmic agent ([`cosmic.agent.mcp`]): what it takes and what it refuses.
local AgentMcp = require("cosmic.agent.mcp")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local type Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")

--- A server that never replies, and one that ends saying why: the system's programs.
Test.policy{ profiles = { "system" } }

--- The servers of the config `text`, or why there are none, as a test reads it.
local function loaded(tmp: string, text: string): ({AgentMcp.Server}) | (nil, Failure)
  local path = tmp .. "/mcp.json"
  assert(Fs.write(path, text))
  return AgentMcp.load(path)
end

local function test_a_config_names_servers_over_stdio_and_http_sandboxed_by_default(tmp: string)
  local servers = assert(loaded(tmp, [[{"servers": {
    "notes": {"command": ["/usr/bin/notes-mcp", "--dir", "/n"], "description": "my notes",
              "policy": {"grants": [{"path": "/tmp", "letters": "r"}, {"env": "NOTES_KEY"}]}},
    "docs": {"url": "https://docs.example.com/mcp"},
    "mine": {"command": ["/opt/srv"], "sandbox": "off"}
  }}]]))
  assert(#servers == 3)
  local docs, mine, notes = servers[1], servers[2], servers[3]
  assert(docs.name == "docs" and docs.url == "https://docs.example.com/mcp" and docs.policy == nil)
  assert(mine.name == "mine" and mine.policy == nil and assert(mine.command)[1] == "/opt/srv")
  assert(notes.name == "notes" and notes.description == "my notes" and assert(notes.command)[3] == "/n")
  local policy = assert(notes.policy)
  assert(assert(policy.setup).tmp == true and Sandbox.env(policy)[1] == "NOTES_KEY", "the config's policy is merged with the default")
  local granted = false
  for _, grant in ipairs(Sandbox.paths(policy)) do
    if grant.path == "/tmp" then granted = true end
  end
  assert(granted and #(policy.grants or {}) > 1, "the system profile's grants are merged in")
  local bare = assert(loaded(tmp, '{"servers": {"plain": {"command": ["/p"]}}}'))
  local held = assert(assert(bare[1]).policy)
  assert(assert(held.setup).tmp == true and #Sandbox.connects(held) == 0 and #Sandbox.env(held) == 0,
    "a server with no policy is held to the default: no host, no key")
  local set = AgentMcp.new(servers, tmp)
  local listed, _ = Json.encode(AgentMcp.listed(set))
  assert(listed == '[{"name":"docs","reached":"http"},{"name":"mine","reached":"unsandboxed"},' ..
      '{"description":"my notes","name":"notes","reached":"sandboxed"}]', listed)
end

local function test_a_config_it_cannot_follow_is_refused_naming_what(tmp: string)
  local cases: {{string}} = {
    { "not json", "mcp config:" },
    { '{"servers": {}, "extra": 1}', "no such key \"extra\"" },
    { '{"servers": []}', "servers: want an object" },
    { '{"servers": {"Bad-Name": {"command": ["x"]}}}', "a name uses lower-case" },
    { '{"servers": {"a": {}}}', "give one of command, url and socket" },
    { '{"servers": {"a": {"command": ["x"], "url": "https://x"}}}', "give one of command, url and socket" },
    { '{"servers": {"a": {"socket": "/s", "url": "https://x"}}}', "give one of command, url and socket" },
    { '{"servers": {"a": {"socket": "s"}}}', "servers.a.socket: want the absolute path" },
    { '{"servers": {"a": {"socket": "/d/../s"}}}', "servers.a.socket: want the absolute path" },
    { '{"servers": {"a": {"socket": "/s", "policy": {}}}}', "takes no policy and no sandbox" },
    { '{"servers": {"a": {"command": []}}}', "want a list of strings" },
    { '{"servers": {"a": {"command": ["/x", 1]}}}', "want a list of strings" },
    { '{"servers": {"a": {"url": "ftp://x"}}}', "want an http:// or https:// URL" },
    { '{"servers": {"a": {"url": "https://x", "sandbox": "off"}}}', "takes no policy and no sandbox" },
    { '{"servers": {"a": {"command": ["/x"], "sandbox": "maybe"}}}', "want \"on\" or \"off\"" },
    { '{"servers": {"a": {"command": ["/x"], "sandbox": "off", "policy": {}}}}', "the sandbox off takes no policy" },
    { '{"servers": {"a": {"command": ["/x"], "policy": {"grants": [{"path": "/", "letters": "xr"}]}}}}', "servers.a.policy:" },
    { '{"servers": {"a": {"command": ["/x"], "policy": {"grants": [{"path": ".", "letters": "r"}]}}}}', "\".\" is relative" },
    { '{"servers": {"a": {"command": ["/x"], "policy": {"grants": [{"path": "/d", "from": "d", "letters": "r"}]}}}}',
      "\"d\" is relative" },
    { '{"servers": {"a": {"command": ["/x"], "policy": {"grants": [{"at_most": "d", "letters": "r"}]}}}}', "\"d\" is relative" },
    { '{"servers": {"a": {"command": ["/x/../y"]}}}', "absolute path" },
    { '{"servers": {"a": {"command": ["/x"], "tools": 1}}}', "no such key \"tools\"" },
  }
  for _, case in ipairs(cases) do
    local text, want = assert(case[1]), assert(case[2])
    local servers, why = loaded(tmp, text)
    assert(servers == nil and tostring(why):find(want, 1, true) ~= nil, text .. " -> " .. tostring(why))
  end
  local none, why = AgentMcp.load(tmp .. "/missing.json")
  assert(none == nil and tostring(why):find("missing.json", 1, true) ~= nil, tostring(why))
end

--- A server that has no policy is named as one the run's mark does not find; one under a policy is not, whatever it
--- reads.
local function test_a_server_without_a_policy_is_named_unmarked(tmp: string)
  local servers = assert(loaded(tmp, '{"servers": {"held": {"command": ["/x"]}, ' ..
      '"off": {"command": ["/x"], "sandbox": "off"}, "url": {"url": "https://x"}, ' ..
      '"wide": {"command": ["/x"], "policy": {"grants": [{"path": "/", "letters": "r"}]}}}}'))
  assert(table.concat(AgentMcp.unmarked(servers), " ") == "off")
end

--- The run's mark is joined to the policy of a server it starts: one whose policy names another is refused, as a union
--- refuses it.
local function test_a_server_starts_under_the_runs_mark(tmp: string)
  local own, runs = assert(Sandbox.mark()), assert(Sandbox.mark())
  local servers = assert(loaded(tmp, '{"servers": {"a": {"command": ["/bin/sh"], "policy": {"grants": ' ..
      '[{"profile": "system"}], "setup": {"mark": ' .. Json.quote(own) .. '}}}}}'))
  local set = AgentMcp.new(servers, tmp, nil, runs)
  local tools, why = AgentMcp.tools(set, "a")
  AgentMcp.close(set)
  assert(tools == nil and tostring(why):find("setup.mark: given two values", 1, true) ~= nil, tostring(why))
end

local function test_a_server_not_configured_is_named_so(tmp: string)
  local set = AgentMcp.new({}, tmp)
  local tools, why = AgentMcp.tools(set, "nope")
  assert(tools == nil and tostring(why):find("none is configured", 1, true) ~= nil, tostring(why))
  local other = AgentMcp.new(assert(loaded(tmp, '{"servers": {"a": {"command": ["/x"]}}}')), tmp)
  local called, called_why = AgentMcp.call(other, "b", "t", {})
  assert(called == nil and tostring(called_why):find("the servers: a", 1, true) ~= nil, tostring(called_why))
  AgentMcp.close(other)
end

--- A program is named by its absolute path, and one in the working directory, which the tools write, is not run.
local function test_a_program_the_tools_could_write_is_not_run(tmp: string)
  for _, program in ipairs({ "./srv", "srv", "bin/srv" }) do
    local servers, why = loaded(tmp, '{"servers": {"a": {"command": ["' .. program .. '"], "sandbox": "off"}}}')
    assert(servers == nil and tostring(why):find("absolute path", 1, true) ~= nil, program .. ": " .. tostring(why))
  end
  local planted = tmp .. "/srv"
  assert(Fs.write(planted, "#!/bin/sh\n"))
  local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"a": {"command": ["' .. planted .. '"], "sandbox": "off"}}}')),
    tmp)
  local tools, why = AgentMcp.tools(set, "a")
  assert(tools == nil and tostring(why):find("which the tools may write", 1, true) ~= nil, tostring(why))
  assert(set.handles["a"] == nil)
end

--- A directory a grant lets the tools write runs no program either, by its own name or through a link in it; one the
--- tools only read does.
local function test_a_program_under_a_writable_grant_is_not_run(tmp: string)
  local work, granted, read = tmp .. "/work", tmp .. "/granted", tmp .. "/read"
  for _, dir in ipairs({ work, granted, read }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(granted .. "/srv", "#!/bin/sh\nexit 3\n", 0x1ed))
  assert(Fs.write(read .. "/srv", "#!/bin/sh\nexit 3\n", 0x1ed))
  assert(Fs.symlink(read .. "/srv", granted .. "/link"))
  assert(Fs.symlink(granted .. "/srv", read .. "/link"))
  local tools: Sandbox.Policy = { grants = { { path = work, letters = "rwxc" }, { path = granted, letters = "rw" },
    { path = read, letters = "rx" } } }
  local function why_of(program: string): string
    local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"a": {"command": ["' .. program .. '"], "sandbox": "off"}}}')),
      work, tools)
    local listed, why = AgentMcp.tools(set, "a")
    assert(listed == nil, program)
    AgentMcp.close(set)
    return tostring(why)
  end
  for _, program in ipairs({ granted .. "/srv", granted .. "/link", read .. "/link" }) do
    local why = why_of(program)
    assert(why:find("it is not run", 1, true) ~= nil, program .. ": " .. why)
  end
  local ran = why_of(read .. "/srv")
  assert(ran:find("it is not run", 1, true) == nil, ran)
end

--- A server starts in /, where no tool writes, and not in the working directory.
local function test_a_server_starts_outside_the_working_directory(tmp: string)
  for _, sandbox in ipairs({ ', "sandbox": "off"', "" }) do
    local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"s": {"command": ["/bin/sh", "-c", ' ..
        '"read line; pwd -P >&2; exit 3"]' .. sandbox .. '}}}')), tmp)
    local _, why = AgentMcp.tools(set, "s")
    assert(tostring(why):find("standard error:\n/\n", 1, true) ~= nil, tostring(why))
    AgentMcp.close(set)
  end
end

--- A call cut off before its reply (the snippet's time ran out) ends its server, which may be out of step, and the
--- next call starts another, rather than read the reply the first was owed.
local function test_a_call_cut_off_ends_its_server(tmp: string)
  local usr, _ = Fs.status("/usr/bin/sleep")
  local sleep = if usr ~= nil and usr.exists then "/usr/bin/sleep" else "/bin/sleep" end
  local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"s": {"command": ["' .. sleep .. '", "1000"], ' ..
      '"sandbox": "off"}}}')), tmp)
  local said = "no answer"
  local started = false
  Poll.within(function()
    local task = Poll.spawn(function()
      local _, why = AgentMcp.tools(set, "s")
      said = tostring(why)
    end)
    local _, _ = task:join(Clock.ms(300))
    started = set.handles["s"] ~= nil and set.busy["s"] == 1
    task:cancel()
    local _, _ = task:join()
  end)
  assert(started, "the server ran, a call out to it")
  assert(said:find("cancelled", 1, true) ~= nil, said)
  assert(set.handles["s"] == nil and set.sessions["s"] == nil and set.busy["s"] == nil, "the server cut off was ended")
  AgentMcp.close(set)
end

--- A short line it writes before it ends is told whole, on a line of its own.
local function test_a_server_that_ends_unanswered_tells_a_short_line_whole(tmp: string)
  local line = "cosmic: refused: " .. string.rep("r", 83)
  local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"s": {"command": ["/bin/sh", "-c", ' ..
      Json.quote("read line; echo '" .. line .. "' >&2; exit 3") .. '], "sandbox": "off"}}}')), tmp)
  local _, why = AgentMcp.tools(set, "s")
  local said = tostring(why)
  assert(said:find("; the end of its standard error:\n" .. line .. "\n", 1, true) ~= nil, said)
  AgentMcp.close(set)
end

--- It writes much before it ends; only the end is kept and told.
local function test_a_server_that_ends_unanswered_tells_the_end_of_its_standard_error(tmp: string)
  local script = "read line; i=0; while [ $i -lt 8000 ]; do echo noise $i >&2; i=$((i+1)); done; " ..
    "echo 'boom: no token in NOTES_TOKEN' >&2; exit 3"
  local set = AgentMcp.new(assert(loaded(tmp, '{"servers": {"s": {"command": ["/bin/sh", "-c", ' ..
      Json.quote(script) .. '], "sandbox": "off"}}}')), tmp)
  local _, why = AgentMcp.tools(set, "s")
  local said = tostring(why)
  assert(said:find("the end of its standard error:\n[... ", 1, true) ~= nil, said)
  -- Whole lines alone: the first told starts where a line does.
  assert(said:find(" before %.%.%.%]\nnoise %d+\n") ~= nil, said)
  assert(said:find("boom: no token in NOTES_TOKEN\n", 1, true) ~= nil, said)
  assert(#said < 1400, "only the end is told: " .. tostring(#said))
  assert(set.handles["s"] == nil and set.tails["s"] == nil, "the server was ended and its tail let go")
  AgentMcp.close(set)
end
