--- What `cosmic fix` keeps of a Teal file it found laid out ([`internal.build.fix.laid`]): a result is held for the same
--- dialect and text and the same code alone, and the code is the formatter's whole closure.
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local check_memo = require("internal.build.check_memo")
local fanout = require("internal.build.compile_fanout")
local laid = require("internal.build.fix.laid")
local type Landed = require("internal.build.landed")
local landed_fixture = require("internal.build.landed_fixture")

--- The sources of the formatter, which one test looks for.
Test.policy{
  grants = {
    { path = "internal/", letters = "r" },
    { path = "cosmic/", letters = "r" },
    { path = "lang/", letters = "r" },
  },
}

--- Whether `kept` holds that `source`, of `dialect`, is laid out as it stands.
local function held(kept: laid.Kept, dialect: string, source: string): boolean
  return check_memo.get(kept.memo, "laid", check_memo.key(kept.salt, dialect, source)) == "U"
end

--- A run over a memo of its own.
local function begun(): laid.Kept
  local db = assert(Sqlite.memory())
  return assert(laid.begin(db, "salt"))
end

--- A file laid out is kept and is not formatted again; one the formatter changes or refuses is not kept.
local function test_only_a_file_found_laid_out_is_kept()
  local kept = begun()
  assert(laid.format(kept, "local x = 1\n", "a.tl").text == "local x = 1\n")
  assert(held(kept, "tl", "local x = 1\n"))
  local changed = laid.format(kept, "local   x=1\n", "a.tl")
  assert(changed.text == "local x = 1\n")
  assert(not held(kept, "tl", "local   x=1\n"), "a file that was laid out was kept as it was")
  local refused = laid.format(kept, "local = \n", "a.tl")
  assert(refused.text == nil and refused.kind == "syntax")
  assert(not held(kept, "tl", "local = \n"))
  -- Without a memo the result is the formatter's.
  assert(laid.format(nil, "local   x=1\n", "a.tl").text == "local x = 1\n")
end

--- A hit is settled without the formatter: a memo that holds a text laid out badly says that it is laid out,
--- which only a memo can say. The result is of the dialect and the text it was kept for.
local function test_a_hit_is_answered_from_the_memo_for_the_same_dialect_and_text_alone()
  local kept = begun()
  local source = "local record  R\nend\n"
  check_memo.put(kept.memo, "laid", check_memo.key(kept.salt, "tl", source), "U")
  assert(laid.format(kept, source, "a.tl").text == source)
  assert(laid.format(kept, source, "b.tl").text == source, "an answer is of the text, not the name")
  assert(laid.format(kept, source, "a.d.tl").text == "local record R\nend\n", "a declaration file got a program's answer")
  assert(laid.format(kept, "local record  S\nend\n", "a.tl").text == "local record S\nend\n",
    "a changed text got its old one's answer")
end

local function test_an_answer_of_other_code_is_not_held()
  local db = assert(Sqlite.memory())
  local first = assert(laid.begin(db, "one"))
  assert(laid.format(first, "x = 1\n", "a.tl").text == "x = 1\n")
  laid.finish(first, false)
  local same = assert(laid.begin(db, "one"))
  assert(held(same, "tl", "x = 1\n"))
  laid.finish(same, false)
  local other = assert(laid.begin(db, "two"))
  assert(not held(other, "tl", "x = 1\n"), "an answer of other code was held")
  laid.finish(other, false)
end

