--- Computes the digest of the parts of a core that can affect a run, for use in verdict keys
--- (internal.build.test_key's `runtime_of`, internal.build.declared_key's `launcher` and `program`). A core rebuilt
--- with different debug information produces the same key.
---
--- The checked core keeps its DWARF for sanitizer reports. Its own C code and every vendored library compile with
--- `-fdebug-compilation-dir=.` (vendor_libs.zig's `debug_dir`). However, zig builds musl in its global cache without
--- those flags, so musl's DWARF records the tree root of whichever checkout first built libc there. A CI run that
--- restores another run's zig cache links a core with different `.debug_*` bytes, which changes its raw digest and
--- every checked verdict's key. A core that carries DWARF is keyed instead by its image (`digest`): what the kernel
--- maps and runs.
---
--- Why nothing that can affect a test is left out:
---
--- - The kernel reads an ELF executable's header, its program headers, and the file bytes each program header names
---   (its loaded segments and any it reads by offset, such as PT_INTERP or a note), and nothing else. The image
---   includes all of those, and every header field except the four that locate the section headers, which nothing at
---   runtime reads.
--- - The omitted parts are the section headers and every section no segment holds (`.debug_*`, `.symtab`, `.strtab`,
---   `.shstrtab`, `.comment`). They are never mapped. The core reads them only when its sanitizer runtime symbolizes
---   a printed report, which reports the same failure regardless of the directory in a unit's DWARF. A verdict
---   records whether the test passed, not the text of the failure report.
--- - A core's raw bytes still reach a test as data: the digest named by `Store.meta("host_image")`,
---   [`artifact.trusted_core`]'s bytes, the launcher's COSMIC_PORTABLE_CORE_*, and the extracted core's cache name.
---   Each is checked against the core itself, which works the same regardless of those bytes, and no test's verdict
---   depends on what they hash to.
---
--- A core with no DWARF (such as every release core, which build.zig strips) is keyed by its full bytes. The image
--- digest is used only when there is debug information to omit. Two other kinds of file are also keyed by their full
--- bytes: one that `layout` does not recognize as a 64-bit little-endian ELF executable or shared object with a
--- loadable segment, and one with bytes outside what its headers name. No loader runs a relocatable object, whose
--- image would be its header alone, and bytes no header names are read, if at all, by something the image is not
--- responsible for.

local hashing = require("internal.build.digest")

-- Uses internal.build.digest instead of cosmic.hash so a verdict key holding a core's image
-- (internal.build.declared_key) depends on no library module outside the harness (internal.build.test_key's
-- `harness`).
local sha256_hasher, hex_sha256 = hashing.sha256_hasher, hashing.hex_sha256

local record core_image
end

local elf_magic <const> = "\127ELF"
local header_length <const> = 64
local program_header_length <const> = 56
local section_header_length <const> = 64

--- Returns the unsigned little-endian field of `width` bytes (2, 4 or 8) at `at` in `bytes` (which must hold it).
--- Returns a negative value for an 8-byte field above math.maxinteger.
local function field(bytes: string, at: integer, width: integer): integer
  if width == 2 then return (string.unpack("<I2", bytes, at)) end
  if width == 4 then return (string.unpack("<I4", bytes, at)) end
  return (string.unpack("<i8", bytes, at))
end

--- A segment's place in the file: where it starts and how many bytes it holds.
local record Segment
  offset: integer
  size: integer
end

--- What `layout` returns.
local record Layout
  phoff: integer
  phnum: integer
  segments: {Segment}
end

--- Returns the program headers' offset and count and the Segment records for each segment in `bytes`, if `bytes` is a
--- 64-bit little-endian ELF file whose image is all a run can depend on. That requires:
---
--- - an executable or shared object (e_type EXEC or DYN) with at least one loadable segment
--- - DWARF debug information (a `.debug_*` section, or zlib's older `.zdebug_*`)
--- - every byte past the header lies in the program headers, a segment, a section, or the section headers, all within
---   the file, so nothing a loader might read hides in bytes the key omits
---
--- Returns nil if any of these conditions fails.
local function layout(bytes: string): Layout?
  if #bytes < header_length or bytes:sub(1, 6) ~= elf_magic .. "\2\1" then return nil end
  local kind = field(bytes, 17, 2)
  if kind ~= 2 and kind ~= 3 then return nil end
  local phoff, phentsize, phnum = field(bytes, 33, 8), field(bytes, 55, 2), field(bytes, 57, 2)
  local shoff = field(bytes, 41, 8)
  local shentsize, shnum, shstrndx = field(bytes, 59, 2), field(bytes, 61, 2), field(bytes, 63, 2)
  if phoff < header_length or phentsize ~= program_header_length or phnum == 0 or
      phoff > #bytes - phnum * program_header_length or
      shnum == 0 or shoff < header_length or shentsize ~= section_header_length or
      shoff > #bytes - shnum * section_header_length or shstrndx >= shnum then
    return nil
  end
  local reach = math.max(phoff + phnum * program_header_length,
    shoff + shnum * section_header_length)
  local segments: mut {Segment} = {}
  local loads = false
  for index = 0, phnum - 1 do
    local at = phoff + index * program_header_length
    local offset, size = field(bytes, at + 9, 8), field(bytes, at + 33, 8)
    if offset < 0 or size < 0 or offset > #bytes - size then return nil end
    if field(bytes, at + 1, 4) == 1 then loads = true end
    segments[#segments + 1] = { offset = offset, size = size }
    reach = math.max(reach, offset + size)
  end
  if not loads then return nil end
  local names_at = shoff + shstrndx * section_header_length + 1
  local names, names_size = field(bytes, names_at + 24, 8), field(bytes, names_at + 32, 8)
  -- SHT_NOBITS (8) has no bytes in the file to name anything with.
  if field(bytes, names_at + 4, 4) == 8 or names < 0 or names_size < 0 or
      names > #bytes - names_size then
    return nil
  end
  local dwarf = false
  for index = 0, shnum - 1 do
    local at = shoff + index * section_header_length + 1
    local name = field(bytes, at, 4)
    if name >= names_size then return nil end
    local offset, size = field(bytes, at + 24, 8), field(bytes, at + 32, 8)
    if field(bytes, at + 4, 4) ~= 8 then
      if offset < 0 or size < 0 or offset > #bytes - size then return nil end
      reach = math.max(reach, offset + size)
    end
    local named = names + name + 1
    if bytes:sub(named, named + 6) == ".debug_" or bytes:sub(named, named + 7) == ".zdebug_" then
      dwarf = true
    end
  end
  if not dwarf or reach ~= #bytes then return nil end
  return { phoff = phoff, phnum = phnum, segments = segments }
end

--- Returns the 32-byte raw SHA-256 digest of the parts of core `bytes` that can affect a run (see the module
--- comment), if `bytes` is a 64-bit little-endian ELF executable, as every Linux core is, and carries DWARF
--- (`layout`).
---
--- Under its own domain, it hashes the image piece by piece: the header without the section-header fields, the
--- program headers, and each segment's file bytes in order, each preceded by its length. Returns nil if `bytes` is
--- keyed by its full bytes instead.
function core_image.digest(bytes: string): string?
  local found = layout(bytes)
  if found == nil then return nil end
  local hasher, _ = sha256_hasher()
  if hasher == nil then return nil end
  -- Zeroes e_shoff (at 40, 8 bytes), keeps e_flags, e_ehsize, e_phentsize and e_phnum (48 to 57), and zeroes
  -- e_shentsize, e_shnum and e_shstrndx. This applies both here and when a segment contains the header, as a linker's
  -- first segment does: nothing reads those fields once mapped, and they change with the size of what precedes them.
  local header = bytes:sub(1, 40) .. ("\0"):rep(8) .. bytes:sub(49, 58) .. ("\0"):rep(6)
  hasher:update("cosmic-core-image-v1\0")
  hasher:update(header)
  hasher:update(bytes:sub(found.phoff + 1, found.phoff + found.phnum * program_header_length))
  for _, segment in ipairs(found.segments) do
    local offset, size = segment.offset, segment.size
    hasher:update(string.pack(">I8", size))
    if offset < header_length then
      hasher:update(header:sub(offset + 1, math.min(header_length, offset + size)))
      hasher:update(bytes:sub(header_length + 1, offset + size))
    else
      hasher:update(bytes:sub(offset + 1, offset + size))
    end
  end
  local digest, _ = hasher:digest()
  return digest
end

--- Returns the runtime identity for a verdict key of a core keyed by its image (`digest`). `image` is the hex digest,
--- `target_id` and `configuration_id` come from the artifact's manifest, and `basis` is the runtime basis. Uses the
--- same encoding as core/store.c's `push_portable_runtime`, applied to the image instead of the core's raw bytes,
--- under its own domain.
function core_image.runtime(image: string, target_id: integer, configuration_id: integer,
                            basis: string): string
  return hex_sha256("cosmic-runtime-image-v1\0" ..
      string.pack(">I4I4", target_id, configuration_id) .. image ..
      string.pack(">I8", #basis) .. basis)
end

return core_image
