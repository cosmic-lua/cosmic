--- Fuzz property for [`artifact.split`] and [`artifact.intact`]: `cosmic pack --refresh` reads the
--- trailer of whatever file `--binary` names, so a corrupt one must be
--- refused by name -- never a raise, nor a head and database that are
--- not the file's own bytes. Each input edits a small program's
--- trailer and manifest fields, cuts it or adds junk.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Number = require("cosmic.number")
local Fuzz = require("cosmic.fuzz")
local Hash = require("cosmic.hash")
local artifact = require("internal.build.artifact")
local String = require("cosmic.string")
local BytesFixture = require("internal.build.bytes_fixture")

local records = "1\t1\trelease\tx86\tLinux\tx86_64\n"
local core = "ELF-x86-core"

local set_field = BytesFixture.set_field

local big = BytesFixture.field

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
        bytes = set_field(bytes, at, f.width, Fuzz.pick(src, { 0, 1, Number.wrapping_sub(near, 1),
          Number.wrapping_add(near, 1), Number.wrapping_add(near, 4096), -1, math.mininteger, #bytes }))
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
  local portable = assert(artifact.program(prefix, database))
  local host = assert(artifact.host_program({ bytes = core, digest = Hash.sha256(core), target_id = 1,
    configuration_id = 1 }, database))
  local programs: {string} = { portable, host }
  return Fuzz.target({
    name = "artifact split",
    gen = gen(programs),
    check = function(input: string): boolean, string
      local parts, trouble = artifact.intact(input)
      if parts == nil then
        Fuzz.label("refused")
        if trouble == "" then return false, "refused without a reason" end
        return true, ""
      end
      Fuzz.label("split")
      if not String.starts_with(input, parts.head) or
          input:sub(#parts.head + 1, #parts.head + #parts.database) ~= parts.database or
          #parts.head + #parts.database + 80 ~= #input then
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
