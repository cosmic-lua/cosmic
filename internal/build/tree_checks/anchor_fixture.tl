--- A module that anchors a name of the documentation, for the tests of the tree checks. Test support.

local record anchor_fixture
end

--- Returns the source of an anchor module `name` with one documented string field, `field`.
function anchor_fixture.source(name: string, field: string): string
  return table.concat({
    "--- Doc anchors.",
    "local record " .. name,
    "  --- what " .. field .. " means here",
    "  " .. field .. ": string",
    "end",
    "local value: " .. name .. " = { " .. field .. " = \"" .. field .. "\" }",
    "return value" }, "\n") .. "\n"
end

return anchor_fixture
