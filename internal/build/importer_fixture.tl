--- Test support shared by internal/build/importer_test.tl and internal/build/importer_store_test.tl for compiling a
--- staged fixture tree.

local importer = require("internal.build.importer")
local work = require("internal.build.work")

local record importer_fixture
end

--- Stages and compiles one fixture run. Reopening the same root keeps its working database, which lets a test
--- exercise the real warm cache. Returns the importer's result, or nil and an error message if compiling fails.
function importer_fixture.compile_fixture(root: string): importer.Result?, string
  local handle, open_trouble = work.open(root)
  if handle == nil then
    return nil, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, { own = false })
  if staged == nil then
    local _, _ = work.close(handle)
    return nil, stage_trouble
  end
  local result, compile_trouble = importer.compile(handle,
    "declaration-cache-test")
  local _, _ = work.close(handle)
  -- The checker continues past a refused module and records it in `refused`, which counts as a failed compile for
  -- these tests.
  if result ~= nil and #result.refused > 0 then
    return nil, table.concat(result.refused, "\n")
  end
  if result == nil then
    return nil, compile_trouble
  end
  return result, ""
end

return importer_fixture
