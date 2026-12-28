--- Builds a wasm program by embedding a program's database into the memory of the wasm core (build.zig's `wasmCore`),
--- producing a single module that runs on any WASI preview 1 host with wasm exceptions.
---
--- [`wasm_program.program`] appends the database as a data segment at the end of the core's initial memory, growing
--- the initial memory to fit it, and adds a second data segment over `cosmic_wasm_program` (core/wasm/entry.c) that
--- records where the database segment is. The host copies both segments into memory during instantiation, before the
--- core runs, and SQLite reads the bytes in place. The core's allocator (wasi-libc's `sbrk`) hands out only memory it
--- asks the host to add, so it never hands out the memory holding the database.

local record wasm_program
  --- Returns the wasm module `core` with `database` embedded in its memory, or nil and an error message if `core` is
  --- not a valid wasm core.
  program: function(core: string, database: string): string?, string
end

--- What a wasm module starts with: its magic and version 1.
local magic <const> = "\0asm\1\0\0\0"

--- The bytes in one page of a wasm memory.
local page <const> = 65536

--- Maximum number of pages in a 32-bit wasm memory.
local most_pages <const> = 65536

--- The export name for the address of the core's record.
local record_name <const> = "cosmic_wasm_program"

--- The ids of the sections read or written here.
local memory_id <const>, global_id <const>, export_id <const>, data_id <const>, count_id <const> = 5, 6, 7, 11, 12

--- One section of a module: its id, and its contents after the size.
local record Section
  id: integer
  body: string
end

--- The parts of a core needed to build a program from it.
local record Core
  sections: {Section}
  --- The pages its memory starts with, and what follows them in that section.
  pages: integer
  --- The address of its record.
  address: integer
  --- How many data segments it has, and the segments.
  segments: integer
  data: string
end

--- A number read from a module.
local record Number
  value: integer
  --- The index of the byte after the number.
  after: integer
end

--- Returns the unsigned LEB128 number at `at` in `text`, or nil if it does not end within five bytes (the maximum for
--- a 32-bit number).
local function unsigned(text: string, at: integer): Number?
  local value = 0
  for i = 0, 4 do
    local byte = text:byte(at + i)
    if byte == nil then return nil end
    value = value | ((byte & 0x7f) << (7 * i))
    if byte < 0x80 then return { value = value, after = at + i + 1 } end
  end
  return nil
end

