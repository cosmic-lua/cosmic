local Fixture = require("ci.fixture")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local LauncherSetup = require("ci.launcher_setup")
local ProductSetup = require("ci.product_setup")
local RuntimeSetup = require("ci.runtime_setup")
local Test = require("cosmic.test")

-- The setup resolves outputs through the running driver before boot.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function test_product_setup_rejects_missing_boot_outputs(tmp: string)
  assert(Fs.mkdirs(tmp .. "/root/internal/build"))
  assert(Fs.write(tmp .. "/root/internal/build/paths.tl", "local Fs = require(\"cosmic.fs\")\nlocal record Paths end\nfunction Paths.main(argv: {string}): integer\n  assert(Descriptor.put(Descriptor.stdout, assert(argv[1]) .. \"/o\\n\"))\n  return 0\nend\nreturn Paths\n"))
  Test.raises(function()
    ProductSetup.build(tmp .. "/root", tmp .. "/product", tmp .. "/work")
  end, "/o/bin/cosmic")
  assert(assert(Fs.status(tmp .. "/product")).exists == false, "failed setup created a product")
end

local function test_launcher_setup_rejects_missing_targets(tmp: string)
  assert(Fs.mkdirs(tmp .. "/root/internal/build"))
  assert(Fs.write(tmp .. "/root/internal/build/paths.tl", "local Fs = require(\"cosmic.fs\")\nlocal record Paths end\nfunction Paths.main(argv: {string}): integer\n  assert(Descriptor.put(Descriptor.stdout, assert(argv[1]) .. \"/o\\n\"))\n  return 0\nend\nreturn Paths\n"))
  Test.raises(function()
    LauncherSetup.build(tmp .. "/root", tmp .. "/launcher", "target",
      tmp .. "/work")
  end, "/o/targets.tsv")
  assert(assert(Fs.status(tmp .. "/launcher")).exists == false, "failed setup created a launcher")
end

local function test_runtime_setup_rejects_missing_writer(tmp: string)
  assert(Fs.mkdirs(tmp .. "/prebuilt"))
  assert(Fs.write(tmp .. "/database", "database"))
  Test.raises(function()
    RuntimeSetup.build(tmp .. "/root", tmp .. "/prebuilt",
      tmp .. "/missing-writer", tmp .. "/database", tmp .. "/runtime",
      tmp .. "/work")
  end, "missing-writer")
  assert(assert(Fs.status(tmp .. "/runtime")).exists == false, "failed setup created a runtime")
end

--- The product fixture runs once, before the portable suite and the
--- regressions; after them the driver checks every file of the product
--- against the hashes its setup recorded, and each program's mode, as a
--- second run of the fixture would.
local function test_a_product_file_changed_after_setup_is_named(tmp: string)
  local product = tmp .. "/product"
  assert(Fs.mkdirs(product .. "/apps"))
  assert(Fs.write(product .. "/cosmic", "cosmic", 0x1ed))
  assert(Fs.write(product .. "/apps/hello", "hello", 0x1ed))
  local recorded = Hash.hex_sha256("cosmic") .. "  cosmic\n" ..
    Hash.hex_sha256("hello") .. "  apps/hello\n"
  assert(Fs.write(product .. "/hashes.sha256", recorded))
  assert(ProductSetup.changed(product, recorded) == nil, "an unchanged product changed")
  assert(Fs.chmod(product .. "/cosmic", 0x1a4))
  local changed = ProductSetup.changed(product, recorded)
  assert(changed == "cosmic", "no longer executable: " .. tostring(changed))
  assert(Fs.chmod(product .. "/cosmic", 0x1ed))
  assert(Fs.write(product .. "/apps/hello", "changed", 0x1ed))
  changed = ProductSetup.changed(product, recorded)
  assert(changed == "apps/hello", "changed: " .. tostring(changed))
  assert(Fs.remove(product .. "/apps/hello"))
  changed = ProductSetup.changed(product, recorded)
  assert(changed == "apps/hello", "removed: " .. tostring(changed))
  assert(Fs.write(product .. "/hashes.sha256", "0  cosmic\n"))
  changed = ProductSetup.changed(product, recorded)
  assert(changed == "hashes.sha256", "record: " .. tostring(changed))
