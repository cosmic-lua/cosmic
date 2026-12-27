--- The values that cross between JavaScript and cosmic: little-endian both ways, with no tags, since each side has the types that
--- [`js/types.tl`] read. `core.js` is the other end.

local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")

local record Wire
  --- What a call brings: `at` is where the next value begins.
  record Reader
    text: string
    mut at: integer
  end
end

--- The integers that a number of JavaScript holds end here, each way.
local MOST <const> = (1 << 53) - 1

local function past(value: number)
  error("the integer " .. tostring(value) .. " is past what a number of JavaScript holds")
end

--- What reads `text`, which begins with its length.
function Wire.reader(text: string): Wire.Reader
  return { text = text, at = 5 }
end

--- Raises unless all of the call was read: then the two sides count its values in the same way.
--- @entry the glue that [`js.glue`] writes
function Wire.finish(r: Wire.Reader)
  if r.at ~= #r.text + 1 then error("a call has more than what was read of it") end
end

function Wire.byte(r: Wire.Reader): integer
  local value = r.text:byte(r.at)
  if value == nil then error("a call is cut short") end
  r.at = r.at + 1
  return value
end

function Wire.count(r: Wire.Reader): integer
  local value <const>: integer = string.unpack("<I4", r.text, r.at)
  r.at = r.at + 4
  return value
end

function Wire.integer(r: Wire.Reader): integer
  local value <const>: integer = string.unpack("<i8", r.text, r.at)
  r.at = r.at + 8
  return value
end

function Wire.number(r: Wire.Reader): number
  local value <const>: number = string.unpack("<d", r.text, r.at)
  r.at = r.at + 8
  return value
end

function Wire.boolean(r: Wire.Reader): boolean
  return Wire.byte(r) ~= 0
end

--- The one value of a field that is `true` or absent.
--- @entry the glue that [`js.glue`] writes
function Wire.yes(r: Wire.Reader): true
  if not Wire.boolean(r) then error("want true") end
  return true
end

function Wire.string(r: Wire.Reader): string
  local length = Wire.count(r)
  local from = r.at
  r.at = from + length
  return r.text:sub(from, from + length - 1)
end

function Wire.put_byte(out: mut {string}, value: integer)
  out[#out + 1] = string.char(value)
end

function Wire.put_count(out: mut {string}, value: integer)
  out[#out + 1] = string.pack("<I4", value)
end

function Wire.put_integer(out: mut {string}, value: integer)
  out[#out + 1] = string.pack("<i8", value)
end

function Wire.put_number(out: mut {string}, value: number)
  if value is integer and (value > MOST or value < -MOST) then past(value) end
  out[#out + 1] = string.pack("<d", value)
end

function Wire.put_boolean(out: mut {string}, value: boolean)
  out[#out + 1] = if value then "\1" else "\0" end
end

function Wire.put_string(out: mut {string}, value: string)
  out[#out + 1] = string.pack("<I4", #value)
  out[#out + 1] = value
end

--- What a value of many forms is, in a byte before it. `core.js` has the same numbers.
local NULL <const>, INTEGER <const>, NUMBER <const>, TEXT <const>, BOOLEAN <const>, BYTES <const>, LIST <const>, OBJECT <const> = 0, 1, 2, 3, 4, 5, 6, 7

local GAPS <const>: Json.MembersOptions = { gaps = true }

--- A [`Json.Value`].
function Wire.json(r: Wire.Reader): Json.Value
  local form = Wire.byte(r)
  if form == INTEGER then return Wire.integer(r) end
  if form == NUMBER then return Wire.number(r) end
  if form == TEXT then return Wire.string(r) end
  if form == BOOLEAN then return Wire.boolean(r) end
  if form == LIST then
    local list: mut {Json.Value} = {}
    for _ = 1, Wire.count(r) do
      local value = Wire.json(r)
      list[#list + 1] = value
    end
    return Json.array(list)
  end
  if form == OBJECT then
    local object: mut {string: Json.Value} = {}
    for _ = 1, Wire.count(r) do
      local key = Wire.string(r)
      object[key] = Wire.json(r)
    end
    return object
  end
  return Json.null
end

function Wire.put_json(out: mut {string}, value: Json.Value)
  local list, object = Json.array_of(value), Json.object_of(value)
  if value is string then
    Wire.put_byte(out, TEXT)
    Wire.put_string(out, value)
  elseif value is boolean then
    Wire.put_byte(out, BOOLEAN)
    Wire.put_boolean(out, value)
  elseif value is integer then
    Wire.put_byte(out, INTEGER)
    Wire.put_integer(out, value)
  elseif value is number then
    Wire.put_byte(out, NUMBER)
    Wire.put_number(out, value)
  elseif list ~= nil then
    Wire.put_byte(out, LIST)
    -- A decoder of cosmic leaves out a null, so a list may have a gap.
    local extent = Json.members(list, GAPS).extent
    Wire.put_count(out, extent)
    for i = 1, extent do
      local one = list[i]
      if one == nil then Wire.put_byte(out, NULL) else Wire.put_json(out, one) end
    end
  elseif object ~= nil then
    Wire.put_byte(out, OBJECT)
    local count = 0
    for _ in pairs(object) do
      count = count + 1
    end
    Wire.put_count(out, count)
    for key, one in pairs(object) do
      Wire.put_string(out, key)
      Wire.put_json(out, one)
    end
  elseif value == Json.null then
    Wire.put_byte(out, NULL)
  else
    error("no value of JSON: " .. tostring(value))
  end
end

--- A [`Sqlite.Param`].
--- @entry the glue that [`js.glue`] writes
function Wire.param(r: Wire.Reader): Sqlite.Param
  local form = Wire.byte(r)
  if form == INTEGER then return Wire.integer(r) end
  if form == NUMBER then return Wire.number(r) end
  if form == TEXT then return Wire.string(r) end
  if form == BOOLEAN then return Wire.boolean(r) end
  if form == BYTES then return Sqlite.blob(Wire.string(r)) end
  return Sqlite.NULL
end

--- @entry the glue that [`js.glue`] writes
function Wire.put_row(out: mut {string}, row: Sqlite.Row)
  Wire.put_count(out, row:count())
  for at = 1, row:count() do
    local kind = row:kind(at)
    if kind == "integer" then
      Wire.put_byte(out, INTEGER)
      Wire.put_integer(out, row:integer(at))
    elseif kind == "number" then
      Wire.put_byte(out, NUMBER)
      Wire.put_number(out, row:number(at))
    elseif kind == "text" then
      Wire.put_byte(out, TEXT)
      Wire.put_string(out, row:text(at))
    elseif kind == "blob" then
      Wire.put_byte(out, BYTES)
      Wire.put_string(out, row:blob(at))
    else
      Wire.put_byte(out, NULL)
    end
  end
end

return Wire
