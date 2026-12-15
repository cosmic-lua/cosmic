--- End to end, what a failure says of a host program a sandboxed test
--- started without declaring `system`, which only a run whose own workers
--- have the system's paths tells from one the host lacks: the case of
--- internal/build/test_sandbox_system_test.tl that starts /bin/sh and reads
--- /etc/passwd, so a host with neither skips it (`requires`).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local confine = require("internal.build.confine")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The system's own paths, which a run of `cosmic test` this module starts
--- gives its own workers; `nests`, since that run's workers are sandboxed
--- in a root of their own; `tool`: it starts this program; and the
--- variables that hold a run to sandboxing, which a case whose run
--- sandboxed none of its workers reads to skip (Test.skip).
Test.policy{
  profiles = { "system", "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/dev/urandom", letters = "r" },
    { path = "/bin/sh", letters = "r" }, { path = "/etc/passwd", letters = "r" }, { calls = "nest" } },
  env = { "COSMIC_SANDBOX", "COSMIC_TEST_SANDBOX" },
  requires = { "path:/bin/sh", "path:/etc/passwd" },
}

--- End to end: a sandboxed test that starts /bin/sh, or reads /etc,
--- without declaring `system` fails saying that is not in its sandbox and
--- what to declare -- where it checks the start's result, and where a
--- bare `assert` on it says nothing itself, as for a script whose `#!`
--- names /bin/sh, a copy of the shell whose ELF loader is not there, and a
--- bare name no PATH directory there holds -- and one that declares it runs /bin/sh, its failure
--- its own, saying nothing of the sandbox. A relative path or a URL a
--- failure names is not taken for one the sandbox left out.
local function test_a_host_program_a_sandboxed_test_does_not_declare_is_named(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/run.sh", "#!/bin/sh\nexit 0\n"))
  assert(Fs.chmod(root .. "/suite/run.sh", 0x1ed))
  -- A copy of the host's shell, an ELF its loader starts where the host
  -- has one, is in the tree, where the loader is not.
  local shell = assert(sys.realpath("/bin/sh"))
  local named = Sandbox.interpreter(shell)
  local loader: string? = if named ~= nil then named.path else nil end
  assert(Fs.write(root .. "/suite/copied", assert(Fs.read(shell))))
  assert(Fs.chmod(root .. "/suite/copied", 0x1ed))
  assert(Fs.write(root .. "/suite/undeclared_test.tl", [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/run.sh", letters = "rx" },
  { path = "suite/copied", letters = "rx" } } }

local function test_bare()
  local r, _ = Child.run({ "/bin/sh", "-c", "exit 0" }, { timeout_ns = Child.FOREVER })
  assert(r)
end

local function test_why()
  local r, why = Child.run({ "/bin/sh", "-c", "exit 0" }, { timeout_ns = Child.FOREVER })
  assert(r, why)
end

local function test_script()
  local r, _ = Child.run({ "/tree/suite/run.sh" }, { timeout_ns = Child.FOREVER })
  assert(r)
end

local function test_read()
  assert(Fs.read("/etc/passwd"))
end

local function test_name()
  local r, why = Child.run({ "sh", "-c", "exit 0" }, { timeout_ns = Child.FOREVER })
  assert(r, why)
end

local function test_loader()
  local r, why = Child.run({ "/tree/suite/copied", "-c", "exit 0" }, { timeout_ns = Child.FOREVER })
  assert(r, why)
end

local function test_relative()
  assert(Fs.read("suite/data/missing"))
end

local function test_url()
  error("http://example.com/x: No such file or directory")
end
]]))
  assert(Fs.write(root .. "/suite/declared_test.tl", [[
local Child = require("cosmic.child")
local Test = require("cosmic.test")

Test.policy { profiles = { "system" } }

local function test_declared()
  local r = assert(Child.run({ "/bin/sh", "-c", "exit 3" }, { timeout_ns = Child.FOREVER }))
  assert(r.code == 0, "ran|" .. tostring(r.code) .. "|end")
end
]]))
  local env = Test.environment()
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_SANDBOX"] = nil
  env["COSMIC_TEST_SANDBOX"] = nil
  local output = tmp .. "/out"
  local fd = assert(Fs.open_write(output)):release()
  local started = Test.cosmic({ "test", "--all" }, {
    cwd = root, env = env, stdout = fd, stderr = fd, process_group = true,
    timeout_ns = Clock.seconds(60),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  local text = assert(Fs.read(output))
  assert(result ~= nil and not result.ok, tostring(trouble) .. text)
  if text:find("no worker can be sandboxed here", 1, true) then
    if assert(sys.uname()).sysname == "Linux" then
      Test.skip(confine.unsandboxed_reason(text), "nest")
    end
    return
  end
  --- What the run said of `test`'s failure, up to where it says to rerun it.
  local function failure(test: string): string
    local said = text:match("FAIL  " .. test:gsub("%p", "%%%0") .. "(.-)rerun:")
    assert(said ~= nil, test .. ": " .. text)
    return said
  end
  local start_hint = "/bin/sh is not in this test's sandbox, which has nothing of /bin: " ..
    "a test that starts a host program grants it by its absolute path, in Test.policy " ..
    "{ grants = { ... } }, which gives its loader and libraries with it, or declares " ..
    "{ profiles = { \"system\" } } for all the system's programs (see cosmic docs cosmic.test)"
  local bare = failure("suite.undeclared_test test_bare")
  assert(bare:find("assertion failed!\n  " .. start_hint, 1, true), bare)
  local why = failure("suite.undeclared_test test_why")
  assert(why:find("child: start: No such file or directory: " .. start_hint, 1, true), why)
  local _, times = why:gsub(start_hint:gsub("%p", "%%%0"), "")
  assert(times == 1, why)
  local script = failure("suite.undeclared_test test_script")
  assert(script:find("/tree/suite/run.sh is a script /bin/sh runs, and " .. start_hint, 1,
    true), script)
  -- A bare name says the sandbox has none of the system's programs, and
  -- not that Proc.find answers where it is, which there it does not.
  local name = failure("suite.undeclared_test test_name")
  assert(name:find("\"sh\" is a bare name, and this test's sandbox has none of the system's " ..
      "programs a PATH search would find it among: a test that starts a host program", 1, true), name)
  assert(not name:find("answers where a shell would find it", 1, true), name)
  if loader ~= nil and loader:sub(1, 1) == "/" then
    local loaded = failure("suite.undeclared_test test_loader")
    local top = assert(loader:match("^/[^/]+"))
    assert(loaded:find("/tree/suite/copied is a program " .. loader .. " loads, and " .. loader ..
        " is not in this test's sandbox, which has nothing of " .. top, 1, true), loaded)
  end
  local read = failure("suite.undeclared_test test_read")
  assert(read:find("/etc/passwd is not in this test's sandbox, which has " ..
      "nothing of /etc: a test that reads the system's own files declares Test.policy " ..
      "{ profiles = { \"system\" } }", 1, true), read)
  -- Neither the tail of a relative path nor a URL's is a path the
  -- sandbox left out.
  for _, test in ipairs({ "test_relative", "test_url" }) do
    local said = failure("suite.undeclared_test " .. test)
    assert(not said:find("sandbox", 1, true), said)
  end
  local declared = failure("suite.declared_test test_declared")
  assert(declared:find("ran|3|end", 1, true), declared)
  assert(not declared:find("sandbox", 1, true), declared)
end