end

--- A sandboxed fixture reads what the runtime setup packs for it as one
--- file whose bytes key its verdict (runtime_setup.tl's `pack`): the
--- closure of the module it names (a `pcall(require, "<name>")` is followed as a `require` is), followed through the tree's modules
--- but not the runtime's own, and the same files packed twice make the
--- same bytes, which unpack to what they were.
local function test_the_runtime_setup_packs_a_closure_the_same_each_time(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/test/portable"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/cosmic"))
  assert(Fs.write(root .. "/test/portable/tool.tl",
    'local Fs = require("cosmic.fs")\nlocal fixture = require("test.portable")\n' ..
      'local a = require( "internal.build.a" )\nlocal gone = require("internal.build.gone")\n' ..
      'local found = pcall(require, "internal.build.c")\n'))
  assert(Fs.write(root .. "/test/portable/init.tl", 'local a = require("internal.build.a")\n'))
  assert(Fs.write(root .. "/internal/build/a.tl", 'local b = require("internal.build.b")\n', 0x1ed))
  assert(Fs.write(root .. "/internal/build/b.tl", "return {}\n"))
  assert(Fs.write(root .. "/internal/build/c.tl", "return {}\n"))
  assert(Fs.write(root .. "/cosmic/fs.tl", "return {}\n"))
  local closure = RuntimeSetup.closure(root, "test/portable/tool.tl")
  assert(table.concat(closure, " ") ==
      "internal/build/a.tl internal/build/b.tl internal/build/c.tl test/portable/init.tl test/portable/tool.tl",
    table.concat(closure, " "))
  -- The files' times move between the two packs, as a checkout's do
  -- from one run to the next: the tars must not.
  for _, relative in ipairs(closure) do
    assert(Fs.set_mtime(root .. "/" .. relative, 1000000000))
  end
  RuntimeSetup.pack(root, closure, tmp .. "/one.tar")
  for _, relative in ipairs(closure) do
    assert(Fs.set_mtime(root .. "/" .. relative, 2000000000))
  end
  RuntimeSetup.pack(root, closure, tmp .. "/two.tar")
  local one = assert(Fs.read(tmp .. "/one.tar"))
  assert(one == assert(Fs.read(tmp .. "/two.tar")), "the same files packed differently")
  local out = Fixture.unpack(tmp .. "/one.tar", tmp .. "/out")
  for _, relative in ipairs(closure) do
    assert(assert(Fs.read(out .. "/" .. relative)) == assert(Fs.read(root .. "/" .. relative)), relative)
  end
  assert((assert(Fs.stat(out .. "/internal/build/a.tl")).mode & 0x1ff) == 0x1ed, "a mode was not kept")
end

--- A file the closure is told another stands for is listed and not read, so
--- what it requires is not followed, and the tar holds the other's bytes under
--- its name.
local function test_the_runtime_setup_packs_a_stand_in_for_a_row_of_the_runtime(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/test/portable"))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/stand"))
  assert(Fs.write(root .. "/test/portable/probe.tl", 'local a = require("internal.build.artifact")\n'))
  assert(Fs.write(root .. "/internal/build/artifact.tl", 'local b = require("internal.build.b")\n'))
  assert(Fs.write(root .. "/internal/build/b.tl", "return {}\n"))
  assert(Fs.write(root .. "/stand/row.tl", "return {}\n"))
  local stood_for = { ["internal/build/artifact.tl"] = "stand/row.tl" }
  local closure = RuntimeSetup.closure(root, "test/portable/probe.tl", stood_for)
  assert(table.concat(closure, " ") == "internal/build/artifact.tl test/portable/probe.tl", table.concat(closure, " "))
  RuntimeSetup.pack(root, closure, tmp .. "/stand.tar", stood_for)
  local out = Fixture.unpack(tmp .. "/stand.tar", tmp .. "/out")
  assert(assert(Fs.read(out .. "/internal/build/artifact.tl")) == "return {}\n")
  local missing, _ = Fs.stat(out .. "/internal/build/b.tl")
  assert(missing == nil, "a module the stand-in replaced was packed")
end
