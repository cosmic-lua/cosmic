--- The halves of a boot ([`internal.build.boot`]): `--stage` does the Teal work
--- without reading a raw core, and `--assemble` writes the tool from the
--- cores and the carried database `--stage` left. `bin/zig build boot`
--- runs them as two steps, the second after every core is linked, so the
--- assembly has to refuse what it cannot build whole and leave the
--- previous tool where it was.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local artifact = require("internal.build.artifact")
local boot = require("internal.build.boot")
local build_paths = require("internal.build.paths")
local exit_status = require("internal.build.exit_status")
local importer = require("internal.build.importer")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "lang/prelude.d.tl", letters = "r" }, { path = "lang/stdlib.d.tl", letters = "r" } } }

local records <const> = table.concat({
  "1\t1\trelease\tx86\tLinux\tx86_64",
  "2\t1\trelease\tarm\tLinux\taarch64",
  "3\t1\trelease\tmac\tDarwin\tarm64",
}, "\n") .. "\n"

local cores <const>: {string:string} = {
  x86 = "ELF-x86\0CosmicM1-in-core",
  arm = "ELF-arm-contents",
  mac = "MACHO-signed-core-contents",
}

local carried <const> = "SQLite format 3\0carried database bytes"

--- What a stage's stamp says of `database` ([`internal.build.boot`]), staged for
--- `for_records`: seven files, an elapsed time of 1234 ms.
local function stamp_of(database: string, for_records: string): string
  return table.concat({
    "carried=" .. Hash.hex_sha256(database),
    "records=" .. Hash.hex_sha256(for_records),
    "files=7", "parsed=5", "parses_shared=3", "compiled=2", "modules_shared=1",
    "elapsed_ms=1234", "",
  }, "\n")
end

--- A build directory under `tmp` holding every raw core but those in
--- `without`, the carried database unless `no_database`, and a tool a
--- failed assembly must leave alone. Returns the directory and the
--- records file.
local function directory(tmp: string, without?: {string}, no_database?: boolean): string, string
  local layout = build_paths.under(tmp .. "/build")
  for name, image in pairs(cores) do
    local omitted = false
    for _, left in ipairs(without or {}) do
      if left == name then omitted = true end
    end
    if not omitted then
      assert(Fs.mkdirs(layout.cores .. "/" .. name))
      assert(Fs.write(build_paths.core(layout, name), image))
      assert(Fs.write(build_paths.stub(layout, name), "STUB-" .. name))
    end
  end
  assert(Fs.mkdirs(layout.bin))
  assert(Fs.write(layout.tool, "previous tool", 0x1ed))
  if no_database ~= true then
    assert(Fs.write(layout.carried, carried))
    assert(Fs.write(layout.carried .. ".stamp", stamp_of(carried, records)))
  end
  assert(Fs.write(tmp .. "/targets.tsv", records))
  return layout.directory, tmp .. "/targets.tsv"
end

