--- The patch applier ([`internal/build/patch.tl`]), run on trees built here.
local support = require("internal.build.test_support_fixture")
local Fs = require("cosmic.fs")
local Patch = require("internal.build.patch")
local sys = require("cosmic.sys")
local type Failure = require("cosmic.failure")
local Untyped = require("internal.build.untyped_fixture")

--- A checkout at `root` with one vendored tree, `lib`, holding `files`,
--- and the patch records `records` for it (none when nil).
local function checkout(root: string, files: {string: string}, records?: {string: string})
  assert(Fs.mkdirs(root .. "/vendor/lib/src"))
  assert(Fs.write(root .. "/vendor/lib/PIN", "url https://example.invalid/lib.tar\n"))
  for name, data in pairs(files) do
    assert(Fs.write(root .. "/vendor/lib/" .. name, data))
  end
  if records ~= nil then
    assert(Fs.mkdirs(root .. "/patch/lib"))
    for name, data in pairs(records) do
      assert(Fs.write(root .. "/patch/lib/" .. name, data))
    end
  end
end

local function record(file: string, find: string, replace: string): string
  return "file: " .. file .. "\nnote: a test\n--- find\n" .. find ..
    "\n--- replace\n" .. replace .. "\n--- end\n"
end

local function test_records_are_applied_to_a_copy(dir: string)
  checkout(dir .. "/root", { ["src/a.h"] = "#define X 1\n#define Y 2\n" },
    { ["01-x.txt"] = record("src/a.h", "#define X 1", "#define X 3") })
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert(assert(Fs.read(dir .. "/out/src/a.h")) == "#define X 3\n#define Y 2\n")
  assert(assert(Fs.read(dir .. "/root/vendor/lib/src/a.h")) == "#define X 1\n#define Y 2\n",
    "the vendored tree itself was edited")
end

local function test_no_patch_directory_leaves_the_copy_pristine(dir: string)
  checkout(dir .. "/root", { ["src/a.h"] = "same\n" })
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert(assert(Fs.read(dir .. "/out/src/a.h")) == "same\n")
  assert(assert(Fs.status(dir .. "/out/PIN")).exists)
end

--- A file its owner may run is 0755, patched or not, and any other 0644,
--- whatever the checkout's umask left; one its owner cannot write is still
--- written whole.
local function test_a_copy_keeps_who_may_run_a_file(dir: string)
  checkout(dir .. "/root", { ["run.sh"] = "echo old\n", ["plain.h"] = "x\n",
    ["fixed.h"] = "y\n" },
    { ["01-run.txt"] = record("run.sh", "echo old", "echo new") })
  assert(Fs.chmod(dir .. "/root/vendor/lib/run.sh", 0x1ed))
  assert(Fs.chmod(dir .. "/root/vendor/lib/plain.h", 0x180))
  assert(Fs.chmod(dir .. "/root/vendor/lib/fixed.h", 0x124))
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert((assert(Fs.stat(dir .. "/out/run.sh")).mode & 0x1ff) == 0x1ed)
  assert((assert(Fs.stat(dir .. "/out/plain.h")).mode & 0x1ff) == 0x1a4)
  assert((assert(Fs.stat(dir .. "/out/fixed.h")).mode & 0x1ff) == 0x1a4)
  assert(assert(Fs.read(dir .. "/out/fixed.h")) == "y\n")
  assert(assert(Fs.read(dir .. "/out/run.sh")) == "echo new\n")
end

--- A file that cannot be written fails the tree, naming the path.
local function test_an_unwritable_file_fails_the_tree(dir: string)
  checkout(dir .. "/root", { ["a.h"] = "x\n" })
  assert(Fs.mkdirs(dir .. "/out/a.h"))
  local ok, err = Patch.tree(dir .. "/root", "lib", dir .. "/out")
  assert(not ok and err:find(dir .. "/out/a.h", 1, true) ~= nil, err)
end

local function test_a_find_must_match_exactly_once(dir: string)
  checkout(dir .. "/none", { ["src/a.h"] = "abc\n" },
    { ["01-missing.txt"] = record("src/a.h", "xyz", "q") })
  local ok, err = Patch.tree(dir .. "/none", "lib", dir .. "/out-none")
  assert(not ok and err:find("01-missing.txt", 1, true) ~= nil and
      err:find("found 0 matches", 1, true) ~= nil, err)

  checkout(dir .. "/twice", { ["src/a.h"] = "abc\nabc\n" },
    { ["01-twice.txt"] = record("src/a.h", "abc", "q") })
  ok, err = Patch.tree(dir .. "/twice", "lib", dir .. "/out-twice")
  assert(not ok and err:find("01-twice.txt", 1, true) ~= nil and
      err:find("found 2 matches", 1, true) ~= nil, err)
