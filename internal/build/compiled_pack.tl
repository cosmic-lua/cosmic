--- A pack: one file with programs that [`internal.build.standalone`] compiled, for a machine that would otherwise compile them at
--- their first run. `cosmic compile --pack` writes it, and a run of a file reads it where `COSMIC_COMPILED` names it.
---
--- The first line names the cosmic that compiled the programs, by its boot hash, because no other one can use them. A line for
--- each compiled module follows, sorted, with its key in the compile cache and its size in bytes. After an empty line comes the
--- Lua of all modules, in the same order. A run reads only these lines and the modules that it needs.

local Fs = require("cosmic.fs")
local Env = require("cosmic.env")

local record compiled_pack
  --- An open pack.
  record Pack
    file: Fs.File
    path: string
    --- Where the Lua of each key begins in the file, and its size.
    places: {string: {integer}}
  end
end

--- How a pack begins.
local HEAD <const> = "cosmic compiled programs "
--- How much of a pack is read at once to find its lines, in bytes. That is enough for about 100 modules.
local PART <const> = 8192

--- Returns the pack of `lua`, the compiled modules by their keys, for the cosmic with the boot hash `boot`.
function compiled_pack.text(boot: string, lua: {string: string}): string
  local keys: mut {string} = {}
  for key in pairs(lua) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local lines: mut {string} = { HEAD .. boot }
  local data: mut {string} = {}
  for i, key in ipairs(keys) do
    local code = assert(lua[key])
    lines[#lines + 1] = key .. " " .. tostring(#code)
    data[i] = code
  end
  return table.concat(lines, "\n") .. "\n\n" .. table.concat(data)
end

--- Returns the lines of the pack `file` with the empty one, so the Lua begins after them. Returns nil if `file` is no pack.
local function lines_of(file: Fs.File): string?
  local text = ""
  while true do
    local more, _ = file:read(PART)
    if more == nil or more == false or more == "" then return nil end
    text = text .. more
    if text:sub(1, #HEAD) ~= HEAD then return nil end
    local ends = text:find("\n\n", 1, true)
    if ends ~= nil then return text:sub(1, ends + 1) end
  end
end

--- Opens the pack that `COSMIC_COMPILED` names in `variables`, or in this process's environment, for the cosmic with the boot
--- hash `boot`. Returns nil and "" if the variable names none, and nil and an error message if this cosmic cannot use it.
function compiled_pack.open(boot: string, variables?: {string: string}): compiled_pack.Pack?, string
  local path = (if variables ~= nil then variables["COSMIC_COMPILED"] else Env.get("COSMIC_COMPILED") end) or ""
  if path == "" then return nil, "" end
  local file, why = Fs.open_read(path)
  if file == nil then return nil, tostring(why) end
  local lines = lines_of(file)
  local trouble = path .. ": this is not a file that `cosmic compile --pack` wrote"
  if lines ~= nil and lines:match("^[^\n]*") ~= HEAD .. boot then
    lines, trouble = nil, path .. ": another cosmic compiled these programs"
  end
  if lines == nil then
    local _, _ = file:close()
    return nil, trouble
  end
  local start = #lines
  local places: mut {string: {integer}} = {}
  for key, digits in lines:gmatch("\n(%x+) (%d+)") do
    local size = assert(math.tointeger(tonumber(digits)))
    places[key] = { start, size }
    start = start + size
  end
  return { file = file, path = path, places = places }, ""
end

--- Returns the Lua that `pack` has for `key`. Returns nil and "" if it has none, and nil and an error message if it cannot be read.
function compiled_pack.take(pack: compiled_pack.Pack, key: string): string?, string
  local place = pack.places[key]
  if place == nil then return nil, "" end
  local lua, why = Fs.take_at(pack.file.fd, place[2]!, place[1]!, pack.path)
  if lua == nil then return nil, tostring(why) end
  return lua, ""
end

return compiled_pack
