--- Shared test helpers for testing [`Child.start`]'s `policy` on a live child (cosmic/child_policy_*_test.tl).
--- Detects when a start fails because the host does not support sandboxing, runs the fake program under a policy, and
--- sets up the directories for `nest` tests.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local Fake = require("cosmic.fake")
-- Required so the fake's main is included in each test's closure.
local _ = require("internal.build.child_policy_fake")

local record child_policy_fixture
  --- The fake's main, internal/build/child_policy_fake.tl: each test's fake runs it.
  FAKE: string

  --- The output and exit status of a fake case.
  record Outcome
    code: integer
    said: string
  end

  --- The program, a working directory and a directory every user may search.
  record Place
    probe: string
    work: string
  end

  --- Fixture for `nest` tests, built by [`nest_placed`]. Holds the fake program (`probe`), a working directory
  --- (`work`) with `ro/a` and `rw`, an `extra` directory granted only to the first sandbox, a `scratch` directory
  --- where a start by the fake builds its root, and the grants for the fake and working directories.
  record NestPlace
    probe: string
    work: string
    extra: string
    scratch: string
    grants: {Sandbox.Grant}
  end
end

--- Returns true if `why` is a start failure caused by the platform or host lacking Landlock, seccomp, user
--- namespaces, a root, or an idmapped mount (a container runtime may refuse an idmapped mount even on a file system
--- that supports it).
---
--- A host refusal of a root (EPERM, EACCES) matches the wording in core/sandbox_root.c. Any other errno except ENOSYS
--- (a kernel without the system call) does not match, so the test fails: that points to a path or mount point cosmic
--- created, or rarely a limit such as fs.mount-max. A refusal of the policy itself (`sandbox: policy: `, which may
--- mention Landlock or a namespace in its remedy) returns false, so the test fails.
function child_policy_fixture.unsandboxable(why: string): boolean
  if why:find("sandbox: policy: ", 1, true) then return false end
  for _, word in ipairs({ "Landlock", "seccomp", "not implemented", "namespace", "own /proc",
      "an idmapped mount of " }) do
    if why:find(word, 1, true) then return true end
  end
  return false
end

