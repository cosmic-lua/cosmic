local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")
local shrink = require("internal.cosmic.fuzz_shrink")
local FuzzFixture = require("internal.build.fuzz_fixture")

local report = FuzzFixture.report

local function any_bytes(src: Fuzz.Source): string
  return Fuzz.bytes(src, 64)
end

local function test_a_property_that_holds_runs_every_iteration()
  local seen = { value = 0 }
  local n = Fuzz.run({
    name = "holds",
    iters = 20,
    gen = any_bytes,
    check = function(_input: string): boolean, string
      seen.value = seen.value + 1
      return true, ""
    end,
  })
  assert(n == 20 and seen.value == 20, ("ran %d, checked %d"):format(n, seen.value))
end

-- Any byte of 200 or more fails: the simplest failing input is that one
-- byte, alone.
local function test_a_failure_is_shrunk_to_its_simplest_input()
  local err = report({
    name = "no high bytes",
    iters = 200,
    gen = any_bytes,
    check = function(input: string): boolean, string
      if input:find("[\200-\255]") then return false, "a high byte" end
      return true, ""
    end,
  })
  assert(err:find("fuzz no high bytes: seed=1 iteration=%d+: a high byte"), err)
  assert(err:find("draws and 1 byte;", 1, true), err)
  assert(err:find("input (hex): c8\n", 1, true), err)
  assert(err:find("reproduce: FUZZ_CASE=no-high-bytes:", 1, true), err)
  assert(err:find("or FUZZ_SEED=1 FUZZ_ITERS=", 1, true), err)
end

local function test_a_seed_reaches_the_same_failure_every_time()
  local function first(): string
    return report({
      name = "short",
      iters = 100,
      gen = any_bytes,
      check = function(input: string): boolean, string
        return #input < 50, "long"
      end,
    })
  end
  assert(first() == first())
end

local function test_a_raise_fails_the_property_and_names_what_it_raised()
  local err = report({
    name = "raises",
    iters = 5,
    gen = any_bytes,
    check = function(_input: string): boolean, string
      error("the parser gave up", 0)
    end,
  })
  assert(err:find("raised: the parser gave up", 1, true), err)
  assert(err:find("to 1 draw and 0 bytes;", 1, true), err)
end

-- The budget shares the VM's one hook with coverage, which `cosmic test`
-- always collects: it must hold anyway, in a coroutine the check makes
-- too, and be disarmed once the run is over.
local function test_a_check_that_never_ends_spends_its_budget()
  local err = report({
    name = "spins",
    iters = 3,
    budget = 100000,
    gen = any_bytes,
    check = function(_input: string): boolean, string
      local co = coroutine.wrap(function()
        while true do end
      end)
      co()
      return true, ""
    end,
  })
  assert(err:find("spent its budget of 100000 VM instructions", 1, true), err)
  local total = 0
  for i = 1, 300000 do
    total = total + i
  end
  assert(total > 0)
end

-- A checked run's code spends instructions on its checks, which the
-- budget does not count: a run that defines the hook allows four times
-- the budget.
local function test_a_checked_run_allows_the_checks_their_instructions()
  local function property(): Fuzz.Property
    return {
      name = "spends",
      iters = 1,
      budget = 100000,
      gen = any_bytes,
      check = function(_input: string): boolean, string
        local total = 0
        for i = 1, 60000 do
          total = total + i
        end
        return total > 0, ""
      end,
    }
  end
  -- A checked run has the hook already: take it away, and give it back.
  local globals = _G as mut {string:any} -- checked: cast_refused, unchecked_binding
  local saved = globals["__cosmic_tc"]
  globals["__cosmic_tc"] = nil
  local unhooked_ok, unhooked_held, unhooked_why = pcall(Fuzz.replay, property(), "input")
  -- A hook that returns the values, as `select` does.
  globals["__cosmic_tc"] = select -- checked: overload_value
  local ok, hooked_held, hooked_why = pcall(Fuzz.replay, property(), "input")
  globals["__cosmic_tc"] = saved
  assert(unhooked_ok and unhooked_held == false and
      tostring(unhooked_why):find("spent its budget of 100000 VM instructions", 1, true) ~= nil, tostring(unhooked_why))
  assert(ok and hooked_held == true, tostring(hooked_why))
