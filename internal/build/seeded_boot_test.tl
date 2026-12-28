--- What a boot on a release's core (internal/build/seeded_boot.tl) says for
--- build.zig: the target records it hands the bridge and the patched
--- trees it installs, which build.zig writes where zig boots the tree.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local artifact = require("internal.build.artifact")
local SeededBoot = require("internal.build.seeded_boot")
local TrainSuites = require("internal.ci.train_suites")
local exit_status = require("internal.build.exit_status")

Test.policy{ grants = { { path = "build.zig", letters = "r" }, { path = "internal/build/vendor_libs.zig", letters = "r" },
  { path = "internal/build/wasm.zig", letters = "r" }, { path = "internal/ci/fixtures/product_test.tl", letters = "r" } } }

--- The records are the build's: one line a target of vendor_libs.zig's `targets`, as
--- `targetRecord` formats it for the release configuration, in its order, then wasm.zig's, the one no launcher starts.
local function test_the_records_are_build_zigs_targets()
  local source = assert(Fs.read("internal/build/vendor_libs.zig")) .. assert(Fs.read("internal/build/wasm.zig"))
  local lines: mut {string} = {}
  for id, name, os, arch in source:gmatch(
      '%.id = (%d+),%s+%.name = "([^"]+)",%s+%.uname_os = "([^"]+)",%s+%.uname_arch = "([^"]+)"') do
    assert(artifact.launched(assert(math.tointeger(tonumber(id)))) == (os ~= "wasi"), name)
    lines[#lines + 1] = id .. "\t1\trelease\t" .. name .. "\t" .. os .. "\t" .. arch .. "\n"
  end
  assert(#lines == 4, "vendor_libs.zig's targets were not read: " .. tostring(#lines))
  assert(source:find("release_configuration", 1, true) ~= nil)
  assert(table.concat(lines) == SeededBoot.records, table.concat(lines))
end

--- The fixture that checks a whole product hashes the core of each record, so it declares each: a sandboxed one would
--- fail on another.
local function test_the_product_fixture_declares_every_core()
  local source = assert(Fs.read("internal/ci/fixtures/product_test.tl"))
  for line in SeededBoot.records:gmatch("[^\n]+") do
    local target = assert(line:match("\trelease\t([^\t]+)\t"))
    assert(source:find('"o/fixtures/product/cores/' .. target .. '/cosmic-core"', 1, true) ~= nil,
      "internal/ci/fixtures/product_test.tl does not declare the core of " .. target)
  end
end

--- A refused stage's status is the one internal/build/zig.tl's `seeded_status` ends a boot on (zig_test.tl), and
--- the boot's own status for a refused tree is internal.build.exit_status's `uncompiled`, which seeded_boot reads as 4.
local function test_a_refused_stage_has_the_status_zig_reads()
  assert(SeededBoot.refused == 3, tostring(SeededBoot.refused))
  assert(exit_status.uncompiled == 4)
  assert(SeededBoot.failed_status("--stage", 4) == SeededBoot.refused)
  assert(SeededBoot.failed_status("--stage", 1) == 1)
  assert(SeededBoot.failed_status("--assemble", 4) == 1, "only a stage refuses the tree")
  assert(SeededBoot.failed_status("--stage", nil) == 1, "a step a signal ended")
end

--- The patched trees installed are those build.zig's `vendored` step
--- installs, each `.{ "<name>", <tree> }` of its list.
local function test_the_vendored_trees_are_build_zigs()
  local source = assert(Fs.read("build.zig"))
  local from = assert(source:find('b.step("vendor"', 1, true))
  local to = assert(source:find("}) |pair|", from, true))
  local names: mut {string:boolean} = {}
  local count = 0
  for name in source:sub(from, to):gmatch('%.{ "([^"]+)",') do
    names[name] = true
    count = count + 1
  end
  assert(count == #SeededBoot.vendored, tostring(count) .. " in build.zig")
  for _, name in ipairs(SeededBoot.vendored) do
    assert(names[name] == true, name .. " is not installed by build.zig")
  end
end

--- The files of a commit and of the index are compared by mode, contents
--- and path, whichever listing names them and in whatever order, with the
--- core's Teal left out; a file whose contents or mode differ, one more
--- and one fewer are each a difference.
local function test_two_listings_of_one_tree_are_the_same()
  local tree = "100644 blob aaaa\tcore/a.c\n100755 blob bbbb\tvendor/x/run\n100644 blob cccc\tcore/m.tl\n"
  local index = "100755 bbbb 0\tvendor/x/run\n100644 aaaa 0\tcore/a.c\n100644 dddd 0\tcore/m.tl\n"
  assert(SeededBoot.listed(tree) == "100644 aaaa core/a.c\n100755 bbbb vendor/x/run", SeededBoot.listed(tree))
  assert(SeededBoot.listed(tree) == SeededBoot.listed(index))
  for _, other in ipairs({
      "100644 aaab 0\tcore/a.c\n100755 bbbb 0\tvendor/x/run\n",
      "100755 aaaa 0\tcore/a.c\n100755 bbbb 0\tvendor/x/run\n",
      "100644 aaaa 0\tcore/a.c\n",
      index .. "100644 eeee 0\tcore/b.h\n",
      "100644 aaaa 0\tcore/a.c\n100755 bbbb 0\tvendor/x/run\n100644 ffff 0\tvendor/y.tl\n",
  }) do
    assert(SeededBoot.listed(tree) ~= SeededBoot.listed(other), other)
  end
  assert(SeededBoot.listed("") == "")
end

--- Unasked, a boot may ask the network for the pinned release's commit;
--- `pin` asks it nothing. `0` is no seeded boot, and any other value is
--- refused.
local function test_each_mode_plans_what_it_asks_of_the_network()
  assert(not assert(SeededBoot.plan("")).offline)
  assert(assert(SeededBoot.plan("pin")).offline)
  local off, off_why = SeededBoot.plan("0")
  assert(off == nil and off_why == "", off_why)
  for _, other in ipairs({ "1", "yes", "newest", "PIN", "pin " }) do
    local refused, why = SeededBoot.plan(other)
    assert(refused == nil and why:find("COSMIC_BOOT_SEED is " .. other .. ":", 1, true) == 1, why)
  end
end

--- A train that changes any of what the core is built from runs the whole checked suite (internal/ci/train_suites.tl).
local function test_a_train_knows_what_the_core_is_built_from()
  for _, input in ipairs(SeededBoot.c_inputs) do
    -- A directory has no extension here.
    assert(TrainSuites.builds_core(if input:find("[/.]") ~= nil then input else input .. "/x.c" end), input)
  end
  assert(not TrainSuites.builds_core("core/x.tl") and not TrainSuites.builds_core("core/native/host.c") and not TrainSuites.builds_core("build.zig.md"))
end
