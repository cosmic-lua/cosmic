--- `leg-host-id`, which names a CI leg's host (COSMIC_HOST_ID and
--- COSMIC_SYSTEM_ID) and the leg's verdict cache:
--- `verdicts-<leg>-<16 hex of a sha256 of COSMIC_HOST_ID, after a Linux leg's image>-` and the host's
--- kernel, as ci.yml's restore, lookup and save key it. A Linux leg is
--- named by its container, the macOS leg, which has none, by its runner.
--- It runs against recorded hosts, whose digests and names are vectors
--- recorded from the original shell implementation: a byte that moves
--- renames every verdict cache.
local Fs = require("cosmic.fs")
local HostId = require("ci.host_id")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")

--- The recorded hosts, which internal/build/host_features_test.tl holds
--- `declared_key.host_kernel` and `host_cpu` to as well.
Test.policy{
  grants = { { path = "ci/testdata/host_features", letters = "r" } },
}

local record Vector
  name: string
  sysname: string
  machine: string
  cpuinfo?: string
  osrelease?: string
  --- The OS cryptex's SystemVersion.plist, on macOS.
  cryptex?: string
  version?: string
  sysctl?: {string:string}
  kernel: string
  kept: string
end
local VECTOR <const> = Shape.record_of("Vector")
local VECTORS <const> = Shape.list(VECTOR.spec)

local function vectors(): {Vector}
  local text = assert(Fs.read("ci/testdata/host_features/vectors.json"))
  local found, trouble: {Vector}?, string = Shape.decode_into(text, VECTORS)
  assert(found ~= nil, trouble)
  return found
end

--- The facts of the recorded host `vector`, where `docker` is the
--- version the engine prints (nil: it fails).
local function facts_of(vector: Vector, docker?: string): HostId.Facts
  local files: mut {string:string} = {}
  local function put(path: string, content?: string)
    if content ~= nil then files[path] = content end
  end
  if vector.sysname == "Darwin" then
    put("/System/Library/CoreServices/SystemVersion.plist", vector.osrelease)
    put("/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist", vector.cryptex)
  else
    put("/proc/cpuinfo", vector.cpuinfo)
    put("/proc/sys/kernel/osrelease", vector.osrelease)
    put("/proc/sys/kernel/version", vector.version)
  end
  local release: string? = nil
  if vector.sysname ~= "Darwin" and vector.osrelease ~= nil then
    release = (vector.osrelease:gsub("\n$", ""))
  end
  return {
    sysname = vector.sysname,
    machine = vector.machine,
    release = release,
    read = function(path: string): string? return files[path] end,
    sysctl = function(name: string): string?
      local answer = (vector.sysctl or {})[name]
      return if answer ~= nil then answer .. "\n" else nil end
    end,
    docker_version = function(): string?, string
      if docker == nil then return nil, "Cannot connect" end
      return docker, ""
    end,
  }
end

local function vector_named(name: string): Vector
  for _, vector in ipairs(vectors()) do
    if vector.name == name then return vector end
  end
  error("no recorded host " .. name)
end

--- Every recorded host is named as its vector says: x86_64,
--- aarch64 and a machine no audit has read; spaces, tabs, CRLF, no final
--- line break, bytes beyond ASCII; a host with no cpuinfo or no kernel
--- files; and macOS, which asks sysctl. The features it keys are the
--- vector's `kept`.
local function test_every_recorded_host_is_named_as_the_script_named_it()
  local count = 0
  for _, vector in ipairs(vectors()) do
    local named = HostId.kernel(facts_of(vector))
    assert(named == vector.kernel, vector.name .. ": " .. named .. ", the script " .. vector.kernel)
    local kept = table.concat(HostId.cpu_flags(facts_of(vector)), " ")
    assert(kept == vector.kept, vector.name .. ": " .. kept .. ", recorded " .. vector.kept)
    count = count + 1
  end
  assert(count >= 20, "the recorded hosts are gone")
end

