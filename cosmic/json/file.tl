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

--- Returns the JSON type name of `value` for type-mismatch messages.
local function kind(value: Json.Value): string
  if value == Json.null then return "null" end
  if Json.as_number(value) ~= nil then return "number" end
  if type(value) == "table" then
    return if Json.is_array(value) then "array" else "object" end
  end
  return type(value)
end

-- Reads and decodes `path`, navigating to `steps` if given, or returns nil and a failure.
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

--- Reads and decodes the JSON file `path`, or the value at `steps` inside it via [`Json.get`]. This combines
--- [`Fs.read`], [`Json.decode`] and [`Json.get`] into one call. Returns nil and a [`Failure`] naming the file if
--- `path` cannot be read, is not valid JSON, or has nothing at `steps`. [`JsonFile.read_object`] and
--- [`JsonFile.read_array`] narrow the result and work with `!` (`JsonFile.read_object(path)!`). Because this function
--- can return `false`, bind both return values instead:
--- `local name, why = JsonFile.read("package.json", { "name" })`.
function JsonFile.read(path: string, steps?: Json.Steps): (Json.Value) | (nil, Failure)
  local got, why = read_value(path, steps)
  if got == nil then return nil, why! end
  return got
end

--- Like [`JsonFile.read`], but requires the value to be an object and returns its members. Returns nil and a
--- [`Failure`] if it is not an object.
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

--- Like [`JsonFile.read`], but requires the value to be an array and returns its items. Returns nil and a [`Failure`]
--- if it is not an array.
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