--- Returns `value` (0 or more) as unsigned LEB128.
local function leb(value: integer): string
  local out: mut {string} = {}
  local rest = value
  repeat
    local byte = rest & 0x7f
    rest = rest >> 7
    out[#out + 1] = string.char(if rest > 0 then byte | 0x80 else byte end)
  until rest == 0
  return table.concat(out)
end

--- Returns `value`, a 32-bit address, as the signed LEB128 that an `i32.const` holds.
local function signed(value: integer): string
  local out: mut {string} = {}
  local rest = if value >= 0x80000000 then value - 0x100000000 else value end
  while true do
    local byte = rest & 0x7f
    rest = rest // 128
    if (rest == 0 and byte < 0x40) or (rest == -1 and byte >= 0x40) then
      out[#out + 1] = string.char(byte)
      return table.concat(out)
    end
    out[#out + 1] = string.char(byte | 0x80)
  end
end

--- Returns the sections of the module `core` in order, or nil if `core` is not a module.
local function sections_of(core: string): {Section}?
  if core:sub(1, #magic) ~= magic then return nil end
  local out: mut {Section} = {}
  local at = #magic + 1
  while at <= #core do
    local id = core:byte(at)
    local size = unsigned(core, at + 1)
    if id == nil or size == nil then return nil end
    local after = size.after + size.value
    if after - 1 > #core then return nil end
    out[#out + 1] = { id = id, body = core:sub(size.after, after - 1) }
    at = after
  end
  return out
end

--- Returns the value of the global at `index` in `body`, a global section whose globals up to `index` are all
--- `i32.const`s.
local function global_at(body: string, index: integer): integer?
  local count = unsigned(body, 1)
  if count == nil or index >= count.value then return nil end
  local at = count.after
  for i = 0, index do
    -- A 32-bit integer (0x7f), mutable or not, then `i32.const` (0x41), its value and `end` (0x0b).
    if body:byte(at) ~= 0x7f or body:byte(at + 2) ~= 0x41 then return nil end
    local number = unsigned(body, at + 3)
    if number == nil or body:byte(number.after) ~= 0x0b then return nil end
    -- Signed: the last byte's 0x40 is a sign, which no address of a core has.
    if ((body:byte(number.after - 1) or 0) & 0x40) ~= 0 then return nil end
    if i == index then return number.value end
    at = number.after + 1
  end
  return nil
end

--- Returns the index of the global exported as `name` in the export section `body`.
local function exported_global(body: string, name: string): integer?
  local count = unsigned(body, 1)
  if count == nil then return nil end
  local at = count.after
  for _ = 1, count.value do
    local length = unsigned(body, at)
    if length == nil then return nil end
    -- The export kind (3 for a global) is the byte after its name.
    local kind = length.after + length.value
    local index = unsigned(body, kind + 1)
    if index == nil then return nil end
    if body:byte(kind) == 3 and body:sub(length.after, kind - 1) == name then return index.value end
    at = index.after
  end
  return nil
end

--- Reads `core`. Returns nil and an error message if `core` is not a core a program can be written on.
local function read(core: string): Core?, string
  local sections = sections_of(core)
  if sections == nil then return nil, "it is not a whole wasm module" end
  local body: mut {integer: string} = {}
  for _, section in ipairs(sections) do
    if section.id ~= 0 then body[section.id] = section.body end
  end
  local memory, globals, exports, data = body[memory_id], body[global_id], body[export_id], body[data_id]
  local not_core = "it is not a cosmic core for wasm"
  if memory == nil or globals == nil or exports == nil or data == nil then return nil, not_core end
  local index = exported_global(exports, record_name)
  local address = if index ~= nil then global_at(globals, index) else nil end
  if address == nil then return nil, not_core end
  -- One memory, with no maximum size.
  if memory:sub(1, 2) ~= "\1\0" then return nil, not_core end
  local pages = unsigned(memory, 3)
  local segments = unsigned(data, 1)
  if pages == nil or pages.after ~= #memory + 1 or segments == nil then return nil, not_core end
  -- The last segment of a program is the one over the record.
  local over = "\0\x41" .. signed(address) .. "\x0b\x08"
  if data:sub(-(#over + 8), -9) == over then
    return nil, "it is a program already: give the core it was written on"
  end
  return {
    sections = sections,
    pages = pages.value,
    address = address,
    segments = segments.value,
    data = data:sub(segments.after),
  }, ""
end

function wasm_program.program(core: string, database: string): string?, string
  local found, trouble = read(core)
  if found == nil then return nil, trouble end
  local pages = found.pages + (#database + page - 1) // page
  if pages >= most_pages then
    return nil, "its database is " .. tostring(#database) .. " bytes, more than a wasm memory holds"
  end
  local start = found.pages * page
  -- An active segment of memory 0 (flag 0) is an `i32.const` address, `end`, then its bytes.
  local segment = "\0\x41" .. signed(start) .. "\x0b" .. leb(#database)
  local over = "\0\x41" .. signed(found.address) .. "\x0b\x08" .. string.pack("<I4I4", start, #database)
  local out: mut {string} = { magic }
  for _, section in ipairs(found.sections) do
    local parts: {string} = { section.body }
    if section.id == memory_id then
      parts = { "\1\0", leb(pages) }
    elseif section.id == count_id then
      parts = { leb(found.segments + 2) }
    elseif section.id == data_id then
      parts = { leb(found.segments + 2), found.data, segment, database, over }
    end
    local size = 0
    for _, part in ipairs(parts) do
      size = size + #part
    end
    out[#out + 1] = string.char(section.id)
    out[#out + 1] = leb(size)
    for _, part in ipairs(parts) do
      out[#out + 1] = part
    end
  end
  return table.concat(out), ""
end

return wasm_program
