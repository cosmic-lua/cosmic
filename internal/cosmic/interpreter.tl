--- Internal: the file the kernel reads to start a program, past its own
--- bytes -- the interpreter a `#!` line names, or the ELF interpreter
--- (PT_INTERP) a header names -- read with the core's raw bindings alone,
--- for cosmic.sandbox's `loaders` and `interpreter` and for internal.build.confine,
--- which the test harness holds and so may reach no larger module.

local sys = require("cosmic.sys")

local record interpreter
  --- The file the kernel reads to start a program, past its own bytes.
  record Found
    --- The interpreter, as its `#!` line or ELF header names it.
    path: string
    --- The rest of a `#!` line after the interpreter, trimmed: "" for
    --- none, and for an ELF.
    rest: string
  end
end

--- How much of a program's start is read for its `#!` line or its ELF
--- header and program headers.
local HEAD <const> = 4096

local PT_INTERP <const> = 3

--- The unsigned integer of `width` bytes at `position` of `bytes`, written
--- little-endian where `little` and big-endian otherwise.
local function unsigned(bytes: string, position: integer, width: integer, little: boolean): integer
  local value = 0
  for i = 0, width - 1 do
    local byte = bytes:byte(if little then position + width - 1 - i else position + i end) or 0
    value = (value << 8) | byte
  end
  return value
end

--- The ELF interpreter `head` (the start of the file `fd` is open on) names,
--- from its PT_INTERP segment; nil for a file that is not an ELF, has none,
--- or whose segment this cannot read.
local function elf_interpreter(fd: integer, head: string): string?
  if head:sub(1, 4) ~= "\127ELF" or #head < 64 then return nil end
  local class, data = head:byte(5), head:byte(6)
  if (class ~= 1 and class ~= 2) or (data ~= 1 and data ~= 2) then return nil end
  local little = data == 1
  local wide = class == 2
  local offset = if wide then unsigned(head, 33, 8, little) else unsigned(head, 29, 4, little) end
  local size = unsigned(head, if wide then 55 else 43 end, 2, little)
  local count = unsigned(head, if wide then 57 else 45 end, 2, little)
  -- An entry too small for its class would be read past its end below.
  if size < (if wide then 56 else 32 end) or count > 256 then return nil end
  for i = 0, count - 1 do
    local entry, _ = sys.pread(fd, size, offset + i * size)
    if entry == nil or #entry < size then return nil end
    if unsigned(entry, 1, 4, little) == PT_INTERP then
      local at = if wide then unsigned(entry, 9, 8, little) else unsigned(entry, 5, 4, little) end
      local length = if wide then unsigned(entry, 33, 8, little) else unsigned(entry, 17, 4, little) end
      if length < 2 or length > 4096 then return nil end
      local name, _ = sys.pread(fd, length, at)
      if name == nil then return nil end
      return (name:match("^[^%z]+"))
    end
  end
  return nil
end

--- The file the kernel reads to start the program at `path`, past its own
--- bytes: the interpreter its `#!` line names, with the rest of the line,
--- or the ELF interpreter its header names, as written; nil where it names
--- none or cannot be read.
function interpreter.of(path: string): interpreter.Found?
  local fd, _ = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK)
  if fd == nil then return nil end
  local head, _ = sys.read(fd, HEAD)
  local found: interpreter.Found?
  if head ~= nil then
    local line = head:match("^#!([^\n]*)")
    if line ~= nil then
      local named, after = line:match("^%s*([^%s]+)%s*(.-)%s*$")
      if named ~= nil then found = { path = named, rest = after or "" } end
    else
      local loader = elf_interpreter(fd, head)
      if loader ~= nil then found = { path = loader, rest = "" } end
    end
  end
  local _, _ = sys.close(fd)
  return found
end

return interpreter
