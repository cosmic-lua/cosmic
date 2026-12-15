--- What `spawn`'s sandbox (core/process.h's `Sandbox`) can hold a
--- child to on this host, part by part: a trivial child is started
--- under each part alone and under all of them, and each says whether
--- it held, or the errno it was refused with. CI's Linux legs run it
--- (ci/orchestration.tl's `sandbox` phase) to say whether their
--- containers can confine a test at all.
---
---     cosmic internal/build/sandbox_probe.tl
---
--- It prints a Markdown report, and exits 0 whatever it found: what
--- the kernel refuses is the report, not a failure.
local Array = require("cosmic.array")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local type raw_process = require("cosmic.internal.process")

-- TODO: start each child with cosmic.child's sandbox option and drop this
-- module's use of the raw process table, once cosmic.child offers spawn's
-- sandbox as a Child option (the TODO in cosmic/child/init.tl's start).
local process = require("cosmic.internal.process")

local record SandboxProbe
  main: function({string}): integer
  host: function(): {{string}}
  --- One part of the sandbox, as tried.
  record Part
    name: string
    --- whether a test's confinement (internal.build.confine's `confine`) needs it
    needed: boolean
    mut held: boolean
    --- "held", or why not: an errno's name and message, or what the
    --- child said
    mut said: string
  end
  record Report
    parts: {Part}
    --- what of the host bears on it, each a name and what it says
    host: {{string}}
  end
end

--- The errnos a sandbox's setup is refused with, by name: what a
--- seccomp filter, a kernel without the feature, or a switch that turns
--- it off returns.
local errno_names: {integer:string} = {
  [sys.EPERM] = "EPERM", [sys.ENOSYS] = "ENOSYS", [sys.EACCES] = "EACCES",
  [sys.EINVAL] = "EINVAL", [sys.ENOSPC] = "ENOSPC", [sys.EOPNOTSUPP] = "EOPNOTSUPP",
  [sys.ENOENT] = "ENOENT", [sys.EAGAIN] = "EAGAIN",
}

--- The name of errno `number`, or its number where it is none of
--- `errno_names`.
function SandboxProbe.errno_name(number: integer): string
  return errno_names[number] or "errno " .. tostring(number)
end

--- The first line of `path`, trimmed, or "absent" where it cannot be
--- read.
local function first_line(path: string): string
  local text, _ = Fs.read(path)
  if text == nil then return "absent" end
  return ((text:match("^[^\n]*") or ""):gsub("[%s%z]+$", ""))
end

--- The value of the field `name` in /proc/self/status, or "absent".
local function status_field(status: string?, name: string): string
  if status == nil then return "absent" end
  local value = status:match("\n" .. name .. ":%s*([^\n]*)")
  if value == nil then return "absent" end
  return value
end

--- What of this host bears on whether it can confine a process: the
--- kernel, who this is, the filter and profile it already runs under,
--- and the switches that turn unprivileged user namespaces off. It says
--- the kernel's Landlock ABI too, which a leg can promise as
--- `landlock:N` (ci/capabilities.json).
function SandboxProbe.host(): {{string}}
  local status, _ = Fs.read("/proc/self/status")
  if status ~= nil then status = "\n" .. status end
  local abi, no_abi, _ = process.landlock_abi()
  return {
    { "kernel", first_line("/proc/sys/kernel/osrelease") },
    { "Landlock ABI", if abi ~= nil then tostring(abi) else "none: " .. no_abi end },
    { "uid", tostring(sys.getuid()) },
    { "seccomp mode (0 none, 2 filter)", status_field(status, "Seccomp") },
    { "seccomp filters", status_field(status, "Seccomp_filters") },
    { "no_new_privs", status_field(status, "NoNewPrivs") },
    { "effective capabilities", status_field(status, "CapEff") },
    { "AppArmor label", first_line("/proc/self/attr/current") },
    { "user.max_user_namespaces", first_line("/proc/sys/user/max_user_namespaces") },
    { "kernel.unprivileged_userns_clone",
      first_line("/proc/sys/kernel/unprivileged_userns_clone") },
    { "kernel.apparmor_restrict_unprivileged_userns",
      first_line("/proc/sys/kernel/apparmor_restrict_unprivileged_userns") },
  }
end

--- The system's own paths a shell needs, each where this host has it.
local function system(): mut {string}
  local found: mut {string} = {}
  for _, path in ipairs({ "/bin", "/sbin", "/usr", "/lib", "/lib64", "/etc", "/proc",
      "/dev/null" }) do
    local there, _ = sys.stat(path)
    if there ~= nil then found[#found + 1] = path end
  end
  return found
end

--- Starts `script` in /bin/sh under `sandbox`, in `tmp`, and says
--- whether it started and exited 0, and if not, why not.
local function tried(tmp: string, script: string, sandbox: raw_process.Sandbox): boolean, string
  local output, open_trouble = sys.open(tmp .. "/said", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC,
    0x180)
  if output == nil then return false, open_trouble end
  local pid, trouble, errno = process.spawn({ path = "/bin/sh", argv = { "sh", "-c", script }, cwd = tmp,
    stdout = output, stderr = output, sandbox = sandbox })
  local _, _ = sys.close(output)
  if pid == nil then return false, SandboxProbe.errno_name(errno) .. " (" .. trouble .. ")" end
  local status, wait_trouble = process.waitpid(pid, false)
  if status == nil then return false, "waitpid: " .. wait_trouble end
  if status.code == 0 then return true, "" end
  local said, _ = Fs.read(tmp .. "/said")
  local words = ((said or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
  local how = if status.code >= 0 then "exited " .. tostring(status.code) else
    "killed by signal " .. tostring(status.signal) end
  return false, how .. (if words ~= "" then ": " .. words:sub(1, 200) else "" end)
end

--- `tried`, for a child that cannot read its own /proc: a ruleset from
--- `grants` does not reach the /proc of an unveiled child's own unless
--- the start is strict (core/process.h's `grants`).
--- What the child is held to is read from outside instead, from this
--- process's /proc, while the child waits on its stdin. It must run
--- under a seccomp filter, one more than this process's own
--- (`filters`), and have no network interface but lo.
local function tried_from_outside(tmp: string, script: string, filters: string?,
                                  sandbox: raw_process.Sandbox): boolean, string
  local ends, pipe_trouble = sys.pipe()
  if ends == nil then return false, pipe_trouble end
  local output, open_trouble = sys.open(tmp .. "/said", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC,
    0x180)
  if output == nil then
    local _, _ = sys.close(ends.reader)
    local _, _ = sys.close(ends.writer)
    return false, open_trouble
  end
  local pid, trouble, errno = process.spawn({ path = "/bin/sh",
    argv = { "sh", "-c", script .. " && read _" }, cwd = tmp, stdin = ends.reader, stdout = output,
    stderr = output, sandbox = sandbox })
  local _, _ = sys.close(output)
  local _, _ = sys.close(ends.reader)
  if pid == nil then
    local _, _ = sys.close(ends.writer)
    return false, SandboxProbe.errno_name(errno) .. " (" .. trouble .. ")"
  end
  local status_text, _ = Fs.read("/proc/" .. tostring(pid) .. "/status")
  local devices, _ = Fs.read("/proc/" .. tostring(pid) .. "/net/dev")
  local _, _ = sys.write(ends.writer, "\n")
  local _, _ = sys.close(ends.writer)
  local seccomp = (status_text or ""):match("\nSeccomp:%s*(%d+)")
  local count = tonumber((status_text or ""):match("\nSeccomp_filters:%s*(%d+)"))
  -- `filters` was matched as digits where it was read.
  local limit: number? = nil
  if filters ~= nil then limit = assert(tonumber(filters), "filters holds digits") end
  local unfiltered = seccomp ~= "2" or (limit ~= nil and (count == nil or count <= limit))
  local networked = devices == nil or select(2, devices:gsub(":", ":")) ~= 1
  local status, wait_trouble = process.waitpid(pid, false)
  if status == nil then return false, "waitpid: " .. wait_trouble end
  if status.code ~= 0 then
    local text, _ = Fs.read(tmp .. "/said")
    local words = ((text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
    return false, (if status.code >= 0 then "exited " .. tostring(status.code) else
      "killed by signal " .. tostring(status.signal) end) .. (if words ~= "" then ": " ..
          words:sub(1, 200) else "" end)
  end
  if unfiltered then return false, "no seccomp filter of its own" end
  if networked then return false, "a network interface besides lo" end
  return true, ""
end

--- Tries each part of the sandbox, and all of them together, in `tmp`,
--- a fresh directory of the caller's. The parts are a child held to
--- Landlock `grants`, a `promises` filter, no network, and an unveiled
--- filesystem (the last two as internal.build.confine's `confine` holds a test's
--- processes), then all four. For an unveiled child it also tries
--- whether it is in a pid namespace of its own, and whether its /proc
--- is that namespace's own procfs: where the kernel refuses one (a
--- container masking parts of its /proc), the start fails, and a
--- confined test is given the host's only where COSMIC_SANDBOX_HOST_PROC=1.
function SandboxProbe.run(tmp: string): SandboxProbe.Report
  local root = assert(sys.realpath(tmp))
  local inside, outside = root .. "/in", root .. "/out"
  assert(sys.mkdir(inside, 0x1c0))
  assert(sys.mkdir(outside, 0x1c0))
  assert(Fs.write(inside .. "/f", "in\n"))
  assert(Fs.write(outside .. "/f", "out\n"))
  local reads = system()
  reads[#reads + 1] = inside
  -- What each child checks: it reads what it was given, and, where
  -- held, not what it was not; offline, it has no interface but lo.
  local reads_in = "cat " .. inside .. "/f >/dev/null"
  local no_out = "! cat " .. outside .. "/f 2>/dev/null"
  local unseen = "test ! -e " .. outside .. "/f"
  local lone_loopback = "test \"$(grep -c : /proc/self/net/dev)\" = 1"
  -- Unveiled, it is pid 2 of a pid namespace of its own, beneath the
  -- sandbox's init; its own procfs has no /proc/sys.
  local own_pids = "test \"$$\" = 2"
  local own_proc = "test ! -e /proc/sys && test \"$(cat /proc/1/comm)\" = cosmic-init"
  -- Under promises, it runs under a seccomp filter, one more than this
  -- process's own (a container's runtime may have given it some).
  local status, _ = Fs.read("/proc/self/status")
  local filters: string? = nil
  if status ~= nil then filters = status:match("\nSeccomp_filters:%s*(%d+)") end
  local filtered = "grep -q '^Seccomp:[[:space:]]*2' /proc/self/status" ..
    (if filters then " && test \"$(sed -n 's/^Seccomp_filters:[[:space:]]*//p' /proc/self/status)\" -gt " ..
        filters else "" end)
  local parts: mut {SandboxProbe.Part} = {}
  local function add(name: string, needed: boolean, held: boolean, why: string)
    parts[#parts + 1] = { name = name, needed = needed, held = held,
      said = if held then "held" else why end }
  end

  -- The system's paths are read and run, `inside` is read, and
  -- /dev/null is written to, as a shell's redirections do.
  local grants: mut {raw_process.Grant} = {}
  for _, path in ipairs(reads) do
    grants[#grants + 1] = { path = path, access = if path == inside then "r" else "rx" end }
  end
  grants[#grants + 1] = { path = "/dev/null", access = "rw" }
  -- The shell forks each command it runs.
  local promises <const> = { "fork" }
  -- `spawn` takes no grants without promises, so the ruleset is tried
  -- under the filter too: the part is the ruleset's, which `no_out` asks.
  local held, said = tried(root, reads_in .. " && " .. no_out, { grants = grants, promises = promises })
  add("landlock", false, held, said)
  held, said = tried(root, reads_in .. " && " .. filtered, { promises = promises })
  add("promises", false, held, said)
  held, said = tried(root, lone_loopback, { offline = true })
  add("offline", true, held, said)
  held, said = tried(root, reads_in .. " && " .. unseen,
    { unveil = { reads = reads, writes = {} } })
  add("unveil", true, held, said)
  held, said = tried(root, reads_in .. " && " .. unseen .. " && " .. lone_loopback,
    { unveil = { reads = reads, writes = {}, host_proc = Env.read("COSMIC_SANDBOX_HOST_PROC") == "1" },
      offline = true })
  add("unveil + offline (a confined test)", true, held, said)
  held, said = tried(root, own_pids, { unveil = { reads = reads, writes = {} }, offline = true })
  add("unveiled: a pid namespace of its own", false, held, said)
  held, said = tried(root, own_proc, { unveil = { reads = reads, writes = {} }, offline = true })
  -- Needed: without its own /proc a confined process sees the host's,
  -- read-only, so a sandboxed test worker cannot confine what its test
  -- starts. ci.yml's Linux legs get one from --security-opt
  -- systempaths=unconfined (.github/scripts/leg-container.sh), and
  -- COSMIC_CI_REQUIRE_SANDBOX=1 fails a leg that loses it.
  add("unveiled: a /proc of its own", true, held, said)
  -- The ruleset does not reach a /proc of the child's own, so its
  -- filter and its network are read from outside.
  held, said = tried_from_outside(root, reads_in .. " && " .. unseen, filters,
    { grants = grants, unveil = { reads = reads, writes = {} }, offline = true,
      promises = promises })
  add("all four", false, held, said)
  return { parts = parts, host = SandboxProbe.host() }
end

--- Whether every part a confined test needs held, and, where one did
--- not, which.
function SandboxProbe.enforceable(report: SandboxProbe.Report): boolean, string
  local missing: mut {string} = {}
  for _, part in ipairs(report.parts) do
    if part.needed and not part.held then missing[#missing + 1] = part.name end
  end
  if #missing == 0 then return true, "" end
  return false, table.concat(missing, ", ")
end

--- A table cell of `text`: no pipe or line break in it.
local function cell(text: string): string
  return (text:gsub("|", "\\|"):gsub("[\r\n]", " "))
end

--- The report as Markdown: each part, what of the host bears on it, and
--- one line saying whether a test can be confined here.
function SandboxProbe.markdown(report: SandboxProbe.Report): string
  local lines: mut {string} = { "| Part | Needed to confine a test | Result |\n",
    "|---|---|---|\n" }
  for _, part in ipairs(report.parts) do
    lines[#lines + 1] = "| " .. cell(part.name) .. " | " .. (if part.needed then "yes" else "no" end) ..
      " | " .. (if part.held then "held" else "**failed**: " .. cell(part.said) end) .. " |\n"
  end
  lines[#lines + 1] = "\n| Host | |\n|---|---|\n"
  for _, pair in ipairs(report.host) do
    -- A host row is a name and what it says ([`Report.host`]).
    lines[#lines + 1] = "| " .. cell(Array.at(pair, 1)) .. " | " .. cell(Array.at(pair, 2)) .. " |\n"
  end
  local ok, missing = SandboxProbe.enforceable(report)
  lines[#lines + 1] = if ok then "\nConfinement: available.\n" else
    "\nConfinement: **unavailable** (" .. missing .. ").\n" end
  return table.concat(lines)
end

--- Probes this host and prints the report; 0 whatever it found.
function SandboxProbe.main(_argv: {string}): integer
  local sandboxes, _, _ = process.sandbox_platform()
  if not sandboxes then
    assert(Fs.put(Fs.stdout, "Confinement: not probed; the sandbox is Linux's alone.\n"))
    return 0
  end
  local tmp = assert(Fs.mkdtemp("sandbox-probe-"))
  local called, outcome = pcall(SandboxProbe.run, tmp)
  local _, _ = Fs.remove_tree(tmp)
  if not called then error(outcome, 0) end
  assert(Fs.put(Fs.stdout, SandboxProbe.markdown(outcome)))
  return 0
end

return SandboxProbe