end

local function test_a_failing_input_is_kept_in_the_property_dir(tmp: string)
  local err = report({
    name = "keeps it",
    dir = tmp,
    iters = 50,
    gen = any_bytes,
    check = function(input: string): boolean, string
      return input:find("\0", 1, true) == nil, "a NUL"
    end,
  })
  local kept = tmp .. "/keeps-it.input"
  assert(err:find("kept at " .. kept, 1, true), err)
  assert(assert(Fs.read(kept)) == "\0")
  local held, why = Fuzz.replay({ name = "keeps it", gen = any_bytes,
    check = function(input: string): boolean, string
      return input:find("\0", 1, true) == nil, "a NUL"
    end }, "\0")
  assert(not held and why == "a NUL", why)
end

local function test_a_zero_budget_edit_count_leaves_the_sample()
  local src: Fuzz.Source = { int = function(_self: Fuzz.Source, min: integer, _max: integer): integer
    return min
  end }
  assert(Fuzz.mutate(src, "sample", 3) == "sample")
  assert(Fuzz.pick(src, { "a", "b" }) == "a")
  assert(Fuzz.bytes(src, 10) == "")
end

local function test_mutate_stays_deterministic_and_changes_its_sample()
  local changed = { value = 0 }
  local err = report({
    name = "mutates",
    iters = 100,
    gen = function(src: Fuzz.Source): string
      return Fuzz.mutate(src, "ustar\0" .. string.rep("0", 20), 4)
    end,
    check = function(input: string): boolean, string
      if input ~= "ustar\0" .. string.rep("0", 20) then changed.value = changed.value + 1 end
      return #input < 40, "grew"
    end,
  })
  assert(changed.value > 0)
  assert(err:find("grew", 1, true), err)
end