--- The kernel of a host moves with its release's series, and with
--- nothing else: not with another build of the series or its version
--- string, so runners of one series from other clouds restore one cache,
--- and not with the processor's features, so runners of other
--- processors do.
local function test_what_moves_the_kernel_of_a_host()
  local x86 = vector_named("x86")
  local function kernel(cpuinfo: string, osrelease: string, version: string): string
    return HostId.kernel(facts_of({ name = "", sysname = "Linux", machine = "x86_64",
      cpuinfo = cpuinfo, osrelease = osrelease, version = version, kernel = "", kept = "" }))
  end
  local start = kernel("flags : aes pclmulqdq sse4_1 ssse3\n", "6.17.0-1022-azure\n", "#22-Ubuntu SMP\n")
  assert(kernel("flags : aes pclmulqdq\n", "6.17.0-1022-azure\n", "#22-Ubuntu SMP\n") == start,
    "the processor named another kernel")
  assert(kernel("flags : aes pclmulqdq sse4_1 ssse3\n", "6.17.0-1023-aws\n", "#22-Ubuntu SMP\n") == start,
    "another build of the series named another kernel")
  assert(kernel("flags : aes pclmulqdq sse4_1 ssse3\n", "6.17.0-1022-azure\n", "#23-Ubuntu SMP\n") == start,
    "another version string named another kernel")
  assert(kernel("flags : aes pclmulqdq sse4_1 ssse3\n", "6.18.0-1001-azure\n", "#1-Ubuntu SMP\n") ~= start)
  assert(HostId.kernel(facts_of(x86)) == x86.kernel)
end

--- On macOS the OS cryptex's SystemVersion.plist moves the kernel beside the system volume's, since a Rapid Security
--- Response names itself only there; a host with none keys as its recorded vector does.
local function test_a_macos_cryptex_moves_the_kernel()
  local darwin = vector_named("darwin-all")
  local function with_cryptex(text?: string): string
    local facts = facts_of(darwin)
    local read = facts.read
    return HostId.kernel({ sysname = facts.sysname, machine = facts.machine, sysctl = facts.sysctl,
      docker_version = facts.docker_version, read = function(path: string): string?
        if path == "/System/Cryptexes/OS/System/Library/CoreServices/SystemVersion.plist" then
          return text
        end
        return read(path)
      end })
  end
  assert(with_cryptex(nil) == darwin.kernel)
  assert(with_cryptex("") == darwin.kernel)
  local responded = with_cryptex("<key>ProductVersionExtra</key><string>(a)</string>\n")
  assert(responded ~= darwin.kernel, "a Rapid Security Response moved no kernel")
  assert(with_cryptex("<key>ProductVersionExtra</key><string>(b)</string>\n") ~= responded)
end

--- The features a host keys are those a core on it chooses code by, once,
--- in byte order: features no core chooses code by, and their order,
--- are not among them.
local function test_what_the_features_of_a_host_are()
  local function flags(cpuinfo: string): string
    return table.concat(HostId.cpu_flags(facts_of({ name = "", sysname = "Linux", machine = "x86_64",
      cpuinfo = cpuinfo, osrelease = "r\n", version = "v\n", kernel = "", kept = "" })), " ")
  end
  assert(flags("flags : sse4_1 aes ssse3 pclmulqdq avx512er aes\n") == "aes pclmulqdq sse4_1 ssse3")
  assert(flags("flags : bmi2 avx512bw avx2 avx512ifma avx512er\n") == "avx2 avx512bw avx512ifma bmi2")
  assert(flags("") == "")
end

--- What the step logs of a host names the kernel's release and version it
--- hashes and the features it keys, and those it lacks, so CI's logs say
--- which part differs between runners.
local function test_the_step_describes_the_host_it_hashed()
  local text = HostId.describe(facts_of(vector_named("x86")))
  assert(text:find("kernel " .. vector_named("x86").kernel, 1, true) ~= nil, text)
  assert(text:find('release "6.17.0-1022-azure"', 1, true) ~= nil, text)
  assert(text:find("keyed features aes", 1, true) ~= nil, text)
  assert(text:find("model name", 1, true) == nil and text:sub(-1) == "\n", text)
  local lacking = HostId.describe(facts_of(vector_named("x86-noaes")))
  assert(lacking:find("dispatched features absent .*aes") ~= nil, lacking)
  local responded = HostId.describe(facts_of(vector_named("darwin-cryptex")))
  assert(responded:find("kernel " .. vector_named("darwin-cryptex").kernel, 1, true) ~= nil, responded)
  assert(responded:find("  cryptex ", 1, true) ~= nil, responded)
  assert(HostId.describe(facts_of(vector_named("darwin-all"))):find("cryptex", 1, true) == nil)
end

