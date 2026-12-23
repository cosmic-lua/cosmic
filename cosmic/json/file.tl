--- JSON files: a file's value, or a part of it, in one call. [`cosmic.json`] reads and writes the text, and touches no
--- file.
---
---     local legs = JsonFile.read_object("trip.json", { "legs" })!
--- @public

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")

local record JsonFile
end

--- What JSON calls `value`, for a wrong-shape message.
local function kind(value: Json.Value): string
  if value == Json.null then return "null" end
  if Json.as_number(value) ~= nil then return "number" end
  if type(value) == "table" then
    return if Json.is_array(value) then "array" else "object" end
  end
  return type(value)
end

-- JsonFile.read, its failure: the file `path` decoded, at `steps` where given.
local function read_value(path: string, steps?: Json.Steps): Json.Value?, Failure?
  local text, why = Fs.read(path)
  if text == nil then return nil, why end
  local value, bad = Json.decode(text)
  if value == nil then return nil, Failure.within(bad, path) end
  if steps == nil then return value, nil end
  local got, missing = Json.get(value, steps)
  if got == nil then return nil, Failure.within(missing, path) end
  return got, nil
end

--- The JSON file `path` as a value, or the value at `steps` inside it, as [`Json.get`] reaches it: one call in place of
--- [`Fs.read`], [`Json.decode`] and [`Json.get`]. nil and a [`Failure`] where the file cannot be read, is not JSON or
--- has nothing at `steps`; its message names the file. [`JsonFile.read_object`] and [`JsonFile.read_array`] narrow what it
--- reads, and each takes `!` (`JsonFile.read_object(path)!`); a value that may be `false` does not, so bind this one's
--- values: `local name, why = JsonFile.read("package.json", { "name" })`.
function JsonFile.read(path: string, steps?: Json.Steps): (Json.Value) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  return got
end

--- [`JsonFile.read`] where the value must be an object: its members. nil and a [`Failure`] where it is not one.
---
---     for name, leg in pairs(JsonFile.read_object("trip.json", { "legs" })!) do print(name) end
function JsonFile.read_object(path: string, steps?: Json.Steps): ({string: Json.Value}) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  local object = Json.object_of(got)
  if object == nil then
    return nil, Failure.mismatch("expected a JSON object, got " .. kind(got), path)
  end
  return object
end

--- [`JsonFile.read`] where the value must be an array: its items. nil and a [`Failure`] where it is not one.
function JsonFile.read_array(path: string, steps?: Json.Steps): ({Json.Value}) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  local array = Json.array_of(got)
  if array == nil then
    return nil, Failure.mismatch("expected a JSON array, got " .. kind(got), path)
  end
  return array
end

return JsonFile
