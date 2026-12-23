--- Tests of the facts and the lengths of arrays a flow state holds ([`lang.flow`]), on the states themselves:
--- [`lang.check_flow_test`] has the programs they decide.
local Flow = require("lang.flow")
local Test = require("cosmic.test")
local Types = require("lang.types")

Test.policy{}

local store = Types.new()

--- `f` with the place `key` narrowed to a boolean, which was declared an integer.
local function narrowed(f: Flow.State, key: string): Flow.State
  return Flow.narrow(f, key, store.boolean, store.integer)
end

local function test_forget_lengths_takes_the_lengths_away_again_on_a_state_changed_after_the_first_call()
  local known = Flow.know_length(Flow.start(), "1", 2, store.boolean, store.integer)
  assert(Flow.knows_length(known, "1", 2))
  local once = Flow.forget_lengths(known)
  assert(not Flow.knows_length(once, "1", 1) and not Flow.knows_length(once, "1", 2))
  -- A fact of a length gained after the first call is gone at the second, on the state the call returned or another.
  local again = Flow.know_length(narrowed(once, "2.a"), "3", 1, store.boolean, store.integer)
  assert(Flow.knows_length(again, "3", 1))
  local twice = Flow.forget_lengths(again)
  assert(not Flow.knows_length(twice, "3", 1))
  assert(Flow.get(twice, "2.a") ~= nil, "a fact of a field is not of a length")
  assert(Flow.forget_lengths(twice) == twice, "a state with none is answered as it is")
  -- The state that was given is not written to: the call before it, on it, leaves it as it was.
  assert(Flow.knows_length(again, "3", 1))
  assert(Flow.knows_length(known, "1", 2))
end

local function test_forget_lengths_after_assignments_and_joins_that_drop_some_of_the_lengths()
  local both = Flow.know_length(Flow.know_length(narrowed(Flow.start(), "4.a"), "5", 2, store.boolean, store.integer),
    "6", 1, store.boolean, store.integer)
  -- An assignment to the array takes its facts away; the facts of the other array are still lengths to forget.
  local assigned = Flow.assign(both, 5, nil)
  assert(not Flow.knows_length(assigned, "5", 1) and Flow.knows_length(assigned, "6", 1))
  assert(not Flow.knows_length(Flow.forget_lengths(assigned), "6", 1))
  -- A join keeps the lengths both edges hold, and the result forgets them as a state of its own.
  local other = Flow.know_length(narrowed(Flow.start(), "4.a"), "6", 1, store.boolean, store.integer)
  local joined = Flow.join(both, other, function(a)
    return a
  end, function()
    return false
  end)
  assert(Flow.knows_length(joined, "6", 1) and not Flow.knows_length(joined, "5", 1))
  local forgot = Flow.forget_lengths(joined)
  assert(not Flow.knows_length(forgot, "6", 1) and Flow.get(forgot, "4.a") ~= nil)
  -- A function made at the point does not inherit the lengths, and the state before it still has them.
  assert(not Flow.knows_length(Flow.enter(both, nil), "6", 1) and Flow.knows_length(both, "6", 1))
  -- A state with no fact at all, and one whose last fact of a length an assignment took, are returned as they are.
  local last = Flow.assign(Flow.know_length(Flow.start(), "7", 1, store.boolean, store.integer), 7, nil)
  assert(Flow.forget_lengths(last) == last)
end