--- Where the host's files are missing, or the machine is no x86 or arm
--- one, the digest is still a name.
local function test_a_host_with_no_files_is_still_named()
  local bare: HostId.Facts = {
    sysname = "", machine = "",
    read = function(_path: string): string? return nil end,
    sysctl = function(_name: string): string? return nil end,
    docker_version = function(): string?, string return nil, "" end,
  }
  -- sha256 of nothing, 16 hex digits.
  assert(HostId.kernel(bare) == "e3b0c44298fc1c14", HostId.kernel(bare))
  assert(#HostId.cpu_flags(bare) == 0)
end

--- How many recorded runs have been made, where `named` can count it.
local record Runs
  mut value: integer
end
local runs: Runs = { value = 0 }

--- What the command appends to $GITHUB_ENV and to $GITHUB_OUTPUT (nil
--- where `files` is false: unset), what it said and wrote to standard
--- output, and its status, run with `words` and `env` on the recorded
--- host `host`, whose engine prints `docker` as its version.
local function named(tmp: string, host: string, words: {string}, env: {string:string}, docker?: string):
    string?, string?, string, integer
  runs.value = runs.value + 1
  local dir = tmp .. "/run-" .. tostring(runs.value)
  assert(Fs.mkdirs(dir))
  local merged: mut {string:string} = { GITHUB_ENV = dir .. "/env", GITHUB_OUTPUT = dir .. "/output" }
  for name, value in pairs(env) do
    merged[name] = value
  end
  local said: mut {string} = {}
  local code = HostId.leg_host_id(words, merged, facts_of(vector_named(host), docker),
    function(text: string) said[#said + 1] = text end)
  local env_text, _ = Fs.read(dir .. "/env")
  local output, _ = Fs.read(dir .. "/output")
  return env_text, output, table.concat(said), code
end

local LINUX <const> = "x86"
local LINUX_KERNEL <const> = "86fd0d69b7b0e37d"
local IMAGE <const> = "ghcr.io/cosmic-lua/cosmic-ci-ubuntu@sha256:" ..
  "947fe8ea3f96e963d1e922113e55324276db1d6a92908d8c79094f29a23c8d4a"
local STARTED <const> = ("a"):rep(64)

--- A Linux leg is named by its container: the hash of how it is started and the engine's version, which every key
--- holds (COSMIC_HOST_ID), and the image apart (COSMIC_SYSTEM_ID), which only a module given the system's paths is
--- keyed by. Its cache is named by all three, as it was before the image was keyed apart: its name is unchanged.
local function test_a_linux_leg_is_named_by_its_container(tmp: string)
  local env, output, said, code = named(tmp, LINUX, { "linux-x86_64", "ghcr.io/c/i@sha256:ab",
    "ubuntu-24.04", "cafe" }, { ImageOS = "ubuntu24", ImageVersion = "1" }, "28.0.4")
  assert(code == 0 and said == "", said)
  assert(env == "COSMIC_SYSTEM_ID=ghcr.io/c/i@sha256:ab\nCOSMIC_HOST_ID=cafe docker-28.0.4\n", env)
  assert(output == "prefix=verdicts-linux-x86_64-4a1d76e5ec7ac3c6-\n" ..
      "verdicts=verdicts-linux-x86_64-4a1d76e5ec7ac3c6-" .. LINUX_KERNEL .. "-\n", output)
  -- Another image moves what is installed alone, which every key does not hold, and still names another cache.
  local other_env, other_output = named(tmp, LINUX, { "linux-x86_64", "ghcr.io/c/i@sha256:cd",
    "ubuntu-24.04", "cafe" }, { ImageOS = "ubuntu24", ImageVersion = "1" }, "28.0.4")
  assert(other_env == "COSMIC_SYSTEM_ID=ghcr.io/c/i@sha256:cd\nCOSMIC_HOST_ID=cafe docker-28.0.4\n", other_env)
  assert(other_output ~= output, "another image named the same cache")
end

--- A Linux host whose uname names another release than its
--- /proc/sys/kernel/osrelease is refused, since a sandboxed worker keys its
--- kernel by uname's and this step by the file's; a host with no such file
--- is named as before.
local function test_a_host_whose_uname_is_not_its_proc_is_refused(tmp: string)
  local dir = tmp .. "/uname"
  assert(Fs.mkdirs(dir))
  local env = { GITHUB_ENV = dir .. "/env", GITHUB_OUTPUT = dir .. "/output" }
  local words = { "linux-x86_64", "ghcr.io/c/i@sha256:ab", "ubuntu-24.04", "cafe" }
  local function with_release(release: string): HostId.Facts
    local facts = facts_of(vector_named(LINUX), "28.0.4")
    return { sysname = facts.sysname, machine = facts.machine, release = release, read = facts.read,
      sysctl = facts.sysctl, docker_version = facts.docker_version }
  end
  local said: mut {string} = {}
  local function say(text: string) said[#said + 1] = text end
  assert(HostId.leg_host_id(words, env, with_release("6.17.0-1022-azure"), say) == 0)
  assert(HostId.leg_host_id(words, env, with_release("6.18.0-1-azure"), say) == 1)
  local bare = facts_of({ name = "", sysname = "Linux", machine = "x86_64", kernel = "", kept = "" }, "28.0.4")
  assert(bare.release == nil and HostId.leg_host_id(words, env, bare, say) == 0)
  local unread: HostId.Facts = { sysname = bare.sysname, machine = bare.machine, release = "6.18.0-1-azure",
    read = bare.read, sysctl = bare.sysctl, docker_version = bare.docker_version }
  assert(HostId.leg_host_id(words, env, unread, say) == 0)
end

--- The names ci.yml's three steps give: the platform job's, the checked
--- job's, and the light run's, which keeps no COSMIC_HOST_ID
--- (GITHUB_ENV=/dev/null) and keys by the platform job's.
local function test_the_workflows_legs_are_named_as_the_script_named_them(tmp: string)
  local _, platform = named(tmp, "this", { "linux-x86_64", IMAGE, "ubuntu-24.04", STARTED }, {}, "28.0.4")
  assert(platform == "prefix=verdicts-linux-x86_64-cd38a6c7ffd72fed-\n" ..
      "verdicts=verdicts-linux-x86_64-cd38a6c7ffd72fed-39eecf1242a56852-\n", platform)
  local env, checked = named(tmp, "this", { "linux-x86_64-checked", IMAGE, "ubuntu-24.04", STARTED }, {}, "28.0.4")
  assert(env == "COSMIC_SYSTEM_ID=" .. IMAGE .. "\nCOSMIC_HOST_ID=" .. STARTED .. " docker-28.0.4\n", env)
  assert(checked == "prefix=verdicts-linux-x86_64-checked-cd38a6c7ffd72fed-\n" ..
      "verdicts=verdicts-linux-x86_64-checked-cd38a6c7ffd72fed-39eecf1242a56852-\n", checked)
  local none, light = named(tmp, "this", { "linux-x86_64", IMAGE, "ubuntu-24.04", STARTED },
    { GITHUB_ENV = "/dev/null" }, "28.0.4")
  assert(none == nil, "the environment file is /dev/null's")
  assert(light == platform, light)
  local _, arm = named(tmp, "arm", { "linux-aarch64", "ghcr.io/c/arm@sha256:cd", "ubuntu-24.04-arm", "beef" },
    {}, "28.0.4")
  assert(arm == "prefix=verdicts-linux-aarch64-5d5805cd0d3eb351-\n" ..
      "verdicts=verdicts-linux-aarch64-5d5805cd0d3eb351-86fd0d69b7b0e37d-\n", arm)
  -- A leg with no runner is named by its container alone, and a name
  -- is taken as given.
  local _, odd = named(tmp, "this", { "a b", "i", "r", "s" }, {}, "28.0.4")
  assert(odd == "prefix=verdicts-a b-561229c72f9f67eb-\nverdicts=verdicts-a b-561229c72f9f67eb-" ..
      "39eecf1242a56852-\n", odd)
  local _, bare = named(tmp, "this", { "alpine-x86_64", "img", "", "abc" }, {}, "28.0.4")
  assert(bare == "prefix=verdicts-alpine-x86_64-2b06a98f2cd61c3a-\nverdicts=verdicts-alpine-x86_64-" ..
      "2b06a98f2cd61c3a-39eecf1242a56852-\n", bare)
end

--- The macOS leg, with no image, is named by its runner, and names the
--- runner's image version apart (COSMIC_SYSTEM_ID), which only a
--- module given the system's paths is keyed by; it runs no docker.
local function test_the_macos_leg_is_named_by_its_runner(tmp: string)
  local env, output, said, code = named(tmp, "darwin-all", { "macos-aarch64", "", "macos-15", "cafe" },
    { ImageOS = "macos15", ImageVersion = "20250922.1" })
  assert(code == 0 and said == "", said)
  assert(env == "COSMIC_SYSTEM_ID=macos15 20250922.1\nCOSMIC_HOST_ID=macos-15\n", env)
  assert(output == "prefix=verdicts-macos-aarch64-76f4af51eb54ac60-\n" ..
      "verdicts=verdicts-macos-aarch64-76f4af51eb54ac60-02bdd768a50cb64e-\n", output)
  -- The image's version names no cache of its own: a new one restores
  -- the last and reruns only what is keyed by it.
  local _, again = named(tmp, "darwin-all", { "macos-aarch64", "", "macos-15", "beef" },
    { ImageOS = "macos15", ImageVersion = "20251006.2" })
  assert(again == output, again)
end

--- What the engine prints, less the line breaks that end it, names the
--- host; an engine that fails refuses the leg, and writes nothing.
local function test_the_engines_version_is_taken_as_printed(tmp: string)
  local env = named(tmp, LINUX, { "linux-x86_64", "img", "r", "s" }, {}, "28.0.4\n\n\n")
  assert(env == "COSMIC_SYSTEM_ID=img\nCOSMIC_HOST_ID=s docker-28.0.4\n", tostring(env))
  local failed_env, failed_output, _, code = named(tmp, LINUX, { "linux-x86_64", "img", "r", "s" }, {})
  assert(code == 1 and failed_env == nil and failed_output == nil, tostring(code))
  -- The macOS leg asks no engine.
  local _, _, _, mac = named(tmp, "darwin-all", { "macos-aarch64", "", "macos-15", "beef" },
    { ImageOS = "macos15", ImageVersion = "1" })
  assert(mac == 0)
end

--- With no $GITHUB_ENV or $GITHUB_OUTPUT, or empty ones, the lines go to
--- standard output, the environment's first, for a run by hand.
local function test_unset_files_say_their_lines_instead(tmp: string)
  local _, _, said, code = named(tmp, LINUX, { "linux-x86_64", "img", "r", "s" },
    { GITHUB_ENV = "", GITHUB_OUTPUT = "" }, "28.0.4")
  assert(code == 0)
  assert(said == "COSMIC_SYSTEM_ID=img\nCOSMIC_HOST_ID=s docker-28.0.4\n" ..
      "prefix=verdicts-linux-x86_64-2e4dd1599b5fdb64-\n" ..
      "verdicts=verdicts-linux-x86_64-2e4dd1599b5fdb64-" .. LINUX_KERNEL .. "-\n", said)
  local _, _, mac = named(tmp, "darwin-all", { "macos-aarch64", "", "macos-15", "cafe" },
    { GITHUB_ENV = "", GITHUB_OUTPUT = "", ImageOS = "macos15", ImageVersion = "1" })
  assert(mac == "COSMIC_SYSTEM_ID=macos15 1\nCOSMIC_HOST_ID=macos-15\n" ..
      "prefix=verdicts-macos-aarch64-76f4af51eb54ac60-\n" ..
      "verdicts=verdicts-macos-aarch64-76f4af51eb54ac60-02bdd768a50cb64e-\n", mac)
end

--- One refused invocation: the words and the environment it was run with.
local record Refused
  args: {string}
  env: {string:string}
end

--- A leg with no image and no runner, or with no image and a runner that
--- names no image (ImageOS, ImageVersion), or the wrong count of words,
--- is refused before anything is written.
local function test_a_leg_named_by_nothing_is_refused(tmp: string)
  local image = { ImageOS = "macos15", ImageVersion = "20250922.1" }
  local mac = { "macos-aarch64", "", "macos-15", "cafe" }
  local cases: {Refused} = {
    { args = { "macos-aarch64", "", "", "cafe" }, env = image },
    { args = { "a", "b", "c" }, env = image },
    { args = { "a", "b", "c", "d", "e" }, env = image },
    { args = mac, env = {} },
    { args = mac, env = { ImageOS = "macos15", ImageVersion = "" } },
    { args = mac, env = { ImageOS = "", ImageVersion = "20250922.1" } },
  }
  for _, case in ipairs(cases) do
    local env, output, said, code = named(tmp, "darwin-all", case.args, case.env, "28.0.4")
    assert(code == 2 and env == nil and output == nil and said == "",
      table.concat(case.args, " ") .. ": " .. tostring(code))
  end
end