--- Returns the requirement name ([`Test.skip`]'s `need`) for a host refusal `why` identified by
--- [`child_policy_fixture.unsandboxable`]. A CI leg that promises that requirement fails instead of skipping. A
--- refusal of an idmapped mount, a namespace, or a root maps to `nest`, which promises a sandbox of a start's own.
function child_policy_fixture.need(why: string): string
  -- Checked before matching the namespace mentioned in its remedy.
  if why:find("own /proc", 1, true) ~= nil then return "own_proc" end
  if why:find("Landlock is not available", 1, true) ~= nil then return "landlock" end
  -- A kernel with an older Landlock only lacks that ABI version, which a leg promising `landlock` does not promise.
  local version = why:match("Landlock ABI (%d+)")
  if version ~= nil then return "landlock:" .. version end
  -- Message returned for ENOSYS, whether the kernel lacks Landlock or seccomp.
  if why:find("held by Landlock and seccomp", 1, true) ~= nil then return "sandbox" end
  return "nest"
end

--- Runs `program` with `args` under `policy` in `cwd` and returns its exit code and combined output (stderr merged
--- into stdout). Skips the test if the host does not support sandboxing. Fails the test if the start is refused for
--- another reason (use `refused` to test those). `fds` are extra descriptors passed to the child, as in
--- [`Child.start`]'s `fds`.
function child_policy_fixture.under(program: string, policy: Sandbox.Policy, cwd: string, args: {string},
                                    fds?: {integer:integer | string}): child_policy_fixture.Outcome
  local result, why = Child.run({ program, table.unpack(args) },
    { timeout_ns = Child.FOREVER, policy = policy, cwd = cwd, stdout = "capture", stderr = "stdout", fds = fds })
  if result == nil then
    assert(child_policy_fixture.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
    Test.skip(tostring(why), child_policy_fixture.need(tostring(why)))
    error("Test.skip ends the test where it is called")
  end
  return { code = result.code or -1, said = result.stdout or "" }
end

--- Returns the refusal message when starting `program` under `policy` in `cwd` fails, or "" if it starts. Skips the
--- test if the host caused the refusal.
function child_policy_fixture.refused(program: string, policy: Sandbox.Policy, cwd: string): string
  local handle, why = Child.start({ program, "print", "hi" }, { timeout_ns = Child.FOREVER, policy = policy, cwd = cwd })
  if handle ~= nil then
    local _, _ = handle:wait()
    return ""
  end
  -- Return a policy refusal (no system call errno) as the result; skip on a host refusal.
  if why.errno ~= 0 and child_policy_fixture.unsandboxable(tostring(why)) then
    Test.skip(tostring(why), child_policy_fixture.need(tostring(why)))
  end
  return tostring(why)
end

--- Returns the integer value of an octal permission mode.
local function octal(text: string): integer
  return assert(math.tointeger(tonumber(text, 8)))
end

--- Builds the fake and a working directory in `tmp`, making them accessible to all users regardless of umask because
--- a sandbox's own user must traverse the host tree.
function child_policy_fixture.placed(tmp: string): child_policy_fixture.Place
  searchable.open(tmp)
  local probe = assert(Fake.build(tmp .. "/fake", child_policy_fixture.FAKE))
  assert(sys.chmod(probe, octal("755")))
  searchable.open(Fs.dirname(probe))
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  assert(sys.chmod(work, octal("755")))
  return { probe = probe, work = work }
end

--- Builds a [`NestPlace`] in the test's temporary directory `tmp`, using resolved real paths that match how a sandbox
--- root binds grants and how mountinfo lists them.
function child_policy_fixture.nest_placed(tmp: string): child_policy_fixture.NestPlace
  local base = assert(sys.realpath(searchable.open(tmp)))
  local probe = assert(Fake.build(base .. "/fake", child_policy_fixture.FAKE))
  local work = base .. "/work"
  assert(Fs.mkdirs(work .. "/ro"))
  assert(Fs.mkdirs(work .. "/rw"))
  assert(Fs.mkdirs(base .. "/extra"))
  assert(Fs.write(work .. "/ro/a", "alpha\n"))
  assert(Fs.write(base .. "/extra/e", "epsilon\n"))
  local scratch = base .. "/scratch"
  assert(Fs.mkdirs(scratch))
  searchable.share(scratch)
  searchable.share(work .. "/rw")
  return { probe = probe, work = work, extra = base .. "/extra", scratch = scratch,
    grants = { { path = probe, letters = "rx" }, { path = work, letters = "r" },
      { path = work .. "/rw", letters = "rwc" } } }
end

--- Returns a copy of `grants` with `more` appended.
function child_policy_fixture.with(grants: {Sandbox.Grant}, ...: Sandbox.Grant): {Sandbox.Grant}
  local out: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(grants) do
    out[#out + 1] = grant
  end
  for _, grant in ipairs({ ... }) do
    out[#out + 1] = grant
  end
  return out
end

child_policy_fixture.FAKE = "internal.build.child_policy_fake"

--- Returns the names of policy `tmp` directories still present in the temporary directory.
function child_policy_fixture.sandbox_directories(): {string}
  local found: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(sys.getenv("TMPDIR") or "/tmp")))) do
    if name:find("^cosmic%-sandbox%-") then found[#found + 1] = name end
  end
  return found
end

--- Returns the user IDs (real, effective, saved, and filesystem) parsed from a /proc/self/status `Uid:` line printed
--- by `status-field Uid`.
function child_policy_fixture.uids(said: string): {integer}
  local found: mut {integer} = {}
  for number in said:gmatch("%d+") do
    found[#found + 1] = assert(math.tointeger(tonumber(number)))
  end
  return found
end

return child_policy_fixture
