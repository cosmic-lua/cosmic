--- Worked examples for [`cosmic.json.file`], shown by `cosmic docs` and run by
--- `cosmic test`.

local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local JsonFile = require("cosmic.json.file")

local Example = {} -- checked: literal_needs_type

--- One call reads a file, decodes it and reaches a part of it; a failure names the file.
function Example.read_object()
  local path = Fs.join(assert(Fs.mkdtemp("json-")), "trip.json")
  assert(Fs.write(path, '{"legs": {"out": {"km": 12}}}'))
  local out = JsonFile.read_object(path, { "legs", "out" })!
  assert(Json.integer_of(out["km"]) == 12)
  local _, why = JsonFile.read_array(path, { "legs" })
  assert(tostring(why):find("expected a JSON array, got object", 1, true) ~= nil and tostring(why):find(path, 1, true) ~= nil)
end

return Example -- checked: export_not_declared
