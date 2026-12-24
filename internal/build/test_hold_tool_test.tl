--- internal.build.test_hold's hold of a worker with `x` taken off this very
--- program, and the text it is handed on as. The restriction is
--- Landlock's, so a host with it (`requires`: only Linux has it).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local type Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local test_hold = require("internal.build.test_hold")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")

--- /proc, where the fake program a test starts finds itself; `nests`,
--- since the process it holds has a root of its own; and the program
--- itself, which the hold names.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "landlock" },
}

--- A grant that gives `x` loses it, and what beneath it may still run is
--- granted again with its letters: the program's own grant gives none of
--- it, and a directory above the program gives each entry but the one on
--- the way to it.
local function test_without_takes_x_off_the_program_alone(tmp: string)
  assert(Fs.mkdirs(tmp .. "/bin/inner") and Fs.mkdirs(tmp .. "/bin/other"))
  assert(Fs.write(tmp .. "/bin/inner/program", "") and Fs.write(tmp .. "/bin/inner/beside", ""))
  local held = test_hold.without({ { path = tmp .. "/bin", letters = "rx" },
    { path = tmp .. "/data", letters = "rwc" } }, { tmp .. "/bin/inner/program" })
  local found: mut {string} = {}
  for _, grant in ipairs(held) do
    found[#found + 1] = grant.path .. " " .. grant.letters
  end
  table.sort(found)
  local want = { tmp .. "/bin r", tmp .. "/bin/inner/beside rx", tmp .. "/bin/other rx", tmp .. "/data rwc" }
  table.sort(want)
  assert(table.concat(found, "\n") == table.concat(want, "\n"), table.concat(found, "\n"))
end

--- A root caller's worker runs a copy of the core under a name no grant
--- has: the copy reads where the core it copies does, and no other file
--- is granted for it.
local function test_a_copy_of_a_granted_core_reads_as_the_core_does(tmp: string)
  assert(Fs.mkdirs(tmp .. "/cache") and Fs.mkdirs(tmp .. "/run"))
  local core, copy = tmp .. "/cache/core-1-ab", tmp .. "/run/core-1-ab"
  assert(Fs.write(core, "same") and Fs.write(copy, "same") and Fs.write(tmp .. "/run/core-1-cd", "other"))
  local function said(paths: {test_hold.Path}, running: string): string
    local out: mut {string} = {}
    for _, grant in ipairs(test_hold.with_copy(paths, running)) do
      out[#out + 1] = grant.letters .. " " .. grant.path:sub(#tmp + 2)
    end
    return table.concat(out, ", ")
  end
  local granted: {test_hold.Path} = { { path = core, letters = "rx" } }
  assert(said(granted, copy) == "r run/core-1-ab, rx cache/core-1-ab", said(granted, copy))
  assert(said(granted, core) == "rx cache/core-1-ab", said(granted, core))
  assert(said(granted, tmp .. "/run/core-1-cd") == "rx cache/core-1-ab")
  assert(said({ { path = core, letters = "x" } }, copy) == "x cache/core-1-ab")
  assert(said({ { path = tmp .. "/cache", letters = "r" } }, copy) == "r cache")
end

--- A hold's text reads back as it was written, and a line no hold has is
--- refused.
local function test_a_hold_reads_back_as_written()
  local text = assert(test_hold.encode({ paths = { { path = "/tree", letters = "r" } }, promises = { "jit" },
    rlimits = { core = 0, nofile = 9, cpu = 4 }, sockets = true, runner_pids = "pid:[1]", runner_net = "net:[2]" }))
  assert(text == "sockets\nrunner pid:[1]\nrunner net:[2]\npath r /tree\npromise jit\nlimit core 0\n" ..
      "limit nofile 9\nlimit cpu 4", text)
  local back = assert(test_hold.decode(text))
  assert(test_hold.encode(back) == text)
  local setid = assert(test_hold.decode("promise fattr\npromise setid"))
  assert(table.concat(setid.promises, " ") == "fattr setid", table.concat(setid.promises, " "))
  for _, line in ipairs({ "promise nest", "path r relative", "limit stack 1" }) do
    local refused, why = test_hold.decode(line)
    assert(refused == nil and why:find(line, 1, true) ~= nil, why)
  end
  local newline, newline_why = test_hold.encode({ paths = { { path = "/a\nb", letters = "r" } }, promises = {},
    rlimits = {}, sockets = false, runner_pids = "", runner_net = "" })
  assert(newline == nil and newline_why:find("newline", 1, true) ~= nil, newline_why)
end

--- A worker whose scratch directory is its own in the sandbox's /tmp is
--- held to that directory in /tmp's place, and any other keeps /tmp.
local function test_an_own_scratch_hold_grants_its_directory_not_tmp()
  local merged: Sandbox.Policy = { grants = { { path = "/tmp", letters = "rwxc" }, { path = "/tree", letters = "r" } } }
  local function paths(hold: test_hold.Hold): string
    local out: mut {string} = {}
    for _, grant in ipairs(hold.paths) do
      out[#out + 1] = grant.letters .. " " .. grant.path
    end
    return table.concat(out, ", ")
  end
  local own = paths(test_hold.of_merged(merged, "/tmp/scratch"))
  assert(own == "rwxc /tmp/scratch, r /tree", own)
  local shared = paths(test_hold.of_merged(merged))
  assert(shared == "rwxc /tmp, r /tree", shared)
end

--- A process restricted with `x` taken off the program cannot run it by
--- its own name, by a link to it or by /proc/self/exe, and a sibling
--- program, in a directory granted `x`, still runs. A process of its own
--- takes the restriction, which lasts for good.
local function test_restricted_without_the_program_refuses_it_by_every_name(tmp: string)
  local sibling = assert(Fake.build(tmp .. "/sibling/fake", "internal.build.confine_fake"))
  -- `itself` lists the running program first.
  local program = Array.at(confine.itself(), 1)
  assert(Fs.mkdirs(tmp .. "/links"))
  assert(Fs.symlink(program, tmp .. "/links/program"))
  local grants: mut {string} = {}
  for _, path in ipairs({ Fs.dirname(sibling), tmp .. "/links", Fs.dirname(program) }) do
    grants[#grants + 1] = string.format("{ path = %q, letters = \"rx\" }", path)
  end
  local chunk = string.format([=[
local Child = require("cosmic.child")
local Sandbox = require("cosmic.sandbox")
local test_hold = require("internal.build.test_hold")
local grants: mut {Sandbox.Grant} = { { calls = "fork" } }
for _, grant in ipairs(test_hold.without({ %s }, test_hold.own_files())) do
  grants[#grants + 1] = { path = grant.path, letters = grant.letters }
end
assert(Sandbox.restrict({ grants = grants }))
local function ran(argv: {string}): string
  local result, trouble = Child.run(argv, { timeout_ns = Child.FOREVER })
  if result == nil then return tostring(trouble) end
  return "ran " .. tostring(result.code)
end
local out = {
  "program " .. ran({ %q }),
  "link " .. ran({ %q }),
  "exe " .. ran({ "/proc/self/exe" }),
  "sibling " .. ran({ %q, "exists", "/" }),
}
local _, _ = require("cosmic.fs").stdout:write(table.concat(out, "\n"))
]=], table.concat(grants, ", "), program, tmp .. "/links/program", sibling)
  local started = Test.cosmic({ "-e", chunk }, { timeout_ns = Child.FOREVER, stdout = "capture", stderr = "stdout" })
  local result = assert(Child.run(started.argv, started.options))
  local said = assert(result.stdout)
  assert(said:find("program child: start: Permission denied", 1, true), said)
  assert(said:find("link child: start: Permission denied", 1, true), said)
  assert(said:find("exe child: start: Permission denied", 1, true), said)
  assert(said:find("sibling ran 3", 1, true), said)
end
