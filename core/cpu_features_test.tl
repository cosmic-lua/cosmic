--- What [`sys.cpu_features`] returns, which is the processor's own: a
--- verdict earned on one processor says nothing of another's, so this
--- module declares `cpu_features` and its tests are keyed by the
--- processor's features (doc/testing.md, "processor features"). A test
--- that only needs the result to be some list belongs where it is; one
--- whose pass or fail depends on what the processor has belongs here.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The processor's features are the subject, and /proc is where the
--- kernel lists them.
Test.policy{
  cpu_features = true,
  profiles = { "proc" },
}

--- The features `cpu_features` can return, by machine.
local KNOWN_FEATURES <const>: {string:{string:boolean}} = {
  x86_64 = { adx = true, aes = true, avx = true, avx2 = true, avx512_vbmi2 = true,
    avx512_vnni = true, avx512_vpopcntdq = true, avx512bw = true, avx512cd = true, avx512dq = true,
    avx512f = true, avx512ifma = true, avx512vl = true, avx_vnni = true, bmi1 = true, bmi2 = true, movbe = true,
    genuine_intel = true, osxsave = true, pclmulqdq = true, sha_ni = true, sse4_1 = true, ssse3 = true, vaes = true,
    vpclmulqdq = true, xcr0_ymm = true, xcr0_zmm = true, xsave = true },
  aarch64 = { aes = true, asimd = true, crc32 = true, pmull = true, sha1 = true, sha2 = true,
    sha3 = true, sha512 = true },
  arm64 = { aes = true, asimd = true, crc32 = true, pmull = true, sha1 = true, sha2 = true,
    sha3 = true, sha512 = true },
}

--- The names `cpu_features` gives the vector state an x86 system saves
--- (OSXSAVE, and XCR0's AVX and AVX-512 state), which /proc/cpuinfo does
--- not list, by the flag Linux lists only where each holds.
local SAVED_STATE <const>: {string:string} = { xsave = "osxsave", avx = "xcr0_ymm", avx512f = "xcr0_zmm" }

--- The file at `path`, or "" where it cannot be read.
local function read_file(path: string): string
  local got, _ = Fs.read(path)
  return got or ""
end

--- `cpu_features` names each feature this processor has, of those it
--- can return for its machine, once and in byte order, as
--- /proc/cpuinfo's "flags" or "Features" does where the worker has one
--- to read (its own procfs, a sandbox's, has none), with the saved state
--- those flags imply on x86 (`SAVED_STATE`), and `genuine_intel` where
--- its vendor_id line says GenuineIntel.
local function test_cpu_features_are_named_as_proc_cpuinfo_names_them()
  local names = assert(sys.uname())
  local known = KNOWN_FEATURES[names.machine] or {}
  local features = sys.cpu_features()
  for i, name in ipairs(features) do
    assert(known[name] == true, names.machine .. " answers " .. name)
    local before = features[i - 1]
    assert(i == 1 or (before ~= nil and before < name), "not in byte order, or twice: " .. name)
  end
  local cpuinfo = read_file("/proc/cpuinfo")
  if cpuinfo == "" then Test.skip("this host has no /proc/cpuinfo to list flags from") end
  local listed: mut {string:boolean} = {}
  for line in cpuinfo:gmatch("[^\n]+") do
    local flags = line:match("^flags%s*:%s*(.*)$") or line:match("^Features%s*:%s*(.*)$")
    for flag in (flags or ""):gmatch("%S+") do
      listed[flag] = true
      local state = if names.machine == "x86_64" then SAVED_STATE[flag] else nil end
      if state ~= nil then listed[state] = true end
    end
  end
  if names.machine == "x86_64" and ("\n" .. cpuinfo):find("\nvendor_id%s*:%s*GenuineIntel") ~= nil then
    listed["genuine_intel"] = true
  end
  local expected: mut {string} = {}
  for name in pairs(known) do
    if listed[name] == true then expected[#expected + 1] = name end
  end
  table.sort(expected)
  assert(table.concat(features, " ") == table.concat(expected, " "),
    "cpu_features answers " .. table.concat(features, " ") .. ", /proc/cpuinfo lists " ..
      table.concat(expected, " "))
end
