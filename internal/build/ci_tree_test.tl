--- What CI's driver (ci) holds the tree to, checked by the
--- tree's own suite rather than by the driver's, whose tests of it
--- `ci.yml` skips wherever its marker's key, which hashes none of these
--- sources, found an earlier pass: here each verdict is keyed by the
--- sources it reads, so a change to one runs it again on every leg.
local Fs = require("cosmic.fs")
local Markers = require("lang.markers")
local Shape = require("cosmic.shape")
local Test = require("cosmic.test")
local String = require("cosmic.string")

--- The tree's sources, the variables the driver keeps from a gating
--- suite (internal/ci/run_names.json), and the darwin list.
Test.policy{
  grants = {
    { path = "internal/build/", letters = "r" },
    { path = "cosmic/", letters = "r" },
    { path = "internal/cosmic/", letters = "r" },
    { path = "internal/shell/", letters = "r" },
    { path = "core/", letters = "r" },
    { path = "test/", letters = "r" },
    { path = "eval/", letters = "r" },
    { path = "cmd/", letters = "r" },
    { path = "doc/", letters = "r" },
    { path = "js/", letters = "r" },
    { path = "lang/", letters = "r" },
    { path = "internal/polish/", letters = "r" },
    { path = "internal/ci/run_names.json", letters = "r" },
    { path = ".github/workflows", letters = "r" },
    { path = "internal/ci/darwin-tests.txt", letters = "r" },
    { path = "internal/ci/aarch64-linux-tests.txt", letters = "r" },
    { path = "internal/ci/strict-files.txt", letters = "r" },
    { path = "internal/ci/bootstrap-files.txt", letters = "r" },
    { path = "internal/ci/run_local.tl", letters = "r" },
    { path = "internal/ci/address_sanitizer.tl", letters = "r" },
    { path = "internal/ci/stage.tl", letters = "r" },
    { path = "internal/ci/runtime_setup.tl", letters = "r" },
    { path = "internal/ci/testdata/portable/", letters = "r" },
    { path = "internal/ci/testdata/wasm/", letters = "r" },
  },
}

--- The names a gating suite's workers are not given, as
--- internal/ci/run_names.json lists them: JSON, read alone, so this test
--- needs no module of internal/ci/.
local record RunNames
  exact: {string}
  prefixes: {string}
  kept: {string}
end

local RUN_NAMES <const> = Shape.record_of("RunNames")

local function run_names(): RunNames
  local names, why = RUN_NAMES:decode_into((assert(Fs.read("internal/ci/run_names.json"))))
  assert(names ~= nil, why)
  return names
end

--- Whether `names` says `name` names the run: as internal.ci.orchestration's
--- [`names_the_run`], over the same list.
local function names_the_run(names: RunNames, name: string): boolean
  for _, kept in ipairs(names.kept) do
    if name == kept then return false end
  end
  for _, exact in ipairs(names.exact) do
    if name == exact then return true end
  end
  for _, prefix in ipairs(names.prefixes) do
    if String.starts_with(name, prefix) then return true end
  end
  return false
end