end

--- Matches may overlap: "aa" occurs twice in "aaa", and is refused.
local function test_overlapping_matches_count_twice()
  local parsed = assert(Patch.parse(record("a", "aa", "b"), "r"))
  local out, err = Patch.apply("aaa", parsed, "r")
  assert(out == nil and err:find("found 2 matches", 1, true) ~= nil, err)
end

--- A record whose bytes hold a `---` line names a fence of its own.
local function test_a_fence_header_lets_a_record_hold_the_default_fence(dir: string)
  local body = "--- find\nold\n"
  checkout(dir .. "/root", { ["doc.txt"] = body },
    { ["01-fence.txt"] = "fence: +++\nfile: doc.txt\nnote: a test\n+++ find\n" ..
        "--- find\nold\n+++ replace\n--- find\nnew\n+++ end\n" })
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert(assert(Fs.read(dir .. "/out/doc.txt")) == "--- find\nnew\n")
end

--- An empty replace block deletes the find's bytes.
local function test_an_empty_replace_deletes()
  local parsed = assert(Patch.parse(
    "file: a\nnote: n\n--- find\ncut\n--- replace\n--- end\n", "r"))
  assert(parsed.replace == "")
  assert(Patch.apply("keep cut keep", parsed, "r") == "keep  keep")
end

local function test_a_malformed_record_is_refused_by_name()
  local record Case
    text: string
    refusal: string
  end
  local cases: {Case} = {
    { text = "note: n\n--- find\na\n--- replace\nb\n--- end\n", refusal = "expected a 'file: ' line" },
    { text = "file: a\n--- find\na\n--- replace\nb\n--- end\n", refusal = "expected a 'note: ' line" },
    { text = "file: a\nnote: \n--- find\na\n--- replace\nb\n--- end\n", refusal = "the note says nothing" },
    { text = "file: a\nnote: n\na\n--- replace\nb\n--- end\n", refusal = "no '--- find' line" },
    { text = "file: a\nnote: n\n--- find\na\nb\n--- end\n", refusal = "no '--- replace' line" },
    { text = "file: a\nnote: n\n--- find\na\n--- replace\nb\n", refusal = "no '--- end' line" },
    { text = "file: a\nnote: n\n--- find\n--- replace\nb\n--- end\n", refusal = "the find block is empty" },
    { text = record("a", "a", "b") .. "--- find\nc\n--- replace\nd\n--- end\n", refusal = "text after the '--- end' line" },
    { text = record("a", "a", "b") .. "\n", refusal = "text after the '--- end' line" },
  }
  for _, case in ipairs(cases) do
    local parsed, err = Patch.parse(case.text, "bad.txt")
    assert(parsed == nil and err:find("bad.txt", 1, true) ~= nil and
        err:find(case.refusal, 1, true) ~= nil, case.refusal .. ": " .. err)
  end
end

--- Records apply in their names' order, each to what the one before
--- left, and a file in the patch directory not ending in .txt is none.
local function test_records_apply_in_name_order_and_only_txt_counts(dir: string)
  checkout(dir .. "/root", { ["a.h"] = "one\n" }, {
    ["02-second.txt"] = record("a.h", "two", "three"),
    ["01-first.txt"] = record("a.h", "one", "two"),
    ["03-ignored.orig"] = record("a.h", "three", "four"),
  })
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert(assert(Fs.read(dir .. "/out/a.h")) == "three\n", assert(Fs.read(dir .. "/out/a.h")))
end

