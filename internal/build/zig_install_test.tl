--- What the tree copies from the pinned zig's install, held to the install itself: the musl record of the bill of
--- materials ([`internal.build.bom`]) and its notices, and the system call numbers of the sandbox's filter
--- (core/promises_calls.h). The install is found as a check of the core's C finds it ([`internal.build.c`]): under the
--- zig cache, where bin/zig.pin's release for this host unpacks. A run with no install (a seeded boot) skips
--- (`pinned_zig`).

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Zig = require("internal.build.zig")
local bom = require("internal.build.bom")

Test.policy{
  grants = {
    { path = "bin/zig.pin", letters = "r" },
    { path = "internal/build/bom/", letters = "r" },
    { path = "core/promises_calls.h", letters = "r" },
    { path = "/cache/zig", letters = "rwxc" },
  },
  env = { "COSMIC_ZIG" },
  requires = { "pinned_zig" },
}

local root = assert(Fs.absolute("."))

--- The directory of the pinned zig's install: skips where COSMIC_ZIG names another zig, which need not be the pin's.
local function install(): string
  local cache = assert(Fs.cache_dir("zig", { make = false }))
  local zig = assert(Zig.pinned_program(root, cache))
  local named = Env.read("COSMIC_ZIG")
  if named ~= nil and named ~= "" and Fs.absolute(named) ~= Fs.absolute(zig) then
    Test.skip("COSMIC_ZIG names " .. named .. ", not the pinned zig at " .. zig)
  end
  return Fs.dirname(zig)
end

--- The bytes of `path`, which must be there.
local function read(path: string): string
  local text, trouble = Fs.read(path)
  assert(text ~= nil, path .. ": " .. tostring(trouble))
  return text
end

--- internal/build/bom/musl.pin names the musl the pinned zig carries, and the notices beside the records are that musl's
--- COPYRIGHT and zig's LICENSE, byte for byte: a zig bump that moves musl, or a notice that changed, fails here.
local function test_the_musl_record_and_its_notices_are_the_pinned_zig_s()
  local dir = install()
  local musl = assert(bom.parse("musl", read(root .. "/internal/build/bom/musl.pin")))
  local version = read(dir .. "/lib/libc/musl/src/internal/version.h"):match('#define VERSION "([^"]+)"')
  assert(version ~= nil, "the pinned zig's musl names no version")
  assert(musl.version == version, "internal/build/bom/musl.pin names musl " .. musl.version .. "; the pinned zig carries " ..
      version)
  assert(read(root .. "/internal/build/bom/musl.COPYRIGHT") == read(dir .. "/lib/libc/musl/COPYRIGHT"),
    "internal/build/bom/musl.COPYRIGHT is not the pinned zig's lib/libc/musl/COPYRIGHT")
  assert(read(root .. "/internal/build/bom/zig.LICENSE") == read(dir .. "/LICENSE"),
    "internal/build/bom/zig.LICENSE is not the pinned zig's LICENSE")
end

--- The calls of the list `name` of core/promises_calls.h, by name.
local function listed(text: string, name: string): {string: integer}
  local found = text:match("#define " .. name .. "%(X%)(.-)\n\n")
  assert(found ~= nil, "core/promises_calls.h has no list " .. name)
  -- A call in a comment is none the compiler sees.
  local body = found:gsub("/%*.-%*/", ""):gsub("//[^\n]*", "")
  local out: mut {string: integer} = {}
  for call, number in body:gmatch("X%(([%w_]+), (%d+)%)") do
    assert(out[call] == nil, name .. " names " .. call .. " twice")
    out[call] = assert(math.tointeger(number))
  end
  return out
end

--- The calls `__NR_<name> <number>` of a kernel header, by name.
local function numbered(text: string, path: string): {string: integer}
  local out: mut {string: integer} = {}
  for line in text:gmatch("[^\n]+") do
    local call, value = line:match("^#define __NR_([%w_]+)%s+(%S+)")
    if call ~= nil and value ~= nil then
      local number = math.tointeger(value)
      assert(number ~= nil, path .. ": __NR_" .. call .. " is " .. value .. ", no number")
      out[call] = number
    end
  end
  return out
end

--- What `left` names that `right` does not, or numbers otherwise, as lines `<call> <number>`, sorted.
local function differing(left: {string: integer}, right: {string: integer}): string
  local out: mut {string} = {}
  for call, number in pairs(left) do
    if right[call] ~= number then
      out[#out + 1] = call .. " " .. tostring(number)
    end
  end
  table.sort(out)
  return table.concat(out, ", ")
end

--- Each list of core/promises_calls.h is its architecture's asm/unistd_64.h of the pinned zig's kernel headers, call for
--- call: none missing, none extra, every number the same. The filter's own `_Static_assert`s hold only a sample of each
--- to the host's headers.
local function test_the_filter_s_call_lists_are_the_pinned_zig_s_headers()
  local dir = install()
  local text = read(root .. "/core/promises_calls.h")
  for _, row in ipairs({ { "X86_64_CALLS", "x86-linux-any" }, { "AARCH64_CALLS", "aarch64-linux-any" } }) do
    local name, headers = assert(row[1]), assert(row[2])
    local path = dir .. "/lib/libc/include/" .. headers .. "/asm/unistd_64.h"
    local list, kernel = listed(text, name), numbered(read(path), path)
    local missing, extra = differing(kernel, list), differing(list, kernel)
    assert(missing == "" and extra == "", name .. " and the pinned zig's " .. headers ..
        "/asm/unistd_64.h disagree; the headers' calls the list lacks or numbers otherwise: [" .. missing ..
        "]; the list's the headers lack or number otherwise: [" .. extra .. "]")
  end
end
