--- Comparisons of lists of strings. Test support.

local record string_list_fixture
end

--- Whether `got` and `want` hold the same strings in the same order.
--- @param got the list under test
--- @param want the list it should be
--- @return whether they are equal
function string_list_fixture.same(got: {string}, want: {string}): boolean
  if #got ~= #want then return false end
  for i = 1, #want do
    if got[i] ~= want[i] then return false end
  end
  return true
end

--- Checks that `got` and `want` hold the same strings in the same order, saying both where they do not.
function string_list_fixture.check_same(got: {string}, want: {string})
  local a, b = table.concat(got, "\n"), table.concat(want, "\n")
  assert(a == b, "got:\n" .. a .. "\nwant:\n" .. b)
end

return string_list_fixture