--- The formatter's code is named by its closure: the salt is the same for the same code, and the closure holds what
--- lays a file out.
local function test_the_salt_is_the_same_for_the_same_code_and_the_closure_is_the_formatters()
  local names: mut {string: boolean} = {}
  for _, name in ipairs(Store.closure({ "internal.build.fix.format" })) do
    names[name] = true
  end
  for _, name in ipairs({ "internal.build.fix.layout", "internal.build.fix.equiv", "internal.build.fix.breaks", "internal.build.fix.roles", "internal.build.fix.trivia",
      "lang.lexer", "lang.parser" }) do
    assert(names[name] == true, name .. " is not loaded by the formatter, so the salt would not name it")
  end
  local db = assert(Sqlite.memory())
  local first = laid.begin(db)
  if first == nil then
    Test.skip("this binary has no identity to name the code by")
  end
  local other = assert(Sqlite.memory())
  local second = assert(laid.begin(other))
  assert(#second.salt == 64, second.salt)
  assert(assert(first).salt == second.salt, "the salt of one code moved")
end

--- What the last 8 whole runs did not use goes (internal/build/check_memo_test.tl); what one of them used stays.
local function test_a_whole_run_drops_what_it_did_not_use()
  local db = assert(Sqlite.memory())
  local first = assert(laid.begin(db, "salt"))
  laid.format(first, "a = 1\n", "a.tl")
  laid.format(first, "b = 1\n", "b.tl")
  laid.finish(first, true)
  for _ = 1, 8 do
    local run = assert(laid.begin(db, "salt"))
    assert(held(run, "tl", "a = 1\n"))
    laid.finish(run, true)
  end
  local third = assert(laid.begin(db, "salt"))
  assert(held(third, "tl", "a = 1\n"))
  assert(not held(third, "tl", "b = 1\n"), "an answer no run used was kept")
  laid.finish(third, false)
  assert(check_memo.get(db, "laid", check_memo.key("salt", "tl", "a = 1\n")) == "U")
end

--- A fan formats in copies of the process the files the memo does not hold, and keeps those found laid out alone:
--- the run's own format of each is then a look-up, and a file not laid out is left for the run to format.
local function test_a_fan_keeps_the_files_its_copies_found_laid_out()
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  local least, meminfo = fanout.least, fanout.meminfo
  fanout.least = 2
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local kept = begun()
  local files: mut {{string}} = {}
  for index = 1, 8 do
    files[#files + 1] = { "a" .. tostring(index) .. ".tl", "local x" .. tostring(index) .. " = 1\n" }
  end
  files[#files + 1] = { "unlaid.tl", "local   y=1\n" }
  files[#files + 1] = { "refused.tl", "local = \n" }
  local answered = laid.fan(kept, files)
  fanout.least, fanout.meminfo = least, meminfo
  assert(answered == #files, "the copies answered " .. tostring(answered))
  assert(laid.known(kept, "local x1 = 1\n", "a1.tl") and not laid.known(kept, "local   y=1\n", "unlaid.tl"))
  for index = 1, 8 do
    assert(held(kept, "tl", "local x" .. tostring(index) .. " = 1\n"), "a file laid out was not kept")
  end
  assert(not held(kept, "tl", "local   y=1\n") and not held(kept, "tl", "local = \n"), "a file not laid out was kept")
  -- What the memo holds already is not formatted again.
  assert(laid.fan(kept, { assert(files[1]), assert(files[2]), assert(files[3]) }) == 0,
    "a file the memo holds was formatted again")
end

--- A C file found laid out is kept apart from Teal's, under the C layout's own salt: a hit asks no layout, and a file
--- the layout changes or refuses is laid out again each time.
local function test_a_c_file_found_laid_out_is_kept_apart_from_teal()
  local db = assert(Sqlite.memory())
  local kept = assert(laid.begin_c(db, "c salt"))
  local asked = 0
  local function as_it_stands(source: string): string?, string
    asked = asked + 1
    return source, ""
  end
  local function refusing(_: string): string?, string
    asked = asked + 1
    return nil, "refused"
  end
  assert(laid.lay_out_c(kept, "int x;\n", as_it_stands) == "int x;\n" and asked == 1)
  assert(laid.lay_out_c(kept, "int x;\n", refusing) == "int x;\n" and asked == 1, "a hit asked the layout")
  local out, why = laid.lay_out_c(kept, "int  y;\n", refusing)
  assert(out == nil and why == "refused" and asked == 2)
  assert(laid.lay_out_c(kept, "int  y;\n", refusing) == nil and asked == 3, "a refusal was kept")
  -- Teal's memo holds no C answer, nor another salt's.
  assert(not held(kept, "c", "int x;\n"), "a C answer was kept as Teal's")
  laid.finish(kept, false)
  local other = assert(laid.begin_c(db, "other salt"))
  assert(laid.lay_out_c(other, "int x;\n", refusing) == nil, "an answer of other code was held")
  laid.finish(other, false)
  -- Without a memo the result is the layout's.
  assert(laid.lay_out_c(nil, "int x;\n", refusing) == nil)
end

--- A file that holds what it held where main's checks ran is laid out, unformatted, and a file changed since is not; where
--- the formatter changed since, or few files are due, none is taken for laid out.
local function test_a_file_main_checked_is_laid_out_and_no_other(tmp: string)
  local source = landed_fixture.new()
  source:hold_code(tmp, { "internal.build.fix.format" })
  local files: mut {{string}} = {}
  for i = 1, fanout.least do
    -- Not laid out, so only the base can say that it is.
    local name, text = "file" .. tostring(i) .. ".tl", "local   x = " .. tostring(i) .. "\n"
    source:hold(tmp, name, text)
    files[i] = { name, text }
  end
  local changed = "local   changed = 1\n"
  assert(Fs.write(tmp .. "/file1.tl", changed))
  files[1] = { "file1.tl", changed }
  local kept = begun()
  assert(laid.settle(kept, files, function(): Landed? return source:landed(tmp) end) == fanout.least - 1)
  assert(held(kept, "tl", "local   x = 2\n"))
  assert(not held(kept, "tl", changed), "a file changed since the base was taken for laid out")

  assert(laid.settle(begun(), { files[2]! }, function(): Landed? return source:landed(tmp) end) == 0)
  assert(Fs.write(tmp .. "/internal/build/fix/layout.tl", "-- changed\n"))
  assert(laid.settle(begun(), files, function(): Landed? return source:landed(tmp) end) == 0,
    "a file was taken for laid out by a formatter that has changed")
end

--- Every module the formatter loads or names a type of is a file of this tree by its name: one that were not would have
--- every file laid out again, and nothing would say so.
local function test_the_formatters_code_is_found_in_this_tree()
  local source = landed_fixture.new()
  source.agrees = true
  assert(assert(source:landed(assert(Fs.absolute(".")))):runs({ "internal.build.fix.format" }))
end
