--- The core's own C in coverage. A core built with native coverage --
--- every release core and the sanitized one -- reports every C line a
--- block begins on and puts hits on those lines; any other core reports
--- none, and its hits never name a C file. The case about a fresh
--- process's first window, which starts this program, is in
--- test/coverage_native_tool_test.tl.

local Coverage = require("cosmic.coverage")
local Hits = require("internal.build.coverage_hits")
local Hash = require("cosmic.hash")

local function is_core_c(path: string): boolean
  return path:match("^core/[%w_]+%.[ch]$") ~= nil
end

local function test_native_lines_are_core_c_files()
  for path, lines in pairs(Coverage.native_lines()) do
    assert(is_core_c(path), "not a core C path: " .. path)
    for line, observable in pairs(lines) do
      assert(line > 0 and observable == true, path .. ": bad line " .. tostring(line))
    end
  end
end

local function test_c_hits_land_on_native_lines()
  -- Hashing runs core/crypto.c inside this test's own window.
  assert(#Hash.sha256("coverage") == 32)
  local observable = Coverage.native_lines()
  local hits = Hits.snapshot()
  local crypto_hit = false
  for path, lines in pairs(hits) do
    if is_core_c(path) then
      local here = observable[path]
      assert(here ~= nil, path .. " was hit but is not observable")
      for line in pairs(lines) do
        assert(here[line] == true, path .. ":" .. tostring(line) .. " was hit but is not observable")
      end
      crypto_hit = crypto_hit or path == "core/crypto.c"
    end
  end
  if next(observable) ~= nil then
    assert(crypto_hit, "hashing hit no line of core/crypto.c")
  end
end

--- Each C function's entry is one of its lines, and hashing enters one
--- of core/crypto.c's functions within this test's own window.
local function test_function_entries_are_observable_lines()
  local lines = Coverage.native_lines()
  local functions = Coverage.native_functions()
  for _, f in ipairs(functions) do
    assert((lines[f.path] or {})[f.line] == true, f.path .. ":" .. tostring(f.line) .. " is not observable")
  end
  if next(lines) == nil then
    assert(#functions == 0, "a core without native coverage has no functions")
    return
  end
  assert(#Hash.sha256("entries") == 32)
  local hit = Hits.snapshot()["core/crypto.c"] or {}
  local entered = false
  for _, f in ipairs(functions) do
    entered = entered or (f.path == "core/crypto.c" and hit[f.line] == true)
  end
  assert(entered, "hashing entered no function of core/crypto.c")
end

--- No function of a parser written in Wuffs has a mark of its own (core/wuffs.h). One inlined into the core's own C does,
--- which this does not see.
local function test_no_function_of_a_wuffs_parser_is_watched()
  for _, f in ipairs(Coverage.native_functions()) do
    assert(f.path:match("_wuffs%.h$") == nil, f.path .. ": " .. f.name .. " is watched")
  end
end
