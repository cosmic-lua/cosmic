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
--- number. The format is 2: patch/lua/ adds the instructions of the class
--- form to the official format 0, and orders a chunk so that a function's
--- body can be read alone.
local bytecode_header =
  "\27LuaU\2\25\147\13\10\26\10" ..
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

--- A function of a chunk as ldump.c writes it. `constants`, `debug` and `code` are the parts of its body as they stand
--- in the dump (`debug` is everything between the functions it defines and its code), and `upvalues` holds the count
--- of its upvalues and three bytes for each. `count` is the number of its instructions.
local record Func
  defined: integer
  last: integer
  shape: string
  upvalues: string
  constants: string
  functions: {Func}
  debug: string
  code: string
  count: integer
end

--- A chunk: what its header says of the main function (`head`), the strings that open it, the place of its source
--- among them (0 for none) and its main function.
local record Chunk
  head: string
  strings: {string}
  source: integer
  main: Func
end

--- A walk over the dump `dumped` of module `name`. `at` is the read position. A dump of another shape raises
--- [`said`]'s message.
local record Walk
  dumped: string
  name: string
  mut at: integer
end

local function said(walk: Walk, why: string): string
  return walk.name .. ": a chunk the core dumped in a shape this does not read: " .. why
end

local function take(walk: Walk, count: integer): string
  if count < 0 or walk.at + count - 1 > #walk.dumped then error(said(walk, "truncated"), 0) end
  local piece = walk.dumped:sub(walk.at, walk.at + count - 1)
  walk.at = walk.at + count
  return piece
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

--- Reads one of the four-byte numbers ldump.c's `dumpUnsigned` writes.
local function take_unsigned(walk: Walk): integer
  return (string.unpack("<I4", take(walk, 4)))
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