--- The directory a tree is prepared into is named by its contents: the
--- patched tree as written. Unchanged, it is found again as it stands;
--- any byte of it changed, it is another directory.
local function test_a_prepared_tree_is_named_by_its_contents(dir: string)
  local root = dir .. "/root"
  checkout(root, { ["a.h"] = "one\n" }, { ["01.txt"] = record("a.h", "one", "two") })
  local cache = dir .. "/cache"
  local first = assert(Patch.prepare(root, "lib", cache))
  assert(assert(Fs.read(first .. "/a.h")) == "two\n")
  -- A tree found again is not written again.
  assert(Fs.write(first .. "/marker", "kept"))
  assert(Patch.prepare(root, "lib", cache) == first)
  assert(assert(Fs.read(first .. "/marker")) == "kept")

  assert(Fs.write(root .. "/vendor/lib/a.h", "one\n\n"))
  local vendored = assert(Patch.prepare(root, "lib", cache))
  assert(vendored ~= first and assert(Fs.read(vendored .. "/a.h")) == "two\n\n")
  assert(Fs.write(root .. "/patch/lib/01.txt", record("a.h", "one", "three")))
  local recorded = assert(Patch.prepare(root, "lib", cache))
  assert(recorded ~= vendored and assert(Fs.read(recorded .. "/a.h")) == "three\n\n")
  local mode = assert(sys.stat(root .. "/vendor/lib/a.h")).mode & 0x1ff
  assert(sys.chmod(root .. "/vendor/lib/a.h", mode ~ 0x40))
  local moded = assert(Patch.prepare(root, "lib", cache))
  assert(moded ~= recorded, "a file may be run and its tree kept its name")
  -- A checkout made under umask 002 or 077 is the same tree.
  for _, checked_out in ipairs({ 0x1b4, 0x180, 0x1a4 }) do
    assert(sys.chmod(root .. "/vendor/lib/a.h", checked_out))
    assert(Patch.prepare(root, "lib", cache) == recorded, ("%o"):format(checked_out))
  end

  -- Another checkout of the same tree names the same directory.
  local other = dir .. "/other"
  checkout(other, { ["a.h"] = "one\n\n" }, { ["01.txt"] = record("a.h", "one", "three") })
  assert(Patch.prepare(other, "lib", cache) == recorded)
end

--- A tree is named by what is written, not by what writes it: records
--- that write the same bytes -- a note reworded, a record renamed, or
--- split in two -- name the same directory, so zig, keyed by a source's
--- path, compiles none of it again; the applier's own source is in no
--- key for the same reason.
local function test_records_writing_the_same_bytes_name_the_same_tree(dir: string)
  local root = dir .. "/root"
  checkout(root, { ["a.h"] = "one\n" }, { ["01.txt"] = record("a.h", "one", "three") })
  local cache = dir .. "/cache"
  local first = assert(Patch.prepare(root, "lib", cache))
  assert(Fs.write(root .. "/patch/lib/01.txt",
    "file: a.h\nnote: reworded\n--- find\none\n--- replace\nthree\n--- end\n"))
  assert(Patch.prepare(root, "lib", cache) == first, "a reworded note named another tree")
  assert(Fs.write(root .. "/patch/lib/01.txt", record("a.h", "one", "two")))
  assert(Fs.write(root .. "/patch/lib/02.txt", record("a.h", "two", "three")))
  assert(Patch.prepare(root, "lib", cache) == first, "records split in two named another tree")
  local names = table.concat(assert(Fs.list(cache)), " ")
  assert(names == ".scratch-gate " .. Fs.basename(first) .. " " .. Fs.basename(first) .. ".used",
    "a tree of the same bytes was written again: " .. names)
end

--- A prepared tree's use is dated in a sibling `<tree>.used`, before the tree is looked for, each time it is named --
--- found as well as written -- so internal/build/retire.tl keeps the trees builds still name.
local function test_a_prepared_tree_is_dated_each_time_it_is_named(dir: string)
  local root = dir .. "/root"
  checkout(root, { ["a.h"] = "one\n" })
  local cache = dir .. "/cache"
  local tree = assert(Patch.prepare(root, "lib", cache))
  local stamp = tree .. ".used"
  assert(assert(sys.lstat(stamp)).kind == "file", "a written tree was not dated")
  local long_ago = assert(sys.lstat(stamp)).mtime - 60 * 24 * 3600
  assert(sys.utimensat(stamp, nil, nil, long_ago, 0))
  assert(Patch.prepare(root, "lib", cache) == tree)
  local dated = assert(sys.lstat(stamp)).mtime
  assert(dated > long_ago + 59 * 24 * 3600, "a found tree was not dated again: " .. tostring(dated))
end