--- The files that name a variable a suite forgets, each with the ones
--- it may name, and why: it sets the variable itself, in its own
--- child's environment, or names it only as ci.yml's text, which it
--- reads. Any other such name in them is found as in any other file.
local sets_what_it_reads: {string:{string:boolean}} = {
  -- As the platform and checked jobs' env set it, and the workflow's;
  -- RUNNER_TEMP, GITHUB_OUTPUT and GITHUB_ENV as a step's `run` names
  -- them.
  ["internal/build/workflows_test.tl"] = { COSMIC_CI_CARRIES = true, COSMIC_CI_DECLARED_KEYS = true, COSMIC_CI_SAVES = true, COSMIC_CI_NAMED_TESTS = true, COSMIC_CI_TEST_WORDS = true,
    COSMIC_CI_CHECKED_SUITE = true, COSMIC_CI_SHARD = true, COSMIC_CI_SELF_BOOT = true, COSMIC_CI_PORTABLE_SUITE = true, COSMIC_CI_FORMAT = true, COSMIC_CI_EVENT = true,
    COSMIC_CI_PRODUCTS = true, COSMIC_CI_FORMAT_CHANGED = true,
    GITHUB_OUTPUT = true, GITHUB_ENV = true,
    RUNNER_TEMP = true },
  -- A check memo names the core by its bytes on CI, in the tool's `cosmic check`; a suite's worker, where it is unset,
  -- names it as a local run does. Its test hands the variables in as a table; cosmic/env.tl only names it.
  ["internal/build/check_memo.tl"] = { GITHUB_ACTIONS = true },
  -- What main's checks passed is asked only off CI, in the tool's `cosmic check`; its test hands the variables in as a
  -- table.
  ["internal/build/landed.tl"] = { GITHUB_ACTIONS = true },
  ["internal/build/landed_test.tl"] = { GITHUB_ACTIONS = true },
  -- Tests of the program stand on the modules they read only off CI, in the tool's `test`; the end-to-end test unsets
  -- it for the runs it starts.
  ["internal/build/test_key.tl"] = { GITHUB_ACTIONS = true },
  ["internal/build/observed_verdicts_tool_test.tl"] = { GITHUB_ACTIONS = true },
  ["internal/build/check_memo_test.tl"] = { GITHUB_ACTIONS = true },
  ["cosmic/env.tl"] = { GITHUB_ACTIONS = true },
  -- It hands the variables in as a table.
  ["cosmic/agent/keys_test.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true },
  -- `cosmic git` reads the token where a person runs it; its test hands one in. Its help names the variable.
  ["cmd/cosmic/git.tl"] = { GITHUB_TOKEN = true },
  ["cmd/cosmic/help/git.tl"] = { GITHUB_TOKEN = true },
  -- `cosmic machine` gives its programs the name of the token, where a person runs it; its test starts one with the variable empty.
  ["cosmic/factotum/srv.tl"] = { GITHUB_TOKEN = true },
  ["cosmic/factotum/srv_test.tl"] = { GITHUB_TOKEN = true },
  ["cmd/cosmic/machine_keys_tool_test.tl"] = { GITHUB_TOKEN = true },
  ["cmd/cosmic/help/machine.tl"] = { GITHUB_TOKEN = true },
  ["internal/cosmic/machine_services.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true },
  -- The host's side of the interop runs is a step of tailnet-interop.yml, never in a suite's worker: no test reads
  -- them.
  ["test/interop/host.tl"] = { GITHUB_ENV = true },
  ["test/interop/tailnet.tl"] = { RUNNER_TEMP = true },
  -- `cosmic agent` reads its GitHub credential from its own env at start, never in a suite's worker; the tests hand
  -- cosmic.agent.github an env of their own, and the rest name the variables in docs and refusals.
  ["cmd/cosmic/agent.tl"] = { GITHUB_TOKEN = true },
  ["cmd/cosmic/agent_hold.tl"] = { GITHUB_APP_KEY_FILE = true },
  ["cmd/cosmic/agent_run.tl"] = { GITHUB_APP_KEY_FILE = true },
  ["cmd/cosmic/keys.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true },
  ["cmd/cosmic/keys_test.tl"] = { GITHUB_TOKEN = true },
  ["cosmic/agent/keys.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true },
  ["cmd/cosmic/agent_test.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true, GITHUB_APP_KEY_FILE = true },
  ["cmd/cosmic/agent_held_test.tl"] = { GITHUB_TOKEN = true },
  ["cosmic/agent/github.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true, GITHUB_APP_KEY_FILE = true },
  ["cosmic/agent/github_test.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true, GITHUB_APP_KEY_FILE = true },
  ["cosmic/agent/tools.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true, GITHUB_APP_KEY_FILE = true },
  -- `cosmic agent` moves its secrets out of its start-up memory, by name, at start (Auth.hide_secrets).
  ["cosmic/agent/auth.tl"] = { GITHUB_TOKEN = true },
  ["cmd/cosmic/help/agent.tl"] = { GITHUB_TOKEN = true, GITHUB_APP_CLIENT_ID = true, GITHUB_APP_KEY_FILE = true },
  -- A round of eval/agent keeps every variable with these prefixes from a task's check; it reads none of them.
  ["eval/agent.tl"] = { GITHUB_ = true, ACTIONS_ = true },
  -- The steps of agent-eval.yml, never in a suite's worker; the test hands the variables in as a table.
  ["eval/steps.tl"] = { GITHUB_RUN_ATTEMPT = true, GITHUB_STEP_SUMMARY = true, GITHUB_OUTPUT = true },
  ["eval/steps_test.tl"] = { GITHUB_RUN_ATTEMPT = true },
}

--- The names of variables a suite forgets that `text`, a source,
--- names, less `allowed`.
local function forgotten(names: RunNames, text: string, allowed: {string:boolean}): {string}
  local found: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for name in text:gmatch("[%u%d_]+") do
    -- CI is a word of prose too often to tell a read of it.
    if name ~= "CI" and seen[name] ~= true and allowed[name] ~= true and names_the_run(names, name) then
      found[#found + 1] = name
    end
    seen[name] = true
  end
  return found
end

--- A read of a variable the driver forgets is found, and a read of one
--- it keeps, or of prose's CI, is not.
local function test_a_read_of_a_forgotten_variable_is_found()
  local names = run_names()
  local found = forgotten(names, 'Env.get("GITHUB_SHA") RUNNER_TEMP COSMIC_CI_REQUIRE_SANDBOX CI HOSTNAME HOME',
    {})
  assert(table.concat(found, ",") == "GITHUB_SHA,RUNNER_TEMP,HOSTNAME", table.concat(found, ","))
  assert(#forgotten(names, "GITHUB_SHA", { GITHUB_SHA = true }) == 0)
end

--- No tree source names a variable a gating suite's workers are not
--- given (internal.ci.orchestration's `forget_run`) but one that sets it
--- itself (`sets_what_it_reads`): a test that read one would find it
--- unset in CI. A new one is kept out of internal/ci/run_names.json or
--- set by the test. This module, which names them only as what it
--- checks for, is left out.
local function test_no_tree_source_reads_what_a_suite_forgets()
  local names = run_names()
  local found: mut {string} = {}
  for _, dir in ipairs({ "internal/build", "cosmic", "core", "test", "eval", "cmd", "doc" }) do
    for _, path in ipairs((assert(Fs.walk(dir)))) do
      local relative = dir .. "/" .. path
      local source = relative:match("%.tl$") ~= nil or relative:match("%.lua$") ~= nil or relative:match("%.[ch]$") ~= nil
      if relative ~= "internal/build/ci_tree_test.tl" and source then
        for _, name in ipairs(forgotten(names, (assert(Fs.read(relative))), sets_what_it_reads[relative] or {})) do
          found[#found + 1] = relative .. ": " .. name
        end
      end
    end
  end
  assert(#found == 0, "a tree source names a variable a suite forgets: " .. table.concat(found, ", "))
end

--- internal/ci/darwin-tests.txt and internal/ci/aarch64-linux-tests.txt name test
--- modules of the tree, each once: a module renamed or removed fails
--- here rather than dropping out of the macOS or aarch64 Linux leg's
--- run of them, whose `cosmic test` would refuse to run a selector that
--- chooses nothing only there. A list is read as internal.ci.orchestration's
--- `darwin_modules` reads it: one path a line, with what a `#` starts
--- and blank lines left out.
local function test_the_platform_lists_name_test_modules_of_the_tree()
  for _, list in ipairs({ "internal/ci/darwin-tests.txt", "internal/ci/aarch64-linux-tests.txt" }) do
    local modules: mut {string} = {}
    for line in (assert(Fs.read(list))):gmatch("[^\n]+") do
      local path = String.trim((line:gsub("#.*$", "")))
      if path ~= "" then modules[#modules + 1] = path end
    end
    assert(#modules > 0, list .. " names no module")
    local seen: mut {string:boolean} = {}
    for _, module in ipairs(modules) do
      assert(seen[module] ~= true, list .. ": " .. module .. ": listed twice")
      seen[module] = true
      assert(module:match("^[%w_/]+_test%.tl$"), list .. ": " .. module .. ": not a test module's path")
      local st, _ = Fs.stat(module)
      assert(st ~= nil and st.kind == "file", list .. ": " .. module .. ": no such test module")
    end
  end
end

--- Each path macos.yml and js.yml list names a file, or a pattern (`dir/**`, or a `*` in the last part) that a file matches, so
--- that a rename drops none out of the pull requests that run there.
local function test_the_paths_that_run_a_check_name_files()
  for _, workflow in ipairs({ "macos.yml", "js.yml" }) do
    local list = assert(assert(Fs.read(".github/workflows/" .. workflow)):match("\n      paths: %[\n(.-)\n      %]"))
    local count = 0
    for directory, pattern in list:gmatch('"([^"]+)/([^"/]+)"') do
      count = count + 1
      local want = "^" .. pattern:gsub("%.", "%%."):gsub("%*+", ".*") .. "$"
      local matches = false
      for _, name in ipairs((assert(Fs.list(directory)))) do
        matches = matches or name:find(want) ~= nil
      end
      assert(matches, workflow .. " lists " .. directory .. "/" .. pattern .. ", which matches no file")
    end
    local _, lines = list:gsub("[^\n]+", "")
    assert(count > 0 and count == lines, "read " .. tostring(count) .. " paths of " .. workflow .. "'s " .. tostring(lines))
  end
end

--- A fuzz test that asks which system it is on (`sysname`) has rules for macOS, and a change to what it draws can need
--- another one. So macos.yml lists each one that its suite holds, and its check runs before the change lands.
local function test_the_macos_check_runs_for_each_fuzz_test_with_rules_for_macos()
  local workflow = assert(Fs.read(".github/workflows/macos.yml"))
  local count = 0
  for directory in assert(workflow:match("COSMIC_CI_SUITE_DIRECTORIES: \"([^\"]+)\"")):gmatch("%S+") do
    for _, file in ipairs((assert(Fs.walk(directory)))) do
      local path = directory .. "/" .. file
      if String.ends_with(path, "_fuzz_test.tl") and assert(Fs.read(path)):find("sysname", 1, true) ~= nil then
        count = count + 1
        assert(workflow:find('"' .. path .. '"', 1, true) ~= nil, path .. " asks for the system: add it to the paths of macos.yml")
      end
    end
  end
  assert(count > 0)
end

--- Each directory whose tests macos.yml runs holds some: `cosmic test` refuses one that does not, on macOS alone.
local function test_the_directories_of_the_macos_check_hold_tests()
  local listed = assert(assert(Fs.read(".github/workflows/macos.yml")):match("COSMIC_CI_SUITE_DIRECTORIES: \"([^\"]+)\""))
  for directory in listed:gmatch("%S+") do
    local holds = false
    for _, file in ipairs((assert(Fs.walk(directory)))) do
      holds = holds or String.ends_with(file, "_test.tl")
    end
    assert(holds, "macos.yml runs the tests of " .. directory .. ", which has none")
  end
end

--- internal/ci/strict-files.txt lists the files the running product compiles at run time with no marker to stand on. `cosmic check .`
--- passes a file with a marker; the product's run of it stops at the first finding, so a file there has no marker.
local function strict_files(): {string}
  local files: mut {string} = {}
  for line in (assert(Fs.read("internal/ci/strict-files.txt"))):gmatch("[^\n]+") do
    local path = String.trim((line:gsub("#.*$", "")))
    if path ~= "" then files[#files + 1] = path end
  end
  return files
end

local function test_a_file_run_without_markers_has_none()
  local files = strict_files()
  assert(#files > 0, "the list of files run without markers names none")
  local seen: mut {string:boolean} = {}
  for _, file in ipairs(files) do
    assert(seen[file] ~= true, file .. ": listed twice")
    seen[file] = true
    local st, _ = Fs.stat(file)
    assert(st ~= nil and st.kind == "file", file .. ": no such file")
    local text = assert(Fs.read(file))
    local marked = Markers.counts(text, file)
    assert(next(marked) == nil, file .. " is compiled by the running product without markers, so it has none for a " ..
        "finding; fix the finding rather than hold it")
  end
end

--- The files test/portable/probe.tl reaches in the tree internal/ci/runtime_setup.tl packs for it: `require` by a literal
--- name through the tree's modules, the module [`internal.build.artifact`] replaced by the row of internal/ci/testdata/portable that stands for it.
local function test_the_files_the_portable_probe_reaches_are_listed()
  local listed: mut {string:boolean} = {}
  for _, file in ipairs(strict_files()) do
    listed[file] = true
  end
  local seen: mut {string:boolean} = {}
  local function visit(file: string)
    if seen[file] == true then return end
    seen[file] = true
    local shown = if file == "internal/build/artifact.tl" then "internal/ci/testdata/portable/artifact_row.tl" else file end
    assert(listed[shown] == true, shown .. " is reached by test/portable/probe.tl and is not in internal/ci/strict-files.txt")
    for name in (assert(Fs.read(shown))):gmatch('require%(%s*"([%w_%.]+)"%s*%)') do
      if name:sub(1, 7) ~= "cosmic." and name:sub(1, 16) ~= "internal.cosmic." then
        local base = name:gsub("%.", "/")
        for _, candidate in ipairs({ base .. ".tl", base .. "/init.tl" }) do
          local st, _ = Fs.stat(candidate)
          if st ~= nil then
            visit(candidate)
            break
          end
        end
      end
    end
  end
  visit("test/portable/probe.tl")
  assert(seen["internal/build/artifact.tl"] == true, "the probe no longer reaches internal.build.artifact: update this test and the list")
end

--- Every `.tl` file under `directory` (a directory of the checkout) is listed in internal/ci/strict-files.txt, `why` saying what
--- runs it: the guard walks the directory, so a file added there cannot be left off the list.
local function assert_directory_listed(directory: string, why: string)
  local listed: mut {string:boolean} = {}
  for _, file in ipairs(strict_files()) do
    listed[file] = true
  end
  local names = assert(Fs.walk(directory))
  local count = 0
  for _, name in ipairs(names) do
    if name:match("%.tl$") then
      count = count + 1
      assert(listed[directory .. "/" .. name] == true, directory .. "/" .. name .. " is not in internal/ci/strict-files.txt (" .. why .. ")")
    end
  end
  assert(count > 0, directory .. " holds no Teal file: update this test and the list")
end

--- A script of test/terminal is run by the product from internal/ci/fixtures/self_driven_test.tl.
local function test_every_script_of_the_terminal_directory_is_listed()
  assert_directory_listed("test/terminal", "run by path from internal/ci/fixtures/self_driven_test.tl")
end

--- The portable fixtures' sources, the `cmd/*/main.tl` programs among them, are the product's to compile.
local function test_every_portable_fixture_source_is_listed()
  assert_directory_listed("internal/ci/testdata/portable", "a portable fixture's source")
end

--- The helper the fixtures run by path from the checkout has no pin, and is listed to keep it so.
local function test_the_portable_tool_is_listed()
  local listed: mut {string:boolean} = {}
  for _, file in ipairs(strict_files()) do
    listed[file] = true
  end
  assert(listed["test/portable/tool.tl"] == true, "test/portable/tool.tl is not in internal/ci/strict-files.txt")
end

--- The strings of `path` that `pattern` captures, from `opening` to the `}` that closes the list: the lists are
--- ci's, which no module of internal/build/ may require, so they are read as text.
local function strings_of(path: string, opening: string, pattern: string): {string}
  local text = (assert(Fs.read(path)))
  local from = assert(text:find(opening, 1, true), path .. " no longer has " .. opening)
  local to = assert(text:find("}", from, true))
  local out: mut {string} = {}
  for found in text:sub(from, to):gmatch(pattern) do
    out[#out + 1] = found
  end
  return out
end

--- Every file internal/ci/bootstrap-files.txt lists is listed in internal/ci/strict-files.txt too: the pinned release runs it with no
--- ceiling. (`check-islands` holds the same list to the checkout and to internal/build/zig.tl's runs; this is the half the
--- tree's own suite, which CI and a local `bin/cosmic test` both run, can hold.)
local function test_every_file_the_bootstrap_may_run_is_listed_as_strict()
  local listed: mut {string:boolean} = {}
  for _, file in ipairs(strict_files()) do
    listed[file] = true
  end
  local count = 0
  -- The reader of the list, copied from [`Islands.paths`] in internal/ci/islands.tl, which internal/build/ cannot require, and the
  -- same as bin/cosmic-bootstrap's sed: one path a line, what a `#` starts dropped, white space trimmed.
  for line in (assert(Fs.read("internal/ci/bootstrap-files.txt"))):gmatch("[^\n]+") do
    local file = String.trim((line:gsub("#.*$", "")))
    if file ~= "" then
      count = count + 1
      assert(listed[file] == true, file .. " is in internal/ci/bootstrap-files.txt and not in internal/ci/strict-files.txt")
    end
  end
  assert(count > 0, "internal/ci/bootstrap-files.txt lists no file")
end

--- The file that stands for a module of the tree in the probe's packed tree ([`RuntimeSetup.artifact_row`]) is listed.
local function test_the_file_standing_for_a_packed_module_is_listed()
  local listed: mut {string:boolean} = {}
  for _, file in ipairs(strict_files()) do
    listed[file] = true
  end
  local stand_ins = strings_of("internal/ci/runtime_setup.tl", "RuntimeSetup.artifact_row = {", '= "([^"]+)"')
  assert(#stand_ins > 0, "RuntimeSetup.artifact_row names no file")
  for _, file in ipairs(stand_ins) do
    assert(listed[file] == true, file .. " stands for a module in RuntimeSetup.artifact_row and is not in internal/ci/strict-files.txt")
  end
end
