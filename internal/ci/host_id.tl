--- `leg-host-id` computes a CI leg's host identity and verdict cache name. The host identity (`COSMIC_HOST_ID`)
--- captures host properties that no file on disk records; every declared-key verdict key includes it (via
--- `host_identity` in internal/build/declared_key.tl). Together with the host's kernel ([`HostId.kernel`]), it forms
--- the leg's verdict cache name used by ci.yml's restore, lookup and save steps:
---
---     cosmic-ci leg-host-id NAME IMAGE RUNNER STARTED
---
--- NAME is the leg name (matrix.leg). On a Linux leg, IMAGE is the container image and STARTED is a hash of how the
--- container starts (ci.yml's hashFiles of internal/ci/leg_container.tl and the seccomp profile). COSMIC_HOST_ID
--- combines STARTED and the container engine's version, which decide what a sandbox may do, so every key includes
--- them. COSMIC_SYSTEM_ID is IMAGE, what the container has installed; only a key for a module given system paths
--- includes it (`system_identity`). The cache name includes all three.
---
--- The macOS leg has no container (IMAGE is empty) and is named by RUNNER, the runner label (macos-15) that
--- identifies the OS release. Its kernel and sealed system volume key themselves via SystemVersion.plist (read by
--- host_identity and by [`HostId.kernel`]). What the image installs beside them (Xcode, /opt/homebrew, /usr/local)
--- goes in COSMIC_SYSTEM_ID as the runner's image name ("$ImageOS $ImageVersion"), which only a key for a module
--- given system paths includes (`system_identity`). A macOS image update that changes only those tools restores the
--- cache and reruns only those modules; an update that changes the OS build names a new cache.
---
--- It appends COSMIC_SYSTEM_ID and COSMIC_HOST_ID to $GITHUB_ENV, and appends `prefix` and `verdicts` to
--- $GITHUB_OUTPUT. `prefix` is verdicts-NAME-<16 hex of the sha256 of COSMIC_HOST_ID, after the image and a space on
--- a Linux leg>-. `verdicts` is `prefix`, the kernel and a `-`, which is the fallback prefix for restoring the leg's
--- verdicts. Both $GITHUB_ENV and $GITHUB_OUTPUT default to standard output for manual runs. Processor features are
--- not part of the cache name, so runners with different processors share one cache; a key includes them only for a
--- module that declares `cpu_features` (`host_cpu` in internal/build/declared_key.tl). The step also writes what it
--- hashed and read from the host to standard error ([`HostId.describe`]): the kernel release and version, the
--- machine, and the processor model if /proc/cpuinfo provides one, so CI logs show what differs between runners.
--- Before writing anything, it refuses a leg with neither IMAGE nor RUNNER, a leg with no IMAGE when ImageOS or
--- ImageVersion is unset or empty, and a container engine that does not respond.
---
--- Both digests must not change: they name every verdict cache, so any changed byte renames them all. host_id_test.tl
--- checks them against vectors recorded from the original shell implementation, and
--- internal/build/host_features_test.tl checks `declared_key.host_kernel` against the same vectors
--- (testdata/host_features).
local Child = require("cosmic.child")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local StepEnv = require("internal.ci.step_env")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")

local record HostId
  --- Host facts read by this module, which a test can replace.
  record Facts
    --- The kernel name and machine, as `uname -s` and `uname -m` print them ("" if unknown).
    sysname: string
    machine: string
    --- The kernel release as `uname -r` prints it, without its newline, or nil if unknown. On Linux, this is the
    --- contents of /proc/sys/kernel/osrelease without its newline.
    release?: string
    --- Returns the bytes of `path`, or nil if it is missing or unreadable.
    read: function(path: string): string?
    --- Returns the container engine's server version as printed by `docker version --format '{{.Server.Version}}'`.
    --- Returns nil and an error message if the command fails.
    docker_version: function(): string?, string
  end
  --- Returns the facts of this host, finding its programs on PATH from `env`.
  live: function(env: {string:string}): Facts
  --- Returns the first 16 hex digits of a sha256 digest of the host information that every sandboxed verdict key
  --- holds and that differs between runners of one leg. This matches `host_identity` and `host_kernel` in
  --- internal/build/declared_key.tl, which return the same digest.
  ---
  --- The input is the kernel release series (`7.0` of `7.0.0-1017-azure`), the whole release if it has no series, or
  --- an empty string if the release is missing. On macOS, the input is the system volume's SystemVersion.plist, which
  --- names its build. The kernel build and version are excluded: hosted runners of one leg run builds of one series
  --- from more than one cloud, and a key holds what a test can tell of a kernel if its module declares it (Landlock's
  --- ABI, a procfs of its own). Processor features are not included.
  kernel: function(facts: Facts): string
  --- Returns the host summary that a step logs: the kernel value that `kernel` hashes, its release and version, and
  --- the machine with its processor model ("" if /proc/cpuinfo names none), one per line, ending with a line break.
  describe: function(facts: Facts): string
  --- Runs the `leg-host-id` step in `env` with `facts`, reading NAME, IMAGE, RUNNER and STARTED from `words`. Calls
  --- `say` with the lines that $GITHUB_ENV or $GITHUB_OUTPUT would receive if either variable is unset or empty.
  --- Returns the step's exit status.
  leg_host_id: function(words: {string}, env: {string:string}, facts: Facts,
    say: function(text: string)): integer
  --- Runs `cosmic-ci leg-host-id` in the process's environment and returns its exit status.
  command: function(argv: {string}): integer
end

local darwin_system <const> = "/System/Library/CoreServices/SystemVersion.plist"
-- The OS cryptex SystemVersion.plist, which a Rapid Security Response updates in place of the sealed volume.
local darwin_cryptex <const> = "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist"

--- Returns `text` without trailing line breaks, matching shell command substitution.
local function chomp(text: string): string
  return (text:gsub("\n+$", ""))
end

--- Returns the kernel release and version from `facts` for [`HostId.describe`] to log. On macOS, the release is the
--- system volume's SystemVersion.plist and there is no version.
local function kernel_parts(facts: HostId.Facts): {string}
  if facts.sysname == "Darwin" then return { facts.read(darwin_system) or "" } end
  return { facts.read("/proc/sys/kernel/osrelease") or "", facts.read("/proc/sys/kernel/version") or "" }
end

--- Returns the string that [`HostId.kernel`] hashes from [`kernel_parts`], matching [`kernel_text`] in
--- internal/build/declared_key.tl. On Linux, this is the release series (`7.0` of `7.0.0-1017-azure`), or the whole
--- release if it has no series. On macOS, this is the system volume's SystemVersion.plist, followed by the OS cryptex
--- SystemVersion.plist if present.
local function kernel_text(facts: HostId.Facts): string
  local parts = kernel_parts(facts)
  local release = parts[1] or ""
  if facts.sysname == "Darwin" then
    local cryptex = facts.read(darwin_cryptex) or ""
    if cryptex == "" then return release end
    return release .. "\0cryptex\0" .. cryptex
  end
  return release:match("^(%d+%.%d+)") or release
end

function HostId.kernel(facts: HostId.Facts): string
  return Hash.hex_sha256(kernel_text(facts)):sub(1, 16)
end

function HostId.describe(facts: HostId.Facts): string
  local lines: mut {string} = {}
  local release, version = table.unpack(kernel_parts(facts))
  lines[#lines + 1] = "kernel " .. HostId.kernel(facts)
  lines[#lines + 1] = "  release " .. string.format("%q", chomp(release or ""))
  if version ~= nil then lines[#lines + 1] = "  version " .. string.format("%q", chomp(version)) end
  local cryptex = if facts.sysname == "Darwin" then facts.read(darwin_cryptex) or "" else "" end
  if cryptex ~= "" then lines[#lines + 1] = "  cryptex " .. string.format("%q", chomp(cryptex)) end
  local model = (facts.read("/proc/cpuinfo") or ""):match("\n?model name%s*:%s*([^\n]*)") or
    (facts.read("/proc/cpuinfo") or ""):match("\n?Model%s*:%s*([^\n]*)")
  lines[#lines + 1] = "cpu " .. facts.machine .. " " .. string.format("%q", chomp(model or ""))
  return table.concat(lines, "\n") .. "\n"
end

-- No test runs this function: tests do not run the system docker, and they check every name against recorded host
-- output. If this fails, the step fails on a leg's first run.
function HostId.live(env: {string:string}): HostId.Facts
  local names, _ = sys.uname()
  local sysname, machine = "", ""
  local release: string? = nil
  if names ~= nil then sysname, machine, release = names.sysname, names.machine, names.release end
  local docker, _ = Proc.find("docker", env["PATH"] or "")
  return {
    sysname = sysname,
    machine = machine,
    release = release,
    read = function(path: string): string?
      local text, _ = Fs.read(path)
      return text
    end,
    docker_version = function(): string?, string
      if docker == nil then return nil, "docker: not found" end
      local result, _ = Child.run({ docker, "version", "--format", "{{.Server.Version}}" },
        { env = env, stdin = "null", stdout = "capture", stderr = Descriptor.stderr,
          timeout_ns = Clock.seconds(120) })
      if result == nil or not result.ok then return nil, "docker version failed" end
      return result.stdout or "", ""
    end,
  }
end

function HostId.leg_host_id(words: {string}, env: {string:string}, facts: HostId.Facts,
                            say: function(text: string)): integer
  local function refuse(why: string, code: integer): integer
    local _, _ = Descriptor.put(Descriptor.stderr, "leg-host-id: " .. why .. "\n")
    return code
  end
  local name, image, runner, started = words[1], words[2], words[3], words[4]
  if #words ~= 4 or name == nil or image == nil or runner == nil or started == nil then
    return refuse("usage: leg-host-id NAME IMAGE RUNNER STARTED", 2)
  end
  local system_os, system_version = env["ImageOS"] or "", env["ImageVersion"] or ""
  if image == "" then
    if runner == "" then return refuse("a leg with no image needs a RUNNER", 2) end
    if system_os == "" or system_version == "" then
      return refuse("a leg with no image needs ImageOS and ImageVersion", 2)
    end
  end
  -- A sandboxed worker's /proc has no /proc/sys, so [`kernel_text`] in internal/build/declared_key.tl reads a Linux
  -- host's release from uname, while this step reads the file. Refuse a host if the two differ, which would split its
  -- verdict cache from the one this step names.
  if facts.sysname == "Linux" and facts.release ~= nil then
    local osrelease = facts.read("/proc/sys/kernel/osrelease")
    if osrelease ~= nil and osrelease ~= facts.release .. "\n" then
      return refuse(string.format("uname's release %q is not /proc/sys/kernel/osrelease's %q, which " ..
          "internal/build/declared_key.tl and this step each read: a key would name another kernel", facts.release,
        chomp(osrelease)), 1)
    end
  end
  local id: string
  -- Cache key: on a Linux leg, include the image beside COSMIC_HOST_ID so a new image restores no verdicts. TODO:
  -- name a Linux leg's cache without its image, so a new image restores the previous verdicts and reruns only the
  -- modules given the system's paths, once sharing a leg's verdicts across runners is decided (the TODO on
  -- internal/ci/orchestration.tl's `stands`).
  local cached: string
  local env_lines: mut {string} = {}
  if image ~= "" then
    local version, why = facts.docker_version()
    if version == nil then return refuse(why, 1) end
    id = started .. " docker-" .. chomp(version)
    cached = image .. " " .. id
    env_lines[#env_lines + 1] = "COSMIC_SYSTEM_ID=" .. image
  else
    id = runner
    cached = id
    env_lines[#env_lines + 1] = "COSMIC_SYSTEM_ID=" .. system_os .. " " .. system_version
  end
  env_lines[#env_lines + 1] = "COSMIC_HOST_ID=" .. id
  local prefix = "verdicts-" .. name .. "-" .. Hash.hex_sha256(cached):sub(1, 16) .. "-"
  local function wrote(ok: boolean, trouble: string): boolean
    if not ok then
      local _, _ = Descriptor.put(Descriptor.stderr, "leg-host-id: " .. trouble .. "\n")
    end
    return ok
  end
  if not wrote(StepEnv.variables(env, table.concat(env_lines, "\n") .. "\n", say)) then return 1 end
  if not wrote(StepEnv.output(env, "prefix=" .. prefix .. "\nverdicts=" .. prefix .. HostId.kernel(facts) .. "-\n", say)) then
    return 1
  end
  local _, _ = Descriptor.put(Descriptor.stderr, "leg-host-id: " .. name .. " host\n" .. HostId.describe(facts))
  return 0
end

function HostId.command(argv: {string}): integer
  local words: mut {string} = {}
  for _, word in ipairs(argv) do
    words[#words + 1] = word
  end
  local env = Env.all()
  return HostId.leg_host_id(words, env, HostId.live(env), function(text: string)
    local _, _ = Descriptor.put(Descriptor.stdout, text)
  end)
end

return HostId
