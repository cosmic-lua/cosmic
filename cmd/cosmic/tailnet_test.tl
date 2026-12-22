--- `cosmic tailscale proxy` (cmd/cosmic/tailnet.tl)'s command line, with
--- the node and server stood in for: what a line asks for, and what it
--- refuses before a node starts.

local Help = require("cmd.cosmic.help.tailscale")
local tailnet = require("cmd.cosmic.tailnet")
local verb_spec = require("cmd.cosmic.verb_spec")
local bare = require("internal.build.bare")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

--- A run of `argv` with `files` to read: its exit code, the plan it
--- served (nil where it served none) and its complaints.
local function run(argv: {string}, files?: {string: string}): integer, tailnet.Plan?, string
  local said: mut {string} = {}
  local served: tailnet.Plan? = nil
  local io: tailnet.Io = {
    err = function(line: string) said[#said + 1] = line end,
    read = function(path: string): string?, string
      local text = (files or {})[path]
      if text == nil then return nil, path .. ": No such file or directory" end
      return text, ""
    end,
    data_dir = function(): string?, string return "/home/u/.local/share/cosmic", "" end,
    serve = function(plan: tailnet.Plan, _: function(line: string)): integer
      served = plan
      return bare.ok
    end,
  }
  local code = verb_spec.run("tailscale", Help, argv, function(line: verb_spec.Read): integer
    return tailnet.run(line, io)
  end,
    function(_: string) end, io.err)
  return code, served, table.concat(said, "\n")
end

local function test_defaults()
  local code, plan, said = run({ "tailscale", "proxy" })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "127.0.0.1:1080" and plan.listen.host == "127.0.0.1" and plan.listen.port == 1080)
  assert(plan.hostname == "cosmic-proxy" and plan.password == nil and not plan.ephemeral)
  assert(plan.state == "/home/u/.local/share/cosmic/tailnet/cosmic-proxy", plan.state)
end

local function test_options()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "[::1]:8080", "--hostname", "work-laptop",
    "--ephemeral", "--control-url", "https://hs.example" })
  assert(code == 0 and plan ~= nil, said)
  assert(plan.shown == "[::1]:8080" and plan.hostname == "work-laptop" and plan.ephemeral and plan.state == nil)
  assert(plan.control_url == "https://hs.example")
end

local function test_off_loopback_needs_a_password()
  local code, plan, said = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080" })
  assert(code == bare.refused and plan == nil and said:find("give --password-file", 1, true) ~= nil, said)
  local code2, plan2, said2 = run({ "tailscale", "proxy", "--listen", "0.0.0.0:1080", "--password-file", "pw" },
    { pw = "sesame\n" })
  assert(code2 == 0 and plan2 ~= nil and plan2.password == "sesame", said2)
  local code3, _, said3 = run({ "tailscale", "proxy", "--password-file", "pw" }, { pw = "\n" })
  assert(code3 == bare.refused and said3:find("1 to 255 bytes", 1, true) ~= nil, said3)
  local code4, _, said4 = run({ "tailscale", "proxy", "--password-file", "missing" })
  assert(code4 == bare.undone and said4:find("missing", 1, true) ~= nil, said4)
end

local function test_refusals()
  for _, line in ipairs({
      { "tailscale", "proxy", "extra" },
      { "tailscale", "proxy", "--listen", "localhost:1080" }, { "tailscale", "proxy", "--listen", "127.0.0.1:0" },
      { "tailscale", "proxy", "--hostname", "a.b" }, { "tailscale", "proxy", "--ephemeral", "--state", "/s" },
      { "tailscale", "proxy", "--bogus" },
  }) do
    local code, plan, said = run(line)
    assert(code == bare.refused and plan == nil and said:find("usage: cosmic tailscale proxy", 1, true) ~= nil,
      table.concat(line, " ") .. ": " .. said)
  end
end
