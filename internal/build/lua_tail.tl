--- Post-processes a module's generated Lua: appends the tail that hands a test module's tests to the runner, and
--- compiles the chunk to bytecode that every target must read alike. Used by [`internal.build.pipeline`], which the
--- code generator feeds.

local Compiled = require("internal.cosmic.compiled")

local record LuaTail
  --- Returns the test module Lua `code` with a generated `return` of the functions listed in `tests`. This exposes
  --- `local function test_*` declarations, which are otherwise unreachable outside their file, on the table `require`
  --- gives the runner. The author's Teal source is never touched; only the compiled Lua this module already owns is
  --- changed. Returns `code` unchanged if `tests` is empty.
  with_test_tail: function(code: string, tests: {string}): string

  --- Compiles `code` (for module `name`, from source `file`) and returns its bytecode, checked to match the shape
  --- every target shares. Returns nil and an error message if Lua refuses the chunk (reported at its line in `file`)
  --- or if the host dumps another shape.
  bytecode_of: function(code: string, name: string, file: string): string?, string

  --- Rewrites `bytecode` (a chunk of module `name` from [`bytecode_of`]) without its debug information (line numbers,
  --- local names, and upvalue names) and with every function's start and end line set to 0. `string.dump` keeps those
  --- two lines in a stripped chunk, so zeroing them leaves only what the core runs: identical output for two versions
  --- of a module that differ only in a comment, a blank line, or where a function sits. Returns nil and an error
  --- message if Lua cannot load `bytecode`.
  stripped: function(bytecode: string, name: string): string?, string

  --- Returns `bytecode` (a chunk of module `name` from [`bytecode_of`]), [`stripped`] and numbered by instruction so
  --- that source text does not affect it. Each function names `@name` as its source. Every function except the
  --- chunk's own is defined on line `ordinal_base + k`, where `k` is the number of instructions before its first
  --- instruction, counting each function's instructions before those of the functions it defines. With no line
  --- information, the core counts that function's `j`th instruction as running on line `ordinal_base + k + j` (with
  --- `k` = 0 for the chunk's own function; see core/coverage.c and patch/lua/'s instruction coverage), which
  --- [`instruction_lines`] maps back to a source line. Like [`stripped`], this produces the same chunk for two
  --- versions of a module that differ only in a comment, a blank line, or where a function sits. Returns nil and an
  --- error message if Lua cannot load `bytecode`.
  numbered: function(bytecode: string, name: string): string?, string

  --- Offset above real source line numbers for chunks made by [`numbered`]. Any line from `ordinal_base + 1` up is an
  --- instruction ordinal rather than a source line, because no source file has that many lines. Matches
  --- `ORDINAL_BASE` in core/coverage.c.
  ordinal_base: integer

  --- Returns the source line of each instruction in `bytecode` (a chunk of module `name` from [`bytecode_of`]), in
  --- the order [`numbered`] counts them: the `k`th entry is the line of the `k`th instruction. Returns nil and an
  --- error message if `bytecode` is not a chunk of that shape or carries no line information.
  instruction_lines: function(bytecode: string, name: string): {integer}?, string

  --- Returns the source line each function in `bytecode` is defined on (where a traceback names it, `function
  --- <name:line>`), by the number of instructions [`numbered`] counts before the function's first: the line a
  --- numbered chunk says that function is defined on, less `ordinal_base`. The chunk's own function has no defining
  --- line and is omitted. Works on chunks with or without line information, such as those [`numbered`] makes. Returns
  --- nil and an error message if `bytecode` is not a chunk of that shape.
  defined_lines: function(bytecode: string, name: string): {integer:integer}?, string

  --- Returns true if `code` compiles with `spare` locals declared before it. If it does not, returns false and Lua's
  --- error message: "too many local variables" when locals exceed 200 (the limit per function), or another message
  --- for other failures such as needing too many registers (which the leading locals can cause without being a count
  --- of locals). The chunk is compiled and dropped, never run ([`internal.build.main_locals`] searches for the
  --- greatest `spare` that fits).
  fits_with: function(code: string, spare: integer): boolean, string
