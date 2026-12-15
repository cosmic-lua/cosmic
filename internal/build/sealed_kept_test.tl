--- End to end: a run keeps each sealed database it writes by the SHA-256 of what it is made of (internal/build/test_key.tl's
--- `sealed_key`), and a later run copies one kept in place of writing it again, while a closure edited since, or a
--- tree with other modules, writes its own. The kept directory holds one database for each closure store a module
--- names. Every run here is unsandboxed by COSMIC_TEST_SANDBOX=0, so every host runs these; an unsandboxed worker
--- runs on a sealed database too, but only where its program is a portable artifact, which these require: a run
--- that is none counts them not applicable.

local Fs = require("cosmic.fs")
local build_paths = require("internal.build.paths")
local fixture = require("internal.build.declared_unenforced_fixture")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")

--- What a run of `cosmic test` needs of the host, and the program it runs, a portable artifact.
Test.policy{
  profiles = { "cosmic" },
  requires = { "portable" },
  grants = { { path = "o/bin", letters = "rx" } },
}

--- Runs every test of `root` (`--all`, so none stands), which must pass, and returns what it printed.
local function run_all(root: string, output: string, env: {string:string}): string
  local fd = assert(Fs.open_write(output)):release()
  local started = Test.cosmic({ "test", "--all" }, {
    cwd = root, env = env, stdout = fd, stderr = fd, process_group = true, timeout_ns = Clock.seconds(60),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  local text = assert(Fs.read(output))
  assert(result ~= nil, tostring(trouble) .. text)
  assert(result.code == 0, text)
  return text
end

--- How many sealed databases `text` says the run wrote, and how many it copied from those kept.
local function counts(text: string): integer, integer
  local written = text:match("(%d+) sealed databases? written") or "0"
  local copied = text:match("(%d+) sealed databases? copied from those kept") or "0"
  return assert(math.tointeger(tonumber(written))), assert(math.tointeger(tonumber(copied)))
end

--- The entries of the kept sealed databases of `root`'s build directory.
local function kept(root: string, env: {string:string}): {string}
  local listed: mut {string} = {}
  for _, entry in ipairs(Fs.list(build_paths.under(build_paths.required(root, env)).sealed) or {}) do
    listed[#listed + 1] = entry
  end
  table.sort(listed)
  return listed
end

local function test_a_run_again_copies_each_sealed_database_and_an_edit_writes_its_own(tmp: string)
  local env = fixture.environment(tmp .. "/cache/verdicts.db")
  local root = tmp .. "/root"
  fixture.checkout(root)
  local first_written, first_copied = counts(run_all(root, tmp .. "/first.out", env))
  assert(first_written > 0, "a portable artifact's run seals a worker")
  assert(first_copied == 0, "a first run copied a sealed database it had not kept")
  local first_kept = kept(root, env)
  assert(#first_kept == first_written, table.concat(first_kept, "\n"))
  -- The same inputs: each is copied, none written.
  local again_written, again_copied = counts(run_all(root, tmp .. "/again.out", env))
  assert(again_written == 0 and again_copied == first_written,
    string.format("again: %d written, %d copied", again_written, again_copied))
  -- The closure of one module changes: its store and so its sealed database are new, and take the place of the
  -- one kept of it; the other's is copied.
  assert(Fs.write(root .. "/suite/data_test.tl", [[
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "suite/data/", letters = "r" } } }

local function test_data()
  assert(Fs.read("suite/data/f"))
  assert(Json.encode(Json.array()) == "[]")
end
]]))
  local edited_written, edited_copied = counts(run_all(root, tmp .. "/edited.out", env))
  assert(edited_written == 1 and edited_copied == first_written - 1,
    string.format("edited: %d written, %d copied", edited_written, edited_copied))
  local edited_kept = kept(root, env)
  assert(#edited_kept == first_written, table.concat(edited_kept, "\n"))
end

--- A module the tree gains, though no test's closure holds it, is in what a sealed database is made of (the
--- projection's modules, which decide what the program's own rows carry), so every one is written again.
local function test_a_new_module_in_the_tree_writes_each_sealed_database_again(tmp: string)
  local env = fixture.environment(tmp .. "/cache/verdicts.db")
  local root = tmp .. "/root"
  fixture.checkout(root)
  local first_written, _ = counts(run_all(root, tmp .. "/first.out", env))
  assert(first_written > 0, "a portable artifact's run seals a worker")
  assert(Fs.write(root .. "/suite/extra.tl", "local record extra\n  n: integer\nend\nextra.n = 1\nreturn extra\n"))
  local written, copied = counts(run_all(root, tmp .. "/after.out", env))
  assert(written == first_written and copied == 0, string.format("after: %d written, %d copied", written, copied))
end

--- A kept database whose bytes are not what its name says (cut short, or written by something else) is not taken:
--- the run writes its own in its place. One whose module is gone from the tree is taken out.
local function test_a_kept_database_changed_since_is_written_again_and_one_of_no_module_is_taken_out(tmp: string)
  local env = fixture.environment(tmp .. "/cache/verdicts.db")
  local root = tmp .. "/root"
  fixture.checkout(root)
  local first_written, _ = counts(run_all(root, tmp .. "/first.out", env))
  assert(first_written > 0, "a portable artifact's run seals a worker")
  local directory = build_paths.under(build_paths.required(root, env)).sealed
  local entries = kept(root, env)
  local changed = directory .. "/" .. assert(entries[1])
  local bytes = assert(Fs.read(changed))
  assert(Fs.write(changed, bytes:sub(1, #bytes // 2)))
  local written, copied = counts(run_all(root, tmp .. "/changed.out", env))
  assert(written == 1 and copied == first_written - 1, string.format("changed: %d written, %d copied", written, copied))
  assert(#kept(root, env) == first_written, table.concat(kept(root, env), "\n"))
  -- A test module gone: the store of its closure is named by no module, and nor is what was kept of it.
  assert(Fs.remove(root .. "/suite/env_test.tl"))
  counts(run_all(root, tmp .. "/gone.out", env))
  local left = kept(root, env)
  assert(#left == first_written - 1, table.concat(left, "\n"))
end

--- An unsandboxed worker of a module that is neither `store`, `tool` nor
--- `nests` runs the core on the sealed database of its closure.
local function test_an_unsandboxed_worker_runs_on_a_sealed_database(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/database_test.tl", [[
local Proc = require("cosmic.proc")

local function test_the_core_runs_on_a_database()
  local relaunch = assert(Proc.relaunch())
  assert(relaunch.database ~= nil, tostring(relaunch.argv[2]))
end
]]))
  local text = run_all(root, tmp .. "/first.out", fixture.environment(tmp .. "/cache/verdicts.db"))
  assert(text:find("test: %d+ tests? passed in ") and text:find("1 ran, 0 stood", 1, true), text)
  local written, _ = counts(text)
  assert(written == 1, text)
end
