--- Grades known solutions with the real grader and the real tool, so a
--- change of the language or of a check that would fail a correct
--- solution, or pass a broken one, fails here before a solver is run.
--- testdata/project/<task> is a solution that passes. A partial one is
--- that with a fault a solver could make, and fails the checks that
--- look for it alone; a failing one builds nothing, or a program that
--- does nothing.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local Graded = require("eval.check.graded")

Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" },
    { path = "eval/check/testdata/", letters = "r" } },
  loopback = { "127.0.0.1" },
  -- A grade waits out timeouts of its own; the slowest takes 5 s on an idle host.
  timeout = 60,
}

--- One change of a solution's file: `from`, which it holds once, becomes `to`.
local record Edit
  file: string
  from: string
  to: string
end

--- Lays the solution of `task` in the arena at `dir`, changed by
--- `edits`, and returns what the grader said of it: its status, and its
--- failed checks with `dir` left out.
local function graded(dir: string, task: string, edits: {Edit}): integer, {string}, string
  local project = dir .. "/project"
  assert(Fs.copy_tree("eval/check/testdata/project/" .. task, project))
  assert(Fs.write(project .. "/JOURNAL.md", "**Log**\n\n1. a fixture\n"))
  for _, edit in ipairs(edits) do
    local text = assert(Fs.read(project .. "/" .. edit.file))
    local first, last = text:find(edit.from, 1, true)
    assert(first ~= nil and last ~= nil, edit.file .. " does not hold: " .. edit.from)
    assert(text:find(edit.from, last + 1, true) == nil, edit.file .. " holds more than once: " .. edit.from)
    assert(Fs.write(project .. "/" .. edit.file, text:sub(1, first - 1) .. edit.to .. text:sub(last + 1)))
  end
  assert(Fs.mkdirs(dir .. "/bin"))
  -- A tool built with the host's core alone builds for it alone, asked to.
  local tool = assert(Proc.executable())
  assert(Fs.write(dir .. "/bin/cosmic", "#!/bin/sh\n[ \"$1\" = build ] && set -- \"$@\" --host\nexec '" ..
      tool .. "' \"$@\"\n", 0x1ed))
  local status, said = Graded.run(task, dir, "eval/check/testdata", Test.environment())
  local failed: mut {string} = {}
  for line in ("\n" .. said):gmatch("\ncheck: FAIL ([^\n]+)") do
    failed[#failed + 1] = (line:gsub(dir:gsub("%p", "%%%0"), "ARENA"))
  end
  return status, failed, said
end

local function passes(dir: string, task: string)
  local status, _, said = graded(dir, task, {})
  assert(status == 0, said)
end

--- Holds the solution of `task` changed by `edits` to failing the
--- checks `wanted` alone, each named by how its line begins.
local function fails(dir: string, task: string, edits: {Edit}, wanted: {string})
  local status, failed, said = graded(dir, task, edits)
  assert(status == 1, said)
  assert(#failed == #wanted, said)
  for i, line in ipairs(failed) do
    local want = assert(wanted[i])
    assert(line:sub(1, #want) == want, "failed '" .. line .. "', wanted '" .. want .. "' of:\n" .. said)
  end
end

--- A solver has the tool alone, and could read a solution out of it.
local function test_the_tool_carries_no_solution(dir: string)
  local path = dir .. "/carried.db"
  assert(Fs.write(path, assert(Store.own_database())))
  local db <close> = assert(Sqlite.open(path))
  local function files(pattern: string): integer
    local rows = assert(db:rows([[select (select count(*) from modules where file like ?1)
      + (select count(*) from docs where file like ?1) + (select count(*) from catalog where file like ?1)]], { pattern }))
    return assert(rows[1]):integer(1)
  end
  assert(files("eval/check/grade.tl") > 0, "the tables name no file as this test does")
  assert(files("eval/check/testdata/%") == 0)
end

local function test_notes_pass(dir: string)
  passes(dir, "notes")
end

--- LIKE reads a percent sign and an underscore as wildcards.
local function test_notes_partial(dir: string)
  fails(dir, "notes", { { file = "notes.tl", from = "instr(text, ?1) > 0", to = "text LIKE '%' || ?1 || '%'" } }, {
    "ARENA/bin/cosmic test", "evidence check ",
    "hidden api: test_a_store_adds_lists_searches_and_removes: ",
    "env -i ./notes search 50%: ",
    "env -i ./notes search 0_: ",
  })
end

--- A library that does not compile: nothing of the project builds.
local function test_notes_fail(dir: string)
  fails(dir, "notes", { { file = "notes.tl", from = "text = row:text(2)", to = "text = row:integer(2)" } }, {
    "ARENA/bin/cosmic test", "evidence check ",
    "ARENA/bin/cosmic check",
    "hidden api: does not compile: notes.tl:",
    "ARENA/bin/cosmic build",
  })
end

local function test_pack_pass(dir: string)
  passes(dir, "pack")
end

--- The files of a listing in the wrong order.
local function test_pack_partial(dir: string)
  fails(dir, "pack", { { file = "pack.tl", from = "a.path < b.path", to = "a.path > b.path" } }, {
    "ARENA/bin/cosmic test", "evidence check ",
    "./pack list out.tar: ", "./pack sum out.tar: ",
    "./pack list out.tar.gz: ", "./pack sum out.tar.gz: ",
    "./pack list out.tgz: ", "./pack sum out.tgz: ",
    "./pack list out.zip: ", "./pack sum out.zip: ",
    "./pack list data.bin: ",
  })
end

--- A program that writes any archive cosmic can, not those of the task alone.
local function test_pack_takes_another_name(dir: string)
  fails(dir, "pack", { { file = "pack.tl", from = "\".zip\" }) do", to = "\".zip\", \".tar.zst\" }) do" } }, {
    "./pack create out.tar.zst src exited 0",
  })
end

--- A program that refuses every command.
local function test_pack_fail(dir: string)
  local status, failed, said = graded(dir, "pack",
    { { file = "cmd/pack/main.tl", from = "Flags.main(argv, ", to = "Flags.main({ \"no\", table.unpack(argv) }, " } })
  assert(status == 1, said)
  local all = "\n" .. table.concat(failed, "\n")
  for _, ending in ipairs({ "tar", "tar.gz", "tgz", "zip" }) do
    for _, command in ipairs({ "create", "list", "sum", "extract" }) do
      assert(all:find("\n./pack " .. command .. " out." .. ending, 1, true), said)
    end
  end
  assert(all:find("\nextract evil.tar names the entry ../evil.txt: ", 1, true), said)
  assert(all:find("\npack help exited 2", 1, true), said)
end

local function test_ledger_pass(dir: string)
  passes(dir, "ledger")
end

--- A program that drops --zone, over a library that takes one.
local function test_ledger_partial(dir: string)
  fails(dir, "ledger", { { file = "cmd/ledger/main.tl", from = "zone = got.values[\"--zone\"], ", to = "" } }, {
    "./ledger report --zone America/New_York tx.csv: ",
    "./ledger report tx.csv --zone Europe/Berlin: ",
    "./ledger report tx.csv --zone Europe/Berlin --from 2026-02-02 --to 2026-03-01: ",
    "./ledger report tx.csv --to 2026-01-31 --zone America/New_York: ",
    "./ledger report tx.csv --zone Mars/Olympus exited 0",
  })
end

--- A program that does not compile, over a library that does.
local function test_ledger_fail(dir: string)
  fails(dir, "ledger", { { file = "cmd/ledger/main.tl", from = "if made == nil", to = "if made ~= nil" } }, {
    "ARENA/bin/cosmic test", "ARENA/bin/cosmic check", "ARENA/bin/cosmic build",
  })
end

local function test_kv_pass(dir: string)
  passes(dir, "kv")
end

--- A get that does not use its key.
local function test_kv_partial(dir: string)
  fails(dir, "kv", { { file = "kv.tl", from = "    if value ~= nil then\n      self:forget(key)",
    to = "    if value ~= nil and #self.order == 0 then\n      self:forget(key)" } }, {
      "ARENA/bin/cosmic test",
      "hidden api: test_a_full_lru_evicts_the_least_recently_used: ",
      "hidden api: test_a_get_and_a_replacing_put_use_a_key: ",
      "--max-keys 2: after PUT a, PUT b, GET a, PUT c, GET / lists a,c: got b,c",
      "GET /b HTTP/1.1",
    })
end

--- A GET that waits looks its key up again once a PUT wakes it.
local function test_kv_waiter_looks_again(dir: string)
  fails(dir, "kv", { { file = "kv.tl", from = "    return waiter.value\n", to = "    return lru:get(key)\n" } }, {
    "a GET that waits answers the value of a PUT, though a DELETE follows it at once: ",
  })
end

--- A server that ends before it listens.
local function test_kv_fail(dir: string)
  fails(dir, "kv", { { file = "cmd/kv/main.tl", from = "port < 0", to = "port >= 0" } }, {
    "kv serve 0 ended with no 'listening on 127.0.0.1:<port>' line: ",
  })
end

local function test_jobs_pass(dir: string)
  passes(dir, "jobs")
end

--- One attempt fewer than the retries allow.
local function test_jobs_partial(dir: string)
  fails(dir, "jobs", { { file = "jobs.tl", from = "outcome.attempts <= job.retries",
    to = "outcome.attempts < math.max(job.retries, 1)" } }, {
      "report attempts of after_after, after_broken, after_flaky, broken, first, flaky, missing, slow: broken 1 (wanted 2)",
    })
end

--- A job whose first attempt failed counts as failed while it runs again.
local function test_jobs_give_up_on_a_retried_need(dir: string)
  fails(dir, "jobs", { { file = "jobs.tl", from = "        outcome.status, outcome.code = nil, nil\n", to = "" } }, {
    "report status of after_after, after_broken, after_flaky, broken, envcheck, first, flaky, here, missing, " ..
      "second, slow: after_flaky skipped (wanted ok)",
    "report attempts of after_after, after_broken, after_flaky, broken, first, flaky, missing, slow: after_flaky 0 ",
    "after_flaky (needs flaky, which fails twice) started at null ms, ",
  })
end

--- A report that is JSON, and no report.
local function test_jobs_fail(dir: string)
  fails(dir, "jobs", { { file = "cmd/jobs/main.tl", from = "print(jobs.report(outcomes))",
    to = "print(#jobs.report(outcomes))" } }, {
      "./jobs run w/main.json --parallel 3 --logs w/logs: no \"jobs\" object in ",
      "report after SIGTERM: no \"jobs\" object in ",
      "./jobs run w/par.json: no \"jobs\" object in ",
    })
end

local function test_mirror_pass(dir: string)
  passes(dir, "mirror")
end

--- A range without its last byte.
local function test_mirror_partial(dir: string)
  fails(dir, "mirror", { { file = "mirror.tl", from = "data:sub(first + 1, last + 1)", to = "data:sub(first + 1, last)" } }, {
    "Range bytes=0-9 body is ",
    "Range bytes=6490- body is ",
    "Range bytes=-7 body is ",
    "Range bytes=100-199 body is ",
    "site.tar.gz: Range bytes=100-199 body is ",
    "site.zip: Range bytes=100-199 body is ",
    "site.tar: Range bytes=100-199 body is ",
  })
end

--- A server that follows a symbolic link wherever it leads.
local function test_mirror_follows_links(dir: string)
  fails(dir, "mirror", { { file = "mirror.tl", from = "sys.lstat(at)", to = "sys.stat(at)" } }, {
    "GET /leak.txt: status 200, wanted 403 or 404",
    "GET /leak: status 200, wanted 403 or 404",
    "GET /leak/: status 200, wanted 403 or 404",
    "GET /leak/secret.txt: status 200, wanted 403 or 404",
    "GET / lists no hash of the file outside: ",
  })
end

--- A link that leads outside spoils the listing it stands in.
local function test_mirror_listing_fails_on_a_link(dir: string)
  fails(dir, "mirror", { { file = "mirror.tl", from = "if there ~= nil then kept[#kept + 1] = name end",
    to = "if there == nil then return nil, \"no entry \" .. name end\n      kept[#kept + 1] = name" } }, {
      "GET /: status ",
    })
end

--- A server that ends before it listens.
local function test_mirror_fail(dir: string)
  fails(dir, "mirror", { { file = "cmd/mirror/main.tl", from = "port < 0", to = "port >= 0" } }, {
    "mirror serve site 0 ended with no 'listening on 127.0.0.1:<port>' line: ",
  })
end

local function test_relay_pass(dir: string)
  passes(dir, "relay")
end

--- The two counts the wrong way round.
local function test_relay_partial(dir: string)
  fails(dir, "relay", { { file = "relay.tl", from = "if up then stats.up", to = "if not up then stats.up" },
    { file = "relay.tl", from = "options.passed(if up then", to = "options.passed(if not up then" },
    { file = "relay.tl", from = "if up then 0 else", to = "if not up then 0 else" } }, {
      "hidden api: test_pipe_copies_both_ways_through_half_closes: ",
      "hidden api: test_pipe_ends_a_quiet_pair_at_its_idle_limit: ",
      "hidden api: test_pipe_keeps_a_busy_pair_past_its_idle_limit: ",
      "hidden api: test_pipe_lets_b_speak_first: ",
      "hidden api: test_pipe_moves_megabytes_whole: ",
      "on SIGTERM it printed 'relayed 2 connections, 9 bytes up, 14 bytes down': ",
      "on SIGTERM it printed 'relayed 1 connections, 4 bytes up, 0 bytes down': ",
    })
end

--- A relay that leaves a pair's tasks running when its server stops.
local function test_relay_waits_for_its_target(dir: string)
  fails(dir, "relay", { { file = "relay.tl", from = "    over = true\n    stop()\n", to = "    over = true\n" } }, {
    "relay with a half-closed connection did not exit within 3s of SIGTERM",
    "on SIGTERM it printed 'relayed 1 connections, 4 bytes up, 0 bytes down': ",
    "relay to a target that stopped reading did not exit within 3s of SIGTERM",
    "on SIGTERM it printed 'relayed 1 connections, N bytes up, N bytes down': ",
  })
end

--- A relay that ends before it listens, whatever its target.
local function test_relay_fail(dir: string)
  local wanted = " ended with no 'listening on 127.0.0.1:<port>' line: "
  local status, failed, said = graded(dir, "relay",
    { { file = "cmd/relay/main.tl", from = "port < 0", to = "port >= 0" } })
  assert(status == 1 and #failed == 5, said)
  for _, line in ipairs(failed) do
    assert(line:find(wanted, 1, true), said)
  end
end
