--- build.confine's `hold_own`, the hold a sandboxed worker puts on itself
--- with [`Sandbox.restrict`], which is Landlock and seccomp and so a host
--- with Landlock's (`requires`: only Linux has it).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local confine = require("build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("build.confine_fake")

--- /proc, where the fake program a test starts finds itself; `nests`,
--- since the process it holds has a root of its own; and the program
--- itself, which the hold names.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "landlock" },
}

--- `words` as a Lua table of strings.
local function literal(words: {string}): string
  local quoted: mut {string} = {}
  for _, word in ipairs(words) do quoted[#quoted + 1] = string.format("%q", word) end
  return "{ " .. table.concat(quoted, ", ") .. " }"
end

--- Each of `argvs` as `literal` writes it.
local function each_literal(argvs: {{string}}): {string}
  local out: mut {string} = {}
  for _, argv in ipairs(argvs) do out[#out + 1] = literal(argv) end
  return out
end

--- What a process of this program says once it has held itself to
--- `words` ([`confine.hold_own`], the program run by none) and tried to
--- run each of `argvs`, one line each: "ran" and the code, or why not.
local function held_runs(words: {string}, argvs: {{string}}): string
  local chunk = string.format([=[
local Child = require("cosmic.child")
local confine = require("build.confine")
local ok, why = confine.hold_own(%s, false, {})
if not ok then
  local _, _ = require("cosmic.fs").put(1, "hold " .. why)
  return
end
local out: mut {string} = {}
local argvs: {{string}} = { %s }
for _, argv in ipairs(argvs) do
  local result, trouble = Child.run(argv, { timeout_ns = Child.FOREVER })
  out[#out + 1] = if result == nil then tostring(trouble) else "ran " .. tostring(result.code) end
end
local _, _ = require("cosmic.fs").put(1, table.concat(out, "\n"))
]=], literal(words), table.concat(each_literal(argvs), ", "))
  local started = Test.cosmic({ "-e", chunk }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  return assert(result.stdout)
end

--- The program is run by none of its names -- its own, a link to it,
--- /proc/self/exe -- though a grant names it `rx`, and a sibling program
--- in a directory granted `rx` still runs. A process of its own takes
--- the hold, which lasts for good.
local function test_hold_own_refuses_the_program_by_every_name(tmp: string)
  local sibling = assert(Fake.build(tmp .. "/sibling/fake", "build.confine_fake"))
  -- `itself` lists the running program first.
  local program = Array.at(confine.itself(), 1)
  assert(Fs.mkdirs(tmp .. "/links"))
  assert(Fs.symlink(program, tmp .. "/links/program"))
  local words: mut {string} = { "rx", Fs.dirname(sibling), "rx", tmp .. "/links", "calls", "fork", "profile", "system" }
  for _, path in ipairs(confine.itself()) do
    words[#words + 1] = "rx"
    words[#words + 1] = path
  end
  local said = held_runs(words, { { program }, { tmp .. "/links/program" }, { "/proc/self/exe" },
    { sibling, "exists", "/" } })
  local lines: mut {string} = {}
  for line in said:gmatch("[^\n]+") do lines[#lines + 1] = line end
  assert(#lines == 4, said)
  assert(lines[1]:find("Permission denied", 1, true), said)
  assert(lines[2]:find("Permission denied", 1, true), said)
  assert(lines[3]:find("Permission denied", 1, true), said)
  assert(lines[4] == "ran 3", said)
end

--- A grant above the program that would run it fails the hold, which
--- leaves the process as it was: Landlock cannot take back beneath a
--- grant what the grant gives.
local function test_hold_own_refuses_a_grant_that_runs_the_program_beneath_it(_: string)
  local program = Array.at(confine.itself(), 1)
  local said = held_runs({ "rx", Fs.dirname(program) }, {})
  assert(said:find("hold a grant runs ", 1, true), said)
  assert(said:find("may not run", 1, true), said)
end
