--- A wasm program holds its core's sections, a larger memory and two more data segments: the database past the core's
--- memory, and where it is over the core's record.

local String = require("cosmic.string")
local fixture = require("internal.build.wasm_core_fixture")
local wasm_program = require("internal.build.wasm_program")

local function test_a_program_is_its_core_and_the_database_in_its_memory()
  local core = fixture.core()
  local database = string.rep("d", 65537)
  local made, trouble = wasm_program.program(core, database)
  assert(made ~= nil, trouble)
  -- Two pages of the core's and two for 65537 bytes, which start at 2 * 65536 = 131072.
  local segments = "\3\0\x41\x80\x08\x0b\4data" ..
    "\0\x41\x80\x80\x08\x0b\x81\x80\4" .. database ..
    "\0\x41\x90\x08\x0b\x08" .. string.pack("<I4I4", 131072, 65537)
  local size = #segments
  local expected = assert((core:match("^(.-)\5\3\1\0\2"))) .. "\5\3\1\0\4" ..
    assert((core:match("\5\3\1\0\2(.-)\12\1\1\11"))) .. "\12\1\3\11" ..
    string.char((size & 0x7f) | 0x80, ((size >> 7) & 0x7f) | 0x80, size >> 14) .. segments .. "\0\9\4namerest"
  assert(made == expected, "the module differs from the one written out here")
end

--- An `i32.const` is signed: where the last byte of an address would have its bit 0x40 set, a byte more follows, or
--- the address would read as a negative number.
local function test_a_segments_address_is_a_signed_number()
  local core = fixture.core():gsub("\5\3\1\0\2", "\5\3\1\0\64")
  local made = assert(wasm_program.program(core, "database"))
  -- 64 pages are 2^22 bytes.
  assert(made:find("\0\x41\x80\x80\x80\2\x0b\8database", 1, true) ~= nil, "2^22 is written another way")
  local last = fixture.core():gsub("\5\3\1\0\2", "\5\3\1\0\16")
  -- 16 pages are 2^20, whose third byte alone would end the number with 0x40 set.
  local extended = assert(wasm_program.program(last, "database"))
  assert(extended:find("\0\x41\x80\x80\xc0\0\x0b\8database", 1, true) ~= nil, "2^20 is written as a negative number")
end

local function test_what_is_no_core_is_refused_and_says_so()
  local core = fixture.core()
  local program = assert(wasm_program.program(core, "database"))
  local cases: {{string}} = {
    { "", "not a whole wasm module" },
    { "SQLite format 3\0", "not a whole wasm module" },
    { core:sub(1, -2), "not a whole wasm module" },
    { core .. "\11\x80\x80\x80\x80\x80\1", "not a whole wasm module" },
    { fixture.core("another_name"), "not a cosmic core for wasm" },
    { "\0asm\1\0\0\0", "not a cosmic core for wasm" },
    { program, "a program already" },
  }
  for i, case in ipairs(cases) do
    local bytes, expected = assert(case[1]), assert(case[2])
    local made, trouble = wasm_program.program(bytes, "database")
    assert(made == nil and String.contains(trouble, expected), tostring(i) .. ": " .. trouble)
  end
end
