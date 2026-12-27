local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local TreeMarkers = require("internal.ci.tree_markers")

--- The sources the fixtures edit.
Test.policy{
  grants = {
    { path = "internal/build/fix/init.tl", letters = "r" },
    { path = "internal/build/identity.tl", letters = "r" },
    { path = "cmd/cosmic/docs.tl", letters = "r" },
    { path = "cmd/cosmic/test.tl", letters = "r" },
  },
}

--- Each line a fixture edits the tree at is a whole line of its file, once: a move or a rename of one fails here, not
--- in the fixture in CI.
local function test_each_fixture_marker_is_a_line_of_the_tree_once()
  local missing: mut {string} = {}
  for _, marker in ipairs(TreeMarkers.all) do
    local text = assert(Fs.read(marker.path))
    local count = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      if line == marker.line then count = count + 1 end
    end
    if count ~= 1 then
      missing[#missing + 1] = marker.path .. " holds `" .. marker.line .. "` " .. tostring(count) .. " times, want 1"
    end
  end
  assert(#missing == 0, "update internal/ci/tree_markers.tl and its fixture: " .. table.concat(missing, "; "))
end
