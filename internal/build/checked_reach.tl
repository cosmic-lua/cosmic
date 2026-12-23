--- Which modules of a tree a checked run (`cosmic test --check-types`) compiles with its checks: those the tests it chose
--- may load. Such a run compiles apart from the build, so the first over cosmic's tree compiled two thousand modules
--- again to run the tests of one, which load a few dozen.

local AnalysisSchema = require("internal.build.analysis_schema")
local type importer = require("internal.build.importer")
local type Sqlite = require("cosmic.sqlite")
local test_inputs = require("internal.build.test_inputs")
local test_key = require("internal.build.test_key")

local type Module = importer.Module

local record checked_reach
end

--- The modules of `modules`, every module of the tree staged in `db`, that a worker of one of `chosen` may load, by
--- path: its import closure ([`test_inputs.modules`]), with what it requires for a type alone, which nothing tells apart
--- before the tree is compiled. What a declaration requires is read from its text as a test's key reads it, so that no
--- closure of a key holds a module this leaves out. Nil, with no trouble, where one of `chosen` reads the projection (it declares `store`):
--- it may load any module, and is keyed by all of them.
function checked_reach.of(db: Sqlite.Handle, modules: {Module}, chosen: {Module}): {string:boolean}?, string
  for _, m in ipairs(chosen) do
    local inputs = m.inputs
    if inputs ~= nil and inputs.store then return nil, "" end
  end
  local rows, trouble = db:rows("SELECT path, file, source FROM inputs WHERE " .. AnalysisSchema.declaration("kind"))
  if rows == nil then return nil, tostring(trouble) end
  local files: mut {string:string} = {}
  local sources: mut {string:string} = {}
  for _, row in ipairs(rows) do
    files[row:text(1)], sources[row:text(1)] = row:text(2), row:text(3)
  end
  local declared = test_key.modules_of_declarations(sources)
  local by_path: mut {string:Module} = {}
  for _, m in ipairs(modules) do
    by_path[m.path] = m
  end
  local out: mut {string:boolean} = {}
  for _, m in ipairs(chosen) do
    for _, name in ipairs(test_inputs.modules(m, by_path, files, nil, declared)) do
      out[name] = true
    end
  end
  return out, ""
end

return checked_reach