-- The shrinker alone: a list of draws fails while it holds a value of 7
-- or more, so the simplest failing list is that one value, alone.
local function test_shrink_cuts_and_lowers_draws()
  local function fails(values: {integer}): boolean, {shrink.Draw}
    local used: mut {shrink.Draw} = {}
    local failed = false
    for i, v in ipairs(values) do
      used[i] = { min = 0, max = 100, value = v }
      if v >= 7 then failed = true end
    end
    return failed, used
  end
  local draws: mut {shrink.Draw} = {}
  for i, v in ipairs({ 3, 90, 2, 55, 1 }) do
    draws[i] = { min = 0, max = 100, value = v }
  end
  local shrunk = shrink.shrink(draws, fails, 1000)
  local best, tries = shrunk.draws, shrunk.tries
  assert(#best == 1, ("%d draws"):format(#best))
  assert(Array.at(best, 1).value == 7, ("first %d"):format(Array.at(best, 1).value))
  assert(tries > 0 and tries <= 1000)
  local capped = shrink.shrink(draws, fails, 3).tries
  assert(capped == 3)
end

-- A costly property caps what FUZZ_ITERS may ask of it; a count the
-- property names itself stands. FUZZ_ITERS is set here above the cap and
-- below it, whatever the run set (CI sets 0).
local function test_max_iters_caps_the_count_but_not_a_named_one()
  local function holds(_input: string): boolean, string return true, "" end
  local record Ran
    mut capped: integer
    mut named: integer
  end
  for _, asked in ipairs({ 3, 7 }) do
    local ran: Ran = { capped = -1, named = -1 }
    assert(Env.with("FUZZ_ITERS", tostring(asked), function()
      ran.capped = Fuzz.run({ name = "capped", max_iters = 5, gen = any_bytes, check = holds })
      ran.named = Fuzz.run({ name = "named", iters = 9, max_iters = 5, gen = any_bytes, check = holds })
    end))
    assert(ran.capped == math.min(asked, 5), ("FUZZ_ITERS=%d ran %d"):format(asked, ran.capped))
    assert(ran.named == 9, "ran " .. tostring(ran.named))
  end
end

-- A costly property draws its share of what FUZZ_ITERS asks for, never fewer than the default 64 nor more than asked;
-- its report names a count that reaches the input that failed.
local function test_cost_divides_the_count_down_to_the_default()
  local function holds(_input: string): boolean, string return true, "" end
  for asked, want in pairs({ [0] = 0, [10] = 10, [64] = 64, [100] = 64, [300] = 75 }) do
    local record Ran
      mut count: integer
    end
    local ran: Ran = { count = -1 }
    assert(Env.with("FUZZ_ITERS", tostring(asked), function()
      ran.count = Fuzz.run({ name = "costly", cost = 4, gen = any_bytes, check = holds })
    end))
    assert(ran.count == want, ("FUZZ_ITERS=%d ran %d, want %d"):format(asked, ran.count, want))
  end
  local record Drawn
    mut count: integer
  end
  local drawn: Drawn = { count = 0 }
  local _, why = pcall(function()
    assert(Env.with("FUZZ_ITERS", "300", function()
      Fuzz.run({ name = "costly", cost = 4, gen = any_bytes, check = function(_input: string): boolean, string
        drawn.count = drawn.count + 1
        return drawn.count < 70, "the 70th"
      end })
    end))
  end)
  assert(tostring(why):find("FUZZ_ITERS=280", 1, true) ~= nil, tostring(why))
end

--- A count a check shares with the test that made it.
local record Tally
  mut value: integer
end

-- A property that costs more per input than its seconds allow stops
-- drawing once it has drawn the default 64, says so, and is held to the
-- inputs it drew; one inside its seconds draws them all.
local function test_seconds_bound_how_long_a_property_draws()
  local checked: Tally = { value = 0 }
  local function slow(_input: string): boolean, string
    checked.value = checked.value + 1
    local _, _ = Clock.sleep(Clock.ms(20))
    return true, ""
  end
  local n = Fuzz.run({ name = "slow", iters = 1000, seconds = 1, gen = any_bytes, check = slow })
  assert(n == 64 and checked.value == 64, ("drew %d, checked %d"):format(n, checked.value))
  local quick = Fuzz.run({ name = "quick", iters = 70, seconds = 600, gen = any_bytes,
    check = function(_input: string): boolean, string return true, "" end })
  assert(quick == 70, "ran " .. tostring(quick))
end

--- Runs a property whose check takes 100 ms of a held clock and fails an input that holds no 0, which takes far more
--- tries to shrink than its seconds allow: its report, how many checks it made and how long it took.
local function fails_slowly(seconds?: integer): string, integer, integer
  local checked: Tally = { value = 0 }
  local time <close> = Testing.hold()
  local ok, why = pcall(Fuzz.run, { name = "slow failure", iters = 1, seconds = seconds,
    gen = function(src: Fuzz.Source): string
      local out: mut {string} = {}
      for i = 1, 200 do
        out[i] = tostring(src:int(0, 1 << 30)) .. ";"
      end
      return table.concat(out)
    end,
    check = function(input: string): boolean, string
      checked.value = checked.value + 1
      local _, _ = Clock.sleep(Clock.ms(100))
      return (";" .. input):find(";0;", 1, true) ~= nil, "no 0 in it"
    end })
  assert(not ok)
  return tostring(why), checked.value, time:passed()
end

-- A failing check that takes a while is shrunk for a few seconds and no
-- longer, and the report holds the smallest input so far.
local function test_shrinking_a_slow_check_stops_in_time_and_reports()
  local said, checks, took = fails_slowly(0)
  assert(said:find("no 0 in it", 1, true) ~= nil and said:find("FUZZ_CASE=slow-failure:", 1, true) ~= nil, said)
  assert(said:find("shrunk in %d+ tries, stopped after 3 s from 200 draws") ~= nil, said)
  -- 3 s of shrinking, after the check that failed and its repeat, and before the check of what is reported.
  assert(checks == 33 and took == Clock.ms(3300), tostring(checks))
end

-- Where the property's seconds to draw in last longer, shrinking stops
-- when they are over, and is given no such time of its own.
local function test_shrinking_stops_when_the_seconds_of_the_property_are_over()
  local said, checks, took = fails_slowly(7)
  assert(said:find("stopped after 6 s from 200 draws", 1, true) ~= nil, said)
  assert(checks == 71 and took == Clock.ms(7100), tostring(checks))
end

-- The labels a bounded run must reach are counted over the inputs it
-- drew, not over those it was asked for.
local function test_a_run_stopped_by_its_seconds_holds_its_shares_to_what_it_drew()
  local reached: Tally = { value = 0 }
  local n = Fuzz.run({ name = "stopped shares", iters = 100000, seconds = 1, gen = any_bytes,
    requires = { "all" }, shares = { all = 1 },
    check = function(_input: string): boolean, string
      reached.value = reached.value + 1
      Fuzz.label("all")
      local _, _ = Clock.sleep(Clock.ms(20))
      return true, ""
    end })
  assert(n == reached.value and n >= 64 and n < 100000, "drew " .. tostring(n))
end

-- A generator that goes on until a draw is not the low end of its range
-- never ends on the cut-short list a candidate of shrinking replays: the
-- candidate is dropped, as one that no longer fails, and the failure is
-- reported as it would be for a generator that stops at the low end.
local function test_a_generator_that_never_ends_on_a_cut_list_does_not_stop_the_shrinking()
  local err = report({
    name = "unending",
    iters = 200,
    budget = 200000,
    gen = function(src: Fuzz.Source): string
      local out: mut {string} = { "x" }
      while src:int(1, 3) == 1 do out[#out + 1] = "x" end
      return table.concat(out)
    end,
    check = function(input: string): boolean, string
      return #input < 2, "two or more"
    end,
  })
  assert(err:find("fuzz unending: seed=1 iteration=", 1, true) and err:find("two or more", 1, true), err)
  assert(err:find("shrunk in ", 1, true), err)
end

-- A corpus is checked before anything is drawn: an input kept there
-- fails the run whatever the seed would draw, and one that holds is
-- checked and passed over.
local function test_a_corpus_input_is_checked_before_any_draw(tmp: string)
  local corpus = tmp .. "/corpus"
  assert(Fs.mkdirs(corpus))
  assert(Fs.write(corpus .. "/a.input", "fine"))
  assert(Fs.write(corpus .. "/README", "not an input!"))
  local checked: mut {string} = {}
  local function no_bang(input: string): boolean, string
    checked[#checked + 1] = input
    return input:find("!", 1, true) == nil, "a bang"
  end
  local n = Fuzz.run({ name = "corpus holds", corpus = corpus, iters = 3,
    gen = function(_src: Fuzz.Source): string return "drawn" end, check = no_bang })
  assert(n == 3 and checked[1] == "fine" and #checked == 4, ("%d checked"):format(#checked))
  assert(Fs.write(corpus .. "/b.input", "bang!"))
  local err = report({ name = "corpus fails", corpus = corpus, dir = tmp, iters = 3,
    gen = function(_src: Fuzz.Source): string return "drawn" end, check = no_bang })
  assert(assert(Fs.read(tmp .. "/corpus-fails.input")) == "bang!")
  assert(err:find("fuzz corpus fails: corpus input " .. corpus .. "/b.input: a bang", 1, true), err)
  assert(err:find("input (hex, 5 bytes): 62616e6721", 1, true), err)
end

-- The inputs a property is checked on are a value another body can use:
-- its corpus, in name order, then the very inputs a run draws.
local function test_inputs_are_the_corpus_then_what_a_run_draws(tmp: string)
  local corpus = tmp .. "/corpus"
  assert(Fs.mkdirs(corpus))
  assert(Fs.write(corpus .. "/b.input", "second"))
  assert(Fs.write(corpus .. "/a.input", "first"))
  assert(Fs.write(corpus .. "/README", "not an input"))
  local checked: mut {string} = {}
  local p: Fuzz.Property = { name = "inputs", corpus = corpus, iters = 5, gen = any_bytes,
    check = function(input: string): boolean, string
      checked[#checked + 1] = input
      return true, ""
    end }
  assert(Fuzz.run(p) == 5)
  local inputs = Fuzz.inputs(Fuzz.target(p), 5)
  assert(#inputs == 7 and inputs[1] == "first" and inputs[2] == "second", ("%d inputs"):format(#inputs))
  for i, input in ipairs(checked) do
    assert(inputs[i] == input, ("input %d differs"):format(i))
  end
  local other = Fuzz.inputs(Fuzz.target(p), 5, 99)
  assert(#other == 7 and other[3] ~= inputs[3], "another seed draws other inputs")
  local none = Fuzz.inputs(Fuzz.target({ name = "no corpus", corpus = tmp .. "/absent", gen = any_bytes,
    check = function(_input: string): boolean, string return true, "" end }), 0)
  assert(#none == 0, "no corpus and no draws are no inputs")
end

-- A target of several properties checks each in order, and says so of the inputs: a body that wants one property's
-- inputs names that one.
local function test_a_target_of_several_properties_checks_each_in_order(tmp: string)
  local order: mut {string} = {}
  local function property(name: string): Fuzz.Property
    return { name = name, iters = 3, gen = any_bytes, check = function(_: string): boolean, string
      if order[#order] ~= name then order[#order + 1] = name end
      return true, ""
    end }
  end
  local target = Fuzz.targets({ property("first"), property("second") })
  assert(Fuzz.run_target(target, tmp) == 6)
  assert(#order == 2 and order[1] == "first" and order[2] == "second", table.concat(order, ","))
  Test.raises(function() local _ = Fuzz.targets({}) end, "Fuzz.targets takes at least one property")
  Test.raises(function() local _ = Fuzz.inputs(target, 1) end, "takes a target of one property, and this holds 2")
  Test.raises(function() local _ = Fuzz.run_target({ property = property("old") }, tmp) end,
    "made by Fuzz.target(property) or Fuzz.targets(properties)")
end

-- A report says where to keep the shrunk input so it stays fixed: the
-- property's corpus, under a name its bytes decide.
local function test_a_report_says_how_to_keep_the_input(tmp: string)
  local err = report({
    name = "keep me",
    dir = tmp,
    iters = 50,
    gen = any_bytes,
    check = function(input: string): boolean, string
      return input:find("\0", 1, true) == nil, "a NUL"
    end,
  })
  assert(err:find("mkdir -p testdata/fuzz/keep-me && cp " .. tmp .. "/keep-me.input " ..
      "testdata/fuzz/keep-me/6e340b9cffb37a98.input", 1, true), err)
end

--- Where the directory is under `FUZZ_DIR_GOES`, which goes when the test ends (a worker's own tmpfs), the report says
--- the kept path went with it and shows up to 4096 bytes of the input: there it is all that is left.
local function test_a_report_whose_directory_goes_shows_the_input_it_kept(tmp: string)
  local gone, stays = tmp .. "/gone", tmp .. "/stays"
  assert(Fs.mkdirs(gone .. "/sub"))
  assert(Fs.mkdirs(stays))
  --- The report of a property whose one input is `n` bytes, kept in `dir`, which always fails.
  local function failing(n: integer, dir: string): string
    local p: Fuzz.Property = {
      name = "goes",
      iters = 1,
      dir = dir,
      gen = function(src: Fuzz.Source): string
        return string.rep("a", n) .. string.char(src:int(0, 0))
      end,
      check = function(_input: string): boolean, string return false, "never" end,
    }
    local text = ""
    assert(Env.with("FUZZ_DIR_GOES", gone, function()
      local ok, raised = pcall(Fuzz.run, p)
      assert(not ok, "the property held")
      text = tostring(raised)
    end))
    return text
  end
  local err = failing(1000, gone)
  assert(err:find("kept at " .. gone .. "/goes.input, which went when the test ended", 1, true), err)
  assert(err:find(string.rep("61", 1000) .. "00", 1, true), err)
  assert(err:find("write the input above to testdata/fuzz/goes/", 1, true), err)
  assert(not err:find("mkdir -p", 1, true), err)
  -- Past 4096 bytes the report holds its head, and says how to keep the rest.
  local long = failing(5000, gone .. "/sub")
  assert(long:find(string.rep("61", 4096) .. "...", 1, true), long)
  assert(long:find("COSMIC_TEST_SANDBOX=0", 1, true), long)
  -- A directory beside it stays: the report names its path to copy.
  local beside = failing(10, stays)
  assert(not beside:find("went when", 1, true), beside)
  assert(beside:find("mkdir -p testdata/fuzz/goes && cp " .. stays .. "/goes.input", 1, true), beside)
end

-- Labels count what the drawn inputs reached; a required label no input
-- reached fails the run, and one some input reached lets it pass. The
-- kept input is removed on that failure, since it is no failing input.
local function test_a_required_label_no_input_reached_fails_the_run(tmp: string)
  local function check(input: string): boolean, string
    Fuzz.label("checked")
    if #input > 1000 then Fuzz.label("long") end
    return true, ""
  end
  local n = Fuzz.run({ name = "labelled", iters = 64, gen = any_bytes, check = check,
    requires = { "checked" } })
  assert(n == 64)
  local err = report({ name = "never long", dir = tmp, iters = 64, gen = any_bytes, check = check,
    requires = { "checked", "long" } })
  assert(err == 'fuzz never long: seed=1: no input of 64 reached "long", which the ' ..
      "property requires: its inputs do not exercise what it is meant to", err)
  assert(not assert(Fs.status(tmp .. "/never-long.input")).exists)
end

-- A label the property requires a share of fails a run in which fewer
-- inputs reached it, though some did, and passes one in which enough did.
local function test_a_label_under_its_required_share_fails_the_run(tmp: string)
  local function check(input: string): boolean, string
    if #input % 4 == 0 then Fuzz.label("a quarter") end
    return true, ""
  end
  local n = Fuzz.run({ name = "enough", iters = 64, gen = any_bytes, check = check,
    shares = { ["a quarter"] = 0.1 } })
  assert(n == 64)
  local err = report({ name = "too rare", dir = tmp, iters = 64, gen = any_bytes, check = check,
    shares = { ["a quarter"] = 0.6 } })
  assert(err:find('^fuzz too rare: seed=1: %d+ inputs of 64 reached "a quarter", under the share of 0.6 ' ..
      "the property requires: its inputs exercise it too rarely$"), err)
  assert(not assert(Fs.status(tmp .. "/too-rare.input")).exists)
end

-- A share outside (0, 1], NaN among them, is refused before anything is
-- drawn, as a floor that would always or never hold.
local function test_a_share_outside_zero_to_one_is_refused()
  for _, share in ipairs({ 0.0, -0.5, 1.5, 0 / 0 }) do
    local err = report({ name = "bad share", iters = 64, gen = any_bytes,
      check = function(_input: string): boolean, string error("drawn") end,
      shares = { x = share } })
    assert(err:find('^fuzz bad share: the share of "x" is .+, not in %(0, 1%]$'), err)
  end
end

-- A count the property names itself is a whole run: `requires` holds of
-- it however few inputs it draws. (Only FUZZ_ITERS below the default,
-- what reproducing one failure asks for, lets it go.)
local function test_a_named_count_holds_requires()
  local err = report({ name = "short", iters = 3, gen = any_bytes,
    check = function(_input: string): boolean, string return true, "" end,
    requires = { "never" } })
  assert(err:find('no input of 3 reached "never"', 1, true), err)
end

-- A check that runs a property of its own leaves the enclosing run's
-- labels counting: the inner run's are its own.
local function test_a_nested_run_keeps_the_enclosing_labels()
  local n = Fuzz.run({ name = "outer", iters = 64, gen = any_bytes,
    check = function(_input: string): boolean, string
      Fuzz.run({ name = "inner", iters = 2, gen = any_bytes,
        check = function(_i: string): boolean, string
          Fuzz.label("inner")
          return true, ""
        end })
      Fuzz.label("outer")
      return true, ""
    end,
    requires = { "outer" } })
  assert(n == 64)
  local err = report({ name = "outer only", iters = 64, gen = any_bytes,
    check = function(_input: string): boolean, string
      Fuzz.run({ name = "inner", iters = 1, gen = any_bytes,
        check = function(_i: string): boolean, string
          Fuzz.label("inner")
          return true, ""
        end })
      return true, ""
    end,
    requires = { "inner" } })
  assert(err:find('reached "inner"', 1, true), err)
end

-- A label outside a run's drawn inputs -- in a replay, or no run at all
-- -- counts nothing and does not raise.
local function test_a_label_outside_a_run_does_nothing()
  Fuzz.label("stray")
  local held = Fuzz.replay({ name = "replayed", gen = any_bytes,
    check = function(_input: string): boolean, string
      Fuzz.label("stray")
      return true, ""
    end }, "x")
  assert(held)
end

-- A report names its input's own case, and a run given that case checks
-- that one input -- the one that failed -- and nothing else: not the
-- other iterations, not another property, not a corpus.
local function test_a_case_checks_the_one_input_it_names(tmp: string)
  local seen: mut {string} = {}
  local function no_nul(input: string): boolean, string
    seen[#seen + 1] = input
    return input:find("\0", 1, true) == nil, "a NUL"
  end
  local err = report({ name = "one case", iters = 200, gen = any_bytes, check = no_nul })
  local case = assert(err:match("reproduce: FUZZ_CASE=(%S+)"), err)
  local first: string?
  for _, input in ipairs(seen) do
    if input:find("\0", 1, true) then
      first = input
      break
    end
  end
  seen = {}
  local again = report({ name = "one case", iters = 200, gen = any_bytes, check = no_nul, case = case })
  assert(seen[1] == first, "the case drew another input")
  assert(again:find("fuzz one case: FUZZ_CASE=" .. case .. ": a NUL", 1, true), again)
  local corpus = tmp .. "/corpus"
  assert(Fs.mkdirs(corpus))
  assert(Fs.write(corpus .. "/a.input", "\0"))
  seen = {}
  local n = Fuzz.run({ name = "another", corpus = corpus, gen = any_bytes, check = no_nul, case = case })
  assert(n == 0 and #seen == 0, ("checked %d"):format(#seen))
end

local function test_a_case_that_is_not_one_raises()
  for _, case in ipairs({ "p:x", " p:5", "a:b:5", ":5", "p:5 " }) do
    local ok, err = pcall(Fuzz.run, { name = "p", gen = any_bytes, case = case,
      check = function(_input: string): boolean, string return true, "" end })
    assert(not ok and tostring(err):find(("FUZZ_CASE=%q is not <property>:<case seed>"):format(case),
      1, true) ~= nil, case .. ": " .. tostring(err))
  end
end

-- A check that fails an input once and then holds for it depends on
-- something beside the input: the report says so rather than shrinking.
local function test_a_check_that_fails_once_is_reported_flaky()
  local failed = { value = false }
  local err = report({ name = "once", iters = 5, gen = any_bytes,
    check = function(_input: string): boolean, string
      if failed.value == true then return true, "" end
      failed.value = true
      return false, "the first time"
    end })
  assert(err:find("fuzz once: seed=1 iteration=1: flaky: failed (the first time), then held " ..
      "when the same input was checked again", 1, true), err)
  assert(not err:find("shrunk", 1, true), err)
end

-- A shrunk input that failed while shrinking and holds when checked
-- again is not reported as the smallest: the input that first failed
-- is, and the report says why.
local function test_a_shrunk_input_that_then_holds_is_named_flaky()
  local seen_alone = { value = false }
  local err = report({ name = "shrunk once", iters = 200, gen = any_bytes,
    check = function(input: string): boolean, string
      if input == "\200" then
        if seen_alone.value == true then return true, "" end
        seen_alone.value = true
        return false, "a high byte"
      end
      return input:find("[\200-\255]") == nil, "a high byte"
    end })
  assert(err:find("flaky: the shrunk input held when checked again", 1, true), err)
  assert(not err:find("input (hex): 80\n", 1, true), err)
end

-- Elements drawn after a `more` draw each are cut from the middle of a
-- collection by shrinking: what fails is two elements in order, and the
-- simplest failing input is those two, alone.
local function test_shrinking_cuts_elements_from_the_middle()
  local err = report({ name = "in order", iters = 300,
    gen = function(src: Fuzz.Source): string
      local parts: mut {string} = {}
      while Fuzz.more(src, #parts, 40) do
        parts[#parts + 1] = Fuzz.pick(src, { "a", "b", "c", "d" }) .. string.char(src:int(0, 9) + 48)
      end
      return table.concat(parts)
    end,
    check = function(input: string): boolean, string
      return input:find("b%d.*d%d") == nil, "b before d"
    end })
  assert(err:find("input (hex): 62306430\n", 1, true), err)
end
