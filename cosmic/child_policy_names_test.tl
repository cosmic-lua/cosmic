--- What a program held to a policy learns of a path nothing grants through
--- the calls Landlock does not hold, an inotify watch and a read of an
--- extended attribute by path: nothing without `isolate` file, whose root
--- shows the grants alone. The program is this one, making them through the
--- raw calls every core carries (internal.cosmic.testing); the filter's own
--- table is core/promises_test.tl's. Where this host gives no sandbox it
--- skips itself (Test.skip).

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory; this program, which the child runs; and
--- `nest`, since `isolate` makes a root a worker held by a Landlock ruleset
--- cannot build.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

--- Linux's errno for a file without the attribute asked for.
local ENODATA <const> = 61

--- For each path, whether the child may watch it and read an attribute of
--- it, and open a file in it for neither reading nor writing, `call:path=result` a line, a result being "ok" or the errno's name.
test_child.register("looks by path", function(paths: {string}): integer
  local named: {integer: string} = { [sys.ENOENT] = "ENOENT", [sys.ENOSYS] = "ENOSYS",
    [sys.EOPNOTSUPP] = "EOPNOTSUPP", [sys.EACCES] = "EACCES", [sys.EPERM] = "EPERM" }
  local function say(label: string, ok: boolean, _why?: string, errno?: integer)
    print(label .. "=" .. (if ok then "ok" else (named[errno or -1] or tostring(errno)) end))
  end
  for _, path in ipairs(paths) do
    local watched, watch_why, watch_errno = testing.path_watch(path)
    say("watch:" .. path, watched, watch_why, watch_errno)
    local read, read_why, read_errno = testing.path_attribute(path, "user.none")
    say("attribute:" .. path, read, read_why, read_errno)
    -- Opened neither to read nor to write, the access mode 3.
    local fd, open_why, open_errno = sys.open(path .. "/file", 3)
    say("open:" .. path, fd ~= nil, open_why, open_errno)
  end
  return 0
end)

local function test_only_a_root_of_grants_gives_watches_and_attributes_by_path(tmp: string)
  local base = assert(sys.realpath(searchable.open(tmp)))
  local work, other = base .. "/work", base .. "/other"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(other))
  assert(Fs.write(work .. "/file", "a"))
  assert(Fs.write(other .. "/file", "b"))
  local words = test_child.words(work, "cosmic.child_policy_names_test", "looks by path", { work, other })
  --- What the child says under `isolate`, or nil where this host cannot hold it.
  local function said_under(isolate: {Sandbox.Isolate}): string?
    local policy: Sandbox.Policy = { isolate = isolate, grants = { { path = work, letters = "r" } } }
    local started = Test.cosmic(words, { timeout_ns = Child.FOREVER, policy = policy, cwd = work,
      stdout = "capture", stderr = "stdout" })
    local result, why = Child.run(started.argv, started.options)
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
      return nil
    end
    assert(result.code == 0, tostring(result.code) .. ": " .. tostring(result.stdout))
    return result.stdout or ""
  end
  local function has(said: string, line: string)
    assert(("\n" .. said):find("\n" .. line .. "\n", 1, true) ~= nil, "no " .. line .. " in: " .. said)
  end
  -- The host's files are at their names: neither call works, on a granted path or another.
  local held: {{Sandbox.Isolate}} = { {}, { "proc" } }
  for _, isolate in ipairs(held) do
    local said = assert(said_under(isolate), "Test.skip ends the test")
    for _, path in ipairs({ work, other }) do
      has(said, "watch:" .. path .. "=ENOSYS")
      has(said, "attribute:" .. path .. "=EOPNOTSUPP")
      has(said, "open:" .. path .. "=EPERM")
    end
  end
  -- Its own root: both work, and the ungranted path is not there.
  local said = assert(said_under({ "file" }), "Test.skip ends the test")
  has(said, "watch:" .. work .. "=ok")
  has(said, "watch:" .. other .. "=ENOENT")
  has(said, "attribute:" .. other .. "=ENOENT")
  -- The file system answers for the granted one: no such attribute (a tmpfs may keep none, EOPNOTSUPP).
  local _, _, errno = testing.path_attribute(work, "user.none")
  if errno == ENODATA then has(said, "attribute:" .. work .. "=" .. tostring(ENODATA)) end
end
