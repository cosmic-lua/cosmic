--- Shared test support for [`Sandbox.restrict`] tests on a live process (cosmic/sandbox_restrict_test.tl and
--- cosmic/sandbox_restrict_refusal_test.tl). Runs a child of this program (`cosmic -e`, started past its launcher)
--- that restricts itself and prints what it can and cannot do, then parses its output.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local ChildPolicy = require("internal.build.child_policy_fixture")

local record sandbox_restrict_fixture
  --- A child's exit code and output, with `name=value` lines indexed by name.
  record Said
    code: integer
    lines: mut {string:string}
    raw: string
  end

  --- Options for [`in_child`]. If `policy` is set, the child runs under it and uses only the policy's environment;
  --- otherwise, `env` is merged with the test's environment.
  record Options
    policy?: Sandbox.Policy
    env?: {string:string}
  end
end

--- Prelude run by the child before restricting itself. It preloads the modules the child uses (because it may not be
--- able to read anything after) and defines reporting helpers:
--- - `say(name, ...)` prints `name=` and its values.
--- - `reads(path)` returns a file's contents or an error message.
--- - `writes(path)` creates a file or returns an error message.
--- - `limit(resource)` returns a resource limit as "soft hard".
local PRELUDE <const> = [[
local sys = require("cosmic.sys")
local Sandbox = require("cosmic.sandbox")
local Child = require("cosmic.child")
local Net = require("cosmic.net")
local Store = require("cosmic.store")
local Fs = require("cosmic.fs")
local function say(name: string, ...: any)
  local words: mut {string} = {}
  for i = 1, select("#", ...) do words[#words + 1] = tostring((select(i, ...))) end
  print(name .. "=" .. table.concat(words, " "))
end
local function reads(path: string): string
  local fd, why = sys.open(path, sys.O_RDONLY)
  if fd == nil then return "denied: " .. why end
  local data = sys.read(fd, 100)
  local _, _ = sys.close(fd)
  return data or ""
end
local function writes(path: string): string
  local fd, why = sys.open(path, sys.O_WRONLY | sys.O_CREAT, 420)
  if fd == nil then return "denied: " .. why end
  local _, _ = sys.close(fd)
  return "wrote"
end
--- A limit as "soft hard", or "none" where it cannot be read.
local function limit(resource: integer): string
  local held = sys.getrlimit(resource)
  if held == nil then return "none" end
  return tostring(held.soft) .. " " .. tostring(held.hard)
end
local _, _, _, _, _, _, _ = Child, Net, Store.alone, Fs, reads, writes, limit
]]

--- Runs `chunk` after `PRELUDE` in a child of this program and returns its output. Skips the test if the child
--- reports `skip=` with a reason, which happens when the host kernel lacks Landlock.
function sandbox_restrict_fixture.in_child(chunk: string, opts?: sandbox_restrict_fixture.Options): sandbox_restrict_fixture.Said
  local env: mut {string:string} = {}
  for name, value in pairs(Test.environment()) do
    env[name] = value
  end
  for name, value in pairs((opts and opts.env) or {}) do
    env[name] = value
  end
  -- A policy's `env` and `set_env` are a restricted child's whole environment.
  local started = Test.cosmic({ "-e", PRELUDE .. chunk }, {
    env = if opts ~= nil and opts.policy ~= nil then nil else env end, stdout = "capture", stderr = "stdout", policy = opts and opts.policy,
    timeout_ns = Clock.seconds(60) })
  local result, why = Child.run(started.argv, started.options)
  if result == nil and opts ~= nil and opts.policy ~= nil and ChildPolicy.unsandboxable(tostring(why)) then
    Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
  end
  local ran = assert(result, tostring(why))
  local said: sandbox_restrict_fixture.Said = { code = ran.code or -1, lines = {}, raw = ran.stdout or "" }
  for line in said.raw:gmatch("[^\n]+") do
    local name, value = line:match("^([%w_]+)=(.*)$")
    if name ~= nil and value ~= nil then said.lines[name] = value end
  end
  local skip = said.lines["skip"]
  if skip ~= nil then Test.skip(skip, ChildPolicy.need(skip)) end
  assert(ran.code == 0, "the child exited with code " .. tostring(ran.code) .. ": " .. said.raw)
  return said
end

return sandbox_restrict_fixture