local function test_a_state_of_many_narrowed_places_keeps_each_fact_and_shares_the_states_before_it()
  local states: mut {Flow.State} = { Flow.start() }
  for i = 1, 100 do
    local next_state = narrowed(states[#states]!, "1.f" .. tostring(i))
    states[#states + 1] = next_state
  end
  local last = states[#states]!
  for i = 1, 100 do
    assert(Flow.fact(last, "1.f" .. tostring(i)) ~= nil, "the fact of field " .. tostring(i))
  end
  -- Each state before it holds the facts up to its own, and none after: no narrowing wrote to it.
  local middle = states[51]!
  assert(Flow.fact(middle, "1.f50") ~= nil and Flow.fact(middle, "1.f51") == nil)
  assert(Flow.has_facts(middle) and not Flow.has_facts(states[1]!))
  -- A place narrowed again holds the newer type, and its state counts it once.
  local again = Flow.narrow(last, "1.f7", store.string, store.integer)
  assert(Flow.fact(again, "1.f7")!.type == store.string and Flow.fact(last, "1.f7")!.type == store.boolean)
  assert(again.facts.count == 100)
  -- A place narrowed back to its declared type has no fact, and the others stay.
  local back = Flow.narrow(again, "1.f7", store.integer, store.integer)
  assert(Flow.fact(back, "1.f7") == nil and Flow.fact(back, "1.f8") ~= nil and back.facts.count == 99)
  -- An assignment takes every path from the local away.
  assert(not Flow.has_facts(Flow.assign(last, 1, nil)))
end

local function test_an_assignment_takes_away_the_facts_of_its_local_from_a_merged_level_and_none_of_another()
  -- A field of local 1 first, then many of local 2: the first fact ends up merged into the oldest level, whose roots
  -- must still name local 1.
  local f = narrowed(Flow.start(), "1.a")
  for i = 1, 40 do
    f = narrowed(f, "2.f" .. tostring(i))
  end
  assert(Flow.get(f, "1.a") ~= nil)
  local assigned = Flow.assign(f, 1, nil)
  assert(Flow.get(assigned, "1.a") == nil, "the fact of the assigned local is gone")
  assert(Flow.get(assigned, "2.f1") ~= nil and Flow.get(assigned, "2.f40") ~= nil, "the other local's facts stay")
  -- A local no level names is answered with the state as it is, and walks none of the facts.
  local before = Flow.visits()
  assert(Flow.assign(f, 3, nil) == f)
  assert(Flow.visits() - before < 40, "a local with no facts walks the levels, not the facts")
  -- A local whose id is a prefix of another's (1 and 12) is told apart from it.
  local g = narrowed(narrowed(Flow.start(), "12.b"), "2.c")
  assert(Flow.assign(g, 1, nil) == g)
  assert(Flow.get(Flow.assign(g, 12, nil), "12.b") == nil)
end

local function test_an_assignment_takes_away_a_fact_that_two_levels_hold_and_shares_the_levels_that_hold_none()
  local f = narrowed(Flow.start(), "1")
  for i = 1, 40 do
    f = narrowed(f, "2.f" .. tostring(i))
  end
  -- Local 1 is in the oldest level, and narrowed again in the newest: both go, and it is counted once.
  local again = Flow.narrow(f, "1", store.string, store.integer)
  assert(again.facts.count == 41 and #again.facts.levels > 1)
  local assigned = Flow.assign(again, 1, nil)
  assert(Flow.fact(assigned, "1") == nil and assigned.facts.count == 40 and assigned.paths == 40)
  -- Narrowed once more, it is in the newest level alone: the others are the very tables they were.
  local newest = Flow.assign(narrowed(assigned, "1"), 1, nil)
  assert(newest.facts.levels[1] == assigned.facts.levels[1] and Flow.same(newest, assigned))
end

--- Takes facts of a few locals and of their fields away and gives them at random, and holds the state to a table of what
--- it should have, each level to at least twice the size of the next, and their roots to the places in them.
local function test_facts_given_and_taken_at_random_are_those_a_plain_table_holds()
  local seed = 7
  local function pick(n: integer): integer
    seed = (seed * 1103515245 + 12345) % 2147483648
    return (seed // 65536) % n + 1
  end
  local f = Flow.start()
  local model: mut {string: Types.Type} = {}
  local function forget(root: integer)
    for k in pairs(model) do
      if Flow.root(k) == root then
        model[k] = nil
      end
    end
  end
  for _ = 1, 3000 do
    local root = pick(6)
    local key = if pick(4) == 1 then tostring(root) else tostring(root) .. ".f" .. tostring(pick(12)) end
    local step = pick(20)
    if step == 1 then
      f = Flow.assign(f, root, nil)
      forget(root)
    elseif step == 2 then
      f = Flow.enter(f, { [root] = true })
      forget(root)
    elseif step <= 5 then
      f = Flow.narrow(f, key, store.integer, store.integer)
      model[key] = nil
    else
      local to = if pick(2) == 1 then store.boolean else store.string end
      f = Flow.narrow(f, key, to, store.integer)
      model[key] = to
    end
    local count, paths = 0, 0
    for k, held in pairs(model) do
      assert(Flow.fact(f, k)!.type == held, k)
      count = count + 1
      if k:find(".", 1, true) ~= nil then
        paths = paths + 1
      end
    end
    assert(f.facts.count == count and f.paths == paths)
    local facts = f.facts
    for i, level in ipairs(facts.levels) do
      local size = 0
      for k in pairs(level) do
        assert(model[k] ~= nil and facts.roots[i]![Flow.root(k)] == true, k)
        size = size + 1
      end
      assert(size > 0 and size == facts.sizes[i] and (i == 1 or facts.sizes[i - 1]! >= 2 * size))
    end
  end
end

local function test_a_removal_of_many_facts_walks_no_more_for_each_where_there_are_more()
  -- Half of the facts are of local 1, whose first is in the oldest level.
  local function walked(n: integer): number
    local f = Flow.start()
    for i = 1, n do
      f = narrowed(f, tostring(i % 2 + 1) .. ".f" .. tostring(i))
    end
    local before = Flow.visits()
    local left = Flow.assign(f, 1, nil)
    assert(left.facts.count == n - n // 2)
    return (Flow.visits() - before) / n
  end
  local few, many = walked(255), walked(4095)
  assert(many < few * 1.2, ("%.2f facts walked for each of 4095, %.2f of 255"):format(many, few))
end

local function test_two_locals_narrowed_before_many_places_are_assigned_in_turn_without_a_walk_of_them_all()
  local f = Flow.start()
  for i = 1, 500 do
    f = narrowed(f, "1.f" .. tostring(i))
  end
  f = narrowed(narrowed(f, "2"), "3")
  for i = 501, 1000 do
    f = narrowed(f, "1.f" .. tostring(i))
  end
  -- The first round takes both from the oldest level, which has their facts no more.
  local before = 0
  for round = 1, 21 do
    if round == 2 then
      before = Flow.visits()
    end
    for _, id in ipairs({ 2, 3 }) do
      f = narrowed(Flow.assign(f, id, nil), tostring(id))
    end
  end
  local each = (Flow.visits() - before) / 40
  assert(f.facts.count == 1002 and each < 100, ("%.1f facts walked for each assignment"):format(each))
end

local function test_a_join_keeps_the_places_both_edges_hold_whichever_holds_fewer()
  local base = narrowed(narrowed(Flow.start(), "1.a"), "1.b")
  local many = base
  for i = 1, 40 do
    many = narrowed(many, "1.f" .. tostring(i))
  end
  local few = narrowed(base, "2")
  local function same_type(a: Types.Type): Types.Type
    return a
  end
  local function never(): boolean
    return false
  end
  for _, joined in ipairs({ Flow.join(many, few, same_type, never), Flow.join(few, many, same_type, never) }) do
    assert(joined.facts.count == 2 and Flow.fact(joined, "1.a") ~= nil and Flow.fact(joined, "1.b") ~= nil)
    assert(Flow.fact(joined, "1.f1") == nil and Flow.fact(joined, "2") == nil and joined.paths == 2)
    assert(Flow.same(joined, base))
  end
  -- Edges that share their facts join to them, the paths counted as they were.
  local twin = Flow.know_length(many, "3", 1, store.boolean, store.integer)
  local shared = Flow.join(many, twin, same_type, never)
  assert(shared.facts == many.facts and shared.paths == many.paths)
end
