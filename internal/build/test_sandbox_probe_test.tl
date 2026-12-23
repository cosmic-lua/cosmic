--- How [`internal.build.test_sandbox_probe`] tells a limit of the host,
--- which leaves a run unsandboxed, from a defect, which fails it.

local test_sandbox_probe = require("internal.build.test_sandbox_probe")

local function filters(): boolean, string
  return true, ""
end

--- A root that cosmic failed to build is a defect whatever its errno, in
--- the words of core/sandbox_root.c's `staged_message`.
local function test_a_root_that_could_not_be_built_is_a_defect()
  for _, errno in ipairs({ "Invalid argument", "No space left on device", "No such file or directory" }) do
    local said = "child: start: this sandbox's root could not be built (" .. errno .. "): a path it binds, or a step of " ..
      "making its mount points, failed (a link beneath a bound path, a name too long, a path that went away since " ..
      "the start began)"
    local answer = test_sandbox_probe.refused(said, filters)
    assert(not answer.ok and answer.broken and answer.why == said, answer.why)
  end
end

--- So is a start that gave the program no namespace of its own.
local function test_a_start_that_did_not_hold_the_program_is_a_defect()
  local said = "the start does not hold what the restriction leaves to it: this process shares the runner's pid namespace"
  assert(test_sandbox_probe.refused(said, filters).broken)
end

--- So is a filter that cosmic built too long (ENOSPC, core/promises.c) or
--- wrong: a start gives it with no step named, and a process that holds
--- itself names the filter.
local function test_a_filter_that_was_refused_as_built_is_a_defect()
  for _, said in ipairs({ "child: start: No space left on device", "seccomp filter: No space left on device",
      "seccomp filter: Invalid argument" }) do
    local answer = test_sandbox_probe.refused(said, filters)
    assert(answer.broken and answer.why == said, answer.why)
  end
end

--- The same errnos of a namespace the host refuses, and a root it refuses
--- the mounts of, are its limits.
local function test_what_the_host_refuses_is_its_limit()
  for _, said in ipairs({
      "child: start: this sandbox's user, mount, pid or network namespace was refused (Invalid argument): isolation needs",
      "child: start: this sandbox's user, mount, pid or network namespace was refused (No space left on device): isolation",
      "child: start: this sandbox's root could not be built (Operation not permitted): it needs mounts in a user namespace",
      "child: start: this sandbox's own /proc was refused (Invalid argument): a container's runtime masks parts of /proc",
      "child: start: Function not implemented: a policy is held by Landlock and seccomp, which only Linux gives",
      "child: start: an idmapped mount of /tmp/cosmic-sandbox-probe-x was refused (Invalid argument): the file system",
      "child: this user namespace maps no run of 4096 ids ending at 100000",
      "child: start: Landlock is not available here (Not supported): the kernel needs CONFIG_SECURITY_LANDLOCK",
  }) do
    local answer = test_sandbox_probe.refused(said, filters)
    assert(not answer.ok and not answer.broken, said)
  end
end

--- A kernel with no filters gives a start's own bare EINVAL, which names no
--- step: the host is asked, and of no other failure.
local function test_a_bare_errno_is_the_hosts_only_where_it_has_no_filters()
  local said = "child: start: Invalid argument"
  assert(test_sandbox_probe.refused(said, filters).broken, "a host with filters")
  local answer = test_sandbox_probe.refused(said, function(): boolean, string
    return false, "Invalid argument"
  end)
  assert(not answer.broken and answer.why:find("seccomp", 1, true) ~= nil, answer.why)
  local other = test_sandbox_probe.refused("child: start: Too many open files", function(): boolean, string
    error("asked of a failure that says nothing of filters")
  end)
  assert(other.broken and other.why == "child: start: Too many open files", other.why)
end
