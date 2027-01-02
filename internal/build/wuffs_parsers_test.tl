--- Proves each core/*_wuffs.h was made from the Wuffs source beside it, by
--- the version of the compiler vendor/wuffs is, so that an edit of a source,
--- or a version bump, whose C was not made again cannot pass unseen. That the
--- C is what the compiler makes is CI's to hold, which has Go (`bin/wuffs-parsers --check`).

local Fs = require("cosmic.fs")
local StageWuffsParsers = require("internal.build.stage_wuffs_parsers")
local Test = require("cosmic.test")
local WuffsParsers = require("internal.build.wuffs_parsers")

Test.policy{ grants = { { path = "internal/build/", letters = "r" },
  { path = "core/", letters = "r" }, { path = "vendor/wuffs/PIN", letters = "r" } } }

local function test_each_header_is_made_from_its_source()
  local version = WuffsParsers.version((assert(Fs.read(WuffsParsers.PIN))))
  local names = assert(WuffsParsers.names())
  assert(#names > 0, "core/ holds no parser")
  for _, name in ipairs(names) do
    local source, header = assert(Fs.read(WuffsParsers.source_path(name))), assert(Fs.read(WuffsParsers.header_path(name)))
    -- Up to the compiler's first line, from where CI compares.
    local opening = WuffsParsers.opening(name, source, version) .. "#ifndef WUFFS_INCLUDE_GUARD__"
    assert(header:sub(1, #opening) == opening and header:match("\n#pragma clang attribute pop\n$") ~= nil,
      WuffsParsers.header_path(name) .. " is not made from " .. WuffsParsers.source_path(name) .. ": run bin/wuffs-parsers")
  end
end

--- The project in which the release runs the writer has every module of the tree that the writer requires, itself or
--- through another: that release finds no other. `--check` looks again where one of them changed.
local function test_the_stage_has_what_the_writer_requires()
  local copied: mut {string: boolean} = {}
  for _, name in ipairs(StageWuffsParsers.MODULES) do
    copied[name] = true
  end
  assert(copied["write_wuffs_parsers"] == true)
  local watched = " " .. table.concat(StageWuffsParsers.watched(), " ") .. " "
  for name in pairs(copied) do
    assert(watched:find(" internal/build/" .. name .. ".tl ", 1, true) ~= nil, "bin/wuffs-parsers --check passes over a change of " .. name)
    local source = assert(Fs.read("internal/build/" .. name .. ".tl"))
    for required in source:gmatch("require%(\"internal%.build%.([%w_.]+)\"%)") do
      assert(copied[(required:gsub("%.", "/"))] == true, "bin/wuffs-parsers does not copy internal.build." .. required)
    end
  end
end

local function test_each_header_has_its_source()
  for _, entry in ipairs((assert(Fs.list("core")))) do
    local name = entry:match("^(.+)_wuffs%.h$")
    if name ~= nil then
      assert(assert(Fs.status(WuffsParsers.source_path(name))).exists, "core/" .. entry .. " is made from no source")
    end
  end
end

local function test_a_header_takes_the_vendored_base()
  local made = assert(WuffsParsers.header("some", "source", "1.2", "int a;\n#include \"./wuffs-base.c\"\nint b;\n"))
  assert(made:find("sha256 41cf6794ba4200b839c53531555f0f3998df4cbb01a4d5cb0b94e3ca5e23947d */", 1, true), made)
  assert(made:find("#define WUFFS_CONFIG__MODULE__SOME\n", 1, true), made)
  assert(made:find("int a;\n#include \"wuffs.h\"\nint b;\n", 1, true), made)
  local none, why = WuffsParsers.header("some", "source", "1.2", "int a;\n")
  assert(none == nil)
  assert(why.message:find("does not include wuffs-base.c", 1, true), why.message)
end
