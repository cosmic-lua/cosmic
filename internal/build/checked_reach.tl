--- Finds the modules in a tree that a checked run (`cosmic test --check-types`) compiles with checks: those that the
--- chosen tests may load. Because a checked run compiles separately from the build, limiting compilation avoids
--- recompiling two thousand modules in cosmic's tree to run one module's tests, which load a few dozen.

local AnalysisSchema = require("lang.analysis_schema")
local type importer = require("internal.build.importer")
local type Sqlite = require("cosmic.sqlite")
local test_inputs = require("internal.build.test_inputs")
local test_key = require("internal.build.test_key")

local type Module = importer.Module

local record checked_reach
end

--- Returns the paths of modules in `modules` (every module of the tree staged in `db`) that a worker for `chosen` may
--- load. This is the import closure ([`test_inputs.modules`]), including type-only requires, which cannot be
--- separated before the tree is compiled. Requirements of declarations are read from their text the same way a test
--- key reads them, so no key closure contains a module that this leaves out. Returns nil with no error if any module
--- in `chosen` reads the projection (declares `store`), because it may load any module and is keyed by all of them.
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
