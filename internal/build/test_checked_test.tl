local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local build_paths = require("internal.build.paths")
local test_checked = require("internal.build.test_checked")
local Fake = require("cosmic.fake")
-- The program the fakes below are made of.
local _ = require("internal.build.tool_fake")

--- What a run of `selectors` in `root` asks for.
local function asked(root: string, selectors: {string}, alone?: boolean): test_checked.Asked
  return { root = root, selectors = selectors, limit_words = { "--jobs", "2" }, forced = true, consult = true,
    bail = false, show_output = true, alone = alone == true }
end

--- The run on the checked core is given the options the first one had, and the tests by name.
local function test_words_carry_the_options()
  assert(table.concat(test_checked.words(asked("/tree", { "a_test.tl" }), { "a_test.tl:test_a", "a_test.tl:test_b" }), " ") ==
      "test --all --show-output --jobs 2 a_test.tl:test_a a_test.tl:test_b")
end

--- Only a run that names files goes on to the checked core, and none where no tool may boot by itself.
local function test_only_a_run_of_named_files_goes_on(tmp: string)
  assert(Fs.mkdirs(tmp .. "/core"))
  assert(Fs.write(tmp .. "/core/a_test.tl", ""))
  assert(test_checked.wanted(asked(tmp, { "core/a_test.tl" }), {}))
  assert(not test_checked.wanted(asked(tmp, { "core/a_test.tl" }), { COSMIC_AUTO_BOOT = "0" }))
  assert(not test_checked.wanted(asked(tmp, { "core/a_test.tl" }), { COSMIC_TEST_ON_CHECKED = "0" }))
  assert(not test_checked.wanted(asked(tmp, { "core/a_test.tl" }, true), {}))
  assert(not test_checked.wanted(asked(tmp, { "core" }), {}))
  assert(not test_checked.wanted(asked(tmp, {}), {}))
end

--- The checked tool that the build leaves runs the tests, and its status is the answer. A build that fails is 3, and
--- no tool runs, though an older one is there.
local function test_run_builds_and_answers_as_the_checked_tool(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.tool_fake"))
  for _, built in ipairs({ 0, 1 }) do
    local root = tmp .. "/tree" .. tostring(built)
    assert(Fs.mkdirs(root .. "/bin"))
    assert(Fake.place(probe, root .. "/bin/zig", assert(Json.encode_any({ write_args = root .. "/zig", code = built }))))
    local tool = build_paths.under(build_paths.resolve(root).sanitized).tool
    assert(Fs.mkdirs(Fs.dirname(tool)))
    assert(Fake.place(probe, tool, assert(Json.encode_any({ write_args = root .. "/tool", code = 1 }))))
    local code = test_checked.run(asked(root, { "a_test.tl" }), { "a_test.tl:test_a" })
    assert(assert(Fs.read(root .. "/zig")):find("^build sanitized"))
    local ran, _ = Fs.read(root .. "/tool")
    if built == 0 then
      assert(code == 1, tostring(code))
      assert(ran == "test --all --show-output --jobs 2 a_test.tl:test_a\n", tostring(ran))
    else
      assert(code == 3, tostring(code))
      assert(ran == nil, "a build that failed ran a tool")
    end
  end
end
