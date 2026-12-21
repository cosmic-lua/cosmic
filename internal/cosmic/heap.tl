--- A binary min-heap of timers, shared by [`cosmic.poll`]'s waits and [`cosmic.netstack`]'s connection timers. The
--- heap is a map by slot, 1 to a size its caller keeps, and `before(a, b)` says whether `a` comes out before `b`.

local record Heap
end

--- The item in slot `i` of `heap`, which holds one in every slot to its size.
local function at<T>(heap: {integer: T}, i: integer): T
  return (must(heap[i], "heap: an item in every slot to its size"))
end

--- Moves the item in slot `i` of `heap`, of `size` items, down until neither child comes before it.
function Heap.sift_down<T>(heap: mut {integer: T}, size: integer, i: integer, before: function(T, T): boolean)
  local item = at(heap, i)
  while true do
    local child = 2 * i
    if child > size then break end
    if child < size and before(at(heap, child + 1), at(heap, child)) then child = child + 1 end
    local below = at(heap, child)
    if not before(below, item) then break end
    heap[i] = below
    i = child
  end
  heap[i] = item
end

--- Puts `item` in `heap` as its `size`th item, `size` counting it.
function Heap.push<T>(heap: mut {integer: T}, size: integer, item: T, before: function(T, T): boolean)
  local i = size
  while i > 1 do
    local parent = i // 2
    local above = at(heap, parent)
    if not before(item, above) then break end
    heap[i] = above
    i = parent
  end
  heap[i] = item
end

--- Takes the first item off `heap` of `size` items, one or more, and returns it. The heap then holds `size - 1`.
function Heap.pop<T>(heap: mut {integer: T}, size: integer, before: function(T, T): boolean): T
  local top, last = at(heap, 1), at(heap, size)
  heap[size] = nil
  if size > 1 then
    heap[1] = last
    Heap.sift_down(heap, size - 1, 1, before)
  end
  return top
end

--- Makes `heap`'s slots 1 to `size`, in any order, a heap.
function Heap.make<T>(heap: mut {integer: T}, size: integer, before: function(T, T): boolean)
  for i = size // 2, 1, -1 do
    Heap.sift_down(heap, size, i, before)
  end
end

return Heap
