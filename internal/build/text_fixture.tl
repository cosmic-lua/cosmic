--- Whether a text holds what a test looks for. Test support.

local record text_fixture
end

--- Whether `text` is there and holds `needle`.
function text_fixture.holds(text: string?, needle: string): boolean
  return text ~= nil and text:find(needle, 1, true) ~= nil
end

return text_fixture
