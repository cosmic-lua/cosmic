--- What the tests of [`Child.start`]'s `policy` on a live child share
--- (cosmic/child_policy_*_test.tl): when a start's refusal is the host
--- giving no sandbox, a fake run under a policy, and the place the
--- tests of `nest` run one in. Test support.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of each test's closure.
local _ = require("internal.build.child_policy_fake")

local record child_policy_fixture
  --- The fake's main, internal/build/child_policy_fake.tl: each test's fake runs it.
  FAKE: string

  --- What a case left and how its program ended.
  record Outcome
    code: integer
    said: string
  end

  --- The program, a working directory and a directory every user may search.
  record Place
    probe: string
    work: string
  end

  --- What a test of `nest` starts a fake in ([`nest_placed`]): the
  --- fake, a working directory holding `ro/a`, a directory `rw` beside
  --- it and one, `extra`, that only the first sandbox is given, the
  --- directory a start of the fake's own builds its root in, and the
  --- grants of the fake and the working directories.
  record NestPlace
    probe: string
    work: string
    extra: string
    scratch: string
    grants: {Sandbox.Grant}
  end
end

--- Whether `why`, a start's failure, is the platform or the host giving no
--- Landlock, seccomp, user namespace, root or idmapped mount (a container's
--- runtime may refuse one on a file system that supports it). A root the
--- host refuses (EPERM, EACCES) is told in those words by
--- core/sandbox_root.c's message; one that fails by another errno names none
--- of them but ENOSYS, a kernel with no such call, so the test fails: it is
--- a path or a mount point of cosmic's own making, or, seldom, a limit such
--- as fs.mount-max. A refusal
--- of the policy itself (`sandbox: policy: `, which may name Landlock or a
--- namespace in its remedy) is never the host's, so the test fails.
--- @param why the start's failure
--- @return whether the host, not the policy, is what refused
function child_policy_fixture.unsandboxable(why: string): boolean
  if why:find("sandbox: policy: ", 1, true) then return false end
  for _, word in ipairs({ "Landlock", "seccomp", "not implemented", "namespace", "own /proc",
      "an idmapped mount of " }) do
    if why:find(word, 1, true) then return true end
  end
  return false
end

--- The requirement a skip for `why`, a refusal [`child_policy_fixture.unsandboxable`] says is the host's, stands for
--- ([`Test.skip`]'s `need`), so that a CI leg that promises it fails rather than skip what it no longer checks. A
--- refusal of an idmapped mount, a namespace or a root is of `nest`, which promises a sandbox of a start's own.
--- @param why the start's failure
--- @return the requirement
function child_policy_fixture.need(why: string): string
  -- Before the namespace its remedy names.
  if why:find("own /proc", 1, true) ~= nil then return "own_proc" end
  if why:find("Landlock is not available", 1, true) ~= nil then return "landlock" end
  -- A kernel with an older Landlock lacks no more than the version, which a leg that promises `landlock` never did.
  local version = why:match("Landlock ABI (%d+)")
  if version ~= nil then return "landlock:" .. version end
  -- What a start says of ENOSYS, whichever of the two the kernel lacks.
  if why:find("held by Landlock and seccomp", 1, true) ~= nil then return "sandbox" end
  return "nest"
end

--- Runs the case `args` in `program` under `policy`, starting in `cwd`: its output
--- (stderr beside stdout) and how it ended. Skips the test where the host
--- gives no sandbox; fails it where the start is refused for another
--- reason, which `refused` is told.
--- @param program the program, which takes `args` as its arguments
--- @param policy the policy to start it under
--- @param cwd the directory it starts in
--- @param args the case and its words
--- @param fds the descriptors it is handed, as [`Child.start`]'s `fds`
--- @return how it ended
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

--- Why a start under `policy` is refused, "" for none. Skips the test where
--- the refusal is the host's.
--- @param program the program to start
--- @param policy the policy to start it under
--- @param cwd the directory it starts in
--- @return the refusal
function child_policy_fixture.refused(program: string, policy: Sandbox.Policy, cwd: string): string
  local handle, why = Child.start({ program, "print", "hi" }, { timeout_ns = Child.FOREVER, policy = policy, cwd = cwd })
  if handle ~= nil then
    local _, _ = handle:wait()
    return ""
  end
  -- A refusal of the policy itself is the result; the host's is a skip.
  if child_policy_fixture.unsandboxable(tostring(why)) and not why.message:find("^child: start: sandbox: ") then
    Test.skip(tostring(why), child_policy_fixture.need(tostring(why)))
  end
  return tostring(why)
end

--- A permission mode written in octal.
local function octal(text: string): integer
  return assert(math.tointeger(tonumber(text, 8)))
end

--- Builds the fake and a working directory in `tmp`, opened to
--- everyone as a sandbox's own user needs it of the host's tree, whatever
--- the umask they were made under.
--- @param tmp the test's temporary directory
--- @return the fake and the working directory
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

--- Builds a [`NestPlace`] in `tmp`, by the real paths a root binds a grant
--- at and mountinfo names.
--- @param tmp the test's temporary directory
--- @return the place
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

--- A copy of `grants` with `more` after them.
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

--- The directories a policy's `tmp` made that are still in the temporary directory.
function child_policy_fixture.sandbox_directories(): {string}
  local found: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(sys.getenv("TMPDIR") or "/tmp")))) do
    if name:find("^cosmic%-sandbox%-") then found[#found + 1] = name end
  end
  return found
end

--- The user ids a `Uid:` line of /proc/self/status lists, as a fake prints them for `status-field Uid`: real,
--- effective, saved and filesystem.
function child_policy_fixture.uids(said: string): {integer}
  local found: mut {integer} = {}
  for number in said:gmatch("%d+") do
    found[#found + 1] = assert(math.tointeger(tonumber(number)))
  end
  return found
end

return child_policy_fixture
