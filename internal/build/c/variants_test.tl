--- The variants the C check dumps under are the targets and the
--- checked configuration build.zig and internal/build/vendor_libs.zig name: written out in
--- [`internal.build.c`] because zig has no form a program can read them
--- from, held to it here.

local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local c = require("internal.build.c")

Test.policy{
  grants = { { path = "build.zig", letters = "r" }, { path = "internal/build/vendor_libs.zig", letters = "r" } },
}

local function test_the_variants_are_build_zigs_targets()
  local source = assert(Fs.read("internal/build/vendor_libs.zig"))
  local block = assert(source:match("const targets = %[_%]Target{(.-)\n};"))
  local n = 0
  for id, name in block:gmatch('%.id = (%d+), %.name = "([^"]+)"') do
    n = n + 1
    local variant = assert(c.variants[n], "no variant for target " .. name)
    assert(variant.name == name and variant.target == name,
      "variant " .. tostring(n) .. " is " .. variant.name .. ", build.zig's is " .. name)
    assert(table.concat(variant.defines, " "):find("COSMIC_TARGET_ID=" .. id, 1, true),
      name .. " does not define its id " .. id)
  end
  assert(n == 3, "build.zig has " .. tostring(n) .. " targets")
  assert(#c.variants == n + 1, "one variant beside the targets, the checked core's")
end

local function test_the_checked_variant_has_the_checked_cores_defines()
  local source = assert(Fs.read("build.zig")) .. assert(Fs.read("internal/build/vendor_libs.zig"))
  local checked = Array.at(c.variants, #c.variants)
  assert(checked.name:find("checked", 1, true))
  local defines = table.concat(checked.defines, " ")
  for _, flag in ipairs({ "-DCOSMIC_CHECKED", "-DLUAI_ASSERT", "-DLUA_USE_APICHECK" }) do
    assert(source:find('"' .. flag .. '"', 1, true), "build.zig does not define " .. flag)
    assert(defines:find(flag, 1, true), "the checked variant does not define " .. flag)
  end
  assert(source:find('.id = 2, .name = "sanitized"', 1, true))
  assert(defines:find("COSMIC_CONFIGURATION_ID=2", 1, true))
end

local function test_the_analyzer_runs_under_build_zigs_own_warnings()
  local source = assert(Fs.read("build.zig"))
  local block = assert(source:match("const own_warnings = %[_%]%[%]const u8{(.-)\n};"))
  local listed: mut {string} = {}
  for flag in block:gmatch('"([^"]+)"') do
    listed[#listed + 1] = flag
  end
  assert(table.concat(listed, " ") == table.concat(c.own_warnings, " "),
    "build.zig's own_warnings are " .. table.concat(listed, " "))
end

--- `bin/zig build sanitized` waits for every release core only under `-Dboot-cores=all`: after an edit to one core C file
--- it linked the cores of the other targets, which the loop of a checkout never runs.
local function test_a_host_only_checked_boot_waits_for_the_hosts_core_alone()
  local source = assert(Fs.read("build.zig"))
  assert(source:find('if (boot_cores == .host) checked_boot.addArg("--host-only");', 1, true))
  local waits: mut {string} = {}
  for step in source:gmatch("checked_boot%.step%.dependOn(%b())") do
    waits[#waits + 1] = step
  end
  assert(table.concat(waits, " ") == "(if (boot_cores == .all) cores else host_core) (vendored)", table.concat(waits, " "))
end

--- A step keyed by zig's absolute path runs again where zig is kept elsewhere: the vendored libraries' LTO is over a
--- minute. Only the closure check, which is never cached, names the path.
local function test_no_cached_step_is_keyed_by_zigs_path()
  local source = assert(Fs.read("build.zig"))
  local named: mut {string} = {}
  for line in source:gmatch("[^\n]+") do
    if line:find("zig_exe", 1, true) and not line:match("^%s*//") then named[#named + 1] = line end
  end
  assert(#named == 1 and Array.at(named, 1):find('"cc", "-MM"', 1, true) ~= nil, table.concat(named, "\n"))
  local link = assert(source:match("\nfn vendorLinked%((.-)\n}\n"))
  assert(link:find('zigCommand(b, &.{ "ld.lld"', 1, true), "the vendored link does not go through zigCommand")
  local command = assert(source:match("\nfn zigCommand%((.-)\n}\n"))
  assert(command:find("COSMIC_ZIG_PROGRAM", 1, true) and command:find("zig_pin", 1, true),
    "zigCommand names no zig, or no pin")
end

--- build.zig's `analyze` reads the C for the host's shipped target, a musl one on Linux, as `cosmic fix` reads it for
--- x86_64-linux-musl (the first variant). For zig's native target, on a glibc host, it read glibc's headers, which
--- hide O_CLOEXEC from a file with no feature define where musl's declare it, so the file passed `fix` and failed the
--- checked leg alone.
local function test_the_analyzer_reads_for_a_shipped_target()
  local source = assert(Fs.read("build.zig"))
  local body = assert(source:match("\nfn analyze%((.-)\n}\n"))
  assert(body:find('"-target"', 1, true) and body:find("hostTarget", 1, true),
    "build.zig's analyze names no shipped target")
end

--- The analyzer's steps are cached, and an include directory's key is its path: without the headers as inputs, one
--- broken by an edit to a header stood as passed.
local function test_the_analyzer_is_keyed_by_the_headers_it_reads()
  local source = assert(Fs.read("build.zig"))
  local body = assert(source:match("\nfn analyze%((.-)\n}\n"))
  assert(body:find("for (sources.own.closure(path).files) |included| run.addFileInput(b.path(included));", 1, true),
    "build.zig's analyze declares no headers")
end

local function test_the_analyzed_files_are_build_zigs()
  local source = assert(Fs.read("build.zig"))
  local listed: mut {string} = {}
  for flag in assert(source:match("const core_sources = %[_%]%[%]const u8{(.-)\n};")):gmatch('"([^"]+)"') do
    listed[#listed + 1] = flag
  end
  local extra = assert(source:match("fn analyze%(.-const extra = %[_%]%[%]const u8{(.-)};"))
  for flag in extra:gmatch('"([^"]+)"') do
    listed[#listed + 1] = flag
  end
  assert(table.concat(listed, " ") == table.concat(c.analyzed, " "), "build.zig analyzes " .. table.concat(listed, " "))
end
