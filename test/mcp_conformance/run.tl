--- Runs the official MCP conformance suite (npm `@modelcontextprotocol/conformance`) against [`cosmic.mcp`], both sides:
--- its scenarios as a client test `server.tl`, and its mock servers test `client.tl`. It exits 1 where a check
--- that the revision requires fails and `failures.yml` does not list it, and where one it lists passes, so the list stays
--- true. The scenarios of extensions (tasks, DPoP and others) and those added since are run and shown, and fail nothing.
---
---     bin/cosmic test/mcp_conformance/run.tl
---
--- It needs node, npm and the npm registry: `package-lock.json` holds each package of the suite to a digest, and none of
--- their install scripts runs. [`.github/workflows/mcp-conformance.yml`] runs it weekly and for a pull request that changes MCP.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")

--- The revision of the specification whose required scenarios are run.
local REVISION <const> = "2026-07-28"
local SUITE <const> = "node_modules/@modelcontextprotocol/conformance/dist/index.js"

--- Runs `argv` in `dir`, its output this process's; whether it exited 0.
local function ran(argv: {string}, dir: string): (boolean) | (nil, Failure)
  local got, why = Child.run(argv, { cwd = dir, stdin = "null", timeout_ns = Clock.minutes(10) })
  if got == nil then return nil, why end
  return got.ok
end

--- Waits until something listens on `address`, up to a minute.
local function listens(address: Net.Address): (true) | (nil, Failure)
  local until_ns = Clock.monotonic_ns() + Clock.minutes(1)
  while true do
    local conn, why = Net.connect(address, { timeout_ns = Clock.seconds(1) })
    if conn ~= nil then
      conn:close()!
      return true
    end
    if Clock.monotonic_ns() >= until_ns then return nil, why end
    Clock.sleep(Clock.ms(200))!
  end
end

--- Runs both sides of the suite installed in `dir`, on the checkout `tree`; whether both came out as `failures.yml` says.
local function judged(dir: string, tree: string): (boolean) | (nil, Failure)
  local here = tree .. "/test/mcp_conformance"
  local node = assert(Proc.find("node"), "node is not on PATH")
  -- cosmic's client takes http to a loopback address, and not to the name `localhost`, which a resolver may send elsewhere.
  local suite = dir .. "/" .. SUITE
  local source = Fs.read(suite)!
  Fs.write(suite, (source:gsub("http://localhost:", "http://127.0.0.1:")))!
  local held = Net.listen(Net.tcp("127.0.0.1", 0))!
  local port = tostring(assert(held.address.port))
  held:close()!
  local origin = "http://127.0.0.1:" .. port
  local server <close> = Child.start({ tree .. "/bin/cosmic", here .. "/server.tl", "--http", "127.0.0.1:" .. port,
    "--anyone", "--origin", origin }, { cwd = tree, stdin = "null",
      timeout_ns = Clock.minutes(10) })!
  listens(Net.tcp("127.0.0.1", assert(math.tointeger(tonumber(port)))))!
  local rest: {string} = { "--requirements", REVISION, "--expected-failures", here .. "/failures.yml" }
  local serves = ran({ node, suite, "server", "--url", origin .. "/mcp", "-o", dir .. "/server", table.unpack(rest) }, dir)!
  server:close()!
  local asks = ran({ node, suite, "client", "--command", tree .. "/bin/cosmic " .. here .. "/client.tl", "-o", dir .. "/client",
    table.unpack(rest) }, dir)!
  return serves and asks
end

return function(_: {string}): integer
  local tree = Fs.absolute(".")!
  local here = tree .. "/test/mcp_conformance"
  local dir = Fs.mkdtemp("mcp-conformance-")!
  local _removed <close> = Defer.new(function() local _, _ = Fs.remove_tree(dir) end)
  for _, name in ipairs({ "package.json", "package-lock.json" }) do
    Fs.write(dir .. "/" .. name, Fs.read(here .. "/" .. name)!)!
  end
  local npm = assert(Proc.find("npm"), "npm is not on PATH")
  if not ran({ npm, "ci", "--ignore-scripts", "--no-audit", "--no-fund" }, dir)! then return 1 end
  return if judged(dir, tree)! then 0 else 1 end
end
