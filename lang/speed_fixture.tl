--- Work of a known cost, for the tests of [`lang.speed`] and [`lang.cpu_time`].
local record Work
  linear: function(n: integer): function()
  quadratic: function(n: integer): function()
end

--- Returns a function whose work costs about `n` steps.
function Work.linear(n: integer): function()
  return function()
    local sum = 0
    for i = 1, n do
      sum = sum + i % 7
    end
    assert(sum >= 0)
  end
end

--- Returns a function whose work costs about `n` squared steps.
function Work.quadratic(n: integer): function()
  return function()
    local sum = 0
    for i = 1, n do
      for j = 1, n do
        sum = sum + (i + j) % 7
      end
    end
    assert(sum >= 0)
  end
end

return Work
