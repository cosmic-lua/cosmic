--- The names core/vendor_symbols.zig keeps when the vendored libraries are
--- optimized together. A name the core uses that is missing from it fails the
--- core's link, but for one of mimalloc's stand-ins, for which libc's own
--- would be linked. Lua's API is listed whole, used or not.
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{
  grants = {
    { path = "core/vendor_symbols.zig", letters = "r" },
    { path = "vendor/lua/src/", letters = "r" },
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

local function test_each_array_is_sorted_and_no_name_is_in_two()
  local seen: mut {string:string} = {}
  for _, array in ipairs{ "lua", "used", "allocator" } do
    local before = ""
    for _, name in ipairs(names_of(array)) do
      assert(before < name, array .. ": " .. name .. " goes before " .. before)
      assert(seen[name] == nil, name .. " is in both " .. array .. " and " .. (seen[name] or ""))
      seen[name] = array
      before = name
    end
  end
end

--- Lua's headers, as fetched, declare its API as `LUA_API int
--- (lua_gettop) (...)`. What cosmic's patches add is not looked for.
local function test_luas_api_is_whole()
  --- Declared, but in files of Lua's that cosmic does not compile.
  local left_out <const>: {string:boolean} = { luaL_openselectedlibs = true, luaopen_debug = true, luaopen_io = true,
    luaopen_os = true }
  local kept: mut {string:boolean} = {}
  for _, name in ipairs(names_of("lua")) do
    kept[name] = true
  end
  for _, header in ipairs{ "lua.h", "lauxlib.h", "lualib.h" } do
    local count = 0
    for name in assert(Fs.read("vendor/lua/src/" .. header)):gmatch("LUA%u*_API[^;]-%((lua[%w_]*)%)") do
      count = count + 1
      assert(kept[name] == true or left_out[name] == true, "core/vendor_symbols.zig: `lua` lacks " .. name)
    end
    assert(count > 10, header .. ": " .. tostring(count))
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
