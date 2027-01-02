local Map = require("cosmic.map")

local function test_sorted_keys_orders_the_keys_by_their_bytes()
  assert(table.concat(Map.sorted_keys({ pear = 1, fig = 2, Zoe = 3, apple = 4 }), " ") == "Zoe apple fig pear")
end

local function test_sorted_keys_of_an_empty_map_is_an_empty_array()
  local none: {string: integer} = {}
  assert(#Map.sorted_keys(none) == 0)
end

local function test_sorted_keys_keeps_a_key_whose_value_is_false()
  assert(table.concat(Map.sorted_keys({ no = false, yes = true }), " ") == "no yes")
end

local function test_a_change_of_a_copy_leaves_the_map_as_it_was()
  local ages: {string: integer} = { wren = 3, ada = 36 }
  local copy = Map.copy(ages)
  assert(copy["wren"] == 3 and copy["ada"] == 36)
  copy["wren"] = nil
  copy["bo"] = 7
  assert(ages["wren"] == 3)
  assert(ages["bo"] == nil)
end

local function test_a_copy_keeps_keys_of_any_kind_and_a_false_value()
  local sizes: {integer: boolean} = { [3] = false, [40] = true }
  local copy = Map.copy(sizes)
  assert(copy[3] == false and copy[40] == true)
end

local function test_a_copy_holds_the_same_values()
  local inner: {integer} = { 1 }
  local copy = Map.copy({ held = inner })
  assert(copy["held"] == inner)
end
