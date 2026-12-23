--- A tool of a checkout's build directory run in a project outside that
--- checkout (`bin/cosmic x.tl` from a scratch project) is held to the
--- checkout first: a file run and `cosmic test` there, whose own guards
--- hold the tool to cosmic's own tree alone, are checked by dispatch
--- ([`reboot.checkout_exit`]). What the check does in-process is
--- internal/build/reboot_test.tl's.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local artifact = require("internal.build.artifact")
local paths = require("internal.build.paths")
local tree = require("internal.build.tree")
local writer = require("internal.build.writer")

--- The program itself, rewritten as a host program of its core that
--- records another checkout as the one it was built from.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- This program as a host program of its own core, written at `path`,
--- recording `built_from` as the checkout it was built from, as a boot
--- of that checkout records it; and, where `lean`, marked a lean tool, with no docs.
local function tool_of(path: string, built_from: string, scratch: string, lean?: boolean)
  local parts = assert(artifact.split((assert(Fs.read((assert(Proc.executable())))))))
  assert(Fs.write(scratch, parts.database))
  local db = assert(Sqlite.open(scratch, { writable = true }))
  assert(db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('built_from', ?1)",
    { { text = built_from } }))
  if lean == true then
    assert(db:run("INSERT INTO meta (key, value) VALUES (?1, '1')", { { text = writer.lean_key } }))
    assert(db:run("DELETE FROM docs"))
  end
  assert(db:close())
  local database = assert(Fs.read(scratch))
  assert(Fs.remove(scratch))
  assert(Fs.mkdirs(Fs.dirname(path)))
  assert(Fs.write(path, assert(artifact.host_program(assert(artifact.trusted_core()), database)), 0x1ed))
end

--- Runs `program` with `words` in `root`, booting nothing
--- (`COSMIC_AUTO_BOOT=0`) and unsandboxed, as a sandbox nested in this
--- test's own may be refused: its exit status and what it said.
local function invoke(program: string, root: string, tmp: string, words: {string}): integer, string, string
  local env = Test.environment()
  env["COSMIC_AUTO_BOOT"] = "0"
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["TMPDIR"] = tmp
  local argv: mut {string} = { program }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local result = assert(Child.run(argv, { cwd = root, env = env, stdout = "capture", stderr = "capture",
    process_group = true, timeout_ns = Clock.seconds(120) }))
  return result.code or -1, result.stdout or "", result.stderr or ""
end

--- A tool of a checkout whose core it is older than (a scratch checkout
--- here, whose core/ is not the one the tool was built of) refuses a file
--- run and `cosmic test` in a project outside the checkout, saying to
--- boot, where it ran the project's file and tests before. The same tool
--- copied out of the build directory is no checkout's own, and runs them.
local function test_a_project_run_holds_the_checkouts_tool_to_the_checkout(tmp: string)
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local project = tmp .. "/project"
  assert(Fs.mkdirs(project))
  assert(Fs.write(project .. "/x.tl", 'print("x ran")\n'))
  assert(Fs.write(project .. "/x_test.tl", "local function test_x()\n  assert(true)\nend\n"))
  local built_from = assert(tree.built_from(checkout))
  local own = paths.resolve(checkout).tool
  tool_of(own, built_from, tmp .. "/own.db")
  local copy = tmp .. "/elsewhere/cosmic"
  tool_of(copy, built_from, tmp .. "/copy.db")

  for _, words in ipairs({ { "x.tl" }, { "test" } }) do
    local what = table.concat(words, " ")
    local code, out, err = invoke(own, project, tmp, words)
    assert(code == 3, what .. ": a project run went on with a tool older than its checkout (exit " ..
        tostring(code) .. ")\n" .. out .. err)
    assert(err:find("the tool is stale; run bin/zig build boot", 1, true), what .. ": " .. err)
    assert(not out:find("x ran", 1, true), what .. ": " .. out)
  end

  local ran, ran_out, ran_err = invoke(copy, project, tmp, { "x.tl" })
  assert(ran == 0 and ran_out == "x ran\n", tostring(ran) .. "\n" .. ran_out .. ran_err)
  local tested, tested_out, tested_err = invoke(copy, project, tmp, { "test" })
  assert(tested == 0, tostring(tested) .. "\n" .. tested_out .. tested_err)
end

--- A lean tool that its checkout does not build again (here one whose core moved) still answers `help`, saying first why
--- it is not built, and that a verb's page lacks its docs; any other command is refused.
local function test_a_lean_tool_that_is_not_built_again_answers_help(tmp: string)
  local checkout = tmp .. "/checkout"
  assert(Fs.mkdirs(checkout .. "/core"))
  assert(Fs.mkdirs(checkout .. "/internal/build"))
  assert(Fs.write(checkout .. "/internal/build/importer.tl", "return {}\n"))
  local own = paths.resolve(checkout).tool
  tool_of(own, assert(tree.built_from(checkout)), tmp .. "/own.db", true)

  for _, words in ipairs({ { "help" }, { "--help" }, { "-h" } }) do
    local code, out, err = invoke(own, checkout, tmp, words)
    assert(code == 0, words[1]! .. ": exit " .. tostring(code) .. "\n" .. out .. err)
    assert(out:find("cosmic help <verb>", 1, true), words[1]! .. ": " .. out)
    assert(err:find("runs nothing but `--version` and `help`", 1, true), words[1]! .. ": " .. err)
  end
  local code, out, err = invoke(own, checkout, tmp, { "help", "test" })
  assert(code == 0, "help test: exit " .. tostring(code) .. "\n" .. out .. err)
  assert(out:find("--show-output", 1, true) and out:find("lacks until it is rebuilt", 1, true) and
      not out:find("not found", 1, true), out)
  for _, asked in ipairs({ "--help", "-h" }) do
    local verb_code, verb_out, verb_err = invoke(own, checkout, tmp, { "test", asked })
    assert(verb_code == 0 and verb_out == out, "test " .. asked .. ": exit " .. tostring(verb_code) .. "\n" .. verb_err)
  end
  for _, line in ipairs({ { "run", "--help" }, { "-e", "-h" } }) do
    local page_code, page_out, page_err = invoke(own, checkout, tmp, line)
    assert(page_code == 0 and page_out ~= "", line[1]! .. " " .. line[2]! .. ": exit " .. tostring(page_code) .. "\n" .. page_err)
  end
  local refused, refused_out, refused_err = invoke(own, checkout, tmp, { "docs" })
  assert(refused == 3 and refused_out == "", tostring(refused) .. "\n" .. refused_out .. refused_err)
end
