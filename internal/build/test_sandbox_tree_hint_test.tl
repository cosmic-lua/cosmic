--- End to end, what a failure says of a socket a sandboxed test made without declaring a loopback address, and of a file of the tree it
--- read by a relative path without declaring it: the file exists in the
--- tree and is not in the worker's sandbox, which only a run whose own
--- workers are sandboxed tells from a file that is not there.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local sys = require("cosmic.sys")
local nested = require("internal.build.nested_test_fixture")

--- `cosmic test` with sandboxed workers, nested in this test's own sandbox
--- (`nests`), and the variables that hold a run to sandboxing, which a
--- case whose run sandboxed none of its workers reads to skip.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
  timeout = 120,
}

local function test_an_undeclared_tree_file_read_by_a_relative_path_names_the_grant(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite/data"))
  assert(Fs.write(root .. "/fixture.txt", "top\n"))
  assert(Fs.write(root .. "/suite/data/present.txt", "here\n"))
  assert(Fs.write(root .. "/suite/data/granted.txt", "granted\n"))
  assert(Fs.write(root .. "/suite/run.sh", "#!/bin/sh\necho ran\n", 493))
  assert(Fs.write(root .. "/suite/plain.sh", "#!/bin/sh\necho ran\n", 420))
  assert(Fs.write(root .. "/suite/undeclared_test.tl", [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/data/granted.txt", letters = "r" }, { path = "suite/run.sh", letters = "r" },
  { path = "suite/plain.sh", letters = "rx" } } }

local function test_listen()
  assert(Net.listen(Net.tcp("127.0.0.1", 0)))
end

local function test_plain()
  local result, why = Child.run({ "suite/plain.sh" }, { timeout_ns = 10000000000 })
  assert(result ~= nil, tostring(why))
end

local function test_run()
  local result, why = Child.run({ "suite/run.sh" }, { timeout_ns = 10000000000 })
  assert(result ~= nil, tostring(why))
end

local function test_top()
  assert(Fs.read("fixture.txt"))
end

local function test_nested()
  assert(Fs.read("suite/data/present.txt"))
end

local function test_absent()
  assert(Fs.read("suite/data/absent.txt"))
end

local function test_granted()
  assert(assert(Fs.read("suite/data/granted.txt")) == "granted\n")
end

local function test_url()
  error("http://example.com/fixture.txt: No such file or directory")
end
]]))
  local ran = nested.run({ "--all" }, { cwd = root, set = { COSMIC_VERDICT_CACHE = "0" },
    unset = { "COSMIC_TEST_SANDBOX" }, timeout_ns = Clock.seconds(100) })
  local text = ran.text
  assert(not ran.result.ok, text)
  if text:find("no worker can be sandboxed here", 1, true) then
    if assert(sys.uname()).sysname == "Linux" then
      Test.skip(confine.unsandboxed_reason(text), "nest")
    end
    return
  end
  --- What the run said of `test`'s failure, up to where it says to rerun it.
  local function failure(name: string): string
    local said = text:match("FAIL  suite.undeclared_test " .. name .. "(.-)rerun:")
    assert(said ~= nil, name .. ": " .. text)
    return said
  end
  local function hint(path: string): string
    return path .. " is not in this test's sandbox, though it is in the tree: grant it in " ..
      "Test.policy { grants = { { path = \"" .. path .. "\", letters = \"r\" } } } " ..
      "(see cosmic docs cosmic.test)"
  end
  local top = failure("test_top")
  assert(top:find("fixture.txt: No such file or directory", 1, true), top)
  assert(top:find("\n  " .. hint("fixture.txt"), 1, true), top)
  local inner = failure("test_nested")
  -- A file in a directory is told the directory's grant too.
  assert(inner:find("\n  suite/data/present.txt is not in this test's sandbox, though it is in the tree: grant it " ..
      "in Test.policy { grants = { { path = \"suite/data/present.txt\", letters = \"r\" } } }, or, for a test " ..
      "that reads more of suite/data/, grant the directory: { path = \"suite/data/\", letters = \"r\" } " ..
      "(see cosmic docs cosmic.test)", 1, true), inner)
  -- Said once.
  local _, times = inner:gsub("is not in this test's sandbox", "")
  assert(times == 1, inner)
  -- A file that is not in the tree, a URL and a granted file are none of its business.
  for _, name in ipairs({ "test_absent", "test_url" }) do
    local said = failure(name)
    assert(not said:find("sandbox", 1, true), said)
  end
  assert(not text:find("FAIL  suite.undeclared_test test_granted", 1, true), text)
  -- A socket is told the declaration of a loopback address.
  local listened = failure("test_listen")
  assert(listened:find("\n  this test's module declares no loopback address, so its sandbox refuses every socket: if the " ..
      "test needs one, declare Test.policy { loopback = { \"127.0.0.1\" } }", 1, true), listened)
  -- A tree file declared `r` and started is told the `rx` grant.
  local run = failure("test_run")
  assert(run:find("\n  suite/run.sh is in this test's sandbox to read, not to run: grant it in Test.policy " ..
      "{ grants = { { path = \"suite/run.sh\", letters = \"rx\" } } }", 1, true), run)
  -- One it may run whose mode lets no one is told no grant.
  local plain = failure("test_plain")
  assert(not plain:find("grant it", 1, true), plain)
end
