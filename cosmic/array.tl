--- Small operations on arrays: a read that raises when the element is missing, a copy and a
--- search. [`cosmic.map`] copies a map.
---
--- `xs[i]` is `T?` because indexing past either end gives nil, and `xs[i] or 0`
--- turns that nil into a wrong value that nothing reports. When `for i = 1, #xs do` cannot prove the index is in
--- bounds (a computed index, or a loop that calls a function or changes the array), [`Array.at`] reads the element or
--- raises with the index and the length in the message.
---
---     local third = Array.at({ 10, 20, 30 }, 3) -- 30
---     local ranks = Array.copy({ 10, 20, 30 })
---     ranks[#ranks + 1] = 40
---     print(Array.contains(ranks, 40)) -- true
--- @computes

local record Array
end

--- Returns the element of `xs` at `i`, counted from 1. Use this for an index the caller has already bounded (a
--- computed offset or a length read first). The result is an element, not an optional, and a miss raises where it is
--- made. Raises, blaming its caller, when `i` is 0, negative or past `#xs`. That is a bug in the caller's bound, not
--- a condition to handle. A function that must handle a missing index returns `xs[i]` itself (a `T?`) or its own
--- `nil, why`.
function Array.at<T>(xs: {T}, i: integer): T
  local element = xs[i]
  if element == nil then
    if #xs == 0 then
      error(("array: at(%d) reads an empty array"):format(i), 2)
    end
    error(("array: at(%d) is outside the array of %d (1 to %d)"):format(i, #xs, #xs), 2)
  end
  return element
end

--- Returns a new array of the elements of `xs`, in order, for a caller that will change it. The elements themselves
--- are not copied.
function Array.copy<T>(xs: {T}): mut {T}
  local out: mut {T} = {}
  for i, x in ipairs(xs) do
    out[i] = x
  end
  return out
end

--- Reports whether an element of `xs` equals `wanted` by `==`. It reads the array from the start, so a caller that
--- asks often keeps a set (`{string: boolean}`) instead.
function Array.contains<T>(xs: {T}, wanted: T): boolean
  for _, x in ipairs(xs) do
    if x == wanted then
      return true
    end
  end
  return false
end

return Array
