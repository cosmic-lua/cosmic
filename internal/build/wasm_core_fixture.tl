--- A module shaped as the core for wasm is, for the tests of what a program is written on: a memory, the global that
--- names the core's record, and one data segment, with no code that runs.

local record wasm_core_fixture
  --- The address of its record, `cosmic_wasm_program`.
  address: integer
  --- The pages its memory starts with.
  pages: integer
  --- The module, whose export of its record's address is named `name` where one is given.
  core: function(name?: string): string
end

wasm_core_fixture.address = 1040
wasm_core_fixture.pages = 2

--- The section `id` with `body`, which is under 128 bytes.
local function section(id: integer, body: string): string
  return string.char(id, #body) .. body
end

function wasm_core_fixture.core(name?: string): string
  local exported = name or "cosmic_wasm_program"
  return "\0asm\1\0\0\0" ..
    section(5, "\1\0\2") ..
    -- A stack pointer, which is mutable and first in a linked module, then the record's address: 1040.
    section(6, "\2\x7f\1\x41\x80\x08\x0b\x7f\0\x41\x90\x08\x0b") ..
    section(7, "\2\6memory\2\0" .. string.char(#exported) .. exported .. "\3\1") ..
    section(12, "\1") ..
    section(11, "\1\0\x41\x80\x08\x0b\4data") ..
    section(0, "\4namerest")
end

return wasm_core_fixture
