local Failures = require("internal.ci.failures")
local Fs = require("cosmic.fs")
local Unentered = require("internal.ci.unentered")

local function share(index: integer, count: integer, keys: {string}): Unentered.Share
  return { index = index, count = count, keys = keys }
end

--- A share's file is its `shard I/N` line, then a key a line.
local function test_a_shares_file_parses()
  local read = assert(Unentered.parse("shard 2/3\ncore/a.c:f\ncore/b.c:g\n"))
  assert(read.index == 2 and read.count == 3, tostring(read.index))
  assert(#read.keys == 2 and read.keys[2] == "core/b.c:g", read.keys[2])
  local empty = assert(Unentered.parse("shard 1/1\n"))
  assert(#empty.keys == 0)
  local none, why = Unentered.parse("core/a.c:f\n")
  assert(none == nil and why:find("shard I/N", 1, true) ~= nil, why)
end

--- A function every share left unentered is one no test entered; one any
--- share entered is not.
local function test_a_function_no_share_entered_is_found()
  local keys = assert(Unentered.join({
    share(1, 3, { "core/text.c:cosmic_open_text", "core/a.c:f" }),
    share(2, 3, { "core/text.c:cosmic_open_text" }),
    share(3, 3, { "core/a.c:f", "core/text.c:cosmic_open_text" }),
  }))
  assert(#keys == 1 and keys[1] == "core/text.c:cosmic_open_text", table.concat(keys, ","))
end

--- With a share missing, a second of one share, or shares of another
--- count, the join cannot tell.
local function test_a_join_that_cannot_tell_says_why()
  local _, missing = Unentered.join({ share(1, 3, {}), share(3, 3, {}) })
  assert(missing == "no list from share 2 of 3", missing)
  local _, twice = Unentered.join({ share(1, 2, {}), share(1, 2, {}) })
  assert(twice == "share 1 of 2 twice", twice)
  local _, counts = Unentered.join({ share(1, 2, {}), share(2, 3, {}) })
  assert(counts == "mismatched share counts: 2 and 3", counts)
  local _, none = Unentered.join({})
  assert(none == "no share wrote its list", none)
end

--- The command reads every suite's files: 1 and the function where no share
--- of one suite entered it, whatever another suite entered, 0 where every one
--- was entered in each.
local function test_the_command_fails_for_a_function_no_share_of_a_suite_entered()
  local dir = assert(Fs.mkdtemp("cosmic-unentered-test-"))
  assert(Unentered.command({ dir }) == 1, "no suite passes")
  for _, suite in ipairs({ "a", "b" }) do
    assert(Fs.mkdirs(dir .. "/" .. suite))
    assert(Fs.write(dir .. "/" .. suite .. "/share-1.txt", "shard 1/2\ncore/a.c:f\n"))
    assert(Fs.write(dir .. "/" .. suite .. "/share-2.txt", "shard 2/2\ncore/b.c:g\n"))
  end
  assert(Unentered.command({ dir }) == 0)
  assert(Fs.write(dir .. "/a/share-2.txt", "shard 2/2\ncore/a.c:f\ncore/b.c:g\n"))
  assert(Unentered.command({ dir }) == 1)
  assert(Fs.write(dir .. "/a/share-2.txt", "not a list\n"))
  assert(Unentered.command({ dir }) == 1)
  assert(Fs.remove(dir .. "/a/share-2.txt"))
  assert(Unentered.command({ dir }) == 1, "a suite with a share missing passes")
  assert(Unentered.command({}) == 2)
end

--- The finding is one internal/ci/train.tl knows for a test's, and an annotation in a job.
local function test_a_finding_is_said_to_the_train()
  local line = Unentered.finding("core/a.c:f", 3, false)
  assert(Failures.pick(line)[1] == line and line:find("core/a.c:f: a C function no test enters", 1, true) ~= nil, line)
  assert(Unentered.finding("core/a.c:f", 3, true) == "::error::" .. line)
end
