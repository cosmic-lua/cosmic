--- Test support for checking whether text holds what a test looks for.

local record text_fixture
end

--- Returns true if `text` is not nil and contains `needle`.
function text_fixture.holds(text: string?, needle: string): boolean
  return text ~= nil and text:find(needle, 1, true) ~= nil
end

return text_fixture