--- Reads a function's constants and returns them as the dump holds them, with the place of each string moved up by
--- `shift`.
local function take_constants(walk: Walk, shift: integer): string
  local parts: mut {string} = {}
  local copied = walk.at
  for _ = 1, take_varint(walk) do
    local tag = take(walk, 1):byte()
    if tag == 19 then
      take(walk, 8)
    elseif tag == 3 then
      take_varint(walk)
    elseif tag == 4 or tag == 20 then
      if shift == 0 then
        take_varint(walk)
      else
        parts[#parts + 1] = walk.dumped:sub(copied, walk.at - 1)
        parts[#parts + 1] = varint_of(take_varint(walk) + shift)
        copied = walk.at
      end
    elseif tag ~= 0 and tag ~= 1 and tag ~= 17 then
      error(said(walk, "a constant of tag " .. tostring(tag)), 0)
    end
  end
  parts[#parts + 1] = walk.dumped:sub(copied, walk.at - 1)
  return table.concat(parts)
end

--- Passes by a function's debug information: the step and the absolute place of each line, the local variables, and the
--- names of the upvalues.
local function take_debug(walk: Walk): string
  local started = walk.at
  take(walk, take_varint(walk))
  take(walk, 8 * take_varint(walk))
  for _ = 1, take_varint(walk) do
    take_varint(walk)
    take_varint(walk)
    take_varint(walk)
  end
  for _ = 1, take_varint(walk) do
    take_varint(walk)
  end
  return walk.dumped:sub(started, walk.at - 1)
end

local function take_function(walk: Walk, shift: integer): Func
  local defined, last = take_varint(walk), take_varint(walk)
  local shape = take(walk, 3)
  local upvalues_at = walk.at
  take(walk, 3 * take_varint(walk))
  local upvalues = walk.dumped:sub(upvalues_at, walk.at - 1)
  local size = take_unsigned(walk)
  local body_at = walk.at
  local constants = take_constants(walk, shift)
  local functions: mut {Func} = {}
  for _ = 1, take_varint(walk) do
    functions[#functions + 1] = take_function(walk, shift)
  end
  local debug = take_debug(walk)
  local count = take_varint(walk)
  local code = take(walk, count * 4)
  if walk.at ~= body_at + size then error(said(walk, "a function's body of another size"), 0) end
  return {
    defined = defined,
    last = last,
    shape = shape,
    upvalues = upvalues,
    constants = constants,
    functions = functions,
    debug = debug,
    code = code,
    count = count,
  }
end

--- Reads the dump `dumped` of module `name` as ldump.c writes it (format 2 of [`bytecode_header`]; lundump.c says what
--- it holds), with the place of each constant string moved up by `shift`. Returns nil and an error message if the dump
--- does not have that shape.
local function chunk_of(dumped: string, name: string, shift: integer): Chunk?, string
  local walk: Walk = { dumped = dumped, name = name, at = 1 }
  local function read(): Chunk
    local head = take(walk, #bytecode_header + 1)
    if head:sub(1, #bytecode_header) ~= bytecode_header then
      error(said(walk, "another header"), 0)
    end
    if take_unsigned(walk) ~= #dumped + 1 - walk.at then error(said(walk, "another size"), 0) end
    local count = take_unsigned(walk)
    local starts: mut {integer} = {}
    for index = 1, count + 1 do
      starts[index] = take_unsigned(walk)
    end
    local strings: mut {string} = {}
    for index = 1, count do
      local size = (starts[index + 1] or 0) - (starts[index] or 0)
      strings[index] = take(walk, size):sub(1, -2)
    end
    local source = take_varint(walk)
    local main = take_function(walk, shift)
    if walk.at ~= #dumped + 1 then error(said(walk, "bytes after the chunk"), 0) end
    return { head = head, strings = strings, source = source, main = main }
  end
  local ok, chunk = pcall(read)
  if not ok then return nil, tostring(chunk) end
  return chunk, ""
end

--- Debug information with nothing in it: no lines, no local variables and no names of upvalues.
local no_debug <const> = "\0\0\0\0"

--- Returns `func` as ldump.c writes it, and every function it defines. `lines` gives the start and the end line of
--- each, and sees them in the order that the chunk holds them, a function before those it defines.
local function function_bytes(func: Func, lines: function(Func): integer, integer): string
  local defined, last = lines(func)
  local body: mut {string} = { func.constants, varint_of(#func.functions) }
  for _, inner in ipairs(func.functions) do
    body[#body + 1] = function_bytes(inner, lines)
  end
  body[#body + 1] = func.debug
  body[#body + 1] = varint_of(func.count)
  body[#body + 1] = func.code
  local bytes = table.concat(body)
  return varint_of(defined) .. varint_of(last) .. func.shape .. func.upvalues .. string.pack("<I4", #bytes) .. bytes
end

--- Returns `chunk` as ldump.c writes it, with its functions on the lines that `lines` gives ([`function_bytes`]).
local function chunk_bytes(chunk: Chunk, lines: function(Func): integer, integer): string
  local starts: mut {string} = { string.pack("<I4", #chunk.strings) }
  local text: mut {string} = {}
  local at = 0
  for _, one in ipairs(chunk.strings) do
    starts[#starts + 1] = string.pack("<I4", at)
    text[#text + 1] = one .. "\0"
    at = at + #one + 1
  end
  starts[#starts + 1] = string.pack("<I4", at)
  local rest = table.concat(starts) .. table.concat(text) .. varint_of(chunk.source) ..
    function_bytes(chunk.main, lines)
  return chunk.head .. string.pack("<I4", #rest) .. rest
end

--- Returns true if neither `func` nor any function it defines holds debug information.
local function bare(func: Func): boolean
  if func.debug ~= no_debug then return false end
  for _, inner in ipairs(func.functions) do
    if not bare(inner) then return false end
  end
  return true
end

--- Returns `stripped`, a dump with its debug information left out, rewritten with each function's start and end lines
--- (`linedefined`, `lastlinedefined`) set to 0. `string.dump` keeps those two fields when debug information is
--- stripped, so a function moved down the file would otherwise differ. Returns nil and an error message if the dump
--- does not have the shape that [`chunk_of`] reads.
local function without_lines(dumped: string, name: string): string?, string
  local chunk, trouble = chunk_of(dumped, name, 0)
  if chunk == nil then return nil, trouble end
  if chunk.source ~= 0 or not bare(chunk.main) then
    return nil, name .. ": debug information in a stripped chunk"
  end
  return chunk_bytes(chunk, function(_: Func): integer, integer
    return 0, 0
  end), ""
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

--- Returns `plain` (a chunk written by [`LuaTail.stripped`]) with its instructions numbered (see
--- [`LuaTail.numbered`]).
local function numbered_lines(plain: string, name: string): string?, string
  -- The chunk names the module as its source, which a stripped chunk omits. The hook then counts its lines as the
  -- module's, the same as for a chunk compiled from text. ldump.c gives the source the first place among the strings,
  -- so every other string moves up by one.
  local chunk, trouble = chunk_of(plain, name, 1)
  if chunk == nil then return nil, trouble end
  local strings: mut {string} = { "@" .. name }
  for _, one in ipairs(chunk.strings) do
    strings[#strings + 1] = one
  end
  local counted = 0
  local named: Chunk = { head = chunk.head, strings = strings, source = 1, main = chunk.main }
  return chunk_bytes(named, function(func: Func): integer, integer
    local first = counted
    counted = counted + func.count
    if func == chunk.main then return 0, 0 end
    return LuaTail.ordinal_base + first, LuaTail.ordinal_base + first + func.count
  end), ""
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
  local chunk, trouble = chunk_of(bytecode, name, 0)
  if chunk == nil then return nil, {}, trouble end
  local lines: mut {integer} = {}
  local defines: mut {integer:integer} = {}
  local counted = 0
  local lineless, unread = false, ""
  local function read(func: Func)
    if func ~= chunk.main then defines[counted] = func.defined end
    counted = counted + func.count
    local walk: Walk = { dumped = func.debug, name = name, at = 1 }
    local steps = take(walk, take_varint(walk))
    -- A stripped or numbered function has no line entries. Every function has either a line for each instruction or
    -- none.
    if #steps == 0 and func.count > 0 then lineless = true end
    if #steps ~= func.count and #steps ~= 0 then
      unread = said(walk, "no line for each instruction")
    end
    local absolute: mut {integer:integer} = {}
    for _ = 1, take_varint(walk) do
      local pc, line = string.unpack("<i4i4", take(walk, 8))
      absolute[assert(math.tointeger(pc))] = assert(math.tointeger(line))
    end
    local line = func.defined
    for pc = 0, #steps - 1 do
      local step = assert(steps:byte(pc + 1), "a step for each instruction, counted above")
      if step == absolute_mark then
        local at = absolute[pc]
        if at == nil then
          unread = said(walk, "an absolute line that is not there")
          return
        end
        line = at
      else
        line = line + (if step >= 0x80 then step - 0x100 else step end)
      end
      lines[#lines + 1] = line
    end
    for _, inner in ipairs(func.functions) do
      read(inner)
    end
  end
  read(chunk.main)
  if unread ~= "" then return nil, {}, unread end
  if lineless then return nil, defines, name .. ": no line information" end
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
