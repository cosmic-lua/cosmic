--- Proves each core/*_wuffs.h was made from the Wuffs source beside it, by
--- the version of the compiler vendor/wuffs is, so that an edit of a source,
--- or a version bump, whose C was not made again cannot pass unseen. That the
--- C is what the compiler makes is CI's to hold, which has Go (.github/scripts/wuffs-parsers.sh).

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local WuffsParsers = require("internal.build.wuffs_parsers")

Test.policy{ grants = { { path = "core/", letters = "r" }, { path = "vendor/wuffs/PIN", letters = "r" } } }

local function test_each_header_is_made_from_its_source()
  local version = WuffsParsers.version((assert(Fs.read(WuffsParsers.PIN))))
  local names = assert(WuffsParsers.names())
  assert(#names > 0, "core/ holds no parser")
  for _, name in ipairs(names) do
    local source, header = assert(Fs.read(WuffsParsers.source_path(name))), assert(Fs.read(WuffsParsers.header_path(name)))
    -- Up to the compiler's first line, from where CI compares.
    local opening = WuffsParsers.opening(name, source, version) .. "#ifndef WUFFS_INCLUDE_GUARD__"
    assert(header:sub(1, #opening) == opening, WuffsParsers.header_path(name) ..
        " is not made from " .. WuffsParsers.source_path(name) .. ": run bin/cosmic internal/build/write_wuffs_parsers.tl")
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
