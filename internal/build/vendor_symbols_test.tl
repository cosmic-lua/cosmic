--- The names core/vendor_symbols.zig keeps when the vendored libraries are
--- optimized together. A name missing from `used` or `through_headers`
--- fails the core's link; what fails nothing there is held here: a name of
--- `used` the core no longer spells anywhere, comments too, and one of
--- mimalloc's stand-ins left out, for which libc's own would be linked. A
--- stale name of `through_headers` is not found.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{
  grants = {
    { path = "build.zig", letters = "r" },
    { path = "core/", letters = "r" },
    { path = "vendor/mimalloc/src/alloc/alloc-override.c", letters = "r" },
  },
}

--- The names of the array `array` of core/vendor_symbols.zig, in its order.
local function names_of(array: string): {string}
  local source = assert(Fs.read("core/vendor_symbols.zig"))
  local from = assert(source:find("\npub const " .. array .. " = ", 1, true), array)
  local to = assert(source:find("\n};", from, true))
  local names: mut {string} = {}
  for name in source:sub(from, to):gmatch('"([^"]+)"') do
    names[#names + 1] = name
  end
  assert(#names > 0, array)
  return names
end

--- Every identifier spelled in the C a release core compiles (build.zig's
--- `core_sources` and `ownCoreFiles`, without the checked core's) and in the
--- headers beside it.
local function spelled(): {string:boolean}
  local found: mut {string:boolean} = {}
  local paths: mut {string} = { "core/entry.c", "core/testing.c", "core/startup_hook.c" }
  local build = assert(Fs.read("build.zig"))
  local from = assert(build:find("\nconst core_sources = ", 1, true))
  local to = assert(build:find("\n};", from, true))
  for name in build:sub(from, to):gmatch('"([^"]+)"') do
    paths[#paths + 1] = "core/" .. name
  end
  for _, name in ipairs(assert(Fs.list("core"))) do
    if name:find("%.h$") then
      paths[#paths + 1] = "core/" .. name
    end
  end
  for _, path in ipairs(paths) do
    for word in assert(Fs.read(path)):gmatch("[%a_][%w_]*") do
      found[word] = true
    end
  end
  return found
end

local function test_each_array_is_sorted_and_no_name_is_in_two()
  local seen: mut {string:string} = {}
  for _, array in ipairs{ "used", "through_headers", "allocator" } do
    local before = ""
    for _, name in ipairs(names_of(array)) do
      assert(before < name, array .. ": " .. name .. " goes before " .. before)
      assert(seen[name] == nil, name .. " is in both " .. array .. " and " .. (seen[name] or ""))
      seen[name] = array
      before = name
    end
  end
end

local function test_the_core_spells_each_name_used()
  local found = spelled()
  local unused: mut {string} = {}
  for _, name in ipairs(names_of("used")) do
    if not (found[name] == true) then
      unused[#unused + 1] = name
    end
  end
  assert(#unused == 0, "core/vendor_symbols.zig: the core's C does not spell these; take them out of `used`, or move those a header's macro uses to `through_headers`: " ..
      table.concat(unused, " "))
end

local function test_no_name_through_headers_is_spelled()
  local found = spelled()
  for _, name in ipairs(names_of("through_headers")) do
    assert(not (found[name] == true), name .. " is spelled in the core's C: it belongs in `used`")
  end
end

--- mimalloc's overrides are what alloc-override.c defines past its C++
--- half, by their mangled names, and the six it forwards on every system
--- but Apple's and Windows'. The operators mangled for a `size_t` that is
--- not `unsigned long` (`y` and `j`) are no Linux target's of ours.
local function test_the_allocator_is_whole()
  local source = assert(Fs.read("vendor/mimalloc/src/alloc/alloc-override.c"))
  local from = assert(source:find("\n#elif (defined(__GNUC__) || defined(__clang__))\n", 1, true))
  local defined: mut {string:boolean} = {}
  for _, name in ipairs{ "calloc", "free", "malloc", "realloc", "strdup", "strndup" } do
    assert(source:find("mi_decl_export [^\n]*[ *]" .. name .. "%([^\n]*MI_FORWARD"), name)
    defined[name] = true
  end
  for line in source:sub(from):gmatch("[^\n]+") do
    local name = line:match("^%s*[%a_][%w_ ]*[ *]+([%a_][%w_]*)%([^)]*%)%s*MI_FORWARD") or
      line:match("^%s*[%a_][%w_ ]*[ *]+([%a_][%w_]*)%([^)]*%)%s*{")
    if name ~= nil and not name:find("^_Zn[wa][yj]") and not name:find("^_Zd[la]Pv[yj]") then
      defined[name] = true
    end
  end
  local kept: mut {string:boolean} = {}
  for _, name in ipairs(names_of("allocator")) do
    assert(defined[name] == true, name .. " is no override of mimalloc's")
    kept[name] = true
  end
  for name in pairs(defined) do
    assert(kept[name] == true, "core/vendor_symbols.zig: `allocator` lacks " .. name)
  end
end
