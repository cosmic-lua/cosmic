local Heap = require("internal.cosmic.heap")
local Rand = require("cosmic.rand")

local function less(a: integer, b: integer): boolean
  return a < b
end

--- Pops every item of `heap`, of `size` items, in order.
local function drained(heap: mut {integer: integer}, size: integer): {integer}
  local out: mut {integer} = {}
  for n = size, 1, -1 do
    out[#out + 1] = Heap.pop(heap, n, less)
  end
  assert(next(heap) == nil, "a drained heap holds nothing")
  return out
end

local function sorted(items: {integer}): {integer}
  local copy: mut {integer} = {}
  for i, item in ipairs(items) do
    copy[i] = item
  end
  table.sort(copy)
  return copy
end

local function same(a: {integer}, b: {integer}): boolean
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function test_pushed_items_pop_in_order_repeats_too()
  local draw = Rand.new(7)
  for size = 1, 40 do
    local heap: mut {integer: integer} = {}
    local items: mut {integer} = {}
    for n = 1, size do
      local item = draw:int(1, 10)
      items[n] = item
      Heap.push(heap, n, item, less)
    end
    assert(same(drained(heap, size), sorted(items)), "size " .. tostring(size))
  end
end

local function test_make_turns_any_order_into_a_heap()
  local draw = Rand.new(11)
  for size = 1, 40 do
    local heap: mut {integer: integer} = {}
    local items: mut {integer} = {}
    for n = 1, size do
      local item = draw:int(1, 100)
      items[n] = item
      heap[n] = item
    end
    Heap.make(heap, size, less)
    assert(same(drained(heap, size), sorted(items)), "size " .. tostring(size))
  end
end

local function test_pushes_between_pops_keep_the_order()
  local heap: mut {integer: integer} = {}
  local size = 0
  for _, item in ipairs({ 5, 3, 8 }) do
    size = size + 1
    Heap.push(heap, size, item, less)
  end
  assert(Heap.pop(heap, size, less) == 3)
  size = size - 1
  size = size + 1
  Heap.push(heap, size, 1, less)
  assert(same(drained(heap, size), { 1, 5, 8 }))
end
