--- Small operations on maps: a copy, and the keys in order when they are strings. [`cosmic.array`]
--- copies an array.
---
--- `pairs` visits a map in no fixed order, which changes from run to run. A loop whose order shows (text that is
--- written, a digest, the first of several errors) goes over [`Map.sorted_keys`]:
---
---     local ages = { wren = 3, ada = 36 }
---     for _, name in ipairs(Map.sorted_keys(ages)) do
---       print(name, ages[name])
---     end
--- @computes

local record Map
end

--- Returns the keys of `map` in a new array, sorted by their bytes.
function Map.sorted_keys<V>(map: {string: V}): mut {string}
  local keys: mut {string} = {}
  for key in pairs(map) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  return keys
end

--- Returns a new map of the keys and values of `map`, for a caller that will change it. The values themselves are not
--- copied.
function Map.copy<K is Key, V>(map: {K: V}): mut {K: V}
  local out: mut {K: V} = {}
  for key, value in pairs(map) do
    out[key] = value
  end
  return out
end

return Map