local function run(mode: string, records_path: string, build_directory: string,
                   extra?: {string}): integer
  local argv: mut {string} = { "--boot", "/nonexistent-tree",
    "/nonexistent-tl", mode, "x86", records_path, build_directory }
  for _, argument in ipairs(extra or {}) do
    argv[#argv + 1] = argument
  end
  return boot("/nonexistent-tree", argv)
end

--- The status `work` returns and what it writes to [`Fs.stderr`], kept beside `build_directory`.
local function capturing(build_directory: string, work: function(): integer): integer, string
  local path = build_directory .. ".stderr"
  local out = assert(Fs.open_write(path))
  local real = Fs.stderr
  Fs.stderr = out -- checked: field_fixed
  local ok, code = pcall(work)
  Fs.stderr = real -- checked: field_fixed
  assert(out:close())
  assert(ok, tostring(code))
  return code as integer, (assert(Fs.read(path))) -- checked: cast_refused
end

--- `run`'s status and the summary and complaints a boot writes to [`Fs.stderr`].
local function run_capturing(mode: string, records_path: string,
                             build_directory: string, extra?: {string}): integer, string
  return capturing(build_directory, function(): integer
    return run(mode, records_path, build_directory, extra)
  end)
end

local function tool_of(build_directory: string): string
  return (assert(Fs.read(build_paths.under(build_directory).tool)))
end

--- The assembly is the artifact's prefix over the three cores with the
--- carried database after it, exactly what a whole boot publishes.
local function test_assemble_writes_the_prefix_and_the_carried_database(tmp: string)
  local build_directory, records_path = directory(tmp)
  assert(run("--assemble", records_path, build_directory) == 0)
  -- A whole boot stores each release core compressed beside its stub.
  local stubs: {string:string} = { x86 = "STUB-x86", arm = "STUB-arm", mac = "STUB-mac" }
  local packing: artifact.Packing = { stubs = stubs,
    compress = function(core: string): string?, string
      local framed, why = Compress.encode("zstd", core, { level = artifact.zstd_level() })
      if framed == nil then return nil, tostring(why) end
      return framed, ""
    end }
  local prefix = assert(artifact.prefix(records, cores, nil, packing))
  assert(tool_of(build_directory) == assert(artifact.program(prefix, carried)))
end

local function test_assemble_refuses_a_missing_core_and_keeps_the_previous_tool(tmp: string)
  local build_directory, records_path = directory(tmp, { "mac" })
  assert(run("--assemble", records_path, build_directory) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

local function test_assemble_without_the_carried_database_keeps_the_previous_tool(tmp: string)
  local build_directory, records_path = directory(tmp, nil, true)
  assert(run("--assemble", records_path, build_directory) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

local function test_assemble_refuses_a_host_the_records_do_not_name(tmp: string)
  local build_directory, records_path = directory(tmp)
  local argv: {string} = { "--boot", "/nonexistent-tree",
    "/nonexistent-tl", "--assemble", "riscv", records_path, build_directory }
  assert(boot("/nonexistent-tree", argv) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

--- An assembly given a checked core writes that core's tool, over the
--- database the release core's stage left, to the directory it is given,
--- and leaves the release tool alone.
local function test_assemble_writes_the_checked_tool_over_the_stages_database(tmp: string)
  local build_directory, records_path = directory(tmp)
  local checked_records = records .. "1\t2\tsanitized\tsanitized-x86\tLinux\tx86_64\n"
  assert(Fs.write(tmp .. "/checked.tsv", checked_records))
  assert(Fs.write(tmp .. "/checked-core", "ELF-checked"))
  local out = tmp .. "/checked"
  local core, core_records = tmp .. "/checked-core", tmp .. "/checked.tsv"
  local slots: {string} = { core, core_records, out }
  assert(run("--stage", records_path, build_directory, slots) == 1, "a stage took a checked core")
  assert(run("--assemble", records_path, build_directory, { core, core_records }) == 1, "no output directory")
  assert(run("--assemble", records_path, build_directory, slots) == 0)
  assert(tool_of(build_directory) == "previous tool")
  local tool = tool_of(out)
  assert(tool:find(carried, 1, true) ~= nil and tool:find("ELF-checked", 1, true) ~= nil, "not the checked tool")
end

--- A command line of neither half runs nothing.
local function test_a_boot_names_its_half(tmp: string)
  local build_directory, records_path = directory(tmp)
  local argv: {string} = { "--boot", "/nonexistent-tree", "/nonexistent-tl", "x86", records_path, build_directory }
  assert(boot("/nonexistent-tree", argv) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

--- A stage reads no core: with none built it gets as far as staging the
--- tree, which does not exist here, and fails there, saying nothing of a
--- core. It leaves no stamp.
local function test_stage_does_not_need_the_cores(tmp: string)
  local layout = build_paths.under(tmp .. "/build")
  assert(Fs.mkdirs(layout.directory))
  assert(Fs.write(tmp .. "/targets.tsv", records))
  local code, out = run_capturing("--stage", tmp .. "/targets.tsv", layout.directory)
  assert(code == 1, out)
  assert(out:find("cosmic: boot: ", 1, true), out)
  assert(not out:find("cosmic-core", 1, true), out)
  assert(not assert(Fs.status(layout.carried .. ".stamp")).exists)

  local other = build_paths.under(tmp .. "/other")
  assert(Fs.mkdirs(other.directory))
  assert(run("--assemble", tmp .. "/targets.tsv", other.directory) == 1)
  assert(not assert(Fs.status(other.bin)).exists, "the assembly went on without a core")
end

--- A tree a stage reads to its compile, under `tmp`: what it reads before (a zone, the files cosmic.web serves, a
--- `core/`) and `modules`, by path.
local function small_tree(tmp: string, modules: {string:string}): string
  local root = tmp .. "/tree"
  local pin = "version 1\nurl https://invalid.example/lib.tgz\nsha256 " .. ("0"):rep(64) ..
    "\nkind data\nlicense 0BSD\nnotice LICENSE\n"
  local files: mut {string:string} = {
    ["core/empty.h"] = "",
    ["lang/prelude.d.tl"] = assert(Fs.read("lang/prelude.d.tl")),
    ["lang/stdlib.d.tl"] = assert(Fs.read("lang/stdlib.d.tl")),
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["internal/build/pipeline.tl"] = "local fs = require(\"cosmic.fs\")\nlocal record Stub end\nlocal _ = fs\nreturn Stub\n",
    ["vendor/tzdata/zoneinfo/UTC"] = "TZif",
    ["vendor/htmx/PIN"] = pin,
    ["vendor/htmx/LICENSE"] = "Zero-Clause BSD",
    ["vendor/htmx/dist/htmx.min.js"] = "",
    ["vendor/htmx-ext-sse/PIN"] = pin,
    ["vendor/htmx-ext-sse/LICENSE"] = "Zero-Clause BSD",
    ["vendor/htmx-ext-sse/dist/sse.min.js"] = "",
  }
  for path, text in pairs(modules) do
    files[path] = text
  end
  for path, text in pairs(files) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
  end
  return root
end

--- A process that replaces the file at `path` again and again, with `text` and a count, by way of a
--- file at `beside`, until it is closed.
local function rewriter(path: string, text: string, beside: string): Child.Handle
  local command = Test.cosmic({ "-e", string.format([[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local path, beside, count = %q, %q, 0
while true do
  count = count + 1
  assert(Fs.write(beside, %q .. string.format("-- %%d\n", count)))
  assert(Fs.rename(beside, path))
  if count == 1 then print("started") end
  local _, _ = Clock.sleep(Clock.ms(2))
end
]], path, beside, text) }, { timeout_ns = Child.FOREVER, stdout = "stream", stderr = "inherit" })
  local child = assert(Child.start(command.argv, command.options))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "started")
  return child
end

--- Where the tree's checker refuses the tree, a stage exits with the status that says so and leaves the
--- mark bin/zig reads it by ([`build_paths.Layout.refused`]). A boot that succeeds, one that fails for any other cause
--- and one whose files moved under it leave none, and remove the mark of an earlier one. Left out here: a refusal of
--- files the tool carries none of, which the boot goes on past ([`refusals.boot_goes_on`]).
local function test_a_refused_tree_and_no_other_leaves_the_mark(tmp: string)
  local good, bad = "local record Thing end\nreturn Thing\n", "local n: number = \"text\"\nreturn { n = n }\n"
  local refused = small_tree(tmp .. "/refused", { ["internal/build/thing.tl"] = bad })
  -- Refused before any module is checked: two files of one import path.
  local doubled = small_tree(tmp .. "/doubled",
    { ["internal/build/thing.tl"] = good, ["internal/build/thing/init.tl"] = good })
  local unread = small_tree(tmp .. "/unread", { ["internal/build/thing.tl"] = bad })
  assert(Fs.remove_tree(unread .. "/vendor/tzdata"))
  local moving = small_tree(tmp .. "/moving", { ["internal/build/thing.tl"] = bad })
  local taken = small_tree(tmp .. "/taken", { ["internal/build/thing.tl"] = good })
  local build_directory, records_path = directory(tmp)
  local layout = build_paths.under(build_directory)
  local function booted(root: string): integer, string, boolean
    -- One left by the boot before.
    assert(Fs.write(layout.refused, ""))
    local argv: {string} = { "--boot", root, "/nonexistent-seed", "--stage", "x86", records_path, build_directory }
    local code, said = capturing(build_directory, function(): integer return boot(root, argv) end)
    return code, tostring(code) .. ": " .. said, assert(Fs.status(layout.refused)).exists
  end
  for _, root in ipairs({ refused, doubled }) do
    local code, said, marked = booted(root)
    assert(code == exit_status.uncompiled and marked, said)
    assert(said:find("thing.tl", 1, true) ~= nil, said)
  end
  local code, said, marked = booted(unread)
  assert(code == 1 and not marked, said)
  local editor = rewriter(moving .. "/internal/build/thing.tl", bad, tmp .. "/next")
  -- Again where this host gave the editor no turn between the stage's read and its end.
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  repeat
    code, said, marked = booted(moving)
  until said:find("changed during the run", 1, true) ~= nil or Clock.monotonic_ns() > deadline
  assert(editor:close())
  assert(code == 1 and not marked, said)
  assert(said:find("thing.tl", 1, true) ~= nil, said)
  code, said, marked = booted(taken)
  assert(code == 0 and not marked, said)
end

--- The assembly ships only the database its stage stamped, and says the
--- whole boot's figures: the stage's counts and time with its own.
local function test_assemble_reports_the_whole_boot(tmp: string)
  local build_directory, records_path = directory(tmp)
  local code, out = run_capturing("--assemble", records_path, build_directory)
  assert(code == 0, out)
  assert(out:find("boot: 3 targets, 7 files staged, 5 sources parsed, " ..
      "3 taken from another checkout, 2 modules compiled, 1 taken from another checkout, ",
    1, true), out)
  local total = assert(tonumber(out:match(", (%d+) ms\n")), out)
  assert(total >= 1234, out)
end

local function test_assemble_refuses_a_database_its_stamp_does_not_name(tmp: string)
  local build_directory, records_path = directory(tmp)
  local layout = build_paths.under(build_directory)
  assert(Fs.write(layout.carried, "SQLite format 3\0another stage's database"))
  assert(run("--assemble", records_path, build_directory) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

local function test_assemble_refuses_a_stamp_for_other_records(tmp: string)
  local build_directory, records_path = directory(tmp)
  local layout = build_paths.under(build_directory)
  assert(Fs.write(layout.carried .. ".stamp",
    stamp_of(carried, records .. "4\t1\trelease\tz\tLinux\tz\n")))
  assert(run("--assemble", records_path, build_directory) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

local function test_assemble_refuses_without_a_stamp(tmp: string)
  local build_directory, records_path = directory(tmp)
  assert(Fs.remove(build_paths.under(build_directory).carried .. ".stamp"))
  assert(run("--assemble", records_path, build_directory) == 1)
  assert(tool_of(build_directory) == "previous tool")
end

--- A boot told to leave the tests out writes the carried database of a boot of the whole tree, byte for byte, a guide's
--- page and an example among what it holds, though it compiled no test but the one that a comment links to. It leaves the projection where it was, and
--- writes what it carried from beside it. COSMIC_BOOT_WHOLE overrides it.
local function test_a_boot_that_leaves_the_tests_out_writes_the_same_tool(tmp: string)
  local root = small_tree(tmp, {
    ["internal/build/thing.tl"] = "local record Thing end\nreturn Thing\n",
    ["internal/build/thing_test.tl"] = "local function test_it()\n  local _ = require(\"internal.build.thing\")\nend\n",
    ["internal/build/left_test.tl"] = "local function test_it()\n  print(1)\nend\n",
    ["cosmic/kept.tl"] = "--- A kept module, which [`internal.build.thing_test`] names.\n\nlocal record Kept\n  --- Three.\n  three: function(): integer\nend\n\n" ..
      "function Kept.three(): integer\n  return 3\nend\n\nreturn Kept\n",
    ["cosmic/kept_example.tl"] = "local Kept = require(\"cosmic.kept\")\n\nlocal record Example end\n\n" ..
      "--- Counts to three.\nfunction Example.three()\n  print(Kept.three())\n  -- Output: 3\nend\n\nreturn Example\n",
    ["doc/guides/count.md"] = "# Count\n\nTo three.\n\n```teal\nprint(3)\n```\n\n```text\n3\n```\n",
  })
  local few = importer.few
  importer.few = 0
  --- The compiled count of a stage in the environment `left`, and what it carried.
  local function staged(name: string, tests: string, whole: string): integer, string, build_paths.Layout
    local layout = build_paths.under(tmp .. "/" .. name)
    assert(Fs.mkdirs(layout.directory))
    assert(Fs.write(tmp .. "/" .. name .. ".tsv", records))
    local code, said = 1, ""
    assert(Env.with("COSMIC_BOOT_TESTS", tests, function()
      assert(Env.with("COSMIC_BOOT_WHOLE", whole, function()
        code, said = capturing(layout.directory, function(): integer
          return boot(root, { "--boot", root, "/nonexistent-seed", "--stage", "x86", tmp .. "/" .. name .. ".tsv",
            layout.directory })
        end)
      end))
    end))
    assert(code == 0, said)
    local stamp = assert(Fs.read(layout.carried .. ".stamp"))
    return assert(math.tointeger(stamp:match("\ncompiled=(%d+)\n"))), assert(Fs.read(layout.carried)), layout
  end
  local all, carried_whole = staged("whole", "", "")
  local rest, carried_apart, apart = staged("apart", "0", "")
  local told, carried_told, forced = staged("forced", "0", "1")
  importer.few = few
  assert(all - rest == 1, tostring(all) .. " and " .. tostring(rest))
  assert(carried_whole == carried_apart, "the tool of a boot without the tests is another")
  assert(not assert(Fs.status(apart.projection)).exists, "a part of the tree stands as its projection")
  assert(assert(Fs.status(apart.part)).exists)
  assert(told == all and carried_told == carried_whole and assert(Fs.status(forced.projection)).exists)
end
