--- Values a test puts where the checker knows no type: a field of a module's table that a test stands in for, or of a
--- value whose data is untrusted. A parameter declared `any` takes any value, where an assignment is refused. Test support.

local record untyped_fixture
end

--- Puts `value` in `map` under `key`.
function untyped_fixture.put(map: mut {string: any}, key: string, value: any)
  map[key] = value
end

--- `value`, as untrusted data.
function untyped_fixture.value(value: any): any
  return value
end

return untyped_fixture
