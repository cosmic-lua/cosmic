--- What a boot on a release's core (internal/build/seeded_boot.tl) says for
--- build.zig: the target records it hands the bridge and the patched
--- trees it installs, which build.zig writes where zig boots the tree.

local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Test = require("cosmic.test")
local SeededBoot = require("internal.build.seeded_boot")
local TrainSuites = require("ci.train_suites")
local exit_status = require("internal.build.exit_status")

Test.policy{ grants = { { path = "build.zig", letters = "r" }, { path = "internal/build/vendor_libs.zig", letters = "r" } } }

--- The records are the build's: one line a target of vendor_libs.zig's `targets`, as
--- `targetRecord` formats it for the release configuration, in its order.
local function test_the_records_are_build_zigs_targets()
  local source = assert(Fs.read("internal/build/vendor_libs.zig"))
  local lines: mut {string} = {}
  for id, name, os, arch in source:gmatch(
      '%.id = (%d+), %.name = "([^"]+)", %.uname_os = "([^"]+)", %.uname_arch = "([^"]+)"') do
    lines[#lines + 1] = id .. "\t1\trelease\t" .. name .. "\t" .. os .. "\t" .. arch .. "\n"
  end
  assert(#lines >= 3, "vendor_libs.zig's targets were not read: " .. tostring(#lines))
  assert(source:find("release_configuration", 1, true) ~= nil)
  assert(table.concat(lines) == SeededBoot.records, table.concat(lines))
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

--- Unasked, a boot tries the pinned release alone; `newest` tries the
--- newest one after it; `pin` keeps it to the pinned release, whose digest
--- the checkout names, and asks the network nothing. `0` is no seeded
--- boot, and any other value is refused.
local function test_each_mode_plans_its_releases()
  -- Unset tries no release but the pinned one: nothing but the newest
  -- release's own SHA256SUMS vouches for it (security estimate D025).
  local unset = assert(SeededBoot.plan(""))
  assert(not unset.newest and not unset.offline)
  local newest = assert(SeededBoot.plan("newest"))
  assert(newest.newest and not newest.offline)
  local pin = assert(SeededBoot.plan("pin"))
  assert(not pin.newest and pin.offline)
  local off, off_why = SeededBoot.plan("0")
  assert(off == nil and off_why == "", off_why)
  for _, other in ipairs({ "1", "yes", "NEWEST", "PIN", "pin " }) do
    local refused, why = SeededBoot.plan(other)
    assert(refused == nil and why:find("COSMIC_BOOT_SEED is " .. other .. ":", 1, true) == 1, why)
  end
end

--- A release kept in the cache under its digest's name is hashed again
--- before it runs, against a stale or poisoned cache: one whose bytes are
--- not that digest's is not taken, and is removed so that it is fetched
--- again, and so is a link there, even to the right bytes.
local function test_a_kept_release_is_hashed_before_it_runs(tmp: string)
  local good = "the release's bytes"
  local digest = Hash.hex_sha256(good)
  local path = tmp .. "/cosmic-" .. digest
  local kept, why = SeededBoot.cached(tmp, digest)
  assert(kept == nil and why == "it is not there", why)
  assert(Fs.write(path, good, 0x1ed))
  kept, why = SeededBoot.cached(tmp, digest)
  assert(kept == path and why == "", why)
  assert(Fs.write(path, "other bytes", 0x1ed))
  kept, why = SeededBoot.cached(tmp, digest)
  assert(kept == nil and why == "its bytes are not its digest's", why)
  assert(not assert(Fs.status(path)).exists, "a release with other bytes was kept")
  assert(Fs.write(tmp .. "/elsewhere", good, 0x1ed))
  assert(Fs.symlink(tmp .. "/elsewhere", path))
  kept, why = SeededBoot.cached(tmp, digest)
  assert(kept == nil and why == "a link stood there", why)
  local link, _ = Fs.readlink(path)
  assert(link == nil and not assert(Fs.status(path)).exists, "a link in the cache was kept")
end

--- A train that changes any of what the core is built from runs the whole checked suite (ci/train_suites.tl).
local function test_a_train_knows_what_the_core_is_built_from()
  for _, input in ipairs(SeededBoot.c_inputs) do
    -- A directory has no extension here.
    assert(TrainSuites.builds_core(if input:find("[/.]") ~= nil then input else input .. "/x.c" end), input)
  end
  assert(not TrainSuites.builds_core("core/x.tl") and not TrainSuites.builds_core("build.zig.md"))
end
