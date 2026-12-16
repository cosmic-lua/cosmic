--- `leg-host-id`, which names a CI leg's host: what of it no file on it
--- tells, which every declared-key verdict's key holds (internal/build/declared_key.tl's
--- `host_identity`, through COSMIC_HOST_ID), and the name of the leg's
--- verdict cache, which that and the host's kernel
--- ([`HostId.kernel`]) make, as ci.yml's restore, lookup and save
--- key it:
---
---     cosmic-ci leg-host-id NAME IMAGE RUNNER STARTED
---
--- NAME is the leg's (matrix.leg). On a Linux leg, IMAGE is its
--- container's image and STARTED a hash of how the container is started
--- (ci.yml's hashFiles of leg-container.sh, seccomp-profile.sh and the
--- seccomp profile). COSMIC_HOST_ID is STARTED and the container
--- engine's version, which decide what a sandbox may do there, so every
--- key holds them; COSMIC_SYSTEM_ID is the image, what the container has
--- installed, which only a key of a module given the system's paths
--- holds (`system_identity`). The cache is named by all three, as
--- before the image was keyed apart. The macOS leg, which has no container (IMAGE
--- empty), is named by RUNNER, the image label it runs on (macos-15),
--- which names the OS release; its kernel and sealed system volume key
--- themselves (SystemVersion.plist, read by host_identity and by
--- [`HostId.kernel`]), and what the image installs beside them --
--- Xcode, /opt/homebrew, /usr/local -- goes in COSMIC_SYSTEM_ID as the
--- runner names the image ("$ImageOS $ImageVersion"), which only a key of
--- a module given the system's paths holds (`system_identity`): a macOS
--- image update that moves only those restores the cache and reruns only
--- such modules, and one that moves the OS build names a new cache.
---
--- It appends COSMIC_SYSTEM_ID and COSMIC_HOST_ID to $GITHUB_ENV, and to
--- $GITHUB_OUTPUT `prefix`, verdicts-NAME-<16 hex of the sha256 of
--- COSMIC_HOST_ID, after the image and a space on a Linux leg>-, and `verdicts`,
--- that, the kernel and a `-`: the prefix a restore of the leg's
--- verdicts falls back to. The processor's features are no part of the
--- name, so runners of other processors restore one cache; a key holds
--- them only for a module that declares `cpu_features`
--- (internal/build/declared_key.tl's `host_cpu`). Each defaults to standard
--- output, for a run by hand. The step also says, on standard error, what
--- it hashed and read of the host ([`HostId.describe`]): the kernel's
--- release and version and the processor's features a core chooses code
--- by, which CI's logs then show to differ between runners. A leg with
--- neither IMAGE nor RUNNER, and one with no IMAGE where the runner names
--- no image (ImageOS or ImageVersion unset or empty), is refused, as is a
--- container engine that does not respond, before anything is written.
---
--- Both digests must stay what they were: they name every verdict
--- cache, so a byte that moves renames them all. host_id_test.tl holds
--- them to vectors recorded from the original shell implementation, and
--- internal/build/host_features_test.tl holds `declared_key.host_kernel` to the
--- same vectors (testdata/host_features), as it holds the features
--- `describe` lists to `declared_key.host_cpu`'s.
local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local StepEnv = require("ci.step_env")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")

local record HostId
  --- What of the host a name reads, which a test replaces.
  record Facts
    --- The kernel's name and the machine, as `uname -s` and `uname -m`
    --- print them ("" where unknown).
    sysname: string
    machine: string
    --- The kernel's release as `uname -r` prints it, less its newline,
    --- nil where unknown: on Linux, what /proc/sys/kernel/osrelease
    --- holds less its newline.
    release?: string
    --- A file's bytes, nil where it is missing or unreadable.
    read: function(path: string): string?
    --- What `sysctl -n NAME` prints on macOS, nil where it fails.
    sysctl: function(name: string): string?
    --- What `docker version --format '{{.Server.Version}}'` prints,
    --- the container engine's server version, or nil and why where it
    --- fails.
    docker_version: function(): string?, string
  end
  --- The facts of this host, finding its programs on `env`'s PATH.
  live: function(env: {string:string}): Facts
  --- The first 16 hex digits of a sha256 of what of this host every
  --- sandboxed verdict's key holds and differs between runners of one
  --- leg (internal/build/declared_key.tl's `host_identity` and `host_kernel`,
  --- which return the same digest): the series of the kernel's release
  --- (`7.0` of `7.0.0-1017-azure`), or the whole release where it names
  --- none, a missing one as empty -- on macOS, the system volume's
  --- SystemVersion.plist, which names its build. The kernel's build and
  --- version are not part of it: hosted runners of one leg run builds of
  --- one series from more than one cloud, and a key holds what a test
  --- can tell of a kernel where its module declares it (Landlock's ABI,
  --- a procfs of its own). The processor's features are not part of it.
  kernel: function(facts: Facts): string
  --- The processor's features a key holds for a module that declares
  --- `cpu_features` (internal/build/declared_key.tl's `host_cpu`), by the names
  --- /proc/cpuinfo lists them under ("flags" on x86, "Features" on arm),
  --- each once, in byte order, less those a core on this machine chooses
  --- no code by (`keep`), with the vector state the system saves on x86
  --- (`osxsave`, `xcr0_ymm`, `xcr0_zmm`) as Linux's flags imply it, and
  --- `genuine_intel` where its vendor_id is GenuineIntel -- on macOS, where there is no /proc, those of
  --- core/syscalls.c's `cpu_features` that sysctl prints 1 for
  --- (`darwin_features`). On Linux the key asks the processor itself
  --- (cpuid, the auxiliary vector) where this reads /proc/cpuinfo: the
  --- two differ only where the kernel hides a flag the processor has,
  --- which costs a cache hit, not a verdict.
  cpu_flags: function(facts: Facts): {string}
  --- What a step logs of the host: the kernel `kernel` hashes, and its
  --- release and version, the processor's model, the features a key
  --- holds ([`cpu_flags`]) and those a core chooses code by that this
  --- processor lacks, a line each, ending in a line break.
  describe: function(facts: Facts): string
  --- `leg-host-id`'s step in `env` (NAME IMAGE RUNNER STARTED in
  --- `words`) with `facts`; `say` takes what $GITHUB_ENV and
  --- $GITHUB_OUTPUT would where one is unset or empty. It returns the
  --- step's exit status.
  leg_host_id: function(words: {string}, env: {string:string}, facts: Facts,
    say: function(text: string)): integer
  --- `driver.tl leg-host-id`, in the process's environment.
  command: function(argv: {string}): integer
end

-- The features a core on this machine chooses code by, as
-- internal/build/declared_key.tl's `dispatched` lists them, where `host_identity`
-- says which code reads each: a feature added there is added here. A
-- machine no audit has read keeps every feature (nil).
local keep: {string:{string}} = {
  x86_64 = { "adx", "aes", "avx", "avx2", "avx512_vbmi2", "avx512_vnni", "avx512_vpopcntdq", "avx512bw",
    "avx512cd", "avx512dq", "avx512f", "avx512ifma", "avx512vl", "avx_vnni", "bmi1", "bmi2", "genuine_intel", "movbe",
    "osxsave", "pclmulqdq", "sha_ni", "sse4_1", "ssse3", "vaes", "vpclmulqdq", "xcr0_ymm", "xcr0_zmm", "xsave" },
  aarch64 = { "aes", "asimd", "crc32", "pmull", "sha1", "sha2", "sha3", "sha512" },
}

-- Each sysctl name core/syscalls.c's `cpu_features` asks on macOS, by
-- the feature's name.
local record DarwinFeature
  name: string
  sysctl: string
end

local darwin_features: {DarwinFeature} = {
  { name = "aes", sysctl = "hw.optional.arm.FEAT_AES" },
  { name = "asimd", sysctl = "hw.optional.AdvSIMD" },
  { name = "crc32", sysctl = "hw.optional.armv8_crc32" },
  { name = "pmull", sysctl = "hw.optional.arm.FEAT_PMULL" },
  { name = "sha1", sysctl = "hw.optional.arm.FEAT_SHA1" },
  { name = "sha2", sysctl = "hw.optional.arm.FEAT_SHA256" },
  { name = "sha3", sysctl = "hw.optional.armv8_2_sha3" },
  { name = "sha512", sysctl = "hw.optional.armv8_2_sha512" },
}

local darwin_system <const> = "/System/Library/CoreServices/SystemVersion.plist"
-- The OS cryptex's, which a Rapid Security Response updates in place of the sealed volume.
local darwin_cryptex <const> = "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist"

-- The names core/syscalls.c's `cpu_features` gives the vector state the
-- system saves, which /proc/cpuinfo does not list, by the flag Linux
-- lists only where it holds: it turns OSXSAVE on wherever it lists
-- `xsave`, and lists `avx` and `avx512f` only where it saves their
-- registers (XCR0's bits 1 and 2, and 1, 2 and 5 to 7).
local saved_state: {string:string} = { xsave = "osxsave", avx = "xcr0_ymm", avx512f = "xcr0_zmm" }

-- The name core/syscalls.c's `cpu_features` gives an Intel processor
-- (cpuid's vendor "GenuineIntel"), which AWS-LC chooses code by and
-- /proc/cpuinfo writes on its vendor_id line, not among the flags.
local function intel(text: string): boolean
  return ("\n" .. text):find("\nvendor_id%s*:%s*GenuineIntel") ~= nil
end

--- `text` without the line breaks that end it, as a shell's command
--- substitution leaves it.
local function chomp(text: string): string
  return (text:gsub("\n+$", ""))
end

--- A line's features: what follows "flags" or "Features" and a colon,
--- split at spaces and tabs.
local function listed(text: string): {string}
  local found: mut {string} = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local flags = line:match("^flags%s*:%s*(.*)$") or line:match("^Features%s*:%s*(.*)$")
    for flag in (flags or ""):gmatch("[^ \t]+") do
      found[#found + 1] = flag
    end
  end
  return found
end

function HostId.cpu_flags(facts: HostId.Facts): {string}
  local found: mut {string} = {}
  if facts.sysname == "Darwin" then
    for _, feature in ipairs(darwin_features) do
      if chomp(facts.sysctl(feature.sysctl) or "") == "1" then found[#found + 1] = feature.name end
    end
  else
    local cpuinfo = facts.read("/proc/cpuinfo") or ""
    for _, flag in ipairs(listed(cpuinfo)) do
      found[#found + 1] = flag
      local state = if facts.machine == "x86_64" then saved_state[flag] else nil end
      if state ~= nil then found[#found + 1] = state end
    end
    if facts.machine == "x86_64" and intel(cpuinfo) then found[#found + 1] = "genuine_intel" end
  end
  table.sort(found)
  local wanted: {string:boolean}?
  local kept = keep[facts.machine]
  if kept ~= nil then
    local set: mut {string:boolean} = {}
    for _, flag in ipairs(kept) do
      set[flag] = true
    end
    wanted = set
  end
  local out: mut {string} = {}
  local last: string?
  for _, flag in ipairs(found) do
    if flag ~= last and (wanted == nil or wanted[flag] == true) then out[#out + 1] = flag end
    last = flag
  end
  return out
end

--- The kernel's release and version as `facts` holds them, which
--- [`HostId.describe`] logs: macOS's release is the system volume's
--- SystemVersion.plist, and it has no version.
local function kernel_parts(facts: HostId.Facts): {string}
  if facts.sysname == "Darwin" then return { facts.read(darwin_system) or "" } end
  return { facts.read("/proc/sys/kernel/osrelease") or "", facts.read("/proc/sys/kernel/version") or "" }
end

--- What [`HostId.kernel`] hashes of [`kernel_parts`]: on Linux, the
--- release's series alone (`7.0` of `7.0.0-1017-azure`), or the whole
--- release where it names none; on macOS, the system volume's
--- SystemVersion.plist whole, and the OS cryptex's after it where there
--- is one, as internal/build/declared_key.tl's [`kernel_text`] reads them.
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
  local flags = HostId.cpu_flags(facts)
  lines[#lines + 1] = "  keyed features " .. table.concat(flags, " ")
  local have: mut {string:boolean} = {}
  for _, flag in ipairs(flags) do
    have[flag] = true
  end
  local lacking: mut {string} = {}
  for _, flag in ipairs(keep[facts.machine] or {}) do
    if have[flag] ~= true then lacking[#lacking + 1] = flag end
  end
  lines[#lines + 1] = "  dispatched features absent " .. table.concat(lacking, " ")
  return table.concat(lines, "\n") .. "\n"
end

-- No test runs this: none runs the system's docker or sysctl, and the
-- tests hold every name to what a recorded host printed. Where
-- one goes wrong, the step fails or the host names fewer features, which
-- a leg's first run shows.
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
    -- By its path: /usr/sbin is not on every shell's default PATH.
    sysctl = function(name: string): string?
      local result, _ = Child.run({ "/usr/sbin/sysctl", "-n", name }, { env = env, stdin = "null",
        stdout = "capture", stderr = "null", timeout_ns = Clock.seconds(30) })
      if result == nil or not result.ok then return nil end
      return result.stdout or ""
    end,
    docker_version = function(): string?, string
      if docker == nil then return nil, "docker: not found" end
      local result, _ = Child.run({ docker, "version", "--format", "{{.Server.Version}}" },
        { env = env, stdin = "null", stdout = "capture", stderr = Fs.stderr,
          timeout_ns = Clock.seconds(120) })
      if result == nil or not result.ok then return nil, "docker version failed" end
      return result.stdout or "", ""
    end,
  }
end

function HostId.leg_host_id(words: {string}, env: {string:string}, facts: HostId.Facts,
                            say: function(text: string)): integer
  local function refuse(why: string, code: integer): integer
    local _, _ = Fs.put(Fs.stderr, "leg-host-id: " .. why .. "\n")
    return code
  end
  local name, image, runner, started = words[1], words[2], words[3], words[4]
  if #words ~= 4 or name == nil or image == nil or runner == nil or started == nil then
    return refuse("usage: leg-host-id NAME IMAGE RUNNER STARTED", 2)
  end
  local system_os, system_version = env["ImageOS"] or "", env["ImageVersion"] or ""
  if image == "" then
    if runner == "" then return refuse("a leg with no image names no RUNNER", 2) end
    if system_os == "" or system_version == "" then
      return refuse("a leg with no image needs ImageOS and ImageVersion", 2)
    end
  end
  -- A sandboxed worker's /proc has no /proc/sys, so internal/build/declared_key.tl's [`kernel_text`] takes a
  -- Linux host's release from uname, where this step reads the file: refuse a host where the two differ,
  -- which would split its verdict cache from the one this step names.
  if facts.sysname == "Linux" and facts.release ~= nil then
    local osrelease = facts.read("/proc/sys/kernel/osrelease")
    if osrelease ~= nil and osrelease ~= facts.release .. "\n" then
      return refuse(string.format("uname's release %q is not /proc/sys/kernel/osrelease's %q, which " ..
          "internal/build/declared_key.tl and this step each read: a key would name another kernel", facts.release,
        chomp(osrelease)), 1)
    end
  end
  local id: string
  -- What names the cache: on a Linux leg, the image beside what COSMIC_HOST_ID holds, as before the image was
  -- keyed apart, so a new image still restores no verdicts.
  -- TODO: name a Linux leg's cache without its image, so a new image restores the last one's verdicts and reruns
  -- only the modules given the system's paths, once sharing a leg's verdicts across runners is decided (the TODO
  -- on ci/orchestration.tl's `stands`).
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
      local _, _ = Fs.put(Fs.stderr, "leg-host-id: " .. trouble .. "\n")
    end
    return ok
  end
  if not wrote(StepEnv.variables(env, table.concat(env_lines, "\n") .. "\n", say)) then return 1 end
  if not wrote(StepEnv.output(env, "prefix=" .. prefix .. "\nverdicts=" .. prefix .. HostId.kernel(facts) .. "-\n", say)) then
    return 1
  end
  local _, _ = Fs.put(Fs.stderr, "leg-host-id: " .. name .. " host\n" .. HostId.describe(facts))
  return 0
end

function HostId.command(argv: {string}): integer
  local words: mut {string} = {}
  for _, word in ipairs(argv) do
    words[#words + 1] = word
  end
  local env = Env.all()
  return HostId.leg_host_id(words, env, HostId.live(env), function(text: string)
    local _, _ = Fs.put(Fs.stdout, text)
  end)
end

return HostId
