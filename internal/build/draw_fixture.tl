--- Integers that look random and are the same on every host. Test support.

local record draw_fixture
end

--- Returns a generator of integers in [1, n] that produces the same sequence for a given `seed` on every host.
function draw_fixture.drawer(seed: integer): function(integer): integer
  local state = seed
  return function(n: integer): integer
    state = (state * 1103515245 + 12345) % 2147483648
    return (state // 65536) % n + 1
  end
end

return draw_fixture
