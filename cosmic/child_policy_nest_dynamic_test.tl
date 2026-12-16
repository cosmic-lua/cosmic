--- A start under `nest` of a dynamic program ([`Child.start`]'s `policy`,
--- cosmic/child/init.tl's `nest_unmapped`): its loader maps the libraries
--- beside it to run them, which a root's noexec bind refuses, so a policy
--- that gives no `x` on that directory is refused before a child, naming
--- the fix, rather than started to fail loading its first library.

local Child = require("cosmic.child")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The host's programs and libraries, read, a sandbox's own root built
--- in the temporary directory, and `nest`.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "system" },
  grants = { { calls = "nest" } },
  requires = { "nest" },
}

local function test_nest_refuses_a_dynamic_program_whose_libraries_it_cannot_map(_: string)
  local program = "/bin/sh"
  local fd = assert(sys.open(program, sys.O_RDONLY))
  local read, _ = sys.read(fd, 4)
  local head = read or ""
  local _, _ = sys.close(fd)
  local found = Sandbox.interpreter(program)
  if head ~= "\x7fELF" or found == nil then
    Test.skip(program .. " is not a dynamic program here")
    return
  end
  local loader = assert(sys.realpath(found.path))
  -- A musl loader is its libc, which the start grants `rx`: nothing is refused.
  if loader:match("/ld%-musl[^/]*$") then
    Test.skip("a musl loader is its libc, which the start grants")
    return
  end
  local libraries = loader:match("^(.*)/[^/]+$") or "/"
  local function start(grants: {Sandbox.Grant}): string
    local handle, why = Child.start({ program, "-c", "true" },
      { timeout_ns = Child.FOREVER, cwd = "/", policy = { isolate = { "file" }, grants = grants } })
    if handle ~= nil then
      local _, _ = handle:wait()
      return ""
    end
    return tostring(why)
  end
  local why = start({ { profile = "system" }, { calls = "nest" } })
  assert(why:find("is a dynamic program, whose loader " .. loader, 1, true) ~= nil, why)
  assert(why:find("grant " .. libraries .. " rx", 1, true) ~= nil, why)
  -- `x` on a grant above is not `x` on the libraries: the system
  -- profile's own grant of them is nearer, and its bind noexec.
  local above = start({ { path = "/", letters = "rx" }, { profile = "system" }, { calls = "nest" } })
  assert(above:find("is a dynamic program, whose loader " .. loader, 1, true) ~= nil, above)
  -- With `x` on the libraries, the refusal is gone, whatever else the
  -- host says of the start.
  local given = start({ { profile = "system" }, { path = libraries, letters = "rx" }, { calls = "nest" } })
  assert(given:find("is a dynamic program", 1, true) == nil, given)
end