--- A tree whose record fails leaves nothing at its name.
local function test_a_failed_tree_leaves_nothing_behind(dir: string)
  local root = dir .. "/root"
  checkout(root, { ["a.h"] = "one\n" }, { ["01.txt"] = record("a.h", "absent", "x") })
  local cache = dir .. "/cache"
  local made, err = Patch.prepare(root, "lib", cache)
  assert(made == nil and err:find("found 0 matches", 1, true) ~= nil, err)
  local left, _ = Fs.list(cache)
  assert(left == nil or #left == 0, "a failed tree left something in the cache")
end

--- A zig library at `dir/lib` holding `files`, and a checkout at
--- `dir/root` with the records `records` under patch/zig-lib/.
local function zig_lib(dir: string, files: {string: string}, records: {string: string})
  for name, data in pairs(files) do
    assert(Fs.mkdirs(Fs.dirname(dir .. "/lib/" .. name)))
    assert(Fs.write(dir .. "/lib/" .. name, data))
  end
  assert(Fs.mkdirs(dir .. "/root/patch/zig-lib"))
  for name, data in pairs(records) do
    assert(Fs.write(dir .. "/root/patch/zig-lib/" .. name, data))
  end
end

--- zig's library is copied whole, its records applied in name order to
--- the copy, each file keeping its mode, and the release's own library
--- left as it was.
local function test_zig_lib_applies_records_to_a_copy(dir: string)
  zig_lib(dir, { ["std/Cache.zig"] = "a b\n", ["std/other.zig"] = "same\n" }, {
    ["02-second.txt"] = record("std/Cache.zig", "x b", "x y"),
    ["01-first.txt"] = record("std/Cache.zig", "a b", "x b"),
    ["README"] = "not a record",
  })
  assert(Fs.chmod(dir .. "/lib/std/Cache.zig", 0x124))
  local out = dir .. "/cache/lib-key"
  assert(Fs.mkdirs(dir .. "/cache"))
  assert(Patch.zig_lib(dir .. "/root", dir .. "/lib", out))
  assert(assert(Fs.read(out .. "/std/Cache.zig")) == "x y\n")
  assert(assert(Fs.read(out .. "/std/other.zig")) == "same\n")
  local st = assert(sys.stat(out .. "/std/Cache.zig"))
  assert((st.mode & 0x1ff) == 0x124, string.format("mode %o", st.mode & 0x1ff))
  assert(assert(Fs.read(dir .. "/lib/std/Cache.zig")) == "a b\n", "the release's own library was edited")
end

--- A record that does not apply fails by name, and leaves nothing at the
--- library's name for a later build to take as whole.
local function test_zig_lib_that_fails_leaves_nothing(dir: string)
  zig_lib(dir, { ["std/Cache.zig"] = "a b\n" }, {
    ["01-absent.txt"] = record("std/Cache.zig", "absent", "x"),
  })
  local out = dir .. "/cache/lib-key"
  assert(Fs.mkdirs(dir .. "/cache"))
  local written, err = Patch.zig_lib(dir .. "/root", dir .. "/lib", out)
  assert(not written and err:find("patch/zig-lib/01-absent.txt: found 0 matches", 1, true) ~= nil, err)
  assert(not assert(Fs.status(out)).exists, "a failed library was left at its name")
  local left = assert(Fs.list(dir .. "/cache"))
  for _, name in ipairs(left) do
    assert(name:match("^%.scratch%.") == nil, "a failed library left its scratch: " .. name)
  end
  assert(Fs.write(dir .. "/root/patch/zig-lib/01-absent.txt", record("std/Gone.zig", "a", "b")))
  local gone, gone_err = Patch.zig_lib(dir .. "/root", dir .. "/lib", out)
  assert(not gone and gone_err:find("no file std/Gone.zig to patch", 1, true) ~= nil, gone_err)
end

--- A library another build put at the name first is kept as it is: the
--- same records wrote it.
local function test_zig_lib_keeps_one_already_there(dir: string)
  zig_lib(dir, { ["std/Cache.zig"] = "a b\n" }, {
    ["01-first.txt"] = record("std/Cache.zig", "a b", "x b"),
  })
  local out = dir .. "/cache/lib-key"
  assert(Fs.mkdirs(out .. "/std"))
  assert(Fs.write(out .. "/std/Cache.zig", "theirs\n"))
  assert(Patch.zig_lib(dir .. "/root", dir .. "/lib", out))
  assert(assert(Fs.read(out .. "/std/Cache.zig")) == "theirs\n")
end

--- Every vendored tree with a PIN, in name order.
local function test_names_are_the_pinned_trees(dir: string)
  assert(Fs.mkdirs(dir .. "/vendor/b"))
  assert(Fs.write(dir .. "/vendor/b/PIN", "x"))
  assert(Fs.mkdirs(dir .. "/vendor/a"))
  assert(Fs.write(dir .. "/vendor/a/PIN", "x"))
  assert(Fs.mkdirs(dir .. "/vendor/unpinned"))
  local names = assert(Patch.names(dir))
  assert(#names == 2 and names[1] == "a" and names[2] == "b")
end

--- A link is not upstream source: neither it nor what it names is
--- copied, and a loop of them stops nothing. An empty directory is
--- copied.
local function test_links_are_left_out_and_empty_directories_kept(dir: string)
  checkout(dir .. "/root", { ["a.h"] = "x\n" })
  assert(Fs.write(dir .. "/outside", "not the tree's"))
  assert(sys.symlink(dir .. "/outside", dir .. "/root/vendor/lib/linked.h"))
  assert(sys.symlink(".", dir .. "/root/vendor/lib/loop"))
  assert(Fs.mkdirs(dir .. "/root/vendor/lib/empty"))
  assert(Patch.tree(dir .. "/root", "lib", dir .. "/out"))
  assert(not assert(Fs.status(dir .. "/out/linked.h")).exists)
  assert(not assert(Fs.status(dir .. "/out/loop")).exists)
  assert(assert(Fs.stat(dir .. "/out/empty")).kind == "dir")
  assert(assert(Fs.read(dir .. "/out/a.h")) == "x\n")
end

--- Fault injection checks the publication boundary on every platform;
--- the native cases below separately exercise Darwin's actual syscall.
local function darwin_flush_case(tmp: string, empty: boolean, fail: boolean)
  local root, cache = tmp .. "/source", tmp .. "/cache"
  if empty then
    assert(Fs.mkdirs(root .. "/vendor/lib/empty"))
  else
    checkout(root, { ["src/a.h"] = "payload\n" })
  end
  local real_uname, real_flush = sys.uname, sys.full_fsync
  local real_sync, real_rename = sys.fsync, Fs.rename
  local raw, fs = sys as mut {string:any}, Fs as mut {string:any} -- checked: cast_refused*2
  local syncs = 0
  local flushes = 0
  local owner = -1
  local renamed = false
  Untyped.put(raw, "uname", function(): sys.Uname
    return { ...assert(real_uname()), sysname = "Darwin" }
  end)
  Untyped.put(raw, "fsync", function(fd: integer): (true) | (false, string, integer)
    assert(flushes == 0 or renamed == true, "payload fsync followed the device flush")
    syncs = syncs + 1
    return real_sync(fd)
  end)
  Untyped.put(raw, "full_fsync", function(fd: integer): (true) | (false, string, integer)
    flushes, owner = flushes + 1, fd
    assert(syncs > 0 and renamed ~= true, "full flush preceded payload sync or followed rename")
    local st = assert(sys.fstat(fd))
    assert(st.kind == "file", "full flush used a directory descriptor")
    local found = false
    for _, name in ipairs((assert(Fs.list(cache)))) do
      if name:match("^%.scratch%.") then
        local held = assert(Fs.stat(cache .. "/" .. name .. "/owner"))
        local payload = assert(Fs.stat(cache .. "/" .. name .. "/payload"))
        assert(st.dev == payload.dev, "owner is not on the payload filesystem")
        if st.ino == held.ino and st.dev == held.dev then found = true end
      end
    end
    assert(found, "full flush did not use the held scratch owner")
    if fail then return false, "injected full flush failure", sys.EBADF end
    return true
  end)
  Untyped.put(fs, "rename", function(from: string, to: string): (true) | (nil, Failure)
    assert(flushes == 1 and not fail, "payload published without a successful full flush")
    renamed = true
    return real_rename(from, to)
  end)
  local ok, problem = pcall(function(): boolean
    local path, trouble = Patch.prepare(root, "lib", cache)
    assert(flushes == 1, "device flush missing or repeated")
    assert(sys.fstat(owner) == nil, "scratch owner descriptor leaked")
    if fail then
      assert(path == nil and trouble:find("injected full flush failure", 1, true) ~= nil, trouble)
      assert(renamed ~= true, "failed device flush published a tree")
      assert(table.concat(assert(Fs.list(cache)), ",") == ".scratch-gate",
        "failed device flush left a payload or scratch owner")
    else
      assert(path ~= nil and renamed, trouble)
      local before = syncs
      assert(Patch.prepare(root, "lib", cache) == path)
      assert(flushes == 1 and syncs == before, "warm hit flushed again")
    end
    return true
  end)
  Untyped.put(raw, "uname", real_uname)
  Untyped.put(raw, "full_fsync", real_flush)
  Untyped.put(raw, "fsync", real_sync)
  Untyped.put(fs, "rename", real_rename)
  assert(ok, problem)
end

local function test_darwin_flushes_after_payload_sync_before_publication(tmp: string)
  darwin_flush_case(tmp, false, false)
end

local function test_darwin_flushes_an_empty_payload_through_its_owner(tmp: string)
  darwin_flush_case(tmp, true, false)
end

local function test_darwin_flush_failure_prevents_publication_and_cleans_scratch(tmp: string)
  darwin_flush_case(tmp, false, true)
end

local function test_darwin_empty_payload_flush_failure_prevents_publication(tmp: string)
  darwin_flush_case(tmp, true, true)
end

--- These use the real full_fsync on Darwin, including a payload with
--- no regular file from which a flush descriptor could otherwise come.
local function test_native_preparation_flushes_empty_and_nonempty_payloads(tmp: string)
  checkout(tmp .. "/source", { ["src/a.h"] = "native\n" })
  local tree = assert(Patch.prepare(tmp .. "/source", "lib", tmp .. "/cache"))
  assert(assert(Fs.read(tree .. "/src/a.h")) == "native\n")
  assert(Fs.mkdirs(tmp .. "/empty/vendor/lib"))
  local empty = assert(Patch.prepare(tmp .. "/empty", "lib", tmp .. "/empty-cache"))
  assert(#assert(Fs.list(empty)) == 0)
end

local function test_direct_tree_does_not_request_a_device_flush(tmp: string)
  checkout(tmp .. "/source", { ["src/a.h"] = "direct\n" })
  local real = sys.full_fsync
  local raw = sys as mut {string:any} -- checked: cast_refused
  Untyped.put(raw, "full_fsync", function(): boolean
    error("direct tree requested a device flush")
  end)
  local ok, result, trouble = pcall(Patch.tree, tmp .. "/source", "lib", tmp .. "/direct")
  Untyped.put(raw, "full_fsync", real)
  assert(ok and result, trouble or tostring(result))
end

--- A raise while a tree is placed must leave no scratch directory and no descriptor: the scratch owner is held open
--- for the whole call.
local function test_prepare_cleans_its_scratch_when_a_step_raises(dir: string)
  checkout(dir .. "/root", { ["src/a.h"] = "x\n" })
  assert(Patch.prepare(dir .. "/root", "lib", dir .. "/warm"))
  local cache = dir .. "/cache"
  assert(Fs.mkdirs(cache))
  local before = support.descriptors()
  local real_rename = Fs.rename
  Fs.rename = function(_from: string, _to: string): (true) | (nil, Failure) -- checked: field_fixed
    error("the rename raised")
  end
  local ok, trouble = pcall(Patch.prepare, dir .. "/root", "lib", cache)
  Fs.rename = real_rename -- checked: field_fixed
  assert(not ok and tostring(trouble):find("the rename raised", 1, true) ~= nil, tostring(trouble))
  -- The tree's stamp was dated before the tree was looked for; it is no scratch.
  local left = table.concat(assert(Fs.list(cache)), ",")
  assert(left:match("^%.scratch%-gate,lib%-%x+%.used$") ~= nil, "a scratch directory was left behind: " .. left)
  assert(support.descriptors() == before, "a descriptor of the scratch stayed open")
end

local function test_zig_lib_cleans_its_scratch_when_a_step_raises(dir: string)
  checkout(dir .. "/root", { ["src/a.h"] = "x\n" })
  assert(Fs.mkdirs(dir .. "/root/patch/zig-lib"))
  assert(Fs.mkdirs(dir .. "/lib/x"))
  assert(Fs.write(dir .. "/lib/x/f", "y"))
  local cache = dir .. "/cache"
  assert(Fs.mkdirs(cache))
  local before = support.descriptors()
  local real_rename = Fs.rename
  Fs.rename = function(_from: string, _to: string): (true) | (nil, Failure) -- checked: field_fixed
    error("the rename raised")
  end
  local ok, trouble = pcall(Patch.zig_lib, dir .. "/root", dir .. "/lib", cache .. "/out")
  Fs.rename = real_rename -- checked: field_fixed
  assert(not ok and tostring(trouble):find("the rename raised", 1, true) ~= nil, tostring(trouble))
  assert(table.concat(assert(Fs.list(cache)), ",") == ".scratch-gate", "a scratch directory was left behind")
  assert(support.descriptors() == before, "a descriptor of the scratch stayed open")
end
