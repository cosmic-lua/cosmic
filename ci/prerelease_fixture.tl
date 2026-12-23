--- What the tests of the prerelease jobs answer for GitHub. Test support.

local record prerelease_fixture
end

--- GitHub's list of workflow runs, each of `...` one run's JSON.
function prerelease_fixture.runs(...: string): string
  local items: mut {string} = {}
  for _, item in ipairs({ ... }) do
    items[#items + 1] = item
  end
  return '{"workflow_runs":[' .. table.concat(items, ",") .. "]}"
end

return prerelease_fixture
