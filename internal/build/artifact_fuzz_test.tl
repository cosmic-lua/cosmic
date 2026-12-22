--- Fuzz property for [`artifact.split`]: `cosmic pack --refresh` reads the
--- trailer of whatever file `--binary` names, so a corrupt one must be
--- refused by name -- never a raise, nor a head and database that are
--- not the file's own bytes. Each input edits a small program's
--- trailer and manifest fields, cuts it or adds junk.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local artifact = require("internal.build.artifact")
local String = require("cosmic.string")

local records = "1\t1\trelease\tx86\tLinux\tx86_64\n"
local core = "ELF-x86-core"

--- Overwrites the big-endian `width`-byte field at `at` in `s`.
local function set_field(s: string, at: integer, width: integer, value: integer): string
  local packed = string.pack(">i8", value):sub(9 - width)
  return s:sub(1, at - 1) .. packed .. s:sub(at + width)
end

local function big(s: string, at: integer, width: integer): integer
  local v = 0
  for i = at, at + width - 1 do
    v = (v << 8) | (s:byte(i) or 0)
  end
  return v
end

--- One field of the trailer: where it starts in the trailer and its width.
local record TrailerField
  offset: integer
  width: integer
end

local TRAILER_FIELDS <const>: {TrailerField} = {
  { offset = 9, width = 4 }, { offset = 13, width = 4 }, { offset = 17, width = 8 },
  { offset = 25, width = 8 }, { offset = 33, width = 8 }, { offset = 41, width = 8 },
}

local function gen(programs: {string}): function(Fuzz.Source): string
  return function(src: Fuzz.Source): string
    local bytes = Fuzz.pick(src, programs)
    local edits = 0
    while Fuzz.more(src, edits, 4) do
      edits = edits + 1
      local what = src:int(1, 4)
      if what == 1 then
        local f = Fuzz.pick(src, TRAILER_FIELDS)
        local at = #bytes - 48 + f.offset
        local near = big(bytes, at, f.width)
        bytes = set_field(bytes, at, f.width, Fuzz.pick(src, { 0, 1, near - 1, near + 1,
          near + 4096, -1, math.mininteger, #bytes }))
      elseif what == 2 then
        bytes = bytes:sub(1, -49) .. Fuzz.mutate(src, bytes:sub(-48), 3)
      elseif what == 3 then
        bytes = bytes:sub(1, src:int(0, #bytes))
      else
        bytes = bytes .. Fuzz.bytes(src, 64)
      end
    end
    return bytes
  end
end

local function fuzz_split_is_total(): Fuzz.Target
  local prefix = assert(artifact.prefix(records, { x86 = core }))
  local database = "SQLite format 3\0" .. ("d"):rep(40)
  local programs = { -- checked: arms_differ
    assert(artifact.program(prefix, database)),
    assert(artifact.host_program({ bytes = core, digest = Hash.sha256(core), target_id = 1,
      configuration_id = 1 }, database)),
  }
  return Fuzz.target({
    name = "artifact split",
    gen = gen(programs),
    check = function(input: string): boolean, string
      local parts, trouble = artifact.split(input)
      if parts == nil then
        Fuzz.label("refused")
        if trouble == "" then return false, "refused without a reason" end
        return true, ""
      end
      Fuzz.label("split")
      if not String.starts_with(input, parts.head) or
          input:sub(#parts.head + 1, #parts.head + #parts.database) ~= parts.database or
          #parts.head + #parts.database + 48 ~= #input then
        return false, "the parts are not the file's own bytes"
      end
      if artifact.rejoin(parts, parts.database) ~= input then
        return false, "rejoining the same database changed the file"
      end
      return true, ""
    end,
    requires = { "split", "refused" },
  })
end
