--- A test worker collects Lua coverage from its first instruction:
--- COSMIC_COVERAGE_STARTUP, which the runner sets, keeps what ran before
--- the first window could open -- the command line's dispatch and every
--- module it loads -- in that first window. The core consumes the name
--- before any Lua runs, so the program never sees it. Run in fresh
--- processes, since this test's own worker opened its first window long
--- ago.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Runs a script whose own line 4 runs only while it loads, then prints
--- whether the name was visible and whether the first and second
--- windows each hold that line.
local function windows(tmp: string, startup: boolean): string
  local dir = tmp .. (if startup then "/startup" else "/plain" end)
  assert(Fs.mkdirs(dir))
  assert(Fs.write(dir .. "/windows.tl", [[
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")

local loaded = true

local function holds_load_line(): string
  local session = assert(Coverage.start())
  local hits = assert(Coverage.stop(session))
  return if (hits["windows"] or {})[4] == true then "held" else "missed" end
end

return function(): integer
  assert(loaded)
  local seen = if Env.get("COSMIC_COVERAGE_STARTUP") ~= nil then "seen" else "unseen" end
  local first = holds_load_line()
  print(seen, first, holds_load_line())
  return 0
end
]]))
  local env = Test.environment()
  if startup then env["COSMIC_COVERAGE_STARTUP"] = "1" else env["COSMIC_COVERAGE_STARTUP"] = nil end
  local started = Test.cosmic({ "windows.tl" },
    { env = env, cwd = dir, stdout = "capture", stderr = "capture",
      timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  return assert(r.stdout)
end

local function test_startup_collection_keeps_load_lines_in_the_first_window(tmp: string)
  local out = windows(tmp, true)
  assert(out == "unseen\theld\tmissed\n", "unexpected: " .. out)
end

local function test_without_it_load_lines_are_never_seen(tmp: string)
  local out = windows(tmp, false)
  assert(out == "unseen\tmissed\tmissed\n", "unexpected: " .. out)
end

--- Each window marks every line that runs in it, though the core gives the line hook each instruction once a window
--- (patch/lua/63-line-hook-once-skip.txt): one that ran in an earlier window, one a loop first reaches late, and the
--- line a window opens within, where a loop comes back to it.
local function test_each_window_holds_every_line_that_runs_in_it(tmp: string)
  assert(Fs.write(tmp .. "/again.tl", [[
local Coverage = require("cosmic.coverage")

local function step(i: integer): integer
  if i == 3 then
    return 0
  end
  return i
end

local function window(last: integer): string
  local session: Coverage.Session? = nil
  for i = 1, last do
    session = session or Coverage.start() step(i)
  end
  local hits = assert(Coverage.stop(assert(session)))
  local held: mut {string} = {}
  for _, line in ipairs({ 4, 5, 7, 13 }) do
    if (hits["again"] or {})[line] == true then held[#held + 1] = tostring(line) end
  end
  return table.concat(held, " ")
end

return function(): integer
  print(window(2)) print(window(3)) print(window(2)) print(window(3))
  return 0
end
]]))
  local started = Test.cosmic({ "again.tl" },
    { cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  assert(r.stdout == "4 7 13\n4 5 7 13\n4 7 13\n4 5 7 13\n", "unexpected: " .. tostring(r.stdout))
end