end

--- Dumps `chunk` (as returned by `load`) with `string.dump`. This is the single place where `load`'s vararg return
--- type adapts to the single-return type `string.dump` declares.
local function dump(chunk: function(...: any): any..., strip: boolean): string
  return string.dump(chunk, strip)
end

--- The bytecode header every target must agree on. One column of
--- bytecode serves all three because they are all little-endian and
--- 64-bit; this is what says so out loud, so a target whose sizes or
--- byte order differ fails the build rather than a launch.
---
--- The bytes are the signature, the version and format, the data check,
--- and the size and value of an int, an instruction, an integer and a
--- number. The format is 1: patch/lua/ adds the instructions of the class
--- form to the official format 0.
local bytecode_header =
  "\27LuaU\1\25\147\13\10\26\10" ..
  "\4\136\169\255\255" ..
  "\4\120\86\52\18" ..
  "\8\136\169\255\255\255\255\255\255" ..
  "\8\0\0\0\0\0\40\119\192"

function LuaTail.with_test_tail(code: string, tests: {string}): string
  if #tests == 0 then
    return code
  end
  local fields: mut {string} = {}
  for _, name in ipairs(tests) do
    fields[#fields + 1] = name .. " = " .. name
  end
  return code .. "\nreturn { " .. table.concat(fields, ", ") .. " }\n"
end

--- Rewrites Lua's error message for the chunk compiled from `file` to report the line in `file` rather than the chunk
--- name. Both compilers write each statement on its source line, adding lines only to reach a source line, so the
--- chunk's line matches the Teal line.
local function at_source_line(trouble: string, file: string): string
  local line, said = trouble:match("^.-:(%d+): (.*)$")
  if line == nil then
    return file .. ": " .. trouble
  end
  assert(said ~= nil, "a match sets every capture")
  return file .. ":" .. line .. ": " .. said
end

function LuaTail.bytecode_of(code: string, name: string, file: string): string?, string
  local chunk, load_trouble = Compiled.load(code, "@" .. name, {})
  if chunk == nil then
    -- The parser refuses what Lua 5.5 would refuse here before the generator writes it: `global` as a local or
    -- parameter name (reserved_word), `goto` (label_or_goto) and `function f()` over any name (bare_function).
    return nil, at_source_line(tostring(load_trouble), file)
  end
  local bytecode = dump(chunk, false)
  if bytecode:sub(1, #bytecode_header) ~= bytecode_header then
    return nil, file .. ": this host dumps bytecode the three " ..
      "targets do not share"
  end
  return bytecode, ""
end

--- Returns `stripped`, a dump with its debug information left out, rewritten with each function's start and end lines
--- (`linedefined`, `lastlinedefined`) set to 0. `string.dump` keeps those two fields when debug information is
--- stripped, so a function moved down the file would otherwise differ. They are varints, so the code that follows may
--- need different padding to stay aligned (ldump.c's `dumpAlign`). The whole dump is read as ldump.c writes it
--- (format 1 of [`bytecode_header`]) and written again. Returns nil and an error message if the dump does not have
--- that shape.
local function without_lines(dumped: string, name: string): string?, string
  local parts: mut {string} = {}
  local at, emitted = 1, 0
  local function said(why: string): string
    return name .. ": a chunk the core dumped in a shape the line normalizer does not read: " .. why
  end
  local function copy(count: integer)
    if count < 0 or at + count - 1 > #dumped then error(said("truncated"), 0) end
    local piece = dumped:sub(at, at + count - 1)
    parts[#parts + 1] = piece
    at = at + count
    emitted = emitted + count
  end
  local function varint(): integer
    local value = 0
    while true do
      local byte = dumped:byte(at)
      if byte == nil then error(said("truncated"), 0) end
      at = at + 1
      value = (value << 7) | (byte & 0x7f)
      if byte < 0x80 then return value end
    end
  end
  local function copy_varint(): integer
    local started = at
    local value = varint()
    local piece = dumped:sub(started, at - 1)
    parts[#parts + 1] = piece
    emitted = emitted + (at - started)
    return value
  end
  local function zero()
    parts[#parts + 1] = "\0"
    emitted = emitted + 1
  end
  local function copy_string()
    local size = copy_varint()
    if size == 0 then
      copy_varint()
    else
      copy(size)
    end
  end
  local function copy_function()
    varint()
    zero()
    varint()
    zero()
    copy(3)
    local code = copy_varint()
    -- Write padding for the code's new start offset.
    at = at + (4 - (at - 1) % 4) % 4
    local pad = (4 - emitted % 4) % 4
    local padding = string.rep("\0", pad)
    parts[#parts + 1] = padding
    emitted = emitted + pad
    copy(code * 4)
    for _ = 1, copy_varint() do
      local tag = dumped:byte(at)
      if tag == nil then error(said("truncated"), 0) end
      copy(1)
      if tag == 19 then
        copy(8)
      elseif tag == 3 then
        copy_varint()
      elseif tag == 4 or tag == 20 then
        copy_string()
      elseif tag ~= 0 and tag ~= 1 and tag ~= 17 then
        error(said("a constant of tag " .. tostring(tag)), 0)
      end
    end
    copy(3 * copy_varint())
    for _ = 1, copy_varint() do
      copy_function()
    end
    copy_string()
    for _ = 1, 4 do
      if copy_varint() ~= 0 then error(said("debug information in a stripped chunk"), 0) end
    end
  end
  local ok, trouble = pcall(function()
    copy(#bytecode_header)
    copy(1)
    copy_function()
    if at ~= #dumped + 1 then error(said("bytes after the chunk"), 0) end
  end)
  if not ok then return nil, tostring(trouble) end
  return table.concat(parts), ""
end

function LuaTail.stripped(bytecode: string, name: string): string?, string
  if bytecode:sub(1, 4) ~= "\27Lua" then
    return nil, name .. ": not a binary chunk"
  end
  -- Loads bytecode written by the tree. The chunk is never run.
  local chunk, trouble = Compiled.load_binary(bytecode, "=" .. name, {})
  if chunk == nil then return nil, name .. ": " .. tostring(trouble) end
  local plain, why = without_lines(dump(chunk, true), name)
  if plain == nil then return nil, why end
  -- Load `plain` back to verify the rewritten chunk.
  local again, again_trouble = Compiled.load_binary(plain, "=" .. name, {})
  if again == nil then return nil, name .. ": " .. tostring(again_trouble) end
  if dump(again, true) ~= plain then
    return nil, name .. ": the chunk without its lines is not the chunk"
  end
  return plain, ""
end

LuaTail.ordinal_base = 1 << 24

--- Byte in a function's relative line information that marks an absolute line (ldebug.h's `ABSLINEINFO`).
local absolute_mark <const> = 0x80

--- State for walking the bytecode dump `dumped` of module `name`, in the format ldump.c writes (format 1 of
--- [`bytecode_header`], as [`without_lines`] reads it). `at` is the read position, and `parts` holds the output
--- written so far (`emitted` bytes in total). Used by [`numbered_lines`] and [`LuaTail.instruction_lines`]. An
--- unrecognized format raises `said`'s message.
local record Walk
  dumped: string
  name: string
  mut at: integer
  mut emitted: integer
  parts: mut {string}
end

local function said(walk: Walk, why: string): string
  return walk.name .. ": a chunk the core dumped in a shape the line numberer does not read: " .. why
end

local function take(walk: Walk, count: integer): string
  if count < 0 or walk.at + count - 1 > #walk.dumped then error(said(walk, "truncated"), 0) end
  local piece = walk.dumped:sub(walk.at, walk.at + count - 1)
  walk.at = walk.at + count
  return piece
end

local function put(walk: Walk, piece: string)
  walk.parts[#walk.parts + 1] = piece
  walk.emitted = walk.emitted + #piece
end

local function take_varint(walk: Walk): integer
  local value = 0
  while true do
    local byte = walk.dumped:byte(walk.at)
    if byte == nil then error(said(walk, "truncated"), 0) end
    walk.at = walk.at + 1
    value = (value << 7) | (byte & 0x7f)
    if byte < 0x80 then return value end
  end
end

--- Encodes `value` as ldump.c's `dumpVarint`: seven bits per byte, most significant first, with every byte except the
--- last flagged.
local function varint_of(value: integer): string
  local bytes: mut {string} = { string.char(value & 0x7f) }
  value = value >> 7
  while value ~= 0 do
    table.insert(bytes, 1, string.char((value & 0x7f) | 0x80))
    value = value >> 7
  end
  return table.concat(bytes)
end

--- Skips the padding ldump.c's `dumpAlign` wrote before a vector of `size`-byte items, based on the current input
--- position.
local function skip_padding(walk: Walk, size: integer)
  walk.at = walk.at + (size - (walk.at - 1) % size) % size
end

--- Writes the padding `dumpAlign` writes before a vector of `size`-byte items, based on the current output position.
local function pad(walk: Walk, size: integer)
  put(walk, string.rep("\0", (size - walk.emitted % size) % size))
end

local function take_string(walk: Walk): string
  local started = walk.at
  local size = take_varint(walk)
  if size == 0 then
    take_varint(walk)
  else
    take(walk, size)
  end
  return walk.dumped:sub(started, walk.at - 1)
end

--- Reads and returns a function's constants unchanged.
local function take_constants(walk: Walk): string
  local started = walk.at
  for _ = 1, take_varint(walk) do
    local tag = walk.dumped:byte(walk.at)
    if tag == nil then error(said(walk, "truncated"), 0) end
    take(walk, 1)
    if tag == 19 then
      take(walk, 8)
    elseif tag == 3 then
      take_varint(walk)
    elseif tag == 4 or tag == 20 then
      take_string(walk)
    elseif tag ~= 0 and tag ~= 1 and tag ~= 17 then
      error(said(walk, "a constant of tag " .. tostring(tag)), 0)
    end
  end
  return walk.dumped:sub(started, walk.at - 1)
end

--- Returns `plain` (a chunk written by [`LuaTail.stripped`]) with its instructions numbered (see
--- [`LuaTail.numbered`]).
local function numbered_lines(plain: string, name: string): string?, string
  local walk: Walk = { dumped = plain, name = name, at = 1, emitted = 0, parts = {} }
  local counted = 0
  -- Each function sets the module as its source name, which a stripped chunk omits. The hook then counts its lines as
  -- the module's, the same as for a chunk compiled from text. ldump.c writes each string once and later refers to it
  -- by its index among the strings written so far (`dumpString`). The module name is written at the end of the first
  -- function that names it, so it takes the index after the strings written before it and shifts every later index up
  -- by one.
  local saved = 0
  local named_at = 0 -- none yet
  local function copy_string()
    local size = take_varint(walk)
    if size == 0 then
      local index = take_varint(walk)
      if named_at > 0 and index >= named_at then index = index + 1 end
      put(walk, varint_of(0) .. varint_of(index))
    else
      saved = saved + 1
      put(walk, varint_of(size) .. take(walk, size))
    end
  end
  local function name_source()
    if named_at > 0 then
      put(walk, varint_of(0) .. varint_of(named_at))
    else
      named_at = saved + 1
      local named = "@" .. walk.name
      put(walk, varint_of(#named + 1) .. named .. "\0")
    end
  end
  local function copy_constants()
    local count = take_varint(walk)
    put(walk, varint_of(count))
    for _ = 1, count do
      local tag = walk.dumped:byte(walk.at)
      if tag == nil then error(said(walk, "truncated"), 0) end
      put(walk, take(walk, 1))
      if tag == 19 then
        put(walk, take(walk, 8))
      elseif tag == 3 then
        local started = walk.at
        take_varint(walk)
        put(walk, walk.dumped:sub(started, walk.at - 1))
      elseif tag == 4 or tag == 20 then
        copy_string()
      elseif tag ~= 0 and tag ~= 1 and tag ~= 17 then
        error(said(walk, "a constant of tag " .. tostring(tag)), 0)
      end
    end
  end
  local function number(main: boolean)
    if take_varint(walk) ~= 0 or take_varint(walk) ~= 0 then
      error(said(walk, "a stripped function defined on a line"), 0)
    end
    local shape = take(walk, 3)
    local count = take_varint(walk)
    local first = counted
    counted = counted + count
    local defined = if main then 0 else LuaTail.ordinal_base + first end
    put(walk, varint_of(defined))
    put(walk, varint_of(if main then 0 else defined + count end))
    put(walk, shape)
    put(walk, varint_of(count))
    skip_padding(walk, 4)
    pad(walk, 4)
    put(walk, take(walk, count * 4))
    copy_constants()
    local upvalues = take_varint(walk)
    put(walk, varint_of(upvalues))
    put(walk, take(walk, 3 * upvalues))
    local protos = take_varint(walk)
    put(walk, varint_of(protos))
    for _ = 1, protos do
      number(false)
    end
    if take_string(walk) ~= "\0\0" then error(said(walk, "a source in a stripped chunk"), 0) end
    name_source()
    for _ = 1, 4 do
      if take_varint(walk) ~= 0 then
        error(said(walk, "debug information in a stripped chunk"), 0)
      end
    end
    -- No line information: the core counts such a function by instruction (core/coverage.c).
    for _ = 1, 4 do
      put(walk, varint_of(0))
    end
  end
  local ok, trouble = pcall(function()
    put(walk, take(walk, #bytecode_header))
    put(walk, take(walk, 1))
    number(true)
    if walk.at ~= #plain + 1 then error(said(walk, "bytes after the chunk"), 0) end
  end)
  if not ok then return nil, tostring(trouble) end
  return table.concat(walk.parts), ""
end

function LuaTail.numbered(bytecode: string, name: string): string?, string
  local plain, why = LuaTail.stripped(bytecode, name)
  if plain == nil then return nil, why end
  local numbered, trouble = numbered_lines(plain, name)
  if numbered == nil then return nil, trouble end
  -- Load `numbered` back to verify that Lua accepts the rewritten chunk.
  local again, again_trouble = Compiled.load_binary(numbered, "=" .. name, {})
  if again == nil then return nil, name .. ": " .. tostring(again_trouble) end
  -- Without its lines it is the stripped chunk, and Lua reads the line of each instruction as its ordinal.
  local back, _ = without_lines(dump(again, true), name)
  if back ~= plain then
    return nil, name .. ": the chunk with its instructions numbered is not the chunk"
  end
  -- Lua reads it with no line information, and each function on the line it was given.
  local unread, _ = LuaTail.instruction_lines(dump(again, false), name)
  if unread ~= nil then
    return nil, name .. ": the numbered chunk carries line information"
  end
  local defines, defines_trouble = LuaTail.defined_lines(dump(again, false), name)
  if defines == nil then return nil, defines_trouble end
  for before, line in pairs(defines) do
    if line ~= LuaTail.ordinal_base + before then
      return nil, name .. ": the function after instruction " .. tostring(before) ..
        " of the numbered chunk is defined on line " .. tostring(line)
    end
  end
  return numbered, ""
end

--- Returns the source line of each instruction in `bytecode` ([`LuaTail.instruction_lines`]) and the definition line
--- of each function it defines ([`LuaTail.defined_lines`]).
local function lines_of(bytecode: string, name: string): {integer}?, {integer:integer}, string
  local walk: Walk = { dumped = bytecode, name = name, at = 1, emitted = 0, parts = {} }
  local placed: mut {integer:integer} = {}
  local defines: mut {integer:integer} = {}
  local counted = 0
  local lineless = false
  local function read(main: boolean)
    local defined = take_varint(walk)
    take_varint(walk)
    take(walk, 3)
    local count = take_varint(walk)
    local first = counted
    counted = counted + count
    if not main then defines[first] = defined end
    skip_padding(walk, 4)
    take(walk, count * 4)
    take_constants(walk)
    take(walk, 3 * take_varint(walk))
    for _ = 1, take_varint(walk) do
      read(false)
    end
    take_string(walk)
    local steps = take(walk, take_varint(walk))
    -- A stripped or numbered function has no line entries. Every function has either a line for each instruction or
    -- none.
    if #steps == 0 and count > 0 then lineless = true end
    if #steps ~= count and #steps ~= 0 then error(said(walk, "no line for each instruction"), 0) end
    local absolute: mut {integer:integer} = {}
    local held = take_varint(walk)
    if held > 0 then
      skip_padding(walk, 4)
      for _ = 1, held do
        local pc, line = string.unpack("<i4i4", take(walk, 8))
        absolute[assert(math.tointeger(pc))] = assert(math.tointeger(line))
      end
    end
    local line = defined
    for pc = 0, #steps - 1 do
      local step = assert(steps:byte(pc + 1), "a step for each instruction, counted above")
      if step == absolute_mark then
        local at = absolute[pc]
        if at == nil then error(said(walk, "an absolute line that is not there"), 0) end
        line = at
      else
        line = line + (if step >= 0x80 then step - 0x100 else step end)
      end
      placed[first + pc + 1] = line
    end
    for _ = 1, take_varint(walk) do
      take_string(walk)
      take_varint(walk)
      take_varint(walk)
    end
    for _ = 1, take_varint(walk) do
      take_string(walk)
    end
  end
  local ok, trouble = pcall(function()
    if bytecode:sub(1, #bytecode_header) ~= bytecode_header then
      error(said(walk, "another header"), 0)
    end
    take(walk, #bytecode_header)
    take(walk, 1)
    read(true)
    if walk.at ~= #bytecode + 1 then error(said(walk, "bytes after the chunk"), 0) end
  end)
  if not ok then return nil, {}, tostring(trouble) end
  if lineless then return nil, defines, said(walk, "no line information") end
  -- Entries in `placed` are out of order because a function's lines follow those of the functions it defines.
  local lines: mut {integer} = {}
  for ordinal = 1, counted do
    lines[#lines + 1] = assert(placed[ordinal], "every instruction is placed")
  end
  return lines, defines, ""
end

function LuaTail.instruction_lines(bytecode: string, name: string): {integer}?, string
  local lines, _, trouble = lines_of(bytecode, name)
  if lines == nil then return nil, trouble end
  return lines, ""
end

function LuaTail.defined_lines(bytecode: string, name: string): {integer:integer}?, string
  local lines, defines, trouble = lines_of(bytecode, name)
  if lines == nil and trouble:find("no line information", 1, true) == nil then
    return nil, trouble
  end
  return defines, ""
end

function LuaTail.fits_with(code: string, spare: integer): boolean, string
  local names: mut {string} = {}
  for index = 1, spare do
    names[index] = "__l" .. tostring(index)
  end
  local front = if spare > 0 then "local " .. table.concat(names, ",") .. " " else "" end
  local chunk, trouble = Compiled.load(front .. code, "=fits_with", {})
  if chunk == nil then
    return false, tostring(trouble)
  end
  return true, ""
end

return LuaTail
